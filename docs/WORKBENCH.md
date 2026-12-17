# Malphas Workbench · Editing a scene

Run `pixi run build-editor` and `pixi run run-editor` from the repository root. Start in Edit and use a scratch copy of the scene. The mesh pool must match the one used to author the file. The editor cannot remap an old scene to an unrelated asset pack.

## Open a project

Run `pixi run new-project "My Game"` to create a fresh folder and `pixi run project-editor` to start Workbench with built-in meshes. Choose **File → Open Project** and enter `My Game` or its absolute folder path (up to 240 bytes). Agents use `{"tool":"open_project","path":"My Game"}`. Save edits and stop Play before switching. Opening a project leaves its systems stopped. The showcase pack is incompatible with these scene mesh IDs.

The **Recent projects** list shows the last four folders you or the agent opened successfully. Click a row to reopen its startup scene. Long paths show their trailing portion. Workbench keeps the paths as entered in `.malphas-recent` in its working directory. Delete that file with the editor closed to clear the list. If the file is read-only or has an unknown format, changes to the list last for the current session.

The text file `malphas.project` uses `schema=1`. List scene basenames in startup order, for example `scenes=main,arena`. The first opens immediately. Open, Save As and New Scene use this folder until another project opens. Undo restores the previous document and its destination. Save As leaves the list unchanged. Add new entries by editing the manifest.

`assets=assets` and `systems=systems` name subfolders. Scene and folder names use 1–31 ASCII letters, digits, underscores or hyphens. `width=1280` and `height=720` record the intended Player size in pixels (1–16384 per axis). The manifest does not resize Workbench or launch the Player.

### Play with project systems

On Linux, `pixi run project-editor "My Game"` opens the project through the same command with its absolute path and compiles its systems as a separate shared library. Only pass trusted projects. Native user code runs in the editor process and is not sandboxed. The launcher without an argument remains data-only. Opening a different folder in the same process does not load or reuse the first project's systems.

The status bar shows the project folder and scene, with `*` for unsaved edits. **Data only** means Play skips user code. **Systems ready** becomes **Systems active** during Play. After a reload error, **Last good build** keeps the previous module running, while **Systems failed** means no module is available.

Press **Play** to spin the orange cube and use WASD to move the green sphere. **Pause** freezes the simulation and **Stop** restores the authored world. The template uses the exact entity handles in `main.mscene`, including their generation. Replacing the demo objects requires updating the handles in `systems/gameplay.mojo`.

The configured systems package exports `tick(mut world: EcsWorld, keys: InputActionMap, dt: Float32)`. It runs after the Play physics step, before rendering. The first two axes are D/A and W/S. Compiled code can import the ECS, math, input, physics and animation packages. Check the Console for build and load failures and the launching terminal for complete diagnostics. Run `pixi run test-project-systems` to build a fresh template and test 20 ticks through the shared library.

To check live reload, keep Play running and change `var step = 2 * dt` in `systems/gameplay.mojo` to `var step = -2 * dt`. Save, wait for **Project systems loaded** and press D. The sphere now moves left. Restore the original expression and save again. The launcher checks Mojo sources every 400 ms and compiles outside the editor process. The host checks a complete candidate at a frame boundary and calls `malphas_reload` before replacing the active module. A compiler or loader failure keeps the last good module and the live world. With no successful build yet, Play runs without user systems. Changing the manifest or systems directory requires relaunching the project.

## Select and edit

1. Select an object in Scene or in the viewport. Click **Parent** in the inspector header to select the immediate parent and return to **All**. The scene root has no parent link. Search Scene by name or by an ID such as `#4`. Clear filters if they hide the selection. With focus in the tree, use arrow keys to navigate, Left and Right to collapse or expand, and Home and End to jump.
2. Drag a value to preview a change. Enter a signed number for exact placement. Enter accepts valid input and Escape cancels. An unchanged field preserves the stored precision. Local position uses scene units, yaw uses radians and camera and sun angle labels indicate degrees. World values are read-only.
3. Use the inspector search icon to filter properties. **Changed** compares supported fields with their component defaults. Use Tab and Shift+Tab between numeric inputs. A curved arrow beside a changed number restores its default. **Reset** affects the indicated section. Use named light, projection, sky and tone map choices. Unknown enum values stay intact until explicitly replaced.
4. Ctrl-click to toggle members and Shift-click to select a range of visible rows. Mixed position and alignment controls appear above the primary object's properties. Individual property edits still affect the primary object. Select siblings for **Group**, **Align** or **Space**. Use **Ungroup** on the group to release the children. Drag a row onto another object to change its parent. Drop preserves world position by default. Hold Shift to retain local coordinates. Cycles are rejected.
5. Check the History tab after an edit. Ctrl+Z undoes and Ctrl+Shift+Z or Ctrl+Y redoes. History stores up to 32 snapshots including the starting state. A new edit branches from the current revision. If an edit runs out of history memory the editor warns you, keeps the change and discards incompatible redo entries. Save to preserve it. Undo returns to the last complete snapshot.

