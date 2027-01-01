"""Full glTF 2.0 / GLB scene loader producing meshes, materials, instances, skins, morphs, and animations."""

from __future__ import annotations

import functools
import itertools
import json
import math
import struct
import sys
from pathlib import Path
from .constants import (
    ASSET_VERSION,
    GLB_CHUNK_BIN,
    GLB_CHUNK_JSON,
    GLB_MAGIC,
    GLB_VERSION,
    GL_REPEAT,
    KTX2_IDENTIFIER,
    MANIM_MAGIC,
    MAX_ANIMATED_MESHES,
    MAX_CLIP_CHANNELS,
    MAX_CLIP_KEYS,
    MAX_CLIPS,
    MAX_GPU_LIGHTS,
    MAX_MORPH_TARGETS,
    MAX_SKIN_JOINTS,
    MMORP_MAGIC,
    MTEX_FMT_RGBA8_SRGB,
    MTEX_FMT_RGBA8_UNORM,
    VK_FORMAT_ASTC_4X4_SRGB_BLOCK,
    VK_FORMAT_BC7_SRGB_BLOCK,
    VK_FORMAT_RGBA8_SRGB,
    BakedInstance,
    BakedMaterial,
    BakedMesh,
)
from .gltf_math import (
    _accessor_components,
    _apply_uv_transform,
    _collect_material_texcoords,
    _decode_accessor,
    _decode_clip_keys,
    _gltf_default_material,
    _is_identity_mat4,
    _mat4_cofactor_normals,
    _mat4_det,
    _mat4_from_node,
    _mat4_ident,
    _mat4_mul,
    _mat4_points,
    _mat4_to_row3x4,
    _mat4_vectors,
    _normalize_scene,
    _pack_light,
    _read_gltf_buffers,
    _read_gltf_images,
    require_mesh_slot,
    triangle_primitives,
)
from .gltf_rig import PackRig, Part, RigidPose, Skin
from .mesh_opt import (
    compute_smooth_normals,
    compute_tangents,
    normalize_all,
    validate_material_count,
)
from .texture_bc import (
    _SRGB_TO_LIN,
    _clamp_u8,
    _lin_to_srgb_u8,
    _nearest_pot,
    _resize_rgba,
    pack_ktx2,
    pack_mtex,
    remap_channel,
)

def bend_normals(matrices: list[list[float]], normals: list[tuple[float, float, float]]) -> list[tuple[float, float, float]]:
    """Normals under a matrix for each vertex, as the skinning shader turns them."""
    return [_mat4_cofactor_normals(m, [n], -1.0 if _mat4_det(m) < 0 else 1.0)[0] for m, n in zip(matrices, normals)]


