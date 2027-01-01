"""Binary format constants, data models, and hashing primitives for the Malphas offline baker."""

from __future__ import annotations

from dataclasses import dataclass, field

# Binary magic constants (little-endian 8-byte tags)
MPAK_MAGIC = 0x313030304B41504D   # "MPAK0001"
MPAK_VERSION = 1
MPAK_HEADER_BYTES = 64
MPAK_TOC_ENTRY_BYTES = 32

MBAK_MAGIC = 0x313030304B41424D   # "MBAK0001"
MMSH_MAGIC = 0x3130303048534D4D   # "MMSH0001"
MMAT_MAGIC = 0x3130303054414D4D   # "MMAT0001"
MTEX_MAGIC = 0x313030305845544D   # "MTEX0001"
MINST_MAGIC = 0x3130303054534E49  # "MINST001"
MSKIN_MAGIC = 0x313030304E494B53  # "MSKIN001"
MANIM_MAGIC = 0x313030304D494E41  # "MANIM001"
MMORP_MAGIC = 0x31303050524F4D4D  # "MMORP001"
ASSET_VERSION = 1

MTEX_FMT_RGBA8_SRGB = 1
MTEX_FMT_RGBA8_UNORM = 2
MTEX_FMT_BC7_SRGB = 3
MTEX_FMT_BC7_UNORM = 4
GL_REPEAT = 10497
KTX2_IDENTIFIER = b"\xABKTX 20\xBB\r\n\x1A\n"
VK_FORMAT_RGBA8_UNORM = 37
VK_FORMAT_RGBA8_SRGB = 43
VK_FORMAT_BC7_UNORM_BLOCK = 145
VK_FORMAT_BC7_SRGB_BLOCK = 146
VK_FORMAT_ASTC_4X4_SRGB_BLOCK = 158

MPAK_KIND_MMESH = 1
MPAK_KIND_MMAT = 2
MPAK_KIND_MANIFEST = 3
MPAK_KIND_MTEX = 4
MPAK_KIND_MINST = 5
MPAK_KIND_MAT_FLAGS = 6
MPAK_KIND_MSKIN = 7
MPAK_KIND_MANIM = 8
MPAK_KIND_MMORP = 9
MPAK_KIND_LIGHTS = 10

MAT_FLAG_ALPHA_MASK = 4
MAT_FLAG_DOUBLE_SIDED = 8
MAT_FLAG_ALPHA_BLEND = 16
MAT_FLAG_TRANSMISSION = 64

GLB_MAGIC = 0x46546C67            # "glTF"
GLB_VERSION = 2
GLB_CHUNK_JSON = 0x4E4F534A       # "JSON"
GLB_CHUNK_BIN = 0x004E4942        # "BIN\0"

MAX_MESH_ASSETS = 2048
MAX_MESH_VERTICES = 1 << 20  # malphas_mmesh_parse in pal/vk_mesh.c
MAX_MESH_INDICES = 1 << 22
MAX_MESHLETS = 1 << 17
MAX_INSTANCES = 1 << 16
MAX_CLIPS = 16  # MALPHAS_SKIN_MAX_CLIPS in pal/vk_skin.h
MAX_CLIP_CHANNELS = 2048  # Clip loader in pal/vk_skin.c
MAX_CLIP_KEYS = 1 << 18
MAX_ANIMATED_MESHES = 16  # MALPHAS_SKIN_MAX_SLOTS in pal/malphas_abi.h
MAX_SKIN_JOINTS = 256  # MALPHAS_SKIN_MAX_BONES in pal/vk_skin.h
MAX_MORPH_TARGETS = 8
MAX_GPU_MATERIALS = 512
MAX_GPU_LIGHTS = 1024
MESHLET_MAX_VERTS = 64
MESHLET_MAX_TRIS = 124

COMPONENT_FORMATS: dict[int, tuple[str, int, float]] = {
    5120: ("b", 1, 127.0),
    5121: ("B", 1, 255.0),
    5122: ("h", 2, 32767.0),
    5123: ("H", 2, 65535.0),
    5125: ("I", 4, 4294967295.0),
    5126: ("f", 4, 1.0),
}
TYPE_COUNTS: dict[str, int] = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT2": 4, "MAT3": 9, "MAT4": 16}


@dataclass
class BakedMaterial:
    albedo: tuple[float, float, float]
    roughness: float
    emissive: tuple[float, float, float]
    metallic: float
    albedo_mtex: bytes | None = field(default=None, repr=False)
    nrm_arm_mtex: bytes | None = field(default=None, repr=False)
    albedo_ktx2: bytes | None = field(default=None, repr=False)
    nrm_arm_ktx2: bytes | None = field(default=None, repr=False)
    alpha_mask: bool = False
    double_sided: bool = False
    alpha_cutoff: float = 0.5
    alpha_blend: bool = False
    base_alpha: float = 1.0
    transmission: float = 0.0
    emission_ktx2: bytes | None = field(default=None, repr=False)
    emission_passthrough: bool = False


@dataclass
class BakedInstance:
    world_3x4: tuple[float, ...]  # 12 floats (row-major 3x4)
    mesh_id: int
    material_id: int
    flags: int = 1


@dataclass
class BakedMesh:
    name: str
    positions: list[tuple[float, float, float]]
    normals: list[tuple[float, float, float]]
    uvs: list[tuple[float, float]]
    tangents: list[tuple[float, float, float]]
    indices: list[int]
    material_index: int  # 1-based material ID (matches ECS convention)
    skin_blob: bytes | None = field(default=None, repr=False)
    morph_blob: bytes | None = field(default=None, repr=False)
    swept: list[tuple[float, float, float]] = field(default_factory=list, repr=False)  # Corners of what clips move it through


def fnv1a_64(data: bytes) -> int:
    h = 0xCBF29CE484222325
    for b in data:
        h ^= b
        h = (h * 0x00000100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def align_up(val: int, align: int) -> int:
    return (val + (align - 1)) & ~(align - 1)



# MMSH flags are opt-in. The showcase owns its lighting conventions.
MESH_SPHERE_PROXY = 4
MESH_SKYLIGHT = 8
SHOWCASE_MESH_FLAGS = {
    "01_armillary_gyro": MESH_SPHERE_PROXY, "uv_sphere_hi": MESH_SPHERE_PROXY,
    "05_skylight_cove": MESH_SKYLIGHT, "emissive_canopy": MESH_SKYLIGHT,
}

