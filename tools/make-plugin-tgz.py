#!/usr/bin/env python3
"""Pack `plugin/` into the installable tarball another DSH can `add`.

DSH installs a bundle with pnpm (`dsh plugin --profile <name> add <spec>`), so the
only thing a stranger needs is a package spec that reaches this folder. For a
machine that cannot reach npm or git — or for a snapshot that must stay pinned —
that spec is a local or hosted `.tgz`.

npm/pnpm tarballs put every entry under a `package/` prefix and that is what pnpm
expects, so this script does the same with nothing but the standard library (the
NAS has no npm, no pnpm and no tar on PATH).

    python3 tools/make-plugin-tgz.py                 # -> dist/dsh-ios-access-<version>.tgz
    python3 tools/make-plugin-tgz.py --out /tmp/x.tgz

The file list is `package.json`'s `files` plus the manifest and README, which is
exactly what `npm pack` would produce for this package.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import tarfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
PLUGIN = ROOT / "plugin"
# Always included, mirroring npm's own behaviour.
EXTRA = ["package.json", "README.md", "LICENSE", "THIRD_PARTY_NOTICES.md"]


def expand(pattern: str) -> list[pathlib.Path]:
    """Resolve one `files` entry to concrete paths (glob for `dir/*.json`)."""
    if any(ch in pattern for ch in "*?["):
        return sorted(p for p in PLUGIN.glob(pattern) if p.is_file())
    path = PLUGIN / pattern
    if path.is_dir():
        return sorted(p for p in path.rglob("*") if p.is_file())
    return [path] if path.is_file() else []


def collect() -> tuple[dict, list[pathlib.Path]]:
    manifest = json.loads((PLUGIN / "package.json").read_text())
    wanted: list[pathlib.Path] = []
    seen: set[pathlib.Path] = set()

    def add(paths: list[pathlib.Path]) -> None:
        for path in paths:
            if path in seen:
                continue
            seen.add(path)
            wanted.append(path)

    add([PLUGIN / name for name in EXTRA if (PLUGIN / name).is_file()])
    for pattern in manifest.get("files", []):
        add(expand(pattern))
    # Node module resolution needs the manifest first; tar order is otherwise free.
    wanted.sort(key=lambda p: (p.name != "package.json", str(p)))
    return manifest, wanted


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default="")
    args = parser.parse_args()

    manifest, files = collect()
    name = manifest["name"]
    version = manifest["version"]
    out = pathlib.Path(args.out) if args.out else ROOT / "dist" / f"{name}-{version}.tgz"
    out.parent.mkdir(parents=True, exist_ok=True)

    missing = [str(p) for p in files if not p.is_file()]
    if missing:
        raise SystemExit(f"missing package files: {missing}")

    # A fixed mtime keeps the archive reproducible: the same tree gives the same
    # sha256, so a checksum in the release notes stays meaningful.
    stamp = int((PLUGIN / "package.json").stat().st_mtime)
    with tarfile.open(out, "w:gz", compresslevel=9) as tar:
        for path in files:
            info = tar.gettarinfo(str(path), arcname=f"package/{path.relative_to(PLUGIN)}")
            info.uid = info.gid = 0
            info.uname = info.gname = "root"
            info.mtime = stamp
            with path.open("rb") as handle:
                tar.addfile(info, handle)

    with tarfile.open(out, "r:gz") as tar:
        names = tar.getnames()
    if "package/package.json" not in names:
        raise SystemExit("archive is missing package/package.json")
    if f"package/{manifest['dsh']['bundle']['patch'].lstrip('./')}" not in names:
        raise SystemExit("archive is missing the bundle patch file")

    size = out.stat().st_size
    digest = __import__("hashlib").sha256(out.read_bytes()).hexdigest()
    print(f"{out}  {size} bytes  sha256 {digest}")
    print(f"{len(names)} entries, version {version}")
    for entry in names:
        print("  ", entry)
    print(f"built {time.strftime('%Y-%m-%d %H:%M:%S')}")


if __name__ == "__main__":
    main()
