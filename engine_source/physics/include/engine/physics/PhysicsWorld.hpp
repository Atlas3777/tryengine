#pragma once

#include <EASTL/vector.h>
#include <cstdint>
#include <daScript/misc/vectypes.h>
#include <memory>

namespace tryengine::physics {

//! Геометрия коллайдера. Примитивы намеренно заданы в конвенции движка (Z — вверх):
//! капсула и цилиндр внутри Jolt поворачиваются из его локальной оси Y в Z.
enum class ShapeType : uint8_t {
    Box = 0,
    Sphere,
    Capsule,
    Cylinder,
    Plane,
    HeightField,
};

enum class MotionType : uint8_t {
    Static = 0,
    Kinematic,
    Dynamic,
};

//! Описание тела для PhysicsWorld::CreateBody. Значения по умолчанию — куб полметра
//! с массой 1 кг; так из скрипта достаточно поменять позицию и размер.
struct BodyDesc {
    ShapeType shape = ShapeType::Box;
    MotionType motion = MotionType::Dynamic;

    das::float3 position = das::float3(0.0f, 0.0f, 0.0f);
    das::float4 rotation = das::float4(0.0f, 0.0f, 0.0f, 1.0f);

    //! Половина размера для Box; для Plane — половина размера отладочной сетки.
    das::float3 half_extents = das::float3(0.5f, 0.5f, 0.5f);
    //! Радиус Sphere, Capsule и Cylinder.
    float radius = 0.5f;
    //! Половина высоты цилиндрической части Capsule и полная половина высоты Cylinder.
    float half_height = 0.5f;

    float mass = 1.0f;
    float friction = 0.5f;
    float restitution = 0.0f;

    das::float3 linear_velocity = das::float3(0.0f, 0.0f, 0.0f);
    das::float3 angular_velocity = das::float3(0.0f, 0.0f, 0.0f);

    //! EntityId, упакованный в uint64: скрипт передаёт его, чтобы Physics::Sync
    //! мог переложить позу тела в Transform, а PhysicsBody-компонент — обратно в тело.
    //! 0 — тело без сущности.
    uint64_t entity = 0;
    bool sensor = false;
};

//! Описание виртуального персонажа (Jolt CharacterVirtual). `position` — точка под
//! капсулой (ноги), а не её центр: персонаж ставится на пол без ручной поправки.
struct CharacterDesc {
    das::float3 position = das::float3(0.0f, 0.0f, 0.0f);
    das::float4 rotation = das::float4(0.0f, 0.0f, 0.0f, 1.0f);

    //! Радиус капсулы.
    float radius = 0.3f;
    //! Половина цилиндрической части капсулы, без двух полусфер.
    float half_height = 0.6f;

    //! Масса персонажа: ею он давит на тело, на котором стоит.
    float mass = 70.0f;
    //! Максимальная сила (Н), с которой персонаж толкает динамические тела.
    float max_strength = 100.0f;
    //! Наибольший угол наклона, на который персонаж ещё заходит, в градусах.
    float max_slope_angle = 45.0f;
    //! Скорость прыжка вдоль Z, м/с.
    float jump_speed = 5.0f;

