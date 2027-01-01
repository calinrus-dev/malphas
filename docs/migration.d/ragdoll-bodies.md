## `animation`: `BlendWeights.sync_phase`, `RagdollBoneMap.unbind` and `RagdollBoneMap.bind_at_rest` are gone

No product called them. Code that advances a shared phase, or that takes the offset of a bone from a rest pose, now does so itself. To leave a bone to the animation, give it weight 0 in the mask of `blend_ragdoll_poses`.

Before:

```mojo
phase = weights.sync_phase(phase, dt)
_ = bones.bind_at_rest(bone, body, bone_pos, bone_rot, body_pos, body_rot)
bones.unbind(bone)
```

After:

```mojo
phase += dt / weights.duration_s
phase -= floor(phase)
var inv = body_rot.normalized().conjugate()
_ = bones.bind(bone, body, inv.rotate_vec3(bone_pos - body_pos), inv.mul(bone_rot))
mask.set_weight(bone, 0.0)
```
