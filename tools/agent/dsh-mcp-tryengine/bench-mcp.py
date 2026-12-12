#!/usr/bin/python3
"""MCP server that runs tools/bench.sh outside the agent sandbox.

The bash tool an agent gets is wrapped in bwrap with a minimal /dev, so Vulkan
inside it falls back to llvmpipe and every frame number is meaningless. This
server is spawned by the Harness itself as a plain child process: it sees
/dev/dri and the desktop session, so it is the only honest way for an agent to
measure the engine.

One tool, one job: run the benchmark with the flags of the day and hand back the
report. Protocol is MCP over stdio, newline-delimited JSON.
"""

import fcntl
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

NAME = "tryengine-bench"
VERSION = "1.0.0"
DEFAULT_TIMEOUT = 900.0
MAX_TIMEOUT = 3600.0
MAX_OUTPUT = 60000


def find_repo() -> Path:
    for parent in Path(__file__).resolve().parents:
        if (parent / "tools" / "bench.sh").is_file():
            return parent
    raise SystemExit(f"{NAME}: cannot find tools/bench.sh above {__file__}")


REPO = find_repo()
BENCH = REPO / "tools" / "bench.sh"


def describe_device() -> str:
    """Prove which device a run landed on: the sandbox has no /dev/dri at all."""
    drm = Path("/dev/dri")
    nodes = sorted(entry.name for entry in drm.glob("*")) if drm.is_dir() else []
    if not nodes:
        return "no /dev/dri — this process is sandboxed, the numbers are llvmpipe"
    line = "/dev/dri " + " ".join(nodes)
    smi = shutil.which("nvidia-smi")
    if smi:
        try:
            done = subprocess.run(
                [smi, "--query-gpu=name", "--format=csv,noheader"],
                capture_output=True, text=True, timeout=5,
            )
            gpu = done.stdout.strip().splitlines()
            if done.returncode == 0 and gpu:
                line += f" ({gpu[0].strip()})"
        except (OSError, subprocess.SubprocessError):
            pass
    return line


def run_bench(argv, timeout):
    started = time.monotonic()
    proc = subprocess.Popen(
        [str(BENCH), *argv],
        cwd=REPO,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    timed_out = False
    try:
        output, _ = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        os.killpg(proc.pid, signal.SIGKILL)
        output, _ = proc.communicate()
    return proc.returncode, output or "", time.monotonic() - started, timed_out


def acquire_lock():
    """Two runs at once share the GPU, so both numbers are junk. One at a time."""
    path = REPO / ".cache" / "bench-mcp.lock"
    path.parent.mkdir(parents=True, exist_ok=True)
    handle = path.open("w")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    return handle


def text_result(text, error=False):
    return {"content": [{"type": "text", "text": text}], "isError": error}


def bench(arguments):
    raw = arguments.get("args", [])
    if isinstance(raw, str) and raw.strip().startswith("["):
        # Some clients hand an array down as its JSON text; take it back apart.
        try:
            raw = json.loads(raw)
        except json.JSONDecodeError:
            return text_result(f"args is not a valid JSON array: {raw}", error=True)
    if isinstance(raw, str):
        argv = raw.split()
    elif isinstance(raw, list):
        argv = [str(item) for item in raw]
    else:
        return text_result("args must be a string or an array of strings", error=True)

    try:
        timeout = float(arguments.get("timeout_s", DEFAULT_TIMEOUT))
    except (TypeError, ValueError):
        return text_result("timeout_s must be a number of seconds", error=True)
    timeout = min(max(timeout, 10.0), MAX_TIMEOUT)

    command = " ".join(["tools/bench.sh", *argv])
    lock = acquire_lock()
    if lock is None:
        return text_result(f"$ {command}\nanother bench run is in progress, retry when it ends", error=True)
    try:
        code, output, elapsed, timed_out = run_bench(argv, timeout)
    finally:
        lock.close()

    if len(output) > MAX_OUTPUT:
        dropped = len(output) - MAX_OUTPUT
        output = f"... {dropped} characters dropped, keeping the tail ...\n" + output[-MAX_OUTPUT:]

    header = [f"$ {command}", f"machine: {describe_device()}"]
    if timed_out:
        header.append(f"killed after {timeout:.0f} s")
    else:
        header.append(f"exit: {code}  wall: {elapsed:.1f} s")
    return text_result("\n".join(header) + "\n\n" + output.rstrip(), error=timed_out or code != 0)


TOOLS = [
    {
        "name": "run",
        "description": (
            "Run tools/bench.sh on the real machine, outside the agent sandbox: this process sees "
            "/dev/dri and the desktop session, so the frame numbers come from the actual GPU "
            "instead of llvmpipe. `args` are bench.sh's own flags, exactly as they would be typed "
            "in a shell. The run rebuilds by default and a default run lasts ~20 s of wall clock "
            "plus the build. Returns the whole report plus the command, the device it ran on and "
            "the exit code; the reported fps is what a player would see."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "args": {
                    "type": ["array", "string"],
                    "items": {"type": "string"},
                    "description": (
                        "Flags for tools/bench.sh, as an array or a single string. Examples: "
                        "[\"--size\", \"1920x1080\", \"--offscreen\"]; "
                        "[\"--quick\"]; [\"--lights\", \"10\", \"--shadows\", \"false\"]; "
                        "[\"--repeats\", \"3\", \"--save\"]; [\"--sweep\", \"lights=0,10,24\"]."
                    ),
                },
                "timeout_s": {
                    "type": "number",
                    "description": "Kill the run after this many seconds. Default 900, clamped to 10..3600.",
                },
            },
            "additionalProperties": False,
        },
    }
]


def handle(request):
    method = request.get("method")
    request_id = request.get("id")
    if request_id is None:
        return None
    if method == "initialize":
        params = request.get("params") or {}
        return {
            "protocolVersion": params.get("protocolVersion", "2025-06-18"),
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": NAME, "version": VERSION},
        }
    if method == "tools/list":
        return {"tools": TOOLS}
    if method == "ping":
        return {}
    if method == "tools/call":
        params = request.get("params") or {}
        if params.get("name") != "run":
            raise LookupError(f"unknown tool: {params.get('name')}")
        return bench(params.get("arguments") or {})
    raise LookupError(f"unknown method: {method}")


def send(message):
    sys.stdout.write(json.dumps(message, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            request = json.loads(line)
        except json.JSONDecodeError:
            continue
        try:
            result = handle(request)
        except LookupError as error:
            if "id" in request:
                send({"jsonrpc": "2.0", "id": request["id"],
                      "error": {"code": -32601, "message": str(error)}})
            continue
        except Exception as error:  # a broken tool call must not kill the server
            if "id" in request:
                send({"jsonrpc": "2.0", "id": request["id"],
                      "result": text_result(f"{type(error).__name__}: {error}", error=True)})
            continue
        if result is not None:
            send({"jsonrpc": "2.0", "id": request["id"], "result": result})


if __name__ == "__main__":
    main()
