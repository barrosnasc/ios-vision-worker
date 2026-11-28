# Explicit SDK/architecture for bundled C/C++ dependencies. No signing, no
# executable try-runs while cross-compiling device or either simulator slice.
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_OSX_ARCHITECTURES "$ENV{VW_JXL_ARCH}" CACHE STRING "" FORCE)
set(CMAKE_OSX_SYSROOT "$ENV{VW_JXL_SDK}" CACHE STRING "" FORCE)
set(CMAKE_OSX_DEPLOYMENT_TARGET "18.0" CACHE STRING "" FORCE)
# Keep compile+link probes: static-only probes falsely accept fuzzer-no-link
# and Brotli's Emscripten test, enabling a target with no main() on iOS.
# CMake never runs these target executables while cross-compiling.
set(CMAKE_TRY_COMPILE_TARGET_TYPE EXECUTABLE)
set(JPEGXL_ENABLE_FUZZERS OFF CACHE BOOL "No fuzzer executables in the iOS codec" FORCE)
set(JPEGXL_ENABLE_DEVTOOLS OFF CACHE BOOL "No developer tools in the iOS codec" FORCE)
set(CMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO)
