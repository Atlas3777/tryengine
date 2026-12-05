#!/usr/bin/env python3
"""Regenerate the editor's primitive meshes (`editor/assets/meshes/*.mesh`).

The files are committed MeshBinary v4 artifacts: each one is a unit primitive with per-vertex
normals and 0..1 UVs, positions around the origin, so an entity can be sized by a transform
(or by `MeshScale`) without rewriting geometry. Faces are wound so the cross product of a
triangle points along its outward normal, the same convention the glTF importer produces and
the renderer's back-face culling expects.

Run from the repository root:

    python3 tools/agent/make-primitives.py

The header layout mirrors engine_source/resources/include/engine/resources/binary/
MeshBinary.hpp. If MeshVersion changes there, update VERSION below and regenerate.

`tools/agent/mesh-probe.sh` re-reads every produced file through the real `MeshBinary::Unpack`
and checks the winding, bounds and attribute mask, so a change here is verified without the
editor.
"""

import math
import os
import struct
import sys

OUT_DIR = "editor/assets/meshes"

MAGIC = 0x4853454D  # 'M','E','S','H'
VERSION = 4
ATTR_NORMAL = 1 << 0
ATTR_TEXCOORD0 = 1 << 2
INDEX_FORMAT_UINT16 = 2  # resources::IndexFormat::UInt16
ATTR_STRIDE = 8  # normal (4) + texcoord0 (4)

# Stable identities: a scene references the uid from `<file>.uid`, so a generated mesh must
# keep the same id forever. The script writes the sidecar only when it is missing.
UIDS = {
    "cube": 7395470579360541591,
    "sphere": 7395470579360541592,
    "capsule": 7395470579360541593,
    "cylinder": 7395470579360541594,
    "plane": 7395470579360541595,
    # The ProBuilder unit box keeps the id its scene references already used.
    "unit_box": 9004562766053165195,
}

# (outward normal, four corners counter-clockwise seen from outside)
CUBE_FACES = [
    ((1, 0, 0), [(0.5, -0.5, -0.5), (0.5, 0.5, -0.5), (0.5, 0.5, 0.5), (0.5, -0.5, 0.5)]),
    ((-1, 0, 0), [(-0.5, -0.5, 0.5), (-0.5, 0.5, 0.5), (-0.5, 0.5, -0.5), (-0.5, -0.5, -0.5)]),
    ((0, 1, 0), [(-0.5, 0.5, -0.5), (-0.5, 0.5, 0.5), (0.5, 0.5, 0.5), (0.5, 0.5, -0.5)]),
    ((0, -1, 0), [(0.5, -0.5, -0.5), (0.5, -0.5, 0.5), (-0.5, -0.5, 0.5), (-0.5, -0.5, -0.5)]),
    ((0, 0, 1), [(-0.5, -0.5, 0.5), (0.5, -0.5, 0.5), (0.5, 0.5, 0.5), (-0.5, 0.5, 0.5)]),
    ((0, 0, -1), [(0.5, -0.5, -0.5), (-0.5, -0.5, -0.5), (-0.5, 0.5, -0.5), (0.5, 0.5, -0.5)]),
]

CUBE_UVS = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)]


def snorm8(value):
    return max(-127, min(127, int(round(value * 127.0))))


class Mesh:
    def __init__(self):
        self.positions = []
        self.normals = []
        self.uvs = []
        self.indices = []

    def vertex(self, position, normal, uv):
        self.positions.append(position)
        self.normals.append(normal)
        self.uvs.append(uv)
        return len(self.positions) - 1

    def triangle(self, a, b, c):
        self.indices += [a, b, c]

    def bounds(self):
        xs = [p[0] for p in self.positions]
        ys = [p[1] for p in self.positions]
        zs = [p[2] for p in self.positions]
        return (min(xs), min(ys), min(zs)), (max(xs), max(ys), max(zs))


def build_cube():
    mesh = Mesh()
    for normal, corners in CUBE_FACES:
        base = len(mesh.positions)
        for corner, uv in zip(corners, CUBE_UVS):
            mesh.vertex(corner, normal, uv)
        mesh.triangle(base, base + 1, base + 2)
        mesh.triangle(base, base + 2, base + 3)
    return mesh


# ---------------------------------------------------------------------------
# Lathe: a stack of rings, top to bottom, with a normal rule per ring.
# ---------------------------------------------------------------------------

