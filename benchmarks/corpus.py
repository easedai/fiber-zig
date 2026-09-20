#!/usr/bin/env python3
"""Pack and unpack session-log corpus fixtures for benchmarks.

Raw fixtures from ``tests/e2e/storage-bench.ts generate`` live under
``turns-<N>/`` session directories. This tool compresses them into checked-in
``.tar.xz`` archives plus a ``manifest.json`` with digests and metadata.

Usage:
  python3 benchmarks/corpus.py pack --raw <dir> [--out <dir>]
  python3 benchmarks/corpus.py extract --corpus <dir> --out <dir> [--rungs <csv>]
  python3 benchmarks/corpus.py verify [--corpus <dir>]
"""

import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tarfile
from datetime import date

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_CORPUS_DIR = REPO_ROOT / "benchmarks" / "corpus"
MANIFEST_NAME = "manifest.json"
RUNG_DIR_RE = re.compile(r"^turns-(\d+)$")
ARCHIVE_NAME = "turns-{turns}.tar.xz"
MANIFEST_SCHEMA_VERSION = 1
XZ_PRESET = 6
# Fixed tar metadata so re-packing the same tree yields identical .tar.xz bytes.
# Fiber fixture generation still stamps ids and timestamps, so only archiving
# is reproducible, not the raw generator output.
TAR_MTIME = 0
PRIVATE_FILE_MODE = 0o600
PRIVATE_DIR_MODE = 0o700


def git_head_commit():
    proc = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError("git rev-parse HEAD failed; pack from a git checkout")
    return proc.stdout.strip()


def read_session_format(session_dir):
    authority_path = session_dir / "authority.json"
    with authority_path.open(encoding="utf-8") as file:
        authority = json.load(file)
    return {
        "storage_format": authority["storage_format"],
        "schema_version": authority["schema_version"],
    }


def sha256_file(path):
    digest = hashlib.sha256()
    with path.open("rb") as file:
        while True:
            chunk = file.read(1 << 20)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def session_decompressed_bytes(session_dir):
    total = 0
    for path in session_dir.rglob("*"):
        if path.is_file():
            total += path.stat().st_size
    return total


def events_jsonl_bytes(session_dir):
    return (session_dir / "events.jsonl").stat().st_size


def normalize_tarinfo(info, is_dir):
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    info.mtime = TAR_MTIME
    info.mode = PRIVATE_DIR_MODE if is_dir else PRIVATE_FILE_MODE
    return info


def sorted_session_paths(session_dir):
    paths = list(session_dir.rglob("*"))
    paths.sort(key=lambda path: path.relative_to(session_dir).as_posix())
    return paths


def write_session_archive(session_dir, archive_path):
    session_dir = session_dir.resolve()
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive_path, "w:xz", preset=XZ_PRESET) as tar:
        for path in sorted_session_paths(session_dir):
            arcname = path.relative_to(session_dir).as_posix()
            info = tar.gettarinfo(str(path), arcname=arcname)
            normalize_tarinfo(info, path.is_dir())
            if path.is_dir():
                tar.addfile(info)
            else:
                with path.open("rb") as file:
                    tar.addfile(info, file)


def discover_rung_dirs(raw_dir):
    raw_dir = raw_dir.resolve()
    rungs = []
    for entry in sorted(raw_dir.iterdir()):
        if not entry.is_dir():
            continue
        match = RUNG_DIR_RE.match(entry.name)
        if match:
            rungs.append((int(match.group(1)), entry))
    if not rungs:
        raise RuntimeError(f"no turns-<N>/ directories under {raw_dir}")
    return rungs


def load_manifest(corpus_dir):
    manifest_path = corpus_dir / MANIFEST_NAME
    if not manifest_path.is_file():
        raise RuntimeError(f"missing {manifest_path}")
    with manifest_path.open(encoding="utf-8") as file:
        return json.load(file)


