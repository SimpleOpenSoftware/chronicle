#!/usr/bin/env bash
set -euo pipefail

# Build chronicle-mobile-core shared libraries (.so) + Kotlin UniFFI bindings for Android.
# Prerequisites:
#   cargo install cargo-ndk
#   rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
#   ANDROID_NDK_HOME set to Android NDK r26+

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ANDROID_DIR="$CORE_DIR/../android"
JNI_LIBS_DIR="$ANDROID_DIR/app/src/main/jniLibs"
KOTLIN_OUT_DIR="$ANDROID_DIR/app/src/main/java"

cd "$CORE_DIR"

if ! command -v cargo-ndk >/dev/null 2>&1; then
  echo "ERROR: cargo-ndk is required. Install with: cargo install cargo-ndk" >&2
  exit 1
fi

echo "==> Building Android JNI libraries via cargo-ndk..."
mkdir -p "$JNI_LIBS_DIR" "$KOTLIN_OUT_DIR"
cargo ndk \
  -t arm64-v8a \
  -t armeabi-v7a \
  -t x86_64 \
  -o "$JNI_LIBS_DIR" \
  build --release

echo "==> Generating Kotlin bindings via UniFFI..."
cargo run --bin uniffi-bindgen -- generate \
  --library "$JNI_LIBS_DIR/arm64-v8a/libchronicle_mobile_core.so" \
  --language kotlin \
  --out-dir "$KOTLIN_OUT_DIR"

echo "==> Done!"
echo "    JNI libs:        $JNI_LIBS_DIR"
echo "    Kotlin bindings: $KOTLIN_OUT_DIR"
