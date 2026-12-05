// Headless probe for the physics raycast API.
//
// Builds a tiny Jolt world through the real PhysicsWorld system, then runs a daslang script
// that calls the native tryPhysics extern the same way `tryengine/physics/Physics` does. No window,
// no GPU, no editor. The script owns the assertions: closest-hit geometry, the sensor skip,
// the ignored body, a non-normalized direction and the entity field Physics.das maps back to
// an EntityId.

#include <cstdio>
#include <daScript/daScript.h>

#include "engine/core/Engine.hpp"
#include "engine/core/FsFileAccessFactory.hpp"
#include "engine/core/ScriptSystem.hpp"
#include "engine/core/TryengineContext.hpp"
#include "engine/physics/PhysicsWorld.hpp"

DECLARE_MODULE(Module_Physics);

namespace {

// The host side of a script generation: the probe needs the native physics module only.
// Everything `tryengine/physics/Physics` pulls on top of it (Profiling -> tryRenderer) is not part
// of this probe; that facade is covered by the compile gate.
void RegisterProbeModules() {
    das::setDasRoot(DAS_ROOT_DIR);

    NEED_ALL_DEFAULT_MODULES;
    PULL_MODULE(Module_Physics);
}

void PrintError(const char* what, const tryengine::core::Error& error) {
    const eastl::string_view message = error.Message();
    std::printf("FAIL: %s: %.*s\n", what, static_cast<int>(message.size()), message.data());
}

tryengine::physics::BodyDesc MakeBox(const das::float3& position, uint64_t entity, bool sensor) {
    tryengine::physics::BodyDesc desc;
    desc.shape = tryengine::physics::ShapeType::Box;
    desc.motion = tryengine::physics::MotionType::Static;
    desc.position = position;
    desc.half_extents = das::float3(1.0f, 1.0f, 1.0f);
    desc.entity = entity;
    desc.sensor = sensor;
    return desc;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::printf("usage: raycast-probe <probe.das>\n");
        return 2;
    }

    tryengine::core::Engine engine;
    auto& physics = engine.RegisterSystem<tryengine::physics::PhysicsWorld>();
    // Entity ids are opaque to C++: the script only compares them, so any distinct pair works.
    const uint64_t box_handle = physics.CreateBody(MakeBox(das::float3(0.0f, 0.0f, 0.0f), 4369, false));
    const uint64_t sensor_handle = physics.CreateBody(MakeBox(das::float3(0.0f, 3.0f, 0.0f), 8738, true));
    if (box_handle == 0 || sensor_handle == 0) {
        std::printf("FAIL: the probe world did not accept its bodies\n");
        return 1;
    }

    tryengine::core::ScriptSystemConfig config{
        .register_modules = &RegisterProbeModules,
        .create_file_access = []() -> das::smart_ptr<das::FileAccess> {
            return tryengine::core::MakeFsFileAccess("project.das_project");
        },
        .create_context = [&engine](uint32_t stack_size) -> das::Context* {
            return new tryengine::core::TryengineContext(engine, stack_size);
        },
        // Interpreted simulation is enough: no LLVM module, no JIT cache.
        .policies =
            []() {
                das::CodeOfPolicies policies;
                policies.jit_enabled = false;
                return policies;
            }(),
    };

    tryengine::core::ScriptSystem scripts(config);
    auto loaded = scripts.LoadMainScript(argv[1]);
    if (!loaded.has_value()) {
        PrintError("first load", loaded.error());
        return 1;
    }

    if (!scripts.InvokeFunctionSafe<"ProbeCheck">()) {
        std::printf("FAIL: ProbeCheck did not run\n");
        return 1;
    }

    auto ok = scripts.SimpleReturnUnsafe<"ProbeOk", bool>();
    if (!ok.has_value()) {
        std::printf("FAIL: ProbeOk was not called\n");
        return 1;
    }
    if (!*ok)
        return 1;

    std::printf("physics raycast: ok\n");
    return 0;
}
