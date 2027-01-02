"""Compare packaged worker timings, with an optional disposable mounted target."""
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
import time


def profile(home, target):
    conf = home / "Library/Application Support/PSync"
    conf.mkdir(parents=True)
    library = home / "native.dylib"
    subprocess.run(["clang", "-dynamiclib", "mac.m", "-framework", "Foundation",
                    "-o", library], check=True)
    native = ctypes.CDLL(str(library))

    def root(path):
        raw = bytes(path)
        identity = ctypes.create_string_buffer(32)
        assert native.ps_identity(raw, len(raw), identity, 32)
        return dict(path=str(path), id=identity.raw.hex())

    source = home / "Source"
    source.mkdir()
    count = 64
    for i in range(count):
        data = os.urandom(512 * 1024)
        for base in (source, target):
            (base / f"{i}.raw").write_bytes(data)
    job = dict(source=root(source), targets=[root(target)], approved=True)
    mapping = json.dumps([job], separators=(",", ":")).encode()
    (conf / "jobs.json").write_bytes(mapping)
    expected = base64.b64encode(hashlib.sha256(mapping).digest())
    (conf / "incremental").write_text("on")
    for label in ("first", "repeat", "repeat", "explicit full"):
        mode = "0" if label == "explicit full" else "1"
        parent, child = socket.socketpair(type=socket.SOCK_DGRAM)
        parent.settimeout(0.02)
        start = time.monotonic()
        verify = None
        with parent, child, (conf / "window.lock").open("w") as lock:
            proc = subprocess.Popen(["dist/PSync.app/Contents/MacOS/PSync", "--worker",
                                     mode, str(os.getpid()), expected], stdin=lock,
                                    stdout=child, env=dict(os.environ, HOME=str(home)))
            try:
                while proc.poll() is None:
                    assert time.monotonic() - start < 120
                    try:
                        packet = parent.recv(4096)
                    except socket.timeout:
                        continue
                    if struct.unpack_from("=IHH6Qi", packet)[-1] == 2 and verify is None:
                        verify = time.monotonic()
                assert proc.returncode == 0
            finally:
                if proc.poll() is None:
                    proc.kill()
                proc.wait()
        end = time.monotonic()
        report = json.loads((conf / f"report-{os.getpid()}.json").read_bytes())
        assert not report["incomplete"] and not report["copied"]
        d = report["summaries"][0]["destinations"][0]
        assert d["verified"] + d["cached"] == count
        if mode == "0":
            assert d["verified"] == count
        print(f"{label}: total {end-start:.3f}s, inventory {(verify or end)-start:.3f}s, "
              f"final checks {end-(verify or end):.3f}s, {d['cached']} unchanged, "
              f"{(2*count-report['reused'])/2:g} MiB hashed")


with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory(
        dir=sys.argv[1] if len(sys.argv) > 1 else None, prefix=".psync-profile-") as dest:
    profile(Path(tmp).resolve(), Path(dest).resolve())
