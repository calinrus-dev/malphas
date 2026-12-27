# Update a game's starter systems

Use this check after changing the engine checkout. It compares your game with
the [local project template](../examples/project/). It works offline and never
builds or runs project code.

For the graphical workflow, see [Check for updates in Workbench](WORKBENCH_UPDATE.md).

## Preview and apply

Run from the engine repository root. The [setup guide](SETUP.md) creates
`../My Game` beside the engine. Substitute your project path if it differs.

```sh
pixi run --frozen update --project "../My Game"
```

The terminal prints uppercase status names. JSON uses the values below.

| JSON status | Next step |
| --- | --- |
| `current` | No template changes to apply. Read any warnings about local edits. |
| `available` | Review the listed paths against the template before applying. |
| `manual` | Resolve the warning below. Even with `--apply`, the updater leaves the project untouched. |
| `updated` | Keep the backup until you have checked the result. |
| `error` | Check the manifest, file paths and write permissions. If a write failed, inspect the backup. |

For automation, add `--json`. Read `status`, `changes` and `warnings` even
on exit code 0. A preview can report `manual` successfully. Applying a
manual plan and any `error` return exit code 1. An `updated` result includes
the `backup` directory.

Close Workbench and stop other writers. Save a separate copy of your game or
commit your work first. The apply command recalculates the plan from disk.

```sh
pixi run --frozen update --project "../My Game" --apply
pixi run --frozen update --project "../My Game"
```

Expect `CURRENT` on the second check. Review the system code before running
it. On Linux, launch a trusted project with
`pixi run --frozen project-editor "../My Game"`. Check **Systems ready**,
then test Play and Stop. Verify the entity handles
and mesh slots in your own startup scene if you changed the demo objects.

## What changes

New projects include `.malphas-template.json`. Keep it with the game in
version control. It records SHA-256 hashes of the starter files
[`systems/__init__.mojo`](../examples/project/systems/__init__.mojo) and
[`systems/gameplay.mojo`](../examples/project/systems/gameplay.mojo).
Only these files and the baseline itself can be replaced. The manifest,
scene files, assets and extra source files remain yours.

- A starter file matching its recorded hash can receive the template update.
- A local edit survives when the template still matches the recorded hash.
  Line endings count as edits.
- If the game already has the incoming contents, only its recorded hash
  needs to advance.
- If both sides changed differently, the entire update stops. Merge the
  affected file by hand.
- A project of the retired `voxel` template is always `manual`. Its systems
  stay as they are.

## Resolve a manual update

For a project without a baseline, or after a conflict, create a separate
reference project in an unused directory.

```sh
pixi run --frozen new-project "../Reference Game"
diff -u "../My Game/systems/__init__.mojo" "../Reference Game/systems/__init__.mojo"
diff -u "../My Game/systems/gameplay.mojo" "../Reference Game/systems/gameplay.mojo"
```

A `diff` exit code of 1 means the files differ. Review both files and merge
the changes you want. After reviewing **both**, preserve the previous
baseline if present, then copy `.malphas-template.json` from the reference
project into your game. Run the preview again. Your intentional differences
will be reported as local edits.

For a missing or linked file, first decide which copy to keep. Automatic
updates require regular, unlinked starter files and the default `systems`
directory. Keep a custom layout and port changes manually if you prefer.
Use a matching engine for an unsupported manifest schema. Changing the
schema number by hand cannot migrate a scene.

## Restore a backup

An applied update creates a unique `.malphas-backup-*` directory inside the
game. It contains the original bytes of each replaced file at the same
relative path, including the hidden baseline. Save any subsequent edits
separately. Copy the contents of the chosen backup back into the game,
including the baseline, and repeat the preview.

Each file is replaced separately. On a write error the updater tries to
restore earlier files and reports the backup location. An interruption can
leave a partial update. Compare the backup with the game before retrying,
especially if another program also wrote to the same files.
