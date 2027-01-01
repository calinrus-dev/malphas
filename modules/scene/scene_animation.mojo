"""Timeline cues, blend space, ragdoll bones and morph weights of the object whose `SceneAnimator` drives a skin."""

from std.utils import StaticTuple
from ecs.planar_meta import PersistedComponent, UiReadOnlyTag
from math import TileF32

comptime SCENE_CUE_CAPACITY: Int = 32


@__annotation(UiReadOnlyTag(1))
struct AnimCues(Copyable, Movable, PersistedComponent):
    """The fields of `AnimCue`, one array for each, so that a new one loads as zeros from an older scene. A file can hold
    any values: `skin_cue_track` reads the valid ones."""
    comptime COMPONENT_NAME: StaticString = "malphas.AnimCues"
    var count: UInt32
    var pad0: UInt32
    var tag_hash: StaticTuple[UInt64, SCENE_CUE_CAPACITY]
    var time_s: StaticTuple[Float32, SCENE_CUE_CAPACITY]
    var kind: StaticTuple[UInt32, SCENE_CUE_CAPACITY]
    var payload_u32: StaticTuple[UInt32, SCENE_CUE_CAPACITY]
    var payload_f32: StaticTuple[Float32, SCENE_CUE_CAPACITY]
    var clip: StaticTuple[UInt32, SCENE_CUE_CAPACITY]

    def __init__(out self):
        self.count = 0
        self.pad0 = 0
        self.tag_hash = StaticTuple[UInt64, SCENE_CUE_CAPACITY](fill=0)
        self.time_s = StaticTuple[Float32, SCENE_CUE_CAPACITY](fill=0.0)
        self.kind = StaticTuple[UInt32, SCENE_CUE_CAPACITY](fill=0)
        self.payload_u32 = StaticTuple[UInt32, SCENE_CUE_CAPACITY](fill=0)
        self.payload_f32 = StaticTuple[Float32, SCENE_CUE_CAPACITY](fill=0.0)
        self.clip = StaticTuple[UInt32, SCENE_CUE_CAPACITY](fill=0)


def cue_tag(name: StringSpan) -> UInt64:
    """FNV-1a 64 of a name, the `tag_hash` of its cues."""
    var hash: UInt64 = 0xCBF29CE484222325
    var bytes = name.as_bytes()
    for i in range(len(bytes)): hash = (hash ^ UInt64(bytes[i])) * 0x00000100000001B3
    return hash


@fieldwise_init
struct AnimBlend(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """Up to four clips by one parameter, such as speed, that play in place of `clip0`. Each `at` is the parameter at which its
    clip plays alone, in ascending order. A sample out of order or without a clip is ignored."""
    comptime COMPONENT_NAME: StaticString = "malphas.AnimBlend"
    var param: Float32
    var at0: Float32
    var at1: Float32
    var at2: Float32
    var at3: Float32
    var clip0: UInt32
    var clip1: UInt32
    var clip2: UInt32
    var clip3: UInt32


@fieldwise_init
struct RagdollBone(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """Lets the body of this object drive a bone of the nearest object with a `SceneAnimator`, from itself up."""
    comptime COMPONENT_NAME: StaticString = "malphas.RagdollBone"
    var bone: UInt32
    var x: Float32  # Place of the bone in the body, in meters
    var y: Float32
    var z: Float32
    var turn_x: Float32  # Rotation of the bone in the body. All zeros is none
    var turn_y: Float32
    var turn_z: Float32
    var turn_w: Float32
    var weight: Float32  # From 0, the clip, to 1, the body


@fieldwise_init
struct MorphWeights(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """How far each blend shape of the skin goes, in place of the clip. Without it the clip that plays sets the weights, and
    those without a channel stay as in the asset pack."""
    comptime COMPONENT_NAME: StaticString = "malphas.MorphWeights"
    var w0: Float32
    var w1: Float32
    var w2: Float32
    var w3: Float32
    var w4: Float32
    var w5: Float32
    var w6: Float32
    var w7: Float32

    @staticmethod
    def of(w: TileF32) -> Self:
        return Self(w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7])

    def lanes(self) -> TileF32:
        """The weights in the range of the renderer, from -2 to 2, and 0 for a NaN."""
        var w = TileF32(self.w0, self.w1, self.w2, self.w3, self.w4, self.w5, self.w6, self.w7)
        return w.eq(w).select(w, TileF32(0.0)).clamp(-2.0, 2.0)
