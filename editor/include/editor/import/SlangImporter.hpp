#pragma once

#include <EASTL/string_view.h>

#include "editor/import/IAssetImporter.hpp"
#include "editor/meta/AssetMetaHeader.hpp"
#include "editor/shader/ShaderCompilerSystem.hpp"

namespace tryeditor {

struct SlangImportSettings {};

//! У шейдера нет настроек импорта: блок `settings` в .meta всегда пуст, но остаётся, чтобы
//! все .meta читались одним кодом.
template <>
struct MetaSettingsCodec<SlangImportSettings> {
    static constexpr const char* kTypeName = "SlangImportSettings";

    static Result<SlangImportSettings> Read(const tryengine::resources::ConfigObject&) {
        return SlangImportSettings{};
    }

    static void Write(tryengine::resources::ConfigObject&, const SlangImportSettings&) {}
};

// Импортёр .slang-шейдеров. Всю работу с компилятором (сессии, модули, рефлексия) делает
// ShaderCompilerSystem; здесь остаются только мета и артефакты.
//
// Импортируются только шейдеры с точками входа: либо пара vsMain/fsMain, либо один
// csMain (compute-проход). Общий код шейдеров — это обычные модули в shader_modules/:
// у них нет .meta, guid и артефакта, их подключает Slang через `import <module>;` при
// компиляции самого шейдера.
class SlangImporter : public IAssetImporter {
public:
    explicit SlangImporter(ShaderCompilerSystem& compiler) : compiler_(compiler) {}

    [[nodiscard]] constexpr eastl::string_view GetName() const override {
        return importer_name_;
    }

    // Поднимай при изменении того, что попадает в артефакты: все шейдеры переимпортируются.
    // 5: рефлексия знает acceleration structure (ShaderBinary v3, ray-query тени).
    // 6: у параметра материала есть `[color]` и `[range]` (ShaderBinary v4).
    // 7: третий аргумент `[range]` — кривая слайдера (ShaderBinary v5).
    // 8: push constants больше не попадают в рефлексию как uniform-буфер set 0.
    // 9: вариант без ray query для устройств без VK_KHR_ray_query (ShaderBinary v6).
    // 10: compute-стадия: артефакт несёт один csMain вместо пары vsMain/fsMain (ShaderBinary v7).
    [[nodiscard]] uint32_t GetVersion() const override {
        return 10;
    }

    [[nodiscard]] tryengine::async::Task<ImportResult> Import(ImportContext ctx) const override;

    [[nodiscard]] bool ValidateMeta(eastl::span<const uint8_t> meta_bytes) const override {
        return ValidateAssetMeta<SlangImportSettings>(meta_bytes);
    }

private:
    AssetMeta<SlangImportSettings> GenerateDefaultMeta() const;

    ShaderCompilerSystem& compiler_;
    const char* importer_name_ = "SlangImporter";
};

}  // namespace tryeditor
