#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
cd "$REPO_ROOT"

MODE="--fast"
if [[ $# -gt 1 ]]; then
    echo "usage: $0 [--fast|--formal|--full]" >&2
    exit 2
fi
if [[ $# -eq 1 ]]; then
    case "$1" in
        --fast|--formal|--full) MODE="$1" ;;
        -h|--help)
            echo "usage: $0 [--fast|--formal|--full]"
            echo "  --fast    (default) corpus-free build, self-tests, WASM size gate, synthetic multi-target parity & budget exit 5"
            echo "  --formal  Lean 4.19.0 formal proof check + qpdf/mutool/pdftotext differential property test"
            echo "  --full    --fast + scripts/verify-targets.sh (requires corpus) + scripts/verify-formal.sh"
            exit 0
            ;;
        *)
            echo "error: unknown mode '$1' (expected --fast, --formal, or --full)" >&2
            exit 2
            ;;
    esac
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/skive-verify.XXXXXXXX")"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

run_zig_cmd() {
    local cmd="$1"
    if command -v zig >/dev/null 2>&1; then
        bash -euo pipefail -c "$cmd"
    elif command -v nix >/dev/null 2>&1; then
        nix develop -c bash -euo pipefail -c "$cmd"
    else
        echo "error: zig not on PATH and nix is unavailable" >&2
        exit 1
    fi
}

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

run_fast() {
    echo "=== [skive-verify --fast] 1/6 Python corpus fetcher unit tests ==="
    python3 -m unittest scripts/test_fetch_corpus.py

    echo "=== [skive-verify --fast] 2/6 Zig tests & Release builds (CLI, libskive.a, skive.wasm, skive-bench) ==="
    run_zig_cmd '
        zig version
        zig build test --summary all
        zig build -Doptimize=ReleaseFast
        zig build lib -Doptimize=ReleaseFast
        zig build wasm
        zig build bench -Doptimize=ReleaseFast
    '

    echo "=== [skive-verify --fast] 3/6 WASM gzipped size gate (<= 250,000 bytes) ==="
    local raw_bytes gzip_bytes
    raw_bytes="$(wc -c < zig-out/bin/skive.wasm)"
    gzip_bytes="$(gzip -9 -c zig-out/bin/skive.wasm | wc -c)"
    echo "skive.wasm raw=${raw_bytes} bytes, gzip=${gzip_bytes} bytes (limit=250000)"
    if (( gzip_bytes > 250000 )); then
        echo "FAIL: skive.wasm gzipped size ${gzip_bytes} exceeds 250000-byte budget" >&2
        exit 1
    fi
    echo "PASS WASM size gate"

    echo "=== [skive-verify --fast] 4/6 Benchmark oracle self-check ==="
    ./zig-out/bin/skive-bench self-check --runs 7

    echo "=== [skive-verify --fast] 5/6 C-ABI & WASM self-tests ==="
    local c_bin="$TMP_DIR/skive-c-verify"
    cc -O2 -Wall -Wextra -Iinclude scripts/verify-c-abi.c zig-out/lib/libskive.a -lm -o "$c_bin"
    "$c_bin" self-test
    node scripts/verify-wasm.mjs self-test

    echo "=== [skive-verify --fast] 6/6 Synthetic multi-target SHA-256 parity & budget exit code ==="
    local version_out
    version_out="$(./zig-out/bin/skive --version)"
    assert_eq "CLI version" "skive 0.1.2" "$version_out"
    echo "PASS CLI version: $version_out"

    local smoke_pdf="$TMP_DIR/smoke.pdf"
    python3 - "$smoke_pdf" << 'PY'
import sys
with open(sys.argv[1], "wb") as f:
    f.write(
        b"%PDF-1.7\n"
        b"1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
        b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj\n"
        b"3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n"
        b"4 0 obj << /Length 41 >>\nstream\nBT /F1 12 Tf 72 720 Td (Hello Skive!) Tj ET\nendstream\nendobj\n"
        b"5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n"
        b"trailer << /Size 6 /Root 1 0 R >>\n%%EOF\n"
    )
PY

    local h_u_file h_u_stdin h_u_c h_u_w
    h_u_file="$(sha_of ./zig-out/bin/skive extract "$smoke_pdf")"
    h_u_stdin="$(sha_of bash -c './zig-out/bin/skive extract - < "$1"' _ "$smoke_pdf")"
    h_u_c="$(sha_of "$c_bin" utf8 "$smoke_pdf" 1)"
    h_u_w="$(sha_of node scripts/verify-wasm.mjs utf8 "$smoke_pdf")"
    assert_eq "smoke utf8 stdin" "$h_u_file" "$h_u_stdin"
    assert_eq "smoke utf8 C-ABI" "$h_u_file" "$h_u_c"
    assert_eq "smoke utf8 WASM" "$h_u_file" "$h_u_w"

    local h_m_file h_m_stdin h_m_c h_m_w
    h_m_file="$(sha_of ./zig-out/bin/skive markdown "$smoke_pdf")"
    h_m_stdin="$(sha_of bash -c './zig-out/bin/skive markdown - < "$1"' _ "$smoke_pdf")"
    h_m_c="$(sha_of "$c_bin" markdown "$smoke_pdf" 1)"
    h_m_w="$(sha_of node scripts/verify-wasm.mjs markdown "$smoke_pdf")"
    assert_eq "smoke markdown stdin" "$h_m_file" "$h_m_stdin"
    assert_eq "smoke markdown C-ABI" "$h_m_file" "$h_m_c"
    assert_eq "smoke markdown WASM" "$h_m_file" "$h_m_w"

    local h_j_file h_j_stdin h_j_c h_j_w
    h_j_file="$(sha_of ./zig-out/bin/skive json --born-digital-only --no-spans "$smoke_pdf")"
    h_j_stdin="$(sha_of bash -c './zig-out/bin/skive json --born-digital-only --no-spans - < "$1"' _ "$smoke_pdf")"
    h_j_c="$(sha_of "$c_bin" json-opts "$smoke_pdf" 1 3)"
    h_j_w="$(sha_of node scripts/verify-wasm.mjs json-opts "$smoke_pdf" 3)"
    assert_eq "smoke json(opts=3) stdin" "$h_j_file" "$h_j_stdin"
    assert_eq "smoke json(opts=3) C-ABI" "$h_j_file" "$h_j_c"
    assert_eq "smoke json(opts=3) WASM" "$h_j_file" "$h_j_w"
    echo "PASS synthetic multi-target parity (mmap == stdin == C-ABI == WASM): utf8=${h_u_file:0:16}.. md=${h_m_file:0:16}.. json=${h_j_file:0:16}.."

    local budget_err="$TMP_DIR/budget-err.txt"
    set +e
    head -c 200000 /dev/zero | ./zig-out/bin/skive extract --mem-budget 65536 - >/dev/null 2>"$budget_err"
    local rc=$?
    set -e
    if [[ "$rc" -ne 5 ]]; then
        echo "FAIL: expected stdin --mem-budget 65536 exit 5, got $rc" >&2
        cat "$budget_err" >&2
        exit 1
    fi
    if ! grep -q "skive: -: memory budget exceeded" "$budget_err"; then
        echo "FAIL: missing 'skive: -: memory budget exceeded' in stderr" >&2
        cat "$budget_err" >&2
        exit 1
    fi
    if grep -q "/nix/store" "$budget_err"; then
        echo "FAIL: raw /nix/store stack trace leaked on stderr" >&2
        cat "$budget_err" >&2
        exit 1
    fi
    echo "PASS stdin --mem-budget 65536 exit=5, zero /nix/store leak"
    echo "=== [skive-verify --fast] ALL CHECKS PASSED ==="
}

run_formal() {
    echo "=== [skive-verify --formal] Ensuring zig-out/bin/skive is built ==="
    if [[ ! -x zig-out/bin/skive ]]; then
        run_zig_cmd 'zig build -Doptimize=ReleaseFast'
    fi
    echo "=== [skive-verify --formal] Running scripts/verify-formal.sh ==="
    bash scripts/verify-formal.sh
    echo "=== [skive-verify --formal] ALL CHECKS PASSED ==="
}

check_corpus() {
    local corpus_dir="${SKIVE_CORPUS_DIR:-$REPO_ROOT/bench/corpus}"
    local required=(
        "$corpus_dir/sources/pdfjs-test/test/pdfs/tracemonkey.pdf"
        "$corpus_dir/sources/pdfjs-test/test/pdfs/pr6531_2.pdf"
        "$corpus_dir/sources/tabula-java/src/test/resources/technology/tabula/us-007.pdf"
        "$corpus_dir/sources/tabula-java/src/test/resources/technology/tabula/MultiColumn.pdf"
        "$corpus_dir/sources/pdfjs-test/test/pdfs/vertical.pdf"
        "$corpus_dir/sources/tabula-java/src/test/resources/technology/tabula/AnimalSounds.pdf"
        "$corpus_dir/sources/qpdf/qpdf/qtest/qpdf/enc-XI-R6,V5,U=view,O=master.pdf"
        "$corpus_dir/sources/py-pdf-benchmarks/source2e.pdf"
        "$corpus_dir/sources/soumu-whitepaper/soumu_r07_00zentai.pdf"
    )
    local missing=0
    for f in "${required[@]}"; do
        if [[ ! -f "$f" ]]; then
            echo "MISSING corpus file: $f" >&2
            missing=1
        fi
    done
    if [[ "$missing" -ne 0 ]]; then
        echo "error: required corpus files missing in $corpus_dir" >&2
        echo "hint: run 'python3 scripts/fetch-corpus.py --tier fast' (or '--tier full') or set SKIVE_CORPUS_DIR" >&2
        exit 1
    fi
}

case "$MODE" in
    --fast)
        run_fast
        ;;
    --formal)
        run_formal
        ;;
    --full)
        check_corpus
        run_fast
        echo "=== [skive-verify --full] Running scripts/verify-targets.sh ==="
        bash scripts/verify-targets.sh
        run_formal
        echo "=== [skive-verify --full] ALL CHECKS PASSED ==="
        ;;
esac
