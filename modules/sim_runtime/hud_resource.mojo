"""HUD quads that a project system draws and the host puts over the frame. An ECS resource points to them."""

from std.memory import OpaquePointer
from std.sys import size_of
from ecs import World
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import EcsWorld, ecs_register_resource
from hud import HudQuad
from scene.gpu_slots import scene_resource

comptime RESOURCE_HUD_HASH: UInt64 = 0x4D4C504848554451  # "MLPHHUDQ"
comptime HUD_OVERLAY_QUADS: Int = 512
comptime _BUFFER_BYTES: UInt64 = 16384


struct HudBuffer(TrivialRegisterPassable):
    """Pages of a host that hold the quads. All resources of a world share 16 KiB, too few for them."""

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
        if self.address != 0:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(self.address)), _BUFFER_BYTES)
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

    def storage(mut self) -> Span[HudQuad, origin_of(self)]:
        """Room for `HUD_OVERLAY_QUADS` quads."""
        var quads = Pointer[HudQuad, origin_of(self)](unsafe_from_address=Int(self.address))
        return Span(unsafe_ptr=quads, length=HUD_OVERLAY_QUADS)

    def view(self) -> Span[HudQuad, origin_of(self)]:
        var quads = Pointer[HudQuad, origin_of(self)](unsafe_from_address=Int(self.address))
        return Span(unsafe_ptr=quads, length=min(max(self.count, 0), HUD_OVERLAY_QUADS))


def sim_bind_hud_resource(mut ecs: EcsWorld, buffer: HudBuffer, width: UInt32, height: UInt32):
    """Publishes an empty HUD of that size. The host binds it before each project tick, as `sim_bind_physics_resource`."""
    if buffer.address == 0:
        return
    if not sim_hud(ecs):
        _ = ecs_register_resource(ecs, RESOURCE_HUD_HASH, size_of[HudOverlay]())
    sim_hud(ecs).value()[] = HudOverlay(Float32(width), Float32(height), 0, buffer.address)


def sim_hud(ref world: EcsWorld) -> Optional[Pointer[HudOverlay, origin_of(world)]]:
    """The HUD to draw into during a project tick. None before the first one, or without memory for its quads."""
    return scene_resource[HudOverlay](world, RESOURCE_HUD_HASH)


def sim_hud(ref world: World) -> Optional[Pointer[HudOverlay, origin_of(world)]]:
    var p = scene_resource[HudOverlay](world._raw, RESOURCE_HUD_HASH)
    if not p:
        return None
    return p.value().unsafe_origin_cast[origin_of(world)]()
