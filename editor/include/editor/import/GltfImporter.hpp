#pragma once

#include "editor/import/GltfUpAxis.hpp"
#include "editor/import/IAssetImporter.hpp"
#include "editor/meta/AssetMetaHeader.hpp"

namespace tryeditor {
struct GltfImportSettings {
    bool extract_materials = false;
    //! Какая ось файла смотрит вверх. Значение — настоящий enum: в .meta он пишется
    //! `up_axis: GltfUpAxis = Y`, потому что ConfigFormat сериализует enum именем, и это же
    //! имя показывает форма редактора.
    GltfUpAxis up_axis = GltfUpAxis::Y;
};

//! Поля блока `settings` в .meta модели. Зеркало для редактора — `GltfImportSettings`
//! в editor/daslang/panels/assets/ImportSettings.das.
template <>
struct MetaSettingsCodec<GltfImportSettings> {
    static constexpr const char* kTypeName = "GltfImportSettings";

    static Result<GltfImportSettings> Read(const tryengine::resources::ConfigObject& object) {
        GltfImportSettings settings;
        auto extract = meta::ReadBoolField(object, "settings", "extract_materials", settings.extract_materials);
        if (!extract.has_value())
            return eastl::move(extract.error());
        settings.extract_materials = *extract;
        auto up_axis = meta::ReadStringField(object, "settings", "up_axis", GltfUpAxisName(settings.up_axis));
        if (!up_axis.has_value())
            return eastl::move(up_axis.error());
        if (!GltfUpAxisFromName(*up_axis, settings.up_axis))
            return LogAndMakeError(".meta: field 'settings.up_axis' must be Y, Z or X (got '{}')", up_axis->c_str());
        return settings;
    }

    static void Write(tryengine::resources::ConfigObject& object, const GltfImportSettings& settings) {
        object.fields.push_back(meta::MakeBoolField("extract_materials", settings.extract_materials));
        object.fields.push_back(
            meta::MakeEnumField("up_axis", "GltfUpAxis", eastl::string(GltfUpAxisName(settings.up_axis))));
    }
};

class GltfImporter : public IAssetImporter {
public:
    [[nodiscard]] eastl::string_view GetName() const override {
        return importer_name_;
    }

    // Поднимай при изменении того, что попадает в артефакты: все модели переимпортируются.
    [[nodiscard]] uint32_t GetVersion() const override {
        // 10: материал меша печётся в шапку артефакта, префаб-артефакт пишет `model`.
        // 11: версия самого префаб-артефакта поднята до 6 (в 10 она осталась 5).
        // 12: `model.material` — строка, а не обёртка `MaterialRef`; версия префаба 7.
        // 13: корни модели поворачиваются в Z-up движка по `settings.up_axis`.
        // 14: префаб-артефакт пишется в формате ECS-шаблона (`EcsIO::TEMPLATE_VERSION` = 2):
        //     `components[]` с `Name`/`Transform`/`ModelRender`, а не старый `localId/tag/model`.
        // 15: материал несёт `metallic_roughness_map` (G — roughness, B — metallic), без
        //     него glTF-дефолты 1.0/1.0 делали любой материал полностью шершавым металлом.
        // 16: `Skeleton.joint_count` берётся из скина, который назвал ноду корнем, а не из
        //     собственного `node.skin` (у корня скелета его нет, и счётчик был нулевым).
        // 17: кости переставлены в bind-позу из `inverseBindMatrices`: поза нод в файле от неё
        //     отличается, и скелет/палитра расходились с мешем.
        // 18: клипы анимации пекутся в артефакт `AnimBinary`, его id — в компоненте `Skeleton`.
        // 19: клипы действительно пекутся: в 18 счётчик элементов аксессора сравнивался с
        //     `ключи × компоненты`, и любой канал отбрасывался, а артефакт не появлялся вовсе.
        //     Версия поднята, чтобы дерево, уже импортированное 18-й, переимпортировалось:
        //     в его штампе артефакта `.anim` нет, и `AllArtifactsExist` его не заметит.
        // 20: `Skeleton.model` — guid модели: клип-артефакт адресуется путём от него, а кости
        //     ссылки на модель не хранят.
        // 21: это поле наконец заполняется: `ModelAssetMap::main_guid` никто не ставил, и все
        //     карты моделей (артефакт 10) и корни ригов писали нули.
        // 22: клипы — runtime-артефакт (едут в пак, адресуются `Skeleton.clips`), поэтому
        //     `Skeleton.model` больше не нужен и убран.
        // 23: id клип-артефакта пишется в `sub_assets` меты. В 22 он попадал только в штамп,
        //     а реестр на холодном старте читает мету, поэтому после перезапуска
        //     `Skeleton.clips` был неизвестен и клипы не грузились.
        // 24: компонент имени сущности переименован из `Tag` в `Name`; старые префаб-артефакты
        //     не прочитались бы (в них записан `Tag`), поэтому модели переимпортируются.
        return 24;
    }

    [[nodiscard]] tryengine::async::Task<ImportResult> Import(ImportContext ctx) const override;

    [[nodiscard]] bool ValidateMeta(eastl::span<const uint8_t> meta_bytes) const override {
        return ValidateAssetMeta<GltfImportSettings>(meta_bytes);
    }

private:
    const char* importer_name_ = "GltfImporter";

    // NOTE: was previously declared as `AssetMeta<GltfImportSettings> GltfImporter::GenerateDefaultMeta() const;`
    // A class-scope qualifier (`GltfImporter::`) is not legal on a member declared inside its own
    // class body - that only belongs on the out-of-line definition in the .cpp file.
    [[nodiscard]] AssetMeta<GltfImportSettings> GenerateDefaultMeta() const;
};
}  // namespace tryeditor