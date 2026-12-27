comptime ASSET_KIND_NONE: UInt8 = 0; comptime ASSET_KIND_MESH: UInt8 = 1; comptime ASSET_KIND_TEXTURE: UInt8 = 2
comptime ASSET_KIND_MATERIAL: UInt8 = 3; comptime ASSET_KIND_SHADER: UInt8 = 4; comptime ASSET_KIND_SCENE: UInt8 = 5
comptime ASSET_KIND_FONT: UInt8 = 6; comptime ASSET_KIND_AUDIO: UInt8 = 7; comptime ASSET_KIND_RAW: UInt8 = 8


enum AssetKind(TrivialRegisterPassable, Equatable):
    """Typed Mojo 1.3 asset kind enum mirroring `ASSET_KIND_*` UInt8 codes."""

    case none
    case mesh
    case texture
    case material
    case shader
    case scene
    case font
    case audio
    case raw

    @always_inline
    def to_u8(self) -> UInt8:
        match self:
            case AssetKind.none: return ASSET_KIND_NONE
            case AssetKind.mesh: return ASSET_KIND_MESH
            case AssetKind.texture: return ASSET_KIND_TEXTURE
            case AssetKind.material: return ASSET_KIND_MATERIAL
            case AssetKind.shader: return ASSET_KIND_SHADER
            case AssetKind.scene: return ASSET_KIND_SCENE
            case AssetKind.font: return ASSET_KIND_FONT
            case AssetKind.audio: return ASSET_KIND_AUDIO
            case AssetKind.raw: return ASSET_KIND_RAW

    @staticmethod
    @always_inline
    def from_u8(v: UInt8) -> Self:
        match v:
            case 1: return AssetKind.mesh
            case 2: return AssetKind.texture
            case 3: return AssetKind.material
            case 4: return AssetKind.shader
            case 5: return AssetKind.scene
            case 6: return AssetKind.font
            case 7: return AssetKind.audio
            case 8: return AssetKind.raw
            case _: return AssetKind.none


def _hash_mix(h: UInt64) -> UInt64:
    var x = (h ^ (h >> 33)) * 0xFF51AFD7ED558CCD
    return x ^ (x >> 33)
