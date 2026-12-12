#!/usr/bin/env python3
"""Install a declarative GGUF package into an existing app's Documents over AFC.

Requires pymobiledevice3. Does not install/sign the app or alter Apple accounts.
The profile is published last, after hashes and transferred file sizes pass.
"""
import argparse
import asyncio
import hashlib
import json
from pathlib import Path


async def install(args):
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.house_arrest import HouseArrestService
    profile_data = args.profile.read_bytes()
    profile = json.loads(profile_data)
    role = profile["role"]
    if not (1 <= len(role) <= 64) or any(c not in "abcdefghijklmnopqrstuvwxyz0123456789_-" for c in role):
        raise ValueError("Invalid role")
    if profile["schema"] != 1 or profile["kind"] != "gguf_embedding" or len(profile_data) > 65536:
        raise ValueError("Unsupported profile")
    for file in profile["files"]:
        name = file["name"]
        if Path(name).name != name or "\\" in name or name.startswith("."):
            raise ValueError("Invalid artifact path")
        source = args.source / name
        if source.stat().st_size != file["bytes"]:
            raise ValueError("Artifact size mismatch: " + name)
        with source.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != file["sha256"]:
                raise ValueError("Artifact hash mismatch: " + name)
    device = await create_using_usbmux(usbmux_address=args.usbmux_address, connection_type=args.connection)
    try:
        async with await HouseArrestService.create(device, args.bundle_id, documents_only=True) as app:
            directory = "/Documents/models/" + role
            await app.makedirs(directory)
            for file in profile["files"]:
                source = args.source / file["name"]
                target = directory + "/" + file["name"]
                if await app.exists(target):
                    if int((await app.stat(target))["st_size"]) == file["bytes"]:
                        print(file["name"] + ": present; device verifies SHA-256 before loading", flush=True)
                        continue
                    raise ValueError("Existing destination has a different size; use a new role or remove it explicitly")
                await app.push(source, target + ".uploading", progress_bar=True)
                if int((await app.stat(target + ".uploading"))["st_size"]) != file["bytes"]:
                    raise ValueError("Transfer size mismatch")
                await app.rename(target + ".uploading", target)
            target = directory + "/profile.json"
            if await app.exists(target):
                if await app.get_file_contents(target) == profile_data:
                    print("Profile already installed")
                    return
                raise ValueError("Existing profile differs; install a new role to preserve the active contract")
            await app.push(args.profile, target + ".uploading")
            await app.rename(target + ".uploading", target)
            print("Installed role: " + role)
    finally:
        await device.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--usbmux-address")
    parser.add_argument("--connection", choices=["USB", "Network"])
    asyncio.run(install(parser.parse_args()))