In **Scene**, click the swatch before an object ID to select the object and open **Material** for its albedo tint or **Light** for its light color. Lights take precedence when both components exist. Ctrl-click and Shift-click still select multiple rows.

In 3D Edit mode, click a light or camera icon in the viewport to select the object and open its inspector section. **Icons** hides the markers for an unobstructed view. Agents can send `{"tool":"set_scene_icons","enabled":0}` or use 1 to restore them. Select an object and use section 2 for Light or 3 for Camera. Markers are editor overlays and can show through geometry. They stay clear of viewport controls and skip overlaps. The scene tree remains available for hidden markers and scenes with more than 32 visible markers.

### Inspect the hierarchy from an agent

`pixi run ctl inspect` or `{"tool":"inspect_scene"}` returns the first page in ascending entity ID order. If `next_after` is 24, request `pixi run ctl inspect --after 24` or `{"tool":"inspect_scene","after":24}`. Stop at `"next_after":null`. The optional `--limit` or `limit` accepts 1–24 rows and defaults to 24. A page may be shorter to fit IPC. Use the cursor even when IDs have gaps. Each page reads the current scene, so restart after structural edits.

Each entity has a `parent_id` from the scene tree. A zero means no visible parent. For a parent of 7, send `{"tool":"set_selection","entity_id":7}` or run `pixi run ctl select 7`. Hidden objects are included. Prefab definitions are skipped.

### Per-instance materials

**All** keeps the full component list. **Material**, **Light** and **Camera** focus on one component of the selection. Search still spans the entire object. Use the three adjacent RGB fields to edit individual linear values. Agents can select these sections with `{"tool":"set_inspector_section","section":1}` (0–3 in the same order).

Use **Studio** to check the selected material on a sphere under fixed lighting. **Albedo**, **Normal** and **Roughness** show the resolved channels on a plane. Flat colors indicate uniform channels. The sphere uses the pack textures and instance edits. Its lighting is independent of the scene and approximates transmission with coverage. Use the viewport for reflections and refraction in context. Preview changes leave the scene history untouched. Agents use `{"tool":"set_material_preview","mode":0}` with modes 0–3 in the same order.

On an existing mesh, choose **+ Edit material** to attach **PbrMaterial** and open its controls. An agent can send `{"tool":"add_material"}` and `{"tool":"set_inspector_section","section":1}` for the selection. Primitives already have this component. Use **Base material** under **All** to change the underlying asset while keeping your surface edits. **Albedo tint** multiplies the resolved base color in linear space. Set the tint to white to see the original color. Editing the tint leaves other instances and the asset pack unchanged. The native renderer accepts the 4,096 entity indices of the editor and Player worlds. Pre-seeded MINST scenes use their packed materials.

Roughness and metallic override the asset values. The GGX roughness range is 0.04–0.98. UV scale multiplies the texture coordinates. Emissive RGB times strength adds linear radiance to the baked emission. AO strength blends between unoccluded and the measured ambient visibility. Clearcoat adds a smooth dielectric layer for sunlight and the environment. The baked emitter sampling distribution stays fixed.

Choose **+ Alpha and transmission** under Surface properties to override one instance. Without this component the asset keeps its original coverage. Opaque ignores opacity. Mask discards pixels when opacity times texture alpha is below Cutoff. Blend composites back to front by object center. Transmission uses the existing screen-space refraction pass. All three scalars are in [0, 1] and are quantized to eight bits only for rendering. Intersecting surfaces can sort incorrectly and partial blends cast binary shadows.

Agents can issue `{"tool":"add_coverage"}` followed by `{"tool":"set_coverage","field":"mode","value":"mask"}`. Modes are `opaque`, `mask` and `blend`. Numeric fields are `opacity`, `cutoff` and `transmission`.

