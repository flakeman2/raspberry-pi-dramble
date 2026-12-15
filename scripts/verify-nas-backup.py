#!/usr/bin/env python3
"""Verify a recovered NAS against a read-only reference backup.

Builds the set of paths that exist on both sides with the same size and the
same mtime, then optionally runs an rsync checksum pass over just that set.
The reference was copied with `rsync -a`, which preserves mtimes, so a file
that has not changed since the copy keeps the same size and mtime; a content
difference there is corruption, not a later edit. Files edited after the
reference have a newer mtime and are deliberately excluded from the oracle.

The rsync pass is always `-n` (dry run): it reads and checksums both sides and
writes nothing. The manifests are NUL-delimited, so paths with tabs or
newlines are included rather than silently dropped.

Usage:
  # 1. mount the reference read-only (udisks makes it ro for a normal user)
  sudo udisksctl mount --block-device /dev/sdb2 --options ro
  REF=$(findmnt -S /dev/sdb2 -no TARGET)

  # 2. build the oracle and show what it covers
  scripts/verify-nas-backup.py --reference "$REF/backup" --list /tmp/verify.nul

  # 3. compare over the network, still read-only
  scripts/verify-nas-backup.py --reference "$REF/backup" --list /tmp/verify.nul \
      --run --log /tmp/verify.log

  # check the itemize parser without touching any data
  scripts/verify-nas-backup.py --self-test

The remote side needs passwordless sudo, because `find` and `rsync` must read
files owned by the NAS share's uid. The tree is never modified.

Exit codes:
  0  the list was built (and, with --run, nothing differed)
  1  --run found content mismatches, or listed files are now missing remotely
  2  the list could not be built, or rsync itself failed
  3  --self-test failed (only when the script itself is broken)
"""

from __future__ import annotations

import argparse
import os
import re
import shlex
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import NoReturn

# Four NUL-terminated fields per entry: path, size, mtime (epoch), type. GNU
# find turns the literal backslash-zero sequences into NUL bytes; a filename
# cannot contain NUL, so this survives tabs and newlines in names.
FMT = r"%P\0%s\0%T@\0%y\0"
FIELDS = 4
DEFAULT_EXCLUDES = ("longhorn-backups", "lost+found")

# rsync -i emits "YXcstpoguax name": Y is the update direction, X the file
# type, the rest the changed attributes. Y is "<" when the receiver is the
# remote side and ">" when it is the local side — with a remote destination
# (the only direction this script uses) a transfer is always "<". Accepting
# only ">" silently ignored every mismatch, which is why the direction is
# matched explicitly here and covered by --self-test.
ITEMIZE = re.compile(r"^(?P<direction>[<>.])(?P<kind>f)(?P<attrs>.{9}) (?P<name>.+)$")


def die(message: str, code: int = 2) -> NoReturn:
    print(f"verify-nas-backup: {message}", file=sys.stderr)
    raise SystemExit(code)


def parse_itemize(text: str) -> tuple[list[str], list[str]]:
    """Return (content mismatches, files missing on the remote)."""
    mismatches: list[str] = []
    missing: list[str] = []
    for line in text.splitlines():
        match = ITEMIZE.match(line)
        if not match:
            continue
        name = match.group("name")
        attrs = match.group("attrs")
        if attrs == "+++++++++":
            missing.append(name)
        elif attrs[0] == "c" or attrs[1] == "s":
            mismatches.append(name)
    return mismatches, missing


def self_test() -> int:
    """Check the itemize parser against real rsync output shapes.

    The directions come from rsync's own output: a local source to a remote
    destination marks a transfer "<", a remote source to a local destination
    marks it ">". Both must be recognised, or --run reports a false clean.
    """
    fixtures = [
        # local -> remote destination (this script's only direction)
        ("<fc........ Ubuntu/Downloads/stale.iso", "mismatch"),
        ("<f.s....... Ubuntu/Documents/grew.pdf", "mismatch"),
        ("<f+++++++++ Ubuntu/Documents/new.txt", "missing"),
        # remote -> local destination; the opposite marker
        (">fc........ Ubuntu/Downloads/stale.iso", "mismatch"),
        (">f+++++++++ Ubuntu/Documents/new.txt", "missing"),
        # unchanged content: metadata-only or untouched entries
        (".f..tp.g... .config/settings.conf", None),
        (".d..t...... .config/", None),
        ("hf......... Ubuntu/Downloads/hardlink", None),
        ("*deleting   Ubuntu/Downloads/old.iso", None),
        ("", None),
    ]
    for line, expected in fixtures:
        mismatches, missing = parse_itemize(line)
        got = "mismatch" if mismatches else "missing" if missing else None
        if got != expected:
            print(
                f"self-test FAILED: {line!r} -> {got!r}, expected {expected!r}",
                file=sys.stderr,
            )
            return 3
    print(f"self-test OK ({len(fixtures)} itemize fixtures)")
    return 0


