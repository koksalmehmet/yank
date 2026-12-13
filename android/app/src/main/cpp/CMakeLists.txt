# SPDX-FileCopyrightText: 2026 koksalmehmet
# SPDX-License-Identifier: AGPL-3.0-only
#
# The speech engine for Yank on Android: transcribe.cpp (MIT) at the commit every Yank client pins
# (docs/transcribe-cpp/README.md), in one JNI library, arm64-v8a only. The build follows the one in Hex's Android app
# (MIT, github.com/anomalyco/hex), which keeps a keyboard's process free of code that forks or loads other code.
cmake_minimum_required(VERSION 3.22)
project(yankspeech LANGUAGES C CXX)

include(ExternalProject)
find_program(PATCH_EXECUTABLE patch REQUIRED)

set(YANK_ENGINE_FLAGS "-fvisibility=hidden -ffunction-sections -fdata-sections")

# The tarball is fetched at the pinned commit and checked against its SHA-256 (computed from the codeload URL below on
# 2026-12-07; the same URL gave the same hash twice). A changed hash fails the build.
#   ggml-no-debugger.patch  ggml_abort prints its backtrace in process instead of forking gdb or lldb (from Hex, MIT).
#   transcribe-archs.patch  leaves only Parakeet, Whisper, Sortformer and Silero VAD in the model registry, so the linker drops
#                           every other family. Either patch failing to apply fails the build.
ExternalProject_Add(transcribe_cpp
    URL https://codeload.github.com/anomalyco/transcribe.cpp/tar.gz/5c01a045f55ba0068b61f1a82a2628aa7bf8919f
    URL_HASH SHA256=911004bff25115288278e336c072498d53fc09841a85b2a1e02545fd85eb8bda
    TLS_VERIFY ON
    DOWNLOAD_EXTRACT_TIMESTAMP ON
    PATCH_COMMAND ${PATCH_EXECUTABLE} -p1 -N -t -F0 -i ${CMAKE_CURRENT_LIST_DIR}/ggml-no-debugger.patch
        COMMAND ${PATCH_EXECUTABLE} -p1 -N -t -F0 -i ${CMAKE_CURRENT_LIST_DIR}/transcribe-archs.patch
    CMAKE_ARGS -DCMAKE_TOOLCHAIN_FILE=${CMAKE_TOOLCHAIN_FILE} -DANDROID_ABI=${ANDROID_ABI}
        -DANDROID_PLATFORM=${ANDROID_PLATFORM} -DANDROID_STL=${ANDROID_STL}
        -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=${ANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES}
        -DCMAKE_MAKE_PROGRAM=${CMAKE_MAKE_PROGRAM} -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON
        "-DCMAKE_C_FLAGS=${YANK_ENGINE_FLAGS}" "-DCMAKE_CXX_FLAGS=${YANK_ENGINE_FLAGS} -fvisibility-inlines-hidden"
        -DTRANSCRIBE_BUILD_TESTS=OFF -DTRANSCRIBE_BUILD_EXAMPLES=OFF -DTRANSCRIBE_BUILD_TOOLS=OFF -DTRANSCRIBE_METAL=OFF
        -DTRANSCRIBE_VULKAN=OFF -DTRANSCRIBE_USE_SYSTEM_BLAS=OFF -DTRANSCRIBE_USE_OPENMP=OFF -DTRANSCRIBE_BUILD_SHARED=OFF
        -DTRANSCRIBE_GGML_BACKEND_DL=OFF -DTRANSCRIBE_INSTALL=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_LLAMAFILE=OFF
        -DGGML_CPU_ARM_ARCH=armv8-a
    INSTALL_COMMAND ""
    BUILD_BYPRODUCTS <BINARY_DIR>/src/libtranscribe.a <BINARY_DIR>/ggml/src/libggml.a
        <BINARY_DIR>/ggml/src/libggml-cpu.a <BINARY_DIR>/ggml/src/libggml-base.a)
ExternalProject_Get_Property(transcribe_cpp SOURCE_DIR BINARY_DIR)

add_library(yankspeech SHARED yankspeech.cpp)
add_dependencies(yankspeech transcribe_cpp)
target_compile_features(yankspeech PRIVATE cxx_std_17)
set_target_properties(yankspeech PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)
target_include_directories(yankspeech PRIVATE ${SOURCE_DIR}/include)
target_link_libraries(yankspeech PRIVATE -Wl,--start-group ${BINARY_DIR}/src/libtranscribe.a ${BINARY_DIR}/ggml/src/libggml.a
    ${BINARY_DIR}/ggml/src/libggml-cpu.a ${BINARY_DIR}/ggml/src/libggml-base.a -Wl,--end-group android log)
target_link_options(yankspeech PRIVATE -Wl,--gc-sections -Wl,--exclude-libs,ALL)
# Fails the build when the library imports a call that starts a process or loads code, or exports more than JNI entries.
add_custom_command(TARGET yankspeech POST_BUILD VERBATIM
    COMMAND ${CMAKE_COMMAND} -DNM=${CMAKE_NM} -DLIB=$<TARGET_FILE:yankspeech> -P ${CMAKE_CURRENT_LIST_DIR}/check-imports.cmake)
