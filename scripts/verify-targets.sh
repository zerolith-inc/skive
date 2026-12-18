#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

CORPUS_DIR="${SKIVE_CORPUS_DIR:-$REPO_ROOT/bench/corpus}"
export SKIVE_CORPUS_DIR="$CORPUS_DIR"

SKIVE_BIN="$REPO_ROOT/zig-out/bin/skive"
SKIVE_LIB="$REPO_ROOT/zig-out/lib/libskive.a"
SKIVE_WASM="$REPO_ROOT/zig-out/bin/skive.wasm"
C_BIN="/tmp/skive-c-verify.$$"
BIG_PDF="/tmp/skive-90m-verify.$$.pdf"

cleanup() {
    rm -f "$C_BIN" "$BIG_PDF"
}
trap cleanup EXIT

for f in "$SKIVE_BIN" "$SKIVE_LIB" "$SKIVE_WASM" "$REPO_ROOT/include/skive.h"; do
    if [[ ! -f "$f" ]]; then
        echo "FAIL: missing artifact $f (build with zig build, zig build lib, zig build wasm)" >&2
        exit 1
    fi
done

echo "=== 1. Version & WASM size gate (<= 250,000 bytes gzipped) ==="
VERSION_OUT="$("$SKIVE_BIN" --version)"
if [[ "$VERSION_OUT" != "skive 0.1.2" ]]; then
    echo "FAIL: expected 'skive 0.1.2', got '$VERSION_OUT'" >&2
    exit 1
fi
echo "PASS CLI version: $VERSION_OUT"

WASM_RAW_BYTES="$(wc -c < "$SKIVE_WASM")"
WASM_GZIP_BYTES="$(gzip -9 -c "$SKIVE_WASM" | wc -c)"
if (( WASM_GZIP_BYTES > 250000 )); then
    echo "FAIL: skive.wasm gzipped size $WASM_GZIP_BYTES > 250000 bytes (250 KB target)" >&2
    exit 1
fi
echo "PASS skive.wasm size: raw=${WASM_RAW_BYTES} bytes, gzip=${WASM_GZIP_BYTES} bytes (<= 250000)"

echo "=== 2. Compile & run C-ABI and WASM self-tests ==="
cc -O2 -Wall -Wextra -Iinclude scripts/verify-c-abi.c "$SKIVE_LIB" -lm -o "$C_BIN"
echo "PASS linked $C_BIN against libskive.a + include/skive.h"
"$C_BIN" self-test
node scripts/verify-wasm.mjs self-test