class Ring:
    """One latitude ring of a lathe.

    mode is how the normal is derived:
      "point"  - a pole, normal is (0, 0, sign);
      "sphere" - a spherical cap centred at `center_z`, normal is (p - center) / radius;
      "radial" - a cylinder side, normal is the radial direction;
      "axis"   - a flat cap, normal is (0, 0, sign).
    `cap_uv` selects planar cap UVs instead of the wrapped side UVs. `skip_next` drops the band
    between this ring and the next one; it is how a cylinder re-uses the same rim position
    with two different normals without emitting degenerate quads.
    """

    def __init__(self, radius, z, mode, v, sign=1.0, center_z=0.0, cap_uv=False, skip_next=False):
        self.radius = radius
        self.z = z
        self.mode = mode
        self.v = v
        self.sign = sign
        self.center_z = center_z
        self.cap_uv = cap_uv
        self.skip_next = skip_next


def normal_at(ring, x, y, z):
    if ring.mode == "point":
        return (0.0, 0.0, ring.sign)
    if ring.mode == "axis":
        return (0.0, 0.0, ring.sign)
    if ring.mode == "radial":
        if ring.radius < 1e-9:
            return (0.0, 0.0, 0.0)
        return (x / ring.radius, y / ring.radius, 0.0)
    if ring.mode == "sphere":
        dx, dy, dz = x, y, z - ring.center_z
        length = math.sqrt(dx * dx + dy * dy + dz * dz)
        if length < 1e-9:
            return (0.0, 0.0, ring.sign)
        return (dx / length, dy / length, dz / length)
    raise ValueError(f"unknown ring mode {ring.mode}")


def build_lathe(rings, slices):
    mesh = Mesh()
    bases = []
    for ring in rings:
        base = len(mesh.positions)
        bases.append(base)
        for j in range(slices + 1):
            phi = 2.0 * math.pi * j / slices
            x = ring.radius * math.cos(phi)
            y = ring.radius * math.sin(phi)
            z = ring.z
            normal = normal_at(ring, x, y, z)
            if ring.cap_uv:
                uv = (x / 1.0 + 0.5, y / 1.0 + 0.5)
            else:
                uv = (j / slices, ring.v)
            mesh.vertex((x, y, z), normal, uv)

    eps = 1e-9
    for i in range(len(rings) - 1):
        top = rings[i]
        bottom = rings[i + 1]
        if top.skip_next:
            continue
        for j in range(slices):
            a = bases[i] + j
            b = bases[i + 1] + j
            a1 = a + 1
            b1 = b + 1
            if top.radius < eps:
                mesh.triangle(a, b, b1)
            elif bottom.radius < eps:
                mesh.triangle(a, b, a1)
            else:
                mesh.triangle(a, b, a1)
                mesh.triangle(a1, b, b1)
    return mesh


def build_sphere(radius=0.5, stacks=24, slices=32):
    rings = []
    for i in range(stacks + 1):
        t = i / stacks
        theta = t * math.pi
        rings.append(Ring(radius * math.sin(theta), radius * math.cos(theta), "sphere", t,
                          center_z=0.0))
    return build_lathe(rings, slices)


def build_capsule(radius=0.5, half_height=0.5, cap_rings=8, slices=24):
    rings = []
    rings.append(Ring(0.0, half_height + radius, "point", 0.0, sign=1.0))
    for k in range(1, cap_rings + 1):
        angle = (k / cap_rings) * math.pi * 0.5
        rings.append(Ring(radius * math.sin(angle), half_height + radius * math.cos(angle),
                          "sphere", k / (2 * cap_rings), center_z=half_height))
    # The last top cap ring sits at z = +half_height with a radial normal already; the first
    # bottom ring below is the cylinder's lower rim.
    rings.append(Ring(radius, -half_height, "radial", 0.5 + 1.0 / (2 * cap_rings)))
    for k in range(cap_rings - 1, 0, -1):
        angle = (k / cap_rings) * math.pi * 0.5
        rings.append(Ring(radius * math.sin(angle), -half_height - radius * math.cos(angle),
                          "sphere", 1.0 - k / (2 * cap_rings), center_z=-half_height))
    rings.append(Ring(0.0, -half_height - radius, "point", 1.0, sign=-1.0))
    return build_lathe(rings, slices)