    //! EntityId, упакованный в uint64; 0 — персонаж без сущности. Сущность должна быть
    //! корнем: локальный Transform ребёнка — не мировая поза.
    uint64_t entity = 0;
};

//! Результат одного луча. При промахе поля обнулены и `hit` ложен, поэтому результат можно
//! читать без отдельной проверки. `entity` — EntityId, упакованный в uint64 (как в BodyDesc):
//! 0 — тело создано без сущности. `distance` — в мировых единицах от начала луча.
//! Структура — POD без инициализаторов: её поля читает daslang через
//! ManagedStructureAnnotation, и тривиальность нужна для `var hit : RaycastHit` в скрипте.
struct RaycastHit {
    bool hit;
    uint64_t body;
    uint64_t entity;
    das::float3 point;
    das::float3 normal;
    float distance;
};

//! Одно событие начала контакта. Векторы — в мировом пространстве движка.
struct ContactEvent {
    uint64_t body_a = 0;
    uint64_t body_b = 0;
    das::float3 point = das::float3(0.0f, 0.0f, 0.0f);
    das::float3 normal = das::float3(0.0f, 0.0f, 0.0f);
    float depth = 0.0f;
};

//! Линия отладочной отрисовки. Раскладка совпадает с tryeditor::DebugLine
//! (start, rgba, end, width), чтобы DebugPass только копировал поля; физика не задаёт
//! свою ширину, поэтому pad остаётся нулём и линия получает толщину пасса.
struct PhysicsDebugLine {
    das::float3 start = das::float3(0.0f, 0.0f, 0.0f);
    uint8_t color[4] = {255, 255, 255, 255};
    das::float3 end = das::float3(0.0f, 0.0f, 0.0f);
    uint32_t pad = 0;
};

//! Описание статического heightfield-коллайдера террейна. `samples` — квадратная сетка
//! `sample_count x sample_count` нормированных высот 0..1 в порядке строк: строка 0 — минимум
//! Y, столбец 0 — минимум X. `position` — мировая позиция центра поля; высота считается как
//! `height_offset + height_scale * sample` и прибавляется к Z (движок Z-вверх).
struct HeightFieldDesc {
    das::float3 position = das::float3(0.0f, 0.0f, 0.0f);
    das::float2 size = das::float2(100.0f, 100.0f);
    float height_scale = 1.0f;
    float height_offset = 0.0f;
    float friction = 0.5f;
    float restitution = 0.0f;
    //! EntityId, упакованный в uint64: тело привязывается к сущности для рейкастов и prune.
    uint64_t entity = 0;
    bool sensor = false;
};

struct PhysicsWorldConfig {
    das::float3 gravity = das::float3(0.0f, 0.0f, -9.81f);
    uint32_t max_bodies = 65536;
    uint32_t max_body_pairs = 65536;
    uint32_t max_contact_constraints = 16384;
    uint32_t temp_allocator_bytes = 32u * 1024u * 1024u;
    //! 0 — авто (hardware_concurrency - 1).
    int32_t worker_threads = 0;
};

//! Владелец Jolt PhysicsSystem. Живёт как система Engine: C++ владеет миром,
//! daslang получает ручки тел и узкий API из tryPhysics/Physics.das.
class PhysicsWorld {
public:
    explicit PhysicsWorld(const PhysicsWorldConfig& config = {});
    ~PhysicsWorld();

    PhysicsWorld(const PhysicsWorld&) = delete;
    PhysicsWorld& operator=(const PhysicsWorld&) = delete;
    PhysicsWorld(PhysicsWorld&&) = delete;
    PhysicsWorld& operator=(PhysicsWorld&&) = delete;

    //! Создаёт тело и возвращает стабильную ручку (0 при ошибке). Ручка переживает
    //! удаление других тел и не совпадает с ручкой нового тела на том же слоте.
    uint64_t CreateBody(const BodyDesc& desc);
    //! Статический heightfield из квадратной сетки высот. Возвращает 0 при ошибке Jolt.
    uint64_t CreateHeightField(const float* samples, uint32_t sample_count, const HeightFieldDesc& desc);
    bool DestroyBody(uint64_t handle);

    //! Удаляет все тела и персонажей, не пересоздавая сам PhysicsSystem.
    void Clear();

    //! Ровно один шаг симуляции длиной `dt` секунд. Каденцию и фиксированный шаг держит
    //! игра: она вызывает Step() на каждом тике своего fixed-цикла. Неположительный `dt`
    //! игнорируется, шаг длиннее 0.25 с режется до этой границы.
    void Step(float dt);

    void SetGravity(const das::float3& gravity);
    das::float3 GetGravity() const;

    bool IsBodyAlive(uint64_t handle) const;
    uint32_t BodyCount() const;
    //! Позиция в dense-списке, меняется при удалении тел; храни handle, не index.
    uint64_t BodyAt(uint32_t index) const;

    uint64_t BodyEntity(uint64_t handle) const;
    MotionType BodyMotion(uint64_t handle) const;
    bool BodyIsHeightField(uint64_t handle) const;

    bool GetBodyPosition(uint64_t handle, das::float3& out) const;
    bool GetBodyRotation(uint64_t handle, das::float4& out) const;
    bool SetBodyPosition(uint64_t handle, const das::float3& position);
    bool SetBodyRotation(uint64_t handle, const das::float4& rotation);
    bool SetBodyTransform(uint64_t handle, const das::float3& position, const das::float4& rotation);

