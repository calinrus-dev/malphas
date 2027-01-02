"""Scripted headless playtests for `malphas playtest`. docs/WORKBENCH.md documents the script format."""

from collections.abc import Callable, Iterator
from contextlib import contextmanager, suppress
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from typing import Any

from malphas_ctl import STALL_S, _capture_path, _ipc_request, _parse_ppm_p6, _write_png_rgb, advance_play
from project_build import _with_systems, build_systems

Ask = Callable[[dict[str, Any]], dict[str, Any]]  # Sends one request to the editor and returns its reply.

AXES = "xyz"
MAX_TICKS = 600  # MAX_STEP_TICKS in runtime/workbench/command_types.mojo.
START_S, END_S = 60.0, 20.0
HOST_OPTIONS = ("--headless-render", "--width", "640", "--height", "360", "--max-frames", "4294967295")
# No audio device, strict page-leak check, and F11 at startup to maximize the viewport for captures.
HOST_ENV = {"MALPHAS_AUDIO_BACKEND": "null", "MALPHAS_STRICT": "1", "MALPHAS_INIT_KEYS": "\x0e"}


def _is_count(value: object) -> bool:
    return type(value) is int and value > 0


def _is_number(value: object) -> bool:
    return type(value) in (int, float) and math.isfinite(value)


def _is_expectation(value: object) -> bool:
    if not isinstance(value, dict) or not value or value.keys() - {"role", "axis", "delta", "tolerance", "errors"}:
        return False
    if value.keys() - {"errors"} and not (
        isinstance(value.get("role"), str) and value["role"] and value.get("axis") in tuple(AXES)
        and _is_number(value.get("delta")) and _is_number(value.get("tolerance", 0)) and value.get("tolerance", 0) >= 0
    ):
        return False
    return "errors" not in value or type(value["errors"]) is int and value["errors"] >= 0


# The check of each step's value, and the expected form for its error message.
STEPS: dict[str, tuple[Callable[[Any], bool], str]] = {
    "play": (lambda value: isinstance(value, bool), "true or false"),
    "ticks": (_is_count, "a positive integer"),
    "expect": (_is_expectation, "`errors`, or `role`, `axis` (x, y or z) and `delta` with an optional `tolerance`"),
    "restart": (_is_count, "a positive integer"),
    "capture": (lambda value: isinstance(value, str) and value.endswith(".png"), "the name of a .png file"),
    "tool": (lambda value: isinstance(value, str) and value != "", "the name of an editor tool"),
    "replay": (lambda value: isinstance(value, str) and value != "", "the name of a recording without .mlrp"),
    "record": (lambda value: isinstance(value, str) and value != "", "a name for the recording without .mlrp"),
}
OPTIONS = {"ticks": {"keys"}, "replay": {"hashes"}}


def load_script(path: Path) -> dict[str, Any]:
    """Loads and validates a script. Raises ValueError naming the first invalid step."""
    script = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(script, dict) or script.keys() - {"scene", "steps"} or not isinstance(script.get("scene", ""), str):
        raise ValueError(f"{path.name} must be an object with `steps` and an optional `scene`")
    if not isinstance(script.get("steps"), list) or not script["steps"]:
        raise ValueError(f"{path.name} has no steps")
    started = False
    for number, step in enumerate(script["steps"], 1):
        verbs = [verb for verb in STEPS if verb in step] if isinstance(step, dict) else []
        if len(verbs) != 1:
            raise ValueError(f"step {number} needs exactly one of {', '.join(STEPS)}")
        verb = verbs[0]
        accepts, takes = STEPS[verb]
        if not accepts(step[verb]):
            raise ValueError(f"step {number}: `{verb}` takes {takes}")
        extra = step.keys() - {verb} - OPTIONS.get(verb, set())
        if extra and verb != "tool":
            raise ValueError(f"step {number}: `{verb}` does not take `{min(extra)}`")
        keys = step.get("keys", []) if verb == "ticks" else []
        if not isinstance(keys, list) or not all(isinstance(key, str) for key in keys):
            raise ValueError(f"step {number}: `keys` takes a list of key names")
        if verb == "replay" and not isinstance(step.get("hashes", False), bool):
            raise ValueError(f"step {number}: `hashes` takes true or false")
        started = step[verb] if verb == "play" else started or verb in ("record", "replay")
        if not started and (verb in ("ticks", "restart") or verb == "expect" and "role" in step[verb]):
            raise ValueError(f'step {number}: `{verb}` needs {{"play": true}} before it')
    return script


