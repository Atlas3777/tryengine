options gen2
require ecs2/ecs2_macro

//! Positive rules: any POD struct is a component, any size; managed fields are rejected.

[ecs_component]
struct Big { matrix : float4[8] }   // 128 bytes, well past the DECS 64-byte staging cap

[ecs_component]
struct Position { x : float; y : float; z : float }

[ecs_component]
struct Tag { id : uint64 }

[export]
def main() {
    ecs_reset()
    let a = ecs_create()
    var big : Big
    big.matrix[0] = float4(1.0, 2.0, 3.0, 4.0)
    big.matrix[7] = float4(5.0, 6.0, 7.0, 8.0)
    ecs_add(a, big)
    ecs_add(a, Position(x = 1.0, y = 2.0, z = 3.0))
    ecs_add(a, Tag(id = 42ul))
    var seen = 0
    ecs_query() $(b : Big; var p : Position; tag : Tag) {
        seen += 1
        p.x += float(tag.id) + b.matrix[7].w
    }
    let p = ecs_get(type<Position>, a)
    print("big stride = {typeinfo sizeof(type<Big>)}, matched {seen}, pos.x = {p.x:.1f}\n")
}
