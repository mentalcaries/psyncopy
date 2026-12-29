"""Exercise the native copy path under a supplied, mounted test directory."""
import ctypes
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile


def identity(native, path):
    raw = bytes(path)
    buf = ctypes.create_string_buffer(32)
    assert native.ps_identity(raw, len(raw), buf, 32)
    return buf.raw.hex().encode()


with tempfile.TemporaryDirectory() as local, tempfile.TemporaryDirectory(
        dir=sys.argv[1], prefix=".psync-check-") as remote:
    src, dst = Path(local).resolve(), Path(remote).resolve()
    lib = src / "native.dylib"
    subprocess.run(["clang", "-dynamiclib", "mac.m", "-framework", "Foundation",
                    "-o", lib], check=True)
    native = ctypes.CDLL(str(lib))
    sid, did = identity(native, src), identity(native, dst)
    native.ps_copy.argtypes = [ctypes.c_char_p, ctypes.c_size_t] * 6
    for name in ("image 1.png", "shoot/2.NEF", "shoot/2.on1"):
        (src / name).parent.mkdir(exist_ok=True)
        data = name.encode() * 50000
        (src / name).write_bytes(data)
        fields = (bytes(src), bytes(dst), name.encode(), hashlib.sha256(data).digest(), sid, did)
        args = [item for value in fields for item in (value, len(value))]
        result = native.ps_copy(*args)
        assert result == 1, (name, result)
        assert (dst / name).read_bytes() == data
        (dst / name).write_bytes(b"independent change")
        assert native.ps_copy(*args) != 1
        assert (dst / name).read_bytes() == b"independent change"
    assert not list(dst.rglob("*.partial"))
