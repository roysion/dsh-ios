#!/usr/bin/env python3
"""Publish this repository to GitHub without a local git install.

Uses only the GitHub REST API (stdlib urllib), so it works on hosts that have
Python 3 but no `git` / `gh` (this NAS is one of them). It creates the public
repository if it does not exist, uploads every tracked file in a single commit
through the Git data API, and can then dispatch the IPA workflow and print the
resulting URLs.

Usage
    export GH_TOKEN=github_pat_xxx          # fine-grained token, see below
    python3 tools/push_api.py --repo dsh-ios --dry-run     # show the file list
    python3 tools/push_api.py --repo dsh-ios               # create + commit
    python3 tools/push_api.py --repo dsh-ios --dispatch    # also run ios-ipa.yml

Token scopes (fine-grained, repository access "All repositories" or the target):
    Contents: Read and write      (create repo contents)
    Administration: Read and write (only needed to create the repository)
    Workflows: Read and write     (only needed to dispatch a workflow)
    Actions: Read                 (only needed with --dispatch to poll it)
Classic tokens work too: `repo` + `workflow`.

The gh CLI route, for a machine that has git and gh installed:
    gh repo create <owner>/dsh-ios --public --source=. --remote=origin --push
    gh workflow run ios-ipa.yml
    gh run watch
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path

API = "https://api.github.com"
SKIP_DIRS = {".git", "node_modules", "dist", "build", ".build", "DerivedData", "__pycache__"}
SKIP_SUFFIXES = {".ds_store", ".swp", ".lock"}
MAX_BLOB = 40 * 1024 * 1024  # GitHub blob limit is well above this; refuse anything absurd


def token() -> str:
    value = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not value:
        sys.exit("GH_TOKEN is not set. Create a fine-grained token and export GH_TOKEN=...")
    return value


def call(method: str, path: str, body: dict | None = None, token_value: str | None = None,
         accept: str = "application/vnd.github+json") -> tuple[int, dict | list | None]:
    url = path if path.startswith("http") else f"{API}{path}"
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, method=method)
    request.add_header("Accept", accept)
    request.add_header("X-GitHub-Api-Version", "2022-11-28")
    request.add_header("User-Agent", "dsh-ios-push-api")
    secret = token_value or token()
    request.add_header("Authorization", f"Bearer {secret}")
    if data is not None:
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            raw = response.read()
            return response.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as error:
        raw = error.read()
        try:
            payload = json.loads(raw) if raw else None
        except json.JSONDecodeError:
            payload = {"raw": raw.decode(errors="replace")}
        return error.code, payload


def collect_files(root: Path) -> list[Path]:
    files: list[Path] = []
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        relative = path.relative_to(root)
        if any(part in SKIP_DIRS for part in relative.parts):
            continue
        if path.suffix.lower() in SKIP_SUFFIXES or path.name in {".DS_Store"}:
            continue
        if path.stat().st_size > MAX_BLOB:
            sys.exit(f"refusing to upload {relative}: larger than {MAX_BLOB} bytes")
        files.append(path)
    return files



def ensure_repo(owner: str, name: str, description: str) -> tuple[str, str]:
    status, payload = call("GET", f"/repos/{owner}/{name}")
    if status == 200 and isinstance(payload, dict):
        return payload["full_name"], payload["default_branch"]
    status, payload = call("POST", "/user/repos", {
        "name": name,
        "description": description,
        "private": False,
        "has_issues": True,
        "has_wiki": False,
        "auto_init": False,
        "license_template": "mit",
    })
    if status not in (200, 201) or not isinstance(payload, dict):
        sys.exit(f"cannot create repository: HTTP {status} {payload}")
    return payload["full_name"], payload["default_branch"]


def commit_identity() -> dict:
    """The author/committer GitHub accepts without a verified email.

    `POST /git/commits` with no identity falls back to the account's primary
    email, and a profile without a verified one answers
    "At least one email address must be verified to do that" — the commit API
    fails while everything else keeps working. The `<id>+<login>` noreply form
    is always attributable to the account, so name it explicitly.
    """
    status, payload = call("GET", "/user")
    if status != 200 or not isinstance(payload, dict):
        sys.exit(f"cannot read the authenticated user: HTTP {status} {payload}")
    identity = {
        "name": payload.get("login") or "dsh-ios",
        "email": f"{payload.get('id')}+{payload.get('login')}@users.noreply.github.com",
    }
    return {"author": identity, "committer": dict(identity)}


def commit_all(owner: str, name: str, files: list[Path], root: Path, message: str) -> str:
    identity = commit_identity()
    tree: list[dict] = []
    for path in files:
        relative = path.relative_to(root).as_posix()
        content = base64.b64encode(path.read_bytes()).decode()
        status, payload = call("POST", f"/repos/{owner}/{name}/git/blobs",
                               {"content": content, "encoding": "base64"})
        if status not in (200, 201) or not isinstance(payload, dict):
            sys.exit(f"blob upload failed for {relative}: HTTP {status} {payload}")
        tree.append({"path": relative, "mode": "100644", "type": "blob", "sha": payload["sha"]})
        print(f"  blob  {relative}")

    status, payload = call("POST", f"/repos/{owner}/{name}/git/trees", {"tree": tree})
    if status not in (200, 201) or not isinstance(payload, dict):
        sys.exit(f"tree creation failed: HTTP {status} {payload}")
    tree_sha = payload["sha"]

    parent: str | None = None
    status, payload = call("GET", f"/repos/{owner}/{name}/git/ref/heads/main")
    if status != 200:
        status, payload = call("GET", f"/repos/{owner}/{name}/git/ref/heads/master")
    if status == 200 and isinstance(payload, dict):
        parent = payload["object"]["sha"]

    body: dict = {"message": message, "tree": tree_sha, **identity}
    if parent:
        body["parents"] = [parent]
    status, payload = call("POST", f"/repos/{owner}/{name}/git/commits", body)
    if status not in (200, 201) or not isinstance(payload, dict):
        sys.exit(f"commit creation failed: HTTP {status} {payload}")
    commit_sha = payload["sha"]

    if parent:
        status, payload = call("PATCH", f"/repos/{owner}/{name}/git/refs/heads/main", {"sha": commit_sha})
        if status != 200:
            status, payload = call("PATCH", f"/repos/{owner}/{name}/git/refs/heads/master", {"sha": commit_sha})
    else:
        status, payload = call("POST", f"/repos/{owner}/{name}/git/refs",
                               {"ref": "refs/heads/main", "sha": commit_sha})
    if status not in (200, 201):
        sys.exit(f"ref update failed: HTTP {status} {payload}")
    return commit_sha


def commit_subset(owner: str, name: str, files: list[Path], root: Path, message: str) -> str:
    """Commit only the given files on top of the current default-branch tree."""
    status, payload = call("GET", f"/repos/{owner}/{name}/git/ref/heads/main")
    if status != 200 or not isinstance(payload, dict):
        sys.exit(f"cannot read main: HTTP {status} {payload}")
    parent = payload["object"]["sha"]
    status, payload = call("GET", f"/repos/{owner}/{name}/git/commits/{parent}")
    if status != 200 or not isinstance(payload, dict):
        sys.exit(f"cannot read commit {parent}: HTTP {status} {payload}")
    base_tree = payload["tree"]["sha"]

    tree: list[dict] = []
    for path in files:
        relative = path.relative_to(root).as_posix()
        content = base64.b64encode(path.read_bytes()).decode()
        status, payload = call("POST", f"/repos/{owner}/{name}/git/blobs",
                               {"content": content, "encoding": "base64"})
        if status not in (200, 201) or not isinstance(payload, dict):
            sys.exit(f"blob upload failed for {relative}: HTTP {status} {payload}")
        tree.append({"path": relative, "mode": "100644", "type": "blob", "sha": payload["sha"]})
        print(f"  blob  {relative}")

    status, payload = call("POST", f"/repos/{owner}/{name}/git/trees",
                           {"base_tree": base_tree, "tree": tree})
    if status not in (200, 201) or not isinstance(payload, dict):
        sys.exit(f"tree creation failed: HTTP {status} {payload}")
    status, payload = call("POST", f"/repos/{owner}/{name}/git/commits",
                           {"message": message, "tree": payload["sha"], "parents": [parent],
                            **commit_identity()})
    if status not in (200, 201) or not isinstance(payload, dict):
        sys.exit(f"commit creation failed: HTTP {status} {payload}")
    sha = payload["sha"]
    status, payload = call("PATCH", f"/repos/{owner}/{name}/git/refs/heads/main", {"sha": sha})
    if status != 200:
        sys.exit(f"ref update failed: HTTP {status} {payload}")
    return sha


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    parser.add_argument("--owner", default=os.environ.get("GH_OWNER", ""))
    parser.add_argument("--repo", default="dsh-ios")
    parser.add_argument("--description", default="iOS-only companion for DeepSeek Harness: access-layer plugin plus a native SwiftUI client")
    parser.add_argument("--message", default="feat: initial dsh-ios tree (plugin, SwiftUI client, CI)")
    parser.add_argument("--dispatch", action="store_true", help="dispatch the ios-ipa workflow after committing")
    parser.add_argument("--files", default="", help="comma separated repo-relative paths to commit on top of main (default: whole tree)")
    parser.add_argument("--dry-run", action="store_true", help="list files and exit without any network call")
    args = parser.parse_args()

    root = Path(args.root).resolve()
    files = collect_files(root)
    total = sum(path.stat().st_size for path in files)
    print(f"{len(files)} files, {total / 1024:.0f} KiB under {root}")
    for path in files:
        print(f"  {path.relative_to(root).as_posix()}")
    if args.dry_run:
        return
    if not args.owner:
        status, payload = call("GET", "/user")
        if status != 200 or not isinstance(payload, dict):
            sys.exit(f"cannot read the authenticated user: HTTP {status} {payload}")
        args.owner = payload["login"]
        print(f"owner: {args.owner}")

    subset = [root / item.strip() for item in args.files.split(",") if item.strip()]
    missing = [str(path) for path in subset if not path.is_file()]
    if missing:
        sys.exit(f"--files entries must exist: {missing}")
    full_name, branch = ensure_repo(args.owner, args.repo, args.description)
    print(f"repository: https://github.com/{full_name} (branch {branch})")
    if subset:
        commit = commit_subset(args.owner, args.repo, subset, root, args.message)
    else:
        commit = commit_all(args.owner, args.repo, files, root, args.message)
    print(f"commit: https://github.com/{full_name}/commit/{commit}")

    if args.dispatch:
        status, payload = call("POST", f"/repos/{full_name}/actions/workflows/ios-ipa.yml/dispatches",
                               {"ref": "main"})
        if status not in (200, 204):
            print(f"dispatch failed: HTTP {status} {payload}")
        else:
            print(f"dispatched ios-ipa.yml: https://github.com/{full_name}/actions/workflows/ios-ipa.yml")
    print(f"actions: https://github.com/{full_name}/actions")
    print(f"releases: https://github.com/{full_name}/releases")


if __name__ == "__main__":
    main()
