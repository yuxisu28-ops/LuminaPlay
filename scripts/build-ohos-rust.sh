#!/usr/bin/env bash
set -euo pipefail

# Cross-compile libovp_ffi.so for OpenHarmony / HarmonyOS (aarch64-unknown-linux-ohos)
# and place output into app/ohos/entry/libs/arm64-v8a/libovp_ffi.so.
#
# Usage:
#   OHOS_NDK_HOME=/path/to/native ./scripts/build-ohos-rust.sh [--debug|--release] [--no-strip]
#
# Required environment variable:
#   OHOS_NDK_HOME  Path to HarmonyOS Native SDK (contains llvm/ and sysroot/)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_PROFILE="${BUILD_PROFILE:-debug}"
STRIP_RELEASE=1
TARGET="aarch64-unknown-linux-ohos"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release) BUILD_PROFILE="release"; shift ;;
    --debug) BUILD_PROFILE="debug"; shift ;;
    --no-strip) STRIP_RELEASE=0; shift ;;
    -h|--help)
      sed -n '4,11p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "Error: unknown argument '$1'" >&2; exit 1 ;;
  esac
done

if [[ -z "${OHOS_NDK_HOME:-}" ]]; then
  for candidate in \
    "/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native" \
    "$HOME/Library/OpenHarmony/Sdk/12/native"; do
    if [[ -d "${candidate}" ]]; then
      OHOS_NDK_HOME="${candidate}"
      break
    fi
  done
fi

if [[ -z "${OHOS_NDK_HOME:-}" || ! -d "${OHOS_NDK_HOME}" ]]; then
  echo "Error: OHOS_NDK_HOME is not set or does not exist." >&2
  echo "Set OHOS_NDK_HOME to your HarmonyOS/OpenHarmony SDK native/ directory." >&2
  exit 1
fi

LLVM_BIN="${OHOS_NDK_HOME}/llvm/bin"
SYSROOT="${OHOS_NDK_HOME}/sysroot"
CC_BIN="${LLVM_BIN}/aarch64-unknown-linux-ohos-clang"
AR_BIN="${LLVM_BIN}/llvm-ar"
STRIP_BIN="${LLVM_BIN}/llvm-strip"

if [[ ! -x "${CC_BIN}" ]]; then
  echo "Error: OHOS clang not found at ${CC_BIN}" >&2
  exit 1
fi

if [[ -z "${LIBCLANG_PATH:-}" ]]; then
  LIBCLANG_CANDIDATES=()
  if command -v llvm-config >/dev/null 2>&1; then
    LLVM_LIBDIR="$(llvm-config --libdir 2>/dev/null || true)"
    if [[ -n "${LLVM_LIBDIR}" ]]; then
      LIBCLANG_CANDIDATES+=("${LLVM_LIBDIR}")
    fi
  fi
  while IFS= read -r llvm_dir; do
    [[ -n "${llvm_dir}" ]] && LIBCLANG_CANDIDATES+=("${llvm_dir}")
  done < <(ls -d /usr/lib/llvm-*/lib 2>/dev/null | sort -V -r || true)
  LIBCLANG_CANDIDATES+=(
    /usr/lib/x86_64-linux-gnu
    /usr/lib/aarch64-linux-gnu
    "/Library/Developer/CommandLineTools/usr/lib"
  )
  if command -v xcode-select >/dev/null 2>&1; then
    XCODE_DIR="$(xcode-select -p 2>/dev/null || true)"
    if [[ -n "${XCODE_DIR}" ]]; then
      LIBCLANG_CANDIDATES+=("${XCODE_DIR}/Toolchains/XcodeDefault.xctoolchain/usr/lib")
    fi
  fi

  for lib_dir in "${LIBCLANG_CANDIDATES[@]}"; do
    [[ -d "${lib_dir}" ]] || continue
    for lib_file in \
      "${lib_dir}"/libclang.dylib \
      "${lib_dir}"/libclang.so \
      "${lib_dir}"/libclang.so.* \
      "${lib_dir}"/libclang-*.so*; do
      if [[ -e "${lib_file}" ]]; then
        export LIBCLANG_PATH="${lib_dir}"
        break 2
      fi
    done
  done
fi

echo "==> OHOS_NDK_HOME=${OHOS_NDK_HOME}"
echo "==> HOST_CLANG=$(command -v clang || echo '<unset>')"
echo "==> LIBCLANG_PATH=${LIBCLANG_PATH:-<unset>}"

export PATH="$HOME/.cargo/bin:$PATH"
CARGO_BIN="${CARGO_BIN:-$(command -v cargo || echo "$HOME/.cargo/bin/cargo")}"
CARGO_FLAGS=()
if [[ "${BUILD_PROFILE}" == "release" ]]; then
  CARGO_FLAGS+=(--release)
fi

export "CC_aarch64_unknown_linux_ohos=${CC_BIN}"
export "AR_aarch64_unknown_linux_ohos=${AR_BIN}"
export "CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=${CC_BIN}"
export "BINDGEN_EXTRA_CLANG_ARGS_aarch64_unknown_linux_ohos=--target=${TARGET} --sysroot=${SYSROOT} -D__MUSL__"

echo "==> Building ovp-ffi for ${TARGET} (${BUILD_PROFILE})..."
"${CARGO_BIN}" build --manifest-path "${ROOT_DIR}/Cargo.toml" -p ovp-ffi --target "${TARGET}" ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"}

SRC_SO="${ROOT_DIR}/target/${TARGET}/${BUILD_PROFILE}/libovp_ffi.so"
DST_DIR="${ROOT_DIR}/app/ohos/entry/libs/arm64-v8a"
mkdir -p "${DST_DIR}"
cp "${SRC_SO}" "${DST_DIR}/libovp_ffi.so"

if [[ "${BUILD_PROFILE}" == "release" && "${STRIP_RELEASE}" -eq 1 && -x "${STRIP_BIN}" ]]; then
  "${STRIP_BIN}" --strip-unneeded "${DST_DIR}/libovp_ffi.so"
  echo "Stripped ${DST_DIR}/libovp_ffi.so"
fi

SIZE_STR="$(ls -lh "${DST_DIR}/libovp_ffi.so" | awk '{print $5}')"
echo "Copied ${SRC_SO} -> ${DST_DIR}/libovp_ffi.so (${SIZE_STR})"
