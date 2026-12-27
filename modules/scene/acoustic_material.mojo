"""Per-entity acoustic impact material component for modal audio synthesis."""

from ecs import World
from ecs.planar_meta import schema_hash_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_register_typed, ecs_set_typed
from ecs.world_storage import ecs_find_component_by_hash

comptime ACOUSTIC_MAT_METAL: UInt32 = 0
comptime ACOUSTIC_MAT_STONE: UInt32 = 1
comptime ACOUSTIC_MAT_WOOD: UInt32 = 2
comptime ACOUSTIC_MAT_GLASS: UInt32 = 3


@fieldwise_init
struct AcousticMaterial(Copyable, Movable, TrivialRegisterPassable):
    """16-byte Planar SoA component selecting the modal impact bank, gain, and pitch for an entity."""

    var material: UInt32   # ACOUSTIC_MAT_* (matches AUDIO_MAT_*)
    var gain: Float32      # Impact velocity multiplier (default 1.0)
    var pitch_scale: Float32  # Modal resonator pitch scale (default 1.0)
    var flags: UInt32

    @staticmethod
    @always_inline
    def metal(gain: Float32 = 1.0, pitch_scale: Float32 = 1.0) -> Self:
        return Self(ACOUSTIC_MAT_METAL, gain, pitch_scale, 0)

    @staticmethod
    @always_inline
    def stone(gain: Float32 = 1.0, pitch_scale: Float32 = 1.0) -> Self:
        return Self(ACOUSTIC_MAT_STONE, gain, pitch_scale, 0)

    @staticmethod
    @always_inline
    def wood(gain: Float32 = 1.0, pitch_scale: Float32 = 1.0) -> Self:
        return Self(ACOUSTIC_MAT_WOOD, gain, pitch_scale, 0)

    @staticmethod
    @always_inline
    def glass(gain: Float32 = 1.0, pitch_scale: Float32 = 1.0) -> Self:
        return Self(ACOUSTIC_MAT_GLASS, gain, pitch_scale, 0)


def ecs_set_acoustic_material(
    mut world: World,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    entity: UInt64,
    mat: AcousticMaterial,
) -> Bool:
    """Idempotently registers `AcousticMaterial` and assigns it to `entity`."""
    var cid = ecs_find_component_by_hash(world.raw(), schema_hash_of[AcousticMaterial]())
    if cid < 0:
        cid = ecs_register_typed[AcousticMaterial](world.raw_mut(), alloc_fn, free_fn)
    if cid < 0:
        return False
    return ecs_set_typed(world.raw_mut(), alloc_fn, free_fn, entity, cid, mat)
