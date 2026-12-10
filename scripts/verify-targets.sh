#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

SKIVE_BIN="$REPO_ROOT/zig-out/bin/skive"
SKIVE_LIB="$REPO_ROOT/zig-out/lib/libskive.a"
SKIVE_WASM="$REPO_ROOT/zig-out/bin/skive.wasm"
C_BIN="/tmp/skive-c-verify.$$"

cleanup() {
    rm -f "$C_BIN"
}
trap cleanup EXIT

for f in "$SKIVE_BIN" "$SKIVE_LIB" "$SKIVE_WASM" "$REPO_ROOT/include/skive.h"; do
    if [[ ! -f "$f" ]]; then
        echo "FAIL: missing artifact $f (build with zig build, zig build lib, zig build wasm)" >&2
        exit 1
    fi
done

echo "=== 1. Version & WASM size gate ==="
VERSION_OUT="$("$SKIVE_BIN" --version)"
if [[ "$VERSION_OUT" != "skive 0.1.1" ]]; then
    echo "FAIL: expected 'skive 0.1.1', got '$VERSION_OUT'" >&2
    exit 1
fi
echo "PASS CLI version: $VERSION_OUT"

WASM_RAW_BYTES="$(wc -c < "$SKIVE_WASM")"
WASM_GZIP_BYTES="$(gzip -9 -c "$SKIVE_WASM" | wc -c)"
if (( WASM_GZIP_BYTES > 256000 )); then
    echo "FAIL: skive.wasm gzipped size $WASM_GZIP_BYTES > 256000 bytes (250 KiB)" >&2
    exit 1
fi
echo "PASS skive.wasm size: raw=${WASM_RAW_BYTES} bytes, gzip=${WASM_GZIP_BYTES} bytes (<= 256000)"

echo "=== 2. Compile C-ABI integration verifier ==="
cc -O2 -Wall -Wextra -Iinclude scripts/verify-c-abi.c "$SKIVE_LIB" -lm -o "$C_BIN"
echo "PASS linked $C_BIN against libskive.a + include/skive.h"

PDFS=(
    "bench/corpus/sources/pdfjs-test/test/pdfs/tracemonkey.pdf"
    "bench/corpus/sources/pdfjs-test/test/pdfs/pr6531_2.pdf"
    "bench/corpus/sources/tabula-java/src/test/resources/technology/tabula/us-007.pdf"
    "bench/corpus/sources/tabula-java/src/test/resources/technology/tabula/MultiColumn.pdf"
    "bench/corpus/sources/pdfjs-test/test/pdfs/vertical.pdf"
)

sha_of() {
    "$@" | sha256sum | awk '{print $1}'
}

assert_eq() {
    local label="$1"
    local expected="$2"
    local actual="$3"
    if [[ "$expected" != "$actual" ]]; then
        echo "FAIL [$label]: expected $expected, got $actual" >&2
        exit 1
    fi
}

