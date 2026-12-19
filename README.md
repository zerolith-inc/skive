# skive

`skive` v0.1.2 is a pure Zig PDF engine under the MIT license. One codebase builds three outputs: a native CLI (`zig-out/bin/skive`), a static C-ABI library (`zig-out/lib/libskive.a` and `include/skive.h`), and a `wasm32-freestanding` module (`zig-out/bin/skive.wasm`, 241,303 bytes gzipped).

## What v0.1 ships

Version 0.1.2 covers PDF container parsing, decryption, font decoding, and structured extraction across three targets:

- **Container and decryption.** Parses PDF 1.0 through 2.0 with `header_offset` adjustment (up to 64 KiB across CLI, C-ABI, and WASM), ASCII XRef tables, XRef streams, hybrid `/XRefStm`, linear scan recovery, bounded 24-slot / 8 MiB `/ObjStm` LRU caching (`ObjStmCache`), and Standard Security Handler R2 through R6 empty-password decryption.
- **Stream filters and fonts.** Decodes `FlateDecode` (9-bit litlen / 8-bit dist two-level bulk Inflate with subtables and tolerant footers), `ASCIIHexDecode`, `ASCII85Decode`, `RunLengthDecode`, `LZWDecode`, and SIMD PNG and TIFF predictors. Resolves text through `WinAnsi`, `MacRoman`, `Differences`, and Adobe Glyph List encodings, variable-length CMap and `/ToUnicode` tables (full Unicode coverage for all scripts when `/ToUnicode` is present), built-in CJK CID tables (`Adobe-Japan1` full, `Adobe-GB1` full, `Adobe-Korea1` Hangul and core, `Adobe-CNS1` core), and TrueType and CFF `cmap` and `hmtx` readers. See [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES) for the Adobe 3-Clause BSD notices covering the CMap and Adobe Glyph List tables.
- **Extraction and layout.** Runs lock-free multi-threaded UTF-8 extraction, XY-Cut++ reading order with ruled, horizontal-ruled, and borderless table recovery, GFM Markdown, `GroundedSpan` JSON with fixed-point bounding boxes (emitting both per-page `utf8_offset` and document-global `doc_utf8_offset`), and five-class `PageTriage` (`born_digital`, `image_only_scan`, `vector_outlined_text`, `garbled_encoding`, and `hybrid_partial_scan`).
- **Targets.** Keeps core modules (`src/core` through `src/extract`) pure Zig with zero C dependencies. Ships a stripped native multi-threaded CLI (`mmap` zero-copy on regular files plus budgeted `-` `stdin` streaming and classified exit codes), a PIE static C-ABI library (`libskive.a`) with bundled `compiler_rt`, and a `wasm32-freestanding` (`simd128`) module capped by a 64 MiB `BudgetAllocator`, a resettable request arena, and a 2 MiB `BlockCache` for host-paged PDFs.

Structural editing and content-stream redaction (Slice 3) and 256 px banded 2D page rendering (Slice 4) are planned for later releases.

## Build and test

Enter the Nix shell to load pinned Zig 0.16.0 and reference PDF tools (`mupdf`, `poppler-utils`, `qpdf`, `hyperfine`, `utf8proc`):

```sh
nix develop
zig build -Doptimize=ReleaseFast
zig build lib -Doptimize=ReleaseFast
zig build wasm
zig build bench -Doptimize=ReleaseFast
zig build test
```

## Quickstart

### CLI

Inspect metadata, extract UTF-8 text (`\f` page delimiter), emit GFM Markdown, or emit `GroundedSpan` JSON from a file path (mapped zero-copy via `mmap`) or `-` (`stdin`):

```sh
zig-out/bin/skive --version
zig-out/bin/skive info document.pdf
zig-out/bin/skive extract --threads 4 document.pdf
zig-out/bin/skive markdown --threads 4 --mem-budget 67108864 --born-digital-only document.pdf
zig-out/bin/skive json --threads 4 --mem-budget 67108864 --born-digital-only --no-spans document.pdf
zig-out/bin/skive json --threads 4 --mem-budget 67108864 --born-digital-only --no-spans - < document.pdf
```

