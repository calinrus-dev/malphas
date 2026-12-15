#!/usr/bin/env python3
"""Headless Blender 5.x procedural CAD/architectural builder for "The Malphas Sanctum".

Run via:
    /usr/bin/blender --background --python scripts/build_sanctum_scene.py

Exports `assets/malphas_sanctum.glb` containing 10 high-resolution, beveled, isotropic-UV
architectural & look-dev meshes (`00..09`) and 10 calibrated PBR materials (`01..10`) ready
for `scripts/malphas_baker.py`. Zero runtime Blender dependency: CI bakes the `.glb` with
pure Python stdlib.
"""
from __future__ import annotations

import json
import math
import struct
from pathlib import Path

import bpy
import bmesh
from mathutils import Euler, Matrix, Vector

ROOT = Path(__file__).resolve().parent.parent
OUT_GLB = ROOT / "assets" / "malphas_sanctum.glb"

# Exact approved Round 3 minimalist Raven-Architect M mark coordinates (240x240 SVG space)
_MARK_LEFT = [(36.0, 99.0), (66.0, 116.32), (66.0, 186.0), (36.0, 168.68)]
_MARK_RIGHT = [(204.0, 99.0), (174.0, 116.32), (174.0, 186.0), (204.0, 168.68)]
_MARK_SPINE = [(104.0, 148.0), (120.0, 138.76), (136.0, 148.0), (136.0, 205.0), (120.0, 214.24), (104.0, 205.0)]
_MARK_WINGR = [(143.0, 77.50), (182.0, 55.30), (204.0, 68.00), (204.0, 84.85), (160.0, 110.25)]
_MARK_RAVEN = [
    (36.0, 68.0), (58.0, 55.30), (110.0, 85.32), (136.0, 88.20),
    (150.0, 96.00), (169.0, 135.00), (140.0, 118.50), (124.0, 121.50),
    (109.0, 127.00), (36.0, 84.85),
]
# Bold pierced angular raptor eye slit (slightly expanded for unmistakable 3D light cutout)
_MARK_EYE = [(119.0, 94.0), (140.5, 97.4), (135.5, 105.0), (117.5, 100.6)]


def clear_scene() -> None:
    bpy.ops.wm.read_factory_settings(use_empty=True)


def make_pbr_material(
    name: str,
    albedo: tuple[float, float, float],
    roughness: float,
    metallic: float,
    emissive: tuple[float, float, float] = (0.0, 0.0, 0.0),
) -> bpy.types.Material:
    mat = bpy.data.materials.new(name=name)
    nt = mat.node_tree
    bsdf = next((n for n in nt.nodes if n.type == "BSDF_PRINCIPLED"), None)
    if bsdf is None:
        bsdf = nt.nodes.new("ShaderNodeBsdfPrincipled")
    bsdf.inputs["Base Color"].default_value = (albedo[0], albedo[1], albedo[2], 1.0)
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic
    em_max = max(emissive)
    if em_max > 1e-4:
        bsdf.inputs["Emission Color"].default_value = (
            emissive[0] / max(em_max, 1.0),
            emissive[1] / max(em_max, 1.0),
            emissive[2] / max(em_max, 1.0),
            1.0,
        )
        bsdf.inputs["Emission Strength"].default_value = max(em_max, 1.0)
    return mat


def box_project_uvs_world(
    bm: bmesh.types.BMesh,
    world_scale: tuple[float, float, float],
    tile_meters: float = 1.6,
) -> None:
    """Isotropic world-space triplanar UVs accounting for ECS instance scale (zero stretched walls!)."""
    uv_layer = bm.loops.layers.uv.verify()
    bm.faces.ensure_lookup_table()
    # Blender (x, y, z) maps to glTF (x, -z, y); world_scale is passed in Blender (sx, sy_depth, sz_height)
    sx, sy, sz = world_scale
    inv = 1.0 / max(tile_meters, 0.05)
    for face in bm.faces:
        n = face.normal
        ax, ay, az = abs(n.x) / max(sx, 0.05), abs(n.y) / max(sy, 0.05), abs(n.z) / max(sz, 0.05)
        for loop in face.loops:
            px, py, pz = loop.vert.co.x * sx, loop.vert.co.y * sy, loop.vert.co.z * sz
            if az >= ax and az >= ay:
                u, v = px * inv + 0.5, py * inv + 0.5
            elif ax >= ay and ax >= az:
                u, v = py * inv + 0.5, pz * inv + 0.5
            else:
                u, v = px * inv + 0.5, pz * inv + 0.5
            loop[uv_layer].uv = (u, v)


