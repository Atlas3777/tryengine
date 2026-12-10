options gen2
options relaxed_assign = false

//! Relationship introspection and the hash-only add path used by tools: the editor knows a
//! relationship by hash and still has to add a pair with the type's default value.

require tryengine/ecs/Ecs
require tryengine/ecs/EcsMacros

var g_failures : int

def private Check(ok : bool; what : string) {
    if (ok) {
        print("  ok   {what}\n")
    } else {
        print("  FAIL {what}\n")
        g_failures++
    }
}

[Relationship]
struct Likes {}

[Relationship]
struct Owns {
    count : int = 0
}

[Relationship(exclusive)]
struct Equipped {}

[export]
def main() : int {
    Ecs::ecs_reset()

    let a = Spawn()
    let b = Spawn()
    let c = Spawn()

    Check(empty(Ecs::PairsOn(a)), "an entity without pairs has none")

    AddPair(a, Likes(), b)
    AddPair(a, Owns(count = 3), c)

    var pairs <- Ecs::PairsOn(a)
    Check(length(pairs) == 2, "PairsOn returns both pairs")
    var seen_likes = false
    var seen_owns = false
    for (p in pairs) {
        Check(Ecs::IsPairHash(p), "a pair id is synthetic")
        let rel = Ecs::PairRelationship(p)
        let target = Ecs::PairTarget(p)
        if (rel == Ecs::ecs_hash(type<Likes>) && target == b) {
            seen_likes = true
        }
        if (rel == Ecs::ecs_hash(type<Owns>) && target == c) {
            seen_owns = true
        }
    }
    Check(seen_likes && seen_owns, "pair ids decode to the relationship and target")

    var hashes <- Ecs::RelationshipHashes()
    Check(!empty(hashes), "RelationshipHashes is not empty")
    var likes_index = -1
    var owns_index = -1
    for (i in range(length(hashes))) {
        if (hashes[i] == Ecs::ecs_hash(type<Likes>)) {
            likes_index = i
        }
        if (hashes[i] == Ecs::ecs_hash(type<Owns>)) {
            owns_index = i
        }
        if (i > 0) {
            let prev_name = Ecs::RelationshipOf(hashes[i - 1]).name
            let name = Ecs::RelationshipOf(hashes[i]).name
            Check(prev_name <= name, "hashes are sorted by name")
        }
    }
    Check(likes_index >= 0 && owns_index >= 0, "both relationships are registered")
    Check(likes_index < owns_index, "Likes sorts before Owns")

    let d = Spawn()
    Check(Ecs::AddRelationshipByHash(a, Ecs::ecs_hash(type<Owns>), d), "the hash-only add finds the relationship")
    var value = Owns()
    Check(GetPair(a, type<Owns>, d, value), "the hash-only add created the pair")
    Check(value.count == 0, "the hash-only add uses the default value")

    AddPair(a, Owns(count = 7), d)
    Check(GetPair(a, type<Owns>, d, value), "the typed add keeps the pair")
    Check(value.count == 7, "the typed add overwrites the default value")

    let tag_target = Spawn()
    Check(Ecs::AddRelationshipByHash(a, Ecs::ecs_hash(type<Likes>), tag_target), "the hash-only add works for a tag relationship")
    Check(HasPair(a, type<Likes>, tag_target), "the tag pair exists")

    Check(!Ecs::AddRelationshipByHash(a, 12345ul, d), "an unknown relationship hash is rejected")

    // Exclusive replacement: the second target replaces the first.
    AddPair(a, Equipped(), b)
    AddPair(a, Equipped(), c)
    Check(TargetOf(a, type<Equipped>) == c, "an exclusive relationship keeps one target")
    var equipped <- TargetsOf(a, type<Equipped>)
    Check(length(equipped) == 1 && equipped[0] == c, "the old exclusive target is gone")

    // Deleting the target cleans the pair and PairsOn follows.
    Ecs::Destroy(c)
    Ecs::ecs_barrier()
    var after <- Ecs::PairsOn(a)
    for (p in after) {
        Check(Ecs::PairTarget(p) != c, "a destroyed target leaves no pair")
    }

    print("-- failures: {g_failures} --\n")
    return g_failures == 0 ? 0 : 1
}
