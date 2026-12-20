# ECS — дизайн интерфейса (v3, реализация в движке)

Статус: **внедрено в движок**. Модули — `engine_source/daslang/ecs/Ecs.das` (`tryengine/ecs/Ecs`,
хранилище), `EcsMacros.das` (`tryengine/ecs/EcsMacros`: `[Component]`, `[Script]`, `[Relationship]`,
`query`, `[system]`, каталог компонентов) и `EcsIO.das` (`tryengine/ecs/EcsIO`: текст сцен и
префабов). Типизированные архетипы, `Entity = index + generation` (надгробие — смена
поколения), скрипт — handle + методы, **каждое поле скрипта — отдельный компонент**, а
`self.field` не компилируется. `[reads]`/`[writes]` — заглушки для будущего планировщика.
DECS в базе не используется и из движка удалён.

Цель та же: **игровая логика пишется как ООП, а данные и связи хранятся как ECS-база**.
Но ООП теперь — это скрипт: единица приватной логики и приватных данных, которую можно
навесить на сущность. Общие данные — отдельно, их видят все.

---

## 0. Что изменилось после обсуждения

| Было в v1 | Стало в v2 | Стало в v3 |
| --- | --- | --- |
| класс = сущность, поля = один компонент | сущность — хост; **скрипт** = класс с приватными полями-компонентами |
| общие компоненты не выделены | **shared**-компоненты (Transform, Health) отдельно от приватных полей скрипта |
| один класс на объект | **несколько скриптов на сущности** (дверь + оружие, машина едет + летит) |
| доступ к чужим данным не описан | `get(other, type<T>)`, приватное поле скрипта — тоже компонент |
| `[system] def F() { ecs_query() ... }` | `[system] def F(eid, t : Transform)` — аргументы и есть запрос, без обёртки |
| компоненты только POD | **строки и массивы разрешены**, с хуками хранения и сериализации |
| C++-стиль `add<T>(e)`, `spawn<Door>()` | generic выводится из значения; тип без значения — тег `type<T>` |

| v2 | v3 |
| --- | --- |
| состояние скрипта — один компонент (или опция per-field) | **каждое поле — отдельный компонент** `Door__open`; у скрипта данных нет |
| `Door` — компонент, `self.open` — обычное поле | `Door` — handle + методы; поля удалены, `self.open` — ошибка компиляции |
| entity = id (+gen в планах) | `Entity` = index + generation в `uint64`, слот переиспользуется с новым поколением |
| хранение: DECS/таблицы пробника | типизированные архетипы `ecs` |
| доступ не описан | `[reads]`/`[writes]` на скрипте и `[system]` — валидируются, списки имён генерируются |

---

## 1. Модель

### 1.1 Мир — общая база

`World` — это таблицы компонентов и рёбер-отношений. Кто угодно кладёт, кто угодно читает:
система, скрипт, редактор, сеть, отладчик. Владения нет, есть схема и типы.

```das
[Component]
struct Transform {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    scale    : float3 = float3(1.0f, 1.0f, 1.0f)
}

[Component]
struct Health {
    hp  : int = 100
    max : int = 100
}
```

Компонент — **тип**; один экземпляр на сущность. Строк-имён нет: опечатка в запросе — ошибка
компиляции, а не «ноль сущностей».

### 1.2 Сущность — хост

Сущность — id + набор общих компонентов + набор **скриптов**.

```das
let door = spawn()
add(door, Transform(position = float3(10.0f, 0.0f, 0.0f)))
add(door, Health(hp = 100))
attach(door, type<Door>)        // скрипт: приватные поля + обработчики
attach(door, type<Weapon>)      // ещё один скрипт на той же сущности
```

«Дверь, которая открывается и стреляет» — это одна сущность с двумя скриптами. Не наследование,
а композиция: `Door` умеет открываться, `Weapon` — стрелять, общие `Transform`/`Health` — у
обоих. «Машина, которая едет и летит» — `Drive` + `Fly` на одной сущности (или один `Vehicle`
с компонентом `Mode` и двумя ветками поведения).

### 1.3 Скрипт — типизированный миксин

```das
[Script, uses(trans = Transform, health = Health)]
struct Door {
    // Это не поля структуры, а отдельные компоненты Door__open / Door__locked.
    // [Script] удаляет их из struct: self.open не скомпилируется.
    open   : bool = false
    locked : bool = true

    [on(Interact)]
    def OnInteract(ev : Interact) {
        if (entity.locked) { return }
        entity.open := true
        entity.trans.position := float3(1.0, 2.0, 3.0)
    }
}
```

Что делает `[Script]`:

* на каждое поле создаёт отдельный компонент `Door__open` с одним полем `value : <тип>`;
* удаляет поле из структуры; в структуре остаются только `entity : Ref(type<Door>)` и методы;
* генерирует `operator . open` на `Ref(type<Door>)` и `AttachDoor` / `DetachDoor`.

`entity` — handle `Ref(type<Door>)`, внутри `Entity` = `index + generation` в `uint64`
(8 байт). Он **не хранится в мире**: `Door` — не компонент, handle живёт на стеке, а
состояние лежит в `Door__open`, `Door__locked`, ....

* **Рантайм-объекта нет.** Поля — отдельные компоненты, handle — 8 байт id+gen.
* **`self` — только переносчик handle.** `self.open` не существует как поле, поэтому
  компилятор его отвергает; проверка встроена в модель, а не в lint.
* **`entity.open`** читает/пишет компонент `Door__open`; `entity.trans` — общий `Transform`
  через `[uses]`.
* **`AttachDoor`** добавляет все поля-компоненты, **`DetachDoor`** снимает.
* Один экземпляр скрипта на тип на сущность; несколько разных — норма.

### 1.4 Почему не «сущность = скрипт»

Потому что дверь-оружие и машина-самолёт — это несколько поведений на одном id. Если
сущность = скрипт, каждое поведение — отдельная сущность, и появляется третья, которая их
связывает; общие `Transform`/`Health` приходится дублировать или синхронизировать. Хост +
скрипты даёт композицию бесплатно: `attach(door, type<Door>)`, `attach(door, type<Weapon>)`.

---

## 2. Данные

### 2.1 Компоненты

```das
[Component]
struct Threat {
    nearest  : Entity = ECS_NULL_ENTITY
    distance : float  = 1.0e9
}

[Component]
struct Aim {
    target : Entity = ECS_NULL_ENTITY
}
```

* `[Component]` регистрирует тип: стабильный id, имя для редактора, writer для сцен, схему
  для Inspector, hash для сети.
* **`OnSet`/`changed` нет.** Реакция — только событие (`[on(Event)]`). Компонент — данные;
  кто и когда их меняет, решает система и явно шлёт событие, если это нужно другим.
* **POD и не-POD.** Разрешены `string`, `array<T>`, вложенные структуры. POD хранится
  байтами и мигрирует `memcpy`; не-POD — через хуки типа (move/copy/destroy/serialize),
  см. §9. Компонент с массивом — это нормально для инвентаря, имени, лога квеста; для
  горячих компонентов (Transform, Velocity) — только POD.
* Хука компонента нет. Инвариант пишется в системе/методе, который меняет данные, или
  проверяется при чтении.

### 2.2 Отношения

Отношение — это **пара `(R, target)`**, как в flecs, а не компонент с полем `target`.
Пара — синтетический id архетипа:

```das
PairHash(rel, target) = mix(rel, target) | ECS_SYNTHETIC_BIT
```

Поэтому:

* одна сущность может иметь **сколько угодно целей** одного отношения, каждая цель — своя
  пара и своя колонка в архетипе;
* `has_pair` — это поиск колонки, а не скан строк;
* запрос `(R, target)` идёт по индексу `pair -> archetypes`, а не сравнивает `target`
  у каждой строки;
* в паре лежит полный `Entity` (index + generation), поэтому переиспользованный слот с
  новой генерацией не совпадёт со старой парой.

```das
[Relationship]
struct Likes {}                                  // тег, много целей

[Relationship]
struct Owns { count : int }                      // POD-данные на паре

[Relationship(transitive)]
struct LocatedIn {}                              // Manhattan -> New York -> USA

[Relationship(symmetric)]
struct Allies {}                                 // Bob <-> Alice

[Relationship(reflexive)]
struct IsA {}                                    // IsA(Tree, Tree) истинно без пары
```

Основной API (генерируется для каждого `[Relationship]`):

```das
AddPair(bob, Likes(), apple)                     // добавить/перезаписать пару
RemovePair(bob, Likes(), apple)
HasPair(bob, type<Likes>, apple)                 // O(1) по колонке
HasPairAny(bob, type<Likes>)
TargetOf(bob, type<Likes>)                       // первая цель или ECS_NULL_ENTITY
TargetsOf(bob, type<Likes>)                      // все цели одной сущности
var owned : Owns
if (GetPair(owner, type<Owns>, item, owned)) {   // данные пары
    // owned.count
}
```

Обратные запросы — по конкретной цели, по любой цели и по любой паре в цель:

```das
// все дети parent (встроенный ChildOf, 2.2.1)
ForEachChild(parent) $(child) {
    // child
}

// все цели Likes у всех сущностей; одна строка на пару
ForEachLikesAny() $(source, target) {
    // source имеет (Likes, target)
}

// данные пары в строке
ForEachOwns(item) $(source, value) {
    // value.count
}

// (*, target): любое отношение, ведущее в target; rel — hash типа отношения
ForEachPairTo(target) $(source, rel) {
    if (rel == Ecs::ecs_hash(type<Likes>)) { ... }
}

// generic-форма для конкретного типа, с учётом transitivity/reflexivity
ForEachRelation(type<ChildOf>, parent) $(eid, target) { ... }
let fans = relations_of(type<Likes>, apple)
```

Обычный запрос с парой — `query()`, а не отдельная `ForEach`-функция. Компоненты
привязываются **ссылками** на колонку (без копий), пара даёт `target` и `value`; для
компонентов с `[on_change]` дополнительно снимается старое значение и сравнивается
на выходе из строки:

### 2.2.1 Встроенная иерархия

`ChildOf` — не пример, а встроенное отношение ядра (`Ecs::ChildOf`): эксклюзивное,
ацикличное, `on_delete_target = "delete"`. Значение пары — индекс среди сиблингов
(`ChildOf.index`), поэтому порядок детей переживает миграцию, снапшот и восстановление без
отдельной side-table.

```das
AddChild(parent, child)          // пара (ChildOf, parent) + индекс в конце
RemoveChild(parent, child)
ParentOf(child)
ChildrenOf(parent)               // отсортированы по index
ChildIndexIn(parent, child)
MoveChild(parent, child, at)     // переставляет и перенумеровывает сиблингов
RootOf(e), DepthOf(e), IsDescendantOf(e, root)
AncestorsOf(e), DescendantsOf(root)
ForEachChild(parent) $(child) { }
ForEachAncestor(e) $(ancestor, depth) { }
ForEachDescendant(root) $(e, depth) { }   // BFS, дети в порядке index
```

Поиск вверх по цепочке (flecs `ecs_get_target_for`):

```das
let owner = GetTargetFor(e, ChildOfRel(), type<Transform>)  // ближайший предок с Transform
let same  = GetTargetFor(e, IsARel(), type<Health>)         // база IsA с Health
var t : Transform
if (TryGetComponent(owner, type<Transform>, t)) { ... }
var h : Health
if (TryGetInherited(e, type<Health>, h)) { ... }            // сам e или его IsA-база
```

`GetTargetFor` идёт BFS по всем целям отношения и включает стартовую сущность, поэтому
работает и для не-эксклюзивных отношений. Каскадное удаление — `on_delete_target =
"delete"`: `Destroy(parent)` рекурсивно удаляет поддерево.

### 2.2.2 Цели-типы и `oneof`

Цель обычной пары — живая сущность. Чтобы разрешить `(LockedBy, Door)`, как в flecs, тип
материализуется в стабильную сущность:

