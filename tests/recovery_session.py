"""Exercise recovery through the packaged app with a disposable HOME and mapping."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from resume import DATA, REL


def exercise(home, dest):
    worker = home / "interrupt"
    subprocess.run(["clang", "tests/resume.m", "-framework", "Foundation",
                    "-o", worker], check=True)
    conf = home / "Library/Application Support/PSync"
    conf.mkdir(parents=True)
    source = home / "Source"
    original = source / REL
    original.parent.mkdir(parents=True)
    original.write_bytes(DATA)

    def root(path):
        identity = subprocess.check_output([worker, path], text=True).strip()
        return dict(path=str(path), id=identity)

    job = dict(source=root(source), targets=[root(dest)], approved=True)

    def launch(manual):
        job["manual"] = manual
        (conf / "jobs.json").write_text(json.dumps([job]))
        app = subprocess.Popen(["dist/PSync.app/Contents/MacOS/PSync"],
                               env=dict(os.environ, HOME=str(home)))
        try:
            report = conf / f"report-{app.pid}.json"
            deadline = time.monotonic() + 45
            while time.monotonic() < deadline:
                assert app.poll() is None
                if report.exists():
                    try:
                        return json.loads(report.read_bytes())
                    except json.JSONDecodeError:
                        pass
                time.sleep(0.05)
            raise AssertionError("No packaged worker report")
        finally:
            app.terminate()
            app.wait(timeout=5)

    assert subprocess.run([worker, "crash", conf, source, dest, REL, ""]).returncode == 77
    stage, = dest.rglob("*.partial")
    prefix = stage.read_bytes()
    original.write_bytes(b"edited" + DATA)
    assert launch(True)["pending"] == 1
    assert stage.read_bytes() == prefix and not (dest / REL).exists()
    result = launch(False)
    assert result["copied"] == 1 and not result["incomplete"], result
    assert (dest / REL).read_bytes() == original.read_bytes()
    assert not stage.exists() and not list((conf / "Transfers").iterdir())
    assert any("superseded" in line for line in result["details"]), result
    assert not result["summaries"][0]["destinations"][0]["extras"]


with tempfile.TemporaryDirectory() as local, tempfile.TemporaryDirectory(
        dir=sys.argv[1] if len(sys.argv) > 1 else None, prefix=".psync-recovery-") as remote:
    exercise(Path(local).resolve(), Path(remote).resolve())