Click the color swatch for Albedo tint, Emission or Light color. Choose a color visually or type an sRGB hex value such as `#800AFF`. Apply or Enter writes one RGB edit. Cancel or Escape discards the draft. The numeric channels remain linear. Agents use the same command with `{"tool":"set_color","target":"albedo","hex":"#800AFF"}`. The other targets are `emission` and `light`. Omit `entity_id` to edit the selection. An explicit ID must identify a live entity. Only `set_selection` accepts zero to clear the selection. Use unsigned integer indices for components and fields.

## Place and inspect

Use Create or send `{"tool":"spawn_primitive","kind":"first","x":0,"y":1,"z":0}`. Positions are local to the root. The built-in pool provides **Cube**, **Sphere** and **Torus** in Create and the palette. Agents can use `cube`, `sphere` and `torus` or their existing aliases `first`, `second` and `third`. An asset pack without a shape catalog exposes only slot order. Use `inspect_scene` and read `mesh_kinds` for the current names. Light kinds are `point`, `spot` and `directional`. Both `camera` and `group` work independently of the catalog.

Use **+ Components** to attach a point light, camera, environment or animation to an existing entity. Agents can send `{"tool":"add_light"}`, `add_camera`, `add_environment` or `add_animation`. These tools use the selection unless you supply `entity_id`. Repeating an attachment fails and preserves its values. Attaching animation creates a `SceneAnimator` with default settings.

For a camera, send `{"tool":"set_scene_choice","field":"proj_kind","value":1}` to choose orthographic projection. An optional `entity_id` targets a specific entity. Choose an integer from the table after attaching the component. Each change supports Undo and Redo.

| Component | Field | Options |
| --- | --- | --- |
| Camera | `proj_kind` | 0 perspective, 1 orthographic |
| Environment | `sky_mode` | 0 studio, 1 atmosphere, 2 dusk |
| Environment | `tonemap_mode` | 0 AgX, 1 ACES, 2 neutral |

- **Grid** toggles the perspective floor reference. **Fit** estimates framing from the selection and its children. The grid emphasizes every fifth division and fades toward the edges. Select an axis for a front, top or side view. **Back** restores the orbit from before the first axis change. **Home** restores the starting orbit. F11 or Shift+Space toggles the enlarged viewport.
- Move along world axes or the object's yaw-aligned local axes. Rotation edits yaw. Scale uses local axes. Scene parenting currently propagates translation. A parent's yaw or non-uniform scale does not define a full inherited transform.
- Toggle **Snap** or hold Ctrl to snap temporarily. Click the interval to cycle move increments of 0.1, 0.5 or 1 unit, rotation increments of 5, 15 or 45 degrees and scale increments of 0.05, 0.1 or 0.25. Escape cancels the gesture.
- B opens Assets. Filter by type, search a title and click or drag a card. Pin a card for the session. Recent keeps eight distinct prefab IDs. Use a wide drawer for favorites and recent filters. Ctrl+1, Ctrl+2 and Ctrl+3 toggle Scene, Inspector and Assets. Use the application menu to reset the layout.
- P docks the profiler. On a wide display it can share the drawer with Assets. The 90-sample history shows reported GPU times and UI counts. A combined GPU pass includes other work. It cannot isolate UI rendering time.

## Light inspector

Select a light or attach **Point light** using **+ Components**. **Enabled** includes the light in the GPU list. Disabling it preserves its values. Range starts at 0.1 m. For a directional light or spot, set a new axis before clearing the previous one so the direction never reaches zero. The area option currently uses point attenuation.

Agents can issue `{"tool":"set_light","field":"intensity","value":35.5}` on the selection or supply `entity_id`. Fields include `enabled` (0 or 1), `kind` (0 directional, 1 point, 2 spot, 3 area), `color_r`, `color_g`, `color_b`, `intensity`, `range`, `dir_x`, `dir_y` and `dir_z`. Inspector and agent edits share the same validation, undo and redo.

For a spot light, set **Inner cone (deg)** below **Outer cone (deg)** between 0 and 90 degrees. The inspector and `set_light` fields `inner_deg` and `outer_deg` use degrees. The ECS retains cosines. **Cast shadows** (`shadows` set to 0 or 1) requests a shadow ray when local RT shadows are enabled and the six-ray per-pixel budget permits it. The SDF path has no local shadows.