    bool GetLinearVelocity(uint64_t handle, das::float3& out) const;
    bool SetLinearVelocity(uint64_t handle, const das::float3& velocity);
    bool GetAngularVelocity(uint64_t handle, das::float3& out) const;
    bool SetAngularVelocity(uint64_t handle, const das::float3& velocity);
    bool ApplyImpulse(uint64_t handle, const das::float3& impulse);
    bool ApplyImpulseAt(uint64_t handle, const das::float3& impulse, const das::float3& point);
    //! Сила (Н) на кадр: на ближайшем шаге она применяется как импульс F * dt, поэтому
    //! ускорение не зависит от частоты кадров, а несколько вызовов за кадр складываются.
    //! Сила действует один кадр; пока она нужна, вызывай каждый кадр. Мгновенный толчок —
    //! ApplyImpulse. Только для динамических тел.
    bool ApplyForce(uint64_t handle, const das::float3& force);
    bool ApplyForceAt(uint64_t handle, const das::float3& force, const das::float3& point);
    bool ApplyTorque(uint64_t handle, const das::float3& torque);
    bool SetMotionType(uint64_t handle, MotionType motion);

    //! Один луч от `origin` вдоль `direction` длиной `max_distance`. Направление не обязано
    //! быть нормализованным: длина луча — это max_distance, а не длина direction. Возвращает
    //! ближайшее попадание и false при промахе; `out` заполняется всегда.
    //!
    //! `ignore_body` — ручка тела, которое луч не видит (обычно коллайдер стрелка); 0 —
    //! никого не игнорировать. `hit_sensors` включает сенсоры: по умолчанию луч проходит
    //! сквозь триггеры, как сквозь пустоту. Виртуальный персонаж — не тело, поэтому луч его
    //! не задевает: для персонажа нужен отдельный запрос.
    bool Raycast(const das::float3& origin, const das::float3& direction, float max_distance, uint64_t ignore_body,
                 bool hit_sensors, RaycastHit& out) const;

    //! Создаёт виртуального персонажа (Jolt CharacterVirtual) и возвращает стабильную
    //! ручку (0 при ошибке). Персонаж — не тело: он не виден другим телам и
    //! сталкивается с ними только сам, зато давит на динамические тела и ходит по
    //! лестницам и склонам. Вертикалью владеет контроллер, вход задаётся
    //! SetCharacterInput. Персонажи не сталкиваются друг с другом (Jolt нужен для
    //! этого отдельный CharacterVsCharacterCollision), и на одну сущность создаётся
    //! один персонаж: прежний с тем же `entity` уничтожается.
    uint64_t CreateCharacter(const CharacterDesc& desc);
    bool DestroyCharacter(uint64_t handle);
    bool IsCharacterAlive(uint64_t handle) const;
    uint32_t CharacterCount() const;
    //! Позиция в dense-списке, меняется при удалении персонажей; храни handle, не index.
    uint64_t CharacterAt(uint32_t index) const;
    uint64_t CharacterEntity(uint64_t handle) const;

    //! Горизонтальное намерение (X, Y; Z игнорируется) в мировых м/с. `jump` защёлкивается
    //! до ближайшего шага симуляции, чтобы нажатие не терялось между кадрами.
    bool SetCharacterInput(uint64_t handle, const das::float3& velocity, bool jump);
    bool GetCharacterPosition(uint64_t handle, das::float3& out) const;
    //! Центр капсулы: позиция ног плюс half_height + radius вдоль Z.
    bool GetCharacterCenter(uint64_t handle, das::float3& out) const;
    bool GetCharacterRotation(uint64_t handle, das::float4& out) const;
    bool GetCharacterVelocity(uint64_t handle, das::float3& out) const;
    bool IsCharacterGrounded(uint64_t handle) const;
    //! Телепорт: поза меняется, скорость и накопленный ввод сбрасываются, чтобы персонаж
    //! не продолжал движение из старой точки.
    bool SetCharacterPosition(uint64_t handle, const das::float3& position);
    bool SetCharacterRotation(uint64_t handle, const das::float4& rotation);

    uint32_t ContactCount() const;
    bool ContactAt(uint32_t index, ContactEvent& out) const;

    void SetDebugDraw(bool enabled);
    bool DebugDrawEnabled() const;
    //! Добавляет каркасы коллайдеров и точки контактов в out.
    void AppendDebugLines(eastl::vector<PhysicsDebugLine>& out) const;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace tryengine::physics
