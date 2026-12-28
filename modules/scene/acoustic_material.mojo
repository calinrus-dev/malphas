"""Per-entity acoustic impact material component for modal audio synthesis."""

from ecs.planar_meta import PersistedComponent

comptime ACOUSTIC_MAT_METAL: UInt32 = 0
comptime ACOUSTIC_MAT_STONE: UInt32 = 1
comptime ACOUSTIC_MAT_WOOD: UInt32 = 2
comptime ACOUSTIC_MAT_GLASS: UInt32 = 3


@fieldwise_init
struct AcousticMaterial(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """16-byte Planar SoA component selecting the modal impact bank, gain, and pitch for an entity."""
    comptime COMPONENT_NAME: StaticString = "malphas.AcousticMaterial"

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
