#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Userspace NBD conformance and direct-cache integration; no kernel devices touched."""
import ctypes as C
import ctypes.util
import json
import os
from pathlib import Path
import random
import re
import select
import socket
import struct
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
RUN = ROOT / "artifacts/nbd" / uuid.uuid4().hex
RUN.mkdir(parents=True)
WORKERS = []
REPORT = {"seed": 20261204, "passed": [], "fixtures": str(RUN)}


def passed(name):
    REPORT["passed"].append(name)
    (RUN / "report.json").write_text(json.dumps(REPORT, indent=2) + "\n")
    print("PASS:", name, flush=True)


class Worker:
    def __init__(self, name, budget=64 * 1024 * 1024, sector=4096):
        self.directory = RUN / name
        self.directory.mkdir(exist_ok=True)
        self.socket_dir = Path(tempfile.mkdtemp(prefix="ceto-nbd-"))
        self.path = self.socket_dir / "disk.sock"
        self.log = (self.directory / "worker.log").open("a")
        self.proc = subprocess.Popen(
            ["sbcl", "--noinform", "--no-sysinit", "--no-userinit", "--disable-debugger",
             "--script", "tests/nbd-worker.lisp", str(self.directory) + "/", str(self.path), str(budget), str(sector)],
            cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log,
            text=True, bufsize=1,
        )
        WORKERS.append(self)
        (self.directory / "worker.pid").write_text(str(self.proc.pid) + "\n")
        assert self.line() == "READY"
        assert self.path.stat().st_mode & 0o777 == 0o600

    def line(self):
        assert select.select([self.proc.stdout], [], [], 30)[0], "worker control timeout"
        line = self.proc.stdout.readline().strip()
        self.log.write("CONTROL " + line + "\n")
        self.log.flush()
        assert line, f"worker exited: {self.directory / 'worker.log'}"
        return line

    def command(self, value):
        self.proc.stdin.write(value + "\n")
        self.proc.stdin.flush()
        return self.line()

    def state(self):
        text = self.command("state")
        return {key.lower(): (int(value) if value.isdigit() else value)
                for key, value in re.findall(r":([A-Z-]+)\s+(NIL|T|[0-9]+)", text)}

    def await_state(self, predicate):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            state = self.state()
            if predicate(state):
                return state
            time.sleep(0.01)  # Test observer only; service admission uses conditions.
        raise AssertionError(f"state timeout: {state}")

    def stop(self, replacement=None):
        assert self.command("stop") == "STOPPED"
        assert self.proc.wait(timeout=10) == 0
        if replacement is None:
            assert not self.path.exists()
        else:
            assert self.path.read_bytes() == replacement
            self.path.unlink()  # Exact replacement created by this test.
        self.socket_dir.rmdir()
        self.log.close()

    def kill(self):
        self.proc.kill()
        self.proc.wait(timeout=10)
        # SIGKILL leaves exactly this worker's owned socket behind.
        self.path.unlink()
        self.socket_dir.rmdir()
        self.log.close()


def exact(sock, count):
    data = bytearray()
    while len(data) < count:
        part = sock.recv(count - len(data))
        if not part:
            raise EOFError("connection closed")
        data.extend(part)
    return bytes(data)


class Raw:
    def __init__(self, path, negotiate=True):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(10)
        self.sock.connect(str(path))
        assert struct.unpack(">QQH", exact(self.sock, 18)) == (0x4e42444d41474943, 0x49484156454f5054, 3)
        self.sock.sendall(struct.pack(">I", 3))
        if negotiate:
            self.go()

    def option(self, kind, payload=b""):
        self.sock.sendall(struct.pack(">QII", 0x49484156454f5054, kind, len(payload)) + payload)
        replies = []
        while True:
            magic, option, reply, length = struct.unpack(">QIII", exact(self.sock, 20))
            assert magic == 0x3e889045565a9 and option == kind and length <= 4096
            data = exact(self.sock, length)
            replies.append((reply, data))
            if reply == 1 or reply & 0x80000000:
                return replies

    def go(self):
        replies = self.option(7, struct.pack(">IH", 0, 1) + struct.pack(">H", 3))
        assert replies == [(3, struct.pack(">HQH", 0, 1048576, 5)),
                           (3, struct.pack(">HIII", 3, 4096, 4096, 1048576)), (1, b"")]

    def send(self, kind, cookie, offset=0, length=0, flags=0, payload=b""):
        self.sock.sendall(struct.pack(">IHHQQI", 0x25609513, flags, kind, cookie, offset, length) + payload)

    def reply(self, length=0):
        magic, errno, cookie = struct.unpack(">IIQ", exact(self.sock, 16))
        assert magic == 0x67446698
        count = length(cookie) if callable(length) else length
        return cookie, errno, exact(self.sock, count) if errno == 0 else b""

    def close(self):
        self.sock.close()