class Playtest:
    """Executes script steps over IPC. A failed step raises ValueError."""

    def __init__(self, steps: list[dict[str, Any]], ask: Ask) -> None:
        self.ask = ask
        self.ticks = 0
        self.roles = sorted({step["expect"]["role"] for step in steps if "role" in step.get("expect", ())})
        self.start: dict[str, list[float]] = {}

    def send(self, tool: str, **arguments: Any) -> dict[str, Any]:
        reply = self.ask({"tool": tool, **arguments})
        if not reply.get("ok"):
            detail = f" ({reply['detail']})" if reply.get("detail") else ""
            raise ValueError(f"the editor refused {tool}: {reply.get('error')}{detail}")
        return reply

    def position(self, role: str) -> list[float]:
        found = self.send("play_state", role=role)["roles"]
        if not found:
            raise ValueError(f"no entity is bound to role `{role}`. Bind one before Play with "
                             f'{{"tool": "bind_role", "entity_id": 3, "role": "{role}"}}')
        if None in found[0]["position"]:
            raise ValueError(f"`{role}` has no finite position")
        return found[0]["position"]

    def begin(self, tool: str = "play_toggle", **arguments: Any) -> None:
        """Starts Play paused at tick 0 and records the start position of every role in the script."""
        self.send(tool, **arguments, paused=True)
        self.start = {role: self.position(role) for role in self.roles}

    def stop(self) -> None:
        """Stops Play. The reply has a detail when the editor could not write the recording."""
        if detail := self.send("play_stop").get("detail"):
            raise ValueError(f"play_stop: {detail}")

    def replay(self, name: str, hashes: bool) -> None:
        """Plays a recording to its end, where the editor pauses. Fails after STALL_S without a tick."""
        self.begin("play_replay", name=name, check=hashes)
        self.send("play_toggle")
        ran, deadline = -1, 0.0
        while (tape := self.send("play_state")["tape"])["mode"] == "replaying":
            if tape["ticks"] != ran:
                ran, deadline = tape["ticks"], time.monotonic() + STALL_S
            elif time.monotonic() > deadline:
                break
            time.sleep(0.01)
        self.ticks += tape["ticks"]
        if tape["mode"] != "replayed":
            problem = {"diverged": "differs", "replaying": "stalled"}.get(tape["mode"], "ended early")
            raise ValueError(f"the replay of `{name}` {problem} at tick {tape['ticks']}")

    def expect(self, role: str = "", axis: str = "x", delta: float = 0.0, tolerance: float = 0.01, errors: int | None = None) -> None:
        if role:
            at = AXES.index(axis)
            moved = self.position(role)[at] - self.start[role][at]
            if abs(moved - delta) > tolerance:
                raise ValueError(f"`{role}` moved {moved:.4f} along {axis}, expected {delta:.4f} +/- {tolerance}")
        if errors is not None:
            logged = self.send("play_state")["error_count"]
            if logged != errors:
                raise ValueError(f"the editor logged {logged} errors, expected {errors}")

    def capture(self, path: Path) -> None:
        shot = _capture_path(self.send("capture_viewport", scope="viewport", max_w=640)["path"])
        try:
            image = _parse_ppm_p6(shot)
        finally:
            shot.unlink()
        _write_png_rgb(path, *image)

    def run(self, step: dict[str, Any]) -> None:
        if "ticks" in step:
            for done in range(0, step["ticks"], MAX_TICKS):
                reply = advance_play(self.ask, min(MAX_TICKS, step["ticks"] - done), step.get("keys", ()))
                if not reply.get("ok"):
                    raise ValueError(f"play_step failed: {reply.get('error')}")
            self.ticks += step["ticks"]
        elif "expect" in step:
            self.expect(**step["expect"])
        elif "replay" in step:
            self.replay(step["replay"], step.get("hashes", False))
        elif "record" in step:
            self.begin("play_record", name=step["record"])
        elif "capture" in step:
            self.capture(Path(step["capture"]))
        elif "tool" in step:
            self.send(**step)
        elif "restart" in step:
            for _ in range(step["restart"]):
                self.stop()
                self.begin()
        elif step["play"]:
            self.begin()
        else:
            self.stop()


def _last_problem(log: Path) -> str:
    """The last `error:` or `LEAK` line of a host log, else its last line."""
    lines = log.read_text(encoding="utf-8", errors="replace").splitlines() or [""]
    return next((line for line in reversed(lines) if line.startswith(("error:", "LEAK"))), lines[-1])


