options gen2
options relaxed_assign = false

//! The world generator is pure script; this checks its contract before the UI depends on it:
//! every preset produces a non-empty normalized field at the requested resolution, the water
//! fraction follows the slider, the same seed reproduces the map and another seed does not.

require math
require tryeditor/core/WorldGen

var g_failures : int

def Check(ok : bool; what : string) {
    if (!ok) {
        g_failures++
        print("FAIL: {what}\n")
    }
}

def CountLand(heights : array<float>) : int {
    var land = 0
    for (height in heights) {
        if (height > 0.0f) {
            land++
        }
    }
    return land
}

def Same(a, b : array<float>) : bool {
    if (length(a) != length(b)) {
        return false
    }
    for (i in range(length(a))) {
        if (a[i] != b[i]) {
            return false
        }
    }
    return true
}

[export]
def main() : int {
    let size = 96u
    for (shape in range(3)) {
        var heights <- WorldGen::GenerateWorld(shape, 7u, size, size, 0.65f, 0.7f, 0.55f)
        Check(length(heights) == int(size * size), "the field has width * height samples")
        var max_height = 0.0f
        for (height in heights) {
            Check(height >= 0.0f && height <= 1.0f, "every height stays normalized")
            max_height = max(max_height, height)
        }
        Check(max_height > 0.9f, "the land reaches the top of the normalized range")
        let land = CountLand(heights)
        let fraction = float(land) / float(size * size)
        Check(fraction > 0.28f && fraction < 0.42f, "the water fraction follows the sea level")

        var again <- WorldGen::GenerateWorld(shape, 7u, size, size, 0.65f, 0.7f, 0.55f)
        Check(Same(heights, again), "the same seed reproduces the map")
        var other <- WorldGen::GenerateWorld(shape, 8u, size, size, 0.65f, 0.7f, 0.55f)
        Check(!Same(heights, other), "another seed changes the map")
    }
    if (g_failures == 0) {
        print("OK\n")
    } else {
        print("-- {g_failures} check(s) failed --\n")
    }
    return g_failures == 0 ? 0 : 1
}
