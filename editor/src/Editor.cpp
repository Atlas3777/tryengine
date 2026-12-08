#include "editor/Editor.hpp"

#include "editor/AssetPipeline.hpp"
#include "editor/asset_factories/AssetsFactoryManager.hpp"
#include "editor/asset_factories/ShaderAssetFactory.hpp"
#include "editor/asset_inspector/AssetInspectorManager.hpp"
#include "editor/asset_inspector/ShaderAssetInspector.hpp"
#include "editor/asset_inspector/TextureAssetInspector.hpp"
#include "editor/import/FontImporter.hpp"
#include "editor/import/GltfImporter.hpp"
#include "editor/import/ImportSystem.hpp"
#include "editor/import/SlangImporter.hpp"
#include "editor/import/TextureImporter.hpp"
#include "editor/shader/ShaderCompilerSystem.hpp"
#include "engine/graphics/loaders/MaterialConfigLoader.hpp"
#include "engine/graphics/loaders/MaterialLoader.hpp"
#include "engine/graphics/loaders/MeshLoader.hpp"
#include "engine/graphics/loaders/ShaderLoader.hpp"
#include "engine/graphics/loaders/TextureLoader.hpp"
#include "engine/resources/AssetRegistry.hpp"
#include "engine/resources/ResourceManager.hpp"

namespace tryeditor {

Editor::~Editor() = default;

Editor::Editor(tryengine::core::Engine& engine, tryengine::graphics::VulkanDevice& vulkan_device)
    : engine_(engine), vulkan_device_(vulkan_device) {
    asset_inspector_manager_ = std::make_unique<AssetInspectorManager>();
    assets_factory_ = std::make_unique<AssetsFactoryManager>();
    asset_pipeline_ = std::make_unique<AssetPipeline>(engine_.Get<tryengine::resources::AssetRegistry>());

    RegisterAssetsImporters();
    RegisterResourceLoaders();
    RegisterAssetsFactories();
    RegisterAssetsInspector();
}

void Editor::ToggleFullscreen() {
    SDL_Window* window = vulkan_device_.GetWindow();
    SDL_SetWindowFullscreen(window, !IsFullscreen());
}

bool Editor::IsFullscreen() const {
    return (SDL_GetWindowFlags(vulkan_device_.GetWindow()) & SDL_WINDOW_FULLSCREEN) != 0;
}

void Editor::RegisterAssetsImporters() const {
    auto& import_system = asset_pipeline_->GetImportSystem();
    import_system.RegisterImporter<GltfImporter, GltfImportSettings>({".glb", ".gltf"});
    import_system.RegisterImporter<FontImporter, FontBakeSettings>({".ttf"});
    import_system.RegisterImporter<TextureImporter, TextureImportSettings>({".png", ".jpg", ".jpeg"});
    import_system.RegisterImporter<SlangImporter, SlangImportSettings>({".slang"}, engine_.Get<ShaderCompilerSystem>());
}

void Editor::RegisterResourceLoaders() const {
    auto& rm = engine_.Get<tryengine::resources::ResourceManager>();

    // res_manager.RegisterTypeWithLocator<ModelAssetMap>(
    //     JsonLoader<ModelAssetMap>(),
    //     EditorArtifactLocator{"game/artifacts", static_cast<uint32_t>(tryengine::EditorArtifactGuid::AssetMap)});

    rm.RegisterType<tryengine::graphics::MaterialConfig>(tryengine::graphics::MaterialConfigLoader());
}

void Editor::RegisterAssetsFactories() const {
    // assets_factory_->RegisterFactory<ShaderAssetFactory>(*import_system_);
    // assets_factory_->RegisterFactory<SceneAssetFactory>(*import_system_,
    //                                                     engine_.Get<tryengine::core::ComponentRegistry>());
    // assets_factory_->RegisterFactory<AddressablesGroupFactory>(*import_system_);
    // assets_factory_->RegisterFactory<AddressablesManifestFactory>(*import_system_);
}

void Editor::RegisterAssetsInspector() const {
    // asset_inspector_manager_->RegisterInspector<ShaderAssetInspector>("shader", *import_system_);
    // asset_inspector_manager_->RegisterInspector<TextureAssetInspector>("texture", *import_system_);
}

}  // namespace tryeditor