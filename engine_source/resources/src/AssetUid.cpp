#include "engine/resources/AssetUid.hpp"

#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <system_error>

#include "engine/core/Assert.hpp"
#include "engine/core/Log.hpp"
#include "engine/core/Random.hpp"

namespace tryengine::resources {
namespace {

bool IsSpace(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

// Decimal digits only, surrounding whitespace ignored: the sidecar is written by the
// editor and may be opened by a human.
bool ParseUid(eastl::string_view text, uint64_t& uid) {
    size_t begin = 0;
    size_t end = text.size();
    while (begin < end && IsSpace(text[begin]))
        ++begin;
    while (end > begin && IsSpace(text[end - 1]))
        --end;
    if (begin == end)
        return false;

    eastl::string digits(text.data() + begin, end - begin);
    char* stop = nullptr;
    const unsigned long long value = std::strtoull(digits.c_str(), &stop, 10);
    if (stop != digits.c_str() + digits.size() || value == 0)
        return false;

    uid = static_cast<uint64_t>(value);
    return true;
}

}  // namespace

eastl::string UidPathOf(eastl::string_view path) {
    eastl::string result(path.data(), path.size());
    result.append(".uid", 4);
    return result;
}

bool ReadAssetUid(eastl::string_view path, uint64_t& uid) {
    const eastl::string uid_path = UidPathOf(path);
    std::ifstream file(uid_path.c_str(), std::ios::binary);
    if (!file.is_open())
        return false;

    eastl::string text;
    char chunk[64];
    while (file.read(chunk, sizeof(chunk)) || file.gcount() > 0) {
        text.append(chunk, static_cast<size_t>(file.gcount()));
        if (text.size() > 32)
            break;  // a uid is at most 20 digits; a bigger file is not one
    }
    return ParseUid(eastl::string_view(text.data(), text.size()), uid);
}

bool WriteAssetUid(eastl::string_view path, uint64_t uid) {
    if (uid == 0)
        return false;
    const eastl::string uid_path = UidPathOf(path);
    std::ofstream file(uid_path.c_str(), std::ios::binary | std::ios::trunc);
    if (!file.is_open()) {
        LogWarn(LogCategory::Importer, "AssetUid: cannot write '{}'", uid_path.c_str());
        return false;
    }
    file << uid << '\n';
    file.close();
    if (!file) {
        LogWarn(LogCategory::Importer, "AssetUid: write failed for '{}'", uid_path.c_str());
        return false;
    }
    return true;
}

uint64_t EnsureAssetUid(eastl::string_view path) {
    uint64_t uid = 0;
    if (ReadAssetUid(path, uid))
        return uid;

    // Zero is reserved for "no asset", so the generator must not return it. A collision
    // would merge two files into one id; the registry checks it on registration and asks
    // again, this function only has to produce a non-zero value.
    for (int attempt = 0; attempt < 8; ++attempt) {
        uid = core::random::GenerateInt64();
        if (uid != 0 && WriteAssetUid(path, uid))
            return uid;
    }
    LogError(LogCategory::Importer, "AssetUid: no id for '{}'", eastl::string(path.data(), path.size()).c_str());
    return 0;
}

}  // namespace tryengine::resources
