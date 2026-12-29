#!/usr/bin/env bash
set -euo pipefail

# Cross-compile libovp_ffi.so for Android (x86_64 emulator, arm64-v8a & armeabi-v7a TVs/phones)
# and place outputs directly into app/android/app/src/main/jniLibs/<abi>/.
#
# Usage:
#   ./scripts/build-android-rust.sh [--abi x86_64|arm64-v8a|armeabi-v7a|devices|all] [--debug|--release] [--no-strip]
#
# Optional environment variables:
#   ANDROID_HOME      Android SDK root (default: "$HOME/Library/Android/sdk")
#   ANDROID_NDK_HOME  Explicit NDK dir (auto-detects latest under $ANDROID_HOME/ndk/)
#   ANDROID_API       Min Android API level (default: 24, Android 7.0+)
#   ANDROID_TARGETS   Space-separated targets (default: "x86_64-linux-android")
#   BUILD_PROFILE     "debug" (default) or "release"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
ANDROID_API="${ANDROID_API:-24}"
ANDROID_TARGETS="${ANDROID_TARGETS:-x86_64-linux-android}"
BUILD_PROFILE="${BUILD_PROFILE:-debug}"
STRIP_RELEASE=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --abi)
      [[ $# -ge 2 ]] || { echo "Error: --abi requires a value (x86_64|arm64-v8a|armeabi-v7a|devices|all)" >&2; exit 1; }
      case "$2" in
        x86_64) ANDROID_TARGETS="x86_64-linux-android" ;;
        arm64-v8a) ANDROID_TARGETS="aarch64-linux-android" ;;
        armeabi-v7a) ANDROID_TARGETS="armv7-linux-androideabi" ;;
        devices) ANDROID_TARGETS="armv7-linux-androideabi aarch64-linux-android" ;;
        all) ANDROID_TARGETS="x86_64-linux-android aarch64-linux-android armv7-linux-androideabi" ;;
        *) echo "Error: unsupported --abi value '$2' (expected x86_64|arm64-v8a|armeabi-v7a|devices|all)" >&2; exit 1 ;;
      esac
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
    --no-strip)
      STRIP_RELEASE=0
      shift
      ;;
    -h|--help)
      sed -n '4,15p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Error: unknown argument '$1'" >&2
      exit 1
      ;;
  esac
done

if [[ -z "${ANDROID_NDK_HOME:-}" ]]; then
  if [[ -d "${ANDROID_HOME}/ndk" ]]; then
    ANDROID_NDK_HOME="$(ls -d "${ANDROID_HOME}/ndk/"* 2>/dev/null | sort -V | tail -n 1 || true)"
  fi
fi

if [[ -z "${ANDROID_NDK_HOME:-}" || ! -d "${ANDROID_NDK_HOME}" ]]; then
  echo "Error: Android NDK not found under ${ANDROID_HOME}/ndk." >&2
  echo "Install NDK via Android SDK Manager or set ANDROID_NDK_HOME." >&2
  exit 1
fi

HOST_TAG=""
for candidate in darwin-x86_64 darwin-arm64 linux-x86_64; do
  if [[ -d "${ANDROID_NDK_HOME}/toolchains/llvm/prebuilt/${candidate}" ]]; then
    HOST_TAG="${candidate}"
    break
  fi
done

if [[ -z "${HOST_TAG}" ]]; then
  echo "Error: could not locate LLVM prebuilt directory inside ${ANDROID_NDK_HOME}" >&2
  exit 1
fi

TOOLCHAIN="${ANDROID_NDK_HOME}/toolchains/llvm/prebuilt/${HOST_TAG}"
SYSROOT="${TOOLCHAIN}/sysroot"
STRIP_BIN="${TOOLCHAIN}/bin/llvm-strip"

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

echo "==> ANDROID_NDK_HOME=${ANDROID_NDK_HOME}"
echo "==> HOST_CLANG=$(command -v clang || echo '<unset>')"
echo "==> LIBCLANG_PATH=${LIBCLANG_PATH:-<unset>}"

export PATH="$HOME/.cargo/bin:$PATH"
CARGO_BIN="${CARGO_BIN:-$(command -v cargo || echo "$HOME/.cargo/bin/cargo")}"
CARGO_FLAGS=()
if [[ "${BUILD_PROFILE}" == "release" ]]; then
  CARGO_FLAGS+=(--release)
fi

for target in ${ANDROID_TARGETS}; do
  case "${target}" in
    x86_64-linux-android)
      ABI_DIR="x86_64"
      CLANG_PREFIX="x86_64-linux-android${ANDROID_API}"
      BINDGEN_TRIPLE="${CLANG_PREFIX}"
      ENV_KEY="X86_64_LINUX_ANDROID"
      ;;
    aarch64-linux-android)
      ABI_DIR="arm64-v8a"
      CLANG_PREFIX="aarch64-linux-android${ANDROID_API}"
      BINDGEN_TRIPLE="${CLANG_PREFIX}"
      ENV_KEY="AARCH64_LINUX_ANDROID"
      ;;
    armv7-linux-androideabi)
      ABI_DIR="armeabi-v7a"
      CLANG_PREFIX="armv7a-linux-androideabi${ANDROID_API}"
      BINDGEN_TRIPLE="${CLANG_PREFIX}"
      ENV_KEY="ARMV7_LINUX_ANDROIDEABI"
      ;;
    *)
      echo "Unsupported Android Rust target: ${target}" >&2
      exit 1
      ;;
  esac

  CC_BIN="${TOOLCHAIN}/bin/${CLANG_PREFIX}-clang"
  AR_BIN="${TOOLCHAIN}/bin/llvm-ar"

  if [[ ! -x "${CC_BIN}" ]]; then
    echo "Error: Android clang not found at ${CC_BIN}" >&2
    exit 1
  fi

  echo "==> Building ovp-ffi for ${target} (${BUILD_PROFILE}, API ${ANDROID_API})..."
  BINDGEN_ARGS="--target=${BINDGEN_TRIPLE} --sysroot=${SYSROOT}"
  export "CC_${target//-/_}=${CC_BIN}"
  export "AR_${target//-/_}=${AR_BIN}"
  export "CARGO_TARGET_${ENV_KEY}_LINKER=${CC_BIN}"
  export "BINDGEN_EXTRA_CLANG_ARGS_${target//-/_}=${BINDGEN_ARGS}"

  "${CARGO_BIN}" build --manifest-path "${ROOT_DIR}/Cargo.toml" -p ovp-ffi --target "${target}" ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"}

  SRC_SO="${ROOT_DIR}/target/${target}/${BUILD_PROFILE}/libovp_ffi.so"
  DST_DIR="${ROOT_DIR}/app/android/app/src/main/jniLibs/${ABI_DIR}"
  mkdir -p "${DST_DIR}"
  cp "${SRC_SO}" "${DST_DIR}/libovp_ffi.so"

  if [[ "${BUILD_PROFILE}" == "release" && "${STRIP_RELEASE}" -eq 1 && -x "${STRIP_BIN}" ]]; then
    "${STRIP_BIN}" --strip-unneeded "${DST_DIR}/libovp_ffi.so"
    echo "Stripped ${DST_DIR}/libovp_ffi.so"
  fi

  SIZE_STR="$(ls -lh "${DST_DIR}/libovp_ffi.so" | awk '{print $5}')"
  echo "Copied ${SRC_SO} -> ${DST_DIR}/libovp_ffi.so (${SIZE_STR})"
done