def normalize_bmesh(bm: bmesh.types.BMesh, uniform: bool = True) -> None:
    if not bm.verts:
        return
    xs = [v.co.x for v in bm.verts]
    ys = [v.co.y for v in bm.verts]
    zs = [v.co.z for v in bm.verts]
    cx, cy, cz = (min(xs) + max(xs)) * 0.5, (min(ys) + max(ys)) * 0.5, (min(zs) + max(zs)) * 0.5
    dx, dy, dz = max(max(xs) - min(xs), 1e-6), max(max(ys) - min(ys), 1e-6), max(max(zs) - min(zs), 1e-6)
    if uniform:
        inv = 1.0 / max(dx, dy, dz)
        sx = sy = sz = inv
    else:
        sx, sy, sz = 1.0 / dx, 1.0 / dy, 1.0 / dz
    for v in bm.verts:
        v.co.x = (v.co.x - cx) * sx
        v.co.y = (v.co.y - cy) * sy
        v.co.z = (v.co.z - cz) * sz


def _merge_bmesh(dst: bmesh.types.BMesh, src: bmesh.types.BMesh) -> None:
    src.verts.ensure_lookup_table()
    vmap = [dst.verts.new(v.co) for v in src.verts]
    for f in src.faces:
        try:
            dst.faces.new([vmap[v.index] for v in f.verts])
        except ValueError:
            pass


def add_beveled_box(
    bm: bmesh.types.BMesh,
    center: tuple[float, float, float],
    size: tuple[float, float, float],
    bevel: float = 0.0,
    segments: int = 2,
    rot_euler: tuple[float, float, float] = (0.0, 0.0, 0.0),
) -> None:
    sub = bmesh.new()
    bmesh.ops.create_cube(sub, size=1.0)
    bmesh.ops.scale(sub, vec=Vector(size), verts=sub.verts)
    if bevel > 1e-5:
        bmesh.ops.bevel(
            sub, geom=list(sub.edges), offset=bevel, offset_type="OFFSET",
            segments=segments, profile=0.55, affect="EDGES", clamp_overlap=True,
        )
    if any(abs(a) > 1e-6 for a in rot_euler):
        bmesh.ops.transform(sub, matrix=Euler(rot_euler, "XYZ").to_matrix().to_4x4(), verts=sub.verts)
    bmesh.ops.translate(sub, vec=Vector(center), verts=sub.verts)
    _merge_bmesh(bm, sub)
    sub.free()


def add_cylinder(
    bm: bmesh.types.BMesh,
    center: tuple[float, float, float],
    r1: float,
    r2: float,
    depth: float,
    segs: int = 24,
    bevel: float = 0.0,
    rot_euler: tuple[float, float, float] = (0.0, 0.0, 0.0),
) -> None:
    sub = bmesh.new()
    bmesh.ops.create_cone(sub, cap_ends=True, cap_tris=False, segments=segs, radius1=r1, radius2=r2, depth=depth)
    if bevel > 1e-5:
        bmesh.ops.bevel(
            sub, geom=list(sub.edges), offset=bevel, offset_type="OFFSET",
            segments=2, profile=0.55, affect="EDGES", clamp_overlap=True,
        )
    if any(abs(a) > 1e-6 for a in rot_euler):
        bmesh.ops.transform(sub, matrix=Euler(rot_euler, "XYZ").to_matrix().to_4x4(), verts=sub.verts)
    bmesh.ops.translate(sub, vec=Vector(center), verts=sub.verts)
    _merge_bmesh(bm, sub)
    sub.free()


def add_extruded_poly_y(
    bm: bmesh.types.BMesh,
    pts_xz: list[tuple[float, float]],
    y_front: float,
    y_back: float,
    bevel: float = 0.014,
    segments: int = 2,
) -> None:
    sub = bmesh.new()
    area = 0.0
    n = len(pts_xz)
    for i in range(n):
        x0, z0 = pts_xz[i]
        x1, z1 = pts_xz[(i + 1) % n]
        area += (x0 * z1 - x1 * z0)
    ordered = list(pts_xz) if area > 0.0 else list(reversed(pts_xz))
    verts = [sub.verts.new((x, y_front, z)) for x, z in ordered]
    face = sub.faces.new(verts)
    res = bmesh.ops.extrude_face_region(sub, geom=[face])
    ext_verts = [g for g in res["geom"] if isinstance(g, bmesh.types.BMVert)]
    bmesh.ops.translate(sub, vec=Vector((0.0, y_back - y_front, 0.0)), verts=ext_verts)
    bmesh.ops.recalc_face_normals(sub, faces=sub.faces)
    if bevel > 1e-5:
        bmesh.ops.bevel(
            sub, geom=list(sub.edges), offset=bevel, offset_type="OFFSET",
            segments=segments, profile=0.55, affect="EDGES", clamp_overlap=True,
        )
    bmesh.ops.triangulate(sub, faces=sub.faces)
    _merge_bmesh(bm, sub)
    sub.free()


