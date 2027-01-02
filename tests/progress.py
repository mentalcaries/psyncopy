"""Packaged worker progress, optionally with a disposable second target on SMB."""
import array
import base64
import ctypes
import hashlib
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile


def run(home, remote):
    lib = home / "native.dylib"
    subprocess.run(["clang", "-dynamiclib", "mac.m", "-framework", "Foundation",
                    "-o", lib], check=True)
    native = ctypes.CDLL(str(lib))

    def root(path):
        path.mkdir()
        identity = ctypes.create_string_buffer(32)
        assert native.ps_identity(bytes(path), len(bytes(path)), identity, 32)
        return dict(path=str(path), id=identity.raw.hex())

    config = home / "Library/Application Support/PSync"
    config.mkdir(parents=True)
    job = dict(source=root(home / "source"),
               targets=[root(home / "disk"), root(remote / "second")], approved=True)
    data = json.dumps([job], separators=(",", ":")).encode()
    (config / "jobs.json").write_bytes(data)
    expected = base64.b64encode(hashlib.sha256(data).digest())
    size = 16 * 1024 * 1024
    for name in ("first.raw", "second.raw"):
        (home / "source" / name).write_bytes(os.urandom(size))
    parent, child = socket.socketpair(type=socket.SOCK_DGRAM)
    # Keep the short burst from empty local targets while Python parses samples.
    parent.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 256 * 1024)
    parent.settimeout(15)
    plan = None
    samples = []
    roots = set()
    with parent, child, (config / "window.lock").open("w") as lock:
        worker = subprocess.Popen(["dist/PSync.app/Contents/MacOS/PSync", "--worker",
                                   "2", str(os.getpid()), expected], stdin=lock, stdout=child,
                                  env=dict(os.environ, HOME=str(home)))
        try:
            while True:
                packet, ancillary, _, _ = parent.recvmsg(4096, socket.CMSG_SPACE(4))
                _, _, _, length, total, pos, completed, done, failed, phase = struct.unpack_from(
                    "=IHH6Qi", packet)
                folder, target = struct.unpack_from("=2Q", packet, struct.calcsize("=IHH6QiI5Q"))
                if phase == 0:
                    assert folder == 1 and target <= 2
                    roots.add(target)
                else:
                    assert folder == target == 0
                if ancillary:
                    fd = array.array("i", ancillary[0][2])[0]
                    plan = os.fdopen(fd, "rb")
                    rows = json.loads(os.pread(fd, length, 0))
                    assert [t["target"] for t in rows] == [0, 0, 1, 1]
                if pos:
                    assert total == 4 * size and not failed
                    assert (pos - 1) * size <= done <= pos * size
                    samples.append((done, phase))
                if completed == 4:
                    assert os.pread(plan.fileno(), 4, length) == b"\x01" * 4
                    break
            assert worker.wait(timeout=15) == 0
            assert roots == {0, 1, 2}, roots
            assert samples[-1] == (4 * size, 2)
            assert all(a[0] <= b[0] for a, b in zip(samples, samples[1:]))
            assert any(0 < d < 4 * size and p == 1 for d, p in samples)
            report = json.loads((config / f"report-{os.getpid()}.json").read_bytes())
            assert report["copied_bytes"] == report["planned_bytes"] == 4 * size
            assert not report["incomplete"], report
            print(len(samples), "monotonic transfer samples across four copies")
        finally:
            if plan:
                plan.close()
            if worker.poll() is None:
                worker.kill()
            worker.wait()


with tempfile.TemporaryDirectory() as local, tempfile.TemporaryDirectory(
        dir=sys.argv[1] if len(sys.argv) > 1 else None, prefix=".psync-progress-") as other:
    run(Path(local).resolve(), Path(other).resolve())
