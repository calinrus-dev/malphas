"""Deterministic 180-tick Sanctum third-person vertical-slice verification suite."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true
from input import (
    INPUT_EVENT_KEY,
    INPUT_EVENT_POINTER_MOV,
    INPUT_KEY_SPACE,
    INPUT_MOD_SHIFT,
)
from math.vec import HALF_PI, Vec3f
from physics import BodyDesc, PhysicsWorld, physics_spawn_body, physics_world_destroy, physics_world_init
from renderer.planner import build_orbit_camera_gpu, project_world_to_screen
from sim_runtime import (
    GameplayTriggerKind,
    LocomotionState,
    ProjectManifest,
    SanctumDemoArena,
    ThirdPersonCameraRig,
    ThirdPersonController,
    ThirdPersonInput,
    locomotion_state_to_u32,
    make_third_person_input_map,
    parse_project_manifest,
    sanctum_demo_destroy,
    sanctum_demo_init,
    sanctum_demo_state_hash,
    sanctum_demo_step,
    third_person_input_from_map,
)
from workbench.project import ProjectSpec, parse_project

# Allocation leak tracker backed by a C-allocated 4-word block [allocs, frees, alloc_bytes, free_bytes]
# addressed through a process env var so C-ABI AllocPagesFn/FreePagesFn record every allocation.
def _trk_key() -> String:
    return String("MALPHAS_SANCTUM_TRK\0")


def _trk_addr() -> Int:
    var key = _trk_key()
    var raw = external_call["getenv", Int](key.as_bytes().unsafe_ptr())
    keep(key)
    if raw == 0:
        return 0
    return Int(external_call["strtoull", UInt64](raw, Int(0), Int32(10)))


def _trk_begin() -> Pointer[UInt64, MutUntrackedOrigin]:
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=external_call["calloc", Int](4, 8))
    var val = String(UInt64(Int(blk))) + String("\0")
    var key = _trk_key()
    _ = external_call["setenv", Int32](key.as_bytes().unsafe_ptr(), val.as_bytes().unsafe_ptr(), Int32(1))
    keep(key); keep(val)
    return blk


def _trk_end(blk: Pointer[UInt64, MutUntrackedOrigin]):
    var key = _trk_key()
    _ = external_call["unsetenv", Int32](key.as_bytes().unsafe_ptr())
    keep(key)
    external_call["free", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(blk)))


def _alloc_pages(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var align = max(UInt64(64), UInt64(align_bytes))
    var sz = (size_bytes + align - 1) & ~(align - 1)
    var ptr = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](align, sz)
    if Int(ptr) == 0:
        return None
    _ = external_call["memset", Int](ptr, Int32(0), sz)
    var tr = _trk_addr()
    if tr != 0:
        var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
        blk[unsafe_offset=0] += 1
        blk[unsafe_offset=2] += size_bytes
    return ptr


def _free_pages(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    var tr = _trk_addr()
    if tr != 0:
        var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
        blk[unsafe_offset=1] += 1
        blk[unsafe_offset=3] += size_bytes
    external_call["free", NoneType](ptr)


@fieldwise_init
struct SessionSummary(Copyable, Movable):
    var final_hash: UInt64
    var chain_hash: UInt64
    var saw_idle: Bool
    var saw_walk: Bool
    var saw_run: Bool
    var saw_step_up: Bool
    var saw_jump: Bool
    var saw_fall: Bool
    var saw_land: Bool
    var saw_checkpoint: Bool
    var saw_goal: Bool
    var saw_occluded: Bool
    var min_occluded_dist: Float32
    var recovered_dist: Float32
    var peak_y: Float32
    var footsteps: UInt32
    var landings: UInt32
    var triggers: UInt32
    var audio_cues: UInt32
    var final_pos: Vec3f
    var final_cam_dist: Float32


def _scripted_input(tick: Int) -> ThirdPersonInput:
    """180-tick deterministic third-person script covering all Sanctum vertical-slice mechanics."""
    if tick < 6:
        return ThirdPersonInput.idle()
    if tick < 36:
        # Walk forward along -Z
        return ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, False)
    if tick < 72:
        # Sprint forward along -Z, auto-stepping up onto the 0.24m Sanctum dais & crossing checkpoint
        return ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, True)
    if tick == 72:
        # Jump forward from the raised dais
        return ThirdPersonInput(0.0, 0.55, 0.0, 0.0, True, False)
    if tick < 116:
        # Airborne arc (jump -> fall) and touchdown (land + landing audio cue)
        return ThirdPersonInput(0.0, 0.55, 0.0, 0.0, False, False)
    if tick < 126:
        # Orbit camera yaw toward HALF_PI so spring-arm sweeps into the +X colonnade wall
        return ThirdPersonInput(0.0, 0.0, HALF_PI / Float32(10.0), 0.0, False, False)
    if tick < 136:
        # Hold occluded angle behind wall
        return ThirdPersonInput.idle()
    if tick < 146:
        # Orbit camera back to clear +Z corridor
        return ThirdPersonInput(0.0, 0.0, -HALF_PI / Float32(10.0), 0.0, False, False)
    if tick < 156:
        # Allow spring-arm to smoothly recover toward desired_dist
        return ThirdPersonInput.idle()
    # Sprint forward into the Sanctum goal trigger volume
    return ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, True)


def _run_sanctum_session() raises -> SessionSummary:
    var arena = SanctumDemoArena()
    assert_equal(sanctum_demo_init(arena, _alloc_pages, _free_pages, True), Int32(0))
    assert_true(arena.physics.storage_ptr != 0)
    assert_true(arena.audio.arena_base != 0)

    var dt = Float32(1.0 / 60.0)
    var chain = UInt64(14695981039346656037)
    var saw_idle = False
    var saw_walk = False
    var saw_run = False
    var saw_step_up = False
    var saw_jump = False
    var saw_fall = False
    var saw_land = False
    var saw_checkpoint = False
    var saw_goal = False
    var saw_occluded = False
    var min_occluded_dist = arena.camera.desired_dist
    var recovered_dist = Float32(0.0)
    var peak_y = arena.controller.body.position.y

    for tick in range(180):
        var inp = _scripted_input(tick)
        var rep = sanctum_demo_step(arena, inp, dt)
        var step_h = sanctum_demo_state_hash(arena)
        chain = (chain ^ step_h) * UInt64(1099511628211)

        if rep.locomotion == LocomotionState.idle:
            saw_idle = True
        elif rep.locomotion == LocomotionState.walk:
            saw_walk = True
        elif rep.locomotion == LocomotionState.run:
            saw_run = True
        elif rep.locomotion == LocomotionState.jump:
            saw_jump = True
        elif rep.locomotion == LocomotionState.fall:
            saw_fall = True
        elif rep.locomotion == LocomotionState.land:
            saw_land = True

        # Before jump (tick < 72), reaching dais height while grounded confirms auto-step
        if tick < 72 and arena.controller.body.grounded != 0 and rep.player_pos.y > Float32(1.10):
            saw_step_up = True
        if rep.player_pos.y > peak_y:
            peak_y = rep.player_pos.y

        if rep.entered_trigger == GameplayTriggerKind.checkpoint:
            saw_checkpoint = True
        if rep.entered_trigger == GameplayTriggerKind.goal:
            saw_goal = True

        if tick >= 118 and tick < 142 and rep.camera_occluded:
            saw_occluded = True
            if rep.camera_dist < min_occluded_dist:
                min_occluded_dist = rep.camera_dist
        if tick == 155:
            assert_false(rep.camera_occluded)
            recovered_dist = rep.camera_dist

    assert_equal(arena.tick_count, UInt64(180))
    assert_true(arena.audio.modal_rem_frames[0] > 0 or arena.audio.modal_rem_frames[1] > 0)

    var summary = SessionSummary(
        sanctum_demo_state_hash(arena),
        chain,
        saw_idle,
        saw_walk,
        saw_run,
        saw_step_up,
        saw_jump,
        saw_fall,
        saw_land,
        saw_checkpoint,
        saw_goal,
        saw_occluded,
        min_occluded_dist,
        recovered_dist,
        peak_y,
        arena.controller.footstep_count,
        arena.controller.landing_count,
        arena.controller.trigger_enter_count,
        arena.audio_cues_emitted,
        arena.controller.body.position,
        arena.camera.current_dist,
    )

    sanctum_demo_destroy(arena, _free_pages)
    assert_equal(arena.physics.storage_ptr, 0)
    assert_equal(arena.audio.arena_base, UInt64(0))
    return summary^


def _test_coyote_time_and_input_map() raises:
    # Verify make_third_person_input_map + third_person_input_from_map
    var keys = make_third_person_input_map()
    var dt = Float32(1.0 / 60.0)
    keys.begin_frame(dt, INPUT_MOD_SHIFT)
    keys.push_event(INPUT_EVENT_KEY, UInt32(ord("W")), 0.0, 0.0)
    keys.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0)
    keys.push_event(INPUT_EVENT_POINTER_MOV, 0, Float32(100.0), Float32(100.0))
    keys.push_event(INPUT_EVENT_POINTER_MOV, 0, Float32(125.0), Float32(90.0))
    keys.evaluate(dt)
    var inp = third_person_input_from_map(keys)
    assert_almost_equal(inp.move_y, Float32(1.0), atol=1e-5)
    assert_true(inp.jump_pressed)
    assert_true(inp.sprint)
    assert_true(inp.orbit_yaw < Float32(0.0))
    assert_true(inp.orbit_pitch < Float32(0.0))

    # Verify coyote-time jump succeeds shortly after walking off a ledge
    var phys = PhysicsWorld.empty()
    assert_equal(physics_world_init(phys, _alloc_pages, 16), Int32(0))
    _ = physics_spawn_body(phys, BodyDesc.static_box(Vec3f(0.0, Float32(-0.5), 0.0), Vec3f(Float32(1.0), Float32(0.5), Float32(1.0))))
    var ctrl = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), Float32(-0.95)), True)
    var fwd = Vec3f(0.0, 0.0, -1.0)
    var right = Vec3f(1.0, 0.0, 0.0)
    # Step off the ledge until airborne, then trigger jump within the 120ms coyote window
    var went_airborne = False
    for _ in range(15):
        ctrl.step(phys, fwd, right, ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, True), dt)
        if ctrl.body.grounded == 0:
            went_airborne = True
            break
    assert_true(went_airborne)
    assert_true(ctrl.coyote_timer > Float32(0.0))
    ctrl.step(phys, fwd, right, ThirdPersonInput(0.0, 1.0, 0.0, 0.0, True, False), dt)
    assert_true(ctrl.body.velocity.y > Float32(5.0))
    assert_equal(locomotion_state_to_u32(ctrl.locomotion), locomotion_state_to_u32(LocomotionState.jump))
    physics_world_destroy(phys, _free_pages)
    assert_equal(phys.storage_ptr, 0)


def _test_rest_height_and_jump_at_any_frame_rate() raises:
    var phys = PhysicsWorld.empty()
    assert_equal(physics_world_init(phys, _alloc_pages, 16), Int32(0))
    _ = physics_spawn_body(phys, BodyDesc.static_box(Vec3f(0.0, Float32(-0.5), 0.0), Vec3f(Float32(5.0), Float32(0.5), Float32(5.0))))
    var fwd = Vec3f(0.0, 0.0, -1.0)
    var right = Vec3f(1.0, 0.0, 0.0)
    for hz in [30, 60, 144, 240]:
        var dt = Float32(1.0) / Float32(hz)
        var ctrl = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)
        for _ in range(20):
            ctrl.step(phys, fwd, right, ThirdPersonInput(0.0, 0.0, 0.0, 0.0, False, False), dt)
            assert_almost_equal(ctrl.body.position.y, Float32(0.915), atol=1e-3)
        var top = Float32(0.0)
        for i in range(hz):
            ctrl.step(phys, fwd, right, ThirdPersonInput(0.0, 0.0, 0.0, 0.0, i == 0, False), dt)
            top = max(top, ctrl.body.position.y)
        assert_true(top > Float32(1.8))
        assert_almost_equal(ctrl.body.position.y, Float32(0.915), atol=1e-3)
    physics_world_destroy(phys, _free_pages)


def _test_rig_moves_along_the_drawn_view() raises:
    var phys = PhysicsWorld.empty()
    assert_equal(physics_world_init(phys, _alloc_pages, 16), Int32(0))
    _ = physics_spawn_body(phys, BodyDesc.static_box(Vec3f(0.0, Float32(-0.5), 0.0), Vec3f(Float32(50.0), Float32(0.5), Float32(50.0))))
    var rig = ThirdPersonCameraRig.default()
    rig.yaw = Float32(0.7); rig.pitch = Float32(0.3)
    rig.update(phys, Vec3f(2.0, 1.0, -3.0), 0.0)
    var eye = rig.camera_pos
    var p = rig.pivot
    var view = build_orbit_camera_gpu(1.0, rig.yaw, rig.pitch, rig.current_dist, p.x, p.y, p.z)
    assert_almost_equal(eye.x, view.cam_local_x, atol=1e-4)
    assert_almost_equal(eye.y, view.cam_local_y, atol=1e-4)
    assert_almost_equal(eye.z, view.cam_local_z, atol=1e-4)

    # W walks into the screen, D walks to its right side, and the avatar turns its back to the camera.
    var ahead = p + rig.forward_xz()
    var aside = p + rig.right_xz()
    var at = project_world_to_screen(view, p.x, p.y, p.z, 0.0, 0.0, 100.0, 100.0)
    var w = project_world_to_screen(view, ahead.x, ahead.y, ahead.z, 0.0, 0.0, 100.0, 100.0)
    var d = project_world_to_screen(view, aside.x, aside.y, aside.z, 0.0, 0.0, 100.0, 100.0)
    assert_almost_equal(w.sx, at.sx, atol=1e-2)
    assert_true(w.ndc_z > at.ndc_z and d.sx > at.sx + Float32(1.0))
    var ctrl = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)
    ctrl.step(phys, rig.forward_xz(), rig.right_xz(), ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, False), Float32(1.0 / 60.0))
    assert_almost_equal(ctrl.facing_yaw, rig.yaw, atol=1e-5)
    physics_world_destroy(phys, _free_pages)


def _test_sanctum_manifest_parsers() raises:
    var path = String("examples/sanctum_demo/malphas.project\0")
    var mode = String("rb\0")
    var fp = external_call["fopen", Int](path.as_bytes().unsafe_ptr(), mode.as_bytes().unsafe_ptr())
    keep(path); keep(mode)
    assert_true(fp != 0)
    var buf = Array[UInt8, 512](fill=0)
    var n = external_call["fread", UInt64](
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr())),
        UInt64(1),
        UInt64(512),
        fp,
    )
    _ = external_call["fclose", Int32](fp)
    assert_true(n > 0 and n < 512)

    var p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var manifest = ProjectManifest.empty()
    assert_true(parse_project_manifest(manifest, p, Int(n)))
    assert_equal(manifest.width, UInt32(1280))
    assert_equal(manifest.height, UInt32(720))

    var wb_spec = ProjectSpec.empty()
    assert_true(parse_project(wb_spec, p, Int(n)))
    assert_equal(wb_spec.width, UInt32(1280))
    assert_equal(wb_spec.height, UInt32(720))
    keep(buf)

    var named = StaticString("schema=1\nscenes=A\nassets=a\nsystems=s\npak=level\nwidth=1\nheight=1\n").as_bytes()
    var q = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(named.unsafe_ptr()))
    assert_true(parse_project_manifest(manifest, q, len(named)))
    var named_spec = ProjectSpec.empty()
    assert_true(parse_project(named_spec, q, len(named)))


def main() raises:
    var trk = _trk_begin()
    _test_sanctum_manifest_parsers()
    _test_coyote_time_and_input_map()
    _test_rest_height_and_jump_at_any_frame_rate()
    _test_rig_moves_along_the_drawn_view()

    var run_a = _run_sanctum_session()
    var run_b = _run_sanctum_session()

    # Exact locomotion state transitions
    assert_true(run_a.saw_idle)
    assert_true(run_a.saw_walk)
    assert_true(run_a.saw_run)
    assert_true(run_a.saw_step_up)
    assert_true(run_a.saw_jump)
    assert_true(run_a.saw_fall)
    assert_true(run_a.saw_land)
    assert_true(run_a.peak_y > Float32(2.0))

    # Spring-arm camera occlusion pull-in + smooth recovery
    assert_true(run_a.saw_occluded)
    assert_true(run_a.min_occluded_dist < Float32(2.0))
    assert_true(run_a.recovered_dist > run_a.min_occluded_dist + Float32(1.0))

    # Footsteps, landing cues, and trigger volumes (checkpoint + goal)
    assert_true(run_a.footsteps >= UInt32(4))
    assert_true(run_a.landings >= UInt32(1))
    assert_true(run_a.saw_checkpoint)
    assert_true(run_a.saw_goal)
    assert_true(run_a.triggers >= UInt32(2))
    assert_true(run_a.audio_cues >= run_a.footsteps + run_a.landings + run_a.triggers)

    # Bit-identical determinism across two independent 180-tick runs
    assert_equal(run_a.final_hash, run_b.final_hash)
    assert_equal(run_a.chain_hash, run_b.chain_hash)
    assert_equal(run_a.footsteps, run_b.footsteps)
    assert_equal(run_a.landings, run_b.landings)
    assert_equal(run_a.triggers, run_b.triggers)
    assert_equal(run_a.audio_cues, run_b.audio_cues)
    assert_equal(run_a.final_pos.x, run_b.final_pos.x)
    assert_equal(run_a.final_pos.y, run_b.final_pos.y)
    assert_equal(run_a.final_pos.z, run_b.final_pos.z)
    assert_equal(run_a.final_cam_dist, run_b.final_cam_dist)

    # Zero heap / PAL page leaks
    assert_true(trk[unsafe_offset=0] >= UInt64(5))
    assert_equal(trk[unsafe_offset=0], trk[unsafe_offset=1])
    assert_equal(trk[unsafe_offset=2], trk[unsafe_offset=3])
    var allocs = trk[unsafe_offset=0]
    _trk_end(trk)
    print(
        "PASS SANCTUM GAMEPLAY VERTICAL SLICE | 180 ticks, steps="
        + String(run_a.footsteps)
        + " landings="
        + String(run_a.landings)
        + " triggers="
        + String(run_a.triggers)
        + " cam_min="
        + String(run_a.min_occluded_dist)
        + " cam_rec="
        + String(run_a.recovered_dist)
        + " allocs="
        + String(allocs)
        + " hash="
        + String(run_a.final_hash)
    )