def finalize_object(
    name: str,
    bm: bmesh.types.BMesh,
    mat: bpy.types.Material,
    uniform_norm: bool,
    world_scale: tuple[float, float, float],
    tile_meters: float = 1.6,
    auto_smooth_deg: float = 36.0,
) -> bpy.types.Object:
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    normalize_bmesh(bm, uniform=uniform_norm)
    box_project_uvs_world(bm, world_scale=world_scale, tile_meters=tile_meters)
    bmesh.ops.triangulate(bm, faces=bm.faces)

    mesh = bpy.data.meshes.new(name)
    bm.to_mesh(mesh)
    bm.free()

    mesh.polygons.foreach_set("use_smooth", [True] * len(mesh.polygons))
    obj = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(obj)
    obj.data.materials.append(mat)

    if auto_smooth_deg < 179.0:
        es = obj.modifiers.new("EdgeSplit", "EDGE_SPLIT")
        es.use_edge_angle = True
        es.split_angle = math.radians(auto_smooth_deg)
        es.use_edge_sharp = False
        bpy.context.view_layer.objects.active = obj
        obj.select_set(True)
        bpy.ops.object.modifier_apply(modifier=es.name)
        obj.select_set(False)
    return obj


def _svg_to_xz(pts: list[tuple[float, float]]) -> list[tuple[float, float]]:
    return [((x - 120.0) / 168.0, (214.24 - y) / 168.0) for x, y in pts]


def build_00_raven_monolith(mat: bpy.types.Material) -> bpy.types.Object:
    """Hero 3-Slab Raven-Architect M Obsidian Titanium Monument with recessed cantilevered tension core."""
    # Pierce the angular negative-space eye slit cleanly through the hero Raven crown slab
    bm_raven = bmesh.new()
    add_extruded_poly_y(bm_raven, _svg_to_xz(_MARK_RAVEN), -0.22, 0.14, bevel=0.015, segments=2)
    m_raven = bpy.data.meshes.new("_tmp_raven")
    bm_raven.to_mesh(m_raven)
    bm_raven.free()
    o_raven = bpy.data.objects.new("_tmp_raven", m_raven)
    bpy.context.collection.objects.link(o_raven)

    bm_eye = bmesh.new()
    add_extruded_poly_y(bm_eye, _svg_to_xz(_MARK_EYE), -0.45, 0.45, bevel=0.0, segments=1)
    m_eye = bpy.data.meshes.new("_tmp_eye")
    bm_eye.to_mesh(m_eye)
    bm_eye.free()
    o_eye = bpy.data.objects.new("_tmp_eye", m_eye)
    bpy.context.collection.objects.link(o_eye)

    bmod = o_raven.modifiers.new("EyeCut", "BOOLEAN")
    bmod.operation = "DIFFERENCE"
    bmod.object = o_eye
    bmod.solver = "EXACT"
    bpy.context.view_layer.objects.active = o_raven
    o_raven.select_set(True)
    bpy.ops.object.modifier_apply(modifier=bmod.name)
    o_raven.select_set(False)

    bm = bmesh.new()
    bm.from_mesh(o_raven.data)
    bpy.data.objects.remove(o_raven, do_unlink=True)
    bpy.data.objects.remove(o_eye, do_unlink=True)
    bpy.data.meshes.remove(m_raven)
    bpy.data.meshes.remove(m_eye)

    # Solid recessed backing plate tightly fitted inside the eye cavity (zero protrusion above brow, zero green tunnel!)
    add_beveled_box(bm, (0.05, 0.09, 0.68), (0.16, 0.05, 0.085), bevel=0.004, segments=1)

    # Front architectural cantilevered slabs (monolithic full-height side pillars grounded cleanly on basalt plinth!)
    left_grounded = [(36.0, 99.0), (66.0, 116.32), (66.0, 214.24), (36.0, 214.24)]
    right_grounded = [(204.0, 99.0), (174.0, 116.32), (174.0, 214.24), (204.0, 214.24)]
    add_extruded_poly_y(bm, _svg_to_xz(left_grounded), -0.18, 0.16, bevel=0.015, segments=2)
    add_extruded_poly_y(bm, _svg_to_xz(right_grounded), -0.18, 0.16, bevel=0.015, segments=2)
    add_extruded_poly_y(bm, _svg_to_xz(_MARK_SPINE), -0.14, 0.16, bevel=0.014, segments=2)
    add_extruded_poly_y(bm, _svg_to_xz(_MARK_WINGR), -0.16, 0.14, bevel=0.014, segments=2)

    # Slim recessed rear structural spine tying the cantilevered slabs cleanly in deep shadow
    add_beveled_box(bm, (-0.41, 0.11, 0.56), (0.08, 0.08, 0.30), bevel=0.008, segments=2)
    add_beveled_box(bm, (0.41, 0.11, 0.56), (0.08, 0.08, 0.30), bevel=0.008, segments=2)
    add_beveled_box(bm, (0.0, 0.12, 0.52), (0.12, 0.08, 0.34), bevel=0.008, segments=2)
    add_beveled_box(bm, (0.0, 0.13, 0.55), (0.76, 0.045, 0.055), bevel=0.006, segments=1)

    return finalize_object("00_raven_monolith", bm, mat, uniform_norm=True, world_scale=(2.06, 1.38, 2.12), tile_meters=1.1, auto_smooth_deg=34.0)


