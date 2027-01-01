"""Each invariant rejects the defect it was written for and accepts the corrected source."""

import contextlib
import functools
import io
import json
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import check_invariants as gate  # noqa: E402

STATE = """comptime WORKBENCH_SCHEMA_HASH: UInt64 = 0x10
struct EditorWorldState(Copyable, Movable):
    \"\"\"State kept across reloads.\"\"\"
    var schema_hash: UInt64
    var log: StaticTuple[LogLine, LOG_CAP]
    var ecs: EcsWorld

    def reset(mut self):
        var local = 0
"""
TYPES = "comptime LOG_CAP = 8\nstruct LogLine(Copyable):\n    var length: Int32\n    var kind: Int32\n"
WORLD = "comptime ECS_WORLD_SCHEMA_HASH: UInt64 = 0x20\nstruct EcsWorld(Copyable):\n    var count: UInt64\n"
PLAYER = """comptime PLAYER_SCHEMA_HASH: UInt64 = 0x40
struct PlayerWorldState(Movable):
    var ecs: EcsWorld
    var show_guides: UInt32
    var project_mode: UInt32
"""
FILES = {
    "runtime/workbench/state.mojo": STATE,
    "runtime/workbench/state_types.mojo": TYPES,
    "packages/ecs/world.mojo": WORLD,
    "runtime/player/entry_player.mojo": PLAYER,
}

INIT, SHAPES, VIEWS = (f"packages/geo/{name}.mojo" for name in ("__init__", "shapes", "views"))
SDK = "sdk/include/geo.h"
NOTE = "docs/migration.d/geo-sweep.md"
API = {
    INIT: '''"""Geometry."""

from .shapes import LIMIT, SweepFn, Box, Grid, sweep, _raw_sweep
from .views import area as box_area
from math import Vec3f
''',
    SHAPES: '''comptime LIMIT: Int = 8; comptime _SLOTS: Int = 2
comptime SweepFn = def(UInt64, UInt32) thin abi("C") -> None


@fieldwise_init
struct Box(Copyable, Movable):
    """Half extents."""
    var x: Float32
    var y: Float32

    def scale[T: AnyType](mut self, by: Float32) -> Float32: return by

    def _grow(mut self): pass


@fieldwise_init
struct Grid[T: AnyType](Movable):
    var cells: Int

    def at(self, row: Int) -> Self.T: pass

    @staticmethod
    def empty() -> Self: return Self(0)


def sweep(mut box: Box, distance: Float32, steps: Int = 4) raises -> Bool:
    """Moves a box."""
    return True


def _raw_sweep(at: UInt64) -> Bool:
    return True
''',
    VIEWS: "def area[o: Origin](box: Pointer[Box, o], scale: Float32) -> Span[Float32, origin_of(box)]:\n    pass\n",
    SDK: '''#ifndef GEO_H
#define GEO_H
#ifdef __cplusplus
extern "C" {
#endif
#define GEO_ABI_VERSION 1u
#define GEO_AXES 3
#define GEO_ERR_FULL (-3) /* no room */
typedef struct GeoWorld GeoWorld;
typedef void* (*GeoAllocFn)(uint64_t bytes, uint32_t align);
typedef struct GeoHit {
    float    pos[GEO_AXES], distance; /* meters */
    uint32_t body;
    uint32_t pad0;
} GeoHit;
/* Returns 1 on a hit. */
GEO_API int32_t geo_sweep(const GeoWorld* world, const float* start3, GeoHit* out_hit);
GEO_API void geo_destroy(GeoWorld* world);
GEO_STATIC_ASSERT(sizeof(GeoHit) == 24);
#ifdef __cplusplus
}
#endif
#endif
''',
}

ENTRY, SHAPE = "runtime/player/entry_player.mojo", "packages/geo/shapes.mojo"
TICK = '\n@export("malphas_tick")\ndef malphas_tick() abi("C"):\n'
REACH = {
    "pixi.toml": '[workspace]\nversion = "0.2.0"\n',
    "packages/geo/__init__.mojo": "from .shapes import area\n",
    SHAPE: "def area() -> Int: return 1\n",
}

ESCAPE = "Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=size)))"
ADDRESS = "Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=at)"


def write(root: Path, files: dict[str, str]) -> None:
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text, encoding="utf-8")