echo "=== 3. Cross-target determinism (CLI 1t/4t == C-ABI 1t/4t/vtable == WASM mem/paged) ==="
for pdf in "${PDFS[@]}"; do
    base="$(basename "$pdf")"

    info_hdr="$("$SKIVE_BIN" info "$pdf" | head -n 1)"
    c_hdr="$("$C_BIN" header "$pdf")"
    w_hdr="$(node scripts/verify-wasm.mjs header "$pdf")"
    assert_eq "$base header C-ABI" "$info_hdr" "$c_hdr"
    assert_eq "$base header WASM" "$info_hdr" "$w_hdr"

    h_utf8_cli1="$(sha_of "$SKIVE_BIN" extract --threads 1 "$pdf")"
    h_utf8_cli4="$(sha_of "$SKIVE_BIN" extract --threads 4 "$pdf")"
    h_utf8_c1="$(sha_of "$C_BIN" utf8 "$pdf" 1)"
    h_utf8_c4="$(sha_of "$C_BIN" utf8 "$pdf" 4)"
    h_utf8_vt4="$(sha_of "$C_BIN" vtable "$pdf" 4)"
    h_utf8_wm="$(sha_of node scripts/verify-wasm.mjs utf8 "$pdf")"
    h_utf8_wp="$(sha_of node scripts/verify-wasm.mjs paged-utf8 "$pdf")"
    assert_eq "$base utf8 CLI 4t" "$h_utf8_cli1" "$h_utf8_cli4"
    assert_eq "$base utf8 C-ABI 1t" "$h_utf8_cli1" "$h_utf8_c1"
    assert_eq "$base utf8 C-ABI 4t" "$h_utf8_cli1" "$h_utf8_c4"
    assert_eq "$base utf8 C-ABI vtable 4t" "$h_utf8_cli1" "$h_utf8_vt4"
    assert_eq "$base utf8 WASM mem" "$h_utf8_cli1" "$h_utf8_wm"
    assert_eq "$base utf8 WASM paged" "$h_utf8_cli1" "$h_utf8_wp"

    h_md_cli1="$(sha_of "$SKIVE_BIN" markdown --threads 1 "$pdf")"
    h_md_cli4="$(sha_of "$SKIVE_BIN" markdown --threads 4 "$pdf")"
    h_md_c1="$(sha_of "$C_BIN" markdown "$pdf" 1)"
    h_md_c4="$(sha_of "$C_BIN" markdown "$pdf" 4)"
    h_md_wm="$(sha_of node scripts/verify-wasm.mjs markdown "$pdf")"
    h_md_wp="$(sha_of node scripts/verify-wasm.mjs paged-markdown "$pdf")"
    assert_eq "$base markdown CLI 4t" "$h_md_cli1" "$h_md_cli4"
    assert_eq "$base markdown C-ABI 1t" "$h_md_cli1" "$h_md_c1"
    assert_eq "$base markdown C-ABI 4t" "$h_md_cli1" "$h_md_c4"
    assert_eq "$base markdown WASM mem" "$h_md_cli1" "$h_md_wm"
    assert_eq "$base markdown WASM paged" "$h_md_cli1" "$h_md_wp"

    h_js_cli1="$(sha_of "$SKIVE_BIN" json --threads 1 "$pdf")"
    h_js_cli4="$(sha_of "$SKIVE_BIN" json --threads 4 "$pdf")"
    h_js_c1="$(sha_of "$C_BIN" json "$pdf" 1)"
    h_js_c4="$(sha_of "$C_BIN" json "$pdf" 4)"
    h_js_wm="$(sha_of node scripts/verify-wasm.mjs json "$pdf")"
    h_js_wp="$(sha_of node scripts/verify-wasm.mjs paged-json "$pdf")"
    assert_eq "$base json CLI 4t" "$h_js_cli1" "$h_js_cli4"
    assert_eq "$base json C-ABI 1t" "$h_js_cli1" "$h_js_c1"
    assert_eq "$base json C-ABI 4t" "$h_js_cli1" "$h_js_c4"
    assert_eq "$base json WASM mem" "$h_js_cli1" "$h_js_wm"
    assert_eq "$base json WASM paged" "$h_js_cli1" "$h_js_wp"

    echo "PASS $base ($info_hdr): utf8=${h_utf8_cli1:0:16}.. md=${h_md_cli1:0:16}.. json=${h_js_cli1:0:16}.."
done

echo "=== 4. Large PDF cross-target SHA-256 parity ==="
SOURCE2E="bench/corpus/sources/py-pdf-benchmarks/source2e.pdf"
SOUMU="bench/corpus/sources/soumu-whitepaper/soumu_r07_00zentai.pdf"

h_s2e_cli1="$(sha_of "$SKIVE_BIN" extract --threads 1 "$SOURCE2E")"
h_s2e_cli4="$(sha_of "$SKIVE_BIN" extract --threads 4 "$SOURCE2E")"
h_s2e_c4="$(sha_of "$C_BIN" utf8 "$SOURCE2E" 4)"
h_s2e_wasm="$(sha_of node scripts/verify-wasm.mjs utf8 "$SOURCE2E")"
assert_eq "source2e.pdf CLI 4t" "$h_s2e_cli1" "$h_s2e_cli4"
assert_eq "source2e.pdf C-ABI 4t" "$h_s2e_cli1" "$h_s2e_c4"
assert_eq "source2e.pdf WASM mem" "$h_s2e_cli1" "$h_s2e_wasm"
echo "PASS source2e.pdf (1617p): utf8=${h_s2e_cli1:0:16}.. (CLI 1t/4t == C-ABI 4t == WASM)"