def _add_smooth_chamfered_ring(
    bm: bmesh.types.BMesh,
    major_r: float,
    width: float,
    thick: float,
    segs: int,
    rot_euler: tuple[float, float, float],
) -> None:
    """High-resolution 72-segment machined bevel ring with zero visible polygon stepping."""
    sub = bmesh.new()
    hw, ht = width * 0.5, thick * 0.5
    ch = min(hw, ht) * 0.28
    profile = [
        (-ht + ch, -hw), (ht - ch, -hw),
        (ht, -hw + ch), (ht, hw - ch),
        (ht - ch, hw), (-ht + ch, hw),
        (-ht, hw - ch), (-ht, -hw + ch),
    ]
    n_p = len(profile)
    rings: list[list[bmesh.types.BMVert]] = []
    for s in range(segs):
        a = (s / float(segs)) * 2.0 * math.pi
        ca, sa = math.cos(a), math.sin(a)
        rings.append([sub.verts.new((ca * (major_r + dr), sa * (major_r + dr), dz)) for dr, dz in profile])
    for s in range(segs):
        r0, r1 = rings[s], rings[(s + 1) % segs]
        for k in range(n_p):
            kn = (k + 1) % n_p
            sub.faces.new((r0[k], r0[kn], r1[kn], r1[k]))
    bmesh.ops.transform(sub, matrix=Euler(rot_euler, "XYZ").to_matrix().to_4x4(), verts=sub.verts)
    bmesh.ops.recalc_face_normals(sub, faces=sub.faces)
    _merge_bmesh(bm, sub)
    sub.free()


def build_01_armillary_gyro(mat: bpy.types.Material) -> bpy.types.Object:
    """High-res 72-segment machined Amber Brass Astrolabe Armillary mounted on a tiered museum plinth."""
    bm = bmesh.new()
    # 3 concentric 72-segment chamfered gimbal rings + fine vernier meridian band
    _add_smooth_chamfered_ring(bm, 0.43, 0.056, 0.026, 72, (math.radians(18.0), math.radians(12.0), 0.0))
    _add_smooth_chamfered_ring(bm, 0.35, 0.048, 0.022, 72, (math.radians(74.0), math.radians(-28.0), math.radians(22.0)))
    _add_smooth_chamfered_ring(bm, 0.275, 0.040, 0.020, 64, (math.radians(-46.0), math.radians(54.0), math.radians(-16.0)))

    # Slender machined gimbal axis rods + pivot collars
    for ax in (
        (math.radians(18.0), math.radians(12.0), 0.0),
        (math.radians(74.0), math.radians(-28.0), math.radians(22.0)),
    ):
        add_cylinder(bm, (0.0, 0.0, 0.0), 0.015, 0.015, 0.86, segs=24, bevel=0.002, rot_euler=ax)

    # Smooth subdivided polished brass astronomical core sphere
    core = bmesh.new()
    bmesh.ops.create_icosphere(core, subdivisions=3, radius=0.145)
    _merge_bmesh(bm, core)
    core.free()

    # Elegant museum cradle stem + stepped circular machined pedestal (keeps astrolabe proudly elevated)
    add_cylinder(bm, (0.0, 0.0, -0.45), 0.036, 0.026, 0.16, segs=32, bevel=0.004)
    add_cylinder(bm, (0.0, 0.0, -0.55), 0.24, 0.19, 0.075, segs=48, bevel=0.010)
    add_cylinder(bm, (0.0, 0.0, -0.64), 0.31, 0.29, 0.11, segs=48, bevel=0.012)

    return finalize_object("01_armillary_gyro", bm, mat, uniform_norm=True, world_scale=(1.18, 1.18, 1.28), tile_meters=0.8, auto_smooth_deg=42.0)


def build_02_jade_toroid(mat: bpy.types.Material) -> bpy.types.Object:
    """High-resolution 72x36 smooth sculpted Imperial Jade sculptural ring on a sleek museum plinth."""
    bm = bmesh.new()
    # True high-res smooth torus with gentle architectural flattened oval profile (ZERO polygonal clay facets!)
    sub = bmesh.new()
    maj_s, min_s = 72, 36
    R = 0.34
    rx, rz = 0.115, 0.138  # refined museum sculptural cross-section
    rings: list[list[bmesh.types.BMVert]] = []
    for i in range(maj_s):
        th = (i / float(maj_s)) * 2.0 * math.pi
        ct, st = math.cos(th), math.sin(th)
        rv = []
        for j in range(min_s):
            ph = (j / float(min_s)) * 2.0 * math.pi
            cp, sp = math.cos(ph), math.sin(ph)
            # Subtle superellipse flattening (power 0.82) for crisp architectural highlight line
            r_off = math.copysign(abs(cp) ** 0.84, cp) * rx
            z_off = math.copysign(abs(sp) ** 0.84, sp) * rz
            rad = R + r_off
            rv.append(sub.verts.new((ct * rad, st * rad, z_off)))
        rings.append(rv)
    for i in range(maj_s):
        r0, r1 = rings[i], rings[(i + 1) % maj_s]
        for j in range(min_s):
            jn = (j + 1) % min_s
            sub.faces.new((r0[j], r0[jn], r1[jn], r1[j]))
    # Stand vertically with an artistic slight turn (sits cleanly in the brass cradle atop the dark basalt plinth!)
    bmesh.ops.transform(sub, matrix=Euler((math.radians(90.0), 0.0, math.radians(14.0)), "XYZ").to_matrix().to_4x4(), verts=sub.verts)
    bmesh.ops.recalc_face_normals(sub, faces=sub.faces)
    _merge_bmesh(bm, sub)
    sub.free()

    return finalize_object("02_jade_toroid", bm, mat, uniform_norm=True, world_scale=(1.12, 1.12, 1.12), tile_meters=0.9, auto_smooth_deg=52.0)