def rung_entries(manifest):
    rungs = manifest.get("rungs")
    if isinstance(rungs, dict):
        return sorted(rungs.items(), key=lambda item: int(item[0]))
    if isinstance(rungs, list):
        return sorted(
            ((str(entry["turns"]), entry) for entry in rungs),
            key=lambda item: int(item[0]),
        )
    raise RuntimeError("manifest rungs must be a dict or list")


def archive_path_for_rung(corpus_dir, turns):
    return corpus_dir / ARCHIVE_NAME.format(turns=turns)


def verify_archive_digest(corpus_dir, turns, expected_sha256):
    archive_path = archive_path_for_rung(corpus_dir, turns)
    if not archive_path.is_file():
        raise RuntimeError(f"missing archive {archive_path}")
    actual = sha256_file(archive_path)
    if actual != expected_sha256:
        raise RuntimeError(
            f"sha256 mismatch for turns-{turns}: "
            f"expected {expected_sha256}, got {actual}"
        )
    return archive_path


def validate_extract_dest(dest_root, destpath):
    target = pathlib.Path(destpath).resolve()
    root = dest_root.resolve()
    if target == root or str(target).startswith(str(root) + os.sep):
        return
    raise RuntimeError(f"unsafe path in archive: {destpath!r}")


def private_extract_member(member):
    if member.issym() or member.islnk():
        raise tarfile.FilterError(f"refusing to extract {member.name!r}")
    member.uid = 0
    member.gid = 0
    member.uname = ""
    member.gname = ""
    if member.isdir():
        member.mode = PRIVATE_DIR_MODE
    else:
        member.mode = PRIVATE_FILE_MODE
    return member


def chmod_tree_private(root):
    root = root.resolve()
    for dirpath, dirnames, filenames in os.walk(root, topdown=True):
        current = pathlib.Path(dirpath)
        current.chmod(PRIVATE_DIR_MODE)
        for name in filenames:
            (current / name).chmod(PRIVATE_FILE_MODE)


def safe_extractall(tar, dest_dir):
    dest = dest_dir.resolve()
    dest.mkdir(parents=True, exist_ok=True)
    if sys.version_info >= (3, 12):

        def private_filter(member, destpath):
            validate_extract_dest(dest, destpath)
            return private_extract_member(member)

        tar.extractall(dest, filter=private_filter)
        return
    for member in tar.getmembers():
        target = (dest / member.name).resolve()
        if not (target == dest or str(target).startswith(str(dest) + os.sep)):
            raise RuntimeError(f"unsafe path in archive: {member.name!r}")
        if member.issym() or member.islnk():
            raise RuntimeError(f"refusing to extract {member.name!r}")
    tar.extractall(dest)
    chmod_tree_private(dest)


def parse_rungs_csv(text):
    if not text:
        return None
    return {int(part.strip()) for part in text.split(",") if part.strip()}


def cmd_pack(args):
    raw_dir = pathlib.Path(args.raw).resolve()
    out_dir = pathlib.Path(args.out).resolve()
    if not raw_dir.is_dir():
        raise RuntimeError(f"raw directory not found: {raw_dir}")

    rung_dirs = discover_rung_dirs(raw_dir)
    session_format = None
    rung_manifest = {}

    for turns, session_dir in rung_dirs:
        fmt = read_session_format(session_dir)
        if session_format is None:
            session_format = fmt
        elif session_format != fmt:
            raise RuntimeError(
                f"turns-{turns} session_format {fmt} != corpus {session_format}"
            )

        archive_path = archive_path_for_rung(out_dir, turns)
        write_session_archive(session_dir, archive_path)
        compressed_bytes = archive_path.stat().st_size
        rung_manifest[str(turns)] = {
            "turns": turns,
            "sha256": sha256_file(archive_path),
            "compressed_bytes": compressed_bytes,
            "decompressed_bytes": session_decompressed_bytes(session_dir),
            "events_jsonl_bytes": events_jsonl_bytes(session_dir),
        }
        ratio = rung_manifest[str(turns)]["decompressed_bytes"] / compressed_bytes
        print(
            f"  turns-{turns:<3} compressed={compressed_bytes:>10} B  "
            f"decompressed={rung_manifest[str(turns)]['decompressed_bytes']:>10} B  "
            f"ratio={ratio:.1f}x",
            flush=True,
        )

    manifest = {
        "schema_version": MANIFEST_SCHEMA_VERSION,
        "fiber_commit": git_head_commit(),
        "session_format": session_format,
        "xz_preset": XZ_PRESET,
        "generated_at": date.today().isoformat(),
        "rungs": rung_manifest,
    }
    out_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = out_dir / MANIFEST_NAME
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {manifest_path}", flush=True)


