#!/usr/bin/env python3
"""Deterministic updater for Resources/components.lock.json.

Used by the vendoring scripts. Writes the file atomically, keeps the existing
key order and never invents components: unknown ids are rejected.

Examples:
  update-lock.py get-sha --lock L --id jellyfin --url-contains jellyfin_12.4
  update-lock.py set --lock L --id sonarr --version 4.0.20.3014 \
      --directory sonarr/4.0.20.3014 --artifact archive|https://...|abc...
  update-lock.py add-artifact --lock L --id jellyfin --kind archive \
      --url https://... --sha256 abc...
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tempfile

SHA256_RE = re.compile(r"^[a-f0-9]{64}$")
KINDS = {"archive", "binary", "runtime"}


def fail(message: str) -> "NoReturn":
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(1)


def load(path: str) -> dict:
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        fail(f"lock file not found: {path}")
    except json.JSONDecodeError as error:
        fail(f"invalid JSON in {path}: {error}")
    if not isinstance(data, dict) or not isinstance(data.get("components"), list):
        fail(f"{path} does not look like a component catalog")
    return data


def save(path: str, data: dict) -> None:
    directory = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".components.lock.", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, indent=2, ensure_ascii=False)
            handle.write("\n")
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def component(data: dict, component_id: str) -> dict:
    for item in data["components"]:
        if item.get("id") == component_id:
            return item
    known = ", ".join(str(item.get("id")) for item in data["components"])
    fail(f"unknown component id '{component_id}' (known: {known})")


def check_sha(value: str, context: str) -> str:
    if not SHA256_RE.match(value):
        fail(f"{context}: sha256 must be 64 lowercase hex characters, got '{value}'")
    return value


def parse_artifact(value: str) -> dict:
    parts = value.split("|")
    if len(parts) != 3:
        fail(f"artifact must be kind|url|sha256, got '{value}'")
    kind, url, sha = parts
    if kind not in KINDS:
        fail(f"unsupported artifact kind '{kind}' (allowed: {sorted(KINDS)})")
    if not url:
        fail("artifact URL must not be empty")
    return {"url": url, "sha256": check_sha(sha, url), "kind": kind}


def upsert_artifact(item: dict, artifact: dict, force: bool) -> None:
    artifacts = item.setdefault("artifacts", [])
    for existing in artifacts:
        if existing.get("url") == artifact["url"]:
            if existing.get("sha256") != artifact["sha256"]:
                if not force:
                    fail(
                        "sha256 changed for "
                        f"{artifact['url']}: {existing.get('sha256')} -> "
                        f"{artifact['sha256']}. Re-run with --force after "
                        "verifying the upstream release."
                    )
                existing["sha256"] = artifact["sha256"]
            existing["kind"] = artifact["kind"]
            return
    artifacts.append(artifact)


def cmd_get_sha(args: argparse.Namespace) -> int:
    item = component(load(args.lock), args.id)
    for artifact in item.get("artifacts", []):
        if args.url_contains and args.url_contains not in artifact.get("url", ""):
            continue
        print(artifact.get("sha256", ""))
        return 0
    return 0


def cmd_set(args: argparse.Namespace) -> int:
    data = load(args.lock)
    item = component(data, args.id)

    if not args.version.strip():
        fail("version must not be empty")
    if not args.directory.strip():
        fail("directory must not be empty")

    previous_version = str(item.get("version", ""))
    item["version"] = args.version
    item["directory"] = args.directory

    if args.artifact is not None:
        # Drop artifacts that clearly belong to the previous release, but keep
        # unrelated ones (for example a shared ffmpeg build pinned on the same
        # component). URL patterns always carry the upstream version.
        if previous_version and previous_version != args.version:
            item["artifacts"] = [
                artifact
                for artifact in item.get("artifacts", [])
                if previous_version not in artifact.get("url", "")
            ]
        for raw in args.artifact:
            upsert_artifact(item, parse_artifact(raw), args.force)

    save(args.lock, data)
    print(f"{args.id}: {args.version} -> {args.directory}", file=sys.stderr)
    return 0


def cmd_add_artifact(args: argparse.Namespace) -> int:
    data = load(args.lock)
    item = component(data, args.id)

    if args.kind not in KINDS:
        fail(f"unsupported artifact kind '{args.kind}' (allowed: {sorted(KINDS)})")
    artifact = {
        "url": args.url,
        "sha256": check_sha(args.sha256, args.url),
        "kind": args.kind,
    }
    upsert_artifact(item, artifact, args.force)
    save(args.lock, data)
    print(f"{args.id}: artifact {args.url}", file=sys.stderr)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    get_sha = subparsers.add_parser("get-sha", help="print a pinned artifact sha256")
    get_sha.add_argument("--lock", required=True)
    get_sha.add_argument("--id", required=True)
    get_sha.add_argument("--url-contains", default="")
    get_sha.set_defaults(func=cmd_get_sha)

    set_cmd = subparsers.add_parser("set", help="pin version, directory and artifacts")
    set_cmd.add_argument("--lock", required=True)
    set_cmd.add_argument("--id", required=True)
    set_cmd.add_argument("--version", required=True)
    set_cmd.add_argument("--directory", required=True)
    set_cmd.add_argument(
        "--artifact",
        action="append",
        metavar="KIND|URL|SHA256",
        help="replace the artifact list with these entries (repeatable)",
    )
    set_cmd.add_argument("--force", action="store_true")
    set_cmd.set_defaults(func=cmd_set)

    add_artifact = subparsers.add_parser("add-artifact", help="add one artifact")
    add_artifact.add_argument("--lock", required=True)
    add_artifact.add_argument("--id", required=True)
    add_artifact.add_argument("--kind", default="archive")
    add_artifact.add_argument("--url", required=True)
    add_artifact.add_argument("--sha256", required=True)
    add_artifact.add_argument("--force", action="store_true")
    add_artifact.set_defaults(func=cmd_add_artifact)

    return parser


def main() -> int:
    args = build_parser().parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
