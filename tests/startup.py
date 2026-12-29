"""Exercise the packaged app with a temporary home and two local destinations."""
import ctypes
from contextlib import closing
import json
import os
from pathlib import Path
import subprocess
import tempfile
import fcntl
import select
import signal


def register(base, name, native):
    path = base / name
    path.mkdir()
    raw = bytes(path)
    identity = ctypes.create_string_buffer(32)
    assert native.ps_identity(raw, len(raw), identity, 32)
    return dict(path=str(path), id=identity.raw.hex())


def run(base):
    lib = base / "native.dylib"
    subprocess.run(["clang", "-dynamiclib", "mac.m", "-framework", "Foundation",
                    "-o", lib], check=True)
    native = ctypes.CDLL(str(lib))
    conf = base / "Library/Application Support/PSync"
    conf.mkdir(parents=True)
    job = dict(source=register(base, "Local", native),
               targets=[register(base, n, native) for n in ("Disk", "Share")])
    (base / "Local/a.NEF").write_bytes(b"example")
    for approved, replaced in ((False, False), (True, False), (True, True)):
        if replaced:
            (base / "Disk").rename(base / "Previous")
            (base / "Disk").mkdir()
        job["approved"] = approved
        (conf / "jobs.json").write_text(json.dumps([job]))
        app = subprocess.Popen(["dist/PSync.app/Contents/MacOS/PSync"],
                               env=dict(os.environ, HOME=str(base)))
        try:
            try:
                app.wait(timeout=3)
                raise AssertionError(f"Window closed unexpectedly: {app.returncode}")
            except subprocess.TimeoutExpired:
                pass
            result = json.loads((conf / f"report-{app.pid}.json").read_text())
            history = json.loads((conf / "history.json").read_text())
            rows = history["entries"]
            assert len(rows) == (6 if replaced else 4 if approved else 2), rows
            assert all(r["sync"] == approved for r in rows[:2])
            assert len(history["verified"]) == (2 if approved else 0)
            other = subprocess.run(app.args, env=dict(os.environ, HOME=str(base)), timeout=3)
            assert other.returncode == 6
            if replaced:
                assert result["incomplete"] and result["warnings"] == 1, result
                assert rows[0]["status"] != "Verified"
                assert rows[1]["status"] == "Verified"
                assert rows[2]["status"] == "Verified"
                assert not (base / "Disk/a.NEF").exists()
                continue
            assert result["warnings"] == 0, result
            assert all(r["status"] == ("Verified" if approved else "Pending") for r in rows[:2])
            assert all(r["verified"] == int(approved) for r in rows[:2])
            assert result["copied" if approved else "pending"] == 2, result
            for name in ("Disk", "Share"):
                copy = base / name / "a.NEF"
                assert copy.exists() == approved
                if approved:
                    assert copy.read_bytes() == b"example"
        finally:
            app.terminate()
            app.wait(timeout=5)
    (base / "Disk").rmdir()
    (base / "Previous").rename(base / "Disk")
    (base / "Local/nested").mkdir()
    (base / "Local/nested/edit.xmp").write_bytes(b"sidecar")
    # Change an already verified file while the second destination is writing.
    with (base / "Local/race.NEF").open("wb") as f:
        f.truncate(16 * 1024 * 1024)
    fd = os.open(base / "Share", os.O_RDONLY)
    with closing(select.kqueue()) as queue:
        queue.control([select.kevent(fd, filter=select.KQ_FILTER_VNODE,
                                     flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                     fflags=select.KQ_NOTE_WRITE)], 0)
        app = subprocess.Popen(app.args, env=dict(os.environ, HOME=str(base)))
        try:
            assert queue.control(None, 1, 10)
            assert (base / "Disk/race.NEF").exists()
            nested = base / "Disk/nested"
            nested.rename(base / "outside")
            nested.symlink_to(base / "outside")
            try:
                app.wait(timeout=3)
                raise AssertionError("App exited during concurrent edit test")
            except subprocess.TimeoutExpired:
                pass
            latest = json.loads((conf / "history.json").read_text())
            first, second = latest["entries"][:2]
            assert first["status"] == "Incomplete" and first["verified"] == 0, first
            assert second["status"] == "Verified", second
            assert rows[2]["stamp"] in latest["verified"].values()
            assert (nested / "edit.xmp").read_bytes() == b"sidecar"
            nested.unlink()
            (base / "outside").rename(nested)
        finally:
            os.close(fd)
            app.terminate()
            app.wait(timeout=5)
    with (base / "Local/large.NEF").open("wb") as f:
        f.truncate(256 * 1024 * 1024)
    # Wait for the first destination write, then simulate a frozen worker
    # and a GUI crash. The old worker must keep new windows locked out.
    fd = os.open(base / "Disk", os.O_RDONLY)
    with closing(select.kqueue()) as queue:
        queue.control([select.kevent(fd, filter=select.KQ_FILTER_VNODE,
                                     flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                     fflags=select.KQ_NOTE_WRITE)], 0)
        app = subprocess.Popen(app.args, env=dict(os.environ, HOME=str(base)))
        try:
            try:
                app.wait(timeout=0.25)
                raise AssertionError("App exited before crash test")
            except subprocess.TimeoutExpired:
                pass
            child = int(subprocess.check_output(["pgrep", "-P", str(app.pid), "PSync"]))
            queue.control([select.kevent(child, filter=select.KQ_FILTER_PROC,
                                         flags=select.KQ_EV_ADD,
                                         fflags=select.KQ_NOTE_EXIT)], 0)
            assert queue.control(None, 1, 10)[0].ident == fd
            os.kill(child, signal.SIGSTOP)
            assert subprocess.check_output(["ps","-o","state=","-p",str(child)]).strip().startswith(b"T")
            try:
                app.kill()
                app.wait(timeout=5)
                # macOS can also kill a stopped child as its process group
                # becomes orphaned. In that case there is no worker left.
                if not queue.control(None, 1, 0.1):
                    other = subprocess.run(app.args, env=dict(os.environ, HOME=str(base)), timeout=3)
                    assert other.returncode == 6
            finally:
                try:
                    os.kill(child, signal.SIGCONT)
                except ProcessLookupError:
                    pass
                else:
                    assert any(e.ident == child for e in queue.control(None, 2, 5))
            with (conf / "window.lock").open() as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(fd)
            app.terminate()
            app.wait(timeout=5)


with tempfile.TemporaryDirectory() as tmp:
    run(Path(tmp).resolve())