class LibNBD:
    def __init__(self):
        path = os.environ.get("CETO_LIBNBD") or ctypes.util.find_library("nbd")
        if not path:
            raise RuntimeError("Install libnbd0 or set CETO_LIBNBD to libnbd.so.0")
        self.lib = C.CDLL(path)
        def bind(name, result, *args):
            fn = getattr(self.lib, "nbd_" + name)
            fn.restype, fn.argtypes = result, list(args)
            setattr(self, name, fn)
        bind("create", C.c_void_p)
        bind("get_error", C.c_char_p)
        bind("close", None, C.c_void_p)
        bind("get_version", C.c_char_p, C.c_void_p)
        for name in ("can_flush", "can_fua"):
            bind(name, C.c_int, C.c_void_p)
        bind("get_size", C.c_int64, C.c_void_p)
        bind("get_block_size", C.c_int64, C.c_void_p, C.c_int)
        bind("set_export_name", C.c_int, C.c_void_p, C.c_char_p)
        bind("connect_unix", C.c_int, C.c_void_p, C.c_char_p)
        for name in ("pread", "pwrite"):
            bind(name, C.c_int, C.c_void_p, C.c_void_p, C.c_size_t, C.c_uint64, C.c_uint32)
        for name in ("flush", "shutdown"):
            bind(name, C.c_int, C.c_void_p, C.c_uint32)

    def check(self, result):
        if result < 0:
            raise AssertionError(self.get_error().decode())
        return result

    def connect(self, path):
        handle = self.create()
        assert handle
        self.check(self.set_export_name(handle, b"ceto"))
        self.check(self.connect_unix(handle, os.fsencode(path)))
        return handle

    def read(self, handle, offset, length):
        buffer = C.create_string_buffer(length)
        self.check(self.pread(handle, buffer, length, offset, 0))
        return buffer.raw

    def write(self, handle, offset, data):
        buffer = C.create_string_buffer(data)
        self.check(self.pwrite(handle, buffer, len(data), offset, 0))

    def disconnect(self, handle):
        self.check(self.shutdown(handle, 0))
        self.close(handle)


