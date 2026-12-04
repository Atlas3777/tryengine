#pragma once

#include <EASTL/string.h>
#include <EASTL/string_view.h>

#include <cstdint>

namespace tryengine::resources {

// Sidecar identity of an authoritative file (`content/...`, `data/...`): `<file>.uid` next
// to the file, holding one decimal `uint64_t`. Godot's `.uid` does the same job -- the id
// survives a rename, a move between folders and a pak rebuild, which a hash of the path
// does not. Imported assets keep their id in `.meta`; scripts have none, they address each
// other by module name.
//
// The file is written once, by the editor, when a file first becomes known. It is never
// regenerated: a document that references the id must keep resolving to the same file.

eastl::string UidPathOf(eastl::string_view path);

// false when the sidecar is missing, unreadable or does not hold a number.
bool ReadAssetUid(eastl::string_view path, uint64_t& uid);

bool WriteAssetUid(eastl::string_view path, uint64_t uid);

// Reads the sidecar, or generates a fresh non-zero id and writes it. Returns 0 when the
// file cannot be written: an asset without an id is worse than a loud failure.
uint64_t EnsureAssetUid(eastl::string_view path);

}  // namespace tryengine::resources
