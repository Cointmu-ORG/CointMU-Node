#!/usr/bin/env python3
"""Copies a running Lighthouse validator client's slashing DB; standard library only.

  slashing_copy.py SOURCE TARGET

Lighthouse keeps the database locked for itself (locking_mode=EXCLUSIVE), so neither SQLite's backup
nor `lighthouse account validator slashing-protection export` can read it while the client runs. This
copies the file, and keeps the copy only when the source did not change meanwhile and the copy passes
SQLite's integrity check. A copy is old as soon as the client signs again: it documents what was signed
and is the last resort after a disk loss, never a reason to start a client earlier.
"""
import os
import shutil
import sqlite3
import sys
import time
from pathlib import Path

ATTEMPTS = 20
WAIT_SECONDS = 1.5  # the client signs in short bursts
OWNER_ONLY = 0o600


def state(path: Path) -> tuple[int, int]:
    info = path.stat()
    return info.st_mtime_ns, info.st_size


def signed_rows(path: Path) -> int:
    """How many signed blocks and attestations the copy holds. Raises when it is damaged."""
    connection = sqlite3.connect(path)
    try:
        result = connection.execute("PRAGMA integrity_check").fetchone()[0]
        if result != "ok":
            raise sqlite3.DatabaseError(result)
        return sum(connection.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0]
                   for table in ("signed_blocks", "signed_attestations"))
    finally:
        connection.close()


def copy_once(source: Path, target: Path) -> int | None:
    """The number of rows, or None when the client wrote during the copy."""
    before = state(source)
    shutil.copyfile(source, target)
    if state(source) != before:
        return None
    try:
        return signed_rows(target)
    except sqlite3.DatabaseError:
        return None


def main() -> int:
    source, target = Path(sys.argv[1]), Path(sys.argv[2])
    part = target.with_suffix(".part")
    os.close(os.open(part, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, OWNER_ONLY))
    for _ in range(ATTEMPTS):
        rows = copy_once(source, part)
        if rows is not None:
            part.replace(target)
            print(f"{target}: {rows} signed blocks and attestations")
            return 0
        time.sleep(WAIT_SECONDS)
    part.unlink()
    print(f"no consistent copy of {source} in {ATTEMPTS} attempts", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
