"""HUD quads that a project system draws and the host puts over the frame, and the input of its buttons. An ECS resource."""

from std.sys import size_of
from ecs import World
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_register_resource
from ecs.world_memory import free_pages
from hud import HudButton, HudFocus, HudInput, HudQuad, HudRect, project_world_marker
from input import INPUT_KEY_TAB, InputActionMap
from math import Mat4f, Vec3f, Vec4f
from renderer.planner import CameraDataGPU, SceneView, rhi_shown_camera
from renderer.pose_blend import PoseBlend
from scene.gpu_slots import scene_resource
from scene.scene_state import scene_state_get
from .gameplay import HUD_ACTION_ACCEPT, HUD_ACTION_NEXT, HUD_ACTION_PRESS, HUD_ACTION_PREVIOUS, HUD_AXIS_STICK

comptime RESOURCE_HUD_HASH: UInt64 = 0x4D4C504848554442  # "MLPHHUDB"
comptime HUD_OVERLAY_QUADS: Int = 512
comptime HUD_OVERLAY_ANCHORS: Int = 64
comptime _BUFFER_BYTES: UInt64 = 16384


struct HudBuffer(TrivialRegisterPassable):
    """Pages of a host that hold the quads, for every world that it runs."""

    var address: UInt64

    def __init__(out self):
        self.address = 0

    def reserve(mut self, alloc_fn: AllocPagesFn):
        """Allocates once. Without memory the project gets no HUD."""
        comptime assert HUD_OVERLAY_QUADS * size_of[HudQuad]() == Int(_BUFFER_BYTES)
        if self.address == 0:
            var pages = alloc_fn(_BUFFER_BYTES, 64)
            self.address = UInt64(Int(pages.value())) if pages else 0

    def release(mut self, free_fn: FreePagesFn):
        free_pages(free_fn, self.address, _BUFFER_BYTES)
        self.address = 0


@fieldwise_init
struct HudWorldAnchor(TrivialRegisterPassable):
    """A point of the world and the quads that stay on it between two ticks."""

    var point: Vec3f
    var first: UInt32
    var count: UInt32


@fieldwise_init
struct HudOverlay(Copyable, Movable):
    """Size of the drawing area in framebuffer pixels, and the first `count` quads to draw.

    They stay on screen until the next tick, also while the game is paused.
    """

    var width: Float32
    var height: Float32
    var count: Int
    var address: UInt64
    var input: HudInput
    var focus: HudFocus
    var keys_held: UInt32  # `action_down_mask` of this tick, for the next one
    var stick: Int  # Side to which the stick was pushed
    var anchors: Array[HudWorldAnchor, HUD_OVERLAY_ANCHORS]
    var anchor_count: Int

    def anchor(mut self, point: Vec3f, first: Int, count: Int):
        """Keeps `count` quads from `first` on over a world point while the camera moves between two ticks. Draw them where
        `sim_view_projection` puts the point. Beyond `HUD_OVERLAY_ANCHORS`, quads stay where the tick drew them."""
        if self.anchor_count < HUD_OVERLAY_ANCHORS:
            self.anchors[self.anchor_count] = HudWorldAnchor(point, UInt32(first), UInt32(count))
            self.anchor_count += 1

    def choose(mut self, buttons: Span[HudButton, _]) -> UInt32:
        """The button that the player chose in this tick, or 0. Call it once per tick with the whole list, before drawing.

        The focus starts again after a tick without a call.
        """
        return self.focus.update(self.input, buttons)

    def _quads(ref self) -> Pointer[HudQuad, origin_of(self)]:
        return Pointer[HudQuad, origin_of(self)](unsafe_from_address=Int(self.address))

    def storage(mut self) -> Span[HudQuad, origin_of(self)]:
        """Room for `HUD_OVERLAY_QUADS` quads."""
        return Span(unsafe_ptr=self._quads(), length=HUD_OVERLAY_QUADS)

    def view(self) -> Span[HudQuad, origin_of(self)]:
        return Span(unsafe_ptr=self._quads(), length=min(max(self.count, 0), HUD_OVERLAY_QUADS))


