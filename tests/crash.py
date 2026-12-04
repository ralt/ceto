#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Local SIGKILL regression: process crashes, not power-loss simulation."""
import json
import os
from pathlib import Path
import selectors
import subprocess
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "artifacts" / "crash" / uuid.uuid4().hex
FIXTURES.mkdir(parents=True)
ENV = {**os.environ, "XDG_CACHE_HOME": os.environ.get("CETO_LISP_CACHE", "/tmp/ceto-lisp-cache")}
REPORT = {"kind": "process-SIGKILL", "passed": False, "cases": []}


def command(mode, directory, point):
    return ["sbcl", "--noinform", "--no-sysinit", "--no-userinit", "--disable-debugger", "--script",
            "tests/crash-worker.lisp", mode, str(directory) + "/", point]


def run(mode, directory, point):
    result = subprocess.run(command(mode, directory, point), cwd=ROOT, env=ENV,
                            capture_output=True, timeout=30)
    (directory / f"{mode}.log").write_bytes(result.stdout + result.stderr)
    if result.returncode:
        raise RuntimeError(f"{mode} failed; see {directory}")
    return result.stdout


def interrupt(mode, directory, point, while_locked=None):
    with (directory / "killed-stderr.log").open("wb") as log:
        child = subprocess.Popen(command(mode, directory, point), cwd=ROOT, env=ENV,
                                 stdout=subprocess.PIPE, stderr=log)
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(child.stdout, selectors.EVENT_READ)
                deadline = time.monotonic() + 30
                output = b""
                while b"READY\n" not in output:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not selector.select(remaining):
                        raise TimeoutError(f"Boundary {point} not reached: {directory}")
                    chunk = os.read(child.stdout.fileno(), 4096)
                    if not chunk:
                        raise RuntimeError(f"Worker exited before {point}: {directory}")
                    output += chunk
                (directory / "killed-stdout.log").write_bytes(output)
            if while_locked:
                while_locked()
        finally:
            child.kill()
            child.wait(timeout=10)
            child.stdout.close()
        assert child.returncode == -9


try:
    for point in ("partial-tail", "journal-synced", "metadata-synced",
                  "metadata-renamed", "directory-synced", "acknowledged"):
        directory = FIXTURES / point
        directory.mkdir()
        run("prepare", directory, point)
        interrupt("interrupt", directory, point)
        assert b"VERIFIED" in run("verify", directory, point)
        REPORT["cases"].append({"point": point, "passed": True})
    directory = FIXTURES / "cross-process-lock"
    directory.mkdir()
    run("prepare", directory, "partial-tail")
    interrupt("hold-lock", directory, "partial-tail",
              lambda: run("probe-lock", directory, "partial-tail"))
    assert b"VERIFIED" in run("verify", directory, "partial-tail")
    REPORT["cases"].append({"point": "lock-exclusion-and-release-on-kill", "passed": True})
    for point in ("write-appended", "overlay-published", "accepted", "journal-synced", "acknowledged"):
        directory = FIXTURES / f"session-{point}"
        directory.mkdir()
        run("session-prepare", directory, point)
        interrupt("session-interrupt", directory, point)
        assert b"VERIFIED" in run("session-verify", directory, point)
        REPORT["cases"].append({"point": f"dirty-session-{point}", "passed": True})
    REPORT["passed"] = True
    print(f"PASS: {len(REPORT['cases'])} process-kill cases; fixtures retained: {FIXTURES}")
finally:
    (FIXTURES / "report.json").write_text(json.dumps(REPORT, indent=2) + "\n")