def cmd_extract(args):
    corpus_dir = pathlib.Path(args.corpus).resolve()
    out_dir = pathlib.Path(args.out).resolve()
    manifest = load_manifest(corpus_dir)
    selected = parse_rungs_csv(args.rungs)

    for turns_key, entry in rung_entries(manifest):
        turns = int(turns_key)
        if selected is not None and turns not in selected:
            continue
        verify_archive_digest(corpus_dir, turns, entry["sha256"])
        dest = out_dir / f"turns-{turns}"
        if dest.exists():
            raise RuntimeError(f"refusing to overwrite existing {dest}")
        dest.mkdir(parents=True, exist_ok=True)
        archive_path = archive_path_for_rung(corpus_dir, turns)
        with tarfile.open(archive_path, "r:xz") as tar:
            safe_extractall(tar, dest)
        events_path = dest / "events.jsonl"
        if not events_path.is_file():
            raise RuntimeError(f"extract missing events.jsonl at {events_path}")
        print(f"  extracted turns-{turns} -> {dest}", flush=True)


def cmd_verify(args):
    corpus_dir = pathlib.Path(args.corpus).resolve()
    manifest = load_manifest(corpus_dir)
    ok = True
    for turns_key, entry in rung_entries(manifest):
        turns = int(turns_key)
        try:
            archive_path = verify_archive_digest(corpus_dir, turns, entry["sha256"])
            compressed = archive_path.stat().st_size
            decompressed = entry["decompressed_bytes"]
            ratio = decompressed / compressed if compressed else 0
            print(
                f"  OK    turns-{turns:<3} sha256 verified  "
                f"compressed={compressed:>10} B  "
                f"decompressed={decompressed:>10} B  "
                f"ratio={ratio:.1f}x",
                flush=True,
            )
        except RuntimeError as err:
            ok = False
            print(f"  FAIL  turns-{turns:<3} {err}", flush=True)
    if not ok:
        return 1
    print("All archives match manifest", flush=True)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    subparsers = parser.add_subparsers(dest="command", required=True)

    pack = subparsers.add_parser("pack", help="compress raw turns-* directories")
    pack.add_argument("--raw", required=True, help="directory containing turns-<N>/")
    pack.add_argument(
        "--out",
        default=str(DEFAULT_CORPUS_DIR),
        help=f"output corpus directory (default: {DEFAULT_CORPUS_DIR})",
    )

    extract = subparsers.add_parser("extract", help="verify and unpack archives")
    extract.add_argument(
        "--corpus",
        default=str(DEFAULT_CORPUS_DIR),
        help=f"packed corpus directory (default: {DEFAULT_CORPUS_DIR})",
    )
    extract.add_argument("--out", required=True, help="directory for turns-<N>/ trees")
    extract.add_argument(
        "--rungs",
        default="",
        help="comma-separated turn counts to extract (default: all)",
    )

    verify = subparsers.add_parser("verify", help="verify archive digests")
    verify.add_argument(
        "--corpus",
        default=str(DEFAULT_CORPUS_DIR),
        help=f"packed corpus directory (default: {DEFAULT_CORPUS_DIR})",
    )

    args = parser.parse_args()
    try:
        if args.command == "pack":
            cmd_pack(args)
            return 0
        if args.command == "extract":
            cmd_extract(args)
            return 0
        if args.command == "verify":
            return cmd_verify(args)
    except RuntimeError as err:
        print(f"error: {err}", file=sys.stderr)
        return 1
    raise RuntimeError(f"unknown command {args.command!r}")


if __name__ == "__main__":
    sys.exit(main())
