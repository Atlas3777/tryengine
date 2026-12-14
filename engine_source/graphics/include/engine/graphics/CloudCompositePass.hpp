#pragma once

#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {

class VulkanDevice;
struct Shader;

//! Композит объёмных облаков поверх готовой сцены.
//!
//! `CloudPass` пишет облака в половине разрешения: premultiplied свет, пропускание и линейную
//! глубину первого облака. Этот проход выводит их на полный `SceneColor` блендингом
//! `ONE / ONE_MINUS_SRC_ALPHA`, но только там, где облако ближе поверхности. Поэтому
//! наземный объект остаётся перед облаками, а камера, поднятая над пеленой, видит облака
//! ниже себя и впереди дальних гор. Глубина сцены линеаризуется той же проекцией, что у TAA;
//! небо считается бесконечно далёким, чтобы облака за конечным far-планом не пропадали.
class CloudCompositePass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/CloudComposite.slang (see its .meta).
    static constexpr uint64_t kShaderGuid = 8778603829417424459ULL;

    CloudCompositePass() = default;
    ~CloudCompositePass() override;

    [[nodiscard]] const char* Name() const override {
        return "CloudComposite";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    VulkanDevice* device_ = nullptr;
    VkSampler linear_sampler_ = VK_NULL_HANDLE;
    VkSampler point_sampler_ = VK_NULL_HANDLE;

    RGResourceHandle color_;
    RGResourceHandle depth_;
    RGResourceHandle cloud_color_;
    RGResourceHandle cloud_depth_;
};

}  // namespace tryengine::graphics