h_soumu_cli1="$(sha_of "$SKIVE_BIN" extract --threads 1 "$SOUMU")"
h_soumu_cli4="$(sha_of "$SKIVE_BIN" extract --threads 4 "$SOUMU")"
h_soumu_c4="$(sha_of "$C_BIN" utf8 "$SOUMU" 4)"
h_soumu_wasm="$(sha_of node scripts/verify-wasm.mjs paged-utf8 "$SOUMU")"
assert_eq "soumu_r07_00zentai.pdf CLI 4t" "$h_soumu_cli1" "$h_soumu_cli4"
assert_eq "soumu_r07_00zentai.pdf C-ABI 4t" "$h_soumu_cli1" "$h_soumu_c4"
assert_eq "soumu_r07_00zentai.pdf WASM paged" "$h_soumu_cli1" "$h_soumu_wasm"
echo "PASS soumu_r07_00zentai.pdf (256p, 39.2 MiB): utf8=${h_soumu_cli1:0:16}.. (CLI 1t/4t == C-ABI 4t == WASM paged)"

echo "=== 5. CLI exit-code, stderr, and C-ABI budget checks ==="
CLI_OUT="$(mktemp)"
CLI_ERR="$(mktemp)"
BUDGET_ERR="$(mktemp)"
BAD_BUDGET_ERR="$(mktemp)"
BAD_NOSPANS_ERR="$(mktemp)"
INFO_OPT_AFTER_ERR="$(mktemp)"
INFO_OPT_BEFORE_ERR="$(mktemp)"
NOSPANS_JSON="$(mktemp)"
set +e
"$SKIVE_BIN" json >"$CLI_OUT" 2>"$CLI_ERR"
CLI_MISSING_RC=$?
"$SKIVE_BIN" json "bench/corpus/sources/tabula-java/src/test/resources/technology/tabula/AnimalSounds.pdf" >/dev/full 2>/dev/null
CLI_FULL_RC=$?
"$SKIVE_BIN" extract --mem-budget 64 "bench/corpus/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" >/dev/null 2>"$BUDGET_ERR"
CLI_BUDGET_RC=$?
"$SKIVE_BIN" extract --mem-budget -1 "bench/corpus/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" >/dev/null 2>"$BAD_BUDGET_ERR"
CLI_BAD_BUDGET_RC=$?
"$SKIVE_BIN" extract --no-spans "bench/corpus/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" >/dev/null 2>"$BAD_NOSPANS_ERR"
CLI_BAD_NOSPANS_RC=$?
"$SKIVE_BIN" info "bench/corpus/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" --no-spans >/dev/null 2>"$INFO_OPT_AFTER_ERR"
CLI_INFO_OPT_AFTER_RC=$?
"$SKIVE_BIN" info --no-spans "bench/corpus/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" >/dev/null 2>"$INFO_OPT_BEFORE_ERR"
CLI_INFO_OPT_BEFORE_RC=$?
"$C_BIN" utf8 "bench/corpus/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" 1 64 >/dev/null 2>/dev/null
C_BUDGET_RC=$?
set -e
if [[ "$CLI_MISSING_RC" -ne 2 || -s "$CLI_OUT" || ! -s "$CLI_ERR" ]]; then
    echo "FAIL: expected skive json without path to exit 2 with stderr only (rc=$CLI_MISSING_RC)" >&2
    rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON"
    exit 1
fi
if [[ "$CLI_FULL_RC" -eq 0 ]]; then
    echo "FAIL: expected skive json >/dev/full to exit non-zero" >&2
    rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON"
    exit 1
fi
if [[ "$CLI_BUDGET_RC" -ne 1 ]] || ! grep -q "OutOfMemory" "$BUDGET_ERR"; then
    echo "FAIL: expected skive extract --mem-budget 64 to exit 1 with OutOfMemory (rc=$CLI_BUDGET_RC)" >&2
    rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON"
    exit 1