```das
let door = TypeEntity(type<Door>)   // один id на хэш типа, живёт до ecs_reset
AddPair(lock, LockedBy(), door)
HasPair(lock, type<LockedBy>, door)
```

`[Relationship(oneof)]` требует, чтобы цель была type-сущностью (проверка в `AddPair`).
Type-сущности нельзя уничтожать, `DeleteWith` их не трогает, `ecs_reset` очищает реестр.

### 2.2.3 Массовые операции

```das
RemoveAllOn(e, relHash)             // (rel, *) у одной сущности
RemoveAllPairsTo(relHash, target)   // все источники (rel, target)
RemoveAllPairs(relHash)             // (rel, *) по миру
DeleteWith(type<T>)                 // удалить всех с компонентом
DeleteWithScript(scriptHash)
RemoveAll(e)                        // снять все компоненты и пары, сущность жива
```

`RemoveAllPairs` собирает список пар до удаления: удаление меняет архетипы, а обход
`RelArchetypes` берёт снимок индекса. Симметричные отношения удаляют и обратную пару.

### 2.2.4 Префабы, `IsA` и `OnInstantiate`

Встроенные `IsA` (не эксклюзивное, `on_delete_target = "delete"`) и теги `Prefab`/`Final`.
Префаб — обычная сущность с тегом `Prefab`; инстанс получает `(IsA, prefab)`.

```das
let prefab = Spawn()
MarkPrefab(prefab)
// компоненты, скрипты, дети
let inst = Instantiate(prefab)
```

`Instantiate`:

* копирует цепочку `IsA` (дальние базы первыми, ближние перекрывают) и собственные
  компоненты префаба; `Prefab`/`Final`/`ChildOf`/`IsA` не копируются;
* уважает `[Component(on_instantiate = ...)]`: `copy` (по умолчанию), `dont_inherit`,
  `inherit` — не копируется и читается через `GetTargetFor`/`TryGetInherited`, в обычный
  `query()` не виден (как `up(IsA)` в flecs v4);
* рекурсивно инстансит детей префаба и строит такое же `ChildOf`-дерево;
* прикрепляет скрипты префаба по хэшу (`ScriptsOn` -> attach): маркеры, `uses`, порядок
  колбэков и `Ref`-поля работают на инстансе. Значения полей уже скопированы как
  компоненты, поэтому `Attach` их не перезаписывает; non-POD поля скриптов и общие non-POD
  компоненты копируются из side table (`Copy<S>` и `RegisterNonPod.copy`), а не теряются;
* подавляет pair-колбэки на время инстанса (как bulk-операции flecs): после спавна смотри
  `query()`, а не `[on_pair]`.

`InheritFrom(e, base)` добавляет `(IsA, base)` к живой сущности и добирает отсутствующие
компоненты; собственные компоненты `e` всегда выигрывают.

### 2.2.5 Bulk, `EcsRef`, статистика

```das
var eids <- BulkSpawn(1000)
BulkAdd(eids, type<Health>)       // одна миграция на исходный архетип
BulkRemove(eids, type<Health>)
SetVersion(e, generation)         // и MakeAlive(e)
var r <- MakeEcsRef(e, type<Health>)
var h = EcsRefGet(r, type<Health>)  // копия через кеш строки
EcsRefSet(r, type<Health>, h2)
let s = ecs_stats()
```

`BulkAdd`/`BulkRemove` группируют сущности по исходному архетипу, переносят все строки
одним проходом по колонкам и компактят источник; это одна миграция на архетип, а не N.
`EcsRef` кеширует `(archetype, row, column)` и версию мира: любое структурное изменение
поднимает версию, следующее чтение/запись переразрешает строку. Сырой указатель не
хранится — колонка растёт и переезжает. Геттер возвращает копию (daslang не даёт
связывать `var &` с результатом функции), запись — `EcsRefSet`.

### 2.2.6 Скрипты вместо flecs-метамодели

Скрипт — это и есть миксин, поэтому flecs-метамодель (отношение-сущность с чертами,
`IsA` как runtime-наследование, `up`/`cascade` в запросах) в ядро не входит. Что уже
покрыто:

| flecs | у нас |
| --- | --- |
| `IsA` + `OnInstantiate` | `[Script]` как миксин; `uses` — общий компонент; `Prefab`/`EntitySet` — шаблон контента |
| `With` | `Attach` добавляет поля и `uses`; реакция — `[on_pair]` |
| `Singleton` | один компонент на одной сущности; `uses` — общий на всех |
| `CanToggle` | флаг в скрипте + система/реакция; enable/disable в хранении нет |
| `Sparse`, `DontFragment` | архетипное хранение; политика хранения — не геймплей |
| `Trait`, `PairIsTag` | compile-time структура + `RelationshipOf` для интроспекции |
| `up(Rel)` / `cascade` в query | `ParentOf`/`GetTargetFor`/`ForEachDescendant`; обход — в системе, не в запросе |
| несколько pair-термов | два запроса/скрипт; добавить точечно, когда упрётся конкретная система |

Композиция скриптов — типизированная: `[Script]` генерирует перегрузки
`Attach(eid, type<S>)`, `Detach(eid, type<S>)`, `HasScript(eid, type<S>)` (и
`AttachScriptByHash`/`DetachScriptByHash` для кода, который знает только хэш). Поэтому
общий код не зависит от сгенерированных имён `AttachDoor`/`DetachDoor`.