def build_03_sanctum_floor(mat: bpy.types.Material) -> bpy.types.Object:
    """Dark honed black basalt deck, coping rim, Raven 2-tier hex pedestal & Jade museum plinth (exact meters!)."""
    bm = bmesh.new()
    # Exact meter coordinates centered at world (0.0, -0.05, +0.25): X[-4.60,4.60], Y_b[-4.80,4.80], Z_b[-0.44,+0.34]
    # Sub-floor pool bed slab (world Y in [-0.44, -0.14])
    add_beveled_box(bm, (0.0, 0.0, -0.29), (9.20, 9.60, 0.30), bevel=0.010, segments=1)
    # 4 perimeter dark honed basalt walkways framing sunken Obsidian Mirror Pool X[-1.85,+1.85], Y_b[-1.30,+2.00]
    add_beveled_box(bm, (-3.225, 0.0, -0.07), (2.75, 9.60, 0.14), bevel=0.012, segments=2)
    add_beveled_box(bm, (3.225, 0.0, -0.07), (2.75, 9.60, 0.14), bevel=0.012, segments=2)
    add_beveled_box(bm, (0.0, 3.40, -0.07), (3.70, 2.80, 0.14), bevel=0.012, segments=2)
    add_beveled_box(bm, (0.0, -3.05, -0.07), (3.70, 3.50, 0.14), bevel=0.012, segments=2)
    # Raised 3.8cm beveled basalt coping curb framing all 4 edges of the sunken liquid-black obsidian pool
    add_beveled_box(bm, (-1.92, 0.35, 0.014), (0.14, 3.58, 0.048), bevel=0.010, segments=2)
    add_beveled_box(bm, (1.92, 0.35, 0.014), (0.14, 3.58, 0.048), bevel=0.010, segments=2)
    add_beveled_box(bm, (0.0, 2.07, 0.014), (3.70, 0.14, 0.048), bevel=0.010, segments=2)
    add_beveled_box(bm, (0.0, -1.37, 0.014), (3.70, 0.14, 0.048), bevel=0.010, segments=2)

    # Hero 2-tier beveled hexagonal honed black basalt Raven Pedestal rising from the mirror basin (world Z = -0.17 -> Y_b = +0.42)
    for z0, h, rad, bev in ((0.01, 0.30, 1.24, 0.018), (0.185, 0.055, 1.03, 0.008), (0.275, 0.13, 1.11, 0.016)):
        sub = bmesh.new()
        bmesh.ops.create_cone(sub, cap_ends=True, cap_tris=False, segments=6, radius1=rad, radius2=rad * 0.97, depth=h)
        bmesh.ops.rotate(sub, matrix=Matrix.Rotation(math.radians(30.0), 3, "Z"), verts=sub.verts)
        bmesh.ops.bevel(sub, geom=list(sub.edges), offset=bev, offset_type="OFFSET", segments=2, profile=0.55, affect="EDGES", clamp_overlap=True)
        bmesh.ops.translate(sub, vec=Vector((0.0, 0.42, z0)), verts=sub.verts)
        _merge_bmesh(bm, sub)
        sub.free()

    # Sleek 2-tier honed black basalt museum plinth on right walkway for the Imperial Jade Toroid (world X=+2.22, Z=+0.25 -> Y_b=0.0)
    add_beveled_box(bm, (2.22, 0.0, 0.07), (0.66, 0.48, 0.14), bevel=0.016, segments=3)
    add_beveled_box(bm, (2.22, 0.0, 0.195), (0.50, 0.35, 0.11), bevel=0.014, segments=3)

    return finalize_object("03_sanctum_floor", bm, mat, uniform_norm=False, world_scale=(9.20, 9.60, 0.78), tile_meters=2.2, auto_smooth_deg=35.0)