CLI options:

- `--threads N` (`extract`, `markdown`, `json`): worker thread count (`N >= 1`, default `1`).
- `--mem-budget BYTES` (`info`, `extract`, `markdown`, `json`): hard allocation ceiling in bytes (`0` disables the extractor ceiling; `-` `stdin` and non-regular streams default to a 512 MiB input cap when `0`, or strictly enforce `BYTES` across buffered input plus extraction).
- `--born-digital-only` (`extract`, `markdown`, `json`): exclude pages triaged as `garbled_encoding`, `image_only_scan`, or `vector_outlined_text` from emitted UTF-8 text and Markdown (retaining `born_digital` and non-garbled `hybrid_partial_scan` pages). In `json` output, excluded pages retain their `triage` and `needs_ocr` metadata with empty `markdown`, `blocks`, `tables`, and `spans`. Exits `0` with empty text/Markdown when 0 valid pages remain.
- `--no-spans` (`json` only): omit per-page `spans[]` bounding boxes while keeping `pages[]`, `triage`, `needs_ocr`, `markdown`, `blocks[]`, `tables[]`, and `needs_ocr_pages`.

CLI exit codes (`skive: <path>: <reason>` on `stderr`, never raw Zig stack traces):

- `0`: success.
- `1`: invalid or corrupt PDF.
- `2`: CLI usage error.
- `3`: unsupported PDF feature.
- `4`: encrypted PDF (password required).
- `5`: memory budget exceeded.
- `7`: file or stream I/O error.
- `8`: internal error.

### C-ABI

Include `include/skive.h` and link `zig-out/lib/libskive.a` with `-lm`:

```c
#include <stdio.h>
#include <stdint.h>
#include "skive.h"

int extract_example(const uint8_t *pdf_bytes, size_t pdf_len) {
	int32_t ver = skive_parse_header(pdf_bytes, pdf_len);
	if (ver < 0) return 1;

	SkiveExtractOptions opts = {
		.threads = 4,
		.flags = SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY | SKIVE_EXTRACT_FLAG_NO_SPANS,
		.mem_budget_bytes = 64u * 1024u * 1024u,
	};
	uint8_t *out_ptr = NULL;
	size_t out_len = 0;
	int32_t rc = skive_extract_json_with_options(pdf_bytes, pdf_len, &opts, &out_ptr, &out_len);
	if (rc != SKIVE_OK) return rc;

	/* On SKIVE_OK, out_ptr is guaranteed non-null and aligned even when out_len == 0. */
	fwrite(out_ptr, 1, out_len, stdout);
	skive_free_buffer(out_ptr, out_len);
	return 0;
}
```

Compile a C caller against the static library:

```sh
cc -O2 -Iinclude scripts/verify-c-abi.c zig-out/lib/libskive.a -lm -o /tmp/skive-c-verify
/tmp/skive-c-verify self-test
```

`include/skive.h` exports `skive_extract_{utf8,markdown,json}_alloc`, `skive_extract_{utf8,markdown,json}_with_options`, `skive_free_buffer`, and `skive_bench_vtable`.

### WebAssembly

Instantiate `zig-out/bin/skive.wasm` with one host import, `env.skive_host_read_at(offsetBigInt, destPtr, destLen)`. Use `skive_extract_{utf8,markdown,json}` (or `*_opts` with `flags`) for in-memory PDFs. Use `skive_extract_paged_{utf8,markdown,json}` (or `*_opts` with `flags`) for large PDFs so the file stays outside WASM linear memory and streams through a 2 MiB `BlockCache`. On `SKIVE_OK` (`0`), `outPtr` is guaranteed non-zero even when `outLen === 0`.

