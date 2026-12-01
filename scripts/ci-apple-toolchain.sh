#!/usr/bin/env bash
# Binary codec artifacts must match the Apple toolchain and host architecture.
set -euo pipefail
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
xcrun --sdk iphoneos --show-sdk-build-version
xcrun --sdk iphonesimulator --show-sdk-version
xcrun --sdk iphonesimulator --show-sdk-build-version
xcrun clang --version
sw_vers -productVersion
uname -m
