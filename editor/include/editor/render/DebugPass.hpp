#pragma once

#include <EASTL/vector.h>
#include <daScript/misc/vectypes.h>

#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {
struct Shader;
}

namespace tryeditor {

struct DebugLine {
    das::float3 start;
    uint8_t r, g, b, a;
    das::float3 end;
    // 0 keeps the pass-wide thickness; a positive value overrides it for this line only.
    float width;
};

// Линии поверх готового кадра. Шейдер и толщина по умолчанию живут в самом пассе; отдельная
// линия может задать свою толщину в `DebugLine::width`. Пасс пишет `ForwardColor`, а значит
// идёт после апскейла и попадает в кадр в целевом разрешении.
class DebugPass final : public tryengine::graphics::IRenderPass {
public:
    explicit DebugPass(tryengine::resources::ResourceHandle<tryengine::graphics::Shader> shader) {
        shader_ = shader;
    };

    float thickness = 4.0f;

    const char* Name() const override {
        return "DebugDraw";
    }

    bool IsActive() const override {
        return static_cast<bool>(shader_);
    }

    void Collect(tryengine::graphics::CollectContext& ctx) override;
    void Setup(tryengine::graphics::RenderGraphBuilder& builder) override;
    void Execute(tryengine::graphics::RGExecuteContext& ctx) override;

private:
    tryengine::resources::ResourceHandle<tryengine::graphics::Shader> shader_;
    eastl::vector<DebugLine> lines_;

    tryengine::graphics::RGResourceHandle color_;
};

}  // namespace tryeditor