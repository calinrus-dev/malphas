"""Third-person controller, camera and input map in a small arena, and the systems of the Sanctum project."""

from std.benchmark import keep
from std.ffi import external_call
from std.math import cos, sin
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true
from ecs import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD, INVALID_ENTITY, World
from ecs.archetype import entity_index
from ecs.slab import COL_YAW, slab_col_f32
from ecs.world import ecs_get_telemetry, ecs_spawn_archetype
from gameplay import SpringArmCamera
from input import (
    INPUT_EVENT_KEY,
    INPUT_EVENT_POINTER_MOV,
    INPUT_KEY_SPACE,
    INPUT_MOD_SHIFT,
)
from math.vec import HALF_PI, Vec3f
from physics import BodyDesc, PhysicsWorld, physics_spawn_body, physics_world_destroy, physics_world_init
from renderer.planner import build_orbit_camera_gpu, project_world_to_screen
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_bind_role
from scene.scene_runtime import scene_world_init
from scene.scene_state import scene_set_root
from sim_runtime import (
    LocomotionState,
    ProjectManifest,
    ThirdPersonController,
    ThirdPersonInput,
    make_third_person_input_map,
    parse_project_manifest,
    third_person_input_from_map,
)
from systems import tick as sanctum_tick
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
struct Session(Copyable, Movable):
    var hash: UInt64
    var gaits: List[LocomotionState]  # Each one that the run went through
    var stepped_up: Bool
    var peak_y: Float32
    var footsteps: UInt32
    var landings: UInt32
    var shortest_arm: Float32  # Behind the wall
    var recovered_arm: Float32
    var final_arm: Float32


def _scripted_input(tick: Int) -> ThirdPersonInput:
    """Walks up a step, jumps, turns the camera into a wall and back, and runs on, in 180 ticks."""
    if tick < 6:
        return ThirdPersonInput.idle()
    if tick < 36:
        # Walk forward along -Z
        return ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, False)
    if tick < 72:
        # Sprint forward along -Z, up the 0.24 m step
        return ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, True)
    if tick == 72:
        # Jump forward from the step
        return ThirdPersonInput(0.0, 0.55, 0.0, 0.0, True, False)
    if tick < 116:
        # Airborne arc (jump -> fall) and touchdown
        return ThirdPersonInput(0.0, 0.55, 0.0, 0.0, False, False)
    if tick < 126:
        # Orbit camera yaw toward HALF_PI so spring-arm sweeps into the +X wall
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
    # Sprint forward again
    return ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, True)


def _run_session() raises -> Session:
    var phys = PhysicsWorld.empty()
    assert_equal(physics_world_init(phys, _alloc_pages, 16), Int32(0))
    _ = physics_spawn_body(phys, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.1, 0.75))
    _ = physics_spawn_body(phys, BodyDesc.static_box(Vec3f(0.0, 0.12, -8.1), Vec3f(2.6, 0.12, 4.9)))  # The step
    _ = physics_spawn_body(phys, BodyDesc.static_box(Vec3f(1.85, 2.0, -7.2), Vec3f(0.3, 2.0, 3.2)))  # The wall
    var ctrl = ThirdPersonController.spawn(Vec3f(0.0, 0.915, 0.0), True)
    var cam = SpringArmCamera(ctrl.body.position)
    var run = Session(14695981039346656037, [], False, 0.0, 0, 0, cam.cfg.arm_length, 0.0, 0.0)
    for tick in range(180):
        var inp = _scripted_input(tick)
        cam.orbit(inp.orbit_yaw, inp.orbit_pitch)
        var s = sin(cam.yaw)
        var c = cos(cam.yaw)
        ctrl.step(phys, Vec3f(-s, 0.0, -c), Vec3f(c, 0.0, -s), inp, Float32(1.0 / 60.0))
        cam.update(phys, ctrl.body.position, Float32(1.0 / 60.0))

        if ctrl.locomotion not in run.gaits:
            run.gaits.append(ctrl.locomotion.copy())
        run.stepped_up = run.stepped_up or (tick < 72 and ctrl.body.grounded != 0 and ctrl.body.position.y > 1.1)
        run.peak_y = max(run.peak_y, ctrl.body.position.y)
        if tick >= 118 and tick < 142 and cam.occluded:
            run.shortest_arm = min(run.shortest_arm, cam.arm_length)
        if tick == 155:
            assert_false(cam.occluded)
            run.recovered_arm = cam.arm_length
        for v in [ctrl.body.position, ctrl.body.velocity, cam.eye]:
            for x in [v.x, v.y, v.z]:
                run.hash = (run.hash ^ UInt64(x.to_bits())) * UInt64(1099511628211)
    run.footsteps = ctrl.footstep_count
    run.landings = ctrl.landing_count
    run.final_arm = cam.arm_length
    physics_world_destroy(phys, _free_pages)
    return run^


