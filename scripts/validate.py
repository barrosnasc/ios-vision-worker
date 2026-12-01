#!/usr/bin/env python3
"""Valida YAML, plist e sintaxe Swift; não substitui typecheck com o SDK iOS."""

import argparse
import ctypes
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tomllib

ROOT = Path(__file__).resolve().parents[1]


def validate_swift(grammar: str | None) -> None:
    paths = sorted((ROOT / "ios/VisionWorker").rglob("*.swift"))
    swiftc = shutil.which("swiftc")
    if swiftc and not grammar:
        subprocess.run([swiftc, "-frontend", "-parse", *map(str, paths)], check=True)
        print(f"Swift: {len(paths)} arquivos aceitos por swiftc -frontend -parse")
        return

    from tree_sitter import Language, Parser

    if grammar:
        library = ctypes.CDLL(str(Path(grammar).resolve()))
        library.tree_sitter_swift.restype = ctypes.c_void_p
        capsule = ctypes.pythonapi.PyCapsule_New
        capsule.restype = ctypes.py_object
        capsule.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p]
        language = Language(capsule(library.tree_sitter_swift(), b"tree_sitter.Language", None))
        parser = Parser(language)
    else:
        from tree_sitter_language_pack import get_parser

        parser = get_parser("swift")

    failures = []
    for path in paths:
        tree = parser.parse(path.read_bytes())
        if not tree.root_node.has_error:
            continue
        nodes = [tree.root_node]
        while nodes:
            node = nodes.pop()
            if node.type == "ERROR" or node.is_missing:
                failures.append(f"{path.relative_to(ROOT)}:{node.start_point.row + 1}: {node.type}")
            nodes.extend(reversed(node.children))
    if failures:
        raise ValueError("\n".join(failures))
    print(f"Swift: {len(paths)} arquivos sem ERROR/nós ausentes no parser Tree-sitter")


def validate_config() -> None:
    import yaml

    # BaseLoader preserva `on`, YES e NO como texto; evita a coerção de YAML 1.1.
    configs = {}
    for path in sorted(ROOT.rglob("*.yml")):
        if any(part.startswith(".") and part != ".github" for part in path.relative_to(ROOT).parts):
            continue
        with path.open() as stream:
            configs[path.relative_to(ROOT).as_posix()] = yaml.load(stream, Loader=yaml.BaseLoader)
        print(f"YAML: {path.relative_to(ROOT)}")

    workflow = configs[".github/workflows/build-ios-ipa.yml"]
    assert workflow["on"]["push"]["branches"] == ["main"]
    assert "workflow_dispatch" in workflow["on"]
    runners = workflow["on"]["workflow_dispatch"]["inputs"]["macos_runner"]
    assert runners["default"] == "macos-15"
    assert runners["options"] == ["macos-15", "macos-15-intel"]
    assert workflow["jobs"]["build"]["runs-on"] == "${{ inputs.macos_runner || 'macos-15' }}"
    jobs = workflow["jobs"]
    assert jobs["validate"]["runs-on"] == jobs["wasm"]["runs-on"] == "ubuntu-24.04"
    assert jobs["wasm"]["needs"] == "validate"
    assert jobs["codec"]["needs"] == "validate"
    assert jobs["codec"]["runs-on"] == jobs["build"]["runs-on"]
    assert set(jobs["build"]["needs"]) == {"validate", "wasm", "codec"}
    for job in jobs.values():
        for step in job["steps"]:
            if "run" in step:
                subprocess.run(["bash", "-n"], input=step["run"], text=True, check=True)
            if step.get("uses", "").startswith("actions/cache"):
                paths = step["with"]["path"]
                # SDK PCM/PCH files retain mtimes from an earlier runner image.
                # Never cache the containing DerivedData/module directories.
                assert not any(name in paths for name in (
                    "DerivedData", "ModuleCache", "SDKStatCaches"
                )), f"Unsafe Xcode cache: {paths}"
    subprocess.run(["bash", "-n", str(ROOT / "scripts/ci-apple-toolchain.sh")], check=True)
    steps = jobs["build"]["steps"]
    assert any(step.get("if") == "always()" and
               step.get("uses", "").startswith("actions/upload-artifact") for step in steps)

    project = configs["ios/VisionWorker/project.yml"]
    assert project["targets"]["VisionWorker"]["type"] == "application"
    assert project["settings"]["base"]["CODE_SIGNING_ALLOWED"] == "NO"
    for target in project["targets"].values():
        for source in target["sources"]:
            assert (ROOT / "ios/VisionWorker" / source["path"]).is_dir()

    with (ROOT / "ios/VisionWorker/Resources/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    assert 1 <= info["WorkerPort"] <= 65535
    assert info["NSLocalNetworkUsageDescription"]
    assert info["CFBundlePackageType"] == "APPL"
    settings = project["settings"]["base"]
    assert info["CFBundleShortVersionString"] == "$(MARKETING_VERSION)"
    assert info["CFBundleVersion"] == "$(CURRENT_PROJECT_VERSION)"
    assert len(settings["MARKETING_VERSION"].split(".")) == 3
    assert all(part.isdigit() for part in settings["MARKETING_VERSION"].split("."))
    assert int(settings["CURRENT_PROJECT_VERSION"]) > 0
    for crate in ("Examples", "JXLEncoder"):
        directory = ROOT / "ios/VisionWorker" / crate
        with (directory / "Cargo.toml").open("rb") as stream:
            package = tomllib.load(stream)["package"]
        with (directory / "Cargo.lock").open("rb") as stream:
            packages = tomllib.load(stream)["package"]
        locked = next(item for item in packages if item["name"] == package["name"])
        assert package["version"] == locked["version"] == settings["MARKETING_VERSION"]
    assert project["targets"]["VisionWorker"]["settings"]["base"]["SWIFT_OBJC_BRIDGING_HEADER"] == "Sources/Runtime/VisionWorker-Bridging-Header.h"
    subprocess.run(["bash", "-n", str(ROOT / "scripts/build-jxl.sh")], check=True)
    print(f"Versão sincronizada: {settings['MARKETING_VERSION']} ({settings['CURRENT_PROJECT_VERSION']})")
    print("Plist, contratos básicos da configuração e bash dos steps: OK")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--swift-grammar", help="Biblioteca .so/.dylib Tree-sitter Swift existente (opcional)")
    args = parser.parse_args()
    validate_config()
    validate_swift(args.swift_grammar)


if __name__ == "__main__":
    try:
        main()
    except (ImportError, ValueError, AssertionError, subprocess.CalledProcessError) as error:
        print(f"Validação falhou: {error}", file=sys.stderr)
        sys.exit(1)
