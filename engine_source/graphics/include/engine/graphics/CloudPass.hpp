#pragma once

#include <vk_mem_alloc.h>

#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/RenderSettings.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {

class VulkanDevice;
struct Shader;

//! Объёмная облачная пелена (`engine.sky`) в половине разрешения рендера.
//!
//! Три слоя — кучевые, средние и высокие перистые — маршируются по лучу камеры. Камера может
//! быть под пеленой, внутри любого слоя или выше него: пересечение считается для любого знака
//! `direction.z`, а порядок композита зависит от того, смотрим мы вверх или вниз.
//!
//! Свойство пасса — временное накопление: смещение шага меняется каждый кадр, а прошлая
//! карта перепроецируется по камере и подмешивается с малой долей. Это отдельная от TAA/DLSS
//! история, поэтому шумный TAA и размывающий DLSS для облаков не нужны. В `CloudTexture`
//! уезжает уже накопленный цвет, в `CloudDepth` — линейная глубина первого облака: по ней
//! `CloudCompositePass` решает, закрывает ли облако гору в кадре.
class CloudPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Cloud.slang (see its .meta).
    static constexpr uint64_t kCloudShaderGuid = 8985685724199181221ULL;

    CloudPass() = default;
    ~CloudPass() override;

    [[nodiscard]] const char* Name() const override {
        return "Clouds";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    struct Target {
        VkImage image = VK_NULL_HANDLE;
        VmaAllocation allocation = VK_NULL_HANDLE;
        VkImageView view = VK_NULL_HANDLE;
        VkImageLayout layout = VK_IMAGE_LAYOUT_UNDEFINED;
    };

    bool EnsureTargets(VulkanDevice& device, VkExtent2D extent);
    bool CreateTarget(VulkanDevice& device, VkExtent2D extent, VkFormat format, VkImageUsageFlags usage,
                      Target& target);
    void RetireTargets();
    void DestroyTargets();
    static void TransitionTarget(VkCommandBuffer cmd, Target& target, VkImageLayout new_layout,
                                 VkPipelineStageFlags2 dst_stage, VkAccessFlags2 dst_access);
    void ClearGraphTargets(RGExecuteContext& ctx) const;

    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    VulkanDevice* device_ = nullptr;
    VkSampler linear_sampler_ = VK_NULL_HANDLE;

    DirectionalLightGPU sun_{};
    SkySettings sky_{};

    RGResourceHandle cloud_;
    RGResourceHandle depth_;

    //! Две картинки истории: одну читаем, в другую пишем; после кадра меняются местами.
    Target history_color_[2];
    //! Глубина не накапливается: она относится к текущим облакам и пересчитывается каждый кадр.
    Target depth_target_;
    VkExtent2D history_extent_{};
    uint32_t history_index_ = 0;
    bool history_valid_ = false;
    uint32_t frame_index_ = 0;

    //! Телепорт камеры (например, в редакторе) не перепроецируется направлением; история
    //! сбрасывается, чтобы облака не тащили за собой старую картинку.
    das::float3 last_camera_position_{};
    bool has_last_camera_position_ = false;
};

}  // namespace tryengine::graphics
