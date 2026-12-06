#pragma once

#include "engine/graphics/Transform.hpp"

namespace tryeditor {

struct ModelNodeData {
    eastl::string name;
    tryengine::Transform local_transform;
    eastl::vector<int32_t> children_indices;

    uint64_t mesh_id = 0;
    uint64_t material_id = 0;

    // Skin binding. `joint_index` is the position of this node in `skin.joints` (-1: not a
    // joint); `skinned` marks the node that owns the skinned mesh. Both become components in
    // the prefab, so the skeleton is a tree of ordinary entities.
    int32_t joint_index = -1;
    bool skinned = false;
    uint32_t joint_count = 0;
    bool skeleton_root = false;
};

struct ModelAssetMap {
    uint64_t main_guid = 0;
    //! Animation artifact of this model (`AnimBinary`), zero when the source has no clips.
    uint64_t animations_id = 0;
    uint32_t animation_count = 0;
    eastl::vector<eastl::pair<uint64_t, eastl::string>> sub_assets;

    eastl::vector<int32_t> scene_roots;
    eastl::vector<ModelNodeData> nodes;
};

}  // namespace tryeditor