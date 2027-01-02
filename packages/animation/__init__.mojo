"""Standalone Malphas Skeletal & Procedural Animation Package (`malphas_animation`, depends only on `math`).

Quick-start (zero FFI, backed by a plain `List[UInt8]`):
    from animation import (
        SkeletonAsset, AnimClipAsset, PoseBuffer, AnimStateMachine,
        skeleton_required_bytes, skeleton_init_in_buffer, skeleton_set_bone,
        skeleton_compute_inv_bind_from_bind_pose, anim_solve_two_bone_ik,
    )
"""

from .types import (
    MAX_ANIM_BONES,
    AnimAllocFn,
    AnimFreeFn,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    verify_anim_core_layouts,
)
from .cues import (
    WRAP_CLAMP,
    WRAP_LOOP,
    WRAP_PING_PONG,
    AnimCue,
    AnimCueTrack,
    CueKind,
    CurveWrap,
    collect_cues_in_step,
    verify_cue_layouts,
)
from .skeleton import (
    AnimClipAsset,
    SkeletonAsset,
    anim_clip_destroy,
    anim_clip_init,
    anim_clip_init_in_buffer,
    anim_clip_required_bytes,
    anim_clip_sample_pose,
    anim_clip_set_keyframe,
    anim_compute_skin_palette,
    skeleton_build_branch_mask,
    skeleton_compute_inv_bind_from_bind_pose,
    skeleton_destroy,
    skeleton_init,
    skeleton_init_in_buffer,
    skeleton_required_bytes,
    skeleton_set_bone,
    skeleton_set_inv_bind,
)
from .blend import (
    anim_pose_apply_additive,
    anim_pose_make_additive,
)
from .blend_tree import (
    BLEND_PARAM_LIMIT,
    MAX_BLEND_POSES,
    MAX_BLEND_SAMPLES,
    BlendSpace1D,
    BlendWeights,
    apply_additive_pose,
    blend_poses_weighted,
    make_additive_pose,
)
from .inertia import (
    ANIM_VELOCITY_STEP_S,
    PoseInertializer,
    anim_velocity_sample,
)
from .state_machine import (
    ANIM_TRIGGER_NONE,
    MAX_ANIM_STATES,
    AnimState,
    AnimStateMachine,
)
from .ik import (
    anim_solve_look_at_ik,
    anim_solve_two_bone_ik,
)
from .ragdoll import (
    RagdollBlendConfig,
    RagdollBoneMap,
    blend_ragdoll_poses,
)
