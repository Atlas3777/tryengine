#pragma once

#include <EASTL/string.h>
#include <EASTL/vector.h>
#include <cstdint>

#include "AssetCatalog.hpp"

namespace tryengine::resources {

// uid -> авторский путь. Метаданные: идентичность — uid, но игре иногда нужно найти
// чанк по пути, названному кодом (базовый материал UI — фиксированный константный путь).
struct AssetPakContentPath {
    uint64_t uid = 0;
    eastl::string path;
};

// Собранный бандл. Пак — единственная рантайм-форма бандла: он несёт чанки ресурсов,
// тексты документов и каталог имён. Отдельного манифеста `.bundle` в рантайме нет.
struct AssetPak {
    // Имя бандла. По нему пак ищется в `bundles/` и по нему же на него ссылаются
    // `requires` других бандлов.
    eastl::string name;
    // Имена родительских бандлов. Порядок не важен: сборка и монтирование строят DAG.
    eastl::vector<eastl::string> requires_bundles;
    // Виртуальный путь -> (вид, uid). Вид выводится сборкой из расширения источника.
    eastl::vector<AssetCatalogEntry> catalog;

    eastl::vector<uint64_t> meshes;
    eastl::vector<uint64_t> shaders;
    eastl::vector<uint64_t> textures;
    eastl::vector<uint64_t> mats;
    // Baked FontBinary artifacts (one per .ttf asset). The layout is guid -> bytes like any
    // other artifact, so the pak format itself does not grow a new concept.
    eastl::vector<uint64_t> fonts;
    //! Baked animation clips (`Anim` artifacts). The pak layout is guid -> bytes for every kind,
    //! so a clip needs no new concept in the format, only its bytes here.
    eastl::vector<uint64_t> clips;

    eastl::vector<eastl::vector<uint8_t>> meshes_data;
    eastl::vector<eastl::vector<uint8_t>> shaders_data;
    eastl::vector<eastl::vector<uint8_t>> textures_data;
    eastl::vector<eastl::vector<uint8_t>> mats_data;
    eastl::vector<eastl::vector<uint8_t>> fonts_data;
    eastl::vector<eastl::vector<uint8_t>> clips_data;

    // Content-файлы (scenes, prefabs): id — uid из `<файл>.uid`, данные — сам текст.
    eastl::vector<uint64_t> contents;
    eastl::vector<eastl::vector<uint8_t>> contents_data;

    // uid -> путь для чанков всех видов. Не участвует в поиске по uid; нужен, чтобы код,
    // который всё ещё называет файл путём, нашёл его в паке.
    eastl::vector<AssetPakContentPath> paths;
};

}  // namespace tryengine::resources