def build_cylinder(radius=0.5, half_height=0.5, slices=32):
    rings = [
        Ring(0.0, half_height, "axis", 1.0, sign=1.0, cap_uv=True),
        Ring(radius, half_height, "axis", 1.0, sign=1.0, cap_uv=True, skip_next=True),
        Ring(radius, half_height, "radial", 1.0),
        Ring(radius, -half_height, "radial", 0.0, skip_next=True),
        Ring(radius, -half_height, "axis", 0.0, sign=-1.0, cap_uv=True),
        Ring(0.0, -half_height, "axis", 0.0, sign=-1.0, cap_uv=True),
    ]
    return build_lathe(rings, slices)


def build_plane(size=1.0):
    half = size * 0.5
    mesh = Mesh()
    mesh.vertex((-half, -half, 0.0), (0.0, 0.0, 1.0), (0.0, 0.0))
    mesh.vertex((half, -half, 0.0), (0.0, 0.0, 1.0), (1.0, 0.0))
    mesh.vertex((half, half, 0.0), (0.0, 0.0, 1.0), (1.0, 1.0))
    mesh.vertex((-half, half, 0.0), (0.0, 0.0, 1.0), (0.0, 1.0))
    mesh.triangle(0, 1, 2)
    mesh.triangle(0, 2, 3)
    return mesh


def validate_winding(mesh):
    def sub(a, b):
        return tuple(x - y for x, y in zip(a, b))

    def cross(a, b):
        return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])

    def dot(a, b):
        return sum(x * y for x, y in zip(a, b))

    for t in range(len(mesh.indices) // 3):
        i0, i1, i2 = mesh.indices[t * 3:t * 3 + 3]
        face = cross(sub(mesh.positions[i1], mesh.positions[i0]),
                     sub(mesh.positions[i2], mesh.positions[i0]))
        if dot(face, face) < 1e-12:
            continue
        normal = tuple((mesh.normals[i0][k] + mesh.normals[i1][k] + mesh.normals[i2][k]) / 3.0
                       for k in range(3))
        if dot(face, normal) <= 0.0:
            raise AssertionError(f"triangle {t} is wound against its normal")


def pack(mesh):
    validate_winding(mesh)
    bmin, bmax = mesh.bounds()
    radius = max(math.sqrt(p[0] ** 2 + p[1] ** 2 + p[2] ** 2) for p in mesh.positions)

    position_bytes = b"".join(struct.pack("<3f", *p) for p in mesh.positions)
    attribute_bytes = b""
    for normal, uv in zip(mesh.normals, mesh.uvs):
        attribute_bytes += struct.pack("<4b", snorm8(normal[0]), snorm8(normal[1]), snorm8(normal[2]), 0)
        attribute_bytes += struct.pack("<2e", uv[0], uv[1])
    if len(mesh.positions) > 65535:
        raise ValueError("primitive has more than 65535 vertices; switch the index format")
    index_bytes = b"".join(struct.pack("<H", i) for i in mesh.indices)

    header = struct.pack(
        "<IIIIIHBB3f3ffIQ",
        MAGIC,
        VERSION,
        len(mesh.positions),
        len(mesh.indices),
        ATTR_NORMAL | ATTR_TEXCOORD0,
        ATTR_STRIDE,
        INDEX_FORMAT_UINT16,
        0,  # padding
        bmin[0], bmin[1], bmin[2],
        bmax[0], bmax[1], bmax[2],
        radius,
        0,  # padding2
        0,  # default_material
    )
    assert len(header) == 64, len(header)
    return header + position_bytes + attribute_bytes + index_bytes


def write_mesh(name, mesh):
    path = os.path.join(OUT_DIR, f"{name}.mesh")
    data = pack(mesh)
    with open(path, "wb") as f:
        f.write(data)

    uid_path = path + ".uid"
    if not os.path.exists(uid_path):
        with open(uid_path, "w", encoding="ascii") as f:
            f.write(f"{UIDS[name]}\n")
    print(f"wrote {path}: {len(data)} bytes, {len(mesh.positions)} vertices, {len(mesh.indices)} indices")


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    meshes = {
        "cube": build_cube(),
        "unit_box": build_cube(),
        "sphere": build_sphere(),
        "capsule": build_capsule(),
        "cylinder": build_cylinder(),
        "plane": build_plane(),
    }
    for name, mesh in meshes.items():
        write_mesh(name, mesh)
    return 0


if __name__ == "__main__":
    sys.exit(main())
