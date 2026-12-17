# Check for updates in Workbench

On Linux, run this from the engine root for the trusted project created during [setup](SETUP.md). The project launcher compiles and loads the project's Mojo systems.

```bash
pixi run --frozen project-editor "../My Game"
```

See [what the updater manages and how to restore a backup](PROJECT_UPDATES.md). The launcher compares the project's managed systems with the local template and checks for a stable engine release in the background. Opening the editor never applies either update. To skip the remote check for the entire session, start with `MALPHAS_OFFLINE=1 pixi run --frozen project-editor "../My Game"`. The local comparison still runs.

## Review and apply a project update

1. Open **Update** next to the mode indicator in the bottom bar. The label changes to **Checking...**, **Update ready**, **Update alert** or **New release** as results arrive. The panel shows the project and engine separately.
2. Select **Check** to refresh both results. Read the proposed paths and warnings. Long messages are shortened in the panel. The launcher prints full details in the terminal.
3. Stop playback and save scene and source edits first. Close and reopen the panel if needed. **Apply project** appears only for an available plan in Edit with a clean scene. Select it to compare the files again and apply safe changes. While **Applying...** is visible, the panel hides both action buttons. Closing it leaves the request running.
4. Check the terminal for the backup directory and watch the systems status in the bottom bar. Changes to Mojo sources trigger a rebuild. If compilation fails, fix the reported source or compare it with the backup before restoring individual files. Workbench keeps the previous module when one was loaded.
5. After an update, select **Check** again to confirm that the project now reads `current`. Press **Esc** or select **Close** to dismiss the panel.

| Project result | What to do |
| --- | --- |
| `current` | No managed changes are pending. A warning can still identify a local edit being preserved. |
| `available` | Review the plan before applying it. The managed files are the template's two Mojo systems files and `.malphas-template.json`. |
| `updated` | Review the changed paths and check the rebuilt systems in Play. |
| `manual` | Compare with `examples/project/systems/` and resolve the reported difference. For an older project without a baseline, compare with a freshly generated project before adopting a baseline. |
| `error` | Read the terminal diagnostic, correct the installation or project problem and select **Check** again. |

The launcher does not write scenes, project settings or assets as part of an update. The control belongs to the project selected on the command line. If you open another folder inside Workbench, launch that folder separately to manage its systems. A standalone editor session without a project launcher has no update control.

## Engine releases

When there is no stable release, the panel shows **unpublished** and keeps project checks available. **New release** means the engine check returned an available release. **Update alert** can indicate a manual step, a warning or a failed check. An offline or failed release check does not block a safe local project update. Workbench cannot replace the running engine.

Follow the [engine update guide](UPDATE.md). Close Workbench and run `pixi run --frozen update` from the engine checkout. Review the plan before running `pixi run --frozen update --apply`. Follow any instructions about dependencies or rebuilding, then reopen the project and check the template again.
