"""Run PSync against a fresh temporary home and a disposable destination.

Pass an existing mounted directory as the only argument. Only the newly
created child directory is used for testing. No user configuration is loaded.
"""
import ctypes
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def identify(lib, path):
    buf = ctypes.create_string_buffer(32)
    assert lib.ps_identity(bytes(path), len(bytes(path)), buf, 32)
    return {"path": str(path), "id": buf.raw.hex()}


def run(home, conf, expected):
    app = subprocess.Popen(["dist/PSync.app/Contents/MacOS/PSync"],
                           env=dict(os.environ, HOME=str(home)))
    try:
        try:
            app.wait(timeout=5)
            raise AssertionError(f"PSync exited with code {app.returncode}")
        except subprocess.TimeoutExpired:
            pass
        result = json.loads((conf / f"report-{app.pid}.json").read_text())
        latest = json.loads((conf / "history.json").read_text())["entries"][0]
        assert latest["status"] == expected, (latest, result["details"])
        destination = result["summaries"][0]["destinations"][0]
        assert latest["verified"] == destination["verified"]
        return destination
    finally:
        app.terminate()
        app.wait(timeout=5)


with tempfile.TemporaryDirectory() as work, tempfile.TemporaryDirectory(
        dir=sys.argv[1], prefix=".psync-session-") as remote:
    home = Path(work).resolve()
    dst = Path(remote).resolve()
    library = home / "native.dylib"
    subprocess.run(["clang", "-dynamiclib", "mac.m", "-framework", "Foundation",
                    "-framework", "AppKit", "-framework", "UserNotifications",
                    "-o", library], check=True)
    native = ctypes.CDLL(str(library))
    config = home / "Library/Application Support/PSync"
    config.mkdir(parents=True)
    src = home / "Photos"
    src.mkdir()
    for name in ("1.NEF", "1.on1", "1.xmp", "1.jpg", "2.jpg", "3.jpg"):
        (src / name).write_bytes(os.urandom(8192))
    mapping = dict(source=identify(native, src), targets=[identify(native, dst)], approved=True)
    (config / "jobs.json").write_text(json.dumps([mapping]))
    first = run(home, config, "Verified")
    assert first["copied"] == first["verified"] == 6
    assert all((dst / p.name).read_bytes() == p.read_bytes() for p in src.iterdir())
    assert all(row["status"] == "Identical" for row in first["rows"])
    (dst / "1.jpg").write_bytes(b"independent edit")
    (dst / "other.jpg").write_bytes(b"archive")
    second = run(home, config, "Different")
    assert second["copied"] == 0 and second["verified"] == 5
    assert second["different"] == second["extras"] == 1
    assert (dst / "1.jpg").read_bytes() == b"independent edit"
    assert (dst / "other.jpg").read_bytes() == b"archive"
    assert len(json.loads((config / "history.json").read_text())["entries"]) == 2
