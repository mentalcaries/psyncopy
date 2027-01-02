"""Run from the repo root. Add --smb /Volumes/share to repeat on a disposable child."""
import argparse
import errno
import os
from pathlib import Path
import subprocess
import tempfile

from resume import DATA, MIB, REL


def exercise(worker, base, backup, smb=False):
    config, src = base / "config", base / "source"
    config.mkdir(mode=0o700)
    source = src / REL
    source.parent.mkdir(parents=True)

    def copy(dest, mode="copy"):
        run = subprocess.run([worker, mode, config, src, dest, REL, ""],
                             stdout=subprocess.PIPE, text=True, timeout=60)
        if mode == "crash":
            assert run.returncode == 77, run
            return
        run.check_returncode()
        return tuple(map(int, run.stdout.split()))

    def crash(dest, data):
        source.write_bytes(data)
        before = set(dest.rglob("*.partial"))
        copy(dest, "crash")
        assert not (dest / REL).exists()
        stage, = set(dest.rglob("*.partial")) - before
        prefix = stage.read_bytes()
        assert 2 * MIB <= len(prefix) < len(data)
        assert prefix == data[:len(prefix)]
        return stage

    def start(name):
        dest = backup / name
        dest.mkdir()
        return dest, crash(dest, DATA)

    def finish(dest, offset=0):
        result = copy(dest)
        assert result == (1, offset, source.stat().st_size - offset), (dest, result)
        assert (dest / REL).read_bytes() == source.read_bytes()

    def receipts():
        return set((config / "Transfers").iterdir())

    for mode, data in (("small-edit", DATA[:MIB // 2]), ("no-receipt-edit", DATA)):
        dest = backup / mode
        dest.mkdir()
        source.write_bytes(data)
        assert copy(dest, mode)[0] == -10
        stage, = dest.rglob("*.partial")
        assert stage.read_bytes().startswith(b"changed")
        assert not (dest / REL).exists()

    # Each generation must survive later crashes, including at another destination.
    dest, first = start("edits")
    other, independent = start("other")
    original = first.read_bytes()
    other_prefix = independent.read_bytes()
    second = crash(dest, b"B" + DATA[1:])
    changed = second.read_bytes()
    last = crash(dest, b"C" + DATA[1:])
    assert first.read_bytes() == original and second.read_bytes() == changed
    assert len(receipts()) >= 4
    finish(dest, last.stat().st_size)
    assert not list(dest.rglob("*.partial"))
    assert independent.read_bytes() == other_prefix
    source.write_bytes(DATA)
    finish(other, independent.stat().st_size)
    assert not receipts()

    for mode in ("cancel", "quit"):
        dest, stage = start(mode)
        offset = stage.stat().st_size
        code, start_at, count = copy(dest, mode)
        assert code == -10 and start_at == offset and count >= 2 * MIB
        assert not (dest / REL).exists()
        if mode == "cancel":
            assert not list(dest.rglob("*.partial")) and not receipts()
            finish(dest)
        else:
            assert stage.read_bytes() == DATA[:offset + count] and receipts()
            finish(dest, offset + count)
        assert not list(dest.rglob("*.partial")) and not receipts()

    for edited in (False, True):
        dest, stage = start("offline-" + str(edited))
        assert copy(dest, "offline")[0] == -10
        assert stage.exists() and receipts()
        if edited:
            stage.write_bytes(b"independent edit")
        copy(dest, "reconnect")
        if edited:
            assert stage.read_bytes() == b"independent edit"
        else:
            assert not stage.exists() and not receipts()

    dest, old = start("verification")
    prefix, records = old.read_bytes(), receipts()
    source.write_bytes(b"D" + DATA[1:])
    copy(dest, "verify-fail")
    assert (dest / REL).read_bytes() == source.read_bytes()
    assert old.read_bytes() == prefix and records and records <= receipts()

    # Modify the first block after the cleanup read has already consumed it.
    dest, stage = start("race")
    source.write_bytes(b"Z" + DATA[1:])
    assert copy(dest, "race")[0] == 1
    assert stage.read_bytes().startswith(b"independent")
    assert (dest / REL).read_bytes() == source.read_bytes()

    # Inject changes after validation, immediately before claiming the entry.
    for mode in ("claim-edit", "claim-replace"):
        dest, stage = start(mode)
        source.write_bytes(b"Y" + DATA[1:])
        assert copy(dest, mode)[0] == 1
        assert any(p.read_bytes().startswith(b"late edit") for p in dest.rglob("*.partial"))
        assert (dest / REL).read_bytes() == source.read_bytes()

    dest, stage = start("corrupt")
    with stage.open("r+b") as f:
        f.seek(MIB + 17)
        f.write(bytes([DATA[MIB + 17] ^ 1]))
    edited, inode = stage.read_bytes(), stage.stat().st_ino
    finish(dest)
    assert stage.stat().st_ino == inode and stage.read_bytes() == edited

    # Matching bytes are insufficient evidence for deleting a replaced or linked file.
    for case in ("replacement", "hardlink", "symlink"):
        dest, stage = start(case)
        saved = stage.with_suffix(".saved")
        prefix = stage.read_bytes()
        try:
            if case == "hardlink":
                os.link(stage, saved)
            else:
                stage.rename(saved)
                if case == "symlink":
                    stage.symlink_to(saved.name)
                else:
                    stage.write_bytes(prefix)
        except OSError as exc:
            if not smb or case == "replacement" or exc.errno not in (
                    errno.ENOTSUP, errno.EPERM, errno.EACCES):
                raise
            print(f"Skipping unsupported SMB {case}: {exc}")
            continue
        inode = stage.lstat().st_ino
        source.write_bytes(b"E" + DATA[1:])
        finish(dest)
        assert stage.lstat().st_ino == inode
        assert stage.read_bytes() == saved.read_bytes() == prefix
        if case == "symlink":
            assert os.readlink(stage) == saved.name
        if case == "hardlink":
            assert stage.samefile(saved)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--smb", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        root = Path(work).resolve()
        worker = root / "worker"
        subprocess.run(["clang", "tests/resume.m", "-framework", "Foundation",
                        "-o", worker], check=True)
        for share in [None] + ([args.smb] if args.smb else []):
            with tempfile.TemporaryDirectory(dir=root) as local, \
                    tempfile.TemporaryDirectory(dir=share or root) as backup:
                exercise(worker, Path(local), Path(backup).resolve(), share is not None)
