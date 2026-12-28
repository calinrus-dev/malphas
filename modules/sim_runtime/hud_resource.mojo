"""HUD quads that a project system draws and the host puts over the frame, and the input of its buttons. An ECS resource."""

from std.sys import size_of
from ecs import World
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_register_resource
from ecs.world_memory import free_pages
from hud import HudButton, HudFocus, HudInput, HudQuad, HudRect
from input import INPUT_KEY_TAB, InputActionMap
from scene.gpu_slots import scene_resource
from scene.scene_state import scene_state_get
from .gameplay import HUD_ACTION_ACCEPT, HUD_ACTION_NEXT, HUD_ACTION_PRESS, HUD_ACTION_PREVIOUS, HUD_AXIS_STICK

comptime RESOURCE_HUD_HASH: UInt64 = 0x4D4C504848554442  # "MLPHHUDB"
comptime HUD_OVERLAY_QUADS: Int = 512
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

    # X11 repeats a held key as a release and a press.
    var fresh = keys.action_edge_pressed_mask & ~last.keys_held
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
    )


def sim_hud(ref world: World) -> Optional[Pointer[HudOverlay, origin_of(world)]]:
    """The HUD to draw into during a project tick. None before the first one, or without memory for its quads."""
    return scene_resource[HudOverlay](world, RESOURCE_HUD_HASH)
