#pragma once

#include <EASTL/unique_ptr.h>

#include "engine/graphics/RenderCommon.hpp"
#include "engine/graphics/rg/IRenderPass.hpp"
#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {

struct Material;
struct Shader;
class VulkanDevice;

//! HDR -> display: the only place where linear radiance leaves the scene target.
//!
//! The scene is drawn into `R16G16B16A16_SFLOAT` and keeps values above one, so a sunlit
//! highlight is still a highlight when it reaches this pass instead of a flat 255. Here it is
//! scaled by the scene exposure, pushed through a filmic curve and encoded to sRGB into an
//! 8-bit target — the form a monitor shows and the form a temporal upscaler was trained on.
//!
//! With TAA on, the input is `TaaColor` (the same radiance, already resolved over frames)
//! instead of `SceneColor`: the temporal blend runs before the curve, because a clip to 255
//! cannot be antialiased. Without TAA the scene colour comes straight in, so the off path pays
//! nothing.
//!
//! Overlays (grid, gizmo, debug lines) draw into the display target after this pass, so their
//! authored colours are not curved and the editor viewport keeps the colours it always had.
//! Both scopes run the pass, which is what keeps the viewport and the game on one picture.
class TonemapPass final : public IRenderPass {
public:
    //! Asset guid of engine_content/shaders/Tonemap.slang (see its .meta).
    static constexpr uint64_t kTonemapShaderGuid = 1253078596692855494ULL;

    TonemapPass() = default;
    ~TonemapPass() override;

    [[nodiscard]] const char* Name() const override {
        return "Tonemap";
    }

    void Collect(CollectContext& ctx) override;
    void Setup(RenderGraphBuilder& builder) override;
    void Execute(RGExecuteContext& ctx) override;

private:
    //! Материал на шейдер тональной компрессии: он же держит дескрипторы входной картинки и
    //! сияния. Пересобирается, когда граф пересоздал `SceneColor` (ресайз, смена апскейла)
    //! или `BloomColor`.
    void BindSource(VulkanDevice& device, VkImageView view, VkImageView bloom);

    resources::ResourceHandle<Shader> shader_;
    bool load_requested_ = false;
    VulkanDevice* device_ = nullptr;
    eastl::unique_ptr<Material> material_;
    VkImageView source_view_ = VK_NULL_HANDLE;
    //! Сияние этого кадра; ноль — пасс сияния не отдал таргет, и добавка выключена.
    VkImageView bloom_view_ = VK_NULL_HANDLE;
    float exposure_ = 1.0f;
    //! Этот кадр читает `TaaColor` (TAA включён), а не `SceneColor`. Флаг публикует `TaaPass`
    //! в CPU-борде; без него режим менялся бы только при пересборке графа.
    bool taa_input_ = false;

    RGResourceHandle color_;
    RGResourceHandle bloom_;
    RGResourceHandle display_;
};

}  // namespace tryengine::graphics
