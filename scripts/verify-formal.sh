#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

LEAN_VERSION="4.19.0"
LEAN_SHA256="6fe3ce97a58f44e2b3567d455b994eacec5bfe9ae7774f2a573444480ba813fe"
LEAN_URL="https://github.com/leanprover/lean4/releases/download/v${LEAN_VERSION}/lean-${LEAN_VERSION}-linux.tar.zst"

echo "[verify-formal] 1/4 Checking formal/*.lean for forbidden sorry/axiom tokens..."
shopt -s nullglob
lean_files=(formal/*.lean)
if [ "${#lean_files[@]}" -eq 0 ]; then
  echo "error: no formal/*.lean files found" >&2
  exit 1
fi

FORBIDDEN_RE='\b(sorry|axiom)\b'
if grep -rnE "$FORBIDDEN_RE" "${lean_files[@]}"; then
  echo "error: forbidden proof-bypass token detected in formal/*.lean" >&2
  exit 1
fi

echo "[verify-formal] 2/4 Resolving Lean ${LEAN_VERSION} toolchain..."
if command -v lean >/dev/null 2>&1; then
  LEAN_BIN="$(command -v lean)"
else
  CACHE_DIR="${RUNNER_TEMP:-/tmp}/lean-${LEAN_VERSION}"
  if [ ! -x "${CACHE_DIR}/bin/lean" ]; then
    echo "[verify-formal] Downloading & SHA-256-verifying Lean ${LEAN_VERSION} into ${CACHE_DIR}..."
    TMP_INSTALL="$(mktemp -d "${RUNNER_TEMP:-/tmp}/lean-install.XXXXXXXX")"
    ARCHIVE="${TMP_INSTALL}/lean.tar.zst"
    curl -fsSL --retry 3 -o "$ARCHIVE" "$LEAN_URL"
    echo "${LEAN_SHA256}  ${ARCHIVE}" | sha256sum -c -
    tar --zstd -xf "$ARCHIVE" -C "$TMP_INSTALL" --strip-components=1
    rm -f "$ARCHIVE"
    rm -rf "$CACHE_DIR"
    mv "$TMP_INSTALL" "$CACHE_DIR"
  fi
  LEAN_BIN="${CACHE_DIR}/bin/lean"
fi
"$LEAN_BIN" --version

VEC_DIR="$(mktemp -d "${RUNNER_TEMP:-/tmp}/skive-lean-vectors.XXXXXXXX")"
trap 'rm -rf "$VEC_DIR"' EXIT

echo "[verify-formal] 3/4 Machine-checking Lean 4 proofs (-DwarningAsError=true) & emitting JSON vectors..."
for spec in "${lean_files[@]}"; do
  base="$(basename "$spec" .lean)"
  out="${VEC_DIR}/${base}.json"
  if ! "$LEAN_BIN" -DwarningAsError=true --run "$spec" > "$out"; then
    cat "$out" >&2 || true
    exit 1
  fi
  echo "  - ${spec} -> ${base}.json (verified)"
done

SKIVE_TARGET="${SKIVE_BIN:-./zig-out/bin/skive}"
DIFF_CASES="${DIFF_CASES:-80}"
DIFF_SEED="${DIFF_SEED:-20261218}"

echo "[verify-formal] 4/4 Running differential property test suite against ${SKIVE_TARGET}..."
if command -v qpdf >/dev/null 2>&1 && command -v mutool >/dev/null 2>&1 && command -v pdftotext >/dev/null 2>&1; then
  python3 scripts/diff-prop-test.py \
    --skive "$SKIVE_TARGET" \
    --lean-vectors-dir "$VEC_DIR" \
    --cases "$DIFF_CASES" \
    --seed "$DIFF_SEED"
elif command -v nix >/dev/null 2>&1; then
  nix develop -c python3 scripts/diff-prop-test.py \
    --skive "$SKIVE_TARGET" \
    --lean-vectors-dir "$VEC_DIR" \
    --cases "$DIFF_CASES" \
    --seed "$DIFF_SEED"
else
  echo "error: qpdf/mutool/pdftotext not on PATH and nix is unavailable" >&2
  exit 1
fi
