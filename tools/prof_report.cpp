//! Analysis report for a profiler capture (the *.tryprof files under logs/).
//!
//! Built and run by tools/prof-report.sh. It reads the file through the engine's own reader
//! (Profiler::ImportLog), so a capture this tool can read is one the editor's "Load latest"
//! can read too - the report doubles as a check of the file.
//!
//! What it answers, in order: how long the run was and how smooth it was (mean, 1% / 0.1% low,
//! dt percentiles), which scopes hold the time (total and self, i.e. with children subtracted)
//! and which individual frames were the slow ones and what was long inside them.

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "engine/core/Profiler.hpp"

using namespace tryengine::core;

namespace {

/// One scope at one nesting level: the key both aggregates and the frame partition use.
struct ZoneKey {
    uint32_t scope = 0;
    uint8_t depth = 0;
};

struct ScopeStat {
    double total_ms = 0.0;
    double self_ms = 0.0;
    uint64_t calls = 0;
    float max_ms = 0.0f;
    std::vector<float> durations;
};

/// Percentile of a sorted vector, 0 for an empty one.
float Percentile(const std::vector<float>& sorted, const double fraction) {
    if (sorted.empty())
        return 0.0f;
    size_t index = static_cast<size_t>(fraction * static_cast<double>(sorted.size()));
    if (index >= sorted.size())
        index = sorted.size() - 1;
    return sorted[index];
}

/// Mean of the slowest `fraction` of frames: the "1% low" / "0.1% low" figure players quote.
/// It is the average of the worst frames, not one of them, so a single hitch cannot set it.
float LowMeanMs(const std::vector<float>& sorted, const double fraction) {
    if (sorted.empty())
        return 0.0f;
    size_t count = static_cast<size_t>(std::lround(fraction * static_cast<double>(sorted.size())));
    if (count < 1)
        count = 1;
    double sum = 0.0;
    for (size_t i = sorted.size() - count; i < sorted.size(); ++i)
        sum += static_cast<double>(sorted[i]);
    return static_cast<float>(sum / static_cast<double>(count));
}

}  // namespace