def main():
    lib = LibNBD()
    worker = Worker("libnbd")
    handle = lib.connect(worker.path)
    REPORT["libnbd"] = lib.get_version(handle).decode()
    assert lib.get_size(handle) == 1048576 and lib.can_flush(handle) == 1 and lib.can_fua(handle) == 0
    assert [lib.get_block_size(handle, n) for n in (0, 1, 2)] == [4096, 4096, 1048576]
    model = bytearray(1048576)
    rng = random.Random(REPORT["seed"])
    for number in range(600):
        offset = rng.randrange(256) * 4096
        data = rng.randbytes(4096)
        lib.write(handle, offset, data)
        model[offset:offset + 4096] = data
        if number % 11 == 0:
            lib.check(lib.flush(handle, 0))
        if number % 7 == 0:
            start = rng.randrange(256) * 4096
            assert lib.read(handle, start, 4096) == model[start:start + 4096]
    lib.check(lib.flush(handle, 0))
    assert lib.read(handle, 0, len(model)) == model
    (worker.directory / "expected.bin").write_bytes(model)
    passed("libnbd negotiation, seeded 600-write byte model and local flush")
    lib.disconnect(handle)
    worker.kill()
    worker = Worker("libnbd")
    handle = lib.connect(worker.path)
    assert lib.read(handle, 0, len(model)) == model
    lib.disconnect(handle)
    worker.stop()
    passed("acknowledged NBD flush survives SIGKILL and same-cache session recovery")

    worker = Worker("geometry-512", sector=512)
    handle = lib.connect(worker.path)
    assert [lib.get_block_size(handle, n) for n in (0, 1, 2)] == [512, 4096, 1048576]
    data = rng.randbytes(512)
    lib.write(handle, 512, data)
    lib.check(lib.flush(handle, 0))
    assert lib.read(handle, 512, 512) == data
    lib.disconnect(handle)
    worker.stop()
    passed("libnbd negotiates persisted 512-byte geometry independently of preferred and maximum request sizes")

    worker = Worker("admission", 65536)
    client = Raw(worker.path)
    first, second = b"A" * 4096, b"B" * 4096
    client.send(1, 1, 0, 4096, payload=first)
    assert client.reply() == (1, 0, b"")
    client.send(1, 2, 65536, 4096, payload=second)
    worker.await_state(lambda state: state.get("waiting-for-capacity") == "T")
    client.send(0, 3, 0, 4096)
    client.send(3, 4)
    replies = {}
    for _ in range(2):
        cookie, errno, data = client.reply(lambda cookie: 4096 if cookie == 3 else 0)
        replies[cookie] = (errno, data)
    assert replies[3] == (0, first) and replies[4] == (0, b"")
    assert worker.command("limits 1048576 65536") == "OK"
    assert client.reply() == (2, 0, b"")
    client.send(0, 5, 65536, 4096)
    assert client.reply(4096) == (5, 0, second)
    client.close()
    worker.stop()
    passed("dirty-space limit pauses WRITE while READ/FLUSH progress; live limit change resumes it")

    worker = Worker("chunk-publication", 65536)
    client = Raw(worker.path)
    client.send(1, 1, 0, 4096, payload=first)
    assert client.reply() == (1, 0, b"")
    client.send(3, 2)
    assert client.reply() == (2, 0, b"")
    client.send(1, 3, 65536, 4096, payload=second)
    worker.await_state(lambda state: state.get("waiting-for-capacity") == "T")
    assert worker.command("publish") == "OK"
    # Reclamation itself must wake admission; no limit change or manual nudge.
    assert client.reply() == (3, 0, b"")
    client.send(0, 4, 0, 69632)
    assert client.reply(69632) == (4, 0, first + bytes(61440) + second)
    client.close()
    worker.stop()
    passed("chunk publication releases dirty capacity, wakes WRITE admission and serves mixed remote/local reads")

    worker = Worker("bounds", 0)
    client = Raw(worker.path)
    for cookie in range(8):
        client.send(1, cookie, 0, 4096, payload=first)
    state = worker.await_state(lambda state: state.get("queued-writes") == 8)
    assert state["queued-write-bytes"] == 32768 and state["peak-writes"] == 8
    # Ninth header reaches reservation, but no ninth payload is allocated.
    client.send(1, 9, 0, 4096, payload=first)
    assert worker.command("limits 1048576 65536") == "OK"
    assert {client.reply()[0] for _ in range(9)} == set(range(8)) | {9}
    state = worker.state()
    assert state["peak-writes"] == 8 and state["peak-write-bytes"] <= 32768
    client.close()
    worker.stop()
    passed("write queue includes blocked worker and stays within eight payload reservations")

    worker = Worker("slow-read")
    client = Raw(worker.path)
    assert worker.command("slow") == "OK"
    client.send(0, 10, 0, 4096)
    deadline = time.monotonic() + 10
    while worker.command("entered") != "ENTERED":
        assert time.monotonic() < deadline
        time.sleep(0.01)
    for cookie in range(13, 16):
        client.send(0, cookie, (cookie - 12) * 4096, 4096)
    worker.await_state(lambda state: state.get("queued-reads") == 4)
    client.send(1, 11, 0, 4096, payload=first)
    assert client.reply() == (11, 0, b"")
    client.send(3, 12)
    assert client.reply() == (12, 0, b"")
    assert worker.command("release 4") == "OK"
    assert client.reply(4096) == (10, 0, b"\0" * 4096)
    for cookie in range(13, 16):
        assert client.reply(4096) == (cookie, 0, b"\0" * 4096)
    assert worker.state()["peak-reads"] == 4
    client.close()
    worker.stop()
    passed("slow backing READ does not occupy WRITE admission or FLUSH; captured read view stays coherent")

    worker = Worker("malformed")
    client = Raw(worker.path, negotiate=False)
    assert worker.command("existing-path") == "PROTECTED"
    assert client.option(3) == [(2, struct.pack(">I", 4) + b"ceto"), (1, b"")]
    assert client.option(999)[-1][0] == 0x80000001
    assert client.option(7, struct.pack(">IH", 0, 65535))[-1][0] == 0x80000003
    assert client.option(7, struct.pack(">IH", 0, 0))[-1][0] == 0x80000008
    assert client.option(7, struct.pack(">I", 4000))[-1][0] == 0x80000003
    assert client.option(7, struct.pack(">IH", 0, 2) + struct.pack(">HH", 3, 3))[-1][0] == 0x80000003
    assert client.option(6, struct.pack(">I", 3) + b"bad" + struct.pack(">H", 0))[-1][0] == 0x80000006
    client.go()
    for flags, offset, length, error in [(1, 0, 4096, 22), (0, 1, 4096, 22), (0, 1048576, 4096, 28)]:
        client.send(1, 0xffffffffffffffff, offset, length, flags, first)
        assert client.reply() == (0xffffffffffffffff, error, b"")
    client.send(99, 99)
    assert client.reply() == (99, 22, b"")
    client.send(1, 42, 0, 4096, payload=second)
    assert client.reply() == (42, 0, b"")
    client.send(0, 43, 0, 4096)
    assert client.reply(4096) == (43, 0, second)
    client.close()
    worker.stop()
    passed("bounded option parsing, unknown features, invalid WRITE draining and 64-bit cookies")

    worker = Worker("truncated")
    client = Raw(worker.path)
    client.send(1, 1, 0, 4096, payload=b"partial")
    client.sock.shutdown(socket.SHUT_WR)
    assert client.sock.recv(16) == b""
    client.close()
    client = Raw(worker.path)
    client.send(0, 2, 0, 4096)
    assert client.reply(4096) == (2, 0, b"\0" * 4096)
    client.send(0, 3, 0, 1048577)
    assert client.sock.recv(16) == b""
    client.close()
    worker.stop()
    passed("truncated WRITE is never admitted; oversized request closes before payload allocation")

    worker = Worker("option-bounds")
    client = Raw(worker.path, negotiate=False)
    client.sock.sendall(struct.pack(">QII", 0x49484156454f5054, 7, 0xffffffff))
    assert client.sock.recv(16) == b""
    client.close()
    client = Raw(worker.path, negotiate=False)
    assert client.option(2) == [(1, b"")]
    assert client.sock.recv(16) == b""
    client.close()
    client = Raw(worker.path, negotiate=False)
    client.sock.sendall(struct.pack(">QII", 0x49484156454f5054, 1, 0))
    assert client.sock.recv(16) == b""
    client.close()
    worker.stop()
    passed("oversized option rejected before allocation; ABORT acknowledged; legacy export refused")

    worker = Worker("index-admission")
    client = Raw(worker.path)
    assert worker.command("limits 1048576 1") == "OK"
    client.send(1, 1, 0, 4096, payload=first)
    assert client.reply() == (1, 0, b"")
    client.send(1, 2, 4096, 4096, payload=second)
    worker.await_state(lambda state: state.get("waiting-for-capacity") == "T")
    client.send(3, 3)
    assert client.reply() == (3, 0, b"")
    assert worker.command("limits 1048576 2") == "OK"
    assert client.reply() == (2, 0, b"")
    client.close()
    worker.stop()
    passed("independent index budget backpressures writes and resumes only after an explicit RAM policy change")

    worker = Worker("flush-fault")
    client = Raw(worker.path)
    client.send(1, 1, 0, 4096, payload=first)
    assert client.reply() == (1, 0, b"")
    assert worker.command("fault") == "OK"
    client.send(3, 2)
    assert client.reply() == (2, 5, b"")
    client.send(1, 3, 4096, 4096, payload=second)
    assert client.reply() == (3, 5, b"")
    client.send(0, 4, 0, 4096)
    assert client.reply() == (4, 5, b"")
    client.close()
    worker.stop()
    passed("flush persistence failure returns EIO and poisons later session I/O")

    worker = Worker("corruption")
    client = Raw(worker.path)
    client.send(1, 1, 0, 4096, payload=first)
    assert client.reply() == (1, 0, b"")
    client.send(3, 2)
    assert client.reply() == (2, 0, b"")
    with (worker.directory / "cache-device.raw").open("r+b", buffering=0) as stream:
        stream.seek(4096 + 24)
        value = stream.read(1)
        stream.seek(4096 + 24)
        stream.write(bytes([value[0] ^ 1]))
    # Local reads use the trusted RAM mapping; mutations revalidate disk metadata.
    client.send(1, 3, 0, 4096, payload=second)
    assert client.reply() == (3, 5, b"")
    client.send(0, 4, 0, 4096)
    assert client.reply() == (4, 5, b"")
    client.close()
    worker.stop()
    passed("damaged cache mapping rejects writes and poisons subsequent IO")

    worker = Worker("stop-blocked", 0)
    client = Raw(worker.path)
    client.send(1, 1, 0, 4096, payload=first)
    worker.await_state(lambda state: state.get("waiting-for-capacity") == "T")
    worker.stop()
    assert client.sock.recv(16) == b""
    client.close()
    passed("stop wakes capacity waiters and closes active socket without implicit flush")
    worker = Worker("replaced-socket")
    worker.path.unlink()
    worker.path.write_bytes(b"test-created replacement")
    worker.stop(replacement=b"test-created replacement")
    passed("listener stop preserves a replacement file at its former socket path")
    print(f"PASS: {len(REPORT['passed'])} NBD cases; fixtures retained: {RUN}")


if __name__ == "__main__":
    try:
        main()
    except BaseException as error:
        REPORT["failure"] = repr(error)
        (RUN / "report.json").write_text(json.dumps(REPORT, indent=2) + "\n")
        raise
    finally:
        for worker in WORKERS:
            if worker.proc.poll() is None:
                worker.proc.kill()
                worker.proc.wait(timeout=10)
                if worker.path.exists():
                    worker.path.unlink()
                worker.socket_dir.rmdir()
                worker.log.close()