```js
import fs from "node:fs";

let activeFd = -1;
let instance = null;

const wasmBytes = fs.readFileSync("zig-out/bin/skive.wasm");
({ instance } = await WebAssembly.instantiate(wasmBytes, {
	env: {
		skive_host_read_at(offsetBig, destPtr, destLen) {
			const buf = new Uint8Array(instance.exports.memory.buffer, destPtr >>> 0, destLen >>> 0);
			return fs.readSync(activeFd, buf, 0, destLen >>> 0, Number(offsetBig));
		},
	},
}));

const ex = instance.exports;
const filePath = "document.pdf";
const size = fs.statSync(filePath).size;
activeFd = fs.openSync(filePath, "r");

const FLAG_BORN_DIGITAL_ONLY = 1 << 0;
const FLAG_NO_SPANS = 1 << 1;
const slots = ex.skive_alloc(8) >>> 0;
const rc = ex.skive_extract_paged_json_opts(
	BigInt(size),
	slots,
	slots + 4,
	FLAG_BORN_DIGITAL_ONLY | FLAG_NO_SPANS,
);
const view = new DataView(ex.memory.buffer);
const outPtr = view.getUint32(slots, true);
const outLen = view.getUint32(slots + 4, true);
const text = new TextDecoder().decode(new Uint8Array(ex.memory.buffer, outPtr, outLen));

ex.skive_free(outPtr, outLen);
ex.skive_free(slots, 8);
fs.closeSync(activeFd);
```

See [scripts/verify-wasm.mjs](scripts/verify-wasm.mjs) for a full runnable example covering all exports, option flags, OOM sweeps, and leak checks (`skive_wasm_current_bytes() === 0`).

## Verified v0.1 benchmarks

All measurements below ran on Linux x86_64 with a 12th Gen Intel Core i5-12400 (12 logical cores), Zig 0.16.0 (`ReleaseFast` native, `ReleaseSmall` wasm32), `mutool 1.28.5`, and `pdftotext 26.11.0`.

### In-process fast corpus (209 PDFs, 157.0 MiB, 4,274 pages)

Measured with `zig-out/bin/skive-bench` (`verdict=PASS`, Gates 1 through 3 passing with `err=0, det=0, zero_work=0, page_mis=0, cons_fail=0, split_drops=0, reg=0`, `6,688,748` glyphs extracted, `177,866,988` decompressed stream bytes, `21` `needs_ocr` pages, `30.89 MiB` peak arena):

| Mode | Median | Range (min to max) | Throughput | Pages per second |
| --- | ---: | ---: | ---: | ---: |
| `skive` (`threads=1`) | 1,494.5 ms | 1,480.3 to 1,532.2 ms | 105.04 MB/s | 2,859.9 pages/s |
| `skive` (`threads=4`) | 813.4 ms | 808.5 to 871.0 ms | 193.01 MB/s | 5,254.7 pages/s |

### CLI comparison against MuPDF and Poppler

The table below reports `hyperfine --shell=none` results across 7 runs on `tracemonkey.pdf` and 5 runs on `source2e.pdf` and `soumu_r07_00zentai.pdf`.