int main(const int argc, char** argv) {
    // `--tsv` is the machine form the benchmark sweep reads: one summary line and one line
    // per zone, tab separated, nothing else on stdout. The human report stays the default.
    bool tsv = false;
    int arg = 1;
    if (argc > 1 && std::strcmp(argv[1], "--tsv") == 0) {
        tsv = true;
        arg = 2;
    }
    if (argc <= arg) {
        std::fprintf(stderr, "usage: prof_report [--tsv] <capture.tryprof>\n");
        return 2;
    }

    auto& profiler = Profiler::Instance();
    if (!profiler.ImportLog(argv[arg]))
        return 1;

    const uint32_t frames = profiler.FrameCount();
    if (frames == 0) {
        std::fprintf(stderr, "capture has no frames\n");
        return 1;
    }

    std::vector<float> frame_ms;
    frame_ms.reserve(frames);
    uint64_t events = 0;
    double wall_ms = 0.0;
    for (uint32_t f = 0; f < frames; ++f) {
        const float dt = profiler.FrameDeltaMs(f);
        frame_ms.push_back(dt);
        wall_ms += static_cast<double>(dt);
        events += profiler.FrameEventCount(f);
    }

    // Time per scope, split by the nesting level its calls were made at. One scope can be
    // called from two places (a helper used both at the top of the frame and inside a phase),
    // and the frame partition needs depth to mean exactly "direct child of the frame root".
    // The depth stored in the scope table cannot be trusted for that: it is whatever the last
    // registration of that name saw, and a zone registered deep then called at the top (or the
    // other way round) reports the stale number. The events carry the depth of the call.
    std::vector<int32_t> slot(static_cast<size_t>(kProfilerMaxScopes) * kProfilerMaxDepth, -1);
    std::vector<ZoneKey> keys;
    std::vector<ScopeStat> stats;
    const uint32_t scopes = profiler.ScopeCount();

    auto stat_for = [&slot, &keys, &stats, &profiler](const uint32_t scope, uint8_t depth) -> ScopeStat& {
        // A GPU pass hangs off the frame root and has no nesting of its own; captures record it
        // at depth 1, and the ones whose root event was not written at 0. Keyed by depth, the
        // same pass would show up twice, once with a bogus handful of milliseconds.
        if (profiler.Scope(scope).kind == ProfileScopeKind::Gpu)
            depth = 0;
        const size_t key = static_cast<size_t>(scope) * kProfilerMaxDepth + depth;
        int32_t& found = slot[key];
        if (found < 0) {
            found = static_cast<int32_t>(stats.size());
            keys.push_back(ZoneKey{scope, depth});
            stats.emplace_back();
        }
        return stats[static_cast<size_t>(found)];
    };

    // Per call: own duration into the zone, and the same amount subtracted from its parent,
    // so `self_ms` is the time the call spent without its children.
    for (uint32_t f = 0; f < frames; ++f) {
        const uint32_t count = profiler.FrameEventCount(f);
        for (uint32_t e = 0; e < count; ++e) {
            const ProfileEvent& event = *profiler.FrameEvent(f, e);
            if (event.scope >= scopes)
                continue;
            ScopeStat& stat = stat_for(event.scope, event.depth);
            stat.total_ms += static_cast<double>(event.duration_ms);
            stat.self_ms += static_cast<double>(event.duration_ms);
            stat.max_ms = std::max(stat.max_ms, event.duration_ms);
            stat.durations.push_back(event.duration_ms);
            ++stat.calls;
            if (event.parent >= 0 && static_cast<uint32_t>(event.parent) < count) {
                const ProfileEvent& parent = *profiler.FrameEvent(f, static_cast<uint32_t>(event.parent));
                if (parent.scope < scopes)
                    stat_for(parent.scope, parent.depth).self_ms -= static_cast<double>(event.duration_ms);
            }
        }
    }

    std::vector<float> sorted_dt = frame_ms;
    std::sort(sorted_dt.begin(), sorted_dt.end());

    const double mean_ms = wall_ms / static_cast<double>(frames);
    const double fps_mean = mean_ms > 0.0 ? 1000.0 / mean_ms : 0.0;
    const float low1_ms = LowMeanMs(sorted_dt, 0.01);
    const float low01_ms = LowMeanMs(sorted_dt, 0.001);
    const double fps_low1 = low1_ms > 0.0f ? 1000.0 / static_cast<double>(low1_ms) : 0.0;
    const double fps_low01 = low01_ms > 0.0f ? 1000.0 / static_cast<double>(low01_ms) : 0.0;

    if (tsv) {
        // `mean` is what the zone shares below are against: per-frame averages of nested scopes
        // add up to it by construction, while a median frame does not (one long frame and the
        // top-level phases stop summing to 100%). `low1`/`low01` are fps of the slowest 1% and
        // 0.1% of frames - the numbers people compare builds by.
        std::printf("run\t%u\t%.3f\t%.3f\t%.3f\t%.3f\t%.3f\t%.1f\t%.1f\t%.1f\n", frames, Percentile(sorted_dt, 0.50),
                    Percentile(sorted_dt, 0.95), Percentile(sorted_dt, 0.99), sorted_dt.back(), mean_ms, fps_mean,
                    fps_low1, fps_low01);
        // Per frame, not per call: a scope that runs twice in a frame costs its calls on every
        // frame, and dividing by calls would halve it.
        for (size_t i = 0; i < stats.size(); ++i) {
            const ScopeStat& stat = stats[i];
            if (stat.calls == 0)
                continue;
            const auto& entry = profiler.Scope(keys[i].scope);
            const char* kind = entry.kind == ProfileScopeKind::Gpu ? "gpu" : "cpu";
            const double self_frame = stat.self_ms / static_cast<double>(frames);
            std::printf("zone\t%s\t%s\t%u\t%.4f\t%.4f\t%.1f\n", entry.name.c_str(), kind, keys[i].depth, self_frame,
                        stat.total_ms / static_cast<double>(frames), 100.0 * self_frame / mean_ms);
        }
        // Counters are not time, so they get their own rows: draws, triangles, descriptor writes.
        for (uint32_t i = 0; i < profiler.CounterCount(); ++i)
            std::printf("counter\t%s\t%.1f\t%lld\n", profiler.CounterName(i).c_str(), profiler.CounterMean(i),
                        static_cast<long long>(profiler.CounterMax(i)));
        return 0;
    }

    std::printf("== capture ==\n");
    std::printf("frames      %u over %.2f s (%.1f fps)\n", frames, wall_ms / 1000.0, fps_mean);
    std::printf("calls       %llu, %.2f per frame\n", static_cast<unsigned long long>(events),
                static_cast<double>(events) / static_cast<double>(frames));
    std::printf("dt ms       mean %.3f  p50 %.3f  p95 %.3f  p99 %.3f  max %.3f\n", mean_ms, Percentile(sorted_dt, 0.50),
                Percentile(sorted_dt, 0.95), Percentile(sorted_dt, 0.99), sorted_dt.back());
    std::printf("fps         mean %.1f  p50 %.1f  1%% low %.1f  0.1%% low %.1f\n", fps_mean,
                1000.0 / std::max(Percentile(sorted_dt, 0.50), 0.001f), fps_low1, fps_low01);

    // Work done per frame, as opposed to time spent: what a draw call or a triangle costs is a
    // different question from where the milliseconds went.
    if (profiler.CounterCount() > 0) {
        std::printf("\n== frame work ==\n");
        std::printf("  %-24s %10s %10s\n", "counter", "mean", "max");
        for (uint32_t i = 0; i < profiler.CounterCount(); ++i)
            std::printf("  %-24s %10.1f %10lld\n", profiler.CounterName(i).c_str(), profiler.CounterMean(i),
                        static_cast<long long>(profiler.CounterMax(i)));
    }

    // Total and self time, busiest first.
    std::vector<uint32_t> order;
    order.reserve(stats.size());
    for (size_t i = 0; i < stats.size(); ++i)
        if (stats[i].calls > 0)
            order.push_back(static_cast<uint32_t>(i));
    std::sort(order.begin(), order.end(),
              [&stats](const uint32_t a, const uint32_t b) { return stats[a].total_ms > stats[b].total_ms; });

    std::printf("\n== scopes by total time ==\n");
    std::printf("  %-24s %-3s %4s %10s %7s %9s %9s %9s %9s %8s\n", "scope", "knd", "dpth", "calls", "/frame", "total s",
                "avg ms", "p99 ms", "max ms", "self %");
    for (const uint32_t index : order) {
        const ScopeStat& stat = stats[index];
        const auto& entry = profiler.Scope(keys[index].scope);
        std::vector<float> durations = stat.durations;
        std::sort(durations.begin(), durations.end());
        std::printf("  %-24s %-3s %4u %10llu %7.2f %9.3f %9.4f %9.3f %9.3f %6.1f%%\n", entry.name.c_str(),
                    entry.kind == ProfileScopeKind::Gpu ? "gpu" : "cpu", keys[index].depth,
                    static_cast<unsigned long long>(stat.calls),
                    static_cast<double>(stat.calls) / static_cast<double>(frames), stat.total_ms / 1000.0,
                    stat.total_ms / static_cast<double>(stat.calls), Percentile(durations, 0.99), stat.max_ms,
                    100.0 * stat.self_ms / std::max(1.0, static_cast<double>(frames) * mean_ms));
    }

    // Self time: the time a scope spends on its own code, children subtracted. This is where
    // the answer to "who eats the frame" usually is, and it is invisible in a total table.
    std::sort(order.begin(), order.end(),
              [&stats](const uint32_t a, const uint32_t b) { return stats[a].self_ms > stats[b].self_ms; });
    std::printf("\n== scopes by self time (children subtracted) ==\n");
    std::printf("  %-24s %10s %9s %9s %7s %7s\n", "scope", "self s", "avg ms", "max ms", "self%", "of frame");
    for (const uint32_t index : order) {
        const ScopeStat& stat = stats[index];
        const auto& entry = profiler.Scope(keys[index].scope);
        if (stat.self_ms <= 0.0)
            continue;
        std::printf("  %-24s %10.3f %9.4f %9.3f %6.1f%% %6.1f%%\n", entry.name.c_str(), stat.self_ms / 1000.0,
                    stat.self_ms / static_cast<double>(stat.calls), stat.max_ms,
                    100.0 * stat.self_ms / std::max(1.0, stat.total_ms), 100.0 * stat.self_ms / std::max(1.0, wall_ms));
    }

    // Slowest frames, with their longest calls: a hitch is only actionable with its contents.
    std::vector<uint32_t> slow(frames);
    for (uint32_t f = 0; f < frames; ++f)
        slow[f] = f;
    const size_t shown = std::min<size_t>(8, frames);
    std::partial_sort(slow.begin(), slow.begin() + static_cast<ptrdiff_t>(shown), slow.end(),
                      [&frame_ms](const uint32_t a, const uint32_t b) { return frame_ms[a] > frame_ms[b]; });

    std::printf("\n== slowest frames ==\n");
    for (size_t i = 0; i < shown; ++i) {
        const uint32_t f = slow[i];
        const uint32_t count = profiler.FrameEventCount(f);
        // Longest calls of the frame, taken in open order: parent before child.
        std::vector<const ProfileEvent*> calls;
        calls.reserve(count);
        for (uint32_t e = 0; e < count; ++e) {
            const ProfileEvent* event = profiler.FrameEvent(f, e);
            // Only the top-level calls and their direct children: a full dump would be noise.
            if (event->depth <= 2)
                calls.push_back(event);
        }
        std::sort(calls.begin(), calls.end(),
                  [](const ProfileEvent* a, const ProfileEvent* b) { return a->duration_ms > b->duration_ms; });
        std::printf("  frame %-8u %7.3f ms (%.1fx median)  ", f, frame_ms[f],
                    frame_ms[f] / std::max(Percentile(sorted_dt, 0.50), 0.001f));
        for (size_t k = 0; k < std::min<size_t>(3, calls.size()); ++k) {
            const auto& entry = profiler.Scope(calls[k]->scope);
            std::printf("%s %.2f  ", entry.name.c_str(), calls[k]->duration_ms);
        }
        std::printf("\n");
    }
    return 0;
}