def sim_bind_hud_resource(
    mut ecs: World, buffer: HudBuffer, width: UInt32, height: UInt32, x: UInt32, y: UInt32, pointer: Bool,
    keys: InputActionMap,
):
    """Publishes an empty HUD of that size with the input of the tick. The host binds it before each project tick, as
    `sim_bind_physics_resource`. (x, y) is its corner in the window, and `pointer` says that no panel of the host has it."""
    if buffer.address == 0:
        return
    if not sim_hud(ecs) and ecs_register_resource(ecs.raw_mut(), RESOURCE_HUD_HASH, size_of[HudOverlay]()) < 0:
        return
    var last = sim_hud(ecs).value()[].copy()  # Zeros before the first tick
    var focus = last.focus if last.focus.live else HudFocus.NONE
    focus.live = False

    var fresh = keys.action_edge_pressed_mask
    var step = Int((fresh >> UInt32(HUD_ACTION_NEXT)) & 1) - Int((fresh >> UInt32(HUD_ACTION_PREVIOUS)) & 1)
    if keys.is_key_down(INPUT_KEY_TAB) and (last.keys_held >> UInt32(HUD_ACTION_NEXT)) & 3 != 0:
        step = 0  # Shift went up or down while Tab was held.
    var push = keys.axis(HUD_AXIS_STICK)
    var side = 0 if push == 0.0 else last.stick  # 0 is the dead zone
    if abs(push) > 0.6:
        side = 1 if push > 0.0 else -1
    if side != 0 and side != last.stick:
        step = side

    var at_x = keys.mouse_x - Float32(x)
    var at_y = keys.mouse_y - Float32(y)
    var over = pointer and keys.pointer_valid != 0 and scene_state_get(ecs).capture_pointer == 0
    over = over and HudRect(0.0, 0.0, Float32(width), Float32(height)).contains(at_x, at_y)
    var input = HudInput(
        at_x, at_y, over, keys.mouse_dx != 0.0 or keys.mouse_dy != 0.0, keys.action_just_pressed(HUD_ACTION_PRESS),
        keys.action_just_released(HUD_ACTION_PRESS), keys.action_down(HUD_ACTION_PRESS), step,
        (fresh >> UInt32(HUD_ACTION_ACCEPT)) & 1 != 0,
    )
    sim_hud(ecs).value()[] = HudOverlay(
        Float32(width), Float32(height), 0, buffer.address, input, focus, keys.action_down_mask, side,
        Array[HudWorldAnchor, HUD_OVERLAY_ANCHORS](fill=HudWorldAnchor(Vec3f(0.0, 0.0, 0.0), 0, 0)), 0,
    )


def sim_hud(ref world: World) -> Optional[Pointer[HudOverlay, origin_of(world)]]:
    """The HUD to draw into during a project tick. None before the first one, or without memory for its quads."""
    return scene_resource[HudOverlay](world, RESOURCE_HUD_HASH)


def camera_clip_matrix(c: CameraDataGPU) -> Mat4f:
    """The matrix of a camera as `project_world_marker` takes it."""
    return Mat4f(
        Vec4f(c.m0, c.m1, c.m2, c.m3), Vec4f(c.m4, c.m5, c.m6, c.m7),
        Vec4f(c.m8, c.m9, c.m10, c.m11), Vec4f(c.m12, c.m13, c.m14, c.m15),
    )


struct HudFrame(Movable):
    """A copy of the HUD for a frame at `alpha` of the last tick. The anchored quads move as far as their point does from the
    camera of the tick to the one that draws the frame."""

    var quads: Array[HudQuad, HUD_OVERLAY_QUADS]
    var shown: Int

    def __init__(out self, world: World, overlay: HudOverlay, view: SceneView, blend: PoseBlend, alpha: Float32):
        self.quads = Array[HudQuad, HUD_OVERLAY_QUADS](uninitialized=True)
        self.shown = len(overlay.view())
        for i in range(self.shown): self.quads[i] = overlay.view()[i]
        var area = HudRect(0.0, 0.0, overlay.width, overlay.height)
        var aspect = overlay.width / max(overlay.height, Float32(1.0))
        var tick_view = camera_clip_matrix(rhi_shown_camera(world, aspect, view, blend, 1.0))
        var frame_view = camera_clip_matrix(rhi_shown_camera(world, aspect, view, blend, alpha))
        for i in range(min(max(overlay.anchor_count, 0), HUD_OVERLAY_ANCHORS)):
            var anchor = overlay.anchors[i]
            var drawn = project_world_marker(tick_view, anchor.point, area)
            var now = project_world_marker(frame_view, anchor.point, area)
            if not drawn.on_screen or now.depth <= 0.0: continue  # An arrow at the edge has no place to follow.
            for q in range(Int(anchor.first), min(Int(anchor.first) + Int(anchor.count), self.shown)):
                self.quads[q].x += now.position.x - drawn.position.x
                self.quads[q].y += now.position.y - drawn.position.y

    def view(ref self) -> Span[HudQuad, origin_of(self.quads)]:
        return Span(self.quads)[:self.shown]