def human(n: int) -> str:
    for unit, div in (("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3)):
        if n >= div:
            return f"{n / div:.1f} {unit}"
    return f"{n} B"


def fmt_time(epoch: float) -> str:
    if epoch <= 0:
        return "unknown"
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%d")


def manifest(cmd: list[str], what: str) -> dict[str, tuple[int, float, str]]:
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if proc.returncode != 0:
        detail = proc.stderr.decode("utf-8", "replace").strip()
        die(f"{what} failed (exit {proc.returncode}): {detail}")
    parts = proc.stdout.split(b"\0")
    if parts and parts[-1] == b"":
        parts.pop()
    if len(parts) % FIELDS:
        die(f"{what} returned a partial record; expected four NUL fields")
    rows: dict[str, tuple[int, float, str]] = {}
    for i in range(0, len(parts), FIELDS):
        raw, size, mtime, typ = parts[i : i + FIELDS]
        name = os.fsdecode(raw)
        if not name:
            continue
        try:
            rows[name] = (int(size), float(mtime), typ.decode("ascii"))
        except ValueError:
            die(f"{what} returned a bad record for {name!r}")
    return rows


def split_remote(spec: str) -> tuple[str, str]:
    if ":" not in spec:
        die("--remote must look like HOST:/path (IPv6 literals are not handled)")
    host, path = spec.split(":", 1)
    if not host or not path:
        die("--remote must look like HOST:/path")
    return host, path


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Build a same-size/same-mtime oracle between a reference "
        "backup and a remote NAS, and optionally compare with rsync -n.",
    )
    ap.add_argument(
        "--reference", help="read-only reference root (local path; required except with --self-test)"
    )
    ap.add_argument("--remote", default="kube5:/srv/nas", help="remote root as HOST:/path")
    ap.add_argument(
        "--exclude",
        action="append",
        metavar="NAME",
        help="top-level name to skip (repeatable; default: %s)" % ", ".join(DEFAULT_EXCLUDES),
    )
    ap.add_argument(
        "--mtime-tolerance",
        type=float,
        default=1.0,
        help="seconds of mtime difference still treated as identical (default: 1.0)",
    )
    ap.add_argument("--list", default="verify-files.nul", help="where to write the NUL path list")
    ap.add_argument("--run", action="store_true", help="run the read-only rsync checksum pass")
    ap.add_argument("--log", default="verify.log", help="rsync log for --run")
    ap.add_argument(
        "--self-test",
        action="store_true",
        help="check the itemize parser against known rsync output and exit",
    )
    args = ap.parse_args()

    if args.self_test:
        return self_test()
    if not args.reference:
        die("--reference is required")

    ref = Path(args.reference)
    if not ref.is_dir():
        die(f"reference is not a directory: {ref}")
    excludes = set(args.exclude or DEFAULT_EXCLUDES)
    host, remote_path = split_remote(args.remote)

    local = manifest(["find", str(ref), "-xdev", "-printf", FMT], "local find")
    remote_cmd = f"sudo find {shlex.quote(remote_path)} -xdev -printf '{FMT}'"
    remote = manifest(
        ["ssh", "-o", "BatchMode=yes", host, remote_cmd], "remote find"
    )

    local = {p: v for p, v in local.items() if p.split("/", 1)[0] not in excludes}
    remote = {p: v for p, v in remote.items() if p.split("/", 1)[0] not in excludes}

    common = local.keys() & remote.keys()
    verify: list[str] = []
    size_differs = 0
    mtime_differs = 0
    for path in common:
        lsize, lmtime, ltype = local[path]
        rsize, rmtime, rtype = remote[path]
        if ltype != "f" or rtype != "f":
            continue
        if lsize != rsize:
            size_differs += 1
        elif abs(lmtime - rmtime) <= args.mtime_tolerance:
            verify.append(path)
        else:
            mtime_differs += 1
    verify.sort()

    only_local = [p for p in local.keys() - remote.keys() if local[p][2] == "f"]
    only_remote = [p for p in remote.keys() - local.keys() if remote[p][2] == "f"]
    verify_bytes = sum(local[p][0] for p in verify)

    list_path = Path(args.list)
    list_path.parent.mkdir(parents=True, exist_ok=True)
    with open(list_path, "wb") as fh:
        for path in verify:
            fh.write(os.fsencode(path) + b"\0")

    print(f"reference  {ref}  ({len(local):,} entries, newest {fmt_time(max((v[1] for v in local.values()), default=0))})")
    print(f"remote     {args.remote}  ({len(remote):,} entries, newest {fmt_time(max((v[1] for v in remote.values()), default=0))})")
    print()
    print(f"common paths            {len(common):,}")
    print(f"must-match files        {len(verify):,}  {human(verify_bytes)}")
    print(f"  same size, mtime off  {mtime_differs:,}")
    print(f"  size differs          {size_differs:,}")
    print(f"reference-only files    {len(only_local):,}  {human(sum(local[p][0] for p in only_local))}")
    print(f"remote-only files       {len(only_remote):,}  {human(sum(remote[p][0] for p in only_remote))}")
    print()
    print(f"list written to {list_path}")

    if not args.run:
        return 0

    source = str(ref).rstrip("/") + "/"
    dest = f"{host}:{remote_path.rstrip('/')}/"
    cmd = [
        "rsync",
        "-aHn",
        "-c",
        "-i",
        "--stats",
        "--from0",
        f"--files-from={list_path}",
        "--numeric-ids",
        "--rsync-path",
        "sudo rsync",
        source,
        dest,
    ]
    log_path = Path(args.log)
    log_path.parent.mkdir(parents=True, exist_ok=True)
    print(f"\nrsync -aHn -c -i --from0 --files-from={list_path}")
    print(f"  {source} -> {dest}")
    print(f"  log: {log_path}")
    with open(log_path, "wb") as log:
        proc = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT)

    mismatches, missing = parse_itemize(
        log_path.read_text(encoding="utf-8", errors="replace")
    )

    print(f"\nrsync exit {proc.returncode}")
    print(f"content mismatches: {len(mismatches)}")
    for path in mismatches[:50]:
        print(f"  {path}")
    if len(mismatches) > 50:
        print(f"  ... {len(mismatches) - 50} more in {log_path}")
    if missing:
        print(f"listed files now missing on the remote: {len(missing)}")
        for path in missing[:50]:
            print(f"  {path}")

    if mismatches or missing:
        return 1
    if proc.returncode != 0:
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