def build_04_fluted_pilaster(mat: bpy.types.Material) -> bpy.types.Object:
    """Monumental 16-flute brutalist basalt architectural column with multi-step beveled plinth & capital."""
    bm = bmesh.new()
    # Multi-step beveled plinth base & Doric/brutalist capital
    add_beveled_box(bm, (0.0, 0.0, -0.455), (0.98, 0.98, 0.09), bevel=0.020, segments=3)
    add_beveled_box(bm, (0.0, 0.0, -0.385), (0.82, 0.82, 0.06), bevel=0.016, segments=3)
    add_cylinder(bm, (0.0, 0.0, -0.335), 0.40, 0.36, 0.045, segs=48, bevel=0.008)
    add_beveled_box(bm, (0.0, 0.0, 0.455), (0.98, 0.98, 0.09), bevel=0.020, segments=3)
    add_beveled_box(bm, (0.0, 0.0, 0.385), (0.82, 0.82, 0.06), bevel=0.016, segments=3)
    add_cylinder(bm, (0.0, 0.0, 0.335), 0.36, 0.40, 0.045, segs=48, bevel=0.008)

    # Smooth 96-segment 16-flute concave architectural shaft
    sub = bmesh.new()
    segs = 96
    flutes = 16
    z_rings = (-0.32, -0.29, 0.29, 0.32)
    r_rings = (0.365, 0.34, 0.32, 0.355)
    rings: list[list[bmesh.types.BMVert]] = []
    for ri, (z, br) in enumerate(zip(z_rings, r_rings)):
        is_shaft = ri in (1, 2)
        rv = []
        for s in range(segs):
            a = (s / float(segs)) * 2.0 * math.pi
            flute = -0.038 * (abs(math.sin(a * flutes * 0.5)) ** 0.72) if is_shaft else 0.0
            rad = br + flute
            rv.append(sub.verts.new((math.cos(a) * rad, math.sin(a) * rad, z)))
        rings.append(rv)
    for ri in range(len(rings) - 1):
        r0, r1 = rings[ri], rings[ri + 1]
        for s in range(segs):
            sn = (s + 1) % segs
            sub.faces.new((r0[s], r0[sn], r1[sn], r1[s]))
    sub.faces.new(list(reversed(rings[0])))
    sub.faces.new(rings[-1])
    bmesh.ops.recalc_face_normals(sub, faces=sub.faces)
    _merge_bmesh(bm, sub)
    sub.free()

    return finalize_object("04_fluted_pilaster", bm, mat, uniform_norm=False, world_scale=(0.68, 0.68, 3.85), tile_meters=1.4, auto_smooth_deg=34.0)


def build_05_skylight_cove(mat: bpy.types.Material) -> bpy.types.Object:
    """Recessed warm 3000K architectural alabaster cove diffuser beam."""
    bm = bmesh.new()
    add_beveled_box(bm, (0.0, 0.0, 0.0), (1.00, 1.00, 0.50), bevel=0.04, segments=2)
    return finalize_object("05_skylight_cove", bm, mat, uniform_norm=False, world_scale=(3.40, 0.25, 0.14), tile_meters=1.2, auto_smooth_deg=35.0)


def build_06_brise_soleil_wall(mat: bpy.types.Material) -> bpy.types.Object:
    """Left architectural basalt brise-soleil louver wall with 5 tall clerestory light slits.

    Direct low-angle sunlight pours cleanly through the 5 tall open louver bays, carving
    unmistakable razor-sharp diagonal RT-1 sun shafts across the basalt floor & Raven Monolith!
    """
    bm = bmesh.new()
    # Low perimeter basalt plinth sill & heavy top stone lintel
    add_beveled_box(bm, (0.0, 0.0, -0.44), (0.94, 1.00, 0.12), bevel=0.012, segments=2)
    add_beveled_box(bm, (0.0, 0.0, 0.43), (0.94, 1.00, 0.14), bevel=0.012, segments=2)
    # Front & rear structural corner piers
    add_beveled_box(bm, (0.0, -0.46, 0.0), (0.94, 0.08, 0.76), bevel=0.012, segments=2)
    add_beveled_box(bm, (0.0, 0.46, 0.0), (0.94, 0.08, 0.76), bevel=0.012, segments=2)
    # 4 deep monumental angled basalt brise-soleil blades framing 5 dramatic open sun portals!
    # Spaced so a wide golden key-shaft slices directly across the Raven Monolith brow & beak!
    for y_pos in (-0.34, -0.17, 0.09, 0.29):
        add_beveled_box(
            bm,
            (0.0, y_pos, 0.0),
            (0.84, 0.052, 0.78),
            bevel=0.010,
            segments=2,
            rot_euler=(0.0, 0.0, math.radians(-16.0)),
        )
    return finalize_object("06_brise_soleil_wall", bm, mat, uniform_norm=False, world_scale=(0.76, 8.80, 4.00), tile_meters=1.6, auto_smooth_deg=34.0)


def build_07_fluted_travertine_wall(mat: bpy.types.Material) -> bpy.types.Object:
    """Right monumental fluted warm ochre travertine wall (catches direct sun shafts & bounces warm Sirius GI)."""
    bm = bmesh.new()
    add_beveled_box(bm, (0.14, 0.0, 0.0), (0.72, 1.00, 1.00), bevel=0.010, segments=1)
    add_beveled_box(bm, (-0.12, 0.0, -0.44), (0.76, 1.00, 0.12), bevel=0.012, segments=2)
    add_beveled_box(bm, (-0.12, 0.0, 0.44), (0.76, 1.00, 0.12), bevel=0.012, segments=2)
    # 18 deep vertical fluted architectural travertine pilasters catching raking sun & casting crisp micro-shadows
    n_ribs = 18
    for i in range(n_ribs):
        y = -0.465 + (i + 0.5) * (0.93 / n_ribs)
        add_beveled_box(bm, (-0.34, y, 0.0), (0.28, 0.028, 0.78), bevel=0.007, segments=2)
    return finalize_object("07_fluted_travertine_wall", bm, mat, uniform_norm=False, world_scale=(0.52, 8.80, 4.00), tile_meters=1.6, auto_smooth_deg=34.0)