@contextmanager
def _editor(command: list[str], env: dict[str, str], folder: Path) -> Iterator[Ask]:
    """Runs a headless Workbench. Raises ValueError if it crashes, stops responding or exits with an error or a page leak."""
    sock, log = folder / "ai.sock", folder / "host.log"

    def ask(request: dict[str, Any]) -> dict[str, Any]:
        problem: object = "it closed the connection"
        try:
            reply = _ipc_request(str(sock), request, timeout_s=10.0)
            if reply.get("error") != "empty_ipc_reply":
                return reply
        except (OSError, SystemExit) as error:
            problem = error
        try:
            code = host.wait(1)
        except subprocess.TimeoutExpired:
            raise ValueError(f"the editor does not respond: {problem}") from None
        raise ValueError(f"the editor exited with code {code}. {_last_problem(log)}")

    command = [*command, "--ai-ipc", str(sock)]
    env = {**env, **HOST_ENV, "XDG_RUNTIME_DIR": str(folder)}
    with log.open("wb") as out, subprocess.Popen(command, cwd=folder, env=env, stdout=out, stderr=out) as host:
        try:
            deadline = time.monotonic() + START_S
            # Pipeline creation in the first frame can outlast the tool timeout of the editor.
            while not sock.exists() or ask({"tool": "play_state"}).get("error") == "editor_tool_timeout":
                if host.poll() is not None or time.monotonic() > deadline:
                    raise ValueError(f"the editor did not start. {_last_problem(log)}")
                time.sleep(0.02)
            yield ask
            host.terminate()
            if host.wait(END_S):
                raise ValueError(f"the editor exited with code {host.returncode}. {_last_problem(log)}")
        finally:
            host.kill()


def wait_for_play_state(ask: Ask) -> None:
    """Waits for three answers in a row. Lavapipe compiles shaders on the first frames, which can outlast the 3 s tool timeout."""
    deadline = time.monotonic() + START_S
    while not all(ask({"tool": "play_state"}).get("ok") for _ in range(3)):
        if time.monotonic() > deadline:
            raise ValueError("the editor did not answer play_state")
        time.sleep(0.1)


def _play(script: dict[str, Any], ask: Ask, result: dict[str, Any]) -> None:
    """Runs the script and records its progress in `result`, with the newest Console lines after a failure."""
    test = Playtest(script["steps"], ask)
    where = ""
    try:
        status = test.send("play_state")["systems_status"]
        if status != "Systems ready":
            raise ValueError(f"the editor did not load the project: {status}")
        if "scene" in script:
            test.send("load_scene", name=script["scene"])
        for number, step in enumerate(script["steps"], 1):
            where = f"step {number}: "
            test.run(step)
            result["passed"] = number
    except (OSError, ValueError) as error:
        with suppress(ValueError):
            result["console"] = ask({"tool": "read_log"}).get("lines", [])
        raise ValueError(f"{where}{error}") from None
    finally:
        result["ticks"] = test.ticks


def playtest(
    path: Path, project: Path, launch: Callable[[Path, list[str]], tuple[list[str], dict[str, str]]], as_json: bool,
) -> int:
    """Builds a project, runs a script against it and prints the result. `launch` returns the Workbench command.

    The editor opens symlinks to the project files, and the host refuses to write through them.
    """
    result: dict[str, Any] = {"schema": 1, "ok": False, "steps": 0, "passed": 0, "ticks": 0, "error": "", "diagnostics": [], "console": []}
    try:
        if sys.platform != "linux":
            raise ValueError("`malphas playtest` needs Linux, the only host with an IPC socket")
        script = load_script(path)
        result["steps"] = len(script["steps"])
        build = build_systems(project)
        result["diagnostics"] = build.diagnostics
        if not build.library:
            raise ValueError("the project systems do not compile")
        with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
            game = Path(directory) / "game"
            game.mkdir()
            for file in project.iterdir():
                if file.suffix != ".recovery":  # A copy left by another session opens a restore prompt.
                    (game / file.name).symlink_to(file)
            command, env = launch(game, list(HOST_OPTIONS))
            with _editor(_with_systems(command, build.library), env, Path(directory)) as ask:
                _play(script, ask, result)
        result["ok"] = True
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        result["error"] = str(error)
        print(f"error: {error}", file=sys.stderr)
        for line in result["console"]:
            print(f"  Console {line['level']}: {line['text']}", file=sys.stderr)
    if as_json:
        print(json.dumps(result))
    elif result["ok"]:
        print(f"PASS {path.name} | {result['steps']} steps, {result['ticks']} ticks")
    return int(not result["ok"])
