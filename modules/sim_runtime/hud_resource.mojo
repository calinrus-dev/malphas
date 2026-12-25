"""HUD quads that a project system draws and the host puts over the frame, as an ECS resource."""

from std.sys import size_of
from ecs.world import EcsWorld, ecs_register_resource
from hud import HudQuad
from scene.gpu_slots import scene_resource

comptime RESOURCE_HUD_HASH: UInt64 = 0x4D4C504848554451  # "MLPHHUDQ"
comptime HUD_OVERLAY_QUADS: Int = 96  # 3 KiB of the 16 KiB that all resources share.


struct HudOverlay(Movable):
    """Framebuffer size in pixels, and the first `count` quads to draw. They stay on screen until the next tick."""

    var width: Float32
    var height: Float32
    var count: Int
    var quads: Array[HudQuad, HUD_OVERLAY_QUADS]

    def __init__(out self):
        self.width = 0.0
        self.height = 0.0
        self.count = 0
        self.quads = Array[HudQuad, HUD_OVERLAY_QUADS](fill=HudQuad.EMPTY)


def sim_bind_hud_resource(mut ecs: EcsWorld, width: UInt32, height: UInt32):
    """Publishes the overlay and its size. The host binds it before each project tick, as `sim_bind_physics_resource`."""
    if not sim_hud(ecs):
        _ = ecs_register_resource(ecs, RESOURCE_HUD_HASH, size_of[HudOverlay]())
        sim_hud(ecs).value()[] = HudOverlay()
    ref overlay = sim_hud(ecs).value()[]
    overlay.width = Float32(width)
    overlay.height = Float32(height)


def sim_hud(ref world: EcsWorld) -> Optional[Pointer[HudOverlay, origin_of(world)]]:
    """The overlay to draw into during a project tick. None in a host that shows no project HUD, such as Workbench."""
    return scene_resource[HudOverlay](world, RESOURCE_HUD_HASH)