| File | Command | Mean wall time | Range (min to max) | Peak RSS | Speedup versus baseline |
| --- | --- | ---: | ---: | ---: | --- |
| `tracemonkey.pdf` (14 pages, 1.0 MiB) | `skive extract --threads 1` | 19.2 ms | 16.5 to 21.7 ms | 5.2 MiB | 4.2x `mutool`, 7.6x `pdftotext` |
| `tracemonkey.pdf` (14 pages, 1.0 MiB) | `skive extract --threads 4` | 11.6 ms | 10.0 to 12.8 ms | 8.0 MiB | 6.9x `mutool`, 12.5x `pdftotext` |
| `tracemonkey.pdf` (14 pages, 1.0 MiB) | `mutool draw -F txt` | 80.5 ms | 77.2 to 84.4 ms | 16.6 MiB | 1.0x (`mutool`) |
| `tracemonkey.pdf` (14 pages, 1.0 MiB) | `pdftotext` | 145.0 ms | 122.6 to 178.6 ms | 19.5 MiB | 1.0x (`pdftotext`) |
| `source2e.pdf` (1,617 pages, 6.6 MiB) | `skive extract --threads 1` | 590.4 ms | 572.2 to 630.5 ms | 19.1 MiB | 3.6x `mutool`, 12.0x `pdftotext` |
| `source2e.pdf` (1,617 pages, 6.6 MiB) | `skive extract --threads 4` | 300.7 ms | 263.6 to 335.4 ms | 24.9 MiB | 7.2x `mutool`, 23.6x `pdftotext` |
| `source2e.pdf` (1,617 pages, 6.6 MiB) | `mutool draw -F txt` | 2,154.9 ms | 1,852.2 to 2,404.7 ms | 102.8 MiB | 1.0x (`mutool`) |
| `source2e.pdf` (1,617 pages, 6.6 MiB) | `pdftotext` | 7,088.7 ms | 6,364.0 to 7,366.1 ms | 217.2 MiB | 1.0x (`pdftotext`) |
| `soumu_r07_00zentai.pdf` (256 pages, 39.2 MiB) | `skive extract --threads 1` | 294.5 ms | 291.4 to 298.0 ms | 55.5 MiB | 17.3x `mutool`, 24.1x `pdftotext` |
| `soumu_r07_00zentai.pdf` (256 pages, 39.2 MiB) | `skive extract --threads 4` | 169.8 ms | 156.9 to 176.2 ms | 59.2 MiB | 30.0x `mutool`, 41.9x `pdftotext` |
| `soumu_r07_00zentai.pdf` (256 pages, 39.2 MiB) | `mutool draw -F txt` | 5,100.2 ms | 4,727.8 to 5,345.2 ms | 340.4 MiB | 1.0x (`mutool`) |
| `soumu_r07_00zentai.pdf` (256 pages, 39.2 MiB) | `pdftotext` | 7,106.7 ms | 6,531.9 to 7,519.7 ms | 28.2 MiB | 1.0x (`pdftotext`) |

### Full corpus compatibility sweep (6,416 PDFs, 2,187.2 MiB)

A `ReleaseSafe` `libskive.a` driver swept all 6,416 files in `bench/corpus/manifest-full.tsv` (including 192 malformed and fuzz files) under a 64 MiB memory budget and a 20-second per-file timeout:

- **Panics.** 0.
- **Hangs or timeouts.** 0.
- **Valid oracle page-count parity.** 6,199 of 6,224 (99.60%).
- **Work completed.** 45,268 pages and 53,780,986 glyphs extracted in 7.87 seconds across 8 workers.

### WebAssembly size, cross-target determinism, and 100-run memory proof

The verification script `bash scripts/verify-targets.sh` confirmed the following results in Node.js WebAssembly:

- **Module size.** `zig-out/bin/skive.wasm` (`ReleaseSmall`, `simd128`) is 725,886 bytes raw and 282,750 bytes gzipped (complete official Adobe CJK CID-to-Unicode tables, no 250 KB gzipped cap).
- **Cross-target determinism.** UTF-8, Markdown, JSON, and `--born-digital-only --no-spans` JSON outputs match SHA-256 identically across CLI (`--threads 1`, `--threads 4`, and `-` `stdin`), C-ABI (`threads=1`, `threads=4`, `skive_extract_*_with_options`, and `skive_bench_vtable`), WASM in-memory (`*_opts`), and WASM paged (`paged_*_opts`) on `tracemonkey.pdf`, `pr6531_2.pdf`, `us-007.pdf`, `MultiColumn.pdf`, and `vertical.pdf`. UTF-8 and Markdown outputs also match identically on `source2e.pdf` and `soumu_r07_00zentai.pdf`.
- **Repeated runs on `source2e.pdf` (1,617 pages, 6.6 MiB).** In-memory `skive_extract_utf8` stays at 19.49 MiB `skive_wasm_peak_bytes` and flat 32.44 MiB `memory.buffer.byteLength` across all 100 runs (0 bytes live after every call).
- **Repeated runs on `soumu_r07_00zentai.pdf` (256 pages, 39.2 MiB).** Paged `skive_extract_paged_utf8` stays at 22.36 MiB `skive_wasm_peak_bytes` and flat 40.50 MiB `memory.buffer.byteLength` across all 100 runs (0 bytes live after every call).

