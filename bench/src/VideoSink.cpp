#include "bench/VideoSink.hpp"

#include "engine/core/Log.hpp"

namespace trybench {

VideoSink::~VideoSink() {
    Close();
}

void VideoSink::Open(const char* path) {
    if (file_ != nullptr || path == nullptr || *path == '\0')
        return;

    file_ = std::fopen(path, "wb");
    if (file_ == nullptr) {
        LogWarn(LogCategory::Script, "benchmark video: cannot open {}; recording is off", path);
        return;
    }
    LogInfo(LogCategory::Script, "benchmark video: writing raw frames to {}", path);
}

void VideoSink::Write(const void* data, const size_t bytes) {
    if (file_ == nullptr || data == nullptr)
        return;

    if (std::fwrite(data, 1, bytes, file_) != bytes) {
        LogWarn(LogCategory::Script, "benchmark video: {} written frames, the reader is gone", frames_);
        Close();
        return;
    }
    ++frames_;
}

void VideoSink::Close() {
    if (file_ == nullptr)
        return;

    std::fclose(file_);
    file_ = nullptr;
    LogInfo(LogCategory::Script, "benchmark video: {} frames written", frames_);
}

}  // namespace trybench
