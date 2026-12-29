"""Use only disposable paths for Finder and interrupted fallback checks."""
import ctypes
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile


def identity(lib, path):
    out = ctypes.create_string_buffer(32)
    assert lib.ps_identity(bytes(path), len(bytes(path)), out, 32)
    return out.raw.hex().encode()


with tempfile.TemporaryDirectory() as work:
    base = Path(work).resolve()
    lib = base / "native.dylib"
    subprocess.run(["clang", "-dynamiclib", "tests/native_safety.m",
                    "-framework", "Foundation", "-o", lib], check=True)
    native = ctypes.CDLL(str(lib))
    for stalled in (False, True):
        buf = ctypes.create_string_buffer(4096)
        count = native.progress_sample(buf, len(buf), int(stalled))
        sample = json.loads(buf.raw[:count])
        # Blood rejects numeric 0/1 when decoding a JSON boolean.
        assert sample["stalled"] is stalled
        assert sample["done"] == 25 and sample["planned"] == 100
    src, dest = base / "source", base / "backup"
    src.mkdir()
    dest.mkdir()
    data = b"original" * 100
    (src / "image.jpg").write_bytes(data)
    fields = (bytes(src), bytes(dest), b"image.jpg", hashlib.sha256(data).digest(),
              identity(native, src), identity(native, dest))
    args = [item for value in fields for item in (value, len(value))]
    native.ps_copy.argtypes = [ctypes.c_char_p, ctypes.c_size_t] * 6
    native.interrupt_public_copy()
    assert native.ps_copy(*args) == -9
    assert (dest / "image.jpg").read_bytes().startswith(b"independent edit")
    assert not list(dest.glob("*.partial"))

    # ps_open spawns /usr/bin/open. Capture its exact arguments, including
    # the reveal flag, before also exercising Finder with an inert bundle.
    bundle = base / "Test Folder.app"
    package = bundle / "Contents"
    (package / "MacOS").mkdir(parents=True)
    (package / "Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleExecutable="Probe", CFBundlePackageType="APPL",
        CFBundleIdentifier="local.psync.test-finder")))
    probe = package / "MacOS/Probe"
    probe.write_text('#!/bin/sh\ntouch "$(dirname "$0")/executed"\n')
    probe.chmod(0o755)
    native.ps_open(bytes(bundle), len(bytes(bundle)))
    assert native.wait_for_open() == 0
    assert not (probe.parent / "executed").exists()