def _test_scripted_run() raises:
    var run = _run_session()
    for gait in [
        LocomotionState.idle, LocomotionState.walk, LocomotionState.run, LocomotionState.jump, LocomotionState.fall,
        LocomotionState.land,
    ]:
        assert_true(gait in run.gaits)
    assert_true(run.stepped_up)
    assert_true(run.peak_y > 2.0)
    assert_true(run.footsteps >= 4 and run.landings >= 1)
    # The arm pulls in before the wall and then comes back smoothly.
    assert_true(run.shortest_arm < 2.0)
    assert_true(run.recovered_arm > run.shortest_arm + 0.5 and run.final_arm > run.recovered_arm + 1.0)
    assert_equal(run.hash, _run_session().hash)
    print("scripted run: steps", run.footsteps, "landings", run.landings, "arm", run.shortest_arm, run.recovered_arm, run.final_arm)


def _test_sanctum_tick() raises:
    """W walks the avatar at 3.5 m/s along the view, and the relic turns 0.85 rad/s."""
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc_pages, 1, 64, _free_pages), Int32(0))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    var root = ecs_spawn_archetype(world.raw_mut(), _alloc_pages, _free_pages, mask, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    scene_set_root(world, root)
    var avatar = ecs_spawn_archetype(world.raw_mut(), _alloc_pages, _free_pages, mask, 0, root, 1.0, 0.5, 2.0)
    var relic = ecs_spawn_archetype(world.raw_mut(), _alloc_pages, _free_pages, mask, 0, root, 0.0, 1.0, 0.0)
    assert_true(ecs_bind_role(world, _alloc_pages, _free_pages, ROLE_MOVE, avatar))
    assert_true(ecs_bind_role(world, _alloc_pages, _free_pages, ROLE_SPIN, relic))
    var keys = make_third_person_input_map()
    var dt = Float32(1.0 / 60.0)
    for frame in range(60):
        keys.begin_frame(dt, 0)
        if frame == 0:
            keys.push_event(INPUT_EVENT_KEY, UInt32(ord("W")), 0.0, 0.0)
        keys.evaluate(dt)
        sanctum_tick(world, keys, dt)
    var at = ecs_get_telemetry(world.raw(), avatar)
    assert_almost_equal((Vec3f(at.local_x, at.local_y, at.local_z) - Vec3f(1.0, 0.5, 2.0)).length(), Float32(3.5), atol=1e-3)
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(relic))]
    assert_almost_equal(slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)], Float32(0.85), atol=1e-3)
    world^.destroy()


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
    assert_true(ctrl.locomotion == LocomotionState.jump)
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


def _test_controller_moves_along_the_drawn_view() raises:
    var phys = PhysicsWorld.empty()
    assert_equal(physics_world_init(phys, _alloc_pages, 16), Int32(0))
    _ = physics_spawn_body(phys, BodyDesc.static_box(Vec3f(0.0, Float32(-0.5), 0.0), Vec3f(Float32(50.0), Float32(0.5), Float32(50.0))))
    var cam = SpringArmCamera(Vec3f(2.0, 1.0, -3.0))
    cam.orbit(0.7, 0.08)
    cam.update(phys, Vec3f(2.0, 1.0, -3.0), 1.0 / 60.0)
    var p, distance = cam.orbit_view()
    var view = build_orbit_camera_gpu(1.0, cam.view_yaw, cam.view_pitch, distance, p.x, p.y, p.z)
    var fwd = Vec3f(-sin(cam.yaw), 0.0, -cos(cam.yaw))
    var right = Vec3f(cos(cam.yaw), 0.0, -sin(cam.yaw))

    # W walks into the screen, D walks to its right side, and the avatar turns its back to the camera.
    var ahead = p + fwd
    var aside = p + right
    var at = project_world_to_screen(view, p.x, p.y, p.z, 0.0, 0.0, 100.0, 100.0)
    var w = project_world_to_screen(view, ahead.x, ahead.y, ahead.z, 0.0, 0.0, 100.0, 100.0)
    var d = project_world_to_screen(view, aside.x, aside.y, aside.z, 0.0, 0.0, 100.0, 100.0)
    assert_almost_equal(w.sx, at.sx, atol=1e-2)
    assert_true(w.ndc_z > at.ndc_z and d.sx > at.sx + Float32(1.0))
    var ctrl = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)
    ctrl.step(phys, fwd, right, ThirdPersonInput(0.0, 1.0, 0.0, 0.0, False, False), Float32(1.0 / 60.0))
    assert_almost_equal(ctrl.facing_yaw, cam.yaw, atol=1e-5)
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
    _test_controller_moves_along_the_drawn_view()
    _test_scripted_run()
    _test_sanctum_tick()

    # Zero heap / PAL page leaks
    assert_true(trk[unsafe_offset=0] >= UInt64(5))
    assert_equal(trk[unsafe_offset=0], trk[unsafe_offset=1])
    assert_equal(trk[unsafe_offset=2], trk[unsafe_offset=3])
    print("PASS THIRD-PERSON CONTROLLER AND SANCTUM SYSTEMS | allocs", trk[unsafe_offset=0])
    _trk_end(trk)