Поэтому `IsA`/`Prefab`/`OnInstantiate` остаются экспериментом (проверка, что данные
переезжают и скрипты attach'атся), но **не** направлением контента: префаб в движке —
это `tryengine/world/Prefab` + `EntitySet` (скомпилированные байты + скрипты), а не runtime
`(IsA, base)`. `inherit` не развиваем: shared-состояние — это `uses`, per-instance —
копия при спавне. `ChildOf` остаётся, потому что это данные (трансформ-иерархия, UI).

```das
// все сущности с Transform и любым ChildOf
query() $(eid : Entity; t : Transform; childOf : Pair(type<ChildOf>)) {
    ...
}

// только (ChildOf, parent)
query(parent) $(eid : Entity; t : Transform; childOf : Pair(type<ChildOf>)) {
    ...
}

// пара с данными
query(item) $(eid : Entity; owns : Pair(type<Owns>)) {
    if (owns.value.count > 0) { ... }
}
```

Запрос поддерживает до четырёх компонентов и один pair-терм; не-POD компоненты в запрос
не входят (они в side table). `query()` сам открывает pass, поэтому `Destroy`/`AddPair`/
`add` внутри тела попадают в очередь и применяются на барьере.

Черты отношения:

| Черта | Поведение |
| --- | --- |
| `exclusive` | вторая цель заменяет первую (родитель, отряд, «один на сущность») |
| `symmetric` | `AddPair(X, R, Y)` добавляет и `(R, X)` на `Y`; удаление симметрично |
| `transitive` | запрос `(R, T)` возвращает и транзитивных предков; только для тегов |
| `reflexive` | `HasPair(X, R, X)` истинно без хранения пары |
| `acyclic` | `AddPair` паникует, если пара замыкает цикл; для `exclusive` — обход цепочки, иначе BFS |
| `on_delete_target = "remove"` | по умолчанию: при удалении цели пары снимаются, источники живы |
| `on_delete_target = "delete"` | при удалении цели источники удаляются рекурсивно (`ChildOf`) |
| `on_delete_target = "panic"` | удаление цели с живыми источниками — паника |

`on_delete_target` действует при `Ecs::Destroy(target)` (не при прямом
`Ecs::ecs_destroy`). Рекурсивное удаление защищено от циклов (`g_destroying`).

Индексы, которые ведутся вместе с архетипами:

* `pair -> archetypes` — точный запрос `(R, T)`;
* `rel -> archetypes` — `(R, *)` без перебора всех целей;
* `target -> pairs` — `(*, T)` и cleanup при удалении цели.

Индекс обновляется observer'ом `ecs_on_archetype`: новый архетип появляется при любой
миграции, включая добавление обычного компонента к сущности с парами. Поэтому пара не
теряется при `Attach`/`Detach`/`add`, а запрос не требует пересканирования мира.

Ограничения текущей формы:

* цель обычной пары — живая сущность (`AddPair` паникует на мёртвой цели); тип/компонент
  доступен через `TypeEntity` (2.2.2);
* данные пары — только POD; не-POD состояние отношения храни в обычном компоненте
  источника (`OwnsState`), иначе понадобится side table на пару;
* `OnDelete` для самого типа отношения не нужен: тип отношения — структура, а не сущность;
* `transitive`-запрос — BFS на каждый вызов, кеша замыкания нет;
* порядок сохраняется только у `ChildOf` (значение пары); у остальных отношений порядок —
  порядок hash'ей в архетипе;
* пары не входят в `[reads]`/`[writes]` планировщика: типы отношений валидируются, но
  конфликты пар пока не выводятся;
* `query()` — один pair-терм и до четырёх компонентов; несколько pair-термов и join по
  двум целям — следующий шаг;
* `ChildOf` встроен в ядро; остальные отношения объявляются `[Relationship]`;
* `inherit` не копирует компонент и не виден в обычном `query()` — нужен
  `GetTargetFor`/`TryGetInherited` (как `up(IsA)` в flecs v4);
* `Instantiate`/`BulkSpawn`/`BulkAdd` нельзя звать внутри pass; инстанс префаба не
  батчится (`InstantiateMany` — цикл), это следующий шаг.

### 2.3 Доступ

| Что | Чтение | Запись |
| --- | --- | --- |
| общий компонент у себя | `entity.trans.position` / `get(entity.eid, type<Transform>)` | `entity.trans.position := p` / `set` / `modify` |
| общий компонент у другого | `get(other, type<Transform>)` | `set(other, t)` (если это твоя зона) |
| своё приватное поле | `entity.open` | `entity.open := true` |
| чужое приватное поле | `get(other, type<Door__open>)` | только через методы скрипта (конвенция) |
| пара | `TargetOf(eid, type<ChildOf>)`, `TargetsOf(eid, type<R>)`, `relations_of(type<R>, target)` | `AddPair(eid, Activates(), door)` / `RemovePair` |

Правка на месте — `modify(eid, type<T>) $(var t) { ... }`; для приватного поля скрипта то же
самое, тип поля известен макросу.

### 2.4 Ресурсы: общие данные вне сущности

Не всё общее живёт на сущности. `Time`, `Input`, настройки, состояние UI — это **ресурсы**:
один экземпляр на мир, без entity-адреса. Это тот самый «shared data вне entity», который
есть в Overwatch (синглтоны, ~40% компонентов).

```das
[resource]
struct TimeState {
    dt    : float = 0.0
    frame : int   = 0
}

[resource]
struct InputState {
    clicked : bool   = false
    mouse   : float2 = float2(0.0f, 0.0f)
}

let t = world.resource(type<TimeState>)
let i = world.resource(type<InputState>)
```

* Ресурс — типизированный, один на мир, наблюдаемый/сериализуемый как компонент.
* Ресурсы — это не «глобальные переменные»: доступ типизирован, запись идёт через
  `set`/`modify`, мир можно снапшотить/подменить (тесты, реплей, сервер+клиент).
* Скрипт читает ресурс через `world.resource(type<TimeState>)`; `uses` — это про
  компоненты на сущности, для ресурсов он не нужен.
* Игровые данные, которые нужны нескольким сущностям (например, «дверь открыта»), — не
  ресурс, а общий компонент/пара на конкретной сущности: ресурс — это глобальное
  окружение, а не разделяемое состояние объектов.

### 2.5 Generic-стиль API

Дженерики daslang выводятся из значений; тип без значения передаётся тегом `type<T>`:

```das
add(door, Health(hp = 100))                 // тип из значения
set_if_changed(eid, Threat(...))            // тип из значения
emit(door, Interact(actor = player))        // тип события из значения
AddPair(button, Activates(), door)         // тип отношения из значения

get(door, type<Transform>)                  // тип без значения — тег
has(door, type<Health>)                     // тип без значения — тег
attach(door, type<Door>)                    // тип скрипта — тег
TargetsOf(button, type<Activates>)           // все цели отношения
```

`foo<T>(...)` — только у `[type_function]`; в API ECS его нет. Внутри generic-ядра вызовы
пользовательских перегрузок (`writer`, `==`, `clone`, `move`, хук компонента) идут через
`_::`: без префикса резолвится модуль ядра, и перегрузка компонента не находится (так уже
сделаны `:=` и `delete`). Это записано в `AGENTS.md`, §6.

### 2.6 Прокси компонента: `Ref(type<T>)`

Прокси — это **шаблонная структура** с `eid` и фантомным параметром типа, а не скрытый
typedef. Тип виден в коде в каждом месте, где им пользуются:

```das
// module ecs_ref — отдельный модуль: макрос нельзя использовать в модуле, где он объявлен
require daslib/typemacro_boost

[template_structure(T), safe_when_uninitialized]
struct template Ref {
    eid : Entity
}
```

Операторы на конкретную инстанциацию объявляются рядом с компонентом:

```das
def operator . position (r : Ref(type<Transform>)) : float3 {
    return get(r.eid, type<Transform>).position
}
def operator . position := (r : Ref(type<Transform>); v : float3) {
    modify(r.eid, type<Transform>) $(var t) { t.position = v }
}
// ... rotation, scale — по одному operator на поле

// генерируется из [Script, uses(trans = Transform)], руками не пишешь:
def operator . trans (entity : Ref(type<Door>)) : Ref(type<Transform>) => MakeRef(entity.eid, type<Transform>)
```

В реализации на `ecs` тела этих операторов — `ecs_get_into` / `ecs_add_any`; `get` и
`modify` здесь — форма API, а не конкретные имена. `Ref` хранит `Entity` = index + generation
(8 байт), поэтому переживает миграцию архетипа.

`operator . field :=` — настоящая computed property в daslang, не выдумка: чтение и запись
компилируются в разные функции (`.<field>` и `<field>clone`). Но у сгенерированного
сеттера **нельзя** ставить `auto` в тип значения: `def operator . x := (r : R; v : auto)`
ломает присваивание (`can only clone to a reference`). Тип поля должен быть конкретным,
поэтому `[Component]` берёт `fld._type`; для поля с выводимым типом аксессор генерируется
в `patch`, а не в `apply`.

`MakeRef` — генерик-хелпер (в шаблонной структуре методы не работают, проверено):

```das
// type<auto(TT)> связывает TT как `T const` — const надо снять явно
def MakeRef(eid : Entity; t : type<auto(TT)>) : Ref(type<TT -const>) {
    var r : Ref(type<TT -const>) = default<Ref(type<TT -const>)>
    r.eid = eid
    return r
}
```

* `entity.trans.position` — чтение; `entity.trans.position := p` — запись через `modify`.
  Событий из записи нет: если изменение важно, его шлёт тот, кто пишет.
* **Один `Ref` на все компоненты**, а не по структуре на компонент; операторы — по одному
  на поле компонента, их генерирует `[Component]`. Тип в сигнатурах явный:
  `Ref(type<Transform>)`, без «появится после компиляции».
* Цена: мономорфизация — на каждую инстанциацию `Ref(type<T>)` компилятор клонирует
  структуру; на десятки компонентов это десятки крошечных структур, не страшно, но
  компиляция не бесплатна.
* Ограничения `[template_structure]`: макрос нельзя использовать в модуле, где объявлен
  (поэтому `ecs_ref` — отдельный модуль); методы внутри шаблона не работают, только
  свободные функции/операторы; создание — через `default` + `eid` или `MakeRef`.
* В сигнатуре метода `def M(e : Ref(type<Door>))` компилятор отвечает
  `generic function can't be a member of a class`: тип-макрос делает метод дженериком.
  Внутри скрипта это не нужно: `[Script]` добавляет поле `entity`, и `def OnInteract(ev)`
  пользуется им как обычным полем. `typedef DoorRef = Ref(type<Door>)` нужен только для
  внешних свободных функций над хэндлом.
* Лёгкая альтернатива, если мономорфизация мешает: `typedef distinct TransformRef = Entity`
  + те же операторы. Меньше кода, но имя типа скрыто в кодогенерации — то, что тебе не
  понравилось.
* Почему не `def GetTrans() : Transform&`: возврат ссылки требует `unsafe`, запись через
  неё не порождает событий, а сама ссылка инвалидируется, когда архетип мигрирует
  (`add`/`remove` компонента переносит строку). Прокси хранит `Entity`, а он стабилен.
* Но прокси — для игровой логики, не для горячего тикера: каждое поле — отдельный `get` или
  `modify` (чтение-изменение-запись). В системе, которая гонит 100k сущностей, бери
  `var`-вью запроса, а не прокси.

### 2.7 Реестр из тегов, а не из N вставок

Сейчас каждый `%ecs`/`[Component]` генерирует `[init]`, который кладёт запись в словарь.
Вместо этого — **наша аннотация на структуре + один проход**. `tag_structure` наружу не
торчит: либо наш макрос сам навешивает его внутри, либо проход ищет наши имена.

```das
[Component]
struct Health { hp : int; max : int }

[Relationship(exclusive, acyclic, on_delete_target = "delete")]
struct ChildOf {}

[Event]
struct Interact { actor : Entity = ECS_NULL_ENTITY }

[Script, uses(trans = Transform)]
struct Door { ... }
```

Проход (проверено: `[lint_macro]` видит структуры и их аннотации; глобальный
`[global_lint_macro]` в быстром тесте не сработал — его регистрацию надо отладить):

```das
[lint_macro]
class CollectComponents : AstPassMacro {
    def override apply(prog : ProgramPtr; mod : Module?) : bool {
        for_each_structure(mod) $(st) {
            for (ann in st.annotations) {
                let n = ann.annotation.name
                if (n == "Component" || n == "Relationship" || n == "Event" || n == "Script") {
                    // registry / validation
                }
            }
        }
        return true
    }
}
```

* Реестр собирается из AST, а не из сгенерированных вставок: нечему разъезжаться с
  объявлениями, нет порядка инициализации и дублей.
* Один проход заодно валидирует: у `Component` есть writer/Ref-операторы, у
  `Relationship` — черты, у `Script` — уникальные поля.
* Опечатка в имени аннотации — ошибка компиляции (`annotation not found`), а не молча
  новый тег: наши имена фиксированы, `tag_structure` остаётся внутренним механизмом.
* Кодогенерация остаётся на структуре: `[Component]` генерирует `Ref`-операторы,
  `uses` — аксессоры (не `[Script]`: соседние аннотации в `apply` не видны, §16). Проход —
  только discovery/validation/registry; добавлять функции в late-проходе нельзя.
* Глобальный проход по всем модулям — `program_for_each_module(prog) $(m) { for_each_structure(m) ... }`;
  если `[global_lint_macro]` не заведётся, тот же проход делается per-module и эмитит
  один init на модуль.

---

## 3. Скрипты

### 3.1 Поля → компоненты

Каждое поле скрипта — **отдельный компонент** `Type__field` с одним полем `value`.
Для `Door` это `Door__open`, `Door__locked`. Поэтому:

* поле видно запросам, сериализации, редактору и сети как обычный компонент;
* чужой скрипт может прочитать `get(entity, type<Door__open>)`;
* `AttachDoor` добавляет все поля сразу — один набор компонентов на скрипт;
* у каждого поля свои флаги компонента (`transient` и т.п.).
* поле с `string`/`array`/`table` — не-POD: его `Door__field` живёт в типизированной
  side table (§9), а не в колонке архетипа; для запросов систем оно пока не видно.

Цена — N компонентов на скрипт: `attach` делает N добавлений (N миграций), а новое поле
меняет архетип. Для десятка полей это заметно; поэтому в `ecs` миграция — 75-100 нс, и
`attach` должен идти через структурную очередь/батч, а не по одному в горячем кадре.

Поле **удаляется** из `struct` после генерации компонента: `self.open` перестаёт
компилироваться (§1.3), а доступ идёт через `entity.open`.

### 3.2 Общие компоненты: `uses` на скрипте + сгенерированные аксессоры

Пишешь одну аннотацию на скрипт:

```das
[Script, uses(trans = Transform, health = Health)]
struct Door {
    open : bool = false
}
```

Макрос генерирует аксессоры — длинные сигнатуры остаются в сгенерированном коде, не в
твоём:

```das
def operator . trans (entity : Ref(type<Door>)) : Ref(type<Transform>) => MakeRef(entity.eid, type<Transform>)
def operator . health    (entity : Ref(type<Door>)) : Ref(type<Health>)    => MakeRef(entity.eid, type<Health>)
```

Использование:

```das
entity.trans.position := p
entity.health.hp := 50
```

* `uses(alias = T)` — декларация: `attach` добавляет отсутствующий `T` с дефолтом и показывает
  зависимость инструментам/планировщику. **Аксессор генерирует сам `uses`**, а не `[Script]`:
  `st.annotations` в `apply` пуст, соседнюю аннотацию не видно (проверено). Порядок
  `[Script, uses(...)]` при этом не важен — обе добавляют функции в один модуль.
* Сгенерированный `operator .` работает как computed property: `entity.trans` — это
  `Ref(type<T>)`, `entity.trans.position` — чтение, `:=` — запись через `modify`.
* Если нужен метод, макрос может сгенерировать и `GetTrans()`; `entity.GetTrans().position`
  эквивалентно `entity.trans.position`.
* Ручной геттер — только для нестандартного (например, read-only value):
  `def GetTransValue() => get(entity.eid, type<Transform>)`. Возвращаемый тип выводится,
  но `type<T>` в теле остаётся — поэтому для обычного доступа его генерируют.
* `Ref` — один шаблон на все компоненты; операторы на поля генерирует `[Component]`
  (по два на поле, §2.6). `type<T>` в игровом коде не пишешь: он внутри сгенерированных
  функций.
* Сгенерированные аксессоры помечаются `[inline]`: накладные расходы — это `get`/`modify`
  (поиск сущности/колонки), а не вызовы. Если профиль покажет, что цепочка горячая, есть
  два хода: `pin`-аксессор, который резолвит колонку один раз на область (не переживает
  миграцию), или система с `var`-вью. Пока не усложняем.
* Если нужно только чтение, можно вернуть значение напрямую; тогда запись в поле
  потеряется — для записи `set`/`modify`/прокси.
* **Скрипт — `struct`, не `class`.** В daslang `class` — ссылочный тип (локальная переменная
  требует `unsafe`), и таблица хранит значение, а не ссылку. `struct` с методами хранится
  нормально (проверено). Метод с параметром `Ref(type<Door>)` компилятор отвергает
  (`generic function can't be a member of a class`), но обработчик пишется без параметра:
  `[Script]` добавляет поле `entity`, и `def OnInteract(ev)` работает прямо в теле структуры.

### 3.2.1 Почему это не «var bag» Overwatch

Приватные поля — **компоненты в том же мире**, а не словарь `id -> union` сбоку:

* у поля есть тип, имя и стабильный id; его видит реестр, Inspector, сериализация, сеть;
* его можно запросить обычным компонентным запросом;
* оно мигрирует/снапшотится вместе с остальными компонентами;
* «приватность» — конвенция «пишет владелец», а не физическая изоляция.

Overwatch-овский `StateScriptVarBag` — наоборот: невидим для ECS, реплицируется своим
синхронизатором, без типов полей. Мы этот слой не строим.

### 3.3 Жизненный цикл

| Событие | Когда |
| --- | --- |
| `[on_attach]` | поля и маркер скрипта уже добавлены, обработчики зарегистрированы |
| `[on_detach]` | до снятия полей; уборка (остановить задачи, снять подписки) |
| `[on(Event)]` | событие пришло на сущность, пока скрипт навешен |

`attach` не перезаписывает поля, которые уже есть (значения из префаба/сцены сохраняются),
и добавляет только отсутствующие. `detach` снимает поля, маркер и подписки; задачи скрипта
отменяются с `on_cancel`.

Внутри `[Script]` методы и обработчики получают `entity` неявно (`entity : DoorRef`); снаружи
скрипта обработчик принимает первым параметром хэндл: `def OnInteract(door : Door, ...)`.

### 3.4 Несколько скриптов

```das
let turret = spawn()
attach(turret, type<Door>)       // открывается по Interact
attach(turret, type<Weapon>)     // стреляет по Threat
add(turret, Transform(...))
add(turret, Health(hp = 200))
```

Состояния скриптов лежат в разных компонентах (`Door`, `Weapon`) и не конфликтуют;
при per-field это `Door.open`, `Weapon.cooldown` (§3.1).
Обработчики обоих скриптов активны одновременно; порядок обработчиков одного события —
порядок `attach` (в префабе/сцене он фиксирован), поэтому детерминирован. Общие данные
(`Transform`, `Health`) — одни на сущность.

Комбинации скриптов — это архетипы. Если разных комбинаций станет слишком много (взрыв
архетипов), альтернатива — один компонент на скрипт вместо поля-компонента: реактивность
тогда по скрипту, а не по полю (§14).

Один экземпляр одного типа скрипта на сущность — это решение, не ограничение. Нужны два
одинаковых (два оружия) — две дочерние сущности.

### 3.5 Чужие поля

Три способа, по убыванию связности:

1. **Общий компонент.** Данные, которые нужны нескольким скриптам, выносятся в shared
   (`Threat`, `Health`, `Mode`) — тогда все читают одно.
2. **Событие.** Скрипт не читает чужое поле, а получает событие (`emit(door, OpenRequest(...))`).
3. **Прямое чтение поля.** `get(other, type<Door__open>)`. Это разрешено, но это
   связность: поле становится частью контракта. Использовать точечно.

### 3.6 Скрипт в документе: блок с полями

Компонент — это структура, имени у него нет; `%ecs~("name", type<T>)` не используется.
Скрипт в сцене/префабе — блок с полями, а не набор сгенерированных `S__field`:

```text
script Door {
    open: true
    locked: false
    title: "front door"
    tags: ["a", "b"]
}
```

`[Script]` генерирует `Door__Data` (исходные поля, без `entity` и методов) и пару:

```das
var block <- SaveDoor(eid)      // Door__Data
LoadDoor(eid, block)            // AttachDoor + запись полей
```

* `Save` читает поля в `Door__Data`; `Load` сначала `Attach<S>` (маркер, дефолты, `uses`),
  затем пишет значения. Для non-POD полей используется сгенерированный setter: getter
  возвращает копию, и `s.field := ...` писал бы в неё;
* маркеры и `S__field`-компоненты в документ не попадают — это внутренности скрипта;
* порядок скриптов в файле = порядок `Attach`, он важен для колбэков;
* `ScriptRecord.data_name`/`data_hash` дают документу имя блока и тип данных;
* `uses`-компоненты — обычные компоненты узла, не часть блока; `WorldTransform`/
  `PhysicsBody` transient и не пишутся.

### 3.7 Сцена и префаб — один формат

Документ — дерево узлов в pre-order: `parent` (локальный индекс), компоненты по имени
структуры, блоки скриптов. Сцена и префаб — один шаблон; разница только в том, что префаб
помечается `Prefab` и может быть инстансирован через `IsA`, а сцена применяется к миру.
Спавн — `BulkSpawn` + байты компонентов по хэшу типа + `ChildOf` + `Attach` скриптов;
`WorldTransform` считает система после спавна. `Relationship` с `first_child/prev/next` не
нужен: родитель и порядок — в паре `ChildOf` и её значении `index`.

Шаблон — это план спавна, а не документ и не макрос: `EcsTemplate`/`EcsTemplateNode` —
обычные структуры с массивами замыканий. `[Component]` генерирует
`Add<T>ToTemplate`/`Capture<T>ToTemplate`, `[Script]` — `Add<S>ToTemplate` и захват блока
через `Save<S>`. Поэтому отдельный `EcsTemplate`-макрос не нужен.

```das
var tpl <- EcsTemplate()
let parent = AddTemplateNode(tpl)
AddTransformToTemplate(tpl, parent, Transform(...))
let child = AddTemplateNode(tpl, parent)
AddDoorToTemplate(tpl, child, doorData)
var ids <- SpawnTemplate(tpl)          // BulkSpawn-подобный проход + ChildOf
var copy <- CaptureTemplate(ids[0])    // обратно в план: компоненты + блоки скриптов
```

`SpawnTemplate` создаёт все сущности, пишет компоненты и скрипты, затем связывает
`ChildOf`; pair-колбэки подавлены. `CaptureTemplate` обходит `ChildrenOf`, пишет
`parent` индексом, компоненты — в порядке архетипа, non-POD — через `g_nonpod`,
скрипты — в порядке attach.

Остальные отношения — хвостовой массив плана:

```das
struct EcsTemplateRelation {
    source : int      // индекс узла
    target : int      // индекс узла; forward references разрешены
    rel    : uint64   // хэш типа отношения
    stride : int      // размер POD-значения пары
    data   : array<uint8>
}
```

`[Relationship]` генерирует `Add<R>ToTemplate(t, source, target[, value])`. В документе это
секция `relations` после `nodes`; `parent` остаётся специальным полем, чтобы pre-order
создавал `ChildOf` одним проходом, а отношения разрешались вторым линейным проходом по
хвосту. `CaptureTemplate` собирает отношения, у которых цель внутри поддерева; внешние
цели (asset/type) — следующий шаг.

### 3.8 Текст сцены/префаба: CF только как транспорт

ConfigFormat — не модель сцены. В памяти сцена и префаб — это `EcsTemplate` (план
спавна). Текст читает и пишет только `EcsIO.das`, единственный модуль, который требует
ConfigFormat:

```
текст --ReadTemplate--> EcsTemplate --SpawnTemplate--> мир
мир   --WriteTemplate--> текст
```

Отдельного объекта-документа нет: `EcsTemplate` — то, что держит рантайм и что получает
читатель. `[Component]`, `[Script]` и `[Relationship]` в своём `[init]` регистрируют две
стороны: `read` (CF-узел → значение в план) и `write` (живая сущность → текст значения).
Слой формата называет тип именем блока и передаёт значение типизированному reader'у, а сам
структуру не разбирает.

Формат типизирован: имя блока компонента/скрипта/связи — это и есть тип. Отдельного
`type: string` нет: зарегистрированный читатель уже знает структуру на компиляции, а имя
служит ключом в реестре. ConfigFormat разрешает опустить `: Type`, когда значение —
объект, и разрешает такое поле элементом массива.

```
version: u32 = 2
kind: string = "scene"
name: string = "test"
nodes: Node[] = [
    {
        components: Component[] = [
            Transform = {
                position: f32x3 = [1 2 3]
            }
        ]
        scripts: Script[] = [
            Door = {
                open: bool = true
            }
        ]
    }
]
relations: Relation[] = [
    {
        source: i32 = 0
        target: i32 = 1
        Owns = {
            count: i32 = 3
        }
    }
]
```

* `Node`, `Component[]`, `Script[]`, `Relation[]` — контейнеры; `Transform`, `Door`,
  `Owns` — настоящие имена структур. Тип известен в точке генерации, поэтому fallback-имена
  движка в файл не попадают;
* тег-отношение пишет пустой объект (`Likes = {}`);
* `prefab: u64` — uid документа-префаба: узел становится корнем его инстанса, а свои
  компоненты узла применяются поверх как оверрайды. Капчур пишет ссылку и не спускается в
  развёрнутое поддерево, поэтому сцена не дублирует содержимое префаба. Вложенные префабы
  (префаб в префабе) разворачиваются рекурсивно; загрузчик ставит их документы в очередь
  по uid (число -> путь через `Assets::PathOf`), а сам спавн берёт шаблоны из кеша префабов;
* `overrides: Override[]` — правки дочерних узлов инстанса префаба. `path: i32[]` —
  путь индексов узлов от корня документа (через вложенные префабы); запись хранит только
  компоненты/скрипты, отличающиеся от базовых значений документа, плюс
  `removed_components`/`removed_scripts` для удалённых типов. Корневые оверрайды остаются
  в `components`/`scripts` самого узла, там же лежат их removal-списки. При спавне
  дочерние оверрайды применяются к развёрнутым сущностям по пути, а маркер
  `PrefabNode` связывает каждую развёрнутую сущность с документом и её путём.
  Форму иерархии по-прежнему задаёт документ: добавление/удаление целых дочерних сущностей
  инстанса пока не сериализуется, сцена хранит только правки значений существующих узлов;
* `parent` — локальный индекс узла, у корня поле отсутствует; читатель принимает индекс на
  любой узел, спавн всё равно создаёт сущности до связывания `ChildOf`;
* writer сортирует компоненты по имени, сохраняет порядок attach скриптов, экранирует
  строки; пустые `components`/`scripts` не пишет вовсе;
* `version` проверяется: документ другой версии отвергается, а не читается на угад.

Ограничения прототипа: отношения адресуют только узлы документа (`target` — индекс);
`Entity`-поля не сериализуются (ссылки только отношениями); незнакомый компонент, скрипт
или отношение — ошибка чтения, а не паника.

---

## 4. События и реактивность

```das
[Event]
struct Interact {
    actor : Entity = ECS_NULL_ENTITY
}

emit(door, Interact(actor = player))
```

* Тип события выводится из значения (`emit(e, Interact(...))`), не из явного `<Event>`.
* Событие адресовано сущности, доставляется на ближайшем sync point в порядке `(frame, seq)`,
  очередь ограничена.
* Событие из обработчика — на следующий sync point (двойной буфер, без каскадов и циклов).
* События не сохраняются в сцену; для сети — из ввода или потоком (позже).
* Очередь — один глобальный FIFO `EventRecord { event, eid, bytes }`; `emit` копирует
  событие в него, `FlushEvents()` доставляет в порядке `seq` и очищает. Событие из
  обработчика попадает в следующий flush. Лимит очереди и frame-номер — дальше.
* Событие должно быть POD: raw-очередь копирует байты, `string`/`array` в событии запрещены.

Два вида реакций: **явное событие** для действия/связи и **`[on_change(Component)]`**
для состояния (см. §4.1). Событие по-прежнему остаётся для случая, когда важен факт
«произошло», а не просто новое значение.

```das
[Event]
struct ThreatDetected {
    nearest  : Entity = ECS_NULL_ENTITY
    distance : float  = 0.0
}

[system]
def SenseThreats(eid : Entity; t : Transform) {
    let d = NearestEnemy(t.position)
    if (d.distance < 6.0) {
        set(eid, Threat(nearest = d.eid, distance = d.distance))
        emit(eid, ThreatDetected(nearest = d.eid, distance = d.distance))
    }
}

[Script]
struct Weapon {
    range    : float = 6.0
    cooldown : bool  = false

    [on(ThreatDetected)]
    def OnThreat(ev : ThreatDetected) {
        if (ev.distance > entity.range || entity.cooldown) { return }
        entity.cooldown := true
        emit(entity.eid, Fire(at = ev.nearest))
        Reload()                             // flow
    }

    [flow]
    def Reload() {
        wait(1.5)
        entity.cooldown := false
    }
}
```

Почему не `OnSet` на компоненте: хук платят все записи, даже когда никто не слушает.
`[on_change]` живёт на скрипте: есть подписчик — запись помечается, нет — только проверка.
Сенсор — система, она видит `Transform` и пишет `Threat`; если «увидел» важно как факт,
система шлёт `ThreatDetected`, и скрипт реагирует `[on(ThreatDetected)]`. Если важно только
новое значение `Health`, скрипт пишет `[on_change(Health)]`, и `emit` не нужен.

### 4.1 Скриптовый API реакций

`uses` не убирали: shared-компоненты, к которым скрипт обращается через `entity.trans` /
`entity.health`, по-прежнему объявляются на скрипте. Приватные поля (`open`, `locked`)
превращаются в компоненты автоматически; `uses` — только для общих.

```das
[Script, uses(trans = Transform, health = Health)]
struct Door {
    open   : bool = false
    locked : bool = true

    [on(OpenRequest)]
    def OnOpenRequest(ev : OpenRequest) { ... }

    [on_change(Health)]
    def OnHealth(h : Health) {
        // h — новое значение; подписка на изменение Health на этой сущности
    }
}
```

Реакции:

* `[on(Event)]` — явное событие; очередь, доставка на барьере, порядок `(frame, seq)`.
* `[on_change(Component)]` — автоматический трекинг записи компонента. Это **не**
  `[Component(on_set)]`: хука на компоненте нет, подписка живёт на скрипте. Запись через
  `set`/`modify`/`entity.field :=`/`QueryRowSet` помечает `(eid, hash)` dirty; если
  подписчиков нет — только проверка. На барьере dirty-записи схлопываются и вызываются в
  порядке attach скриптов. Аргумент — текущее значение; old не хранится.
* `[on_pair(ChildOf, added)]` / `[on_pair(ChildOf, removed)]` — изменение отношения.
  `PairEvent { source, target, rel }` приходит обеим сторонам; при каскадном `Destroy`
  умирающая сторона уведомлений не получает.

Порядок и обход:

* `ScriptsOn(eid)` возвращает скрипты в порядке `attach`; `Attach`/`Detach` ведут список,
  `Destroy` его чистит. Обработчики одного события и pair/change-колбэки идут по этому
  порядку, а не по порядку `[init]`.
* Системы скрипты по умолчанию **не** обходят: система — это запрос по компонентам.
  Если системе нужен скрипт, она берёт `ScriptsOn(eid)`.
* Порядок систем — порядок вызовов у вызывающего: реестра и фаз нет, и `[system]` не
  регистрирует ничего. Запрос системы идёт по архетипам/колонкам (кеш-локальность), а не в
  порядке attach; attach order — только для колбэков, где важна семантика.
* Публикация: `DispatchScripts()` → структурная очередь → attach → pair-колбэки →
  change-колбэки → события. `FlushEvents()` идёт последним; событие из обработчика ждёт
  следующий `DispatchScripts`. Колбэки выполняются в pass; их структурные изменения уходят
  в следующую публикацию, без каскада. Ни `query()`, ни система публикацию не запускают:
  применяют очередь (`ecs_commit`) и всё.

Реализовано: `ScriptsOn`/attach order, `[on_pair]`, `[on_change]` (POD, coalescing,
`memcmp`-отсев одинаковых записей), и `Attach` добавляет missing `uses`-компоненты
через `Ensure<Component>` (существующие значения не перезаписываются).
`on_change` не срабатывает на первый `add` компонента; каскадный `Destroy` подавляет
pair-колбэки. `[on_change]` для non-POD и `[on_add]`/`[on_remove]` пока нет.

---

## 5. Таймеры, твины, Flow

Два слоя поверх одного тика: `Schedule` (таймеры и твины) и `Flow` (линейный код с `wait`).
Оба хранят состояние в ECS-компонентах и двигаются одной функцией — `Schedule::Tick(dt)`,
которую fixed-цикл игры зовёт раз в тик.

### 5.1 Таймеры — `tryengine/ecs/Schedule`

| | |
| --- | --- |
| `Schedule::After(owner, seconds, type<T>)` | через `seconds` послать событие `T` на `owner`; заменяет прежний того же типа |
| `Schedule::Every(owner, seconds, type<T>)` | то же, повторяя |
| `Schedule::Cancel(owner, type<T>)` | отменить таймер типа `T` |
| `Schedule::CancelAll(owner)` | отменить все таймеры и твины владельца |
| `Schedule::Tick(dt)` | продвинуть таймеры и твины; один раз в fixed-тик |

Таймер — сущность с компонентом `Timer` и парой `(TimerOf, owner)`: `Destroy(owner)` сносит
его каскадом, снапшот его несёт. Сработка — событие, а не лямбда: хэш типа переживает hot
reload, лямбда нет.

### 5.2 Твины — `tryengine/ecs/Tweens`

| | |
| --- | --- |
| `Tween(owner, from, to, seconds, curve, id)` | интерполировать значение; возвращает `seconds`, чтобы `wait(...)` взял его без обёртки |
| `Schedule::FindTween(owner, id)` | сущность твина; значение лежит компонентом `TweenFloat` / `TweenFloat2` / `TweenFloat3` |
| `Schedule::Cancel(owner, id)` | досрочно прекратить один твин |
| `Schedule::kTweenLinear` / `EaseIn` / `EaseOut` / `EaseInOut` / `Smoothstep` | кривые |
| `[Tweened, Component] struct T { value : V }` | свой тип значения: `[Tweened]` добавляет `from/to/duration/elapsed/curve` и тикер; нужен `Lerp(a, b, t)` |

Твин — отдельная сущность с парой `(TweenOf, owner)`: на владельце их сколько угодно, `id`
их различает, повторный старт с тем же `id` переиспользует сущность (это и есть пул).

### 5.3 Flow — `tryengine/ecs/Flow`

| | |
| --- | --- |
| `[flow] def Имя(...)` | метод `[Script]` → флоу: тело режется на блоки, состояние лежит на сущности скрипта |
| `wait(seconds)` | приостановить до срока |
| `wait(Event(type<T>))` | приостановить до события `T` на этой сущности |
| `Event(type<T>)` | хэш события для `wait` |

Вызов метода запускает флоу, повторный — перезапускает с первого блока. Генерируется компонент
`<Скрипт><Метод>State` (`pc`, `remaining`, `awaiting`, `woken`, поля параметров и локальных),
функции `__flow_step_*` (крутит блоки до `wait`), `__flow_tick_*` (собирает готовые),
`__flow_reg_*` (подписывает тикер) и регистрация обработчика события под хэшем скрипта.

Правила:

* `wait` стоит где угодно — в `if`, в `while`, рядом с `break`/`continue`/`return`: тело
  разворачивается в control flow graph (граф потока управления), ветвление — `pc = cond ? a : b`,
  `wait` паркует машину, `return` — `pc = -1`;
* локальные и параметры — POD: компонент живёт в байтах архетипа;
* `wait`/`return` внутри `for` и лямбд — ошибка компиляции: нативный итератор не переживает
  приостановку, вместо `for` пишется `while`;
* один тик — до первого `wait`, лишний `if` тика не стоит; `wait(0.0f)` всё равно уступает тик.

### 5.4 От чего отказались

* `[async]` и генераторы — кадр продолжения живёт в объекте корутины: не снапшотится, не
  переживает hot reload, не синкается.
* Свободная функция с `Entity` первым аргументом — флоу без скрипта не может ждать событие,
  а события — механизм скриптов.
* Генерируемый скрипт `<Имя>Flow` — макрос не должен порождать скрипты и вешать компоненты;
  обработчик подписывается под уже существующим скриптом.
* `[task]`/`await` — заменены на `[flow]`/`wait`: отдельный планировщик задач не понадобился.
* Глобальная подписка на события в `DispatchEvent` — платили бы все, нужно только флоу.
* Именованные твины (`TweenAngle`, `MoveTo`, `RotateTo`) — твин это значение между двумя
  значениями; смысл остаётся в игре.
* `TweenInt` — интерполяция целых смысла не имеет.
* Min-heap таймеров и дедлайн вместо остатка — не понадобилось: сущность-таймер дешевле и
  уже снапшотится.

### 5.5 Дальше

* `for` с `wait` — поднять итератор и локальные в поля, тогда `while` перестанет быть
  обязательным.
* Payload события — сейчас флоу узнаёт только факт, а не данные.
* `wait(Pair(rel))`, `wait(until : bool)` — тем же полем `awaiting` и проверкой в тикере.
* Стартер `Start<Скрипт><Метод>(eid, ...)` — запуск снаружи без bind-dance (`MakeRef` +
  `default<T>`): метод скрипта сейчас нельзя позвать на голом `Ref`.
* Пул таймеров и один общий тикер на все флоу — только если профиль покажет.
* CFG уже стабилен по форме: стабильные id блоков + компилятор графа дают визуальный
  скриптинг на этом же рантайме.

---

## 6. Системы

### 6.1 Без обёртки

Система — функция, зарегистрированная в планировщике. Есть две формы: **без аргументов** с
явным `query()` в теле и **с аргументами-запросом**, которые макрос превращает в no-arg
wrapper. Аннотация задаёт фазу, `after`/`before` и декларацию доступа.

```das
[system]
def FollowParents() {
    query() $(eid : Entity; t : Transform; childOf : Pair(type<ChildOf>)) {
        // t.position := ParentPosition(childOf.target)
    }
}

[system]
def InputInteract() {
    if (!clicked()) { return }
    let hit = Raycast(mouse_ray())
    if (hit.valid && has(hit.eid, type<Pressable>)) {
        emit(hit.eid, Interact(actor = Player()))
    }
}
```

* `[system]` без аргументов. Макрос добавляет **нуль-аргументную перегрузку с тем же
  именем**: `def ControlBody()`, и её вызывает уже сам код игры. Фаз, `after`/`before`,
  `reads`/`writes` и реестра нет: каденция — цикл, в который попал вызов, порядок — порядок
  строк.
* Аргументы-запрос **автовыводятся**: перегрузка строит query по аргументам и вызывает
  исходную функцию на каждую строку. Компоненты передаются
  ссылками, `var`-параметр пишет напрямую; `eid` — entity; `g : Guard` — фильтр по маркеру
  скрипта; `p : ChildOf__Pair` — пара (сгенерированный тип отношения, у него `target` и
  `value`). Пример:

```das
[system]
def GuardPatrol(eid : Entity; var t : Transform; var h : Health; g : Guard; p : ChildOf__Pair) {
    // t и h — ссылки на колонки, p.target/p.value — пара
}
```

В `query()`-блоке пара пишется `Pair(type<ChildOf>)`; в аргументах `[system]` — 
`ChildOf__Pair`, потому что type macro не раскрывается в `apply` функции. `ChildOf__Pair`
генерирует сам `[Relationship]`.

* `REQUIRE_NOT(A, B)` — в начале тела `query()` или автовыведенной `[system]`-функции:
  сущности с любым из этих компонентов не попадают в запрос. Термы складываются по И
  («нет ни `A`, ни `B`»), имя скрипта означает его маркер. Это терм архетипа, а не проверка
  на строку: исключенный архетип вообще не даёт строк, а кеш запроса пополняется при
  появлении нового архетипа. Отношение здесь назвать нельзя — для пар есть pair-терм.

```das
query() $(eid : EntityId; physicsBody : PhysicsBody) {
    REQUIRE_NOT(BoxCollider, SphereCollider, CapsuleCollider, CylinderCollider, PlaneCollider)
    // only bodies whose entity has no collider
}
```

* Один **общий барьер на систему**: сгенерированная перегрузка ставит `BeginSystemScope`,
  и `ecs_barrier()` выполняется на выходе из неё; `query()` внутри системы не коммитит
  каждый раз. Структурные изменения видны следующему query только после конца системы.
* `return` внутри `query()`/тела системы закрывает pass и барьер через scope guard;
  ранний `return` в автовыведенной системе завершает только текущую строку.
* Система, которой нужны два запроса, join или фильтр по значению, — no-arg функция с
  явным `query()` внутри (escape hatch).

### 6.2 Каденция и барьеры

* Каденция — дело вызывающего: игра зовёт `ReadPlayerInput()` раз в кадр, `ControlBody()` в
  цикле фиксированного шага и `UpdatePlayerCamera()` раз в кадр. Шаг и аккумулятор живут в
  `Physics.das`: `Physics::BeginFixedFrame` берёт дельту физического клока,
  `NextFixedStep` выдаёт тики, `Physics::Step()` двигает Jolt на `kFixedStep`. Отдельного
  таймера в `GameTime` нет.
* В конце системы применяются структурные команды, публикации нет. Следующая система
  видит созданное; итератор текущей не инвалидируется. Реакции доставляет отдельный
  `DispatchScripts()` там, где его позвал вызывающий (в игре — после `Physics::Step()` и
  после UI). Загрузка документа — исключение: `Scene::Load*` публикует сама, потому что
  сцена без запущенных скриптов не загружена.
* `query()` сам делает `ecs_begin_pass()` / `ecs_end_pass()` / `ecs_barrier()`; внутри
  pass `add`/`remove`/`Destroy`/`AddPair`/`RemovePair` не выполняются сразу, а кладутся в
  `pending` и применяются в порядке вызовов на внешнем барьере. Вложенный `query()` оставляет
  очередь внешнему. `ecs_queue_add`/`ecs_queue_remove`/`ecs_queue_destroy` доступны и явно.
* Спавн сущности во время pass разрешён (пустая строка не ломает итератор); изменения её
  компонентов/пар — через очередь.
* Доступ (read/write) выводится из аргументов и хранится в дескрипторе: сейчас для
  барьеров/инструментов, позже — для DAG и параллелизма.
* Дремлющая система: нет ни одного архетипа под запрос — пропускается.
* Опрос — только у систем, и только явный (`[system(..., every = 0.1)]` для сенсоров).
  У скриптов опроса нет: см. §6.4.

### 6.3 DAG

Во Flecs автоматического DAG по конфликтам нет (фазы + `DependsOn` + порядок объявления;
read/write — для sync points и `multi_threaded`). Авто-DAG — Bevy/Unity DOTS. Берём
декларации доступа сразу, исполнение — фиксированный порядок; параллелизм позже.

### 6.4 У скриптов нет update

Позиция: **у скрипта нет `Update`/`[every]`**. Скрипт либо реагирует на событие/изменение,
либо ждёт. Непрерывная логика — это система над общими компонентами. Периодическая —
флоу с `wait`.

Почему так, а не «на всякий случай оставим тик»:

* тик скрипта — это per-entity коллбэк: его доступ не выведен из запроса, его не поставить
  в DAG и не параллелить, а порядок — порядок сущностей, а не систем. Детерминизм сам по
  себе достижим, но планировщик теряет информацию и параллелизм;
* «крутится каждый кадр» — это худший вид стоимости: платят все, работает один;
* у флоу ожидание — это срок в компоненте и один запрос на тик, а не скан всех скриптов.

Механики и как они живут без `Update`:

| Механика | Без update |
| --- | --- |
| кулдаун оружия, бафф на 5 с | `[flow] def Expire() { wait(5.0); ... }` |
| DoT/реген | флоу-цикл `while (burning) { tick; wait(0.5) }` или компонент + система |
| анимация открытия двери | флоу с `wait` по фазам или anim-система по state-компоненту |
| движение, физика, транспорт | система (Transform/Velocity/Input), не скрипт |
| ввод | одна система; скрипты получают события |
| сенсор «видит/не видит» | система с `every` пишет `Threat` и шлёт `ThreatDetected`; скрипт — `[on(ThreatDetected)]` |
| AI/BT/GOAP | узлы-задачи; завершение — событие; сенсоры — системы |
| наведение турели | система читает `Aim`/`Target`; скрипт ставит `Target` |
| патруль, блуждание | флоу: `while (hasNext) { move_to(next); wait(Event(type<Arrived>)) }` |
| каст с прогресс-баром | компонент `Cast { progress }` + система/флоу; UI читает компонент |
| периодический спавн | `Schedule::Every` или система-спавнер |
| реакция на смерть | `[on_remove(Health)]` / событие |

Таймеры и твины — `Schedule` (§5.1, §5.2): сущность на таймер, сущность на твин, один
`Schedule::Tick` на всех. Подписчиков нет: твин пишет значение компонентом, таймер шлёт
типизированное событие.

**Где нужен прогресс для UI, храни дедлайн, а не остаток.** Флоу считает остаток сам, а
кулдаун, который рисует UI, лучше держать как `until = now + duration`: бар считается из
данных, ноль per-frame записей.

Escape hatch. Если уникальная логика объекта действительно нужна каждый тик (процедурная
анимация, специфическая физика одного объекта), это флоу-цикл:

```das
[flow]
def PerTick() {
    while (entity.alive) {
        // ... уникальная логика ...
        wait(Physics::kFixedStep)
    }
}
```

Это честный, отменяемый «update» — но он opt-in и платит только тот, кому надо. Правило:
**одинаковое поведение у многих — система; уникальное у одного — флоу**. Если флоу-циклов
стало много, это сигнал, что им место в системе.

Что это даёт: детерминированный порядок (все per-frame работы — системы с объявленным
доступом), простой idle (нет коллбэка — нет стоимости), дешёвую сеть (изменения по шагам
задач/событиям), отсутствие порядка регистрации update'ов при hot reload, возможность
параллелить системы.

Чего это стоит: непрерывную логику надо раскладывать в компоненты+системы; разработчику
придётся привыкнуть, что «каждый кадр» — это флоу-цикл или система, а не метод.

---

## 7. Сценарий: кнопка → дверь (и дверь, которая стреляет)

```das
// ---------------------------------------------------------------- shared data

[Component]
struct Transform {
    position : float3 = float3(0.0f, 0.0f, 0.0f)
    rotation : float4 = float4(0.0f, 0.0f, 0.0f, 1.0f)
    scale    : float3 = float3(1.0f, 1.0f, 1.0f)
}

[Component]
struct Pressable {
    radius : float = 1.5
}

[Component]
struct Health {
    hp  : int = 100
    max : int = 100
}

[Component]
struct Threat {
    nearest  : Entity = ECS_NULL_ENTITY
    distance : float  = 1.0e9
}

// ---------------------------------------------------------------- relationships

[Relationship(exclusive, acyclic, on_delete_target = "delete")]
struct ChildOf {}

[Relationship]
struct Activates {}                       // (Activates, door) на кнопке

// ---------------------------------------------------------------- events

[Event]
struct Interact {
    actor : Entity = ECS_NULL_ENTITY
}

[Event]
struct OpenRequest {
    by : Entity = ECS_NULL_ENTITY
}

[Event]
struct DoorOpening {}

[Event]
struct DoorOpened {
    at : float3 = float3(0.0f, 0.0f, 0.0f)
}

[Event]
struct LockedRattle {}

[Event]
struct Fire {
    at : Entity = ECS_NULL_ENTITY
}

// ---------------------------------------------------------------- scripts

// Кнопке не нужны общие данные: она только реагирует на событие.
[Script]
struct Button {
    [on(Interact)]
    def OnInteract(ev : Interact) {
        for (door in targets(entity.eid, type<Activates>)) {
            emit(door, OpenRequest(by = ev.actor))
        }
    }
}

[Script, uses(trans = Transform)]
struct Door {
    open   : bool = false
    locked : bool = true

    [on(OpenRequest)]
    def OnOpenRequest(ev : OpenRequest) {
        if (entity.locked) {
            emit(entity.eid, LockedRattle())
            return
        }
        if (entity.open) { return }
        Open()
    }

    [flow]
    def Open() {
        entity.open := true
        emit(entity.eid, DoorOpening())
        wait(0.6)
        // сгенерированный аксессор: entity.trans — прокси общего Transform
        emit(entity.eid, DoorOpened(at = entity.trans.position))
    }
}

// Тот же объект ещё и стреляет: второй скрипт на той же сущности.
[Script]
struct Weapon {
    range    : float = 6.0
    cooldown : bool  = false

    [on(ThreatDetected)]
    def OnThreat(ev : ThreatDetected) {
        if (ev.distance > entity.range || entity.cooldown) { return }
        entity.cooldown := true
        emit(entity.eid, Fire(at = ev.nearest))
        Reload()
    }

    [flow]
    def Reload() {
        wait(1.5)
        entity.cooldown := false
    }
}

// ---------------------------------------------------------------- systems

// Один луч на кадр, адресное событие попавшей сущности.
[system]
def InputInteract() {
    if (!clicked()) { return }
    let hit = Raycast(mouse_ray())
    if (hit.valid && has(hit.eid, type<Pressable>)) {
        emit(hit.eid, Interact(actor = Player()))
    }
}

// Сенсор: аргументы функции — запрос; никакой обёртки-вызова.
[system]
def FollowParents() {
    query() $(eid : Entity; t : Transform; childOf : Pair(type<ChildOf>)) {
        // t.position := ParentPosition(childOf.target)
    }
}

// ---------------------------------------------------------------- wiring

let door = spawn()
add(door, Transform(position = float3(10.0f, 0.0f, 0.0f)))
add(door, Health(hp = 150))
attach(door, type<Door>)
attach(door, type<Weapon>)

let button = spawn()
add(button, Transform(position = float3(8.0f, 0.0f, 0.0f)))
add(button, Pressable(radius = 2.0))
attach(button, type<Button>)

AddPair(button, Activates(), door)       // кнопка управляет этой дверью
```

Порядок: клик → `InputInteract` попал в кнопку → `Interact` → `Button.OnInteract` находит
`(Activates, door)` → `OpenRequest` → `Door.OnOpenRequest` → задача `Open` → `DoorOpened`.
Дверь при этом продолжает стрелять: `Weapon` на ней живёт своей жизнью и реагирует на
`Threat`, который пишет `SenseThreats`. Ни дверь не знает про оружие, ни оружие — про дверь:
их связывает только сущность и общий `Transform`.

Почему кнопка не зовёт дверь напрямую: она не знает тип двери. Она знает отношение
`Activates` и отправляет событие. Завтра на месте двери будет мост или турель — кнопка не
меняется.

### 7.1 Группы: сущность-группа и отношения

Паттерн, который ты описал, рабочий:

```das
[Component]
struct SquadAlert {
    target : Entity = ECS_NULL_ENTITY
    seen   : bool   = false
}

[Relationship(on_delete_target = "remove")]
struct MemberOf {}

[Event]
struct SeenPlayer { target : Entity = ECS_NULL_ENTITY }

[Event]
struct GroupAlert { target : Entity = ECS_NULL_ENTITY }

[Event]
struct SquadAlertRaised { target : Entity = ECS_NULL_ENTITY }

[Script]
struct Squad {
    [on(SquadAlertRaised)]
    def OnAlert(ev : SquadAlertRaised) {
        for (g in relations_of(type<MemberOf>, entity.eid)) {
            emit(g, GroupAlert(target = ev.target))
        }
    }
}

[Script]
struct Guard {
    [on(SeenPlayer)]
    def OnSeen(ev : SeenPlayer) {
        let squad = target(entity.eid, type<MemberOf>)
        if (squad != ECS_NULL_ENTITY) {
            set(squad, SquadAlert(target = ev.target, seen = true))
        }
    }

    [on(GroupAlert)]
    def OnGroupAlert(ev : GroupAlert) { ... }
}

// wiring
let squad = spawn()
add(squad, SquadAlert())
attach(squad, type<Squad>)
AddPair(guard, MemberOf(), squad)
```

Плюсы: группа — обычная сущность; `MemberOf` — обычное отношение; компонент группы
наблюдаем, сериализуем, реплицируется; один стражник пишет, все получают; нет специального
«менеджера групп».

Минусы, чтобы не было «имба без минусов»:

* **Fan-out O(N)**: одно изменение группы — N событий/записей. Для отряда из 5 — нормально,
  для 1000 — узкое место; там лучше система, которая раз в кадр читает `(MemberOf, squad)`
  и пишет каждому `Alert`-компонент, а не шлёт N событий.
* **Схлопывание**: несколько стражников в одном барьере пишут `SquadAlert` — обработчик
  получит **финальное** значение, а не «кто первый увидел». Если важно «кто», нужен список
  или отдельное событие на наблюдателя.
* **Staleness**: кто сбрасывает `seen`, когда игрок ушёл? Нужен сенсор-ретрактор; иначе
  группа навсегда в тревоге. Это классическая проблема блекборда, просто блекборд — сущность.
* **Каскады**: стражник → группа → стражники → группа. Правило «события из обработчика на
  следующий барьер» ломает цикл в одном барьере, но ping-pong между барьерами остаётся;
  нужна идемпотентность (`if (a.seen) return`).
* **Время жизни**: `MemberOf` должен быть `on_delete_target = "remove"` или `"delete"`, иначе при
  удалении группы/стражника остаются висячие пары.
* **Порядок**: первый писатель выигрывает, порядок уведомления — порядок рёбер (вставки).
  Детерминировано, но может удивлять; если важен порядок — сортировать/нумеровать.
* **Сеть/авторитет**: группа — общее состояние; её надо реплицировать, предсказание
  группового состояния сложнее per-entity; обычно server-authoritative.
* **«Улей»**: один увидел — знают все мгновенно. Это дизайн-решение (рация), не реализм;
  можно добавить задержку/память на стража.
* **Горячая строка**: все стражники пишут один компонент; в параллельных системах — контеншн.
* **Не silver bullet**: для больших групп/фракций — агрегирующая система, а не fan-out
  событий.

Итог: паттерн хорош для отрядов/фракций (маленькое N), и он честно лежит в ECS — это не
второй блэкборд, а сущность с компонентом. Но он не бесплатный и не масштабируется сам.

---

## 8. BT и GOAP

Примитивы те же, отдельного блекборда нет.

**BT** — это сущности:

```
root (BtNode: sequence, status = idle)
 ├─ (ChildOf) "has_target" (BtNode: condition, task = @@HasTarget)
 ├─ (ChildOf) "move"       (BtNode: action,    task = @@MoveToTarget)
 └─ (ChildOf) "wait"       (BtNode: wait,      seconds = 0.5)
```

* структура — `ChildOf`, порядок — `ChildIndex`, статус — `BtNode.status`;
* лист — задача; завершение — событие `BtDone`; родитель просыпается и двигает статус;
* пока никто не завершился, дерево не обходится;
* параметры узла — типизированные компоненты, не словарь.

**GOAP** — состояние мира это отношения:

```das
[Relationship] struct Has {}              // (Has, FACT) на агенте = факт истинен
let FACT_HAS_KEY   = world.fact("has_key")
let FACT_DOOR_OPEN = world.fact("door_open")

AddPair(agent, Has(), FACT_HAS_KEY)      // сенсор выставил
RemovePair(agent, Has(), FACT_HAS_KEY)   // сенсор снял
```

* у действия — пары `(Requires, fact)` / `(Produces, fact)` и компонент `cost`;
* план — поиск по `(Has, fact)`; числовые условия — компоненты и типизированные предикаты;
* выполнение — цепочка задач; провал — событие и перепланирование;
* факты — сущности: их видно, можно логировать и отлаживать.

---

## 9. Не-POD компоненты: сейчас side tables, потом колонки

Разрешаем строки и массивы: без них ООП-логика обрастает id-костылями (инвентарь, имя,
лог квеста, диалоговое состояние).

В текущей базе (`v3`) два хранилища:

* **POD** (`bool`, `int`, `float3`, структуры без GC-полей) — типизированные колонки `ecs`.
* **Не-POD** (`string`, `array`, `table`, `tuple`, `variant`, структуры с такими полями) —
  отдельная типизированная `table<Entity; T>`, сгенерированная макросом. Такая таблица —
  обычный GC-корень: сборщик видит её значения, никаких `gc_dummy`/`CTypeInfo` не нужно.

Макроc на этапе `apply` рекурсивно проверяет поля (`NeedsGc`) и генерирует только одну ветку:
колонку или side table. Никакого `static_if` с двумя телами и никаких сырых байтов для
GC-типов.

Правила доступа:

* чтение `string` — значение (строка неизменяемая, копия не нужна);
* чтение `array`/`table`/структуры с ними — `clone`, иначе два владельца одного массива;
* запись — `:=` (clone), чтобы не отдать владение аргументом;
* `Attach`/`Detach` создают/удаляют записи side table;
* `Ecs::ecs_destroy` side table **не чистит**: `Ecs::Destroy` снимает скрипты и общие
  non-POD компоненты через реестры, затем уничтожает сущность.

Ограничения текущего гибрида:

* не-POD компоненты **не видны архетипам и запросам** систем: они лежат вне `ecs`;
* снапшот/сеть для них пока не сделаны;
* `attach` для не-POD — запись в таблицу, без миграции; для POD — колонка;
* в будущем side table можно свернуть в колонки с `CTypeInfo`-операциями `clone/move/gc`,
  как в DECS: тогда не-POD станут обычными компонентами для запросов, но это отдельный шаг.

Правило дизайна остаётся: **горячие компоненты — POD; строки/массивы — там, где это данные,
а не состояние кадра** (инвентарь, имена, квесты).

## 10. Сеть и детерминизм

* Фиксированный тик; время — целые кадры; RNG — в мире.
* Порядок: создания, системы, события, задачи — упорядочены, без итерации по хеш-таблицам.
* Снапшот/восстановление: POD байтами, не-POD сериализацией; включая задачи и `(Has, fact)`.
* Function pointers в компонентах запрещены: поведение выбирается типом скрипта/события,
  данные — значения. Иначе снапшот и сеть невозможны.
* Репликация: общие компоненты + пары + поля скриптов + состояние задач. В v4 не
  реализуем, но модель данных это допускает.
* Параллельные системы — позже и только с per-entity независимыми записями.

---

## 11. Редактор, сериализация, hot reload

* Реестр — из `[Component]`/`[Relationship]`/`[Event]`/`[Script]`; Inspector рисует общие
  компоненты и группы полей скриптов; «Add component» — только из реестра.
* Неизвестный компонент/скрипт в сцене — ошибка загрузки с файлом и строкой.
* Сцена/префаб хранят компоненты, пары и список скриптов; спавн — из готового шаблона.
* Скрипты в Inspector — группа; attach/detach — как добавление/снятие группы.
* Задачи — панель отладки (кто ждёт чего); BT/GOAP — обычные сущности, поэтому видны.
* Hot reload: id стабильны по `module.Type`; мир — снапшотом; задачи с изменившимся кодом
  отменяются.

---

## 12. Миграция с DECS

1. `%ecs~("name", type<T>)` → `[Component] struct T`; `%ecs_template` → обычный компонент
   (поле-компоненты скриптов заменяют шаблоны).
2. `[DecsSerializable]` → writer из `[Component]`; `RegisterInspectSchema` → схема из типа.
3. `Relationship` (связный список) → пара `(ChildOf, parent)`; каскад — `[Relationship(exclusive, acyclic, on_delete_target = "delete")]`; порядок детей — отдельным компонентом, если понадобится.
4. `create_entity`/`update_entity`/`commit` → `spawn`/`add`/`set`/`modify` + барьер.
5. `query() $(transform : Transform)` по именам → `[system]` с типизированными аргументами.
6. `transform` и `_world` одного типа → два типа (`Transform`, `WorldTransform`) или
   отношение: один компонент на тип.
7. Переход поэтапный: `engine_source/daslang` → адаптер `tryengine/ecs/Ecs` → удаление DECS.

---

## 13. Этапы

1. **Ядро**: архетипы/колонки (ecs), `World`, `Entity`, `[Component]`, ops POD/не-POD,
   `add/get/set/mark`, снапшот.
2. **Отношения**: пары, данные, черты, `children/targets`, каскад, `ChildIndex` — сделано;
   встроенные `ChildOf` (порядок в значении пары) и `IsA` (эксперимент, не направление).
3. **Скрипты**: `[Script]`, поля-компоненты, `uses`-аксессоры, `attach/detach`, маркер,
   обработчики.
4. **Реактивность**: события `[on(Event)]`, барьеры и deferred structural queue. Никаких
   `OnSet`/`changed`: изменение — это запись, реакция — явное событие.
5. **Системы и запросы**: `query()` с компонентами и pair-термами, pass/барьер,
   deferred structural queue; фазы и дремлющие — дальше.
6. **Флоу**: `[flow]`/`wait` — сделано (`Flow.das`), см. §5.
7. **BT/GOAP**: примитивы + пример; редактор позже.
8. **Скриптовая композиция**: типизированный `Attach`/`Detach`, префаб = `EntitySet` +
   скрипты. flecs-метамодель (traits-as-entities, `IsA`-наследование, `up` в query) — нет.

---

## 14. Решения

1. **Скрипт = типизированный миксин**, каждое поле — отдельный компонент; один экземпляр
   на тип на сущность. Согласны? (По умолчанию — per-field, §3.1; один компонент на скрипт
   остаётся оптимизацией для скриптов без реактивности по полю.)
2. **`uses(alias = T)` на скрипте**, `attach` добавляет отсутствующие shared-компоненты с
   дефолтами. Подтверждено; аксессор генерирует сам `uses` (§16).
3. **Скрипты без update**: периодика — задачи, непрерывное — системы. Согласны?
4. **Не-POD** — разрешаем. В v3: side table (GC-корень, без сырых байтов); цель — колонки
   с `CTypeInfo`-операциями `clone/move/gc`. Горячие компоненты остаются POD.
5. **Аксессоры генерируются**: `[Script, uses(trans = Transform)]` порождает `entity.trans`
   (прокси `Ref(type<T>)`), запись `entity.trans.position := p` идёт через `modify`.
   Ручных длинных геттеров в игровом коде нет. Принято и проверено в `engine_source/daslang`.
6. **События — очередь**, пары — состояние. Подтверждено.
7. **`[flow]` с поднятием локальных** — макрос, сделано; локальные и параметры уезжают в поля компонента.
8. **Фиксированный 60 Гц** и **мир-значение** — берём с первого дня. Подтверждено.
9. **Скрипты — единица композиции.** flecs-метамодель в ядро не тянем: `With`/`Singleton`/
   `CanToggle`/`Sparse` — это `Attach`, `uses`, флаг скрипта и архетипы; `up`/`cascade` —
   обход в системе (`ParentOf`/`GetTargetFor`/`ForEachDescendant`), а не терм в `query()`.
   `ChildOf` — данные, остаётся; `IsA`/`OnInstantiate` — эксперимент (§2.2.6).

---

## 15. Риски

* Макрос `[Script]`: скрипт — `struct` только с `entity` и методами, поля удаляются и
  становятся компонентами `Type__field`, генерируются аксессоры, `attach/detach`.
  Самая большая и хрупкая часть; `self.field` обязан не компилироваться — это и есть
  проверка модели.
* Per-field компоненты: N миграций на `attach`, новое поле меняет архетип. `attach`
  должен идти батчем/через структурную очередь, а не по одному в кадре.
* Не-POD в архетипах: хуки миграции, снапшот, сеть — больше кода и медленнее; мерить.
* `[flow]` + hot reload флоу.
* Приватность не enforced: дисциплина + хуки, а не `private`; зато `self.field` закрыт
  моделью (поля удалены из структуры).
* Нет update у скриптов: надо проверить на реальных механиках, что задачи+системы
  покрывают всё; флоу-цикл — escape hatch, а не второй update.
* `IsA`/`OnInstantiate` дублируют `uses`/`Prefab`: если разойдутся с `EntitySet`, вырезать,
  а не чинить. Признак — если для контента приходится объяснять разницу между
  `(IsA, prefab)` и `PrefabTemplate`.
* `up`/`cascade` в `query()` откладываем сознательно: если система начнёт требовать
  обход иерархии в горячем цикле, это отдельная задача про обход, а не про синтаксис
  запроса.

---

## 16. Реализация в `engine_source/daslang`

База — `ecs` (типизированные архетипы, колонки, миграция, `Entity = index + generation`).
Файлы:

* `ecs.das` — всё ядро в одном модуле: типизированные архетипы, колонки, миграция,
  `Entity = index + generation`, `Ref(type<T>)` (хэндл), `MakeRef`, `IsAlive`, реестры
  скриптов и событий, пары `(Relationship, target)` и их индексы. `Ref` хранит только
  `Entity` (8 байт) и не является компонентом; `EcsRef` — кеш строки компонента с
  переразрешением по версии мира. Верхний бит хеша (`ECS_SYNTHETIC_BIT`) зарезервирован
  под пары; там же `Query`/`QueryRow`, `Pair(type<R>)`, структурная очередь
  (`pending`, `ecs_begin_pass`/`ecs_end_pass`/`ecs_barrier`), встроенные `ChildOf`/`IsA`,
  `Prefab`/`Final`, `TypeEntity`, bulk-операции (`BulkSpawn`/`BulkAdd`/`BulkRemove`),
  массовые операции с парами и снапшот со статистикой.
* `EcsMacros.das` — `[Component]`, `[Script]`, `[Event]`, `[Relationship]`, `[uses]`,
  `[on]`, `[reads]`, `[writes]`, `[system]` и `query()` с pair-термом.
* `probe.das` — сценарий.
* `self_negative.das` — негативный тест для `self.field`.

```bash
daslang -project project.das_project engine_source/daslang/probe.das
daslang -project project.das_project engine_source/daslang/self_negative.das   # expected error
```

Вывод пробника:

```text
fields=Door__open,Door__locked,Door__title,Door__tags reads=Transform writes=Health
sys reads=Transform writes=Health
OK gen 0x1 -> 0x2
```

Что проверено:

| Проверка | Результат |
| --- | --- |
| `Entity` = index + generation | да, `uint64`; `ecs_destroy` увеличивает поколение, слот уходит в free list |
| надгробие | старый handle после destroy не жив; слот переиспользуется с новым поколением |
| `[Script]` раскладывает поля на компоненты | `Door__open`, `Door__locked` — отдельные структуры с `value` |
| `Door` как структура | после макроса содержит только `entity : Ref(type<Door>)` и методы |
| `self.field := ...` | ошибка компиляции `field 'x' not found in S`; модель закрывает `self` без lint |
| `[on(Interact)] def OnInteract(ev)` в теле структуры | работает; `emit` + `FlushEvents()` доставляют событие в метод |
| маркер скрипта и `Spawn`/`Destroy` | `[Script]` добавляет `Door__marker`; `Destroy` снимает все скрипты (включая side table) и уничтожает сущность |
| `entity.open`, `entity.trans.position := ...` | работают через компоненты |
| не-POD (`string`, `array`) | да: POD в колонках `ecs`, не-POD в типизированных side table; чтение массива — `clone`, строки — значение; значения переживают `heap_collect` |
| `Inventory` как общий non-POD компонент | да, через `[uses(inv = Inventory)]` и side table |
| `AttachDoor` / `DetachDoor` | добавляют/снимают поля-компоненты и маркер |
| `[uses]` | резолвит тип по строке; неизвестный тип — ошибка компиляции |
| несколько скриптов на сущности | да: `Door` и `Weapon` дают независимые компоненты (`Door__open`, `Weapon__cooldown`) |
| `[reads]`/`[writes]` на скрипте | валидируются, генерируют `DoorReads`/`DoorWrites`/`DoorFields` |
| `[system(reads = "...", writes = "...")]` | валидируется, генерирует `SenseReads`/`SenseWrites` |
| DECS в базе | не используется |

| `emit`/`FlushEvents` | очередь на тип события, FIFO, ручной flush |
| `Spawn`/`Destroy` | `Destroy` сначала детачит все зарегистрированные скрипты |
| `[Relationship]` | пары `(R, target)`: `AddPair`/`RemovePair`/`HasPair`/`TargetOf`/`TargetsOf`/`GetPair`; `ForEach{R}`/`ForEach{R}Any`/`ForEachPairTo`; черты `exclusive`/`symmetric`/`transitive`/`reflexive`/`acyclic` и `on_delete_target` |
| `uses` при attach | `Ensure<Component>` добавляет отсутствующие shared-компоненты с дефолтом; существующие значения сохраняются |
| `Attach` скрипта | поля-компоненты добавляются только если их нет; значения из префаба не перезаписываются |
| события | один глобальный FIFO; `FlushEvents()` доставляет в общем порядке, события из обработчиков — на следующий flush; flush запускает только `DispatchScripts()` |
| системы | `[system]` добавляет нуль-аргументную перегрузку с тем же именем; typed args автоматически становятся query; порядок — порядок вызовов |
| аргументы системы | `eid`, компоненты (ref), `g : Guard` (маркер), `p : ChildOf__Pair`; `var` пишет в колонку |
| система | `BeginSystemScope` применяет очередь на выходе; `query()` внутри не коммитит; публикация — отдельный `DispatchScripts()` |
| `return` в query | `QueryScope`/`ComponentWatch` финализируют pass, барьер и old-value проверку; ранний return не протекает |
| компоненты в query | ссылки на колонки (`ecs_view`), old-value копия только для компонентов с `[on_change]` |
| deferred structural changes | `ecs_begin_pass`/`ecs_end_pass`/`ecs_barrier`; `add`/`remove`/`Destroy`/`AddPair`/`RemovePair` внутри pass кладутся в очередь и применяются на барьере; вложенные запросы оставляют очередь внешнему |
| pair-терм в обычном запросе | `query() $(eid; t : Transform; p : Pair(type<ChildOf>))` — компоненты + пара, `query(target)` — точная цель, `p.target`/`p.value`; запись компонента возвращается после тела |
| фильтр по отсутствию | `REQUIRE_NOT(A, B)` в теле `query()`/автовыведенной системы — терм архетипа: строки исключенных архетипов не создаются; работает со скриптами, кеш пополняется новыми архетипами |
| запрос внутри запроса | да, вложенный `query()` не коммитит очередь сам |
| порядок скриптов | `ScriptsOn` в порядке `attach`; обработчики события и pair/change-колбэки идут в этом порядке |
| колбэки отношений | `[on_pair(ChildOf, added/removed)]`, `PairEvent` обеим сторонам, на барьере; каскадный destroy подавляет |
| изменение компонента | `[on_change(Health)]`, dirty-очередь, coalescing, `memcmp`-отсев, на барьере; первый `add` не уведомляет |
| блок скрипта | `Save<S>`/`Load<S>` и `<S>__Data`; маркеры/поля-компоненты в документ не попадают, порядок attach сохраняется |
| шаблон | `EcsTemplate` без макроса; `[Component]`/`[Script]` дают `Add*ToTemplate`/`Capture*ToTemplate`; `SpawnTemplate`/`CaptureTemplate` проверены на компонентах, non-POD и блоке скрипта |
| встроенный `ChildOf` | `AddChild`/`ChildrenOf` (index в значении пары), `MoveChild`, `RootOf`/`DepthOf`, BFS `ForEachDescendant`, `GetTargetFor` |
| масса отношений | `RemoveAllOn`/`RemoveAllPairsTo`/`RemoveAllPairs`/`DeleteWith`/`DeleteWithScript`/`RemoveAll` |
| bulk | `BulkSpawn` + `BulkAdd`/`BulkRemove` переносят строки одного архетипа одним проходом |
| `EcsRef` | кеш `(arch,row,col)` + версия мира; переживает миграцию; геттер — копия, запись — `EcsRefSet` |
| снапшот | реестр пар едет в снапшоте, `ecs_restore` пересобирает `entity_lookup` и индексы пар |
| `Prefab`/`IsA` | `Instantiate` копирует цепочку, attach'ит скрипты по хэшу, пересоздаёт детей; `OnInstantiate` copy/dont_inherit/inherit |
| цели-типы | `TypeEntity(type<T>)`, `[Relationship(oneof)]` |

Ограничения и следующие шаги:

* **`Attach` не перезаписывает существующие компоненты** полей скрипта: `add` идёт через
  `Ensure`/has-check; `uses`-компоненты добавляются только если их нет. Значения из
  префаба сохраняются.
* **События простые:** один глобальный FIFO, автоматический flush на барьере; нет
  frame-номера, лимита очереди и отмены; события должны быть POD.
* **`attach`/`detach` — сгенерированные `Attach<Script>`/`Detach<Script>`.** Общий
  `attach(eid, type<Door>)` как макрос — следующий шаг; сейчас имя скрипта вшито в вызов.
* **`query()` — один pair-терм.** Несколько pair-термов, join по двум целям и фильтры по
  значениям (`where`) — дальше; отсутствие компонентов уже выражается `REQUIRE_NOT`.
  `return` внутри тела `query()` безопасен: scope guard закрывает pass и барьер.
* **`[reads]`/`[writes]` — заглушки.** Списки имён генерируются, но планировщик их не
  читает; для распараллеливания нужны hashes компонентов, конфликты и фазы.
* **Не-POD** живёт в side table вне архетипов: запросы систем его не видят, снапшот/сеть
  пока не сделаны. В будущем — колонки с `CTypeInfo`-операциями (`clone/move/gc`).
* **Поля скрипта должны иметь явный тип.** В `apply` неявное поле (`x := 0`) неотличимо от
  метода (`baseType = autoinfer`), поэтому оно остаётся полем структуры; это будет
  перенесено в `patch`/отдельное правило.
* **`Attach` — N миграций** для POD-полей: они идут через очередь и применяются на
  барьере, но это всё ещё N миграций. `BulkAdd`/`BulkRemove` дают батч для готового
  набора сущностей; сам `Attach` пока не батчится.
* **Отношения:** пара `(R, target)` — полноценный id архетипа, несколько целей на тип,
  индексы `pair -> archetypes`, `rel -> archetypes`, `target -> pairs`. Встроены `ChildOf`
  (порядок детей в значении пары) и `IsA`; цели-типы — через `TypeEntity`/`oneof`.
  Ограничения: данные пары — только POD, транзитивный запрос — BFS без кеша, пары не входят
  в `[reads]`/`[writes]`, несколько pair-термов в `query()` не поддержаны, `inherit` не
  виден в обычном `query()`, реестр пар и пустые архетипы не компактятся (удаление цели
  оставляет записи индекса).
* **`EcsRef` возвращает копию.** daslang не даёт связать `var &` с результатом функции,
  поэтому `EcsRefGet` — копия через кеш строки, а не `T&`; запись идёт через `EcsRefSet`.
  Для горячих циклов это всё равно убирает поиск колонки, но не даёт писать «через поле».
* **`Instantiate` не батчится:** каждый инстанс — отдельные `ecs_create` + миграции;
  `InstantiateMany` — цикл. Bulk-спавн префаба — следующий шаг.
* **`OnInstantiate`:** `inherit` не копирует компонент и не виден в `query()` — только
  `GetTargetFor`/`TryGetInherited`; для не-POD полей политика не поддержана. `Final`
  запрещает `Instantiate`/`InheritFrom`, но не запрещает `AddChild` к финальной сущности.
* **`Destroy` не делает N миграций:** POD-поля не снимаются по одному, `ecs_destroy`
  удаляет строку за один раз; `Cleanup<Script>` чистит только non-POD side tables.
* **`Ecs::ecs_destroy` напрямую не чистит side tables**: используй `Ecs::Destroy`, он
  снимает все зарегистрированные скрипты; прямой вызов `ecs_destroy` оставит записи.
* **Общие non-POD компоненты** чистятся `Destroy` через реестр `RegisterNonPod`; если
  компонент добавлен в обход `[Component]`, cleanup не сработает.
* **`self`** закрыт только для полей. `self.entity.open := ...` технически возможно;
  это тот же доступ через handle, но стилистически лучше `entity.open`. Если нужно, lint
  может запретить и `self.entity`.
