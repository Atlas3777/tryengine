options gen2
options relaxed_assign = false

//! Pins the ECS template version the glTF importer writes its prefab artifact with.
//!
//! The importer is C++, so it cannot read this constant; it mirrors it in
//! `kPrefabTemplateVersion` (`editor/src/import/GltfImporter.cpp`). Changing one side without
//! the other makes a dropped model produce an unreadable prefab, and the loader reports only
//! "unsupported template version" in the log — a silent failure in the viewport. This test is
//! the tripwire: bump the version here and in the importer together.

require tryengine/ecs/EcsIO

[export]
def main() : int {
    if (EcsIO::TEMPLATE_VERSION != 2) {
        print("FAIL: EcsIO::TEMPLATE_VERSION is {EcsIO::TEMPLATE_VERSION}; update kPrefabTemplateVersion in editor/src/import/GltfImporter.cpp\n")
        return 1
    }
    print("-- 0 check(s) failed --\n")
    return 0
}
