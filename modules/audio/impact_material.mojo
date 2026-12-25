"""Materials of the four modal impact banks."""

from phx_audio.physics_synth import MAT_GLASS, MAT_METAL, MAT_STONE, MAT_WOOD

comptime AUDIO_MAT_METAL: Int32 = MAT_METAL
comptime AUDIO_MAT_STONE: Int32 = MAT_STONE
comptime AUDIO_MAT_WOOD: Int32 = MAT_WOOD
comptime AUDIO_MAT_GLASS: Int32 = MAT_GLASS


enum ImpactMaterial(TrivialRegisterPassable, Equatable):
    """Modal bank struck by an impact. Codes match `AUDIO_MAT_*`."""

    case metal
    case stone
    case wood
    case glass

    @staticmethod
    @always_inline
    def from_i32(raw: Int32) -> Self:
        """Unknown codes sound like stone."""
        match raw:
            case 0: return ImpactMaterial.metal
            case 2: return ImpactMaterial.wood
            case 3: return ImpactMaterial.glass
            case _: return ImpactMaterial.stone

    @always_inline
    def to_i32(self) -> Int32:
        match self:
            case ImpactMaterial.metal: return AUDIO_MAT_METAL
            case ImpactMaterial.stone: return AUDIO_MAT_STONE
            case ImpactMaterial.wood: return AUDIO_MAT_WOOD
            case ImpactMaterial.glass: return AUDIO_MAT_GLASS

    @always_inline
    def hit_position(self) -> Float64:
        """Strike point along the resonator, as a fraction of its length."""
        match self:
            case ImpactMaterial.metal: return 0.31
            case ImpactMaterial.stone: return 0.41
            case ImpactMaterial.wood: return 0.27
            case ImpactMaterial.glass: return 0.37
