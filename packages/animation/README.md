# `malphas_animation` (`packages/animation`)

Standalone freestanding Mojo 1.3.0 skeletal and procedural animation library (depends only on `math`). Backed by caller-owned byte buffers with zero FFI or heap requirements.

## Quick Start

```mojo
from animation import (
    AnimClipAsset,
    AnimStateMachine,
    PoseBuffer,
    SkeletonAsset,
    anim_solve_two_bone_ik,
    skeleton_compute_inv_bind_from_bind_pose,
    skeleton_init_in_buffer,
    skeleton_required_bytes,
    skeleton_set_bone,
)
```

## Main Exports

- Skeletons and sampling (`skeleton.mojo`, `types.mojo`, `curves.mojo`): `SkeletonAsset`, `AnimClipAsset`, `PoseBuffer`, `BoneTransform`, `BoneMask`, `RootMotionDelta`, `MAX_ANIM_BONES` (`256`), `anim_clip_sample_pose`, `anim_compute_skin_palette`, `eval_scalar_curve`, `eval_transform_curve`.
- Blending and state machines (`blend.mojo`, `blend_tree.mojo`, `inertia.mojo`, `state_machine.mojo`): `BlendSpace1D`, `BlendSpace2D`, `BlendWeights`, `PoseInertializer`, `AnimState`, `AnimTransition`, `AnimStateMachine`, `anim_pose_blend`, `anim_pose_blend_masked`, `apply_additive_pose`, `extract_root_motion_delta`.
- Cues, IK and ragdoll (`cues.mojo`, `ik.mojo`, `ragdoll.mojo`): `AnimCue`, `AnimCueTrack`, `CueKind`, `collect_cues_in_step`, `anim_solve_two_bone_ik`, `anim_solve_look_at_ik`, `RagdollBoneMap`, `RagdollBlendConfig`, `blend_ragdoll_poses`.

## Test and Build

```bash
pixi run test-standalone
pixi run test-skin-runtime
```

## Limits

- Supports up to `MAX_ANIM_BONES` (`256`) joints per skeleton.
- `RootMotionDelta` is reported in the root frame at the start of the step; transitions with both a trigger and an exit time require both before advancing.
- `blend_ragdoll_poses` turns body transforms into a pose. The caller simulates the bodies.
- `AnimCueTrack` sorts cues in memory of the caller. Workbench stores them in the scene as `AnimCues`, up to 32 for each object. `AnimCue.clip` is 0 for every clip and `n + 1` for clip `n`. The track ignores it, and the caller picks the cues of the clip that plays.
