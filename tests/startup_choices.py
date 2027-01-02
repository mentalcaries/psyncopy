"""Run from the repository root after packaging PSync 0.3.6."""
import ctypes
import fcntl
import json
import os
from pathlib import Path
import subprocess
import tempfile

from incremental import APP, identify, launch


def snapshot(config, src, dst):
    # Include metadata to detect even a rewrite with identical contents.
    paths = [config / "history.json", config / "inventory.bin",
             *config.glob("report-*.json"), src, dst, *src.rglob("*"), *dst.rglob("*")]
    state = {}
    for path in paths:
        stat = path.stat()
        state[path] = (stat.st_ino, stat.st_mtime_ns, stat.st_ctime_ns,
                       path.read_bytes() if path.is_file() else None)
    return state


def idle(config, env, src, dst, value):
    (config / "incremental").write_text(value)
    before = snapshot(config, src, dst)
    app = subprocess.Popen([APP], env=env)
    try:
        try:
            app.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass
        else:
            raise AssertionError((value, "unexpected exit", app.returncode))
        # A process that hasn't reached startup yet must not pass as idle.
        with (config / "window.lock").open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError((value, "window lock not held"))
        assert not (config / f"report-{app.pid}.json").exists(), value
        assert snapshot(config, src, dst) == before, value
    finally:
        app.terminate()
        app.wait(timeout=5)


def exercise(home):
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
    library = home / "native.dylib"
    subprocess.run(["clang", "-dynamiclib", "mac.m", "-framework", "Foundation",
                    "-framework", "AppKit", "-framework", "UserNotifications",
                    "-o", library], env=env, check=True)
    native = ctypes.CDLL(str(library))
    config = home / "Library/Application Support/PSync"
    config.mkdir(parents=True)
    preference = config / "incremental"
    app = subprocess.Popen([APP], env=env)
    try:
        try:
            app.wait(timeout=2)
        except subprocess.TimeoutExpired:
            pass
        assert app.poll() is None and preference.read_text() == "on"
        assert not list(config.glob("report-*.json"))
    finally:
        app.terminate()
        app.wait(timeout=5)
    inventory = config / "inventory.bin"
    src, dst = home / "Photos", home / "Backup"
    for root in (src, dst):
        root.mkdir()
        (root / "existing.jpg").write_bytes(b"portrait")
    job = dict(source=identify(native, src), targets=[identify(native, dst)], approved=True)
    jobs = config / "jobs.json"
    jobs.write_text(json.dumps([job]))

    def full(label):
        d, entry, stamps = launch(config, env, label)
        assert entry["status"] == "Verified" and entry["stamp"] in stamps.values(), entry
        assert d["verified"] == 1 and d["cached"] == d["copied"] == 0, d
        assert [row["status"] for row in d["rows"]] == ["Identical"], d
        return stamps

    preference.write_text("on")
    assert not inventory.exists()
    stamps = full("Check for changes without inventory")
    assert inventory.stat().st_size > 0
    d, entry, latest = launch(config, env, "Check for changes again")
    assert entry["status"] == "Unchanged" and latest == stamps, entry
    assert d["cached"] == 1 and d["verified"] == d["copied"] == 0, d
    assert [row["status"] for row in d["rows"]] == ["Unchanged"], d

    missing = src / "missing.jpg"
    missing.write_bytes(b"new photo")
    for value in ("manual", "invalid"):
        idle(config, env, src, dst, value)
    missing.unlink()

    # Exercise both full-scan choices with an existing, reusable inventory.
    preference.write_text("off")
    full("Verify all files")
    preference.write_text("on")
    launch(config, env, "seed legacy job inventory")
    assert inventory.stat().st_size > 0
    preference.unlink()
    full("existing job without startup preference")

    for value in ("on", "off"):
        preference.write_text(value)
        missing.write_bytes(b"new photo")
        target = dst / missing.name
        for approved, manual in ((False, False), (True, True), (True, False)):
            job.update(approved=approved, manual=manual)
            jobs.write_text(json.dumps([job]))
            d, entry, _ = launch(config, env, f"{value}: {approved=}, {manual=}")
            copy = approved and not manual
            assert entry["sync"] == copy, entry
            assert d["copied"] == int(copy) and d["pending"] == int(not copy), d
            if copy:
                assert target.read_bytes() == missing.read_bytes()
            else:
                assert entry["status"] == "Pending" and not target.exists(), entry
        target.unlink()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="psync-startup-choices-") as work:
        exercise(Path(work).resolve())
