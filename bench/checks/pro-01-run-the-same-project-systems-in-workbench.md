# Run the same project systems in Workbench Play and Player

## Observed behavior

Workbench can load the generated project and reload its systems. The standalone Player starts its own world and does not run that same project lifecycle.

## Acceptance criteria

1. Create a project with Spin and MoveWithInput. Replay identical fixed-step input in Play and in the extracted Player. Compare transforms, selected animation, collision events and audio triggers at the same steps.
2. Stop and restart both runs. Require the original authored state and no retained simulation voices. Launch the package outside the checkout and recheck Player symbol isolation.

## Source references

- [`runtime/player/entry_player.mojo`](../../runtime/player/entry_player.mojo)
- [`runtime/workbench/project_systems.mojo`](../../runtime/workbench/project_systems.mojo)
- [`scripts/project_editor.py`](../../scripts/project_editor.py)
- [`scripts/package_dist.py`](../../scripts/package_dist.py)
