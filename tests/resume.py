"""Run from the repo root. Optional: --smb /Volumes/share for a disposable child."""
import argparse
from pathlib import Path
import random
import subprocess
import tempfile


MIB = 1024 * 1024
DATA = random.Random(6).randbytes(5 * MIB + 137)
REL = Path("album/image.raw")


def exercise(worker, base, backup):
    config, src = base / "config", base / "source"
    config.mkdir(mode=0o700)
    (src / REL.parent).mkdir(parents=True)
    source = src / REL
    source.write_bytes(DATA)

    def copy(dest, mode="copy", identity=""):
        run = subprocess.run([worker, mode, config, src, dest, REL, identity],
                             stdout=subprocess.PIPE, text=True, timeout=60)
        if mode in ("crash", "early"):
            assert run.returncode == 77, run
            return
        run.check_returncode()
        return tuple(map(int, run.stdout.split()))

    def interrupt(name):
        dest = backup / name
        dest.mkdir()
        copy(dest, "crash")
        assert not (dest / REL).exists()
        stage, = dest.rglob("*.partial")
        prefix = stage.read_bytes()
        assert 2 * MIB <= len(prefix) < len(DATA)
        assert prefix == DATA[:len(prefix)]
        return dest, stage

    def finish(dest, offset):
        result = copy(dest)
        assert result == (1, offset, len(DATA) - offset), result
        assert (dest / REL).read_bytes() == DATA
        assert not list(dest.rglob("*.partial"))

    # Interleave two unfinished copies of the same relative path and hash.
    a, first = interrupt("a")
    b, second = interrupt("b")
    finish(a, first.stat().st_size)
    finish(b, second.stat().st_size)

    dest, stage = interrupt("cancel")
    start = stage.stat().st_size
    code, offset, count = copy(dest, "cancel")
    assert code == -10 and offset == start and count >= 2 * MIB
    assert not (dest / REL).exists()
    # Cancellation may discard or retain staging, but retry must be safe.
    finish(dest, stage.stat().st_size if stage.exists() else 0)

    dest, stage = interrupt("public")
    public = dest / REL
    public.write_bytes(b"independent file")
    assert copy(dest)[0] != 1
    assert public.read_bytes() == b"independent file"

    # A handled failure during SMB publication must retain the verified stage.
    dest = backup / "fallback"
    dest.mkdir()
    assert copy(dest, "smb-fail") == (-9, 0, len(DATA))
    public = dest / REL
    partial = public.read_bytes()
    assert 2 * MIB <= len(partial) < len(DATA)
    assert partial == DATA[:len(partial)]
    stage, = dest.rglob("*.partial")
    assert stage.read_bytes() == DATA
    for content in (partial, b"independent edit"):
        if content != partial:
            public.write_bytes(content)
        before = public.stat()
        assert copy(dest, "smb-retry") == (-8, -1, 0)
        assert public.stat().st_ino == before.st_ino
        assert public.read_bytes() == content
        assert stage.read_bytes() == DATA

    moved = public.rename(public.with_suffix(".saved"))
    assert copy(dest, "smb-retry") == (1, -1, 0)
    assert moved.read_bytes() == b"independent edit"
    assert public.read_bytes() == DATA
    assert not list(dest.rglob("*.partial"))

    dest, stage = interrupt("swapped")
    prefix = stage.read_bytes()
    original = subprocess.check_output([worker, dest], text=True).strip()
    saved = backup / "saved"
    dest.rename(saved)
    dest.mkdir()
    assert copy(dest, identity=original) == (-1, -1, 0)
    assert not list(dest.iterdir())
    assert (saved / stage.relative_to(dest)).read_bytes() == prefix

    # A different file under the recorded name is ambiguous even when every
    # byte matches. Keep the old inode alive to rule out inode reuse.
    dest, stage = interrupt("replacement")
    moved = stage.with_suffix(".saved")
    stage.rename(moved)
    stage.write_bytes(moved.read_bytes())
    assert copy(dest) == (-11, -1, 0)
    assert not (dest / REL).exists()
    assert stage.read_bytes() == moved.read_bytes()

    for case in ("corrupt", "changed"):
        dest, stage = interrupt(case)
        if case == "corrupt":
            with stage.open("r+b") as f:
                f.seek(MIB + 17)
                f.write(bytes([DATA[MIB + 17] ^ 1]))
        else:
            source.write_bytes(bytes([DATA[0] ^ 1]) + DATA[1:])
        before = stage.read_bytes()
        result = copy(dest)
        if result[0] == -11:
            assert not (dest / REL).exists()
            assert stage.read_bytes() == before
        else:
            assert result == (1, 0, len(DATA)), result
            assert (dest / REL).read_bytes() == source.read_bytes()
        source.write_bytes(DATA)

    source.write_bytes(DATA[:MIB])
    dest = backup / "threshold"
    dest.mkdir()
    copy(dest, "early")
    stage, = dest.rglob("*.partial")
    offset = stage.stat().st_size
    assert 0 < offset < MIB
    assert copy(dest) == (1, offset, MIB - offset)
    assert (dest / REL).read_bytes() == DATA[:MIB]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--smb", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        root = Path(work).resolve()
        worker = root / "worker"
        subprocess.run(["clang", "tests/resume.m", "-framework", "Foundation",
                        "-o", worker], check=True)
        with tempfile.TemporaryDirectory(dir=args.smb or root) as backup:
            exercise(worker, root, Path(backup).resolve())
