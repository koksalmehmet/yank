#!/bin/sh
# Fetches transcribe.cpp at the commit pinned in docs/transcribe-cpp/README.md and builds the
# xcframework the TranscribeCpp Swift package expects. Run from the repository root.
set -eu
repo=https://github.com/anomalyco/transcribe.cpp
commit=5c01a045f55ba0068b61f1a82a2628aa7bf8919f
dir=vendor/transcribe.cpp
if [ ! -d "$dir/.git" ]; then
  git clone --filter=blob:none "$repo" "$dir"
fi
git -C "$dir" fetch --quiet origin "$commit"
git -C "$dir" checkout --quiet "$commit"
if [ ! -d "$dir/bindings/swift/build-apple/TranscribeCpp.xcframework" ]; then
  (cd "$dir" && scripts/ci/build_xcframework.sh)
fi
