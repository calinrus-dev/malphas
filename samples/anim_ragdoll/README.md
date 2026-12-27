# Animation Blend Tree and Ragdoll Sample

End-to-end sample connecting `packages/animation` (`BlendSpace1D`, `blend_poses_weighted`, `make_additive_pose`, `apply_additive_pose`, `RagdollBoneMap`, `blend_ragdoll_poses`), `modules/anim_runtime/skin_anim_graph.mojo`, and `packages/physics` (`PhysicsWorld` + `PhysicsJointBank`).

## Run

```bash
pixi run mojo run -O0 -I packages -I modules -I deps/stolas/src -I deps/phoenix/src samples/anim_ragdoll/main.mojo
```
