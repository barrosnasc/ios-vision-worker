# Explicit SDK/architecture for bundled C/C++ dependencies. No signing, no
# executable try-runs while cross-compiling device or either simulator slice.
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_OSX_ARCHITECTURES "$ENV{VW_JXL_ARCH}" CACHE STRING "" FORCE)
set(CMAKE_OSX_SYSROOT "$ENV{VW_JXL_SDK}" CACHE STRING "" FORCE)
set(CMAKE_OSX_DEPLOYMENT_TARGET "18.0" CACHE STRING "" FORCE)
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
set(CMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO)
