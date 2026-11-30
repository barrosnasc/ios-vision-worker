#!/usr/bin/env python3
"""Checksum the exact host-tested static codec artifacts, never compiler scratch."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib


def inventory(root):
    paths = [root / 'host/libvisionworker_jxl.a', root / 'jxl-rust-tests']
    framework = root / 'VisionWorkerJXL.xcframework'
    info = plistlib.loads((framework / 'Info.plist').read_bytes())
    slices = info['AvailableLibraries']
    assert len(slices) == 2
    assert any(s['SupportedPlatform'] == 'ios' and not s.get('SupportedPlatformVariant') and s['SupportedArchitectures'] == ['arm64'] for s in slices)
    assert any(s['SupportedPlatform'] == 'ios' and s.get('SupportedPlatformVariant') == 'simulator' and set(s['SupportedArchitectures']) == {'arm64', 'x86_64'} for s in slices)
    for entry in slices:
        assert (framework / entry['LibraryIdentifier'] / entry['LibraryPath']).is_file()
        assert (framework / entry['LibraryIdentifier'] / entry['HeadersPath'] / 'VisionWorkerJXL.h').is_file()
    paths += sorted(p for p in framework.rglob('*') if p.is_file())
    return {p.relative_to(root).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['write', 'verify'])
    parser.add_argument('root', type=Path)
    args = parser.parse_args()
    actual = inventory(args.root)
    manifest = args.root / 'artifact-sha256.json'
    if args.action == 'write':
        manifest.write_text(json.dumps(actual, sort_keys=True, indent=2) + '\n')
    elif actual != json.loads(manifest.read_text()):
        raise ValueError('Cached JXL artifact checksum/inventory mismatch; invalidate the cache')
    print(f'JXL cache {args.action}: {len(actual)} files, device arm64 + simulator arm64/x86_64 OK')


if __name__ == '__main__':
    main()
