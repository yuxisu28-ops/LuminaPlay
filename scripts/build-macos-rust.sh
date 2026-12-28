#!/usr/bin/env bash
set -euo pipefail

# Build libovp_ffi.dylib for macOS and place it in app/macos/OvpFfi/libovp_ffi.dylib
# with install_name set to @rpath/libovp_ffi.dylib.
#
# Usage:
#   ./scripts/build-macos-rust.sh [--arch host|x86_64|arm64|universal] [--debug|--release]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH_MODE="host"
BUILD_PROFILE="release"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      [[ $# -ge 2 ]] || { echo "Error: --arch requires host|x86_64|arm64|universal" >&2; exit 1; }
      ARCH_MODE="$2"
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
      sed -n '4,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Error: unknown argument '$1'" >&2
      exit 1
      ;;
  esac
done

export PATH="$HOME/.cargo/bin:$PATH"
CARGO_BIN="${CARGO_BIN:-$(command -v cargo || echo "$HOME/.cargo/bin/cargo")}"
export MACOSX_DEPLOYMENT_TARGET=12.0

CARGO_FLAGS=()
if [[ "${BUILD_PROFILE}" == "release" ]]; then
  CARGO_FLAGS+=(--release)
fi

OUT_DIR="${ROOT_DIR}/app/macos/OvpFfi"
OUT_DYLIB="${OUT_DIR}/libovp_ffi.dylib"
mkdir -p "${OUT_DIR}"

build_target() {
  local triple="$1"
  echo "==> Building ovp-ffi for ${triple} (${BUILD_PROFILE}, macOS 12.0+)..."
  "${CARGO_BIN}" build \
    --manifest-path "${ROOT_DIR}/Cargo.toml" \
    -p ovp-ffi \
    --lib \
    --target "${triple}" \
    "${CARGO_FLAGS[@]}"
}

case "${ARCH_MODE}" in
  host)
    HOST_ARCH="$(uname -m)"
    if [[ "${HOST_ARCH}" == "arm64" ]]; then
      TRIPLE="aarch64-apple-darwin"
    else
      TRIPLE="x86_64-apple-darwin"
    fi
    build_target "${TRIPLE}"
    cp "${ROOT_DIR}/target/${TRIPLE}/${BUILD_PROFILE}/libovp_ffi.dylib" "${OUT_DYLIB}"
    ;;
  x86_64)
    build_target "x86_64-apple-darwin"
    cp "${ROOT_DIR}/target/x86_64-apple-darwin/${BUILD_PROFILE}/libovp_ffi.dylib" "${OUT_DYLIB}"
    ;;
  arm64)
    build_target "aarch64-apple-darwin"
    cp "${ROOT_DIR}/target/aarch64-apple-darwin/${BUILD_PROFILE}/libovp_ffi.dylib" "${OUT_DYLIB}"
    ;;
  universal)
    build_target "x86_64-apple-darwin"
    build_target "aarch64-apple-darwin"
    lipo -create \
      "${ROOT_DIR}/target/x86_64-apple-darwin/${BUILD_PROFILE}/libovp_ffi.dylib" \
      "${ROOT_DIR}/target/aarch64-apple-darwin/${BUILD_PROFILE}/libovp_ffi.dylib" \
      -output "${OUT_DYLIB}"
    ;;
  *)
    echo "Error: unsupported --arch '${ARCH_MODE}' (expected host|x86_64|arm64|universal)" >&2
    exit 1
    ;;
esac

install_name_tool -id "@rpath/libovp_ffi.dylib" "${OUT_DYLIB}"
echo "==> Ready: ${OUT_DYLIB}"
otool -D "${OUT_DYLIB}"
ls -lh "${OUT_DYLIB}"
