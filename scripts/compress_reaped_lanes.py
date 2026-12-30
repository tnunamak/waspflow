#!/usr/bin/env python3
"""Compress the big files of reaped lanes without losing a byte.

    scripts/compress_reaped_lanes.py            # dry run: what would be compressed
    scripts/compress_reaped_lanes.py --apply

transcript.log becomes transcript.log.zst (`waspflow peek` reads either), and a .runtime-rollout.* that an interrupted runtime check left behind
becomes .runtime-rollout.*.zst: its Codex log may be gone, so it may be the only copy. Everything else in the lane, and every lane that is not
reaped, stays as it is.

A file is replaced only after its compressed copy was unpacked again and matched byte for byte. The last checks run while this script holds the
lane's operation lock, so no spawn, revise or reap can start: the lane is still reaped with no active scope, no process has the file open for
writing (the kernel answers that), and the file has not changed. When any answer is no, the file stays. An existing .zst is never overwritten.
"""
from __future__ import annotations

import argparse
import collections
import fcntl
import hashlib
import os
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from compact_reaped_transcripts import DEFAULT_LANES_DIR, get_active_waspflow_scopes, lane_is_eligible_now  # noqa: E402

MIN_BYTES = 4096   # one disk block: a smaller file frees nothing


def big_files(lane: Path) -> list[Path]:
    found = [lane / "transcript.log", *sorted(lane.glob(".runtime-rollout.*"))]
    return [p for p in found if p.suffix != ".zst" and p.is_file() and not p.is_symlink() and p.stat().st_size > MIN_BYTES]


def identity(path: Path) -> tuple[int, ...]:
    s = path.stat()
    return s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns


def digest(stream) -> str:
    h = hashlib.sha256()
    while chunk := stream.read(1 << 20):
        h.update(chunk)
    return h.hexdigest()


def unpacked_digest(path: str) -> str:
    with subprocess.Popen(["zstd", "-dcq", path], stdout=subprocess.PIPE) as p:
        found = digest(p.stdout)
    if p.returncode != 0:
        raise OSError(f"zstd could not unpack its own output (exit {p.returncode})")
    return found


@contextmanager
def operation_lock(lane: Path):
    """The lock that spawn, revise, park and reap hold (lane_operation_run in lib/core.sh)."""
    locks = lane.parent.parent / "locks"
    locks.mkdir(exist_ok=True)
    with open(locks / f"{lane.name}.lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
        else:
            yield True


def lease(original) -> bool:
    """True when no process has the file open for writing. Until `original` is closed, the kernel makes a new writer wait."""
    try:
        fcntl.fcntl(original, fcntl.F_SETLEASE, fcntl.F_RDLCK)
    except BlockingIOError:
        return False
    return True


def compress(path: Path) -> tuple[str, int, int]:
    """(what happened, bytes before, bytes after)"""
    target = path.with_name(path.name + ".zst")
    if target.exists():
        return f"kept: {target.name} exists already", 0, 0
    before = identity(path)
    fd, tmp = tempfile.mkstemp(prefix=".compress.", dir=path.parent)   # mode 0600
    try:
        with os.fdopen(fd, "wb") as out:
            subprocess.run(["zstd", "-10", "-qc", str(path)], stdout=out, check=True)
            out.flush()
            os.fsync(out.fileno())
        with path.open("rb") as original:
            if digest(original) != unpacked_digest(tmp):
                return "kept: the compressed copy did not match", 0, 0
        os.chmod(tmp, path.stat().st_mode & 0o777)
        os.utime(tmp, ns=(path.stat().st_atime_ns, before[3]))
        with operation_lock(path.parent) as locked, path.open("rb") as original:
            if not locked:
                return "kept: another waspflow command is working on the lane", 0, 0
            ok, why = lane_is_eligible_now(str(path.parent / "state.json"), get_active_waspflow_scopes())
            if not ok:
                return f"kept: {why}", 0, 0
            if not lease(original):
                return "kept: a process has the file open for writing", 0, 0
            if identity(path) != before:
                return "kept: the file changed meanwhile", 0, 0
            after = os.path.getsize(tmp)
            os.link(tmp, target)   # fails when the name exists, unlike a rename
            folder = os.open(path.parent, os.O_RDONLY)
            try:
                os.fsync(folder)
            finally:
                os.close(folder)
            path.unlink()
        return "compressed", before[2], after
    finally:
        os.unlink(tmp)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--lanes-dir", type=Path, default=Path(DEFAULT_LANES_DIR))
    ap.add_argument("--apply", action="store_true", help="replace the files; without it nothing changes")
    ap.add_argument("--jobs", type=int, default=4)
    args = ap.parse_args()

    signal.signal(signal.SIGIO, signal.SIG_IGN)   # the kernel sends it when a writer waits for lease(); by default it would end this script
    scopes = get_active_waspflow_scopes()
    lanes = sorted(p.parent for p in args.lanes_dir.glob("*/state.json"))
    work = [big_files(lane) for lane in lanes if lane_is_eligible_now(str(lane / "state.json"), scopes)[0]]
    files = [f for lane_files in work for f in lane_files]
    print(f"{len(files)} files in reaped lanes, {sum(f.stat().st_size for f in files) / 1e9:.2f} GB")
    if not args.apply:
        print("dry run: nothing changed (--apply compresses them)")
        return 0

    def one(path: Path) -> tuple[str, int, int]:
        try:
            return compress(path)
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            return f"error: {path}: {error}", 0, 0

    with ThreadPoolExecutor(args.jobs) as pool:
        # One worker per lane: two files of a lane need the same lock.
        results = [r for done in pool.map(lambda lane_files: [one(f) for f in lane_files], work) for r in done]
    for what, count in collections.Counter(r[0] for r in results).most_common():
        print(f"{count:6d}  {what}")
    print(f"{sum(r[1] for r in results) / 1e9:.2f} GB became {sum(r[2] for r in results) / 1e9:.2f} GB")
    return 1 if any(r[0].startswith("error") for r in results) else 0


if __name__ == "__main__":
    sys.exit(main())