def git(root: Path, *args: str) -> None:
    identity = ("-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
    subprocess.run(["git", *identity, *args], cwd=root, check=True, capture_output=True)


class InvariantTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        write(self.root, {"pixi.toml": '[workspace]\nversion = "0.2.0"\n'})

    def run_gate(self, base: str, out_params: dict = {}, cpu_counts: set = frozenset()) -> tuple[int, str]:
        """Runs the command with these allowlists and returns its exit code and output."""
        output = io.StringIO()
        with (
            mock.patch.multiple(
                gate, OUT_PARAM_ALLOWED=out_params, CPU_COUNT_ALLOWED=cpu_counts,
                VERSION_SITES={}, BLOCK_LAYOUTS={},
            ),
            mock.patch.object(gate, "check_reachability", return_value=[]),
            mock.patch.object(gate, "check_contracts", return_value=[]),
            mock.patch.object(sys, "argv", ["check_invariants.py", "--root", str(self.root), "--base", base]),
            contextlib.redirect_stdout(output), contextlib.redirect_stderr(output),
        ):
            try:
                return gate.main(), output.getvalue()
            except SystemExit as usage_error:
                return usage_error.code, output.getvalue()

    @mock.patch.object(gate, "BLOCK_LAYOUTS", {})
    def test_layout_changes_require_their_constant(self):
        write(self.root, FILES)
        git(self.root, "init", "-q")
        git(self.root, "add", ".")
        git(self.root, "commit", "-qm", "base")
        state, types, world, player = FILES
        swapped = TYPES.replace("    var length: Int32\n    var kind: Int32\n", "    var kind: Int32\n    var length: Int32\n")
        field = ("    var ecs: EcsWorld\n", "    var ecs: EcsWorld\n    var open: UInt32\n")
        same_size = PLAYER.replace("show_guides: UInt32", "exposure: Float32")

        # Derive valid Mojo schema hashes from the base layout first.
        gate.fix_schema_hashes(self.root)
        derived_base = gate.derived_schema_hashes(self.root)
        self.assertEqual(gate.check_derived_schema_hashes(self.root), [])
        git(self.root, "commit", "-qam", "derive")

        # ABI-001 derived Mojo hashes: comments leave hash unchanged; layout edits change hash and conflict across branches.
        mojo_cases = [
            ("unchanged", {}, []),
            ("method and docstring", {state: STATE.replace("local = 0", "other = 1").replace("kept", "held")}, []),
            ("struct moved between files", {types: "", "runtime/workbench/log.mojo": TYPES}, []),
            ("new field", {state: STATE.replace(*field)}, ["WORKBENCH_SCHEMA_HASH"]),
            ("nested reorder", {types: swapped}, ["WORKBENCH_SCHEMA_HASH"]),
            ("array capacity", {types: TYPES.replace("= 8", "= 16")}, ["WORKBENCH_SCHEMA_HASH"]),
            ("world field", {world: WORLD + "    var epoch: UInt64\n"}, ["ECS_WORLD_SCHEMA_HASH"]),
            ("Player field of the same size", {player: same_size}, ["PLAYER_SCHEMA_HASH"]),
        ]
        for name, edits, constants in mojo_cases:
            with self.subTest(name):
                git(self.root, "checkout", "-q", "-f", "HEAD")
                git(self.root, "clean", "-qfd")
                write(self.root, edits)
                if name in ("method and docstring", "struct moved between files"):
                    gate.fix_schema_hashes(self.root)
                    after = gate.derived_schema_hashes(self.root)
                    self.assertEqual(after["EditorWorldState"][2], derived_base["EditorWorldState"][2])
                else:
                    errors = gate.check_derived_schema_hashes(self.root)
                    self.assertEqual([e.split(": ")[1].split()[0] for e in errors], constants, errors)
                    if constants:
                        gate.fix_schema_hashes(self.root)
                        self.assertEqual(gate.check_derived_schema_hashes(self.root), [])

        # Two distinct edits to the same struct produce distinct hashes.
        git(self.root, "checkout", "-q", "-f", "HEAD")
        write(self.root, {state: STATE.replace(*field)})
        hash_a = gate.derived_schema_hashes(self.root)["EditorWorldState"][2]
        write(self.root, {state: STATE.replace("    var ecs: EcsWorld\n", "    var ecs: EcsWorld\n    var flags: UInt32\n")})
        hash_b = gate.derived_schema_hashes(self.root)["EditorWorldState"][2]
        self.assertNotEqual(hash_a, hash_b)

    @mock.patch.object(gate, "BLOCK_LAYOUTS", {})
    def test_physics_layout_changes_every_constant_that_covers_it(self):
        """Workbench and the Player hold a PhysicsWorld in their state, and a project reads one. Each has its own constant."""
        physics = "comptime PHYSICS_WORLD_SCHEMA_HASH: UInt64 = 0x30\nstruct PhysicsWorld(Copyable):\n    var count: Int\n"
        world, state = "packages/physics/world.mojo", STATE.replace("    var ecs: EcsWorld\n", "    var physics: PhysicsWorld\n")
        player = PLAYER + "    var physics: PhysicsWorld\n"
        write(self.root, FILES | {world: physics, "runtime/workbench/state.mojo": state, "runtime/player/entry_player.mojo": player})
        gate.fix_schema_hashes(self.root)
        write(self.root, {world: physics + "    var epoch: UInt64\n"})
        errors = gate.check_derived_schema_hashes(self.root)
        constants = {"WORKBENCH_SCHEMA_HASH", "PLAYER_SCHEMA_HASH", "PHYSICS_WORLD_SCHEMA_HASH"}
        self.assertEqual({e.split(": ")[1].split()[0] for e in errors}, constants)

    def test_block_layout_changes_every_guard_that_covers_it(self):
        """The hosts hold the addresses of these blocks as integers, so the hashes must follow the block and not only the fields."""
        files = gate._schema_files(ROOT)
        hosts = ["EditorWorldState", "PlayerWorldState"]
        runtime, graph = (f"modules/anim_runtime/{name}.mojo" for name in ("skin_runtime", "skin_anim_graph"))
        contact, storage, world = (f"packages/physics/{name}.mojo" for name in ("contact", "storage", "world"))
        hull, mesh, types = (f"packages/physics/{name}.mojo" for name in ("hull", "mesh", "types"))
        ids, tree = (f"runtime/workbench/{name}.mojo" for name in ("editor_ids", "hierarchy"))
        buffer, quads, button = "modules/sim_runtime/hud_resource.mojo", "packages/hud/draw_list.mojo", "packages/hud/button.mojo"
        blend, archetype = "modules/renderer/pose_blend.mojo", "packages/ecs/archetype.mojo"
        audio, clips = (f"modules/audio/{name}.mojo" for name in ("audio", "clip_voices"))
        scene, slots = (f"modules/scene/{name}.mojo" for name in ("scene_state", "gpu_slots"))
        motions, cues, plays, crossed = (
            f"modules/sim_runtime/{name}_resource.mojo" for name in ("motion", "cue", "clip", "crossed_cue"))
        request, bank = "modules/sim_runtime/scene_request.mojo", "packages/physics/joint_bank.mojo"
        joints, levels = (f"modules/sim_runtime/{name}.mojo" for name in ("joint_resource", "level_colliders"))
        registry, relations, offsets = (f"packages/ecs/{name}.mojo" for name in ("registry", "sparse_rel", "world_layout"))
        slab, waves, saved = (f"packages/ecs/{name}.mojo" for name in ("slab", "world_wave_plan", "saved_state"))
        query, leaves, vectors = "packages/ecs/query.mojo", "packages/ecs/planar_meta.mojo", "packages/math/vec.mojo"
        cases = [
            ("SkinSlot field", runtime, "    var morph_held: Bool", "    var added: UInt32\n    var morph_held: Bool"),
            ("SkinGraphSlot field", graph, "    var fsm_enabled: UInt32", "    var added: UInt32\n    var fsm_enabled: UInt32"),
            ("SkinBlend field", graph, "    var param_before: Float32", "    var added: UInt32\n    var param_before: Float32"),
            ("SkinLayerConfig type", graph, "    var additive: UInt32", "    var additive: Float32"),
            ("SkinIkConfig type", graph, "    var mid_bone: UInt32", "    var mid_bone: Int32"),
            ("instance count", runtime, "SKIN_RUNTIME_MAX_INSTANCES: Int = 64", "SKIN_RUNTIME_MAX_INSTANCES: Int = 32"),
            ("SkinIkMode case order", graph, "    case look_at\n    case two_bone\n", "    case two_bone\n    case look_at\n"),
            ("ContactPatch field", contact, "    var spare: UInt32", "    var spare: Float32"),
            ("solver body size", storage, "STATE_FLOATS: Int = 32", "STATE_FLOATS: Int = 40"),
            ("sweep columns", storage, "SWEEP_COLUMNS: Int = 15", "SWEEP_COLUMNS: Int = 16"),
            ("plane capacity", world, "MAX_PLANE_BODIES: Int = 32", "MAX_PLANE_BODIES: Int = 64"),
            ("PhysicsHull field", hull, "    var inner: Float32", "    var added: UInt32\n    var inner: Float32"),
            ("PhysicsMesh type", mesh, "    var bytes: UInt64", "    var bytes: Int64"),
            ("MeshTriangle field order", mesh, "    var a: Vec3f\n    var b: Vec3f\n", "    var b: Vec3f\n    var a: Vec3f\n"),
            ("MeshNode type", mesh, "    var child: TileU32", "    var child: TileF32"),
            ("impulse response length", audio, "FDTD_IR_MAX_LEN: Int = 2048", "FDTD_IR_MAX_LEN: Int = 4096"),
            ("clip voices", clips, "AUDIO_CLIP_VOICES: Int = 32", "AUDIO_CLIP_VOICES: Int = 64"),
            ("clip pages", clips, "AUDIO_CLIP_BYTES: Int = 32 *", "AUDIO_CLIP_BYTES: Int = 64 *"),
            ("EditorIdSlot field order", ids, "    var entity_id: UInt64\n    var editor_id: UInt64\n", "    var editor_id: UInt64\n    var entity_id: UInt64\n"),
            ("HudQuad type", quads, "    var color: UInt32", "    var color: Float32"),
            ("HUD pages", buffer, "_BUFFER_BYTES: UInt64 = 16384", "_BUFFER_BYTES: UInt64 = 32768"),
            ("HudOverlay field", buffer, "    var keys_held: UInt32", "    var added: UInt32\n    var keys_held: UInt32"),
            ("HudInput type", button, "    var step: Int ", "    var step: Int32 "),
            ("HudFocus type", button, "    var focused: UInt32", "    var focused: UInt64"),
            ("pose blend pages", blend, "(size_of[PoseEntry]() + 4)", "(size_of[PoseEntry]() + 8)"),
            ("entity capacity", archetype, "DEFAULT_MAX_ENTITIES: Int = 65536", "DEFAULT_MAX_ENTITIES: Int = 32768"),
            ("TreeRow type", tree, "    var depth: UInt16", "    var depth: UInt32"),
            ("SceneState type", scene, "    var orbit_leads: UInt32", "    var orbit_leads: Float32"),
            ("GpuSlotTable type", slots, "    var pad0: UInt64", "    var pad0: Int64"),
            ("MotionQueue field", motions, "    var reported: Bool", "    var added: UInt32\n    var reported: Bool"),
            ("CueQueue type", cues, "    var count: Int\n", "    var count: UInt32\n"),
            ("CrossedCues type", crossed, "    var count: Int\n", "    var count: UInt32\n"),
            ("CrossedCue field", crossed, "    var entity: Entity  # The", "    var added: UInt64\n    var entity: Entity  # The"),
            ("AnimCue type", "packages/animation/cues.mojo", "    var clip: UInt32  #", "    var clip: Int32  #"),
            ("ClipQueue type", plays, "    var music_path: UInt64", "    var music_path: UInt32"),
            ("SceneRequest field order", request, "    var quit: Bool\n    var load: Bool", "    var load: Bool\n    var quit: Bool"),
            ("JointBankHandle type", joints, "    var bytes: UInt64", "    var bytes: Int64"),
            ("SceneJoints type", joints, "    var slots: Pointer[UInt32,", "    var slots: Pointer[Int32,"),
            ("PhysicsJointBank type", bank, "    var refreshed: Bool", "    var refreshed: UInt32"),
            ("PhysicsJoint type", bank, "    var rest_length: Float32", "    var rest_length: UInt32"),
            ("JointState type", bank, "    var captured: Bool", "    var captured: UInt32"),
            ("JointDrive type", bank, "    var swing: Float32", "    var swing: UInt32"),
            ("TreeLink type", bank, "    var rows: Int32", "    var rows: UInt32"),
            ("TreeSpan type", bank, "    var folded: Bool", "    var folded: UInt32"),
            ("PhysicsEvent type", types, "    var began: UInt32", "    var began: Int32"),
            ("rows of a link", bank, "TREE_ROWS: Int = 31", "TREE_ROWS: Int = 32"),
            ("rows of a node", bank, "NODE_ROWS: Int = 15", "NODE_ROWS: Int = 16"),
            ("LevelColliderBank field order", levels, "    var capacity: UInt32\n    var count: UInt32\n", "    var count: UInt32\n    var capacity: UInt32\n"),
            ("LevelGeometry type", levels, "    var bytes: UInt64", "    var bytes: Int64"),
            ("LevelShape type", levels, "    var built: Bool", "    var built: UInt32"),
            ("ResourceSlot type", registry, "    var misread: UInt32", "    var misread: Int32"),
            ("EntityRecord type", archetype, "    var _pad_u16: UInt16", "    var _pad_u16: Int16"),
            ("Archetype type", archetype, "    var gpu_swarm_pool_idx: Int32", "    var gpu_swarm_pool_idx: UInt32"),
            ("HierarchyNode field order", archetype, "    var self_slab: UInt64\n    var parent_slab: UInt64\n", "    var parent_slab: UInt64\n    var self_slab: UInt64\n"),
            ("SparsePoolHeader type", relations, "    var elem_bytes: UInt16", "    var elem_bytes: Int16"),
            ("RelationEdge type", relations, "    var next_tgt_edge: Int32", "    var next_tgt_edge: UInt32"),
            ("RelationTypeDesc field order", relations, "    var flags: UInt32\n    var rel_id: UInt32\n", "    var rel_id: UInt32\n    var flags: UInt32\n"),
            ("resource table offset", offsets, "OFF_RESOURCES: Int = 548864", "OFF_RESOURCES: Int = 548928"),
            ("WorldHookEntry field order", archetype, "    var on_reset_fn: UInt64\n    var on_destroy_fn: UInt64\n", "    var on_destroy_fn: UInt64\n    var on_reset_fn: UInt64\n"),
            ("ObserverEntry type", archetype, "    var active: UInt16", "    var active: Int16"),
            ("DeferredCommand type", archetype, "    var payload_len: UInt32", "    var payload_len: Int32"),
            ("ComponentDesc type", registry, "    var field_desc_start: UInt16", "    var field_desc_start: Int16"),
            ("FieldDesc type", registry, "    var byte_offset: UInt16", "    var byte_offset: Int16"),
            ("CompPlanarLayout type", registry, "    var struct_size: UInt16", "    var struct_size: Int16"),
            ("CompNameEntry type", registry, "    var w3: UInt64\n\n    @staticmethod\n    @always_inline\n    def empty()", "    var w3: Int64\n\n    @staticmethod\n    @always_inline\n    def empty()"),
            ("EventChannel type", registry, "    var cur_bank: UInt32", "    var cur_bank: Int32"),
            ("EventRecord type", registry, "    var payload_u64: UInt64", "    var payload_u64: Int64"),
            ("SlabHeader type", slab, "    var slab_array_idx: UInt32", "    var slab_array_idx: Int32"),
            ("ColumnDirtyMasks type", slab, "    var changed_editor_mask: UInt64", "    var changed_editor_mask: Int64"),
            ("WavePlanHeader type", waves, "    var comp_pair_packed: UInt32", "    var comp_pair_packed: Int32"),
            ("WaveBatch type", waves, "    var s_world_slot: UInt64", "    var s_world_slot: Int64"),
            ("WaveOp type", waves, "    var fan: UInt16", "    var fan: Int16"),
            ("SavedRecord field order", saved, "    var size: UInt32\n    var session: UInt32", "    var session: UInt32\n    var size: UInt32"),
            ("archetype pool pages", offsets, "POOL_ARCHETYPES_BYTES: UInt64 = 790528", "POOL_ARCHETYPES_BYTES: UInt64 = 794624"),
            ("command pages", offsets, "CMDS_PER_WORKER * 48)", "CMDS_PER_WORKER * 64)"),
            ("event pages", offsets, "EVENT_CHANNEL_CAP * 32)", "EVENT_CHANNEL_CAP * 64)"),
            ("arena block", offsets, "SLAB_ARENA_BLOCK_BYTES: UInt64 = 65536", "SLAB_ARENA_BLOCK_BYTES: UInt64 = 131072"),
            ("slab scratch", offsets, "MAX_SLAB_SCRATCH: Int = 4096", "MAX_SLAB_SCRATCH: Int = 8192"),
            ("worker capacity", archetype, "MAX_WORKERS: Int = 64", "MAX_WORKERS: Int = 128"),
            ("command ring", archetype, "CMDS_PER_WORKER: Int = 2048", "CMDS_PER_WORKER: Int = 4096"),
            ("command payload", archetype, "CMD_PAYLOAD_BYTES_PER_WORKER: Int = 65536", "CMD_PAYLOAD_BYTES_PER_WORKER: Int = 131072"),
            ("event capacity", registry, "EVENT_CHANNEL_CAP: Int = 512", "EVENT_CHANNEL_CAP: Int = 1024"),
            ("relation types", relations, "MAX_RELATION_TYPES: Int = 32", "MAX_RELATION_TYPES: Int = 64"),
            ("depth levels", archetype, "MAX_DEPTH_LEVELS: Int = 32", "MAX_DEPTH_LEVELS: Int = 16"),
            ("query scratch stride", archetype, "MAX_QUERY_CACHE_MATCHES: Int = 1024", "MAX_QUERY_CACHE_MATCHES: Int = 512"),
            ("archetype hash slots", archetype, "ARCH_HASH_SLOTS: Int = 2048", "ARCH_HASH_SLOTS: Int = 1024"),
            ("slab header", slab, "SLAB_HEADER_BYTES: Int = 128", "SLAB_HEADER_BYTES: Int = 192"),
            ("slab tier", slab, "SLAB_SMALL_2K_BYTES: Int = 2048", "SLAB_SMALL_2K_BYTES: Int = 3072"),
            ("slab column", slab, "COL_YAW: Int = 12", "COL_YAW: Int = 13"),
            ("IntegrateJobCtx size", query, "    var pad4: UInt64\n", "    var pad4: UInt64\n    var pad5: UInt64\n"),
            ("archetype capacity", archetype, "MAX_ARCHETYPES: Int = 1024", "MAX_ARCHETYPES: Int = 512"),
            ("slab flag", slab, "SLAB_FLAG_DIRECT_PAL: UInt16 = 1 << 0", "SLAB_FLAG_DIRECT_PAL: UInt16 = 1 << 5"),
            ("component mask", slab, "COMP_DATA: UInt64 = UInt64(1) << 7", "COMP_DATA: UInt64 = UInt64(1) << 8"),
            ("component flag", registry, "COMP_FLAG_UNBOUND: UInt8 = 1 << 0", "COMP_FLAG_UNBOUND: UInt8 = 1 << 1"),
            ("storage kind", registry, "STORAGE_TABLE_COLD: UInt8 = 4", "STORAGE_TABLE_COLD: UInt8 = 6"),
            ("resource flag", registry, "RESOURCE_HELD: UInt32 = 1 << 0", "RESOURCE_HELD: UInt32 = 1 << 3"),
            ("resource operation", registry, "RESOURCE_DROP: UInt64 = 0", "RESOURCE_DROP: UInt64 = 3"),
            ("wave mode", waves, "WAVE_CHAIN: UInt32 = 0", "WAVE_CHAIN: UInt32 = 7"),
            ("command code", archetype, "CMD_DESPAWN: UInt32 = 1", "CMD_DESPAWN: UInt32 = 13"),
            ("entity flag", archetype, "ENTITY_FLAG_QUEUED: UInt8 = 0x40", "ENTITY_FLAG_QUEUED: UInt8 = 0x20"),
            ("relation flag", relations, "REL_FLAG_EXCLUSIVE: UInt32 = 1 << 0", "REL_FLAG_EXCLUSIVE: UInt32 = 1 << 3"),
            ("field type code", registry, "DTYPE_F32: UInt8 = 1", "DTYPE_F32: UInt8 = 13"),
            ("field flag", registry, "FIELD_FLAG_COLD: UInt32 = 1 << 0", "FIELD_FLAG_COLD: UInt32 = 1 << 9"),
            ("field leaf bits", registry, "FIELD_LEAF_SHIFT: UInt32 = 16", "FIELD_LEAF_SHIFT: UInt32 = 24"),
            ("archetype flag", archetype, "ARCH_FLAG_ADAPTIVE_PLANAR: UInt8 = 1 << 0", "ARCH_FLAG_ADAPTIVE_PLANAR: UInt8 = 1 << 1"),
            ("observer kind", archetype, "OBS_ON_SET: UInt32 = 2", "OBS_ON_SET: UInt32 = 4"),
            ("residency class", archetype, "RESIDENCY_CPU_HOT: UInt8 = 0", "RESIDENCY_CPU_HOT: UInt8 = 2"),
            ("dynamic hook bit", archetype, "HOOK_MASK_DYN_SENTINEL: UInt64 = UInt64(1) << 63", "HOOK_MASK_DYN_SENTINEL: UInt64 = UInt64(1) << 62"),
            ("generation bits", archetype, "ENTITY_GEN_MASK: UInt32 = 0x7FFFFFFF", "ENTITY_GEN_MASK: UInt32 = 0x3FFFFFFF"),
            ("schema pair flag", archetype, "ENTITY_PAIR_FLAG: UInt64 = UInt64(1) << 63", "ENTITY_PAIR_FLAG: UInt64 = UInt64(1) << 62"),
            ("IsA relation", archetype, "REL_ISA: UInt32 = 1", "REL_ISA: UInt32 = 2"),
            ("empty GPU slot", slab, "INVALID_GPU_SLOT: UInt32 = 0xFFFFFFFF", "INVALID_GPU_SLOT: UInt32 = 0"),
            ("empty sparse slot", relations, "INVALID_SPARSE_SLOT: Int32 = -1", "INVALID_SPARSE_SLOT: Int32 = -2"),
            ("component capacity", registry, "MAX_COMPONENTS: Int = 256", "MAX_COMPONENTS: Int = 128"),
            ("planar leaf limit", leaves, "MAX_PLANAR_SOA_LEAVES: Int = 16", "MAX_PLANAR_SOA_LEAVES: Int = 8"),
            ("tile width", vectors, "TILE_WIDTH: Int = 8", "TILE_WIDTH: Int = 16"),
        ]
        for name, path, old, new in cases:
            with self.subTest(name):
                self.assertEqual(files[path].count(old), 1)
                edited = files | {path: files[path].replace(old, new)}
                with mock.patch.object(gate, "_schema_files", return_value=edited):
                    errors = gate.check_derived_schema_hashes(ROOT)
                covered = hosts + ["PhysicsWorld"] * path.startswith("packages/physics/")
                if path in (bank, types):
                    covered = hosts  # PhysicsWorld does not hold the joints or their events
                if path in (ids, tree):
                    covered = ["EditorWorldState"]  # The Player has no editor ids and no scene tree
                if path == vectors:
                    covered = hosts + ["EcsWorld", "PhysicsWorld"]
                if path in (registry, relations, offsets, slab, waves, saved, query, leaves) or path == archetype and name != "entity capacity":
                    covered = ["EcsWorld"]  # Both hosts compare the hash of the world apart from their own
                if name.startswith("HierarchyNode"):
                    covered = ["HierarchyNode"]
                stale = [f"ABI-001 {guard}: {gate.SCHEMA_GUARDS[guard]} is" for guard in covered]
                self.assertEqual([error.split(" 0x")[0] for error in errors], stale, errors)

    def test_workbench_commands_stay_out_of_the_world_hash(self):
        """The Workbench and the ECS both define CMD_SPAWN and CMD_REPARENT. Only the ECS ones are in the blocks of a world."""
        files = gate._schema_files(ROOT)
        editor, archetype = "runtime/workbench/command_types.mojo", "packages/ecs/archetype.mojo"
        for name, code in (("CMD_SPAWN", 1), ("CMD_REPARENT", 42)):
            old = f"comptime {name}: UInt16 = {code}\n"
            self.assertEqual(files[editor].count(old), 1)
            renumbered = files | {editor: files[editor].replace(old, f"comptime {name}: UInt16 = 99\n")}
            removed = files | {archetype: files[archetype].replace(f"comptime {name}:", f"comptime ECS_{name}:")}
            with self.subTest(name):
                with mock.patch.object(gate, "_schema_files", return_value=renumbered):
                    self.assertEqual(gate.check_derived_schema_hashes(ROOT), [])
                with mock.patch.object(gate, "_schema_files", return_value=removed):
                    errors = gate.missing_block_symbols(ROOT)
                self.assertEqual([error.split(",")[0] for error in errors], [f"ABI-001 EcsWorld: BLOCK_LAYOUTS names {name}"])

    @mock.patch.object(gate, "BLOCK_LAYOUTS", {})
    def test_union_cases_change_the_hash(self):
        types = "runtime/workbench/state_types.mojo"
        union = "union LogKind(Copyable):\n    case text(Int32)\n    case value(Float32)\n"
        files = FILES | {types: TYPES.replace("kind: Int32", "kind: LogKind") + union}
        cases = [
            ("payload type", "value(Float32)", "value(Float64)"),
            ("case order", "    case text(Int32)\n    case value(Float32)\n", "    case value(Float32)\n    case text(Int32)\n"),
        ]
        with mock.patch.object(gate, "_schema_files", return_value=files):
            base = gate.derived_schema_hashes(ROOT)
        for name, old, new in cases:
            with self.subTest(name):
                edited = files | {types: files[types].replace(old, new)}
                with mock.patch.object(gate, "_schema_files", return_value=edited):
                    after = gate.derived_schema_hashes(ROOT)
                self.assertEqual([guard for guard in base if after[guard][2] != base[guard][2]], ["EditorWorldState"])

    def test_missing_block_symbol_is_named(self):
        """--fix-schema must not accept a hash that leaves the block out."""
        files = gate._schema_files(ROOT)
        path = "packages/physics/contact.mojo"
        renamed = files | {path: files[path].replace("struct ContactPatch(", "struct SolverPatch(")}
        output = io.StringIO()
        with (
            mock.patch.object(gate, "_schema_files", return_value=renamed), mock.patch.object(gate, "check_contracts", return_value=[]),
            mock.patch.object(gate, "fix_schema_hashes") as fix, mock.patch.object(sys, "argv", ["gate", "--fix-schema"]),
            contextlib.redirect_stdout(output),
        ):
            errors = gate.check_derived_schema_hashes(ROOT)
            self.assertEqual(gate.main(), 1)
        fix.assert_not_called()
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("SolverArrays: BLOCK_LAYOUTS names ContactPatch, which is not defined", errors[0])
        self.assertIn(errors[0], output.getvalue())

    def check_reach(self, cases: list[tuple[str, dict[str, str], list[str]]]) -> None:
        """Compares the start of each REACH-001 error for REACH and these edits with the expected ones."""
        for name, edits, expected in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                write(Path(directory), REACH | edits)
                errors = [error.removeprefix("REACH-001 ") for error in gate.check_reachability(Path(directory))]
                self.assertEqual([e[:len(want)] for e, want in zip(errors, expected)], expected, errors)
                self.assertEqual(len(errors), len(expected), errors)

    def test_reachability_follows_references_from_the_player(self):
        """An import, a re-export or a test that calls `area` does not use it. Code that the Player runs does."""
        unused, rules = [f"{SHAPE}:1: area is not used"], "modules/gameplay/rules.mojo"
        imported, score = "from geo import area\n", "from geo import area\n\ndef score() -> Int: return area()\n"
        self.check_reach([
            ("no reference", {}, unused),
            ("import without a use", {ENTRY: imported + TICK + "    pass\n"}, unused),
            ("unit test", {"tests/test_geo.mojo": f"{imported}\ndef main():\n    _ = area()\n"}, unused),
            ("bench", {"bench/malphas/bench_geo.mojo": f"{imported}\ndef main():\n    _ = area()\n"}, unused),
            ("comment, docstring and string", {ENTRY: imported + TICK + '    """Calls area()."""\n    log("area()")  # area()\n'}, unused),
            ("method of the same name", {ENTRY: imported + TICK + "    _ = box.area()\n"}, unused),
            ("same name in another package", {
                "packages/map/__init__.mojo": "def area() -> Int: return 2\n", ENTRY: "from map import area\n" + TICK + "    _ = area()\n",
            }, unused),
            ("caller that nothing calls", {ENTRY: imported + TICK + "    pass\n\ndef _probe(): _ = area()\n"}, unused),
            ("caller that no product uses", {rules: score}, [f"{rules}:3: score is not used", *unused]),
            ("cycle", {rules: score + "def bonus(): _ = score()\n", SHAPE: "from gameplay.rules import bonus\ndef area(): bonus()\n"},
                [f"{rules}:4: bonus is not used", f"{rules}:3: score is not used", f"{SHAPE}:2: area is not used"]),
            ("export outside the entry files", {rules: imported + '@export("score")\ndef score() abi("C"): _ = area()\n'},
                [f"{rules}:3: score is not used", *unused]),
            ("call", {ENTRY: imported + TICK + "    _ = area()\n"}, []),
            ("chain of calls", {rules: score, ENTRY: "from gameplay.rules import score\n" + TICK + "    _ = score()\n"}, []),
            ("call through a private function", {ENTRY: imported + TICK + "    _probe()\n\ndef _probe(): _ = area()\n"}, []),
            ("constant", {ENTRY: imported + "comptime SIZE = area()\n" + TICK + "    _ = SIZE\n"}, []),
            ("callback", {ENTRY: imported + TICK + "    each(area)\n"}, []),
            ("renamed import", {ENTRY: "from geo import area as size\n" + TICK + "    _ = size()\n"}, []),
            ("import over lines", {ENTRY: "from geo import (\n    # shapes\n    area,\n)\n" + TICK + "    _ = area()\n"}, []),
            ("import in a function", {ENTRY: TICK + "    from geo.shapes import area\n    _ = area()\n"}, []),
            ("star import", {ENTRY: "from geo.shapes import *\n" + TICK + "    _ = area()\n"}, []),
            ("relative import", {"runtime/player/hud.mojo": score, ENTRY: "from .hud import score\n" + TICK + "    _ = score()\n"}, []),
            ("module name", {ENTRY: "from geo import shapes\n" + TICK + "    _ = shapes.area()\n"}, []),
            ("plain import", {ENTRY: "import geo.shapes\n" + TICK + "    _ = geo.shapes.area()\n"}, []),
            ("plain import with an alias", {ENTRY: "import geo.shapes as s\n" + TICK + "    _ = s.area()\n"}, []),
            ("types", {
                SHAPE: "trait Sized: pass\n\nstruct Tag: pass\n\nstruct Side(Sized): pass\n\n@note(Tag(1))\nstruct Box:\n    var side: Side\n",
                "packages/geo/__init__.mojo": "from .shapes import Box\n", ENTRY: "from geo import Box\n" + TICK + "    var box: Box\n",
            }, []),
            ("private names, constants and overloads", {
                SHAPE: "comptime LIMIT = 8\n\ndef _corner(): pass\n\ndef area() -> Int: return 1\n\ndef area(side: Int) -> Int: return side\n",
                ENTRY: imported + TICK + "    _ = area()\n",
            }, []),
            ("file of constants that nobody imports", {ENTRY: imported + TICK + "    _ = area()\n", "packages/geo/limits.mojo": "comptime LIMIT = 8\n"},
                ["packages/geo/limits.mojo:1: LIMIT is not used"]),
        ])

    def test_reachability_counts_a_sample_that_runs(self):
        """A sample is a product as a project (`malphas.project`), while a CI console program counts only as demo."""
        unused, workflow = [f"{SHAPE}:1: area is not used"], ".github/workflows/ci.yml"
        demo_msg = [f"{SHAPE}:1: area is only used by a console demo program"]
        demo_listed = {
            "scripts/reach_exceptions.json": json.dumps({
                "demo:area": {"until": "0.4.0", "reason": "Console demo only.", "symbols": [f"{SHAPE}:area"]}
            })
        }
        call = "from geo import area\n\n{}\n    _ = area()\n"
        program = {"samples/area/main.mojo": call.format("def main():")}
        manifest, rules = "samples/demo/malphas.project", "samples/demo/game/rules.mojo"
        project = {manifest: "schema=1\nsystems=game\n", "samples/demo/game/__init__.mojo": "from .rules import tick\n"}
        tasks = {"pixi.toml": REACH["pixi.toml"] + (
            '[tasks]\ntest-area = "cc a.c && mojo run -O0 -I packages samples/area/main.mojo"\ntest-hygiene = "python3 a.py"\n'
            'test-engine = { depends-on = ["test-area"] }\n'
        )}
        matrix = "    suite: [test-hygiene, test-engine]\n    run: pixi run --frozen ${{ matrix.suite }}\n"
        self.check_reach([
            ("program that nothing runs", program, unused),
            ("program in a task that CI skips", program | tasks | {workflow: "run: pixi run test-hygiene\n"}, unused),
            ("task in the name of a step", program | tasks | {workflow: "name: Same as `pixi run test-engine`\n"}, unused),
            ("project file that `tick` never calls", project | {rules: call.format("def demo():") + "\ndef tick(): pass\n"}, unused),
            ("systems without a manifest", {rules: call.format("def tick():")}, unused),
            ("program in a task that CI runs needs demo exception", program | tasks | {workflow: matrix}, demo_msg),
            ("program in a task that CI runs with demo exception", program | tasks | {workflow: matrix} | demo_listed, []),
            ("matrix as a block list with demo exception", program | tasks | {workflow: matrix.replace("[test-hygiene, test-engine]", "\n      - test-hygiene\n      - test-engine")} | demo_listed, []),
            ("program that a workflow builds with demo exception", program | {workflow: "run: mojo build -O3 samples/area/main.mojo -o area\n"} | demo_listed, []),
            ("project", project | {rules: call.format("def tick():")}, []),
            ("starter project", {"scripts/new_project.py": f"GAMEPLAY = '''{call.format('def tick():')}'''\n"}, []),
            ("library that a host language loads", {
                "examples/sim_batch/sim_batch.mojo": call.format('@export("sim_area")\ndef sim_area() abi("C"):'),
            }, []),
            ("SDK export through a sibling", {
                "sdk/capi/geo_capi.mojo": 'from geo_handle import size\n\n@export("geo_size")\ndef geo_size() abi("C"): _ = size()\n',
                "sdk/capi/geo_handle.mojo": call.format("def size():"),
            }, []),
        ])

    def test_reachability_tracks_methods_pal_headers_unowned_and_why(self):
        """Struct methods, test-only PAL headers, exceptions without an owner, and --why chains."""
        import symbol_reach
        struct_mod = """trait Drawable:
    def render(self): pass

def helper(): pass

struct Box(Drawable):
    var x: Int

    def __init__(out self):
        self.x = 0

    def render(self):
        pass

    def used_via_ptr(self):
        pass

    def dead_method(self):
        helper()
"""
        entry = (
            "from geo.shapes import Box\n"
            + TICK
            + "    var b = Box()\n    var p = Pointer(to=b)\n    p[].used_via_ptr()\n"
        )
        self.check_reach([
            ("method reachability and transitive dead helper", {
                SHAPE: struct_mod,
                ENTRY: entry,
            }, [f"{SHAPE}:18: Box.dead_method is not used", f"{SHAPE}:4: helper is not used"]),
            ("PAL header included by product C source", {
                ENTRY: "from geo import area\n" + TICK + "    _ = area()\n",
                "pal/host.c": '#include "used.h"\n',
                "pal/used.h": "int x;\n",
            }, []),
            ("PAL header only included by tests fails REACH-002", {
                ENTRY: "from geo import area\n" + TICK + "    _ = area()\n",
                "pal/host.c": "int main(void) { return 0; }\n",
                "pal/orphan.h": "int y;\n",
                "tests/test_orphan.c": '#include "orphan.h"\n',
            }, ["REACH-002 pal/orphan.h:1: PAL header is not included"]),
            ("exception without an owner", {
                "scripts/reach_exceptions.json": json.dumps({
                    "unowned:new-bucket": {"until": "0.4.0", "reason": "none", "symbols": [f"{SHAPE}:area"]}
                })
            }, ["unowned:new-bucket: exceptions need an owner"]),
        ])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            write(root, REACH | {SHAPE: struct_mod, ENTRY: entry})
            kind, chain = symbol_reach.Program(root).explain(f"{SHAPE}:Box.used_via_ptr")
            self.assertEqual(kind, "product")
            self.assertTrue(any(".used_via_ptr" in line for line in chain), chain)
            kind_dead, _ = symbol_reach.Program(root).explain(f"{SHAPE}:Box.dead_method")
            self.assertEqual(kind_dead, "unreachable")

    def test_user_code_never_reaches_the_raw_world(self):
        """One call in a sample, an example or a starter template fails. Engine code and comments may name it."""
        tick = "def tick(mut world: World):\n    {}\n"
        cases = [
            ("samples/demo/systems/sys.mojo", "_ = world.raw()", 1),
            ("examples/project/systems/gameplay.mojo", "ref raw = world.raw_mut()", 1),
            ("scripts/new_project.py", "_ = world.raw(); _ = world.raw_mut()", 2),
            ("samples/demo/systems/sys.mojo", "pass  # not world.raw()", 0),
            ("modules/scene/roles.mojo", "_ = world.raw()", 0),
        ]
        for path, line, calls in cases:
            with self.subTest(path=path, line=line), tempfile.TemporaryDirectory() as directory:
                write(Path(directory), {path: tick.format(line)})
                errors = gate.check_user_raw_world(Path(directory))
                self.assertEqual([error[:len(f"RAW-001 {path}: {calls} ")] for error in errors],
                                 [f"RAW-001 {path}: {calls} "] if calls else [])
        self.assertEqual(gate.check_user_raw_world(ROOT), [])

    def test_reachability_exceptions_match_what_is_unused(self):
        """An entry covers its symbols until a release. A symbol that is used or gone has to leave the list."""
        def listed(*symbols: str, until: str = "0.3.0") -> dict[str, str]:
            entry = {"until": until, "reason": "No view draws it.", "symbols": symbols}
            return {"scripts/reach_exceptions.json": json.dumps({"w8:shapes": entry})}

        area, rules, tools = f"{SHAPE}:area", "modules/gameplay/rules.mojo", "runtime/workbench/tools.mojo"
        engine = {rules: "def score(): pass\n", tools: "struct Tool: pass\n"}
        used = {ENTRY: "from geo import area\n" + TICK + "    _ = area()\n"}
        self.check_reach([
            ("not listed", engine, [f"{rules}:1: score is not used", f"{SHAPE}:1: area is not used", f"{tools}:1: Tool is not used"]),
            ("listed", engine | listed(area, f"{rules}:score", f"{tools}:Tool"), []),
            ("new symbol beside a listed one", listed(area) | {SHAPE: REACH[SHAPE] + "\ndef volume(): pass\n"}, [f"{SHAPE}:3: volume is not used"]),
            ("now used", listed(area) | used, [f"w8:shapes: {area} is used or gone"]),
            ("deleted", listed(area) | {SHAPE: ""}, [f"w8:shapes: {area} is used or gone"]),
            ("renamed", listed(area) | {SHAPE: "def size() -> Int: return 1\n"}, [f"{SHAPE}:1: size is not used", f"w8:shapes: {area} is used or gone"]),
            ("before its end", listed(area, until="0.2.1"), []),
            ("expired", listed(area, until="0.2.0"), ["w8:shapes: expired at 0.2.0 with 1 symbols. No view draws it."]),
        ])

    def test_api_breaks_require_a_migration_note(self):
        write(self.root, API | {"docs/migration.d/_TEMPLATE.md": "# Title\n", "docs/migration.d/older.md": "# Older\n"})
        git(self.root, "init", "-q")
        git(self.root, "add", ".")
        git(self.root, "commit", "-qm", "base")

        def edit(path: str, *pairs: tuple[str, str]) -> dict[str, str]:
            text = API[path]
            for old, new in pairs:
                self.assertIn(old, text)
                text = text.replace(old, new)
            return {path: text}

        signature = "def sweep(mut box: Box, distance: Float32, steps: Int = 4) raises -> Bool:"
        compatible = [
            ("unchanged", {}),
            ("new export and function", edit(INIT, ("Box,", "Box, Ball,")) | {SHAPES: API[SHAPES] + "struct Ball: pass\n"}),
            ("new package", {"packages/nav/__init__.mojo": "def walk(): pass\n"}),
            ("new overload", {SHAPES: API[SHAPES] + "def sweep(mut box: Box): pass\n"}),
            ("new parameter with a default", edit(SHAPES, ("steps: Int = 4", "steps: Int = 4, slop: Float32 = 0.0"))),
            ("new method, trait and decorator", edit(SHAPES, (
                "@fieldwise_init\nstruct Box(Copyable, Movable):", "@align(16)\n@fieldwise_init\nstruct Box(Copyable, Movable, Writable):",
            ), ("    def _grow", "    def flip(self): pass\n\n    def _grow"))),
            ("comments and docstrings", edit(INIT, ("Geometry.", "Shapes.")) | edit(SHAPES, (
                "Half extents.", "def gone(): pass",
            ), ("Moves a box.", "Sweeps a box."), ("    return True", "    return True  # hit"))),
            ("import layout", edit(INIT, ("LIMIT, SweepFn, Box, Grid, sweep, _raw_sweep", "(\n    sweep,  # moves a box\n    Box, Grid, LIMIT, SweepFn, _raw_sweep,\n)"))),
            ("star import", edit(INIT, ("LIMIT, SweepFn, Box, Grid, sweep, _raw_sweep", "*"))),
            ("signature layout", edit(SHAPES, (signature, "def sweep(\n    mut box: Box,\n    distance:Float32,  # meters\n    steps: Int=4,\n) raises -> Bool:"))),
            ("parameter names", edit(SHAPES, ("distance", "length"), ("scale[T:", "scale[U:")) | edit(VIEWS, ("box", "of"), ("[o:", "[p:"), ("Box, o]", "Box, p]"))),
            ("struct parameter name", edit(SHAPES, ("Grid[T:", "Grid[Cell:"), ("Self.T", "Self.Cell"))),
            ("definition moved in from another package", edit(INIT, ("from math import", "from .views import")) | {VIEWS: API[VIEWS] + "struct Vec3f: pass\n"}),
            ("values and bodies", edit(SHAPES, ("LIMIT: Int = 8", "LIMIT: Int = 16"), ("steps: Int = 4", "steps: Int = 8"), ("return by", "return by * 2"))),
            ("read-only argument", edit(SHAPES, ("mut box", "box"))),
            ("private function, constant and method", edit(INIT, (", _raw_sweep", "")) | edit(SHAPES, ("_raw_sweep(at: UInt64)", "_cast()"), ("_SLOTS", "_ROWS"), ("_grow(mut self)", "_shrink()"))),
            ("symbol outside the exports", {"packages/geo/extra.mojo": ""}),
            ("storage field", edit(SHAPES, ("var cells: Int", "var rows: Int\n    var columns: Int"), ("Self(0)", "Self(0, 0)"))),
            ("definition in another module", edit(INIT, (", sweep", ""), ("area as box_area", "area as box_area, sweep"))
                | edit(SHAPES, (signature, "def _unused():")) | {VIEWS: API[VIEWS] + f"{signature}\n    pass\n"}),
            ("C function, struct and constant added", edit(SDK, ("GEO_API void", "typedef struct GeoRay { float at[3]; } GeoRay;\nGEO_API int32_t geo_ray(const GeoRay* ray);\n#define GEO_ERR_RAY (-4)\nGEO_API void"))),
            ("C comments and layout", edit(SDK, ("/* meters */", "// m"), ("GeoWorld* world, const float* start3,", "GeoWorld *world,\n    const float *start3,"), ("    uint32_t body;", "  uint32_t   body ;"))),
            ("C fields on separate lines", edit(SDK, ("pos[GEO_AXES], distance;", "pos[3];\n    float distance;"))),
            ("C parameter names", edit(SDK, ("start3", "from"), ("out_hit", "hit"))),
            ("C constant spelling and version", edit(SDK, ("(-3)", "-3"), ("VERSION 1u", "VERSION 2u"))),
            ("C padding with a name", edit(SDK, ("pad0", "flags"))),
            ("C opaque type defined", edit(SDK, ("typedef struct GeoWorld GeoWorld;", "typedef struct GeoWorld { uint32_t count; } GeoWorld;"))),
            ("C inline function added", edit(SDK, ("/* Returns", "static inline int geo_two(void) { return 2; }\n/* Returns"))),
        ]
        breaking = [
            ("export removed", edit(INIT, ("sweep, _raw", "_raw")), ["sweep removed"]),
            ("export renamed", edit(INIT, ("as box_area", "as face_area")), ["box_area removed"]),
            ("package removed", {INIT: None}, ["Box removed", "Grid removed", "LIMIT removed", "SweepFn removed", "Vec3f removed", "box_area removed", "sweep removed"]),
            ("parameter added", edit(SHAPES, ("steps: Int = 4", "steps: Int = 4, slop: Float32")), ["sweep changed"]),
            ("parameter removed", edit(SHAPES, (", steps: Int = 4", "")), ["sweep changed"]),
            ("parameter type", edit(SHAPES, ("distance: Float32", "distance: Float64")), ["sweep changed"]),
            ("argument becomes mutable", edit(SHAPES, ("by: Float32", "mut by: Float32")), ["Box.scale changed"]),
            ("struct parameter type", edit(SHAPES, ("Grid[T: AnyType]", "Grid[T: Copyable]")), ["Grid changed"]),
            ("default removed", edit(SHAPES, ("steps: Int = 4", "steps: Int")), ["sweep changed"]),
            ("return type", edit(SHAPES, ("raises -> Bool", "raises -> Int")), ["sweep changed"]),
            ("return type of an alias", edit(VIEWS, ("Span[Float32", "Span[Float64")), ["box_area changed"]),
            ("method signature", edit(SHAPES, ("by: Float32) ->", "by: Float32, axis: Int) ->")), ["Box.scale changed"]),
            ("method removed", edit(SHAPES, ("def scale[", "def _scale[")), ["Box.scale removed"]),
            ("constructor field", edit(SHAPES, ("    var y: Float32\n", "    var y: Float32\n    var z: Float32\n")), ["Box fields changed"]),
            ("callback type", edit(SHAPES, ("def(UInt64, UInt32)", "def(UInt64, UInt64)")), ["SweepFn changed"]),
            ("constant type", edit(SHAPES, ("LIMIT: Int", "LIMIT: UInt32")), ["LIMIT changed"]),
            ("C function removed", edit(SDK, ("GEO_API void geo_destroy(GeoWorld* world);\n", "")), ["geo_destroy removed"]),
            ("C parameter type", edit(SDK, ("const float* start3", "const double* start3")), ["geo_sweep changed"]),
            ("C parameter added", edit(SDK, ("GeoHit* out_hit)", "GeoHit* out_hit, uint32_t mask)")), ["geo_sweep changed"]),
            ("C return type", edit(SDK, ("GEO_API void geo", "GEO_API int32_t geo")), ["geo_destroy changed"]),
            ("C field type", edit(SDK, ("uint32_t body", "uint64_t body")), ["GeoHit changed"]),
            ("C field added", edit(SDK, ("pad0;", "pad0;\n    uint64_t user;")), ["GeoHit changed"]),
            ("C fields reordered", edit(SDK, ("    uint32_t body;\n    uint32_t pad0;", "    uint32_t pad0;\n    uint32_t body;")), ["GeoHit changed"]),
            ("C array length", edit(SDK, ("GEO_AXES 3", "GEO_AXES 4")), ["GEO_AXES changed", "GeoHit changed"]),
            ("C size", edit(SDK, ("== 24", "== 32")), ["GeoHit changed"]),
            ("C callback", edit(SDK, ("uint32_t align", "uint64_t align")), ["GeoAllocFn changed"]),
            ("C error code", edit(SDK, ("(-3)", "(-5)")), ["GEO_ERR_FULL changed"]),
            ("header removed", {SDK: None}, ["GEO_AXES removed", "GEO_ERR_FULL removed", "GeoAllocFn removed", "GeoHit removed", "GeoWorld removed", "geo_destroy removed", "geo_sweep removed"]),
        ]
        notes = [
            ("new note", {NOTE: "# Sweeps\n"}, 0),
            ("updated note", {"docs/migration.d/older.md": "# Older\n\nMore.\n"}, 0),
            ("empty note", {NOTE: "\n"}, 1),
            ("template", {"docs/migration.d/_TEMPLATE.md": "# Other\n"}, 1),
            ("deleted note", {"docs/migration.d/older.md": None}, 1),
            ("note elsewhere", {"docs/geo-sweep.md": "# Sweeps\n"}, 1),
        ]

        def errors_after(edits: dict[str, str | None]) -> list[str]:
            git(self.root, "checkout", "-q", "-f", "HEAD")
            git(self.root, "clean", "-qfd")
            write(self.root, {path: text for path, text in edits.items() if text is not None})
            for path in (path for path, text in edits.items() if text is None):
                (self.root / path).unlink()
            return gate.check_public_api(self.root, "HEAD")

        for name, edits in compatible:
            with self.subTest(name):
                self.assertEqual(errors_after(edits), [])
        for name, edits, changes in breaking:
            with self.subTest(name):
                errors = errors_after(edits)
                self.assertEqual([e.split(": ", 1)[1].split(". Describe")[0].split("; ") for e in errors], [changes])
                self.assertEqual(errors_after(edits | {NOTE: "# Sweeps\n"}), [])
        for name, edits, count in notes:
            with self.subTest(name):
                self.assertEqual(len(errors_after(edit(INIT, ("sweep, _raw", "_raw")) | edits)), count)

    def test_untracked_out_params_need_keep_before_the_read(self):
        source = "runtime/sample.mojo"
        body = "def load(read: ReadFn) -> UInt64:\n    var size: UInt64 = 0\n"
        array = "def load(read: ReadFn) -> UInt64:\n    var ids = Array[UInt64, 2](fill=0)\n"
        ids = "    read(ids.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]())\n"
        cases = [
            ("address cast", body + f"    _ = read({ESCAPE})\n    return size\n", 1),
            ("origin cast", body + "    read(Pointer(to=size).unsafe_origin_cast[MutUntrackedOrigin]())\n    return size\n", 1),
            ("constructor", body + "    read(UnsafePointer[UInt64, MutUntrackedOrigin](to=size))\n    return size\n", 1),
            ("split over lines", body + f"    var rc = read(\n        {ESCAPE},\n    )\n    return size\n", 1),
            ("bound pointer", body + f"    var p = {ESCAPE}\n    read(p)\n    _ = size\n    return p[]\n", 1),
            ("array", array + ids + "    return ids[0]\n", 1),
            ("keep after the read", array + ids + "    var out = ids[0]\n    keep(ids)\n    return out\n", 1),
            ("keep in a comment", body + f"    read({ESCAPE})\n    # keep(size)\n    return size\n", 1),
            ("keep in another function", body + f"    read({ESCAPE})\n\ndef other():\n    keep(size)\n", 1),
            ("keep before the read", body + f"    read({ESCAPE})\n    keep(size)\n    return size\n", 0),
            ("keep for an array", array + ids + "    keep(ids)\n    return ids[0]\n", 0),
            ("caller memory", f"def load(mut size: UInt64):\n    read({ESCAPE})\n    size += 1\n", 0),
            ("alias, then cast", body + "    var p = Pointer(to=size)\n    read(p.unsafe_origin_cast[MutUntrackedOrigin]())\n    return size\n", 1),
            ("address, then cast", body + f"    var at = Int(Pointer(to=size))\n    read({ADDRESS})\n    return size\n", 1),
            ("alias of an alias", body + f"    var p = Pointer(to=size)\n    var at = Int(p)\n    read({ADDRESS})\n    return size\n", 1),
            ("alias, cast and keep", body + f"    var at = Int(Pointer(to=size))\n    read({ADDRESS})\n    keep(size)\n    return size\n", 0),
            ("alias of caller memory", f"def load(mut size: UInt64):\n    var at = Int(Pointer(to=size))\n    read({ADDRESS})\n    size += 1\n", 0),
            ("value loaded through a pointer", body + f"    var at = Pointer(to=size)[]\n    read({ADDRESS})\n    return size\n", 0),
            ("cast of another argument", body + "    var p = Pointer(to=size)\n    read(p, out.unsafe_origin_cast[MutUntrackedOrigin]())\n    return size\n", 0),
            ("type alias", "comptime Out = Pointer[UInt64, MutUntrackedOrigin]\n" + body + "    read(Out(to=size))\n    return size\n", 1),
            ("origin alias", "comptime Raw: Origin = MutUntrackedOrigin\n" + body + "    read(Pointer[UInt64, Raw](to=size))\n    return size\n", 1),
            ("function type", "comptime Fn = def(Pointer[UInt64, MutUntrackedOrigin]) thin\n" + body + "    Fn(Pointer(to=size))\n    return size\n", 0),
            ("keep in one branch", body + f"    if read({ESCAPE}) != 0:\n        keep(size)\n        return 0\n    return size\n", 1),
            ("keep in the other branch", body + f"    if a:\n        read({ESCAPE})\n    else:\n        keep(size)\n    return size\n", 1),
            ("keep in an inline branch", body + f"    var rc = read({ESCAPE})\n    if rc != 0: keep(size)\n    return size\n", 1),
            ("keep in a loop", body + f"    read({ESCAPE})\n    for i in range(n):\n        keep(size)\n    return size\n", 1),
            ("keep in every branch", body + f"    if read({ESCAPE}) == 0:\n        keep(size)\n        return size\n    else:\n        keep(size)\n        return size + 1\n", 0),
            ("keep after the branch", body + f"    if a:\n        read({ESCAPE})\n    keep(size)\n    return size\n", 0),
            ("tracked origin", body + "    read(Pointer(to=size))\n    return size\n", 0),
        ]
        for name, text, count in cases:
            with self.subTest(name):
                write(self.root, {source: text})
                self.assertEqual(len(gate.check_out_params(self.root, {})[0]), count)

        write(self.root, {source: body + f"    read({ESCAPE})\n    return size\n"})
        self.assertEqual(gate.check_out_params(self.root, {source: "load:size"}), ([], []))
        errors, stale = gate.check_out_params(self.root, {source: "load:other"})
        self.assertEqual((len(errors), stale), (1, [f"{source} load:other"]))

    def test_out_param_marker_needs_an_o3_task(self):
        marked = f"def load():\n    var size = 0\n    # MOJO-001: tests/test_load.mojo\n    read({ESCAPE})\n    return size\n"
        write(self.root, {"packages/a.mojo": marked, "tests/test_load.mojo": "def main():\n    load()\n"})
        o0, o3 = 'a = "mojo run -O3 b.mojo && mojo run tests/test_load.mojo"', 'a = "mojo run -O3 tests/test_load.mojo"'
        for manifest, count in ((o0, 1), (o3, 0)):
            write(self.root, {"pixi.toml": manifest})
            self.assertEqual(len(gate.check_out_params(self.root, {})[0]), count, manifest)
        write(self.root, {"tests/test_load.mojo": "def main():\n    pass\n"})
        self.assertEqual(len(gate.check_out_params(self.root, {})[0]), 1)

    def test_cpu_counts_respect_affinity(self):
        raw = "static int count(void) {\n    return (int)sysconf(_SC_NPROCESSORS_ONLN);\n}\n"
        guarded = raw.replace("    return", "    if (sched_getaffinity(0, sizeof(set), &set) == 0) return CPU_COUNT(&set);\n    return")
        cases = [
            ("raw", raw, 1),
            ("get_nprocs", raw.replace("sysconf(_SC_NPROCESSORS_ONLN)", "get_nprocs()"), 1),
            ("affinity first", guarded, 0),
            ("guard in another function", guarded + raw.replace("count", "other"), 1),
            ("comment", "/* sysconf(_SC_NPROCESSORS_ONLN) */\n", 0),
            ("page size", raw.replace("_SC_NPROCESSORS_ONLN", "_SC_PAGESIZE"), 0),
        ]
        for name, text, count in cases:
            with self.subTest(name):
                write(self.root, {"pal/pool.c": text})
                self.assertEqual(len(gate.check_cpu_counts(self.root, set())[0]), count)
        write(self.root, {"pal/pool.c": raw + raw.replace("count", "other")})
        errors, stale = gate.check_cpu_counts(self.root, {("pal/pool.c", "count")})
        self.assertEqual((len(errors), stale), (1, []))

    def test_only_core_packages_are_accepted(self):
        write(self.root, {f"packages/{name}/__init__.mojo": "" for name in gate.CORE_PACKAGES})
        self.assertEqual(gate.check_packages(self.root), [])
        for name in ("combat", "quest", "inventory", "dialogue", "rpg"):
            write(self.root, {f"packages/{name}/__init__.mojo": ""})
        write(self.root, {"packages/loose.mojo": "", "packages/README.md": ""})
        errors = gate.check_packages(self.root)
        self.assertEqual(len(errors), 6)
        self.assertTrue(all("samples/" in e for e in errors), errors)

    def test_stale_exceptions_fail(self):
        write(self.root, {"runtime/sample.mojo": "def load():\n    pass\n", "pal/pool.c": "int count(void) {\n    return 1;\n}\n"})
        git(self.root, "init", "-q")
        git(self.root, "add", ".")
        git(self.root, "commit", "-qm", "base")
        cases = [
            ("none", {}, set(), 0, "PASS"),
            ("fixed out-param", {"runtime/sample.mojo": "load:size"}, set(), 1, "MOJO-001 runtime/sample.mojo load:size"),
            ("deleted file", {"runtime/gone.mojo": "load:size"}, set(), 1, "MOJO-001 runtime/gone.mojo load:size"),
            ("fixed CPU count", {}, {("pal/pool.c", "count")}, 1, "PAL-001 pal/pool.c count"),
        ]
        for name, out_params, cpu_counts, code, message in cases:
            with self.subTest(name):
                result, output = self.run_gate("HEAD", out_params, cpu_counts)
                self.assertEqual((result, message in output), (code, True), output)

    def test_every_mojo_suite_has_a_runner(self):
        task = 'test-workbench = "mojo run tests/test_workbench.mojo"\n'
        files = {"pixi.toml": task, "tests/test_workbench.mojo": "", "tests/test_sweep.mojo": "", "tests/test_pal_probe.c": ""}
        cases = [
            ("no runner", {}, 2),
            ("pixi task", {"pixi.toml": task + 'test-sweep = "mojo run tests/test_sweep.mojo"\n', "tests/check.sh": "cc tests/test_pal_probe.c\n"}, 0),
            ("script", {"scripts/check_packages.py": 'SUITES = ("tests/test_sweep.mojo", "tests/test_pal_probe.c")\n'}, 0),
            ("Workbench entry", {"tests/test_workbench.mojo": "from test_sweep import main as check_sweep\n", "tests/test_pal_probe.c": "/* removed */"}, 1),
            ("Python test", {"tests/test_sweep_parity.py": 'COMMAND = ["mojo", "run", "tests/test_sweep.mojo", "tests/test_pal_probe.c"]\n'}, 0),
            ("workflow", {".github/workflows/ci.yml": "run: mojo run tests/test_sweep.mojo && cc tests/test_pal_probe.c\n"}, 0),
            ("longer name", {"pixi.toml": task + 'test-sweep = "mojo run tests/test_sweep_fast.mojo && tests/test_pal_probe_fast.c"\n'}, 2),
            ("document", {"docs/CI.md": "Run `tests/test_sweep.mojo` and `tests/test_pal_probe.c`.\n"}, 2),
        ]
        for name, edits, count in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                write(Path(directory), files | edits)
                self.assertEqual(len(gate.check_test_suites(Path(directory))), count)

    def test_every_version_matches_the_workspace(self):
        tool = 'ENGINE_VERSION = "0.2.0"\n'
        aligned = {
            "scripts/package_common.py": tool, "scripts/build_sdk.py": tool, "scripts/malphas_cli.py": tool,
            "scripts/malphas_mcp.py": 'SERVER_INFO = {"name": "malphas-mcp", "version": "0.2.0"}\n',
            "docs/maturity.json": '{\n  "release": "0.2.0",\n  "published": "0.2.0",\n  "subsystems": []\n}\n',
            "README.md": "tar -xzf malphas-0.2.0-linux-x86_64.tar.gz\n",
        }
        cases = [
            ("aligned", {}, []),
            ("stale tool", {"scripts/malphas_cli.py": tool.replace("0.2", "0.1")}, ["scripts/malphas_cli.py"]),
            ("stale server", {"scripts/malphas_mcp.py": 'SERVER_INFO = {"version": "0.1.0"}\n'}, ["scripts/malphas_mcp.py"]),
            ("suffix", {"docs/maturity.json": '{\n  "release": "0.2.0-dev",\n  "published": "0.2.0"\n}\n'}, ["docs/maturity.json"]),
            ("missing published", {"docs/maturity.json": '{\n  "release": "0.2.0",\n  "subsystems": []\n}\n'}, ["docs/maturity.json"]),
            ("invalid published", {"docs/maturity.json": '{\n  "release": "0.2.0",\n  "published": "v0.2.0"\n}\n'}, ["docs/maturity.json"]),
            ("no constant", {"scripts/build_sdk.py": "import package_common\n"}, ["scripts/build_sdk.py"]),
            ("new release", {"pixi.toml": '[workspace]\nversion = "0.3.0"\n', "README.md": "dist/malphas-0.2.0-linux-x86_64.tar.gz\n"}, [*list(aligned)[:5], "README.md:1"]),
            ("stale archive", {"docs/GUIDE.md": "\nmalphas-player-0.1.0-win64-x86_64.zip\n"}, ["docs/GUIDE.md:2"]),
            ("archive that no script writes", {"README.md": "malphas-engine-0.2.0-linux-x86_64.tar.gz\n"}, ["README.md:1"]),
            ("other archives", {"README.md": "malphas-libs-src-0.2.0.tar.gz malphas-sdk-0.2.0-alpha-linux-x86_64-v3.tar.gz\n"}, []),
            ("history", {"CHANGELOG.md": "malphas-0.1.0-linux-x86_64.tar.gz\n"}, []),
            ("migration guide", {"docs/MIGRATION.md": "malphas-0.1.0-linux-x86_64.tar.gz\n"}, []),
            (
                "published download and local dist archive coexist",
                {
                    "docs/maturity.json": '{\n  "release": "0.2.0",\n  "published": "0.1.5",\n  "subsystems": []\n}\n',
                    "README.md": (
                        "curl -fsSLO https://github.com/calinrus-dev/malphas/releases/download/v0.1.5/malphas-0.1.5-linux-x86_64.tar.gz\n"
                        "tar -xzf malphas-0.1.5-linux-x86_64.tar.gz\n"
                        "tar -xzf dist/malphas-0.2.0-linux-x86_64.tar.gz\n"
                    ),
                },
                [],
            ),
            (
                "unpublished release download URL fails VER-001",
                {
                    "docs/maturity.json": '{\n  "release": "0.2.0",\n  "published": "0.1.5",\n  "subsystems": []\n}\n',
                    "README.md": "curl -fsSLO https://github.com/calinrus-dev/malphas/releases/download/v0.2.0/malphas-0.2.0-linux-x86_64.tar.gz\n",
                },
                ["README.md:1", "README.md:1"],
            ),
            (
                "non-dist dev archive fails when published differs",
                {
                    "docs/maturity.json": '{\n  "release": "0.2.0",\n  "published": "0.1.5",\n  "subsystems": []\n}\n',
                    "README.md": "tar -xzf malphas-0.2.0-linux-x86_64.tar.gz\n",
                },
                ["README.md:1"],
            ),
            (
                "trailing bad archive on same line as good URL still fails",
                {
                    "docs/maturity.json": '{\n  "release": "0.2.0",\n  "published": "0.1.5",\n  "subsystems": []\n}\n',
                    "README.md": "curl -fsSLO https://github.com/calinrus-dev/malphas/releases/download/v0.1.5/malphas-0.1.5-linux-x86_64.tar.gz && tar -xzf malphas-0.2.0-linux-x86_64.tar.gz\n",
                },
                ["README.md:1"],
            ),
            (
                "malformed release tag in URL fails VER-001",
                {
                    "docs/maturity.json": '{\n  "release": "0.2.0",\n  "published": "0.1.5",\n  "subsystems": []\n}\n',
                    "README.md": "curl -fsSLO https://github.com/calinrus-dev/malphas/releases/download/0.1.5/malphas-0.1.5-linux-x86_64.tar.gz\n",
                },
                ["README.md:1"],
            ),
        ]
        for name, edits, sites in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                write(Path(directory), {"pixi.toml": '[workspace]\nversion = "0.2.0"\n'} | aligned | edits)
                errors = gate.check_versions(Path(directory))
                self.assertEqual([error.split()[1].rstrip(":") for error in errors], sites)

    def test_repository_is_clean(self):
        out_params, cpu_counts = gate.check_out_params(ROOT), gate.check_cpu_counts(ROOT)
        self.assertEqual(
            [
                *out_params[0], *cpu_counts[0], *gate.check_packages(ROOT), *gate.check_test_suites(ROOT),
                *gate.check_versions(ROOT), *gate.check_derived_schema_hashes(ROOT), *gate.check_reachability(ROOT),
                *gate.check_contracts(ROOT),
            ],
            [],
        )
        self.assertEqual([*out_params[1], *cpu_counts[1]], [], "allowlist entries that are no longer needed")


H, STOLAS = "pal/malphas_abi.h", "deps/stolas/pal/stolas_abi.h"
HOST, CONSTANTS = "runtime/abi/host.mojo", "runtime/abi/constants.mojo"
INPUT, VFS, IDS = "packages/input/input.mojo", "packages/vfs/archive.mojo", "modules/sim_runtime/scene_ids.mojo"
SCENE, REGISTRY, SKIN = "modules/scene/scene_components.mojo", "packages/ecs/registry.mojo", "pal/vk_skin.h"
ABI_JSON, FORMATS_JSON, LIMITS_JSON = (f"docs/contracts/{name}.json" for name in ("abi", "formats", "limits"))
FIX = "--fix-schema"
ABI = json.loads((ROOT / ABI_JSON).read_text())["version"]


def version(old: int, new: int) -> list[tuple]:
    return [
        (H, f"MALPHAS_ABI_VERSION {old}u", f"MALPHAS_ABI_VERSION {new}u"),
        (CONSTANTS, f"MALPHAS_ABI_VERSION: UInt32 = {old}", f"MALPHAS_ABI_VERSION: UInt32 = {new}"),
    ]


def io_field(name: str) -> list[tuple]:
    """Adds a pointer after the last one of MalphasHostIoTable, in C and Mojo."""
    c, mojo = "    uint64_t           stream_table_ptr;", "    var stream_table_ptr: UInt64\n"
    return [(H, c, f"{c}\n    uint64_t {name};"), (HOST, mojo, f"{mojo}    var {name}: UInt64\n")]


def table(path: str, change) -> tuple:
    """Edits a contract table by hand. `change` takes the parsed table."""
    def edit(text: str) -> str:
        change(rows := json.loads(text))
        return json.dumps(rows)
    return path, edit


class LayoutTest(unittest.TestCase):
    def sources(self, cells: int) -> gate.Sources:
        """A C struct and a Mojo copy of it, where the second field of each cell has another kind."""
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        write(directory, {
            "grid.h": "typedef struct { uint32_t flags; float x; uint8_t tag; } Cell;\n"
                      f"typedef struct {{ uint16_t mask[2]; Cell cells[{cells}]; uint64_t end; }} Grid;\n",
            "grid.mojo": "struct Cell:\n    var flags: UInt32\n    var x: Int32\n    var tag: UInt8\n\n\n"
                         f"struct Grid:\n    var mask: Array[UInt16, 2]\n    var cells: Array[Cell, {cells}]\n    var end: UInt64\n",
        })
        return gate.Sources(directory)

    def test_padding_and_kinds_of_an_array_of_structs(self):
        src = self.sources(2)
        align, layout = src.scalars("Grid", "grid.h")
        self.assertEqual((align, len(layout)), (8, 40))
        self.assertEqual([(at, gate.SCALAR_KINDS[kind]) for at, kind in enumerate(layout) if kind], [
            (0, "u2"), (2, "u2"), (4, "u4"), (8, "f4"), (12, "u1"), (16, "u4"), (20, "f4"), (24, "u1"), (32, "u8")])
        self.assertEqual(src.layout("grid.h:Grid"), "mask:u2[2]@0 cells:Cell[6]@4 end:u8@32")
        self.assertEqual(gate.mirror_errors(src, "structs", "Grid", {"c": "grid.h"}, "grid.mojo:Grid"),
                         "40 bytes for 40 of Grid; 8: f4, 8: i4, 20: f4, 20: i4")
        self.assertEqual(list(gate.layout_differences(layout, layout[:32])), ["32: u8"])

    def test_millions_of_scalars_take_no_time(self):
        src = self.sources(2_000_000)
        start = time.process_time()
        self.assertEqual(src.layout("grid.h:Grid"), "mask:u2[2]@0 cells:Cell[6000000]@4 end:u8@24000008")
        self.assertEqual(len(src.scalars("Grid", "grid.h")[1]), 24_000_016)
        self.assertLess(time.process_time() - start, 2.0)  # Too little for a Python object per scalar


class ContractTest(unittest.TestCase):
    """Each edit to a copy of the files that the contracts name gives its codes, with or without the submodule."""

    @classmethod
    def setUpClass(cls):
        cls.root = Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        cls.enterClassContext(mock.patch.object(gate, "Source", functools.lru_cache(maxsize=None)(gate.Source)))
        cls.tables = {name: json.loads((ROOT / path).read_text()) for name, path in gate.CONTRACTS.items()}
        named = set(re.findall(r'"([\w./-]+\.\w+)[:"]', json.dumps(cls.tables)))
        for path in {*named, *gate.SHARED_SOURCES, *gate.CONTRACTS.values(), IDS}:
            if not path.startswith("deps/") and (ROOT / path).is_file():
                (cls.root / path).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / path, cls.root / path)
        # The base is a release, where a change needs a bump.
        cls.tables["abi"]["released"] = ABI
        (cls.root / ABI_JSON).write_text(gate.table_text(cls.tables["abi"]) + "\n")
        git(cls.root, "init", "-q")
        git(cls.root, "add", ".")
        cls.pin = cls.tables["abi"]["submodules"]["deps/stolas"]
        cls.pin_stolas(cls.pin)
        git(cls.root, "commit", "-qm", "base")
        cls.write_stolas()

    @classmethod
    def pin_stolas(cls, commit: str) -> None:
        git(cls.root, "update-index", "--add", "--cacheinfo", f"160000,{commit},deps/stolas")

    @classmethod
    def write_stolas(cls) -> None:
        """Writes the Stolas declarations of the tables, so that these tests need no submodule."""
        abi, lines, mirror = cls.tables["abi"], [], "struct UIPrimitive(Copyable):\n"
        for name, row in abi["constants"].items():
            lines += [f"#define {name} {row['value']}"] * (row["c"] == STOLAS)
        for name in ("StolasInputEvent", "StolasUIPrimitive"):
            lines.append("typedef struct {")
            for field, kind, count in re.findall(r"(\w+):(\w\d)(?:\[(\d+)\])?@", abi["structs"][name]["fields"]):
                c, mojo = {"u4": ("uint32_t", "UInt32"), "u2": ("uint16_t", "UInt16"), "u1": ("uint8_t", "UInt8"), "f4": ("float", "Float32")}[kind]
                lines.append(f"{c} {field}[{count}];" if count else f"{c} {field};")
                if name == "StolasUIPrimitive":
                    mirror += f"    var {field}: " + (f"StaticTuple[{mojo}, {count}]\n" if count else f"{mojo}\n")
            lines.append(f"}} {name};")
        lines.append("typedef void (*StolasJobFn)(void* ctx, uint32_t first, uint32_t end, uint32_t worker);")
        write(cls.root, {STOLAS: "\n".join(lines) + "\n", "deps/stolas/src/ui/primitive.mojo": mirror})

    def errors_after(self, edits: list, base: list = ()) -> list[str]:
        """Applies `edits` to a commit with `base`, and returns what the gate says. FIX rewrites the tables."""
        self.addCleanup(self.write_stolas)
        self.addCleanup(git, self.root, "reset", "-q", "--hard", "HEAD")
        try:
            for commit, steps in ((True, base), (False, edits)):
                for step in steps:
                    if step == FIX:
                        self.assertEqual(gate.check_contracts(self.root, fix=True), [])
                        continue
                    file, text = self.root / step[0], (self.root / step[0]).read_text()
                    self.assertTrue(callable(step[1]) or step[1] in text, step)
                    file.write_text(step[1](text) if callable(step[1]) else text.replace(step[1], step[2], 1))
                if commit and base:
                    git(self.root, "commit", "-qam", "newer base")
            with contextlib.redirect_stdout(io.StringIO()):
                return gate.check_contracts(self.root, "HEAD")
        finally:
            git(self.root, "reset", "-q", "--hard", "HEAD^" if base else "HEAD")
            self.write_stolas()

    def check(self, cases: list[tuple], base: list = ()) -> None:
        for name, edits, codes in cases:
            with self.subTest(name):
                errors = self.errors_after(edits, base)
                self.assertEqual(" ".join(sorted({error.split()[0] for error in errors})), codes, errors)

    def test_the_boundary_needs_both_sides_and_a_bump(self):
        size, narrow = "    uint64_t    max_bytes,", "    uint32_t    max_bytes,"
        read = "    OpaquePointer[MutUntrackedOrigin],\n    {},\n    Pointer[UInt64, MutUntrackedOrigin],"
        vfs = "OpaquePointer[MutUntrackedOrigin], {}, Pointer"
        host_read, vfs_read = ((path, text.format("UInt64"), text.format("UInt32")) for path, text in ((HOST, read), (VFS, vfs)))
        self.check([
            ("unedited", [], ""),
            ("comment", [(H, "/* Platform IDs */", "/* Platforms */")], ""),
            ("C callback parameter", [(H, size, narrow)], "ABI-001 ABI-002 TABLE-001"),
            ("callback on every side", [(H, size, narrow), host_read, vfs_read, FIX], "ABI-001"),
            ("package alias", [vfs_read], "ABI-002"),
            ("fifth argument", [(H, size, f"{size} void* ctx,"), FIX], "ABI-001 ABI-002 ABI-003"),
            ("Stolas event order", [(STOLAS, "uint32_t code;\nfloat x;", "float x;\nuint32_t code;")], "ABI-001 ABI-002 TABLE-001"),
            ("Stolas primitive", [(STOLAS, "radii_px[4]", "radii_px[8]")], "ABI-001 ABI-002 TABLE-001"),
            ("surface materials", [("pal/vk_internal.h", "float pbr[SURFACE_CAPACITY][12];", "float pbr[SURFACE_CAPACITY][13];")], "ABI-001 ABI-002 TABLE-001"),
            ("draw order", [("pal/vk_internal.h", "flags, slot, mesh;", "flags, mesh, slot;")], "ABI-001 ABI-002 TABLE-001"),
            ("project I/O", [("pal/pal_project.h", "    uint32_t generation;", "    uint32_t build;\n    uint32_t generation;")], "ABI-001 ABI-002 TABLE-001"),
            ("Win32 project I/O", [("pal/pal_win32_project.h", "    uint8_t                  busy;\n", "")], "ABI-001 ABI-002 TABLE-001"),
            ("Mojo fields of one kind", [(HOST, "    var vp_x: UInt32\n    var vp_y: UInt32\n", "    var vp_y: UInt32\n    var vp_x: UInt32\n")], "ABI-002"),
            ("Mojo struct renamed", [(HOST, "struct StreamCompletion", "struct Completion")], "ABI-002"),
            ("C struct gone", [(H, "} MalphasVkCaps;", "} MalphasVkCap;"), FIX], "ABI-001 ABI-002"),
            ("thread", [table(ABI_JSON, lambda t: t["callbacks"]["MalphasAllocPagesFn"].update(thread="tick")), FIX], "ABI-001"),
            ("unknown thread", [table(ABI_JSON, lambda t: t["callbacks"]["MalphasAllocPagesFn"].update(thread="gpu")), FIX], "ABI-001 ABI-003"),
            ("type without a layout", [(H, "    uint32_t transfer_caps;", "    double transfer_caps;")], "TABLE-001"),
            ("missing table", [(LIMITS_JSON, lambda _: "")], "TABLE-001"),
        ])

    def test_boundary_constants_have_a_mirror(self):
        added = (H, "#define MALPHAS_PLATFORM_WIN64", "#define MALPHAS_PLATFORM_WEB 5u\n#define MALPHAS_PLATFORM_WIN64")
        def mirrors(*sites: str) -> tuple:
            return table(ABI_JSON, lambda t: t["constants"]["MALPHAS_PLATFORM_WEB"].update(mojo=[*sites]))
        self.check([
            ("gamepad button in Stolas", [(STOLAS, "STOLAS_PAD_BTN_A 0", "STOLAS_PAD_BTN_A 1")], "ABI-001 ABI-002 TABLE-001"),
            ("gamepad button in Mojo", [(INPUT, "INPUT_PAD_BTN_A: UInt32 = 0", "INPUT_PAD_BTN_A: UInt32 = 1")], "ABI-002"),
            ("gamepad button renamed in Mojo", [(INPUT, "INPUT_PAD_BTN_A:", "INPUT_PAD_BTN_SOUTH:")], "ABI-002"),
            ("event on both sides", [(STOLAS, "STOLAS_EVENT_KEY 3", "STOLAS_EVENT_KEY 13"), (CONSTANTS, "EVENT_KEY: UInt32 = 3", "EVENT_KEY: UInt32 = 13"),
                                     (INPUT, "INPUT_EVENT_KEY: UInt32 = 3", "INPUT_EVENT_KEY: UInt32 = 13"), FIX], "ABI-001"),
            ("crossed forward", [(H, "STOLAS_KEY_F1\n", "STOLAS_KEY_F5\n")], "ABI-001 ABI-002 TABLE-001"),
            ("new C constant", [added], "ABI-002 TABLE-001"),
            ("new C constant without a mirror", [added, FIX], "ABI-002"),
            ("new C constant that Mojo lacks", [added, FIX, mirrors(f"{CONSTANTS}:PLATFORM_WEB"), FIX], "ABI-002"),
            ("new C constant with a mirror", [added, FIX, mirrors(f"{CONSTANTS}:PLATFORM_WEB"), (CONSTANTS, "comptime PLATFORM_WIN64", "comptime PLATFORM_WEB: UInt32 = 5\ncomptime PLATFORM_WIN64"), FIX], ""),
            ("new constant marked C-only", [added, FIX, mirrors()], ""),
            ("C-only value", [("pal/pal_stream.h", "MAX_INFLIGHT 32u", "MAX_INFLIGHT 64u"), FIX], ""),
            ("shared constant marked C-only", [table(ABI_JSON, lambda t: t["constants"]["STOLAS_PAD_BTN_A"].update(mojo=[])), FIX], "ABI-001 DATA-005"),
            ("struct mirror dropped", [table(ABI_JSON, lambda t: t["structs"]["MalphasSkinDesc"].update(mojo=[])), FIX], "DATA-005"),
            ("callback mirror dropped", [table(ABI_JSON, lambda t: t["callbacks"]["MalphasAllocPagesFn"]["mojo"].pop(0)), FIX], "DATA-005"),
            ("callback mirror whose Stolas file is gone", [table(ABI_JSON, lambda t: t["callbacks"]["MalphasAllocPagesFn"]["mojo"].pop()), FIX], ""),
        ])

    def test_each_release_takes_one_bump(self):
        released = (ABI_JSON, f'"released": {ABI}', f'"released": {ABI + 1}')
        self.check([
            ("change without a bump", [*io_field("extra_table_ptr"), FIX], "ABI-001"),
            ("change with a bump", [*version(ABI, ABI + 1), *io_field("extra_table_ptr"), FIX], ""),
            ("bump in C only", [version(ABI, ABI + 1)[0], *io_field("extra_table_ptr"), FIX], "ABI-002"),
            ("bump without a change", [*version(ABI, ABI + 1), FIX], "ABI-001"),
            ("two bumps", [*version(ABI, ABI + 2), *io_field("extra_table_ptr"), FIX], "ABI-004"),
            ("released by hand", [*version(ABI, ABI + 1), *io_field("extra_table_ptr"), released, FIX], "ABI-004"),
        ])
        unreleased = [*version(ABI, ABI + 1), *io_field("extra_table_ptr"), FIX]
        self.check([
            ("refinement before the release", [*io_field("net_table_ptr"), FIX], ""),
            ("second bump before the release", [*version(ABI + 1, ABI + 2), *io_field("net_table_ptr"), FIX], "ABI-004"),
            ("version taken back", [*version(ABI + 1, ABI), *io_field("net_table_ptr"), FIX], "ABI-004"),
            ("release with a hidden change", [released, *io_field("net_table_ptr"), FIX], "ABI-001"),
            ("release", [released, FIX], ""),
            ("row of a live struct dropped", [table(ABI_JSON, lambda t: t["structs"].pop("InstanceSurfaces")), FIX], "DATA-005"),
        ], unreleased)
        self.check([
            ("change after the release", [*io_field("net_table_ptr"), FIX], "ABI-001"),
            ("next bump", [*version(ABI + 1, ABI + 2), *io_field("net_table_ptr"), FIX], ""),
        ], [*unreleased, released, FIX])

    def test_saved_components_and_released_hashes_stay(self):
        old = "0xF3C7AA637DE820F1"
        line = f'    if hash == {old} or hash == 0x63EBAF2CAFB4482F: return "malphas.AuthoredMeshRef kind:u4 pad0:u4"'
        acoustic, flags, fov = "modules/scene/acoustic_material.mojo", "    var flags: UInt32\n", "    var fov_deg: Float32\n"
        def former(name: str, names: str) -> tuple:
            """Gives FORMER_NAMES to the component of a name."""
            label = f'    comptime COMPONENT_NAME: StaticString = "{name}"\n'
            return (SCENE, label, f'{label}    comptime FORMER_NAMES: StaticString = "{names}"\n')
        joint = (SCENE, '"malphas.Joint"', '"malphas.Constraint"')
        self.check([
            ("field added", [(acoustic, flags, f"{flags}    var damping: Float32\n"), FIX], ""),
            ("field added without --fix-schema", [(acoustic, flags, f"{flags}    var damping: Float32\n")], "TABLE-001"),
            ("field removed", [(acoustic, flags, ""), FIX], "COMP-001"),
            ("fields reordered", [(acoustic, flags, ""), (acoustic, "    var material: UInt32", f"{flags}    var material: UInt32"), FIX], ""),
            ("field widened", [(acoustic, flags, "    var flags: UInt64\n"), FIX], ""),
            ("field narrowed", [(acoustic, flags, "    var flags: UInt16\n"), FIX], "COMP-001"),
            ("field loses its sign", [(acoustic, flags, "    var flags: Int32\n"), FIX], "COMP-001"),
            ("integer in a float that cannot hold it", [(acoustic, flags, "    var flags: Float32\n"), FIX], "COMP-001"),
            ("path that grows", [("modules/scene/scene_refs.mojo", "MESH_ASSET_PATH_BYTES: Int = 64", "MESH_ASSET_PATH_BYTES: Int = 128"), FIX], "COMP-001"),
            ("field renamed", [(SCENE, fov, "    var fov: Float32\n"), FIX], "COMP-001"),
            ("field renamed with its former name", [(SCENE, fov, "    var fov: Float32\n"), former("malphas.SceneCamera", ".fov_deg=fov"), FIX], ""),
            ("former name of a field that is gone", [(SCENE, fov, ""), former("malphas.SceneCamera", ".fov_deg=fov"), FIX], "COMP-001"),
            ("saved name", [joint, FIX], "COMP-001"),
            ("saved name with its former one", [joint, former("malphas.Constraint", "malphas.Joint"), FIX], ""),
            ("former name on another type", [joint, former("malphas.Collider", "malphas.Joint"), FIX], "COMP-001"),
            ("former name of a field beside its current one", [(acoustic, flags, ""), (acoustic, "    comptime COMPONENT_NAME", '    comptime FORMER_NAMES: StaticString = ".flags=material"\n    comptime COMPONENT_NAME'), FIX], "COMP-001"),
            ("former name on two types", [joint, former("malphas.Constraint", "malphas.Joint"), former("malphas.Collider", "malphas.Joint"), FIX], "COMP-001"),
            ("32 leaves", [(acoustic, flags, flags + "".join(f"    var extra_{i}: UInt32\n" for i in range(28))), FIX], ""),
            ("33 leaves", [(acoustic, flags, flags + "".join(f"    var extra_{i}: UInt32\n" for i in range(29))), FIX], "COMP-001"),
            ("released hash gone", [(IDS, old, "0xF3C7AA637DE820F2")], "COMP-002"),
            ("released hash in a comment", [(IDS, line, f"        # {line.strip()}")], "COMP-002"),
            ("released hash behind code", [(IDS, f"hash == {old}", f"hash == 0: pass  # {old}")], "COMP-002"),
        ])

        renamed = [joint, former("malphas.Constraint", "malphas.Joint"), FIX]
        self.check([
            ("former name dropped", [(SCENE, '    comptime FORMER_NAMES: StaticString = "malphas.Joint"\n', ""), FIX], "COMP-001"),
        ], renamed)

    def test_formats_and_limits_keep_their_evidence(self):
        header = "    uint32_t joint_count;\n    uint32_t vertex_count;\n"
        reordered = (SKIN, header, "    uint32_t vertex_count;\n    uint32_t joint_count;\n")
        baker, guide = "scripts/baker/constants.py", "shaders/sirius_guide.slang"
        assets = [("pal/vk_mesh.h", "MALPHAS_ASSET_VERSION_U32 1u", "MALPHAS_ASSET_VERSION_U32 2u"), (VFS, "MPAK_VERSION: UInt32 = 1", "MPAK_VERSION: UInt32 = 2"),
                  (baker, "MPAK_VERSION = 1", "MPAK_VERSION = 2"), (baker, "\nASSET_VERSION = 1", "\nASSET_VERSION = 2")]
        slots, no_slots = (REGISTRY, "comptime MAX_RESOURCES: Int = 64", "comptime SLOTS: Int = 64"), table(LIMITS_JSON, lambda t: t.pop("resources"))
        magic = ("pal/vk_mesh.h", "0x313030304E494B53ULL", "0x323030304E494B53ULL")
        mpak_magic = (VFS, "MPAK_MAGIC: UInt64 = 0x31", "MPAK_MAGIC: UInt64 = 0x32")
        no_same = table(FORMATS_JSON, lambda t: t["mpak"].pop("same"))
        old_magic = table(FORMATS_JSON, lambda t: t["mskin"]["at"].update({f"{baker}:MSKIN_MAGIC": 0}))
        def unversion(tables: dict) -> None:
            site = f"{baker}:MPAK_VERSION"
            tables["mpak"]["at"][site] = tables["mpak"]["version"].pop(site)
        no_copy = table(LIMITS_JSON, lambda t: t["materials"]["at"].pop(f"{baker}:MAX_GPU_MATERIALS"))
        fixture = "tests/fixtures/scenes/v0.1.0.mscene"
        self.check([
            ("layout", [reordered, FIX], "DATA-004"),
            ("layout and another constant", [reordered, (SKIN, "MAX_CLIPS   16u", "MAX_CLIPS   32u"), FIX], "DATA-004"),
            ("layout and version", [reordered, *assets, FIX], ""),
            ("version that the baker does not write", [reordered, *assets[:2], FIX], "DATA-001"),
            ("C copy of a limit", [("pal/vk_internal.h", "MAX_MESH_ASSETS      2048u", "MAX_MESH_ASSETS      4096u"), FIX], "DATA-001"),
            ("baker copy of a limit", [(baker, "MAX_GPU_MATERIALS = 512", "MAX_GPU_MATERIALS = 1024"), FIX], "DATA-001"),
            ("swarm reserve copy of entity limit", [("pal/vk_swarm.h", "MALPHAS_SWARM_CPU_RESERVE     65536u", "MALPHAS_SWARM_CPU_RESERVE     4096u"), FIX], "DATA-001"),
            ("C copy of the dirty box limit", [("pal/vk_internal.h", "DIRTY_AABB_CAPACITY  8192u", "DIRTY_AABB_CAPACITY  16384u"), FIX], "DATA-001"),
            ("shader copy of the dirty box limit", [(guide, "DIRTY_AABB_CAPACITY_GPU = 8192u", "DIRTY_AABB_CAPACITY_GPU = 4096u"), FIX], "DATA-001"),
            ("dirty box limit as a literal", [(guide, "dirty_count > DIRTY_AABB_CAPACITY_GPU", "dirty_count > 8192u")], "DATA-003"),
            ("fixture dropped", [table(FORMATS_JSON, lambda t: t["mscene"]["fixtures"].pop(fixture))], "DATA-005"),
            ("fixture digest swapped", [table(FORMATS_JSON, lambda t: t["mscene"]["fixtures"].update({fixture: "0" * 64}))], "DATA-002 DATA-005"),
            ("format dropped", [table(FORMATS_JSON, lambda t: t.pop("mbak"))], "DATA-005"),
            ("test renamed", [("tests/test_vfs_standalone.mojo", "def test_mscene_field_table()", "def test_mscene_fields()")], "DATA-003"),
            ("test dropped from a live limit", [table(LIMITS_JSON, lambda t: t["materials"]["evidence"].update(edge=None))], "DATA-005"),
            ("row of a live limit dropped", [no_slots], "DATA-005"),
            ("limit removed from the sources and the table", [slots, no_slots], ""),
            ("limit removed from the sources only", [slots, FIX], "DATA-001"),
            ("magic", [magic, FIX], "DATA-005"),
            ("magic and version", [magic, *assets, FIX], ""),
            ("magic beside a copy of the old one", [magic, old_magic, FIX], "DATA-005"),
            ("equal magics no longer compared", [no_same, FIX], "DATA-005"),
            ("one of two magics, no longer compared", [no_same, mpak_magic, FIX], "DATA-005"),
            ("version no longer compared", [table(FORMATS_JSON, unversion), FIX], "DATA-005"),
            ("baker copy of a version dropped", [table(FORMATS_JSON, lambda t: t["mskin"]["version"].pop(f"{baker}:ASSET_VERSION"))], "DATA-005"),
            ("baker copy of a limit dropped", [no_copy], "DATA-005"),
            ("baker copy of a limit gone from both", [(baker, "MAX_GPU_MATERIALS = 512", "MATERIAL_ROWS = 512"), no_copy], ""),
        ])
        self.check([
            ("version taken back", [*((path, new, old) for path, old, new in assets), FIX], "DATA-005"),
        ], [*assets, FIX])
        file = self.root / fixture
        file.write_bytes(file.read_bytes()[:-1])
        self.addCleanup(git, self.root, "reset", "-q", "--hard", "HEAD")
        self.assertEqual([error[:len(fixture) + 9] for error in gate.check_contracts(self.root)], [f"DATA-002 {fixture}"])

    def test_evidence_is_code_and_not_a_comment(self):
        c, mojo, python = "tests/test_vk_mesh.c", "tests/test_vfs_standalone.mojo", "tests/test_albedo_bench.py"
        c_head, mojo_head = "static int check_pack_versions_and_flags(void) {\n", "def test_mscene_field_table() raises:\n"
        python_head = "    def test_instance_tint(self):\n"
        flag = "(12, UInt32(10), VFS_ERR_VERSION)"
        def edge(*claim: str) -> tuple:
            return table(LIMITS_JSON, lambda t: t["materials"]["evidence"].update(edge=[*claim]))
        self.check([
            ("test without a token", [edge(f"{c}:check_glb_textures")], "DATA-003"),
            ("empty token", [edge(f"{c}:check_glb_textures", "")], "DATA-003"),
            ("blank token", [edge(f"{c}:check_glb_textures", "   ")], "DATA-003"),
            ("empty claim", [edge()], "DATA-003 DATA-005"),
            ("C block comment", [(c, "{ 1u << 31, 0u, -8 }", "/* { 1u << 31, 0u, -8 } */")], "DATA-003"),
            ("C line comment", [(c, "MALPHAS_MBAK_MAGIC_U64 ^ 1u,", "0u, // MALPHAS_MBAK_MAGIC_U64 ^ 1u,")], "DATA-003"),
            ("Mojo comment", [(mojo, flag, f"# {flag}")], "DATA-003"),
            ("Mojo docstring", [(mojo, f"{flag}, ", ""), (mojo, mojo_head, f'{mojo_head}    """{flag}"""\n')], "DATA-003"),
            ("Mojo docstring in single quotes", [(mojo, f"{flag}, ", ""), (mojo, mojo_head, f"{mojo_head}    '''{flag}'''\n")], "DATA-003"),
            ("Python docstring", [(python, "in (7, 65535):", "in (7,):"), (python, python_head, f"{python_head}        '''65535'''\n")], "DATA-003"),
            ("Python comment", [(python, "in (7, 65535):", "in (7,):  # 65535")], "DATA-003"),
            ("markers in a C literal", [(c, c_head, f'{c_head}    puts("// 12 /* rows");\n'), edge(f"{c}:check_pack_versions_and_flags", "// 12 /* rows")], ""),
            ("marker in a Mojo literal", [(mojo, mojo_head, f'{mojo_head}    print("# 12 rows")\n'), edge(f"{mojo}:test_mscene_field_table", "# 12 rows")], ""),
            ("triple-quoted Mojo argument", [(mojo, mojo_head, f'{mojo_head}    print("""12 rows""")\n'), edge(f"{mojo}:test_mscene_field_table", "12 rows")], ""),
        ])

    def test_released_scenes_carry_the_hashes_of_the_table(self):
        rows, found = self.tables["components"], set()
        for path in self.tables["formats"]["mscene"]["fixtures"]:
            data = (ROOT / path).read_bytes()
            if struct.unpack_from("<I", data, 68)[0] != 0:
                continue  # Files with a field table migrate by name, not by the `released` list.
            count = struct.unpack_from("<I", data, 64)[0]
            entries = (struct.unpack_from("<HHIQ", data, 96 + 48 * i) for i in range(count))
            found |= {f"0x{schema:016X}" for component, _, _, schema in entries if component >= 64}
        self.assertEqual([sum(schema in row["released"] for row in rows.values()) for schema in found], [1] * len(found))
        self.assertEqual(len(found & {row["hash"] for row in rows.values()}), 11)
        self.assertEqual(found - {row["hash"] for row in rows.values()}, {"0xF3C7AA637DE820F1", "0x4588A2E076F373A7"})

    def test_a_clone_without_submodules_compares_the_commit(self):
        moved = "1" * 40
        self.addCleanup(self.write_stolas)
        self.addCleanup(self.pin_stolas, self.pin)
        for checked_out, commit, codes, fixed in (
            (True, self.pin, [], []), (True, moved, ["ABI-005"], []), (False, self.pin, [], []), (False, moved, ["ABI-005"], ["ABI-005"]),
        ):
            with self.subTest(checked_out=checked_out, commit=commit):
                self.addCleanup(git, self.root, "checkout", "-q", "HEAD", "--", "docs")
                shutil.rmtree(self.root / "deps/stolas", ignore_errors=True)
                (self.root / "deps/stolas").mkdir()
                if checked_out:
                    self.write_stolas()
                self.pin_stolas(commit)
                self.assertEqual([e.split()[0] for e in gate.check_contracts(self.root)], codes)
                self.assertEqual([e.split()[0] for e in gate.check_contracts(self.root, fix=True)], fixed)
                self.assertEqual([e.split()[0] for e in gate.check_contracts(self.root)], fixed)
                git(self.root, "checkout", "-q", "HEAD", "--", "docs")
        self.addCleanup(git, self.root, "reset", "-q", "--hard", "HEAD")
        self.pin_stolas(self.pin)
        path, drop = table(ABI_JSON, lambda t: t["structs"]["StolasUIPrimitive"].update(mojo=[]))
        write(self.root, {path: drop((self.root / path).read_text())})
        self.assertEqual([e.split(":")[0] for e in gate.check_contracts(self.root, "HEAD")], ["DATA-005 structs.StolasUIPrimitive"])
        git(self.root, "checkout", "-q", "HEAD", "--", "docs")
        write(self.root, {INPUT: (ROOT / INPUT).read_text().replace("INPUT_PAD_BTN_A: UInt32 = 0", "INPUT_PAD_BTN_A: UInt32 = 1")})
        self.assertEqual({e.split(":")[0] for e in gate.check_contracts(self.root)}, {f"ABI-002 {INPUT}"})

    def test_the_command_compares_with_the_base_and_fixes_the_tables(self):
        others = {name: lambda *_: [] for name in ("check_user_raw_world", "check_packages", "check_test_suites", "check_versions",
                                                   "check_derived_schema_hashes", "missing_block_symbols", "check_reachability",
                                                   "check_public_api")}
        others |= {name: lambda *_: ([], []) for name in ("check_out_params", "check_cpu_counts")}
        def run(*arguments: str) -> int:
            with (
                mock.patch.multiple(gate, **others), mock.patch.object(sys, "argv", ["gate", "--root", str(self.root), *arguments]),
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()),
            ):
                try:
                    return gate.main()
                except SystemExit as usage_error:
                    return usage_error.code

        self.addCleanup(git, self.root, "reset", "-q", "--hard", "HEAD")
        self.assertEqual([run("--base", "HEAD"), run("--base", "missing"), run(FIX)], [0, 2, 0])
        tables = {path: (self.root / path).read_text() for path in gate.CONTRACTS.values()}
        self.assertEqual(tables, {path: gate.git(self.root, "show", f"HEAD:{path}") for path in tables})
        for path, old, new in io_field("extra_table_ptr"):
            file = self.root / path
            file.write_text(file.read_text().replace(old, new, 1))
        self.assertEqual([run(), run(FIX), run(), run("--base", "HEAD"), run(FIX)], [1, 0, 0, 1, 0])
        self.assertNotEqual(tables[ABI_JSON], (self.root / ABI_JSON).read_text())


if __name__ == "__main__":
    unittest.main()
