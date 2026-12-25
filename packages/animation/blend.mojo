"""Pose blending: two-pose mix, masked partial-body layers, additive poses, and root motion."""

from std.math import floor
from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import QuatTile, quat_mul_tile, quat_nlerp_tile, quat_normalize_tile
from .skeleton import AnimClipAsset, anim_clip_sample_bone
from .types import (
    MAX_ANIM_BONES,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    RootMotionDelta,
)


@always_inline
def _transpose_4x4_pairs(
    r0: TileF32, r1: TileF32, r2: TileF32, r3: TileF32
) -> Tuple[TileF32, TileF32, TileF32, TileF32]:
    """Transpose the 4x4 block in the low lanes and the one in the high lanes. It is its own inverse."""
    var ab_lo = r0.shuffle[0, 8, 1, 9, 4, 12, 5, 13](r1)
    var ab_hi = r0.shuffle[2, 10, 3, 11, 6, 14, 7, 15](r1)
    var cd_lo = r2.shuffle[0, 8, 1, 9, 4, 12, 5, 13](r3)
    var cd_hi = r2.shuffle[2, 10, 3, 11, 6, 14, 7, 15](r3)
    return (
        ab_lo.shuffle[0, 1, 8, 9, 4, 5, 12, 13](cd_lo),
        ab_lo.shuffle[2, 3, 10, 11, 6, 7, 14, 15](cd_lo),
        ab_hi.shuffle[0, 1, 8, 9, 4, 5, 12, 13](cd_hi),
        ab_hi.shuffle[2, 3, 10, 11, 6, 7, 14, 15](cd_hi),
    )


@fieldwise_init
struct BoneTile(TrivialRegisterPassable):
    """Eight bone transforms in SoA form."""
    var pos: Vec3Tile
    var rot: QuatTile
    var scale: Vec3Tile

    @staticmethod
    @always_inline
    def load(pose: PoseBuffer, base: Int, n: Int) -> Self:
        """Bones from `base` on. Lanes at or past bone `n` repeat bone `n - 1`."""
        var p = pose.bones.unsafe_ptr().unsafe_bitcast[Float32]()
        var c = Array[TileF32, 12](uninitialized=True)
        # Floats 0..3, 4..7 and 6..9 of each bone. Lanes l and l + 4 share a row, so no shuffle crosses 128 bits.
        comptime for g in range(3):
            comptime first = min(g * 4, 6)
            var r = Array[TileF32, 4](uninitialized=True)
            comptime for l in range(4):
                r[l] = p.unsafe_load[width=4](min(base + l, n - 1) * 10 + first).join(
                    p.unsafe_load[width=4](min(base + l + 4, n - 1) * 10 + first)
                )
            var t = _transpose_4x4_pairs(r[0], r[1], r[2], r[3])
            comptime for l in range(4):
                c[g * 4 + l] = t[l]
        return Self(Vec3Tile(c[0], c[1], c[2]), QuatTile(c[3], c[4], c[5], c[6]), Vec3Tile(c[7], c[10], c[11]))

    @always_inline
    def store(self, mut pose: PoseBuffer, base: Int, n: Int):
        """Write the lanes below bone `n`."""
        var p = pose.bones.unsafe_ptr().unsafe_bitcast[Float32]()
        var lo = _transpose_4x4_pairs(self.pos.x, self.pos.y, self.pos.z, self.rot.x)
        var hi = _transpose_4x4_pairs(self.rot.y, self.rot.z, self.rot.w, self.scale.x)
        comptime for l in range(TILE_WIDTH):
            if base + l < n:
                var o = (base + l) * 10
                p.unsafe_store(o, lo[l & 3].slice[4, offset=l & 4]())
                p.unsafe_store(o + 4, hi[l & 3].slice[4, offset=l & 4]())
                p[unsafe_offset=o + 8] = self.scale.y[l]
                p[unsafe_offset=o + 9] = self.scale.z[l]

    @always_inline
    def lerp(self, other: Self, t: TileF32) -> Self:
        """`BoneTransform.lerp` per lane, for `t` in [0, 1]."""
        return Self(
            self.pos + (other.pos - self.pos) * t,
            quat_nlerp_tile(self.rot, other.rot, t),
            self.scale + (other.scale - self.scale) * t,
        )


def anim_pose_blend(
    a: PoseBuffer,
    b: PoseBuffer,
    alpha: Float32,
    mut out_pose: PoseBuffer,
):
    """Full-body blend between poses `a` and `b` using shortest-path NLERP."""
    var n = min(min(a.bone_count, b.bone_count), MAX_ANIM_BONES)
    var t = min(max(alpha, Float32(0.0)), Float32(1.0))
    out_pose.bone_count = n
    for i in range(0, n, TILE_WIDTH):
        BoneTile.load(a, i, n).lerp(BoneTile.load(b, i, n), TileF32(t)).store(out_pose, i, n)


def anim_pose_blend_masked(
    base: PoseBuffer,
    overlay: PoseBuffer,
    mask: BoneMask,
    layer_weight: Float32,
    mut out_pose: PoseBuffer,
):
    """Layered partial-body blend modulated by per-bone `BoneMask` weights."""
    var n = min(min(base.bone_count, overlay.bone_count), MAX_ANIM_BONES)
    var lw = min(max(layer_weight, Float32(0.0)), Float32(1.0))
    out_pose.bone_count = n
    var weights = mask.weights.unsafe_ptr()
    for i in range(0, n, TILE_WIDTH):
        var w = weights.unsafe_load[width=TILE_WIDTH](i) * lw
        w = min(max(w, TileF32(0.0)), TileF32(1.0))
        var mixed = w.gt(TileF32(1e-5)) & w.lt(TileF32(0.99999))
        var blended = mixed.reduce_or()
        if blended:
            BoneTile.load(base, i, n).lerp(BoneTile.load(overlay, i, n), w).store(out_pose, i, n)
        # `blended` spares tiles of zeros and ones the lane test.
        for b in range(i, min(i + TILE_WIDTH, n)):
            if not (blended and mixed[b - i]):
                var kept = overlay.bones.unsafe_ptr() if weights[unsafe_offset=b] * lw > 0.5 else base.bones.unsafe_ptr()
                out_pose.bones.unsafe_ptr()[unsafe_offset=b] = kept[unsafe_offset=b]