## Files and playback

| Action | Input | Result |
|---|---|---|
| New Scene | Ctrl+N | Save changes first. New creates an untitled scene with one non-rendering root. The same command is available in the File menu, the palette and the agent bridge as `new_scene`. Undo and Redo switch documents. Save and Open prompt for a name until you choose a file. |
| Save As | Ctrl+Shift+S | Enter a local basename of 1–31 ASCII letters, digits, underscores or hyphens. The editor appends `.mscene`. Review the destination before confirming. |
| Save | Ctrl+S | Write the current scene in Edit. The asterisk tracks edits, camera changes, Sirius GI and guide lobes since the last successful save or open. |
| Open by name | Ctrl+Shift+O | Enter a basename. Escape dismisses the dialog. |
| Reload current file | Ctrl+O | Load into a temporary world. A successful load selects the root and adds a history entry. Undo and Redo follow the scene name, saved revision, camera and lighting across Open. Save valuable edits before reloading. |
| Play or pause | Space | Start an isolated simulation or toggle pause. Editing files is disabled during simulation. |
| Step | Ctrl+K, Step One Frame | Advance a paused simulation by 1/60 second. |
| Restart | Ctrl+K, Restart from Authored Scene | Stop the simulation and create a fresh copy. |
| Stop | Stop or Escape with menus closed | Discard the simulation and return to the original world and selection. |

Agents can send `{"tool":"save_scene","name":"hall"}` or `{"tool":"load_scene","name":"hall"}` using the same basename rules. Save changes before opening a named scene. If a different destination already exists, Save returns `confirm_overwrite`. Supply `"confirm":true` only after confirming the replacement. Omit `name` to save or reload the active file.

The simulation owns a second world while running, so entering Play needs additional memory.

### Closing the Linux window

Finish any active field edit, drag or file dialog before closing. A window close request stops Play or Pause and returns to the authored world. If Stop fails, the window stays open. A clean scene closes immediately. For a modified scene, choose one of the following actions.

- **Cancel** or **Esc** keeps the scene and edits open in Edit mode.
- **Save** closes after a successful write. An untitled scene first asks for a name and confirmation. Cancelling that dialog leaves the scene open. If a save fails, check write access and disk space, then retry or cancel and use Save As.
- **Discard** closes without writing the changes.

This prompt covers normal window close requests on Linux. Save regularly. Force quit, crashes and power loss can still lose unsaved edits. The native host does not yet schedule recovery copies or offer to reopen them after a restart.

## Build and reopen a small Sanctum

![A simplified Sanctum made in Workbench with the camera selected](assets/workbench_sanctum_editor.png)

The three [editable scenes](../examples/scenes/) use the built-in cube, sphere and torus. An asset pack can place unrelated geometry in those slots. On Linux, run these commands from the repository root to edit scratch copies using the built-in pool.

```sh
pixi run build-shaders
pixi run build-pal
pixi run build-editor
engine="$PWD"
scratch="$(mktemp -d)"
cp examples/scenes/*.mscene "$scratch/"
cd "$scratch"
if [ -f "$engine/deps/stolas/assets/ui_atlas.mui" ]; then
    ln -s "$engine/deps/stolas/assets/ui_atlas.mui" ui_atlas.mui
fi
unset MALPHAS_PAK
"$engine/build/verify/pal_posix" --core "$engine/build/host-editor/libmalphas_core.so" \
    --shaders "$engine/build/shaders" --width 1440 --height 900
```

Open **sanctum**, **studio** or **terraces** with Ctrl+Shift+O. In Studio, select a sphere to inspect the two roughness gradients. In Terraces, move the stair blocks and adjust the emissive lamps. These are editing examples. They do not simulate contacts.

To build the pictured scene from an empty document, choose **File → New Scene**. Use **Create** in the tree. Enter local positions and scale in the inspector. Use the Material tab for surface values. The following dimensions are in scene units.

