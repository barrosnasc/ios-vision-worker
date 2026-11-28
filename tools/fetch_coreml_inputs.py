#!/usr/bin/env python3
"""Fetch an explicit, SHA-256 pinned input manifest for macOS certification.

Manifest: {"files": [{"path": "models/...", "images/..." or "packages/...", "url": "https://...",
"sha256": "...", "roles": ["siglip", ...]}]}. No credentials are required.
"""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import urllib.request


def fetch(url, destination, expected):
    if not url.startswith("https://") or len(expected) != 64:
        raise ValueError("HTTPS and a SHA-256 digest are required")
    destination.parent.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256()
    temporary = destination.with_suffix(destination.suffix + ".partial")
    try:
        with urllib.request.urlopen(url, timeout=120) as source, temporary.open("wb") as target:
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(chunk)
                target.write(chunk)
        if digest.hexdigest() != expected:
            raise ValueError(f"SHA-256 mismatch: {destination.name}")
        temporary.replace(destination)
    finally:
        temporary.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest-url", required=True)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--role", required=True, choices=["siglip", "dino", "ccip", "danbooru"])
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    manifest = args.output / "inputs.json"
    fetch(args.manifest_url, manifest, args.sha256)
    for entry in json.loads(manifest.read_text())["files"]:
        if args.role not in entry["roles"]:
            continue
        path = PurePosixPath(entry["path"])
        if path.is_absolute() or ".." in path.parts or path.parts[0] not in ("models", "images", "packages"):
            raise ValueError("Input path must stay under models/, images/ or packages/")
        fetch(entry["url"], args.output / str(path), entry["sha256"])
        print(f"Verified SHA-256: {path}")


if __name__ == "__main__":
    main()