def anim_pose_make_additive(
    pose: PoseBuffer,
    ref_pose: PoseBuffer,
    mut out_delta: PoseBuffer,
):
    """Computes additive delta pose (`delta = pose - ref_pose`, `q_delta = q_pose * conj(q_ref)`)."""
    var n = min(min(pose.bone_count, ref_pose.bone_count), MAX_ANIM_BONES)
    out_delta.bone_count = n
    for i in range(n):
        var p = pose.bones.unsafe_ptr()[unsafe_offset=i]
        var r = ref_pose.bones.unsafe_ptr()[unsafe_offset=i]
        var dp = p.pos - r.pos
        var dq = p.rot.mul(r.rot.conjugate()).normalized()
        var ds = Vec3f(
            p.scale.x / (r.scale.x if abs(r.scale.x) > Float32(1e-5) else Float32(1.0)),
            p.scale.y / (r.scale.y if abs(r.scale.y) > Float32(1e-5) else Float32(1.0)),
            p.scale.z / (r.scale.z if abs(r.scale.z) > Float32(1e-5) else Float32(1.0)),
        )
        out_delta.bones.unsafe_ptr()[unsafe_offset=i] = BoneTransform(dp, dq, ds)


def anim_pose_apply_additive(
    base: PoseBuffer,
    delta: PoseBuffer,
    weight: Float32,
    mut out_pose: PoseBuffer,
):
    """Applies weighted additive delta pose onto `base` (aim offsets, recoil, breathing)."""
    var n = min(min(base.bone_count, delta.bone_count), MAX_ANIM_BONES)
    var w = min(max(weight, Float32(0.0)), Float32(1.0))
    out_pose.bone_count = n
    var one = TileF32(1.0)
    for i in range(0, n, TILE_WIDTH):
        var b = BoneTile.load(base, i, n)
        var d = BoneTile.load(delta, i, n)
        var add_q = quat_nlerp_tile(QuatTile.identity(), d.rot, w)
        BoneTile(
            b.pos + d.pos * w,
            quat_normalize_tile(quat_mul_tile(add_q, b.rot)),
            Vec3Tile(
                b.scale.x * (one + (d.scale.x - one) * w),
                b.scale.y * (one + (d.scale.y - one) * w),
                b.scale.z * (one + (d.scale.z - one) * w),
            ),
        ).store(out_pose, i, n)


@always_inline
def _rigid_mul(a: BoneTransform, b: BoneTransform) -> BoneTransform:
    return BoneTransform(a.pos + a.rot.rotate_vec3(b.pos), a.rot.mul(b.rot).normalized(), a.scale)


@always_inline
def _rigid_inverse(a: BoneTransform) -> BoneTransform:
    var q = a.rot.conjugate()
    return BoneTransform(-q.rotate_vec3(a.pos), q, a.scale)


def anim_extract_root_motion(
    clip: AnimClipAsset,
    prev_time_s: Float32,
    curr_time_s: Float32,
    root_bone: Int = 0,
) -> RootMotionDelta:
    """
    Rigid motion of `root_bone` from `prev_time_s` to `curr_time_s`, in the root's frame at `prev_time_s`:
    apply it as `pos += rot * delta_pos`, then `rot = rot * delta_rot`. Scale is ignored.

    A looping clip takes unbounded times and repeats its whole cycle motion, turn included, once per seam
    crossed: the delta is `inverse(M(p0)) * C^n * M(p1)` with `C = M(end) * inverse(M(0))`. A backward
    interval gives the inverse motion. With a wrapped clock, pass `phase + n * duration` as `curr_time_s`.
    """
    if clip.base_ptr == 0 or root_bone < 0 or root_bone >= Int(clip.bone_count):
        return RootMotionDelta.zero()
    var keys = clip.copy()
    keys.looping = 0  # Keep the end of the cycle on the last key instead of wrapping it to the first.
    var u0 = prev_time_s * clip.inv_duration
    var u1 = curr_time_s * clip.inv_duration
    var cycles = 0
    if clip.looping != 0:
        var k0 = floor(u0)
        var k1 = floor(u1)
        u0 -= k0
        u1 -= k1
        cycles = Int(k1 - k0)
    var from_m = anim_clip_sample_bone(keys, root_bone, u0 * clip.duration)
    var to_m = anim_clip_sample_bone(keys, root_bone, u1 * clip.duration)
    if cycles != 0:
        var cycle = _rigid_mul(
            anim_clip_sample_bone(keys, root_bone, clip.duration),
            _rigid_inverse(anim_clip_sample_bone(keys, root_bone, Float32(0.0))),
        )
        if cycles < 0:
            cycle = _rigid_inverse(cycle)
        var n = abs(cycles)
        while n > 0:
            if (n & 1) != 0:
                to_m = _rigid_mul(cycle, to_m)
            cycle = _rigid_mul(cycle, cycle)
            n >>= 1
    var delta = _rigid_mul(_rigid_inverse(from_m), to_m)
    return RootMotionDelta(delta.pos, delta.rot, True)
