#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> 1. Rust workspace tests"
if command -v cargo >/dev/null 2>&1; then
  cargo test --manifest-path "${ROOT_DIR}/Cargo.toml" --workspace
else
  echo "SKIP: cargo is not installed in PATH."
fi

echo "==> 2. Flutter analyze & tests"
if command -v fvm >/dev/null 2>&1; then
  (cd "${ROOT_DIR}/app" && fvm flutter analyze && fvm flutter test)
elif command -v flutter >/dev/null 2>&1; then
  (cd "${ROOT_DIR}/app" && flutter analyze && flutter test)
else
  echo "SKIP: flutter is not installed in PATH."
fi
