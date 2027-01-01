# From glTF to a checked scene pack

The [offline baker](../scripts/malphas_baker.py) reads a GLB or glTF document and writes an MPAK archive. Use the same small scene to check the tool, the asset and the renderer separately. Keep the source files and a known working pack until all three checks pass.

## Bake the reference asset

Start at the repository root with the [Pixi environment](../README.md#quick-start). These commands write under `build/assets`. Choose different names if you already use these files.

```bash
mkdir -p build/assets
pixi run baker --in assets/malphas_sanctum.glb --out build/assets/example.mpak
pixi run baker --inspect build/assets/example.mpak
pixi run baker --in assets/malphas_sanctum.glb --out build/assets/instanced.mpak --instanced
pixi run baker --inspect build/assets/instanced.mpak
```

Read the `PASS BAKER` and `MPAK OK` lines together. The checked-in [Sanctum source](../assets/malphas_sanctum.glb) gives the following counts with the default texture size.

| Output | Meshes | Instances | Materials | Textures | Archive entries |
| --- | ---: | ---: | ---: | ---: | ---: |
| `example.mpak` | 11 | 0 | 10 | 0 | 14 |
| `instanced.mpak` | 11 | 11 | 10 | 0 | 15 |

The extra entry is `instances.minst`. The materials of this file have no textures. `--generate-showcase` adds the procedural ones of the built-in scene. This scene does not reduce the mesh count. To measure reuse, reference one mesh from several nodes and compare the number of unique primitives with the number of placements. Archive inspection checks the archive header and table-of-contents checksum. Compare the rendered result with the source separately.

## Choose an export path

- **Default** · The baker applies each node transform to mesh geometry. A repeated mesh can consume multiple output slots. A mirrored transform also changes winding.
- **Instanced** · Use `--instanced` to share a primitive across placements with the same morph weights. Each placement keeps its own transform.
- **Scale** · For a static preview, `--normalize-unit` centers the scene and fits its base geometry into `[-0.5, 0.5]³`. Light positions and finite ranges follow the same transform. With `--instanced`, the baker adjusts the placement matrices and keeps vertices and morph deltas in local space. Keep source units when aligning with external collision shapes or motion.
- **Textures** · `--max-tex-size` defaults to 256 for decoded textures. Start with a power of two. PNG decoding is built in. JPEG and WebP need Pillow. A material without textures keeps its factors. A material texture without a readable image stops the bake. A KTX2 image is copied as it is. A KTX2 normal map must hold the normal in red and green, roughness in blue and metallic in alpha, and serve as the metallic-roughness map too.

## Prepare a new asset

1. Keep external buffers and image files at the paths referenced by the glTF. Pick one root scene and identify a known object, its expected bounds and its material.
2. Triangulate before export. The importer accepts only `TRIANGLES` (mode 4, also the default). A different mode in the selected scene stops the bake and preserves the previous pack. Use the zero-based mesh and primitive indices in the error to locate and convert the geometry.
3. Primitives without an explicit material receive the glTF 2.0 default material (`baseColor=1`, `roughness=1`, `metallic=1`), and omitted `metallicFactor`/`roughnessFactor` values preserve the glTF 2.0 default of `1.0` (while explicit `0` is preserved). Each primitive packs the single UV set (`TEXCOORD_N`) selected by its material, with its `KHR_texture_transform` applied. Missing sets, or maps with different sets or transforms, stop the bake and leave any previous pack unchanged. Textures always repeat and `COLOR_0` is not read. The baker prints a warning when a mesh depends on either. Compare two materials sharing an image with different tints and repeat with reversed material order.
4. Keep output within 2,048 meshes, 512 total materials (including declared unused ones plus an implicit default material when any primitive omits `material`), 1,024 punctual light placements and 65,536 instanced placements. A mesh holds up to 1,048,576 vertices, 4,194,304 indices and 131,072 meshlets, and a clip up to 2,048 channels and 262,144 keys. Exceeding any limit rejects the bake before replacing an existing pack. Check counts even after a successful exit.
5. For a skinned model, keep joint animation keys dense and `LINEAR`. Resample `STEP` and `CUBICSPLINE` clips before exporting. The importer takes the first 16 animations. All the skins and animated nodes of a pack share 256 joints and 16 animated meshes. A mesh on an animated node, or below one, follows it without a skin. A skin or node that does not fit keeps its rest pose, and the baker names it in a warning. It also prints a warning for each channel or animation that it leaves out. An animation without any channel left stays empty, so the next ones keep their index. When skins share joints, the first skin should list their common root: a later skin with a joint above those of the first one keeps its rest pose. The first skin does not follow an animated node above its root joints. Check the first and last poses of each clip. Skinned vertices stay in local space: the transform above the root joints becomes the placement, and the mesh node's transform is ignored. Joints need TRS values, no other node between two of them and one shared transform above the roots.
6. Keep at most eight morph targets per primitive. Node weights replace mesh weights. A node with animated weights gets its own copy of the mesh with `--instanced` too, and each copy counts toward the 16 animated meshes of a scene. Animated weights need `LINEAR` keys. Flattening transforms the morph deltas with the base positions.

The baker writes identity placements for flattened meshes when the scene contains punctual lights or textured emission. An `instances.minst` entry alone does not establish mesh reuse. Emission maps require untransformed `TEXCOORD_0`. For KTX2 emission, use native sRGB RGBA8, BC7 or ASTC 4×4 without supercompression.

## Inspect the result in Player

Build the Linux host and use the exact pack selected for the comparison. The `run-player` task supplies its own showcase path. The direct host command below selects the file you just baked.

```bash
pixi run build-shaders
pixi run build-player
pixi run build-pal
./build/verify/pal_posix --core build/host-player/libmalphas_core.so --shaders build/shaders --pak build/assets/example.mpak
```

Use a Vulkan desktop. Repeat with `instanced.mpak` from the same camera. Check silhouettes, mirrored faces, materials, UV seams, shadows and animation. Static `KHR_lights_punctual` nodes can replace the default sun and Player spot. Compare lighting with matched inputs. The showcase task uses dedicated mesh flags, so a direct import may look different even when the object counts match.

## Drop a file on Workbench

Drop a `.glb` on the Workbench window (X11 or Windows), or start the host with `--import <file.glb>`. Its meshes and textures join the live pool without a bake, and its objects arrive in one group that Undo removes. Node rotations are baked into the meshes. Skins, animations and lights are not imported. The vertices, indices and textures of all the files imported since the host started, those of scenes opened before included, take at most 2 GiB. A file that would exceed this is refused.

With a project open, Workbench copies the file to the assets folder under a name of ASCII letters, digits, `-` and `_`. If a different file has that name already, the copy gets a number. A file that lies in the assets folder, or below it, stays where it is if its path from the project folder has at most 62 bytes. Every object keeps this path, its place in the file and a key of its node name (`MeshAssetRef`), so Workbench and the Player load the meshes and textures with the scene, and `malphas pack` ships the file. A file that you export anew [reloads in the open scene](HOT_RELOAD.md#live-glb-and-wav-files). Objects find their nodes by name, in any order. Nodes with the same name are told apart by their order among themselves, so they can change places if that order changes. Objects of nodes without a name, and those of a scene from v0.3.0 until it is saved again, go by their place in the file. A renamed node counts as missing. Where the file or an object in it is missing, a cube shows and the Console names the file. Without a project the file is not copied, and a saved scene does not keep the meshes.

The objects [collide as they look](WORKBENCH.md#colliders-and-bodies) in Play and in the Player.

Embedded PNG and JPEG images become the base color, normal, metallic-roughness and emission maps, and the factors of the file multiply them. Images above 4,096 pixels a side lose their largest mips. The import leaves out KTX2 and WebP images, CMYK and 12-bit JPEG, images above 8,192 pixels a side, and maps on another UV set than the first map of their material. The status line counts them, and standard error names each one. Occlusion maps, samplers and texture transforms have no effect, so every texture repeats.

## Diagnose the first mismatch

| Symptom | Next check |
| --- | --- |
| The reference fails before your model is read | Run `pixi run test-baker`. Check the submodules, environment and source path. |
| An archive opens but an object is missing | Compare primitive modes, active scene roots and mesh counts. Check the flattened and instanced exports separately. |
| Colors change after sorting materials | Compare the explicit factors and UV set. Repeat with a separate copy of the image for each tint to isolate shared-image handling. |
| A character looks right only at rest | Check joint order, interpolation, morph targets, weights and the node's linear transform. |
| Workbench shows the wrong mesh after opening a scene | Reopen with the original pack and mesh ordering. [Workbench](WORKBENCH.md) saves slot references, except for the objects of a `.glb` imported into a project. |

For a reproducible report, include the smallest redistributable source, exact command, counts, expected and actual output, camera, selected pack and revision. Keep raw production assets out of the report.
