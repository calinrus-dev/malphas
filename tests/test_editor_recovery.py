"""Stops a live Workbench with unsaved edits and checks what its recovery copy holds.

Needs build-pal, build-shaders, build-editor, a C compiler and a Vulkan driver.
"""

from __future__ import annotations

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "tests")]

from live_requirements import unavailable  # noqa: E402
from new_project import create_project  # noqa: E402
from playtest_runner import HOST_OPTIONS, _editor  # noqa: E402
from test_glb_textures import CORE, HOST, MISSING, SHADERS  # noqa: E402

# A core that runs the real one. After the tick of STOP_FRAME it raises STOP_SIGNAL, or fails the tick if that is 0.
# With CLOSE_X it asks to close the window in CLOSE_FRAME and clicks the prompt there in the next one.
# It fails the tick of CLOSE_FRAME if the file NEEDS_COPY is missing.
STOPPING_CORE = r"""
#include <dlfcn.h>
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>
#include "malphas_abi.h"

static void* symbol(const char* name) {
    static void* core;
    if (!core) core = dlopen(getenv("EDITOR_CORE"), RTLD_NOW | RTLD_LOCAL);
    return dlsym(core, name);
}

int32_t malphas_init(MalphasHostTable* host) {
    return ((int32_t (*)(MalphasHostTable*))symbol("malphas_init"))(host);
}

int32_t malphas_reload(MalphasHostTable* host, uint64_t world) {
    return ((int32_t (*)(MalphasHostTable*, uint64_t))symbol("malphas_reload"))(host, world);
}

void malphas_shutdown(MalphasHostTable* host) {
    ((void (*)(MalphasHostTable*))symbol("malphas_shutdown"))(host);
}

int32_t malphas_tick(MalphasHostTable* host) {
    MalphasFrameState* frame = host->frame_state;
    const char* close_x = getenv("CLOSE_X");
    const uint64_t close_frame = strtoull(getenv("CLOSE_FRAME"), NULL, 10);
    const char* copy = getenv("NEEDS_COPY");
    if (copy && frame->frame_index == close_frame && access(copy, F_OK) != 0) return -7;
    if (close_x && frame->frame_index == close_frame) frame->frame_flags |= MALPHAS_FRAME_FLAG_CLOSE_REQUEST;
    if (close_x && frame->frame_index == close_frame + 1u) {
        MalphasInputEvent* events = (MalphasInputEvent*)(uintptr_t)frame->input_events_ptr;
        const float x = (float)atof(close_x), y = 222.0f;
        frame->mouse_x = x;
        frame->mouse_y = y;
        events[frame->input_count++] = (MalphasInputEvent){ MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT, x, y };
        events[frame->input_count++] =
            (MalphasInputEvent){ MALPHAS_EVENT_POINTER_BTN, MALPHAS_MOUSE_LEFT | MALPHAS_MOUSE_RELEASE_BIT, x, y };
    }
    const int32_t rc = ((int32_t (*)(MalphasHostTable*))symbol("malphas_tick"))(host);
    if (frame->frame_index != strtoull(getenv("STOP_FRAME"), NULL, 10)) return rc;
    const int stop = atoi(getenv("STOP_SIGNAL"));
    return stop ? raise(stop) : -7;
}
"""
# Keys of frame 1. N spawns an object, and V twice takes and returns its Velocity, which records the edit before Space.
EDIT = "NVV"
PLAY = EDIT + " "
NEVER = 1 << 32
# The buttons of the close prompt in a window of 640x360.
DISCARD_X, SAVE_X = 320, 470
# Scene name for the copy: keys, frame and signal of the stop, frame whose draw fails, exit code.
# The edit and the stop share a frame, so the periodic copy at the start of a tick never sees the edit.
STOPS = {
    "sigterm": (EDIT, 1, signal.SIGTERM, 0, 0),
    "failed_tick": (EDIT, 1, 0, 0, 3),
    "failed_frame": (EDIT, NEVER, 0, 2, 4),
    "killed_in_play": (PLAY, 40, signal.SIGKILL, 0, -signal.SIGKILL),
    "sigterm_in_play": (PLAY, 40, signal.SIGTERM, 0, 0),
}