1. Make a 9 × 0.2 × 9 floor. Add an 8 × 4.8 × 0.24 back wall at (0, 2.4, −3.3) and a narrower teal inset. Stack two shallow slabs to form steps.
2. Place two pillars at X = ±3.16, Z = −1.56. Use 0.51 × 4.38 × 0.51 shafts, copper caps and bases. Add a lintel, two gold vertical strips beside the inset and two copper floor inlays.
3. Build the plinth from two boxes. Center a teal torus at (0, 2.11, −0.94) and a gold sphere at (0, 2.11, −0.88). Scale the torus to (2.65, 2.65, 0.98) and the sphere uniformly to 0.86. For the sphere use linear RGB (0.93, 0.62, 0.18), roughness 0.13 and metallic 0.98.
4. Add a warm point light at (−1.6, 2.1, 1.2) with intensity 15, a cool point at (1.6, 2.5, 0.9) with intensity 18 and a spot at (0, 4, 0) with intensity 12. Add a perspective camera with 45° field of view. The saved editor orbit looks at (0, 2, −1) from distance 10.45, yaw −0.15 and pitch 0.11 radians. The viewport orbit is separate from the camera component.
5. Check for 25 entities including the root, 20 meshes, three lights and one camera. Save as **my_sanctum**. Close Workbench, repeat the last launch command in the same directory, open **my_sanctum** and immediately save as **reopened**. Run `cmp my_sanctum.mscene reopened.mscene`. The two saves must match exactly. Independent builds of the same layout can have different ECS change epochs.

## Connecting host services

Rebuild the native host together with the editor. For named saves, the host must support bit 0 of the write flags for atomic create-only publication and return `-9` when the destination exists. A probe with this flag, an empty path and zero bytes must return `1` without writing. An older host that ignores the flag cannot publish an unconfirmed Save As.

These entry points live in `runtime/workbench/`. Supply data on the editor thread between frames. The native host identifies its built-in geometry through `GpuTelemetry.reserved0` before the first tick, even without GPU timestamps. External pack catalogs and recovery scheduling still need a provider.

| Service | Editor entry point | Host responsibility and acceptance test |
|---|---|---|
| Spawnable geometry | `mesh_sources.mojo`, `state.meshes.begin_pack()` then `bind(kind, slot, mesh_count, bottom_y)` | Publish only real shapes. Each slot must be unique, below the active count and within 0–4095. Supply the unscaled local minimum Y in scene units. Verify Create, Replace, Drop to Floor and Undo against two pack orders. Without a provider, Create labels the first three slots by order. |
| Prefab names | `asset_catalog.mojo`, `state.asset_shelf.invalidate_names()` and `set_name(prefab, name)` | Supply spawnable prefab IDs and printable ASCII labels of 1–48 bytes after scanning. Verify search by the new name and unchanged identity after reordering. |
| Material menu | `asset_catalog.mojo`, `state.materials.begin_pack()` then `bind(handle, name)` | Publish up to 32 distinct handles from 1–65535 and printable names of 1–48 bytes. Zero requests cycling. An empty published menu disables choices. Check each bind result. Without a catalog, the built-in pool uses the native palette. Other hosts fall back to the ten Sanctum slots and may mislabel other packs. |
| Recovery | `recovery.mojo`, one `RecoverySession` per document | Pass monotonic seconds, a separate recovery path and a synchronous `HostIoTable` with atomic replacement. Call `save_if_due` on idle ticks. Successful writes wait 60 seconds before another attempt. Failures retry after five seconds. Offer `recover` after restart. Recovery leaves the document dirty. Test interruption before replacement. |
| Close | [Window close](../runtime/workbench/window_close.mojo) and [host flags](../pal/malphas_abi.h) | Set `MALPHAS_FRAME_FLAG_CLOSE_REQUEST` on a native request and continue ticking. Destroy the window only after `MALPHAS_FRAME_FLAG_CLOSE_APPROVED`. Consume each request once. The Linux Wayland adapter clears the pinned Stolas backend’s private close latch after delivery. Recheck that behavior when updating Stolas. |

Reset all published catalogs when the active pack changes. Request a redraw after publishing. A file scan can find an archive that differs from the active GPU pool. The host must identify the active pack. Durable cross-pack remapping requires persistent asset identity in the scene format.

## Checks

`pixi run test-workbench` runs the functional programs as part of `pixi run test`. This includes two in-memory documents, history allocation failure, grouped colliders, playback and recovery. To measure CPU time and PAL allocations with a synthetic frame queue, run the session metrics separately.

```sh
pixi run mojo run -I packages -I modules -I runtime -I tests \
    -I deps/stolas/src -I deps/phoenix/src tests/test_workbench_session_metrics.mojo
```
