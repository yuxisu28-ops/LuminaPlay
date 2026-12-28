#!/usr/bin/env bash
set -euo pipefail

# Cross-compile libovp_ffi.a for iOS simulator (x86_64) and device (arm64)
# and package into app/ios/OvpFfi/OvpFfi.xcframework.
#
# Usage:
#   ./scripts/build-ios-rust.sh [--target sim|device|all] [--debug|--release]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET_MODE="all"
BUILD_PROFILE="release"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      [[ $# -ge 2 ]] || { echo "Error: --target requires sim|device|all" >&2; exit 1; }
      TARGET_MODE="$2"
      shift 2
      ;;
    --release)
      BUILD_PROFILE="release"
      shift
      ;;
    --debug)
      BUILD_PROFILE="debug"
      shift
      ;;
    -h|--help)
      sed -n '4,9p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Error: unknown argument '$1'" >&2
      exit 1
      ;;
  esac
done

case "${TARGET_MODE}" in
  sim|device|all) ;;
  *) echo "Error: unsupported --target '${TARGET_MODE}' (expected sim|device|all)" >&2; exit 1 ;;
esac

export PATH="$HOME/.cargo/bin:$PATH"
CARGO_BIN="${CARGO_BIN:-$(command -v cargo || echo "$HOME/.cargo/bin/cargo")}"
DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
export DEVELOPER_DIR
export IPHONEOS_DEPLOYMENT_TARGET=15.0

if [[ -z "${LIBCLANG_PATH:-}" ]]; then
  for candidate in \
    "${DEVELOPER_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/lib" \
    "/Library/Developer/CommandLineTools/usr/lib"; do
    if [[ -f "${candidate}/libclang.dylib" ]]; then
      export LIBCLANG_PATH="${candidate}"
      break
    fi
  done
fi

CARGO_FLAGS=()
if [[ "${BUILD_PROFILE}" == "release" ]]; then
  CARGO_FLAGS+=(--release)
fi

XCFRAMEWORK_ARGS=()
HEADERS_TMP="$(mktemp -d)"
SIM_FAT_TMP="$(mktemp -d)"
trap 'rm -rf "${HEADERS_TMP}" "${SIM_FAT_TMP}"' EXIT
cp "${ROOT_DIR}/app/ios/Runner/ovp_ffi.h" "${HEADERS_TMP}/ovp_ffi.h"

build_sim() {
  local sdk clang ar flags
  sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  clang="$(xcrun --sdk iphonesimulator -f clang)"
  ar="$(xcrun --sdk iphonesimulator -f ar)"
  flags="-isysroot ${sdk} -mios-simulator-version-min=15.0"

  echo "==> Building ovp-ffi for x86_64-apple-ios (${BUILD_PROFILE}, iOS Sim 15.0+)..."
  env \
    CC_x86_64_apple_ios="${clang}" \
    AR_x86_64_apple_ios="${ar}" \
    CFLAGS_x86_64_apple_ios="${flags}" \
    BINDGEN_EXTRA_CLANG_ARGS_x86_64_apple_ios="--sysroot=${sdk} -mios-simulator-version-min=15.0" \
    "${CARGO_BIN}" build \
      --manifest-path "${ROOT_DIR}/Cargo.toml" \
      -p ovp-ffi \
      --lib \
      --target x86_64-apple-ios \
      "${CARGO_FLAGS[@]}"

  echo "==> Building ovp-ffi for aarch64-apple-ios-sim (${BUILD_PROFILE}, iOS Sim 15.0+)..."
  env \
    CC_aarch64_apple_ios_sim="${clang}" \
    AR_aarch64_apple_ios_sim="${ar}" \
    CFLAGS_aarch64_apple_ios_sim="${flags}" \
    BINDGEN_EXTRA_CLANG_ARGS_aarch64_apple_ios_sim="--sysroot=${sdk} -mios-simulator-version-min=15.0" \
    "${CARGO_BIN}" build \
      --manifest-path "${ROOT_DIR}/Cargo.toml" \
      -p ovp-ffi \
      --lib \
      --target aarch64-apple-ios-sim \
      "${CARGO_FLAGS[@]}"

  echo "==> Creating universal simulator libovp_ffi.a via lipo..."
  lipo -create \
    "${ROOT_DIR}/target/x86_64-apple-ios/${BUILD_PROFILE}/libovp_ffi.a" \
    "${ROOT_DIR}/target/aarch64-apple-ios-sim/${BUILD_PROFILE}/libovp_ffi.a" \
    -output "${SIM_FAT_TMP}/libovp_ffi.a"

  XCFRAMEWORK_ARGS+=(-library "${SIM_FAT_TMP}/libovp_ffi.a" -headers "${HEADERS_TMP}")
}

build_device() {
  local sdk clang ar flags
  sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
  clang="$(xcrun --sdk iphoneos -f clang)"
  ar="$(xcrun --sdk iphoneos -f ar)"
  flags="-isysroot ${sdk} -miphoneos-version-min=15.0"

  echo "==> Building ovp-ffi for aarch64-apple-ios (${BUILD_PROFILE}, iOS 15.0+)..."
  env \
    CC_aarch64_apple_ios="${clang}" \
    AR_aarch64_apple_ios="${ar}" \
    CFLAGS_aarch64_apple_ios="${flags}" \
    BINDGEN_EXTRA_CLANG_ARGS_aarch64_apple_ios="--sysroot=${sdk} -miphoneos-version-min=15.0" \
    "${CARGO_BIN}" build \
      --manifest-path "${ROOT_DIR}/Cargo.toml" \
      -p ovp-ffi \
      --lib \
      --target aarch64-apple-ios \
      "${CARGO_FLAGS[@]}"

  XCFRAMEWORK_ARGS+=(-library "${ROOT_DIR}/target/aarch64-apple-ios/${BUILD_PROFILE}/libovp_ffi.a" -headers "${HEADERS_TMP}")
}

if [[ "${TARGET_MODE}" == "sim" || "${TARGET_MODE}" == "all" ]]; then
  build_sim
fi
if [[ "${TARGET_MODE}" == "device" || "${TARGET_MODE}" == "all" ]]; then
  build_device
fi

OUT_DIR="${ROOT_DIR}/app/ios/OvpFfi"
OUT_XCF="${OUT_DIR}/OvpFfi.xcframework"
mkdir -p "${OUT_DIR}"
rm -rf "${OUT_XCF}"

echo "==> Creating ${OUT_XCF}..."
xcodebuild -create-xcframework "${XCFRAMEWORK_ARGS[@]}" -output "${OUT_XCF}"
ls -lh "${OUT_XCF}"
