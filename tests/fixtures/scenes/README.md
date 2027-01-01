# Released scene files

Each file was written by the scene writer of its release tag, compiled with Mojo 1.3.0 from the sources of that tag. No later build writes such a file, so do not regenerate them. `tests/test_workbench_scene_fields.mojo` opens them, and `tests/test_scene_compat.py` counts their objects and checks their hashes against the table of `modules/sim_runtime/scene_ids.mojo`.

| File | SHA-256 | Tag and release archive |
| --- | --- | --- |
| `v0.1.0.mscene` | `a9e88c968c40c177fa8477796bdc00a3c469b159aa698a5922b59affe839c1aa` | `v0.1.0` (`598efcdd`), `malphas-engine-0.1.0-linux-x86_64.tar.gz` |
| `v0.2.1-keep-scale.mscene` | `064442c22c2ecc96f16f8674dba9c8f112effacd5bf537a6376ee8aa4580f873` | `v0.2.1` (`9de40f86`), `malphas-0.2.1-linux-x86_64.tar.gz` |
| `v0.2.1-deleted-object.mscene` | `766dfbf7211179c4125af2c93514380f915865b611ac4e3a370895aedb5e4369` | `v0.2.1` (`9de40f86`), `malphas-0.2.1-linux-x86_64.tar.gz` |
| `v0.4.0-cues.mscene` | `7b6776204624e18ecdce1f252e36288778b17de7656edefabfceb26391bf212b` | `v0.4.0` (`1f12d53c`), `malphas-0.4.0-linux-x86_64.tar.gz` |

`v0.1.0.mscene` was authored through `ai_execute_tool_json`, which serves `--ai-ipc`, and the component commands of the editor. After the root, slots 2 to 12 hold a cube, sphere, torus, capsule, cylinder, plane, point light, spot light, directional light, camera and group. The cube has the role `spin` and the sphere has `move`. The edited fields are `PbrMaterial.roughness` 0.125 and `MaterialCoverage.opacity` 0.75 on the cube, `SceneLight.intensity` 21.5 on the point light, `SceneCamera.fov_deg` 72.5 on the camera, and `SceneEnvironment.exposure_ev100` 1.75 and `SceneAnimator.speed` 0.5 on the group. Its payload has no schema section.

`v0.2.1-keep-scale.mscene` holds a cube scaled by 2 and rolled 90 degrees, with a child cube. One session saved it, and a second one opened it and saved it again. The second session had not registered `KeepScale`, so bit 8 of both archetypes is set and the file has no schema entry for it.

`v0.2.1-deleted-object.mscene` holds a cube with a collider. A second cube with a collider was rolled 90 degrees and deleted before the save, so its archetype stays in the snapshot without objects, and the schema entries do not list `LocalRotation` (id 73) and `WorldBasis` (id 74).
