"""Bone tiles and additive poses."""

from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import QuatTile, quat_mul_tile, quat_nlerp_tile, quat_normalize_tile
from .types import MAX_ANIM_BONES, BoneTransform, PoseBuffer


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
