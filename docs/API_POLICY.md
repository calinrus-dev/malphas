# Public API policy

## Stability tiers

- **Stable (C ABI and host contracts):** the functions, structs, and constants in [`sdk/include/*.h`](../sdk/include/) (`malphas_ecs.h`, `malphas_physics.h`, `malphas_nav.h`) and [`pal/malphas_abi.h`](../pal/malphas_abi.h). Struct layout and `sizeof` assertions are enforced by [`scripts/verify_abi.py`](../scripts/verify_abi.py).
- **Stable (Mojo ECS):** the symbols under `stable:ecs` in [`reach_exceptions.json`](../scripts/reach_exceptions.json): relations, prefabs, batch spawns, tile access and the GPU column layout. A symbol enters if the [published benchmark](../bench/malphas/bench_malphas_lib.mojo) measures it, if [AGENTS.md](../AGENTS.md) makes it an invariant, or if it completes a set that one of those two uses. Until `1.0.0` the rule for preliminary symbols holds for them too. From then on, one can only go with a major version.
- **Preliminary (Mojo 0.2 public surface):** the standalone packages under [`packages/`](../packages/) (including the seven added for 0.2: `nav`, `hud`, `tween`, `foley`, `behavior`, `net`, `procgen`), [`modules/gameplay/`](../modules/gameplay/), the rest of the owned `World` API in `packages/ecs/`, and the project API in [`project_api.mojo`](../modules/sim_runtime/project_api.mojo), imported from `sim_runtime`. Changes before `1.0.0` are allowed in minor releases with a migration note in `docs/migration.d/`.
- **Internal:** raw `EcsWorld` and `MalphasAudioWorld`, submodules (`from ecs.slab import ...`), leading-`_` names, `modules/` (other than `modules/gameplay/` and the project API), `runtime/`, and `pal/` (other than `malphas_abi.h`). The host and core are built together, and `MALPHAS_ABI_VERSION` plus `project_layout_hash()` / schema hashes reject mismatches.

## What is public

- Mojo: every name without a leading `_` that a `packages/*/__init__.mojo` re-exports or defines. A signature is the parameter count, conventions and types, whether each parameter has a default, `raises` and the return type. For a struct it also covers the public methods, and the fields that callers pass to a `@fieldwise_init` constructor.
- C: the functions, types and integer constants in [`sdk/include/*.h`](../sdk/include/), and in `sdk/capi/*.h` if a header is added there. A struct is its `sizeof` and its fields in order. [verify_abi.py](../scripts/verify_abi.py) requires a `sizeof` assertion for each SDK struct, so a compiler checks the number.

## What is internal

- Names that start with `_`, and methods and fields that do.
- Submodules. `from ecs.slab import COL_YAW` works today and can break in any release. Import from the package.
- Fields of a struct without `@fieldwise_init`, or with an `empty()` factory such as `EcsWorld` and `PhysicsWorld`. The library fills them. Use its functions.
- Everything in `modules/` (outside the preliminary `modules/gameplay/` kit and the project API), `runtime/` and `pal/` (outside `malphas_abi.h`). The host and the core are built together, and `MALPHAS_ABI_VERSION` and the schema hashes reject a mismatch.

Samples, examples and the templates of `malphas new` stay on the public side: `RAW-001` rejects any `.raw()` or `.raw_mut()` in them.

## Versions

Releases follow [Semantic Versioning](https://semver.org/). From 1.0.0 a breaking change needs a new major version. Before that, a minor version (`0.1` to `0.2`) can break the API and a patch version cannot. Every break has a migration note.

These are compatible: a new export, overload, method, package, C function or C struct, and a new last parameter with a default. These are breaking: removing or renaming an export, and changing a signature, a C prototype, a C struct or the value of a C constant. A field appended to a C struct is breaking because the caller allocates it.

To deprecate a symbol, keep it for one minor release. Have it call its replacement, and name the replacement and the release that removes it in the docstring or header comment and in a `deprecated` [changelog entry](#add-a-changelog-entry). A symbol that returns wrong results or corrupts memory can go at once, with a note.

A break in a C library also raises its `MECS_ABI_VERSION`, `MPHYS_ABI_VERSION`, or `MNAV_ABI_VERSION`.

## Add a migration note

A pull request that breaks the API adds one file, `docs/migration.d/<slug>.md`, copied from [_TEMPLATE.md](migration.d/_TEMPLATE.md). Name the slug after the change, such as `physics-cell-size`. Each pull request writes its own file, so parallel ones do not conflict.

`python3 scripts/check_invariants.py` compares the public API with the merge base of `origin/main`. It fails with `API-001` when something is removed or changed and the diff neither adds nor edits a note. It reads the sources without a compiler, so some breaks need a note that it does not ask for:

- a renamed parameter, for callers that pass it by keyword;
- a trait that a type no longer implements, or a new method that a trait requires;
- other behavior behind the same signature, including a changed default or Mojo constant.

It can also ask for a note when existing calls still compile, for example after a pointer parameter becomes generic over its origin. State that in the note.

## Add a changelog entry

A pull request with a change that users notice adds `docs/changelog.d/<slug>.<section>.md` instead of editing `CHANGELOG.md`. The section is `added`, `changed`, `deprecated`, `removed`, `fixed` or `security`. The file holds only list items, like [_TEMPLATE.md](changelog.d/_TEMPLATE.md), and `python3 scripts/check_docs.py` checks both.

## Cut a release

In the release commit, move the notes to [MIGRATION.md](MIGRATION.md) under a heading with the version, above the older ones, and delete the fragments:

```bash
cat docs/migration.d/[!_]*.md
git rm docs/migration.d/[!_]*.md
```

Then add the changelog entries to the sections of the release in [CHANGELOG.md](../CHANGELOG.md), and delete those fragments too:

```bash
for section in added changed deprecated removed fixed security; do
  echo "### $section"
  find docs/changelog.d -name "*.$section.md" | sort | xargs -r cat
done
git rm docs/changelog.d/[!_]*.md
```