PDFS=(
    "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/tracemonkey.pdf"
    "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/pr6531_2.pdf"
    "$CORPUS_DIR/sources/tabula-java/src/test/resources/technology/tabula/us-007.pdf"
    "$CORPUS_DIR/sources/tabula-java/src/test/resources/technology/tabula/MultiColumn.pdf"
    "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/vertical.pdf"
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

echo "=== 3. Cross-target determinism (CLI 1t/4t/stdin == C-ABI 1t/4t/vtable/opts == WASM mem/paged/opts) ==="
for pdf in "${PDFS[@]}"; do
    base="$(basename "$pdf")"

    info_hdr="$("$SKIVE_BIN" info "$pdf" | head -n 1)"
    stdin_hdr="$("$SKIVE_BIN" info - < "$pdf" | head -n 1)"
    c_hdr="$("$C_BIN" header "$pdf")"
    w_hdr="$(node scripts/verify-wasm.mjs header "$pdf")"
    assert_eq "$base header stdin" "$info_hdr" "$stdin_hdr"
    assert_eq "$base header C-ABI" "$info_hdr" "$c_hdr"
    assert_eq "$base header WASM" "$info_hdr" "$w_hdr"

    h_utf8_cli1="$(sha_of "$SKIVE_BIN" extract --threads 1 "$pdf")"
    h_utf8_cli4="$(sha_of "$SKIVE_BIN" extract --threads 4 "$pdf")"
    h_utf8_stdin="$(sha_of bash -c '"$1" extract --threads 2 - < "$2"' _ "$SKIVE_BIN" "$pdf")"
    h_utf8_c1="$(sha_of "$C_BIN" utf8 "$pdf" 1)"
    h_utf8_c4="$(sha_of "$C_BIN" utf8 "$pdf" 4)"
    h_utf8_vt4="$(sha_of "$C_BIN" vtable "$pdf" 4)"
    h_utf8_wm="$(sha_of node scripts/verify-wasm.mjs utf8 "$pdf")"
    h_utf8_wp="$(sha_of node scripts/verify-wasm.mjs paged-utf8 "$pdf")"
    assert_eq "$base utf8 CLI 4t" "$h_utf8_cli1" "$h_utf8_cli4"
    assert_eq "$base utf8 CLI stdin" "$h_utf8_cli1" "$h_utf8_stdin"
    assert_eq "$base utf8 C-ABI 1t" "$h_utf8_cli1" "$h_utf8_c1"
    assert_eq "$base utf8 C-ABI 4t" "$h_utf8_cli1" "$h_utf8_c4"
    assert_eq "$base utf8 C-ABI vtable 4t" "$h_utf8_cli1" "$h_utf8_vt4"
    assert_eq "$base utf8 WASM mem" "$h_utf8_cli1" "$h_utf8_wm"
    assert_eq "$base utf8 WASM paged" "$h_utf8_cli1" "$h_utf8_wp"

    h_md_cli1="$(sha_of "$SKIVE_BIN" markdown --threads 1 "$pdf")"
    h_md_cli4="$(sha_of "$SKIVE_BIN" markdown --threads 4 "$pdf")"
    h_md_stdin="$(sha_of bash -c '"$1" markdown - < "$2"' _ "$SKIVE_BIN" "$pdf")"
    h_md_c1="$(sha_of "$C_BIN" markdown "$pdf" 1)"
    h_md_c4="$(sha_of "$C_BIN" markdown "$pdf" 4)"
    h_md_wm="$(sha_of node scripts/verify-wasm.mjs markdown "$pdf")"
    h_md_wp="$(sha_of node scripts/verify-wasm.mjs paged-markdown "$pdf")"
    assert_eq "$base markdown CLI 4t" "$h_md_cli1" "$h_md_cli4"
    assert_eq "$base markdown CLI stdin" "$h_md_cli1" "$h_md_stdin"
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

    # Option parity across CLI, C-ABI with_options, WASM *_opts, and WASM paged_*_opts (flags=3: BORN_DIGITAL_ONLY | NO_SPANS)
    h_opt_cli="$(sha_of bash -c '"$1" json --threads 4 --born-digital-only --no-spans - < "$2"' _ "$SKIVE_BIN" "$pdf")"
    h_opt_c="$(sha_of "$C_BIN" json-opts "$pdf" 4 3)"
    h_opt_wm="$(sha_of node scripts/verify-wasm.mjs json-opts "$pdf" 3)"
    h_opt_wp="$(sha_of node scripts/verify-wasm.mjs paged-json-opts "$pdf" 3)"
    assert_eq "$base json(bd+nospans) C-ABI" "$h_opt_cli" "$h_opt_c"
    assert_eq "$base json(bd+nospans) WASM mem" "$h_opt_cli" "$h_opt_wm"
    assert_eq "$base json(bd+nospans) WASM paged" "$h_opt_cli" "$h_opt_wp"

    echo "PASS $base ($info_hdr): utf8=${h_utf8_cli1:0:16}.. md=${h_md_cli1:0:16}.. json=${h_js_cli1:0:16}.. opts=${h_opt_cli:0:16}.."
done

echo "=== 4. Large PDF cross-target SHA-256 parity ==="
SOURCE2E="$CORPUS_DIR/sources/py-pdf-benchmarks/source2e.pdf"
SOUMU="$CORPUS_DIR/sources/soumu-whitepaper/soumu_r07_00zentai.pdf"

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

echo "=== 5. CLI mmap zero-copy (90 MiB file under 64 MiB budget), stdin budget cap, and classified stderr/exit codes ==="
python3 - "$BIG_PDF" << 'PY'
import sys
path = sys.argv[1]
prefix = (
    b"%PDF-1.7\n"
    b"1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
    b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj\n"
    b"3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n"
    b"4 0 obj << /Length 40 >>\nstream\nBT /F1 12 Tf 72 720 Td (Hello 90MB) Tj ET\nendstream\nendobj\n"
    b"5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n"
)
pad_len = 90 * 1024 * 1024
obj6_hdr = f"6 0 obj << /Length {pad_len} >>\nstream\n".encode()
obj6_ftr = b"\nendstream\nendobj\n"
xref_off = len(prefix) + len(obj6_hdr) + pad_len + len(obj6_ftr)
objs = [
    0,
    prefix.index(b"1 0 obj"),
    prefix.index(b"2 0 obj"),
    prefix.index(b"3 0 obj"),
    prefix.index(b"4 0 obj"),
    prefix.index(b"5 0 obj"),
    len(prefix),
]
xref = ["xref\n0 7\n0000000000 65535 f \n"]
for off in objs[1:]:
    xref.append(f"{off:010d} 00000 n \n")
trailer = f"trailer << /Size 7 /Root 1 0 R >>\nstartxref\n{xref_off}\n%%EOF\n".encode()
with open(path, "wb") as fp:
    fp.write(prefix)
    fp.write(obj6_hdr)
    fp.seek(pad_len - 1, 1)
    fp.write(b"\0")
    fp.write(obj6_ftr)
    fp.write("".join(xref).encode())
    fp.write(trailer)
PY

BIG_OUT="$("$SKIVE_BIN" extract --mem-budget 67108864 "$BIG_PDF" | tr -d '\f')"
if [[ "$BIG_OUT" != "Hello 90MB" ]]; then
    echo "FAIL: expected 90 MiB mmap PDF under 64 MiB budget to extract 'Hello 90MB', got '$BIG_OUT'" >&2
    exit 1
fi
echo "PASS 90 MiB file mapped via mmap succeeded under --mem-budget 67108864 without 90 MiB heap copy"

CLI_OUT="$(mktemp)"
CLI_ERR="$(mktemp)"
BUDGET_ERR="$(mktemp)"
STDIN_BUDGET_ERR="$(mktemp)"
CORRUPT_ERR="$(mktemp)"
MISSING_FILE_ERR="$(mktemp)"
ENC_ERR="$(mktemp)"
BAD_BUDGET_ERR="$(mktemp)"
BAD_NOSPANS_ERR="$(mktemp)"
INFO_OPT_AFTER_ERR="$(mktemp)"
INFO_OPT_BEFORE_ERR="$(mktemp)"
NOSPANS_JSON="$(mktemp)"
CORRUPT_PDF="$(mktemp)"
printf 'NOT_A_VALID_PDF\n' > "$CORRUPT_PDF"

set +e
"$SKIVE_BIN" json >"$CLI_OUT" 2>"$CLI_ERR"
CLI_MISSING_RC=$?
"$SKIVE_BIN" json "$CORPUS_DIR/sources/tabula-java/src/test/resources/technology/tabula/AnimalSounds.pdf" >/dev/full 2>/dev/null
CLI_FULL_RC=$?
"$SKIVE_BIN" extract --mem-budget 64 "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" >/dev/null 2>"$BUDGET_ERR"
CLI_BUDGET_RC=$?
"$SKIVE_BIN" extract --mem-budget 65536 - < "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/tracemonkey.pdf" >/dev/null 2>"$STDIN_BUDGET_ERR"
CLI_STDIN_BUDGET_RC=$?
"$SKIVE_BIN" extract "$CORRUPT_PDF" >/dev/null 2>"$CORRUPT_ERR"
CLI_CORRUPT_RC=$?
"$SKIVE_BIN" extract "/tmp/nonexistent-skive-file-$$.pdf" >/dev/null 2>"$MISSING_FILE_ERR"
CLI_ENOENT_RC=$?
"$SKIVE_BIN" extract "$CORPUS_DIR/sources/qpdf/qpdf/qtest/qpdf/enc-XI-R6,V5,U=view,O=master.pdf" >/dev/null 2>"$ENC_ERR"
CLI_ENC_RC=$?
"$SKIVE_BIN" extract --mem-budget -1 "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" >/dev/null 2>"$BAD_BUDGET_ERR"
CLI_BAD_BUDGET_RC=$?
"$SKIVE_BIN" extract --no-spans "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" >/dev/null 2>"$BAD_NOSPANS_ERR"
CLI_BAD_NOSPANS_RC=$?
"$SKIVE_BIN" info "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" --no-spans >/dev/null 2>"$INFO_OPT_AFTER_ERR"
CLI_INFO_OPT_AFTER_RC=$?
"$SKIVE_BIN" info --no-spans "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" >/dev/null 2>"$INFO_OPT_BEFORE_ERR"
CLI_INFO_OPT_BEFORE_RC=$?
"$C_BIN" utf8 "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/pr6531_2.pdf" 1 64 >/dev/null 2>/dev/null
C_BUDGET_RC=$?
set -e

cleanup_temps() {
    rm -f "$CLI_OUT" "$CLI_ERR" "$BUDGET_ERR" "$STDIN_BUDGET_ERR" "$CORRUPT_ERR" "$MISSING_FILE_ERR" "$ENC_ERR" \
        "$BAD_BUDGET_ERR" "$BAD_NOSPANS_ERR" "$INFO_OPT_AFTER_ERR" "$INFO_OPT_BEFORE_ERR" "$NOSPANS_JSON" "$CORRUPT_PDF"
}

for err_file in "$BUDGET_ERR" "$STDIN_BUDGET_ERR" "$CORRUPT_ERR" "$MISSING_FILE_ERR" "$ENC_ERR"; do
    if grep -q "/nix/store" "$err_file"; then
        echo "FAIL: raw Zig stack trace leaked in stderr ($err_file):" >&2
        cat "$err_file" >&2
        cleanup_temps
        exit 1
    fi
done

if [[ "$CLI_MISSING_RC" -ne 2 || -s "$CLI_OUT" || ! -s "$CLI_ERR" ]]; then
    echo "FAIL: expected skive json without path to exit 2 with stderr only (rc=$CLI_MISSING_RC)" >&2
    cleanup_temps; exit 1
fi
if [[ "$CLI_FULL_RC" -ne 7 ]]; then
    echo "FAIL: expected skive json >/dev/full to exit 7 (I/O error), got $CLI_FULL_RC" >&2
    cleanup_temps; exit 1
fi
if [[ "$CLI_BUDGET_RC" -ne 5 ]] || ! grep -q "memory budget exceeded" "$BUDGET_ERR"; then
    echo "FAIL: expected skive extract --mem-budget 64 to exit 5 with 'memory budget exceeded' (rc=$CLI_BUDGET_RC)" >&2
    cat "$BUDGET_ERR" >&2; cleanup_temps; exit 1
fi
if [[ "$CLI_STDIN_BUDGET_RC" -ne 5 ]] || ! grep -q "skive: -: memory budget exceeded" "$STDIN_BUDGET_ERR"; then
    echo "FAIL: expected stdin 1 MiB PDF with --mem-budget 65536 to exit 5 with 'skive: -: memory budget exceeded' (rc=$CLI_STDIN_BUDGET_RC)" >&2
    cat "$STDIN_BUDGET_ERR" >&2; cleanup_temps; exit 1
fi
if [[ "$CLI_CORRUPT_RC" -ne 1 ]] || ! grep -q "invalid or corrupt PDF" "$CORRUPT_ERR"; then
    echo "FAIL: expected corrupt PDF to exit 1 with 'invalid or corrupt PDF' (rc=$CLI_CORRUPT_RC)" >&2
    cat "$CORRUPT_ERR" >&2; cleanup_temps; exit 1
fi
if [[ "$CLI_ENOENT_RC" -ne 7 ]] || ! grep -q "file not found" "$MISSING_FILE_ERR"; then
    echo "FAIL: expected missing file to exit 7 with 'file not found' (rc=$CLI_ENOENT_RC)" >&2
    cat "$MISSING_FILE_ERR" >&2; cleanup_temps; exit 1
fi
if [[ "$CLI_ENC_RC" -ne 4 ]] || ! grep -q "encrypted PDF" "$ENC_ERR"; then
    echo "FAIL: expected password-locked PDF to exit 4 with 'encrypted PDF' (rc=$CLI_ENC_RC)" >&2
    cat "$ENC_ERR" >&2; cleanup_temps; exit 1
fi
if [[ "$CLI_BAD_BUDGET_RC" -ne 2 ]] || ! grep -q "invalid --mem-budget value" "$BAD_BUDGET_ERR"; then
    echo "FAIL: expected --mem-budget -1 to exit 2 (rc=$CLI_BAD_BUDGET_RC)" >&2
    cleanup_temps; exit 1
fi
if [[ "$CLI_BAD_NOSPANS_RC" -ne 2 ]] || ! grep -q -- "--no-spans is only supported for the json command" "$BAD_NOSPANS_ERR"; then
    echo "FAIL: expected extract --no-spans to exit 2 (rc=$CLI_BAD_NOSPANS_RC)" >&2
    cleanup_temps; exit 1
fi
if [[ "$CLI_INFO_OPT_AFTER_RC" -ne 2 ]] || ! grep -q "error: unknown option" "$INFO_OPT_AFTER_ERR" || [[ "$CLI_INFO_OPT_BEFORE_RC" -ne 2 ]] || ! grep -q "error: unknown option" "$INFO_OPT_BEFORE_ERR"; then
    echo "FAIL: expected info --no-spans to exit 2 (after=$CLI_INFO_OPT_AFTER_RC, before=$CLI_INFO_OPT_BEFORE_RC)" >&2
    cleanup_temps; exit 1
fi
if [[ "$C_BUDGET_RC" -eq 0 ]]; then
    echo "FAIL: expected C-ABI mem_budget_bytes=64 to reject extraction" >&2
    cleanup_temps; exit 1
fi

"$SKIVE_BIN" json --threads 1 --no-spans "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/tracemonkey.pdf" >"$NOSPANS_JSON"
h_nospans_1="$(sha256sum "$NOSPANS_JSON" | awk '{print $1}')"
h_nospans_4="$(sha_of "$SKIVE_BIN" json --threads 4 --no-spans "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/tracemonkey.pdf")"
assert_eq "tracemonkey.pdf json --no-spans CLI 4t" "$h_nospans_1" "$h_nospans_4"
node -e '
const fs = require("node:fs");
const doc = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
if (!Array.isArray(doc.pages) || doc.pages.length === 0) process.exit(1);
for (const p of doc.pages) {
    if ("spans" in p || !("triage" in p) || !("markdown" in p) || !("blocks" in p) || !("tables" in p)) process.exit(1);
}
' "$NOSPANS_JSON"
cleanup_temps

h_bd_1="$(sha_of "$SKIVE_BIN" markdown --threads 1 --born-digital-only "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/tracemonkey.pdf")"
h_bd_4="$(sha_of "$SKIVE_BIN" markdown --threads 4 --born-digital-only "$CORPUS_DIR/sources/pdfjs-test/test/pdfs/tracemonkey.pdf")"
assert_eq "tracemonkey.pdf markdown --born-digital-only CLI 4t" "$h_bd_1" "$h_bd_4"
echo "PASS classified CLI exit codes (usage=2, corrupt=1, encrypted=4, budget=5, stdin_budget=5, io=7) & zero stack-trace leaks"

echo "=== 6. WASM regression checks (self-test, pr6531_2 parity, out_ptr=0 zero-leak, large markdown & json) ==="
node scripts/verify-wasm.mjs checks

echo "=== 7. WASM 100-run flat-memory stress proof (<= 48 MiB peak & linear memory) ==="
node scripts/verify-wasm.mjs stress --runs "${WASM_STRESS_RUNS:-100}"

echo "ALL TARGET VERIFICATIONS PASSED"
