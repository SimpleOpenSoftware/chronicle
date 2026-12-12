#!/usr/bin/env bash
set -euo pipefail

# Build chronicle-mobile-core as an iOS XCFramework + Swift UniFFI bindings.
# Run on macOS with Xcode and Rust iOS targets installed:
#   rustup target add aarch64-apple-ios aarch64-apple-ios-sim

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IOS_DIR="$(cd "$CORE_DIR/../ios" && pwd)"
GENERATED_DIR="$IOS_DIR/Generated"
FRAMEWORKS_DIR="$IOS_DIR/Frameworks"
HEADERS_DIR="$CORE_DIR/target/uniffi-ios-headers"
XCFRAMEWORK_PATH="$FRAMEWORKS_DIR/ChronicleMobileCoreFFI.xcframework"

cd "$CORE_DIR"

echo "==> Checking Rust iOS targets..."
for target in aarch64-apple-ios aarch64-apple-ios-sim; do
  if ! rustup target list --installed | grep -qx "$target"; then
    echo "Installing missing Rust target: $target"
    rustup target add "$target"
  fi
done

echo "==> Building release static libraries for iOS device & simulator..."
cargo build --release --target aarch64-apple-ios
cargo build --release --target aarch64-apple-ios-sim

echo "==> Generating Swift bindings via UniFFI..."
rm -rf "$GENERATED_DIR" "$HEADERS_DIR"
mkdir -p "$GENERATED_DIR" "$HEADERS_DIR" "$FRAMEWORKS_DIR"

# Build host cdylib so uniffi-bindgen can extract metadata cleanly
cargo build --release --lib
HOST_DYLIB="$(find target/release -maxdepth 1 -name 'libchronicle_mobile_core.*' \( -name '*.dylib' -o -name '*.so' \) | head -n 1)"
if [[ -z "$HOST_DYLIB" ]]; then
  echo "ERROR: Could not locate host dynamic library for uniffi-bindgen" >&2
  exit 1
fi

cargo run --bin uniffi-bindgen -- generate \
  --library "$HOST_DYLIB" \
  --language swift \
  --out-dir "$GENERATED_DIR"

# Prepare headers directory with module.modulemap for XCFramework consumption
mv "$GENERATED_DIR/chronicle_mobile_coreFFI.h" "$HEADERS_DIR/"
mv "$GENERATED_DIR/chronicle_mobile_coreFFI.modulemap" "$HEADERS_DIR/module.modulemap"

echo "==> Packaging XCFramework at $XCFRAMEWORK_PATH..."
rm -rf "$XCFRAMEWORK_PATH"
xcodebuild -create-xcframework \
  -library "$CORE_DIR/target/aarch64-apple-ios/release/libchronicle_mobile_core.a" \
  -headers "$HEADERS_DIR" \
  -library "$CORE_DIR/target/aarch64-apple-ios-sim/release/libchronicle_mobile_core.a" \
  -headers "$HEADERS_DIR" \
  -output "$XCFRAMEWORK_PATH"

echo "==> Done!"
echo "    Swift bindings: $GENERATED_DIR/chronicle_mobile_core.swift"
echo "    XCFramework:    $XCFRAMEWORK_PATH"