def load_gltf_or_glb_instanced(
    path: Path, normalize_unit: bool = False, max_tex_size: int = 256, instanced: bool = False,
    *, lights_out: list[bytes] | None = None,
) -> tuple[list[BakedMesh], list[BakedMaterial], list[BakedInstance], list[bytes]]:
    raw = path.read_bytes()
    glb_bin: bytes | None = None

    if len(raw) >= 12 and struct.unpack_from("<I", raw, 0)[0] == GLB_MAGIC:
        _, version, total_len = struct.unpack_from("<3I", raw, 0)
        if version != GLB_VERSION or total_len > len(raw):
            raise ValueError(f"Unsupported or truncated GLB file: {path}")
        pos = 12
        gltf: dict | None = None
        while pos + 8 <= total_len:
            clen, ctype = struct.unpack_from("<2I", raw, pos)
            pos += 8
            chunk = raw[pos : pos + clen]
            pos += clen
            if ctype == GLB_CHUNK_JSON:
                gltf = json.loads(chunk.decode("utf-8"))
            elif ctype == GLB_CHUNK_BIN:
                glb_bin = chunk
        if gltf is None:
            raise ValueError(f"GLB missing JSON chunk: {path}")
    else:
        gltf = json.loads(raw.decode("utf-8"))

    mats_desc = gltf.get("materials", [])
    validate_material_count(len(mats_desc))
    buffers = _read_gltf_buffers(gltf, path.parent, glb_bin)
    images, images_ktx2 = _read_gltf_images(gltf, buffers, path.parent)
    textures = gltf.get("textures", [])

    def resolve_tex_source(tex_info: dict | None) -> int | None:
        if not tex_info or "index" not in tex_info:
            return None
        tidx = int(tex_info["index"])
        if tidx < 0 or tidx >= len(textures):
            return None
        tdesc = textures[tidx]
        exts = tdesc.get("extensions", {})
        sources = [exts.get(name, {}).get("source") for name in ("KHR_texture_basisu", "EXT_texture_webp")]
        for sidx in (*sources, tdesc.get("source")):
            if sidx is not None and 0 <= sidx < len(images) and (images[sidx] or images_ktx2[sidx]):
                return sidx
        raise ValueError(f"Texture {tidx} has a missing or unsupported image. JPEG and WebP need Pillow.")

    def resolve_tex_image(tex_info: dict | None) -> tuple[int, int, bytearray] | None:
        sidx = resolve_tex_source(tex_info)
        return images[sidx] if sidx is not None else None

    def resolve_tex_ktx2(tex_info: dict | None) -> bytes | None:
        sidx = resolve_tex_source(tex_info)
        return images_ktx2[sidx] if sidx is not None else None

    def repeats(tex_info: dict | None) -> bool:
        if not tex_info or "index" not in tex_info:
            return True
        sampler = textures[int(tex_info["index"])].get("sampler")
        modes = gltf["samplers"][sampler] if sampler is not None else {}
        return modes.get("wrapS", GL_REPEAT) == modes.get("wrapT", GL_REPEAT) == GL_REPEAT

    materials: list[BakedMaterial] = []
    mat_texcoord_reqs: list[tuple[set[int], bool, set[tuple[float, ...]]]] = []
    clamped: set[int] = set()  # Materials with a map that must not repeat
    ignored: set[str] = set()
    for midx_src, mdesc in enumerate(mats_desc):
        pbr = mdesc.get("pbrMetallicRoughness", {})
        bc = pbr.get("baseColorFactor", [1.0, 1.0, 1.0, 1.0])
        # glTF 2.0 spec Section 5.22: roughnessFactor and metallicFactor both default to 1.0
        rough_raw = pbr.get("roughnessFactor")
        metal_raw = pbr.get("metallicFactor")
        rough = 1.0 if rough_raw is None else float(rough_raw)
        metal = 1.0 if metal_raw is None else float(metal_raw)
        em = mdesc.get("emissiveFactor", [0.0, 0.0, 0.0])
        em_info = mdesc.get("emissiveTexture")
        em_map = resolve_tex_ktx2(em_info)
        passthrough = em_map is not None
        if em_info is not None:
            if em_info.get("texCoord", 0) != 0 or "KHR_texture_transform" in em_info.get("extensions", {}):
                raise ValueError("Emission requires untransformed TEXCOORD_0")
            if em_map is not None:
                formats = (VK_FORMAT_RGBA8_SRGB, VK_FORMAT_BC7_SRGB_BLOCK, VK_FORMAT_ASTC_4X4_SRGB_BLOCK)
                if len(em_map) < 104 or struct.unpack_from("<I", em_map, 12)[0] not in formats or any(em_map[44:48]):
                    raise ValueError("Emission requires native sRGB KTX2 without supercompression")
            else:
                img = resolve_tex_image(em_info)
                if img is None:
                    raise ValueError("Missing or unsupported emission image")
                iw, ih, rgba = img
                tw, th = _nearest_pot(iw, max_tex_size), _nearest_pot(ih, max_tex_size)
                rgba = bytearray(rgba)  # This image can also supply base alpha.
                rgba[3::4] = b"\xff" * (iw * ih)
                px = _resize_rgba(iw, ih, rgba, tw, th)
                em_map = pack_ktx2(tw, th, True, px, compress_bc7=False)
        em_ext = mdesc.get("extensions", {}).get("KHR_materials_emissive_strength", {})
        em_str = float(em_ext.get("emissiveStrength", 1.0))
        alpha_mode = str(mdesc.get("alphaMode", "OPAQUE")).upper()
        alpha_mask = alpha_mode == "MASK"
        alpha_cutoff = max(0.0, min(1.0, float(mdesc.get("alphaCutoff", 0.5))))
        double_sided = bool(mdesc.get("doubleSided", False))
        trans_ext = mdesc.get("extensions", {}).get("KHR_materials_transmission", {})
        trans_factor = float(trans_ext.get("transmissionFactor", 0.0))
        base_alpha = max(0.0, min(1.0, float(bc[3]) if len(bc) >= 4 else 1.0))
        alpha_blend = alpha_mode == "BLEND"
        if not (alpha_blend or alpha_mask):
            base_alpha = 1.0

        albedo_mtex: bytes | None = None
        albedo_ktx2 = resolve_tex_ktx2(pbr.get("baseColorTexture"))
        bc_img = None if albedo_ktx2 is not None else resolve_tex_image(pbr.get("baseColorTexture"))
        if bc_img is not None:
            iw, ih, irgba = bc_img
            tw, th = _nearest_pot(iw, max_tex_size), _nearest_pot(ih, max_tex_size)
            px = _resize_rgba(iw, ih, irgba, tw, th)
            fr, fg, fb = float(bc[0]), float(bc[1]), float(bc[2])
            if (fr, fg, fb) != (1.0, 1.0, 1.0):
                # A no-op resize returns the decoded image shared by other materials.
                if px is irgba:
                    px = px.copy()
                for ch, factor in enumerate((fr, fg, fb)):
                    px[ch::4] = remap_channel(px[ch::4], lambda v: _lin_to_srgb_u8(_SRGB_TO_LIN[v] * factor))
            albedo_mtex = pack_mtex(tw, th, MTEX_FMT_RGBA8_SRGB, px)

        nrm_arm_mtex: bytes | None = None
        nrm_info = mdesc.get("normalTexture")
        mr_info = pbr.get("metallicRoughnessTexture")
        nrm_arm_ktx2 = resolve_tex_ktx2(nrm_info)
        if (nrm_arm_ktx2 or resolve_tex_ktx2(mr_info)) and resolve_tex_source(mr_info) not in (None, resolve_tex_source(nrm_info)):
            raise ValueError(
                f"Material {midx_src} needs its normal and metallic-roughness maps in one KTX2 image, or both as PNG, JPEG or WebP."
            )
        nrm_img = None if nrm_arm_ktx2 is not None else resolve_tex_image(nrm_info)
        mr_img = None if nrm_arm_ktx2 is not None else resolve_tex_image(mr_info)
        if nrm_img is not None or mr_img is not None:
            ref_w = max(nrm_img[0] if nrm_img else 1, mr_img[0] if mr_img else 1)
            ref_h = max(nrm_img[1] if nrm_img else 1, mr_img[1] if mr_img else 1)
            tw, th = _nearest_pot(ref_w, max_tex_size), _nearest_pot(ref_h, max_tex_size)
            nrm_px = _resize_rgba(nrm_img[0], nrm_img[1], nrm_img[2], tw, th) if nrm_img else None
            mr_px = _resize_rgba(mr_img[0], mr_img[1], mr_img[2], tw, th) if mr_img else None
            nscale = float(nrm_info.get("scale", 1.0)) if nrm_info else 1.0
            texels = tw * th
            out_na = bytearray(texels * 4)
            if nrm_px is not None:
                for ch in range(2):
                    out_na[ch::4] = remap_channel(
                        nrm_px[ch::4], lambda v: _clamp_u8(((v / 255.0) * 2.0 - 1.0) * nscale * 0.5 + 0.5)
                    )
            else:
                out_na[0::4] = out_na[1::4] = b"\x80" * texels
            if mr_px is not None:
                # glTF 2.0 spec: metallicRoughnessTexture G = roughness, B = metallic
                out_na[2::4] = remap_channel(mr_px[1::4], lambda v: _clamp_u8(max(0.06, min(0.98, (v / 255.0) * rough))))
                out_na[3::4] = remap_channel(mr_px[2::4], lambda v: _clamp_u8(max(0.0, min(1.0, (v / 255.0) * metal))))
            else:
                out_na[2::4] = bytes([_clamp_u8(max(0.06, min(0.98, rough)))]) * texels
                out_na[3::4] = bytes([_clamp_u8(max(0.0, min(1.0, metal)))]) * texels
            nrm_arm_mtex = pack_mtex(tw, th, MTEX_FMT_RGBA8_UNORM, out_na)

        materials.append(
            BakedMaterial(
                albedo=(float(bc[0]), float(bc[1]), float(bc[2])),
                roughness=rough,
                emissive=(float(em[0]) * em_str, float(em[1]) * em_str, float(em[2]) * em_str),
                metallic=metal,
                emission_ktx2=em_map,
                emission_passthrough=passthrough,
                albedo_mtex=albedo_mtex,
                nrm_arm_mtex=nrm_arm_mtex,
                albedo_ktx2=albedo_ktx2,
                nrm_arm_ktx2=nrm_arm_ktx2,
                alpha_mask=alpha_mask,
                double_sided=double_sided,
                alpha_cutoff=alpha_cutoff,
                alpha_blend=alpha_blend,
                base_alpha=base_alpha,
                transmission=max(0.0, min(1.0, trans_factor)),
            )
        )
        mat_texcoord_reqs.append(_collect_material_texcoords(midx_src, mdesc, pbr, trans_ext))
        if any(not repeats(info) for info in (pbr.get("baseColorTexture"), mr_info, nrm_info, em_info)):
            clamped.add(midx_src + 1)
    default_mat_idx: int | None = None
    if not materials:
        materials.append(_gltf_default_material())
        mat_texcoord_reqs.append((set(), False, set()))
        default_mat_idx = 1

    node_instances: list[tuple[int, list[float], str, int, list[float] | None, int]] = []
    light_nodes: list[tuple[dict, list[float]]] = []
    punctual = gltf.get("extensions", {}).get("KHR_lights_punctual", {})
    light_defs = punctual.get("lights", []) if isinstance(punctual, dict) else None
    if not isinstance(light_defs, list):
        raise ValueError("Invalid KHR_lights_punctual definitions")
    gltf_nodes = gltf.get("nodes", [])
    gltf_scenes = gltf.get("scenes", [])
    if gltf_nodes:
        roots: list[int] = []
        if gltf_scenes:
            sc_idx = int(gltf.get("scene", 0))
            roots = [int(r) for r in gltf_scenes[sc_idx].get("nodes", [])]
        else:
            child_set = {int(c) for n in gltf_nodes for c in n.get("children", [])}
            roots = [i for i in range(len(gltf_nodes)) if i not in child_set]

        def visit(nidx: int, parent_m: list[float]) -> None:
            node = gltf_nodes[nidx]
            world_m = _mat4_mul(parent_m, _mat4_from_node(node))
            extensions = node.get("extensions", {})
            if lights_out is not None and "KHR_lights_punctual" in extensions:
                binding = extensions["KHR_lights_punctual"]
                ref = binding.get("light") if isinstance(binding, dict) else None
                if type(ref) is not int or not 0 <= ref < len(light_defs):
                    raise ValueError(f"Invalid punctual light reference at node {nidx}")
                if len(light_nodes) >= MAX_GPU_LIGHTS:
                    raise ValueError(f"Scene exceeds the {MAX_GPU_LIGHTS} punctual light limit")
                light_nodes.append((light_defs[ref], world_m))
            if "mesh" in node:
                s_idx = int(node["skin"]) if "skin" in node else -1
                node_instances.append((int(node["mesh"]), world_m, str(node.get("name", f"node_{nidx}")),
                                       s_idx, node.get("weights"), nidx))
            for ch in node.get("children", []):
                visit(int(ch), world_m)

        for ridx in roots:
            visit(ridx, _mat4_ident())

    if not node_instances and not gltf_scenes:
        for mi, mdesc in enumerate(gltf.get("meshes", [])):
            node_instances.append((mi, _mat4_ident(), str(mdesc.get("name", f"mesh_{mi}")), -1, None, -1))

    gltf_skins = gltf.get("skins", [])
    gltf_anims = gltf.get("animations", [])[:MAX_CLIPS]
    if len(gltf.get("animations", [])) > MAX_CLIPS:
        ignored.add(f"only the first {MAX_CLIPS} animations are read")
    channel_targets = [ch.get("target", {}) for anim in gltf_anims for ch in anim.get("channels", [])]
    weight_nodes = {int(t["node"]) for t in channel_targets if t.get("path") == "weights" and "node" in t}
    morph_meshes: dict[int, list[tuple[int, int]]] = {}  # Per node with animated weights, its meshes and their target counts
    path_map = {"translation": 0, "rotation": 1, "scale": 2, "weights": 3}
    moved_nodes = {int(t["node"]) for t in channel_targets if t.get("path") in ("translation", "rotation", "scale") and "node" in t}
    node_parent = {int(c): i for i, n in enumerate(gltf_nodes) for c in n.get("children", [])}

    @functools.cache
    def skin_rig(s_idx: int) -> Skin | None:
        if s_idx < 0 or s_idx >= len(gltf_skins):
            return None
        listed = [int(j) for j in gltf_skins[s_idx].get("joints", [])]
        if not listed:
            return None
        if len(listed) > MAX_SKIN_JOINTS:
            ignored.add(f"only the first {MAX_SKIN_JOINTS} joints of skin {s_idx} are read")
            del listed[MAX_SKIN_JOINTS:]
        order: list[int] = []

        def place(nid: int) -> None:
            if nid not in order:
                if node_parent.get(nid) in listed:
                    place(node_parent[nid])
                order.append(nid)

        above: list[list[float]] = []
        for nid in listed:
            if "matrix" in gltf_nodes[nid]:
                raise ValueError(f"Skin {s_idx}: joint node {nid} stores a matrix. Export joints with TRS.")
            place(nid)
            if node_parent.get(nid) not in listed:
                world, up = _mat4_ident(), node_parent.get(nid)
                while up is not None:
                    if up in listed:
                        raise ValueError(f"Skin {s_idx}: a node between joint {up} and joint {nid} is not a joint")
                    world = _mat4_mul(_mat4_from_node(gltf_nodes[up]), world)
                    up = node_parent.get(up)
                above.append(world)
        if any(abs(a - b) > 1e-6 for m in above for a, b in zip(m, above[0])):
            raise ValueError(f"Skin {s_idx}: its root joints sit under different transforms")
        return Skin(order, [order.index(nid) for nid in listed], above[0])

    def inverse_binds(s_idx: int) -> list[list[float]]:
        """One matrix for each listed joint."""
        accessor = gltf_skins[s_idx].get("inverseBindMatrices")
        stored = [] if accessor is None else decode(int(accessor))
        return [list(stored[j]) if j < len(stored) else _mat4_ident() for j in range(len(skin_rig(s_idx).slots))]

    # Primitives of one mesh, and nodes that repeat it, often read the same vertex buffer.
    @functools.lru_cache(maxsize=8)
    def decode(acc_idx: int) -> list[tuple[float, ...]]:
        return _decode_accessor(gltf, buffers, acc_idx)

    gltf_meshes = gltf.get("meshes", [])
    meshes: list[BakedMesh] = []
    instances: list[BakedInstance] = []
    unique_map: dict[tuple[int, int, tuple[float, ...], int, int], tuple[int, int]] = {}
    placements: list[list[float]] = []  # Per flattened mesh
    animated_meshes = 0
    rigid_meshes: list[tuple[BakedMesh, RigidPose]] = []
    morphs = []

    def part_key(mi: int, pi: int, prim: dict, node_weights: list | None, s_idx: int, nidx: int, rigid: dict) -> tuple:
        """MMORP and MANIM store weights per mesh, so only identical defaults without a channel can share a vertex buffer.
        A node in `rigid` has vertices of its own."""
        defaults = node_weights if node_weights is not None else gltf_meshes[mi].get("weights", [])
        count = len(prim.get("targets", []))
        weights = tuple(float(defaults[t]) if t < len(defaults) else 0.0 for t in range(count))
        attrs = prim.get("attributes", {})
        skin = s_idx if "JOINTS_0" in attrs and "WEIGHTS_0" in attrs and skin_rig(s_idx) else -1
        alone = (count and nidx in weight_nodes) or (skin < 0 and nidx in rigid)
        return mi, pi, weights, skin, nidx if alone else -1

    parts: list[Part] = []
    for order, (mi, _, _, s_idx, node_weights, nidx) in enumerate(node_instances):
        for pi, prim in enumerate(triangle_primitives(mi, gltf_meshes[mi]) if 0 <= mi < len(gltf_meshes) else []):
            if "POSITION" in prim.get("attributes", {}):
                key = part_key(mi, pi, prim, node_weights, s_idx, nidx, {})
                parts.append(Part(key if instanced else (order, pi), key[3], nidx, bool(key[2])))
    skins = {part.skin: skin_rig(part.skin) for part in parts if part.skin >= 0}
    pack_rig = PackRig(gltf_nodes, node_parent, moved_nodes, skins, parts)
    ignored.update(pack_rig.warnings)

    for mi, world_m, label, s_idx, node_weights, nidx in node_instances:
        if mi < 0 or mi >= len(gltf_meshes):
            continue
        mdesc = gltf_meshes[mi]
        mname = str(mdesc.get("name", label))
        node_world = world_m
        for pi, prim in enumerate(triangle_primitives(mi, mdesc)):
            targets = prim.get("targets", [])
            if len(targets) > MAX_MORPH_TARGETS:
                raise ValueError(f"Mesh {mi}, primitive {pi} exceeds the {MAX_MORPH_TARGETS} morph target limit")
            attrs = prim.get("attributes", {})
            key = part_key(mi, pi, prim, node_weights, s_idx, nidx, pack_rig.rigid)
            weights = key[2]
            skin = skin_rig(s_idx) if key[3] >= 0 else None
            rigid = None if skin else pack_rig.rigid.get(nidx)
            # glTF ignores the node transform of a skinned mesh. The joints place it.
            placement = pack_rig.placements.get(s_idx, skin.above) if skin else rigid.above if rigid else node_world
            world_m = rigid.rest if rigid else node_world
            apply_xf = (rigid or not instanced) and not skin and not _is_identity_mat4(world_m)
            det_flip = -1.0 if apply_xf and _mat4_det(world_m) < 0 else 1.0
            if instanced and key in unique_map:
                uid, u_mat = unique_map[key]
                instances.append(BakedInstance(_mat4_to_row3x4(placement), uid, u_mat, 1))
                continue
            if "POSITION" not in attrs:
                continue
            require_mesh_slot(len(meshes), instanced=instanced)
            positions = decode(int(attrs["POSITION"]))
            if "indices" in prim:
                indices = list(map(int, _accessor_components(gltf, buffers, int(prim["indices"]))))
            else:
                indices = list(range(len(positions)))

            # Primitives often share one vertex buffer. With only its own vertices, a mesh also has only its own bounds.
            used = sorted(set(indices))
            pruned = len(used) < len(positions) and not skin and not targets

            def own(values: list) -> list:
                return [values[vertex] for vertex in used] if pruned else values

            resting: list[list[float]] = []  # Per vertex of a skin that clips cannot move
            if skin:
                influences = inverse_binds(s_idx), decode(int(attrs["JOINTS_0"])), decode(int(attrs["WEIGHTS_0"]))
                if s_idx not in pack_rig.placements:
                    resting = pack_rig.rest_matrices(skin, *influences)
                    positions = [_mat4_points(m, [p])[0] for m, p in zip(resting, positions)]

            if pruned:
                slots = {vertex: slot for slot, vertex in enumerate(used)}
                indices = [slots[vertex] for vertex in indices]
            positions = own(positions)
            if apply_xf:
                positions = _mat4_points(world_m, positions)

            if det_flip < 0:
                # A flattened mirror no longer has an instance transform to correct winding.
                for i in range(0, len(indices) - 2, 3):
                    indices[i + 1], indices[i + 2] = indices[i + 2], indices[i + 1]

            if "NORMAL" in attrs:
                nrm_raw = own(decode(int(attrs["NORMAL"])))
                if apply_xf:
                    nrm_raw = _mat4_cofactor_normals(world_m, nrm_raw, det_flip)
                elif resting:
                    nrm_raw = bend_normals(resting, nrm_raw)
                normals = normalize_all(nrm_raw)
            else:
                normals = compute_smooth_normals(positions, indices)

            raw_mat = prim.get("material")
            if raw_mat is None:
                if default_mat_idx is None:
                    validate_material_count(len(materials) + 1)
                    materials.append(_gltf_default_material())
                    mat_texcoord_reqs.append((set(), False, set()))
                    default_mat_idx = len(materials)
                mat_idx = default_mat_idx
            else:
                mat_slot = int(raw_mat)
                if mat_slot < 0 or mat_slot >= len(mats_desc):
                    raise ValueError(f"Mesh {mi}, primitive {pi} references out-of-range material {mat_slot}")
                mat_idx = mat_slot + 1

            tc_sets, explicit_tc, uv_transforms = mat_texcoord_reqs[mat_idx - 1]
            if len(tc_sets) > 1:
                names = ", ".join(f"TEXCOORD_{t}" for t in sorted(tc_sets))
                raise ValueError(
                    f"Mesh {mi}, primitive {pi} (material {mat_idx - 1}) selects multiple texture coordinate sets "
                    f"({names}); Malphas packs one UV set per primitive."
                )
            if len(uv_transforms) > 1:
                raise ValueError(
                    f"Mesh {mi}, primitive {pi} (material {mat_idx - 1}) gives its maps different KHR_texture_transform "
                    "values; Malphas packs one UV set per primitive."
                )
            want_tc = next(iter(tc_sets)) if tc_sets else 0
            uv_attr = f"TEXCOORD_{want_tc}"
            if uv_attr in attrs:
                uvs = decode(int(attrs[uv_attr]))
                if uv_transforms:
                    uvs = _apply_uv_transform(uvs, next(iter(uv_transforms)))
                if mat_idx in clamped and any(not -1e-3 <= c <= 1.001 for uv in uvs for c in uv):
                    ignored.add("clamped and mirrored textures repeat")
                uvs = own(uvs)
            elif want_tc != 0 or explicit_tc:
                raise ValueError(
                    f"Mesh {mi}, primitive {pi} (material {mat_idx - 1}) requests missing attribute {uv_attr}."
                )
            elif 0 < mat_idx <= len(materials) and materials[mat_idx - 1].emission_ktx2:
                raise ValueError("Emission texture requires TEXCOORD_0 on its primitive")
            else:
                uvs = [(p[0] + 0.5, p[2] + 0.5) for p in positions]

            if "COLOR_0" in attrs:
                ignored.add("vertex colors are not read")

            if "TANGENT" in attrs:
                tan_raw = own(decode(int(attrs["TANGENT"])))
                directions = [t[:3] for t in tan_raw]
                if apply_xf:
                    directions = _mat4_vectors(world_m, directions)
                elif resting:
                    directions = [_mat4_vectors(m, [d])[0] for m, d in zip(resting, directions)]
                tangents = []
                for (x, y, z), t in zip(normalize_all(directions), tan_raw):
                    tw = (float(t[3]) if len(t) >= 4 else 1.0) * det_flip
                    sc = 0.5 if tw < 0.0 else 1.0
                    tangents.append((x * sc, y * sc, z * sc))
            else:
                tangents = compute_tangents(positions, normals, uvs, indices)

            sub_name = mname if pi == 0 else f"{mname}_{pi}"
            new_id = len(meshes)
            skin_blob: bytes | None = None
            if skin and s_idx in pack_rig.placements:
                skin_blob = pack_rig.skin_blob(new_id, pack_rig.skin_slots(skin), *influences)
            elif rigid:
                count = len(positions)
                skin_blob = pack_rig.skin_blob(new_id, [rigid.joint], [rigid.inverse], [(0,)] * count, [(1,)] * count)
            if skin_blob is not None or targets:
                animated_meshes += 1
                if animated_meshes > MAX_ANIMATED_MESHES:
                    raise ValueError(f"Scene exceeds the {MAX_ANIMATED_MESHES} animated mesh limit. Split the scene.")
            if targets:
                if nidx in weight_nodes:
                    morph_meshes.setdefault(nidx, []).append((new_id, len(targets)))
                # The shader adds deltas to an already normalized base normal.
                lengths = []
                if any("NORMAL" in tgt for tgt in targets):
                    if "NORMAL" not in attrs:
                        raise ValueError(f"Mesh {mi}, primitive {pi} requires base normals for NORMAL targets")
                    if apply_xf or resting:
                        lengths = [math.hypot(*n) for n in nrm_raw]
                        if any(length <= 1e-10 for length in lengths):
                            if not (instanced or resting):
                                raise ValueError(f"Mesh {mi}, primitive {pi} has a degenerate morph normal")
                            lengths = [length if length > 1e-10 else 1.0 for length in lengths]
                morphs.append((new_id, weights, targets, world_m if apply_xf else None, det_flip, lengths, resting))
            meshes.append(BakedMesh(sub_name, positions, normals, uvs, tangents, indices, mat_idx, skin_blob))
            if rigid:
                rigid_meshes.append((meshes[-1], rigid))
            if instanced:
                unique_map[key] = (new_id, mat_idx)
                instances.append(BakedInstance(_mat4_to_row3x4(placement), new_id, mat_idx, 1))
            else:
                placements.append(placement if skin or rigid else _mat4_ident())

    # Without placements, a unit scale would change the vertices of an animated node and not its joints.
    if not all(map(_is_identity_mat4, placements)) or (normalize_unit and not instanced and pack_rig.rigid):
        instances = [BakedInstance(_mat4_to_row3x4(m), i, meshes[i].material_index, 1) for i, m in enumerate(placements)]

    center, extent = (0.0, 0.0, 0.0), 1.0
    if normalize_unit:
        center, extent = _normalize_scene(meshes, instances)

    # Decode one target at a time once the scene's unit scale is known.
    for mesh_id, weights, targets, transform, det_flip, lengths, resting in morphs:
        mesh = meshes[mesh_id]
        vcount = len(mesh.positions)
        mb = bytearray(struct.pack("<Q6I", MMORP_MAGIC, ASSET_VERSION, mesh_id, len(weights), vcount, 0, 0))
        mb.extend(struct.pack(f"<{len(weights)}f", *weights))
        for attr in ("POSITION", "NORMAL"):
            for tgt in targets:
                if attr not in tgt:
                    mb.extend(bytes(12 * vcount))
                    continue
                deltas = _decode_accessor(gltf, buffers, int(tgt[attr]))
                deltas = (deltas + [(0.0, 0.0, 0.0)] * (vcount - len(deltas)))[:vcount]
                if attr == "POSITION":
                    if transform is not None:
                        deltas = _mat4_vectors(transform, deltas)
                    elif resting:
                        deltas = [_mat4_vectors(m, [d])[0] for m, d in zip(resting, deltas)]
                    # Instanced morphs inherit the scene scale from their placement matrix.
                    if not instances and extent != 1.0:
                        deltas = [(x / extent, y / extent, z / extent) for x, y, z in deltas]
                elif transform is not None or resting:
                    turned = bend_normals(resting, deltas) if resting else _mat4_cofactor_normals(transform, deltas, det_flip)
                    deltas = [(x / length, y / length, z / length) for (x, y, z), length in zip(turned, lengths)]
                mb += struct.pack(f"<{3 * vcount}f", *itertools.chain.from_iterable(deltas))
        mesh.morph_blob = bytes(mb)

    for what in sorted(ignored):
        print(f"warning: {path.name}: {what}", file=sys.stderr)

    if lights_out is not None:
        lights_out.extend(_pack_light(light, world, center, extent) for light, world in light_nodes)

    anim_blobs: list[bytes] = []
    if gltf_anims:
        empty_clip = struct.pack("<QIIIfII", MANIM_MAGIC, ASSET_VERSION, 0, 0, 0.0, 0, 0)

        def read_channel(samplers: list, ch: dict, path: str, label: str, targets: int) -> tuple[list, list]:
            s_i = ch.get("sampler", -1)
            if not isinstance(s_i, int) or not 0 <= s_i < len(samplers):
                raise ValueError(f"{label} has an invalid sampler index")
            t_raw, v_raw = _decode_clip_keys(gltf, buffers, samplers[s_i], path, label, targets)
            last = -1.0
            for k, ((tv,), vr) in enumerate(zip(t_raw, v_raw)):
                if not math.isfinite(tv) or tv < 0 or tv <= last:
                    raise ValueError(f"{label} has invalid time at key {k}. Expected increasing nonnegative times.")
                if not all(map(math.isfinite, vr)) or (path == "rotation" and not any(vr)):
                    raise ValueError(f"{label} has an invalid value at key {k}")
                last = tv
            return t_raw, v_raw

        def is_added(ch: dict) -> bool:
            """Whether only a later skin or a rigid node needs a channel. Such a channel is left out if it cannot be read."""
            tgt = ch.get("target", {})
            return "node" in tgt and tgt.get("path") != "weights" and int(tgt["node"]) not in pack_rig.first

        for clip_idx, anim_obj in enumerate(gltf_anims):
            samplers = anim_obj.get("samplers", [])
            dropped: dict[str, list[str]] = {}
            ch_recs: list[tuple[int, int, int, int]] = []
            all_times: list[float] = []
            all_vals: list[float] = []
            max_t = 0.0
            ranges: dict[tuple[int, str], tuple] = {}  # Least and greatest value of each channel of a joint
            # The added channels come last, so they take only the room that the others leave.
            for ch_idx, ch in sorted(enumerate(anim_obj.get("channels", [])), key=lambda item: is_added(item[1])):
                tgt = ch.get("target", {})
                if "node" not in tgt or tgt.get("path") not in path_map:
                    dropped.setdefault("unsupported target", []).append(str(ch_idx))
                    continue
                morphed = morph_meshes.get(int(tgt["node"]), []) if tgt["path"] == "weights" else []
                jidx = pack_rig.index.get(int(tgt["node"]))
                if tgt["path"] == "weights" and not morphed:
                    dropped.setdefault("weights of a node without morph targets in the scene", []).append(str(ch_idx))
                    continue
                if jidx is None and not morphed:
                    dropped.setdefault("node is not a joint of an animated mesh", []).append(str(ch_idx))
                    continue
                label = f"animation {clip_idx} ({anim_obj.get('name', 'unnamed')}), channel {ch_idx} ({tgt['path']})"
                try:
                    # The primitives of a glTF mesh have the same number of targets.
                    t_raw, v_raw = read_channel(samplers, ch, tgt["path"], label, morphed[0][1] if morphed else 0)
                    if is_added(ch) and (len(ch_recs) >= MAX_CLIP_CHANNELS or len(all_times) + len(t_raw) > MAX_CLIP_KEYS):
                        raise ValueError(f"{label} exceeds {MAX_CLIP_CHANNELS} channels or {MAX_CLIP_KEYS} keys")
                except (ValueError, LookupError, TypeError, struct.error) as error:
                    if not is_added(ch):
                        raise
                    dropped.setdefault(str(error).removeprefix(f"{label} "), []).append(str(ch_idx))
                    continue
                if rigid_meshes and not morphed:
                    ranges[jidx, tgt["path"]] = tuple(tuple(map(pick, zip(*v_raw))) for pick in (min, max))
                for first in range(0, len(v_raw[0]), 4):  # Only weights have more than four values.
                    for index in [mesh_id for mesh_id, _ in morphed] or [jidx]:
                        ch_recs.append((index, path_map[tgt["path"]] + first // 4, len(all_times), len(t_raw)))
                    all_times.extend(tv for (tv,) in t_raw)
                    for vr in v_raw:
                        all_vals.extend((*vr[first:first + 4], 0.0, 0.0, 0.0)[:4])
                max_t = max(max_t, t_raw[-1][0])
            for mesh, pose in rigid_meshes if ranges else ():
                mesh.swept += pack_rig.swept_box(pose, mesh.positions, ranges)
            clip_name = f"animation {clip_idx} ({anim_obj.get('name', 'unnamed')})"
            for reason, channels in dropped.items():
                print(f"warning: {path.name}: {clip_name} drops channels {', '.join(channels)}: {reason}", file=sys.stderr)
            if len(ch_recs) > MAX_CLIP_CHANNELS or len(all_times) > MAX_CLIP_KEYS:
                raise ValueError(
                    f"{clip_name} has {len(ch_recs)} channels and "
                    f"{len(all_times)} keys. The limits are {MAX_CLIP_CHANNELS} and {MAX_CLIP_KEYS}. Split the clip."
                )
            if ch_recs and all_times:
                ab = bytearray(struct.pack("<QIIIfII", MANIM_MAGIC, ASSET_VERSION, len(ch_recs), len(all_times), max(max_t, 0.01), 1, 0))
                for r_ch in ch_recs:
                    ab.extend(struct.pack("<4I", *r_ch))
                ab.extend(struct.pack(f"<{len(all_times)}f", *all_times))
                ab.extend(struct.pack(f"<{len(all_vals)}f", *all_vals))
                anim_blobs.append(bytes(ab))
            else:
                anim_blobs.append(empty_clip)  # The next clips keep their index.
        while anim_blobs and anim_blobs[-1] == empty_clip:
            anim_blobs.pop()

    return meshes, materials, instances, anim_blobs


def load_gltf_or_glb(
    path: Path, normalize_unit: bool = False, max_tex_size: int = 256
) -> tuple[list[BakedMesh], list[BakedMaterial]]:
    meshes, materials, _, _ = load_gltf_or_glb_instanced(path, normalize_unit=normalize_unit, max_tex_size=max_tex_size, instanced=False)
    return meshes, materials