fi
if [[ "$CLI_BAD_BUDGET_RC" -ne 2 ]] || ! grep -q "invalid --mem-budget value" "$BAD_BUDGET_ERR"; then
    echo "FAIL: expected skive extract --mem-budget -1 to exit 2 with invalid --mem-budget value (rc=$CLI_BAD_BUDGET_RC)" >&2
    rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON"
    exit 1
fi
if [[ "$CLI_BAD_NOSPANS_RC" -ne 2 ]] || ! grep -q -- "--no-spans is only supported for the json command" "$BAD_NOSPANS_ERR"; then
    echo "FAIL: expected skive extract --no-spans to exit 2 with --no-spans diagnostic (rc=$CLI_BAD_NOSPANS_RC)" >&2
    rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON"
    exit 1
fi
if [[ "$CLI_INFO_OPT_AFTER_RC" -ne 2 ]] || ! grep -q "error: unknown option" "$INFO_OPT_AFTER_ERR" || [[ "$CLI_INFO_OPT_BEFORE_RC" -ne 2 ]] || ! grep -q "error: unknown option" "$INFO_OPT_BEFORE_ERR"; then
    echo "FAIL: expected skive info with --no-spans to exit 2 with unknown option diagnostic (after=$CLI_INFO_OPT_AFTER_RC, before=$CLI_INFO_OPT_BEFORE_RC)" >&2
    rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON"
    exit 1
fi
if [[ "$C_BUDGET_RC" -eq 0 ]]; then
    echo "FAIL: expected C-ABI mem_budget_bytes=64 to reject extraction" >&2
    rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON"
    exit 1
fi
"$SKIVE_BIN" json --threads 1 --no-spans "bench/corpus/sources/pdfjs-test/test/pdfs/tracemonkey.pdf" >"$NOSPANS_JSON"
h_nospans_1="$(sha256sum "$NOSPANS_JSON" | awk '{print $1}')"
h_nospans_4="$(sha_of "$SKIVE_BIN" json --threads 4 --no-spans "bench/corpus/sources/pdfjs-test/test/pdfs/tracemonkey.pdf")"
assert_eq "tracemonkey.pdf json --no-spans CLI 4t" "$h_nospans_1" "$h_nospans_4"
node -e '
const fs = require("node:fs");
const doc = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
if (!Array.isArray(doc.pages) || doc.pages.length === 0) process.exit(1);
for (const p of doc.pages) {
    if ("spans" in p || !("triage" in p) || !("markdown" in p) || !("blocks" in p) || !("tables" in p)) process.exit(1);
}
' "$NOSPANS_JSON"
rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON"
h_bd_1="$(sha_of "$SKIVE_BIN" markdown --threads 1 --born-digital-only "bench/corpus/sources/pdfjs-test/test/pdfs/tracemonkey.pdf")"
h_bd_4="$(sha_of "$SKIVE_BIN" markdown --threads 4 --born-digital-only "bench/corpus/sources/pdfjs-test/test/pdfs/tracemonkey.pdf")"
assert_eq "tracemonkey.pdf markdown --born-digital-only CLI 4t" "$h_bd_1" "$h_bd_4"
echo "PASS CLI exit codes (missing_arg=$CLI_MISSING_RC, /dev/full=$CLI_FULL_RC, budget=$CLI_BUDGET_RC, bad_budget=$CLI_BAD_BUDGET_RC, bad_nospans=$CLI_BAD_NOSPANS_RC, info_opt=$CLI_INFO_OPT_AFTER_RC/$CLI_INFO_OPT_BEFORE_RC), --no-spans, --born-digital-only & C-ABI mem_budget_bytes"

echo "=== 6. WASM regression checks (pr6531_2 parity, out_ptr=0 zero-leak, large markdown) ==="
node scripts/verify-wasm.mjs checks

echo "=== 7. WASM 100-run flat-memory stress proof (<= 48 MiB peak & linear memory) ==="
node scripts/verify-wasm.mjs stress --runs "${WASM_STRESS_RUNS:-100}"

echo "ALL TARGET VERIFICATIONS PASSED"
