"""Run PSync against a fresh temporary home and a disposable destination.

Pass an existing mounted directory as the only argument. Only the newly
created child directory is used for testing. No user configuration is loaded.
"""
import ctypes
import base64
import hashlib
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
        assert json.loads(result["mapping"])[0]["targets"] == json.loads((conf / "jobs.json").read_text())[0]["targets"]
        (home / "expected").write_bytes(base64.b64encode(hashlib.sha256(result["mapping"].encode()).digest()))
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

    # Exercise restart with the persisted shape produced by Change & scan.
    child = dst / "Nested"
    child.mkdir()
    # The parent approved the old mapping, but the worker loads a different
    # approved target. It must refuse the entire operation before copying.
    (src / "race.txt").write_text("must not be copied")
    mapping.update(targets=[identify(native, child)])
    (config / "jobs.json").write_text(json.dumps([mapping]))
    with (config / "window.lock").open("rb") as lock:
        worker = subprocess.run(["dist/PSync.app/Contents/MacOS/PSync", "--worker", "2",
                                 str(os.getpid()), (home / "expected").read_text()],
                                env=dict(os.environ, HOME=str(home)), stdin=lock, timeout=10)
        assert worker.returncode == 9, worker.returncode
    assert not (dst / "race.txt").exists() and not any(child.iterdir())
    (src / "race.txt").unlink()
    mapping.update(targets=[identify(native, child)], approved=False)
    (config / "jobs.json").write_text(json.dumps([mapping]))
    pending = run(home, config, "Pending")
    assert pending["pending"] == 6 and pending["verified"] == 0
    assert not any(child.iterdir())
    mapping["approved"] = True
    (config / "jobs.json").write_text(json.dumps([mapping]))
    nested = run(home, config, "Verified")
    assert nested["copied"] == nested["verified"] == 6
    assert all((child / p.name).read_bytes() == p.read_bytes() for p in src.iterdir())
    assert (dst / "1.jpg").read_bytes() == b"independent edit"
    assert (dst / "other.jpg").read_bytes() == b"archive"
