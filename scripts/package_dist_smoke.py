"""Consumer smoke source compiled against precompiled .mojoc packages."""

CONSUMER_SMOKE_MOJO = """\"\"\"Out-of-tree consumer smoke test using ONLY precompiled .mojoc packages (zero repo access).\"\"\"

from std.collections import List
from std.ffi import external_call
from std.memory import OpaquePointer
from math import Vec3f, Quat, TILE_WIDTH, verify_xform_layouts
from vfs import MpakReader, MpakSlice, VFS_OK, mpak_open, mpak_read_slice, verify_vfs_layouts
from input import InputActionMap, verify_input_layouts
from render_graph import RenderGraph, rg_reset, verify_render_graph_layouts
from ui import UI_ATLAS_W, UI_ATLAS_H, verify_all_ui_layouts
from phx_audio import AcousticEnvProbe, AudioArena, Fdtd2DSolver
from sirius import (
    LightGuideCell,
    SdfClipmapHeader,
    SiriusReservoir,
    make_spatial_guide_key,
    verify_sirius_layouts,
)
from ecs import EcsWorld, AllocPagesFn, COMP_TRANSFORM, verify_ecs_layouts
from physics import (
    BodyDesc,
    PhysicsWorld,
    physics_spawn_body,
    physics_step,
    physics_world_init_in_buffer,
    physics_world_required_bytes,
    verify_physics_layouts,
)
from animation import AnimStateMachine, PoseBuffer, verify_anim_core_layouts
from nav import NavAgentShape
from hud import verify_hud_layouts
from tween import TweenDesc, TweenPool
from audio_spatial import SpatialMixer
from behavior import Blackboard
from net import RollbackSession
from procgen import ValueNoise


def main() raises:
    verify_xform_layouts()
    verify_vfs_layouts()
    verify_input_layouts()
    verify_render_graph_layouts()
    verify_all_ui_layouts()
    verify_sirius_layouts()
    verify_ecs_layouts()
    verify_physics_layouts()
    verify_anim_core_layouts()
    verify_hud_layouts()
    var v = Vec3f(1.0, 2.0, 3.0) + Vec3f(0.5, 0.0, -0.5)
    var imap = InputActionMap.empty()
    var pbuf = List[UInt8](length=Int(physics_world_required_bytes(64)) + 64, fill=0)
    var pworld = PhysicsWorld.empty()
    if physics_world_init_in_buffer(pworld, Int(pbuf.unsafe_ptr()), UInt64(len(pbuf)), 64) != 0:
        raise Error("physics_world_init_in_buffer failed")
    _ = physics_spawn_body(pworld, BodyDesc.dynamic_sphere(Vec3f(0.0, 4.0, 0.0), 0.5, 1.0))
    physics_step(pworld, Float32(1.0 / 60.0))
    var rg = RenderGraph()
    rg_reset(rg)
    var fsm = AnimStateMachine()
    var pose = PoseBuffer(4)
    _ = fsm.state_count + pose.bone_count + RollbackSession[UInt32, 2, 16]().current_frame
    var tweens = TweenPool[8]()
    _ = tweens.play(TweenDesc(0.0, 1.0, 0.5))
    _ = SpatialMixer(48000).active_voices()
    _ = Blackboard[]().scalar(0)
    _ = ValueNoise.eval(1, v.x, v.y)
    var probe = AcousticEnvProbe.default_room()
    _ = imap.axis(0)
    _ = pworld.body_count
    _ = probe.rt60_mid
    comptime assert TILE_WIDTH == 8 and UI_ATLAS_W == 512 and UI_ATLAS_H == 512 and COMP_TRANSFORM > 0
    var key = make_spatial_guide_key(v, Vec3f(0.0, 1.0, 0.0), Float32(0.5), UInt32(0))
    var res = SiriusReservoir.empty()
    var sdf_hdr = SdfClipmapHeader.default_at(Vec3f(0.0, 0.0, 0.0), Float32(0.125))
    _ = res.sample_count()
    _ = sdf_hdr.dim
    if (key & 1) == 0:
        raise Error("invalid sirius spatial key")
    var pak_path = String("__PAK_PATH__\0")
    var mode = String("rb\0")
    var fp = external_call["fopen", Int](pak_path.as_bytes().unsafe_ptr(), mode.as_bytes().unsafe_ptr())
    if fp == 0:
        raise Error("cannot open bundled showcase.mpak")
    _ = external_call["fseek", Int32](fp, Int64(0), Int32(2))
    var sz = external_call["ftell", Int64](fp)
    _ = external_call["fseek", Int32](fp, Int64(0), Int32(0))
    var buf = external_call["malloc", Int](Int(sz))
    var rd = external_call["fread", Int](buf, Int(1), Int(sz), fp)
    _ = external_call["fclose", Int32](fp)
    var rdr = MpakReader.empty()
    if mpak_open(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=buf), UInt64(rd), rdr) != VFS_OK:
        raise Error("mpak_open failed on bundled showcase.mpak")
    var sl = MpakSlice.empty()
    if mpak_read_slice(rdr, "mesh/0.mmesh", sl) != VFS_OK or sl.size < 64:
        raise Error("missing mesh/0.mmesh in bundled showcase.mpak")
    external_call["free", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=buf))
    print("PASS EXTERNAL PACKAGE CONSUMER | imported 17 .mojoc packages & verified bundled showcase.mpak")
"""
