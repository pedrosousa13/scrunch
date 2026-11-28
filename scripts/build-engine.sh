#!/usr/bin/env bash
# Builds the Rust engine and packages it for Swift:
#   app/Frameworks/ScrunchEngineFFI.xcframework  (static library + C header)
#   app/Sources/ScrunchEngine/scrunch_engine.swift  (UniFFI-generated binding)
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v cmake >/dev/null; then
  echo "cmake is missing; the engine builds jpegli (libjxl) with it. Install it with: brew install cmake" >&2
  exit 1
fi
if ! [[ -f engine/third_party/libjxl/lib/jpegli/encode.cc ]]; then
  echo "The engine's C++ sources are missing. Run: git submodule update --init --depth 1" >&2
  exit 1
fi

export MACOSX_DEPLOYMENT_TARGET=26.0
cargo build --release -p scrunch-engine -p uniffi-bindgen

gen=target/uniffi-swift
rm -rf "$gen" && mkdir -p "$gen/headers"
target/release/uniffi-bindgen generate \
  --library target/release/libscrunch_engine.dylib \
  --language swift --out-dir "$gen"
mv "$gen/scrunch_engineFFI.h" "$gen/headers/"
mv "$gen/scrunch_engineFFI.modulemap" "$gen/headers/module.modulemap"

mkdir -p app/Sources/ScrunchEngine app/Frameworks
cp "$gen/scrunch_engine.swift" app/Sources/ScrunchEngine/
rm -rf app/Frameworks/ScrunchEngineFFI.xcframework
xcodebuild -create-xcframework \
  -library target/release/libscrunch_engine.a -headers "$gen/headers" \
  -output app/Frameworks/ScrunchEngineFFI.xcframework >/dev/null
