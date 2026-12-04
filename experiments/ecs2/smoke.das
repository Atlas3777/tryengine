options gen2
require ecs2/ecs2_macro

[ecs_component]
struct Position { x : float; y : float; z : float }

[ecs_component]
struct Velocity { x : float; y : float; z : float }

[ecs_component]
struct Health { hp : int; max : int }

[export]
def main() {
    ecs_reset()
    let a = ecs_create()
    let b = ecs_create()
    ecs_add(a, Position(x = 1.0, y = 2.0, z = 3.0))
    ecs_add(a, Velocity(x = 10.0, y = 0.0, z = 0.0))
    ecs_add(a, Health(hp = 100, max = 100))
    ecs_add(b, Position(x = 5.0, y = 5.0, z = 5.0))
    ecs_add(b, Velocity(x = -1.0, y = 0.0, z = 0.0))

    print("alive={ecs_alive_count()} types={ecs_component_count()}\n")
    let aHas = ecs_has(type<Health>, a)
    let bHas = ecs_has(type<Health>, b)
    let aHp = ecs_get(type<Health>, a).hp
    let bHp = ecs_get_or(type<Health>, b, Health(hp = -1, max = -1)).hp
    print("a has Health={aHas} b has Health={bHas}\n")
    print("a health={aHp}\n")
    print("b health_or={bHp}\n")

    ecs_query() $(var pos : Position; vel : Velocity) {
        pos.x += vel.x
        pos.y += vel.y
    }
    print("a.pos.x={ecs_get(type<Position>, a).x} b.pos.x={ecs_get(type<Position>, b).x}\n")

    ecs_query() $(pos : Position; hp : Health) {
        print("  with health: pos.x={pos.x} hp={hp.hp}\n")
    }

    ecs_destroy(b)
    print("after destroy: alive={ecs_alive_count()} b alive={ecs_is_alive(b)} b.has={ecs_has(type<Position>, b)}\n")
    print(ecs_dump())
}