def build_08_rear_niche_wall(mat: bpy.types.Material) -> bpy.types.Object:
    """Deep dark obsidian-emerald patinated bronze architectural apse framing the Raven Monolith."""
    bm = bmesh.new()
    # Deep monolithic crown entablature sealing upper viewport edge hermetically (ZERO black sky void!)
    add_beveled_box(bm, (0.0, 0.24, 0.0), (1.00, 0.52, 1.00), bevel=0.010, segments=1)
    add_beveled_box(bm, (-0.36, -0.14, 0.0), (0.28, 0.72, 1.00), bevel=0.014, segments=2)
    add_beveled_box(bm, (0.36, -0.14, 0.0), (0.28, 0.72, 1.00), bevel=0.014, segments=2)
    add_beveled_box(bm, (0.0, -0.14, 0.36), (0.46, 0.72, 0.28), bevel=0.014, segments=2)
    add_beveled_box(bm, (0.0, -0.26, 0.44), (1.00, 0.96, 0.12), bevel=0.012, segments=2)
    add_beveled_box(bm, (0.0, -0.10, -0.44), (0.46, 0.64, 0.12), bevel=0.012, segments=2)
    # 9 slim vertical bronze shadow fins inside the recessed apse alcove
    for i in range(9):
        x = -0.20 + i * 0.05
        add_beveled_box(bm, (x, -0.02, -0.06), (0.016, 0.12, 0.66), bevel=0.004, segments=1)
    return finalize_object("08_rear_niche_wall", bm, mat, uniform_norm=False, world_scale=(8.40, 0.76, 4.80), tile_meters=1.6, auto_smooth_deg=34.0)


def build_09_obsidian_basin(mat: bpy.types.Material) -> bpy.types.Object:
    """Flush liquid-black polished obsidian mirror basin cleanly inset inside the basalt coping rim."""
    bm = bmesh.new()
    add_beveled_box(bm, (0.0, 0.0, 0.0), (1.00, 1.00, 1.00), bevel=0.01, segments=1)
    return finalize_object("09_obsidian_basin", bm, mat, uniform_norm=False, world_scale=(3.68, 3.28, 0.04), tile_meters=2.0, auto_smooth_deg=35.0)


def build_10_brass_inlays(mat: bpy.types.Material) -> bpy.types.Object:
    """Precision machined amber-brass architectural inlays: Raven pedestal collar, Jade plinth cradle & pool trim."""
    bm = bmesh.new()
    # Exact meter coordinates relative to Sanctum Floor (root = (0.0, -0.05, +0.25)):
    # 1. Beveled hexagonal 2.4cm machined brass collar inlaid in the Raven Pedestal middle reveal groove (Y_b = +0.42)
    col = bmesh.new()
    bmesh.ops.create_cone(col, cap_ends=True, cap_tris=False, segments=6, radius1=1.085, radius2=1.085, depth=0.024)
    bmesh.ops.rotate(col, matrix=Matrix.Rotation(math.radians(30.0), 3, "Z"), verts=col.verts)
    bmesh.ops.bevel(col, geom=list(col.edges), offset=0.005, offset_type="OFFSET", segments=2, affect="EDGES", clamp_overlap=True)
    bmesh.ops.translate(col, vec=Vector((0.0, 0.42, 0.185)), verts=col.verts)
    _merge_bmesh(bm, col)
    col.free()

    # 2. Machined brass museum cradle collar crowning the Jade Toroid basalt plinth (X = +2.22, Y_b = 0.0, Z_b = +0.262)
    add_beveled_box(bm, (2.22, 0.0, 0.260), (0.42, 0.28, 0.024), bevel=0.006, segments=2)

    # 3. Precision 1.8cm machined brass inlay strips crowning the inner edge of the Obsidian Basin coping curb
    add_beveled_box(bm, (-1.865, 0.35, 0.041), (0.020, 3.38, 0.010), bevel=0.003, segments=1)
    add_beveled_box(bm, (1.865, 0.35, 0.041), (0.020, 3.38, 0.010), bevel=0.003, segments=1)
    add_beveled_box(bm, (0.0, 2.015, 0.041), (3.75, 0.020, 0.010), bevel=0.003, segments=1)
    add_beveled_box(bm, (0.0, -1.315, 0.041), (3.75, 0.020, 0.010), bevel=0.003, segments=1)

    # 4. Matching circular machined brass floor bezel under the left Armillary Gyro (X = -2.26, Y_b = -0.20, Z_b = +0.008)
    add_cylinder(bm, (-2.26, -0.20, 0.008), 0.43, 0.41, 0.016, segs=48, bevel=0.004)

    xs = [v.co.x for v in bm.verts]
    ys = [v.co.y for v in bm.verts]
    zs = [v.co.z for v in bm.verts]
    cx, cy, cz = (min(xs) + max(xs)) * 0.5, (min(ys) + max(ys)) * 0.5, (min(zs) + max(zs)) * 0.5
    sx, sy, sz = max(xs) - min(xs), max(ys) - min(ys), max(zs) - min(zs)
    print(f"  BRASS_INLAYS bounds center_gltf=({cx:.4f}, {cz:.4f}, {-cy:.4f}) scale_gltf=({sx:.4f}, {sz:.4f}, {sy:.4f})")
    return finalize_object("10_brass_inlays", bm, mat, uniform_norm=False, world_scale=(sx, sy, sz), tile_meters=1.0, auto_smooth_deg=38.0)