## Reproduce benchmarks and target checks

Fetch the gitignored benchmark corpus defined in [bench/corpus-sources.json](bench/corpus-sources.json):

```sh
python3 -m unittest scripts/test_fetch_corpus.py
python3 scripts/fetch-corpus.py --tier fast
python3 scripts/fetch-corpus.py --tier full
```

`--tier fast` writes `bench/corpus/manifest-fast.tsv` (247 stratified files, 193.5 MiB across all 11 categories, including `multilingual_non_latin` and `semantics_primary`). `--tier full` adds OSS engine regression suites, wild web/GovDocs1 archives, non-Latin script corpora (incl. 727 HTTP Range-fetched `CC-MAIN-2021-31-PDF-UNTRUNCATED` PDFs across 23 non-Latin language tags, of which 191 target damaged fonts, high unmapped Unicode, non-embedded fonts, parse/container errors, and regional legacy producers), and primary-source institutional PDFs (incl. 195 HTTP Range-fetched `cc-semantics-primary` PDFs across regulatory, public tenders/courts, industrial datasheets/SDS, corporate IR/central banks, and standards/energy/legal; 19,280 unique files, 7,404.2 MiB across 43 sources) and writes both manifests.

Run the cross-target SHA-256 and 100-run WebAssembly verification suite:

```sh
bash scripts/verify-targets.sh
```

Generate the oracle baseline JSONL first, then run the in-process benchmark runner and `hyperfine` CLI comparisons inside `nix develop`:

```sh
nix develop -c bash -c '
	mkdir -p bench/results
	./zig-out/bin/skive-bench oracle-baseline \
		--manifest bench/corpus/manifest-fast.tsv \
		--corpus-dir bench/corpus \
		--out bench/results/oracle-fast.jsonl
	./zig-out/bin/skive-bench run \
		--manifest bench/corpus/manifest-fast.tsv \
		--corpus-dir bench/corpus \
		--oracle bench/results/oracle-fast.jsonl \
		--runs 7 --threads 1
	./zig-out/bin/skive-bench run \
		--manifest bench/corpus/manifest-fast.tsv \
		--corpus-dir bench/corpus \
		--oracle bench/results/oracle-fast.jsonl \
		--runs 7 --threads 4
	hyperfine --shell=none --warmup 1 --runs 5 \
		"./zig-out/bin/skive extract --threads 1 bench/corpus/sources/py-pdf-benchmarks/source2e.pdf" \
		"./zig-out/bin/skive extract --threads 4 bench/corpus/sources/py-pdf-benchmarks/source2e.pdf" \
		"mutool draw -F txt -o /dev/null bench/corpus/sources/py-pdf-benchmarks/source2e.pdf" \
		"pdftotext bench/corpus/sources/py-pdf-benchmarks/source2e.pdf -"
'
```

Note on `skive-bench` gates: `manifest-fast.tsv` includes intentionally malformed `killerpdf-fuzz` files (`expect_valid = false`, checked for zero panics, zero timeouts, zero leaks, and thread determinism when `SKIVE_OK` is returned), and Gate 3 verifies adjacent fake-bold deduplication without relaxing 1-character drop detection (`skive-bench self-check`).

## License

`skive` is licensed under the MIT License ([LICENSE](LICENSE)). Derived Adobe CMap and Adobe Glyph List tables are covered by the Adobe 3-Clause BSD License in [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).

See [docs/architecture.md](docs/architecture.md) for the data model, memory budgets, parallel execution phases, deterministic oracle, and slice roadmap.
