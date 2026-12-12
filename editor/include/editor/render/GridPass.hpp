#pragma once

#include <EASTL/unique_ptr.h>

#include "engine/graphics/rg/RenderGraph.hpp"
#include "engine/resources/ResourceHandle.hpp"

namespace tryengine::graphics {
struct Material;
struct Shader;
class VulkanDevice;
}  // namespace tryengine::graphics

namespace tryeditor {

// Сетка под сценой в окне Scene. Проход только редакторский: ищет пересечение луча
// пикселя с плоскостью Z=0 (мировая "земля", та же, что у drag&drop префабов), поэтому
// сетка бесконечная и не требует геометрии.
//
// Рисуется уже поверх готового кадра (`ForwardColor`), после апскейла: так линии остаются
// резкими при любом режиме DLSS. Глубина при этом нарисована в разрешении рендера, и
// depth-аттачментом её не проверить, поэтому шейдер сам читает `SceneDepth` и гасит пиксели
// за геометрией сцены.
class GridPass final : public tryengine::graphics::IRenderPass {
public:
    explicit GridPass(tryengine::resources::ResourceHandle<tryengine::graphics::Shader> shader) : shader_(shader) {}

    const char* Name() const override {
        return "Grid";
    }

    bool IsActive() const override {
        return static_cast<bool>(shader_);
    }

    // Базовая минорная клетка в мировых юнитах. Дальше шейдер сам выбирает LOD:
    // когда между линиями остаётся меньше min_pixels_between_cells пикселей, клетка
    // вырастает на порядок (как в редакторе Blender).
    float cell_size = 1.0f;
    float min_pixels_between_cells = 2.0f;

    // Радиус, на котором сетка гаснет вокруг камеры по плоскости: у горизонта линии
    // сходятся плотнее пикселя, и без фейда они мерцают.
    float grid_size = 200.0f;

    void Collect(tryengine::graphics::CollectContext& ctx) override;
    void Setup(tryengine::graphics::RenderGraphBuilder& builder) override;
    void Execute(tryengine::graphics::RGExecuteContext& ctx) override;

private:
    //! Материал держит дескриптор `depth_map` — сетке нужна глубина сцены как текстура.
    //! Пересобирается, когда граф пересоздал `SceneDepth` (ресайз, смена апскейла).
    void BindDepth(tryengine::graphics::VulkanDevice& device, VkImageView view);

    tryengine::resources::ResourceHandle<tryengine::graphics::Shader> shader_;
    tryengine::graphics::VulkanDevice* device_ = nullptr;
    eastl::unique_ptr<tryengine::graphics::Material> material_;
    VkImageView depth_view_ = VK_NULL_HANDLE;

    tryengine::graphics::RGResourceHandle color_;
    tryengine::graphics::RGResourceHandle depth_;
};

}  // namespace tryeditor
