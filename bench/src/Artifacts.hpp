#pragma once

#include <EASTL/string_view.h>
#include <cstdint>

namespace tryengine::resources {
class AssetRegistry;
}

namespace trybench {

//! Регистрирует испечённые артефакты одного корня раскладки `<root>/runtime/<uid>/<file>`.
//!
//! Импортёр пишет эту раскладку, а редактор регистрирует файлы по мере импорта — поэтому
//! редакторская сессия всегда знает карту `uid -> путь`. Хост без редактора (бенчмарк)
//! имеет только файлы на диске, и без этой карты не может запросить меш, материал, шейдер
//! или клип по uid. `<file>` — `0` для основного uid артефакта, иначе uid суб-ассета
//! (например, клипы скелета). Домен `editor/` не регистрируется: в нём документы редактора,
//! и ни один рантайм-загрузчик не просит их по uid.
//!
//! Отсутствующий корень — не ошибка: в чекауте без проекта игры нет `game/artifacts`.
void RegisterArtifactDir(tryengine::resources::AssetRegistry& registry, eastl::string_view root);

//! Регистрирует авторитетные файлы одного корня (`game/content`, `game/data`,
//! `editor/assets`): путь -> uid из sidecar `<файл>.uid`, как это делает сканирование
//! редактора. Без него сцена, составленная в редакторе, не найдёт свои материалы и
//! документы в хосте без редактора. `.uid` и `.meta` — sidecar, а не ассеты.
//!
//! Отсутствующий корень — не ошибка.
void RegisterAuthoritativeDir(tryengine::resources::AssetRegistry& registry, eastl::string_view root);

}  // namespace trybench