def main() -> None:
    clear_scene()

    # 10 calibrated architectural PBR materials (chiaroscuro museum palette, idx 7 == 08_alabaster_cove!)
    mats = [
        make_pbr_material("01_obsidian_titanium", (0.21, 0.24, 0.30), 0.18, 0.94),
        make_pbr_material("02_machined_brass",    (0.90, 0.65, 0.25), 0.14, 0.96),
        make_pbr_material("03_sirius_jade",       (0.015, 0.13, 0.08), 0.09, 0.06),
        make_pbr_material("04_pietra_limestone",  (0.072, 0.078, 0.094), 0.56, 0.04),
        make_pbr_material("05_basalt_column",     (0.15, 0.16, 0.19), 0.58, 0.06),
        make_pbr_material("06_basalt_louver",     (0.11, 0.12, 0.14), 0.68, 0.04),
        make_pbr_material("07_ochre_travertine",  (0.55, 0.36, 0.20), 0.70, 0.00),
        make_pbr_material("08_alabaster_cove",    (1.00, 0.76, 0.42), 0.40, 0.00, (3.20, 1.95, 0.85)),
        make_pbr_material("09_patina_emerald",    (0.030, 0.105, 0.090), 0.40, 0.48),
        make_pbr_material("10_mirror_obsidian",   (0.014, 0.017, 0.024), 0.035, 0.94),
    ]

    objs = [
        build_00_raven_monolith(mats[0]),
        build_01_armillary_gyro(mats[1]),
        build_02_jade_toroid(mats[2]),
        build_03_sanctum_floor(mats[3]),
        build_04_fluted_pilaster(mats[4]),
        build_05_skylight_cove(mats[7]),
        build_06_brise_soleil_wall(mats[5]),
        build_07_fluted_travertine_wall(mats[6]),
        build_08_rear_niche_wall(mats[8]),
        build_09_obsidian_basin(mats[9]),
        build_10_brass_inlays(mats[1]),
    ]

    total_verts = sum(len(o.data.vertices) for o in objs)
    total_tris = sum(len(o.data.polygons) for o in objs)

    OUT_GLB.parent.mkdir(parents=True, exist_ok=True)
    bpy.ops.export_scene.gltf(
        filepath=str(OUT_GLB),
        export_format="GLB",
        export_yup=True,
        export_apply=True,
        export_texcoords=True,
        export_normals=True,
        export_materials="EXPORT",
    )

    # Canonicalize glTF materials[] order by name ("01_.." .. "10_..") so idx 7 == 08_alabaster_cove
    raw = OUT_GLB.read_bytes()
    jlen, jtype = struct.unpack_from("<2I", raw, 12)
    doc = json.loads(raw[20 : 20 + jlen].decode("utf-8"))
    blen, btype = struct.unpack_from("<2I", raw, 20 + jlen)
    bin_chunk = raw[28 + jlen : 28 + jlen + blen]
    old_mats = doc.get("materials", [])
    order = sorted(range(len(old_mats)), key=lambda i: str(old_mats[i].get("name", "")))
    remap = {old_i: new_i for new_i, old_i in enumerate(order)}
    doc["materials"] = [old_mats[i] for i in order]
    for m in doc.get("meshes", []):
        for p in m.get("primitives", []):
            if "material" in p and p["material"] in remap:
                p["material"] = remap[p["material"]]
    jnew = json.dumps(doc, separators=(",", ":")).encode("utf-8")
    jnew += b" " * (((len(jnew) + 3) & ~3) - len(jnew))
    tot = 12 + 8 + len(jnew) + 8 + len(bin_chunk)
    OUT_GLB.write_bytes(
        struct.pack("<3I", 0x46546C67, 2, tot)
        + struct.pack("<2I", len(jnew), jtype) + jnew
        + struct.pack("<2I", len(bin_chunk), btype) + bin_chunk
    )

    size_kib = OUT_GLB.stat().st_size / 1024.0
    print(
        f"PASS BLENDER SANCTUM | exported {OUT_GLB} | meshes={len(objs)} mats={len(mats)} "
        f"verts={total_verts} tris={total_tris} size={size_kib:.1f} KiB"
    )


if __name__ == "__main__":
    main()
