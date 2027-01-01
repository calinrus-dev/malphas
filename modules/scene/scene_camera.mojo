"""The `SceneCamera` that draws Play and the Player, and the orbit that can stand in for it."""

from std.math import atan2, sqrt
from ecs import World
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.planar_meta import PlanarSchema
from ecs.query import sincos_tile
from ecs.slab import COMP_DISABLED, COMP_PREFAB, slab_col_entity_ids, slab_header
from ecs.world import ecs_frame, ecs_get_planar_fast
from ecs.world_storage import ecs_find_component_by_hash
from math.vec import TileF32, Vec3f
from math.xform import Quat
from scene.scene_components import SceneCamera
from scene.scene_state import SceneState, scene_state_get, scene_state_set

comptime CAMERA_FLAG_ACTIVE: UInt32 = 1
comptime MIN_ORBIT_DISTANCE: Float32 = 0.2  # As in `build_orbit_camera_gpu`
comptime ORBIT_ENTITY: UInt64 = UInt64.max  # No entity has this handle, and 0 stands for no camera


struct CameraView(TrivialRegisterPassable):
    """A camera with the position and the rotation that its entity gives it.

    `yaw` and `pitch` of the component are orbit angles: at a positive pitch the camera looks down.
    """

    var lens: SceneCamera
    var eye: Vec3f
    var turn: Quat
    var entity: UInt64  # Of the camera, or `ORBIT_ENTITY`

    def __init__(out self, lens: SceneCamera, eye: Vec3f, turn: Quat, entity: UInt64 = ORBIT_ENTITY):
        self.lens = lens
        self.eye = eye
        self.turn = turn
        self.entity = entity

    @staticmethod
    def on_orbit(lens: SceneCamera, st: SceneState) -> Self:
        """The lens where the orbit is."""
        var view = Self(lens, Vec3f(st.cam_target_x, st.cam_target_y, st.cam_target_z), Quat.identity())
        view.lens.yaw = st.cam_yaw
        view.lens.pitch = st.cam_pitch
        var _, back = view.axes()
        view.eye = view.eye + back * max(st.cam_dist, MIN_ORBIT_DISTANCE)
        return view

    def axes(self) -> Tuple[Vec3f, Vec3f]:
        """Unit vectors to the right of the view, and from what it looks at back to the eye."""
        var s, c = sincos_tile(TileF32(self.lens.yaw, self.lens.pitch, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
        return (
            self.turn.rotate_vec3(Vec3f(c[0], 0.0, -s[0])),
            self.turn.rotate_vec3(Vec3f(s[0] * c[1], s[1], c[0] * c[1])),
        )


def scene_active_camera(world: World) -> Optional[CameraView]:
    """The first enabled `SceneCamera` in entity order."""
    ref raw = world.raw()
    var cid = ecs_find_component_by_hash(raw, PlanarSchema[SceneCamera].SCHEMA_HASH)
    if cid < 0:
        return None
    var first = INVALID_ENTITY
    var lens = SceneCamera.perspective()
    for a in range(world.archetype_count()):
        var arch = raw.archetypes().unsafe_offset(a)
        var mask = arch[].mask256()
        if not mask.has(cid) or (mask.w0 & (COMP_DISABLED | COMP_PREFAB)) != 0:
            continue
        var slab = arch[].head_slab_ptr
        while slab != 0:
            var hdr = slab_header(slab)
            for row in range(Int(hdr[].entity_count)):
                var eid = slab_col_entity_ids(slab)[unsafe_offset=row]
                if first != INVALID_ENTITY and entity_index(eid) > entity_index(first):
                    continue
                var camera = ecs_get_planar_fast[SceneCamera](raw, eid, cid).value()
                if (camera.flags & CAMERA_FLAG_ACTIVE) != 0:
                    first = eid
                    lens = camera
            slab = hdr[].next_slab_ptr
    if first == INVALID_ENTITY:
        return None
    var stands = ecs_frame(raw, first)
    return CameraView(lens, stands.at, stands.turn, first)


def scene_game_view(world: World) -> Optional[CameraView]:
    """The active camera, or the orbit once the project leads with it. None while only the user moves the orbit."""
    var st = scene_state_get(world)
    var found = scene_active_camera(world)
    if st.orbit_leads == 0: return found
    return CameraView.on_orbit(found.value().lens if found else SceneCamera.perspective(45.0), st)


def scene_follow_camera(mut world: World):
    """Puts the orbit where the active camera is, unless the project leads with it.

    The audio listener and `scene_state_get` read the orbit, and a paused view starts from it. It has no roll.
    """
    var st = scene_state_get(world)
    if st.orbit_leads != 0:
        return
    var found = scene_active_camera(world)
    if not found:
        return
    var view = found.value()
    var right, back = view.axes()
    var flat = sqrt(back.x * back.x + back.z * back.z)
    # Straight down or up, only the right side still tells the heading.
    st.cam_yaw = atan2(back.x, back.z) if flat > 1e-3 else atan2(-right.z, right.x)
    st.cam_pitch = atan2(back.y, flat)
    st.cam_dist = max(view.lens.dist, MIN_ORBIT_DISTANCE)
    var target = view.eye - back * st.cam_dist
    st.cam_target_x = target.x
    st.cam_target_y = target.y
    st.cam_target_z = target.z
    scene_state_set(world, st)