class EditorRecoveryTests(unittest.TestCase):
    def setUp(self) -> None:
        if MISSING:
            unavailable(f"not built: {', '.join(MISSING)}")
        directory = tempfile.TemporaryDirectory(prefix="malphas-recovery-")
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        source = self.folder / "stopping_core.c"
        source.write_text(STOPPING_CORE, encoding="utf-8")
        self.core = self.folder / "stopping_core.so"
        includes = [f"-I{ROOT / path}" for path in ("pal", "deps/stolas/pal", "deps/phoenix/pal")]
        subprocess.run(
            [os.environ.get("CC", "cc"), "-std=gnu11", "-shared", "-fPIC", *includes, str(source), "-o", str(self.core), "-ldl"],
            check=True,
        )

    def command(self, core: Path, game: Path) -> list[str]:
        host = [str(HOST), "--core", str(core), "--shaders", str(SHADERS), "--pak", "@builtin"]
        return [*host, "--project", str(game), *HOST_OPTIONS]

    def stop(self, name: str, code: int, keys: str, **env: object) -> Path:
        """Edits the starter scene of a new project in an editor that stops with `code`. Returns the project."""
        game = self.folder / name
        create_project(game)
        run = subprocess.run(
            self.command(self.core, game), cwd=self.folder, capture_output=True, text=True, timeout=300, check=False,
            env={
                **os.environ, "XDG_RUNTIME_DIR": str(self.folder), "MALPHAS_AUDIO_BACKEND": "null", "MALPHAS_STRICT": "1",
                "MALPHAS_INIT_KEYS": keys, "EDITOR_CORE": str(CORE), "STOP_FRAME": str(NEVER), "STOP_SIGNAL": "0",
                "CLOSE_FRAME": "1",
                **{key: str(value) for key, value in env.items()},
            },
        )
        output = run.stdout + run.stderr
        if "requires Vulkan" in output:
            unavailable("no Vulkan 1.3 device")
        self.assertEqual(run.returncode, code, output)
        self.assertNotIn("LEAK PAL PAGES", output)
        return game

    def test_recovery_copies(self) -> None:
        starter = self.folder / "starter"
        create_project(starter)
        # A headless host reports the frames that an approved close leaves out with code 4.
        discarded = self.stop("discarded", 4, EDIT, CLOSE_X=DISCARD_X)
        self.assertEqual((discarded / "main.mscene").read_bytes(), (starter / "main.mscene").read_bytes())
        saved = self.stop("saved", 4, EDIT, CLOSE_X=SAVE_X)
        # By frame 20 the periodic copy exists, and saving deletes it.
        copy = self.folder / "retired" / "main.mscene.recovery"
        retired = self.stop("retired", 4, EDIT, CLOSE_X=SAVE_X, CLOSE_FRAME=20, NEEDS_COPY=copy)
        for game in (discarded, saved, retired):
            self.assertFalse((game / "main.mscene.recovery").exists(), game.name)
        shutil.copy(saved / "main.mscene", starter / "saved.mscene")

        found = []
        for name, (keys, frame, signum, failed_draw, code) in STOPS.items():
            with self.subTest(name):
                env = {"STOP_FRAME": frame, "STOP_SIGNAL": int(signum), "MALPHAS_TEST_FAIL_DRAW_FRAME": failed_draw}
                copy = self.stop(name, code, keys, **env) / "main.mscene.recovery"
                self.assertTrue(copy.is_file(), "no recovery copy")
                shutil.copy(copy, starter / f"{name}.mscene")
                found.append(name)

        with _editor(self.command(CORE, starter), dict(os.environ), self.folder) as ask:
            def objects(scene: str) -> list[tuple]:
                self.assertTrue(ask({"tool": "load_scene", "name": scene}).get("ok"), scene)
                return [(item["id"], item["name"], item["pos"]) for item in ask({"tool": "inspect_scene"})["entities"]]

            edited = objects("saved")
            self.assertEqual(len(edited), len(objects("main")) + 1)
            for name in found:
                with self.subTest(name, step="open the copy"):
                    self.assertEqual(objects(name), edited)


if __name__ == "__main__":
    unittest.main()
