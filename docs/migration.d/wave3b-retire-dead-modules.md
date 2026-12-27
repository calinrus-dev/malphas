# Retire unconsumed render graph, Sirius copies, mixer buses, curve sync, and utility AI

Removed ten unconsumed Mojo modules (reducing standalone packages from 17 to 16):

- `packages/render_graph/` (`graph.mojo`, `__init__.mojo`) and `modules/renderer/graph.mojo`: the native renderer compiles its frame graph in `pal/vk_graph.c`.
- `packages/sirius/{sirius,restir,sampling_bank,sdf_clipmap}.mojo`: `packages/sirius/light_guide.mojo` remains active and is re-exported directly from `packages/sirius/__init__.mojo`.
- `modules/audio/mixer_buses.mojo`: audio mixing lives on `modules/audio/audio.mojo` over `phx_audio`.
- `modules/anim_runtime/curve_sync.mojo`: unused transform curve helper.
- `packages/behavior/utility.mojo`: unused utility selector; behavior trees and blackboards remain in `packages/behavior/`.

Tests `tests/test_render_graph.mojo`, `tests/test_render_graph_standalone.mojo`, and
`tests/test_audio_mixer_buses.mojo` were removed alongside the modules.
