"""Run from the repo root after packaging PSync. All roots are disposable."""
import ctypes
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


APP = "dist/PSync.app/Contents/MacOS/PSync"
MIB = 1024 * 1024


def identify(native, path):
    raw = bytes(path)
    buf = ctypes.create_string_buffer(32)
    assert native.ps_identity(raw, len(raw), buf, len(buf))
    return {"path": str(path), "id": buf.raw.hex()}


def sample_worker(parent):
    # Darwin rusage_info_v2: 16-byte UUID followed by 18 uint64_t fields.
    # Physical disk reads can be zero even on a full scan (filesystem cache).
    proc = ctypes.CDLL("/usr/lib/libproc.dylib")
    child = ctypes.c_int()
    usage = (ctypes.c_uint64 * 20)()
    peak = reads = samples = 0
    while True:
        if proc.proc_listchildpids(parent, ctypes.byref(child), ctypes.sizeof(child)) > 0:
            if proc.proc_pid_rusage(child.value, 2, usage) == 0:
                peak = max(peak, usage[8])  # ri_resident_size
                reads = max(reads, usage[18])  # ri_diskio_bytesread
                samples += 1
        yield samples, peak, reads


def launch(config, env, label, measure=False):
    history = config / "history.json"
    previous = json.loads(history.read_text())["entries"] if history.exists() else []
    start = time.monotonic()
    app = subprocess.Popen([APP], env=env)
    try:
        report = config / f"report-{app.pid}.json"
        monitor = sample_worker(app.pid)
        while time.monotonic() - start < 90:
            assert app.poll() is None, (label, app.returncode)
            if measure:
                samples, peak, reads = next(monitor)
            try:
                log = json.loads(history.read_text())
                if len(log["entries"]) == len(previous) + 1:
                    result = json.loads(report.read_text())
                    break
            except (FileNotFoundError, json.JSONDecodeError):
                pass  # The GUI may still be writing history.
            time.sleep(0.002 if measure else 0.02)
        else:
            raise AssertionError(f"{label}: timed out waiting for report and history")
        if measure:
            print(f"{label}: {time.monotonic() - start:.3f}s, {samples} worker samples,"
                  f" sampled peak RSS {peak / MIB:.1f} MiB, disk bytes read {reads}"
                  if samples else f"{label}: worker exited before sampling")
        assert log["entries"][1:] == previous
        latest = log["entries"][0]
        d = result["summaries"][0]["destinations"][0]
        assert latest["verified"] == d["verified"], (label, latest, d)
        assert latest["copied"] == d["copied"], (label, latest, d)
        assert d["complete"] and d["online"] and not result["incomplete"], (label, d)
        return d, latest, log["verified"]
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
    (config / "incremental").write_text("on")
    inventory = config / "inventory.bin"
    src, dst = home / "Photos", home / "Backup"
    files = {"a.jpg": b"original", "b.jpg": b"negative", "album/c.jpg": b"portrait"}
    for root in (src, dst):
        (root / "album").mkdir(parents=True)
        for name, data in files.items():
            (root / name).write_bytes(data)

    def map_to(target):
        job = dict(source=identify(native, src), targets=[identify(native, target)],
                   approved=True)
        (config / "jobs.json").write_text(json.dumps([job]))

    def run(label, measure=False):
        return launch(config, env, label, measure)

    def full(label, names, measure=False):
        d, entry, verified = run(label, measure)
        assert entry["status"] == "Verified", (label, entry)
        assert d["cached"] == d["copied"] == 0 and d["verified"] == len(names), d
        assert {r["rel"]: r["status"] for r in d["rows"]} == dict.fromkeys(names, "Identical")
        assert entry["stamp"] in verified.values()
        assert inventory.stat().st_size > 0
        return entry, verified

    def cached(label, names, prior, measure=False):
        first, stamps = prior
        # History timestamps have second precision. Make an accidental update visible.
        time.sleep(1.05)
        d, entry, verified = run(label, measure)
        assert entry["stamp"] != first["stamp"]
        assert entry["status"] == "Unchanged", entry
        assert verified == stamps, (stamps, verified)
        assert d["cached"] == len(names) and d["verified"] == d["copied"] == 0, d
        assert {r["rel"]: r["status"] for r in d["rows"]} == dict.fromkeys(names, "Unchanged")

    map_to(dst)
    prior = full("initial", files)
    cached("restart", files, prior)

    # Independently invalidate both sides of different cached pairs.
    (src / "a.jpg").write_bytes(b"modified")
    (dst / "b.jpg").write_bytes(b"archived")
    d, entry, verified = run("same-size edits")
    assert entry["status"] == "Different" and verified == prior[1], entry
    assert d["different"] == 2 and d["copied"] == 0, d
    assert {r["rel"] for r in d["rows"] if r["status"] == "Different"} == {"a.jpg", "b.jpg"}
    assert (dst / "a.jpg").read_bytes() == files["a.jpg"]
    assert (dst / "b.jpg").read_bytes() == b"archived"
    (src / "a.jpg").write_bytes(files["a.jpg"])
    (dst / "b.jpg").write_bytes(files["b.jpg"])
    inventory.write_bytes(b"invalid inventory")
    prior = full("corrupt inventory", files)
    cached("rebuilt inventory", files, prior)

    (src / "a.jpg").rename(src / "renamed.jpg")
    (dst / "album/c.jpg").unlink()
    d, _, _ = run("rename and missing target")
    assert d["copied"] == 2 and d["extras"] == 1, d
    rows = {r["rel"]: r["status"] for r in d["rows"]}
    assert rows["a.jpg"] == "Destination only", rows
    assert rows["renamed.jpg"] == rows["album/c.jpg"] == "Identical", rows
    assert (dst / "a.jpg").read_bytes() == files["a.jpg"]
    assert (dst / "renamed.jpg").read_bytes() == files["a.jpg"]
    assert (dst / "album/c.jpg").read_bytes() == files["album/c.jpg"]

    other = home / "Other"
    (other / "album").mkdir(parents=True)
    names = ["renamed.jpg", "b.jpg", "album/c.jpg"]
    for name in names:
        (other / name).write_bytes((src / name).read_bytes())
    map_to(other)
    full("changed target", names)

    # Use a new pair of roots so the entire measured baseline is uncached.
    src, dst = home / "Large", home / "LargeBackup"
    src.mkdir()
    dst.mkdir()
    names = [f"{i:04}.NEF" for i in range(128)]
    block = os.urandom(MIB)
    for name in names:
        for root in (src, dst):
            (root / name).write_bytes(block)
    map_to(dst)
    prior = full("128 MiB full", names, measure=True)
    cached("128 MiB restart", names, prior, measure=True)

    # Interrupt only the worker launched by this fixture, after a real write.
    # On restart the partial must resume, but the interrupted inventory must
    # never survive to provide shortcuts for the previously matching files.
    large = src / "transfer.bin"
    with large.open("wb") as stream:
        stream.truncate(128 * MIB)
    app = subprocess.Popen([APP], env=env)
    try:
        deadline = time.monotonic() + 20
        proc = ctypes.CDLL("/usr/lib/libproc.dylib")
        child = ctypes.c_int()
        while time.monotonic() < deadline:
            assert app.poll() is None
            if proc.proc_listchildpids(app.pid, ctypes.byref(child), ctypes.sizeof(child)) > 0:
                stages = list(dst.glob(".psync-*.partial"))
                if stages and stages[0].stat().st_size >= MIB:
                    assert child.value > 1
                    os.kill(child.value, 9)
                    break
            time.sleep(0.003)
        else:
            raise AssertionError("no interrupted staging write")
        while time.monotonic() < deadline and proc.proc_listchildpids(
                app.pid, ctypes.byref(child), ctypes.sizeof(child)) > 0:
            time.sleep(0.01)
        assert not inventory.exists() and not (dst / large.name).exists()
        assert MIB <= stages[0].stat().st_size < large.stat().st_size
    finally:
        app.terminate()
        app.wait(timeout=5)
    d, entry, _ = run("restart after interrupted write")
    assert entry["status"] == "Verified" and d["verified"] == len(names) + 1
    assert d["cached"] == d["extras"] == 0 and d["copied"] == 1
    assert not stages[0].exists()
    assert any("Resumed from" in report.read_text() for report in config.glob("report-*.json"))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="psync-incremental-") as work:
        exercise(Path(work).resolve())
