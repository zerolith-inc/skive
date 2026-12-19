# Architecture and benchmark plan

`skive` is a pure Zig PDF engine under the MIT license. One codebase builds three outputs: a native CLI (`zig-out/bin/skive`), a static C-ABI library (`zig-out/lib/libskive.a`) for in-process callers such as the Rust `semantics` worker, and a small `wasm32-freestanding` module (`zig-out/bin/skive.wasm`) for Cloudflare Workers and browsers.

Performance, memory bounds, and binary size define the product. Core invariants and PDF specification requirements are fixed upfront. Four structural forks with uncertain performance tradeoffs are decided by parallel worktree prototypes against a frozen in-process benchmark runner and a four-layer deterministic oracle.

## Target budgets

- Core text extraction and structural edit `.wasm` size (`ReleaseSmall`): ships complete official Adobe CJK CID-to-Unicode tables without a 250 KB gzipped cap (raw and `gzip -9` sizes are logged on every build).
- Full engine with 2D renderer `.wasm` size (`ReleaseSmall`): under 1.5 MB gzipped.
- Cloudflare Workers memory ceiling: total V8 isolate memory (JS heap plus WASM linear memory) stays under 128 MB, with `skive.wasm` capped by a 64 MiB `BudgetAllocator` and flat high-water memory across repeated requests.
- Single-thread text extraction throughput on `manifest-fast.tsv`: at least 1.5x faster than `mutool draw -F txt` and at least 2.5x faster than `pdftotext`.

## Core data structures and ownership

`skive` separates input storage, immutable document metadata, pre-decoded page resources, worker-owned scratch memory, and optional edit state so each piece has a single owner. Page processing runs without locks on native threads and executes identical code single-threaded on WebAssembly.

### Core Zig types

Type branding prevents mixing object numbers, page indices, and interned PDF names at compile time.

```zig
pub const ObjNum = enum(u32) { _ };
pub const GenNum = u16;
pub const PageIndex = enum(u32) { _ };

pub const NameId = enum(u32) {
    Type, Pages, Page, Kids, Count, Contents, Resources, Font, XObject,
    Length, Filter, DecodeParms, Predictor, Columns, FlateDecode, Encrypt,
    MediaBox, CropBox, Rotate, Subtype, Form, Image, ToUnicode, Encoding,
    _,
};

pub const ObjRef = packed struct(u64) {
    num: u32,
    gen: u16,
    _pad: u16 = 0,
};

pub const ByteSource = union(enum) {
    memory: []const u8,
    paged: struct {
        ctx: *anyopaque,
        len: u64,
        read_at: *const fn (ctx: *anyopaque, offset: u64, dest: []u8) anyerror!usize,
        cache: *BlockCache, // Fixed 2 MiB LRU (64 KiB x 32 slots) for large WASM or HTTP Range inputs
    },
};

// 16 bytes per object: 250,000 objects occupy 4 MiB.
pub const XRefEntry = extern struct {
    pub const Kind = enum(u8) { free, in_file, compressed };
    payload_a: u64, // in_file: byte offset | compressed: objstm ObjNum
    payload_b: u32, // in_file: 0           | compressed: index inside /ObjStm
    gen: u16,       // always 0 for compressed objects
    kind: Kind,
    _flags: u8 = 0,
};

pub const Value = union(enum) {
    null_val,
    bool_val: bool,
    int: i64,
    real: f64,
    name: NameId,
    string: PdfString, // Zero-copy raw slice when unencrypted, or arena slice after decrypt/unescape
    array: []const Value,
    dict: DictView,    // Sorted (NameId, Value) slice
    stream: StreamRef, // Dict plus raw byte range; decompression stays lazy
    indirect: ObjRef,
};

// Deterministic extraction locator for Semantics evidence grounding.
pub const GroundedSpan = struct {
    page: PageIndex,
    bbox_pt: [4]f32,       // [x0, y0, x1, y1] normalized to CropBox in f32
    utf8_offset: u32,      // Byte offset inside normalized UTF-8 or Markdown output
    utf8_len: u32,
    source_stream: ObjRef, // Source content stream for redaction and debugging
};

pub const PageTriage = enum(u8) {
    born_digital,         // Valid Unicode text extracted; needs_ocr = false
    image_only_scan,      // Zero text plus large image coverage; needs_ocr = true
    vector_outlined_text, // Zero text plus >= 300 small closed subpaths; needs_ocr = true
    garbled_encoding,     // Glyphs present but PUA or U+FFFD ratio exceeds threshold; needs_ocr = true
    hybrid_partial_scan,  // Born-digital text mixed with large scanned image regions; needs_ocr = true
};
```

### Three-phase lock-free parallelism

PDF `/Resources` dictionaries live across inherited `/Pages` ancestors, individual `/Page` objects, nested Form XObjects (`/Subtype /Form`), and Type 3 `/CharProcs`. Parsing all fonts at document open wastes work on unused CJK fonts, while lazy parsing inside page workers causes duplicate parsing across threads or lock contention. `skive` splits execution into three phases:

1. Phase 1 (resource discovery): Walk the `/Resources` dictionaries of the requested page range and collect unique font and CMap `ObjRef` entries.
2. Phase 2 (parallel resource decode): Decode the unique font metrics, encodings, and `ToUnicode` tables in parallel into an immutable `ResourceTable`. Glyph outlines (`glyf`, `CFF`) load only when rendering.
3. Phase 3 (lock-free page execution): Run each page against immutable `Document`, immutable `ResourceTable`, and a worker-owned `PageScratch` with zero shared mutable state and zero locks.

### Ownership and memory budgets

| Owner | Stored data | Lifetime | Native multi-core budget | Cloudflare Workers WASM budget (128 MB isolate) |
| --- | --- | --- | --- | --- |
| Caller or OS | `ByteSource` input PDF | Immutable until `Document.close` | `mmap` (`MAP_PRIVATE`, zero physical copy) | Linear memory up to 16 MiB; above 16 MiB read via host `read_at` import plus 2 MiB `BlockCache` |
| `Document` (immutable) | `header_offset`, `XRefEntry` table, interned `NameTable`, flat `[]PageMeta`, `DecryptContext` | Open to close | 4 to 16 MiB for 100k to 500k objects | Hard cap 16 MiB; oversize XRef returns `error.MemoryBudgetExceeded` |
| `ResourceTable` (immutable during run) | Decoded `FontMetrics` (widths, encodings, flat `ToUnicode` tables) for requested pages | Active page batch | Shared read-only, zero locks | Max 12 MiB LRU; large unsubsetted CJK fonts slice `cmap` and `hmtx` without copying |
| `PageScratch` (worker-owned) | Per-page `ArenaAllocator`, fixed 64 KiB Inflate ring, 256 KiB fast decompression slab, bounded 24-slot / 8 MiB `/ObjStm` mini LRU (`ObjStmCache`) | Reset per page with `retain_with_limit = 4 MiB` | 4 to 8 MiB per worker thread | Single worker, 16 MiB cap; rendering reuses a 256 px horizontal band buffer (2.6 MiB) |
| `EditOverlay` (edit paths only) | `AutoHashMapUnmanaged(ObjNum, Value)`, new object allocator, dedicated arena | Active edit session | Modified objects only; unchanged streams copy directly from `ByteSource` | Modified objects only, 16 MiB cap |

Why WASM needs `ByteSource`, `BudgetAllocator`, and 256 px bands: Cloudflare Workers counts JS heap and WASM linear memory together against 128 MB, and `memory.grow` never shrinks. Copying a 45 MB PDF from JS into WASM linear memory consumes 90 MB before parsing starts, and a full A4 300 DPI RGBA page buffer (`2480 * 3508 * 4 = 34.8 MB`) immediately triggers OOM. `src/wasm.zig` wraps `std.heap.wasm_allocator` in a 64 MiB `BudgetAllocator`, resets its reusable arena at the end of every request, reads large inputs through `ByteSource.paged`, and renders in 256 px horizontal bands (2.54 MiB at A4 300 DPI).

## Module layout and boundary rules

Engine modules 1 through 8 must not import OS APIs, filesystem APIs, or `std.Io` instances. They accept only `ByteSource`, `std.mem.Allocator`, and in-memory `std.Io.Reader` or `std.Io.Writer` interfaces. All platform concerns stay in `src/main.zig`, `src/c_api.zig`, and `src/wasm.zig`.

1. `src/core/`: `%PDF-` `header_offset` adjustment, XRef tables and streams, hybrid `/XRefStm`, linear scan recovery, cycle-guarded graph walks (`VisitedSet`), lexer, object parser, `/ObjStm` index parser, and flat page tree builder.
2. `src/crypto/`: Standard Security Handler R2 through R6 (RC4-40, RC4-128, AES-128, AES-256, ISO 32000-2 Algorithm 2.B), per-`(obj_num, gen_num)` key derivation, and `/Crypt` `/Identity` metadata exemptions using `std.crypto`.
3. `src/filter/`: Stream filter chains (`FlateDecode`, `ASCIIHexDecode`, `ASCII85Decode`, `RunLengthDecode`, `LZWDecode`), PNG and TIFF `Predictor` row reconstruction, tolerant zlib/raw footer handling, and per-stream (64 MiB default) plus document-wide decompression limits. Image codecs (`DCTDecode`, `JPXDecode`, `JBIG2Decode`, `CCITTFaxDecode`) stay deferred until Slice 4; text extraction reads only image dictionary headers.
4. `src/font/`: Encodings (`WinAnsi`, `MacRoman`, `Differences`, Adobe Glyph List), variable-length CMap parser, `/ToUnicode` tables (full Unicode for all scripts), compressed built-in CJK CID-to-Unicode tables (`Adobe-Japan1` full, `Adobe-GB1` full, `Adobe-Korea1` Hangul and core, `Adobe-CNS1` core; see `THIRD_PARTY_NOTICES`), and lightweight TrueType and CFF `cmap` and `hmtx` readers.
5. `src/content/`: Content stream tokenizer, graphics state stack (`CTM`, `TextState`, `ClipBBox`), and depth-capped Form XObject recursion.
6. `src/extract/`: Fake-bold duplicate removal, off-clip glyph filtering, word and line assembly, reading-order recovery, table extraction, five-class `PageTriage`, and deterministic UTF-8, Markdown, and `GroundedSpan` JSON emitters.
7. `src/edit/`: Sparse `EditOverlay`, single-generation garbage-collected writer, `/ObjStm` repacking, merge and split, and true content-stream redaction.
8. `src/render/`: Path flattening, band or tile clipping, glyph rasterization, image decoding, transparency group compositing, and RGBA or PNG output.
9. Platform target wrappers:
   - `src/main.zig`: Native CLI (read-only `mmap` on regular files, budgeted `-` `stdin` / pipe fallback, classified exit codes, `std.Io`).
   - `src/c_api.zig`: Static C-ABI (`libskive.a`, `include/skive.h`, `skive_extract_*_alloc` and `skive_extract_*_with_options`, non-null 0-byte sentinel).
   - `src/wasm.zig`: `wasm32-freestanding` (`simd128`) exports with 64 MiB `BudgetAllocator`, resettable request `ArenaAllocator` + slot recycler, `*_opts` flag parity, and streaming/paged output.

## Pre-settled invariants versus architectural forks

### Pre-settled invariants (implemented once in common core)

Six design choices are fixed upfront because PDF semantics or arithmetic already settles them:

1. **Lazy zero-copy objects plus sparse `EditOverlay`.** Decoding all objects upfront into a flat SoA pool wastes CPU and breaks the WASM 128 MB budget on Word or InDesign Tagged PDFs where 80% of 500,000 objects sit inside an unreferenced `/StructTreeRoot`. Encrypted PDFs also require per-object key derivation and indirect `/Length` resolution before lexing streams. Keeping `XRefEntry` flat, parsing into `PageScratch`, and attaching `EditOverlay` only during edits costs one null check on read paths.
2. **Cycle guards on every graph traversal.** `/Prev` trailer chains, `/Pages` `/Kids` trees, `/Resources` inheritance, indirect `/Length`, Form XObject `/Do`, and Type 3 `/CharProcs` all enforce fixed depth caps (64 for trees, 16 for XObjects) and a `VisitedSet`.
3. **Two-stage damaged XRef and `header_offset` recovery.** Add `header_offset` (byte index of `%PDF-`) to every XRef offset and verify the `N G obj` token in O(1). If verification fails, scan the file with SIMD byte matching to rebuild `XRefEntry` from `N G obj` and `stream`/`endstream` markers. Fall back to forward stream scanning only when `offset + length` fails an O(1) `endstream` check.
4. **Context-dependent decryption in `core`.** Support automatic empty-password unlock for R2 through R6 permission-locked documents. Prevent double decryption inside `/ObjStm` and honor `/EncryptMetadata false` (`/Identity`) through types.
5. **Font-driven variable-length string decoding and five-step Unicode fallback.** Slice PDF strings according to the active font CMap `codespacerange` (1 to 4 bytes; 2 bytes fixed for `Identity-H/V`). Resolve Unicode in fixed order: `BDC /ActualText`, then `/ToUnicode`, then predefined CJK ROS or Encoding plus AGL, then embedded font `cmap`, then increment `unmapped_glyph_count`.
6. **Lightweight vector and image collection during text passes.** Record horizontal and vertical ruling segments (`m`, `l`, `re`, `S`, `f`), image bounding boxes (`Do`, `BI`), and small closed subpath counts during Slice 1 extraction so Slice 2 table detection and `vector_outlined_text` triage need no second content-stream architecture.

### Real-world PDF edge cases

| Edge case | Failure mode in naive engines | Structural solution in `skive` |
| --- | --- | --- |
| Incremental updates plus hybrid `/XRefStm` | Reading only ASCII `xref` drops compressed objects, or older `/Prev` overwrites newer generations | Walk `startxref` backwards through `/Prev`; in each generation register main `xref` then `/XRefStm` with first-writer-wins semantics |
| `/ObjStm` parallel thrashing | Re-inflating a 200-object stream on every indirect reference | Cache the `(obj_num, rel_offset)` index and decompressed slice in a 24-slot / 8 MiB mini LRU inside `PageScratch` |
| Broken `/FlateDecode` footers and `/Predictor 12` | Zig 0.16 `std.compress.flate.Decompress` enforces strict RFC 1950 Adler-32 checksums and omits PNG predictors | Wrap zlib/raw auto-detection with tolerant footer handling and chain PNG (`Up`, `Sub`, `Average`, `Paeth`) and TIFF predictors |
| Vertical Japanese CJK and ligatures | Horizontal `y` sorting splits vertical text into single-character lines and ignores `/W2` metrics | Track CMap `/WMode 1` in `FontMetrics`, compute vertical glyph boxes from `/DW2` and `/W2`, and cluster vertical runs in layout |
| Fake bold and off-clip hidden text | 0.2 pt shifted duplicate draws emit doubled characters, and clipped template text leaks into output | Discard glyphs outside `ClipBBox` and collapse adjacent identical codepoints with >85% box overlap and <0.15 em offset |
| Decompression bombs and large images | A 10 KB nested Flate stream expands to 2 GB and OOM-kills the worker | Enforce per-stream (64 MiB default) and cumulative expansion caps; skip decoding `/Subtype /Image` streams during text extraction |
| Incomplete redaction | Drawing a black box leaves text behind, or mutating a shared Form XObject corrupts other pages | Split string operators around redacted glyphs, CoW-clone shared Form XObjects or images when refcount > 1, mask image pixels, and emit a single-generation rewrite purging `/Annots`, `/StructTreeRoot` `/ActualText`, and XMP |

### Four architectural forks for parallel Arena bakeoffs

Each fork below is resolved by spawning competing implementations in isolated git worktrees against the frozen benchmark runner and four-layer oracle. The winning base adopts any superior isolated mechanism from losing candidates by hand.

#### Fork 1 (Slice 1): Stream decompression and Predictor pipeline

Zig 0.16 `std.compress.flate.Decompress` uses a 9-bit table with linked-list fallback (`findLinked`) over a 64 KiB window and strict Adler-32 checks. Flate plus PNG Predictor often dominates text extraction time.

- **Candidate 1A (64 KiB fixed-ring streaming pull):** Tolerant wrapper over `std.compress.flate.Decompress` piped directly into a row-streaming PNG/TIFF predictor via `std.Io.Reader`. Minimum `.wasm` size and constant 64 KiB memory even on 50 MB streams.
- **Candidate 1B (pure-Zig 64-bit `libdeflate`-style bulk Inflate plus `@Vector(16, u8)` SIMD Predictor plus streaming fallback):** For streams fitting inside the 256 KiB `PageScratch` slab (>95% of content streams and `/ObjStm`), decode with 9-bit litlen / 8-bit dist primary lookup tables plus subtables (`src/filter/flate_fast.zig`), unaligned 16-byte LZ77 copies, and `@Vector(16, u8)` SIMD predictor rows; fall back to chunked streaming when needed.
- **Decision gate:** 100% decompressed stream SHA-256 parity against `qpdf` on `manifest-fast.tsv`, plus decompression MB/s, end-to-end median time, peak RSS, and `.wasm` size delta (ceiling +30 KB gzipped).

#### Fork 2 (Slice 1): Content stream execution model

- **Candidate 2A (zero-alloc single-pass Stack Machine):** SWAR/SIMD whitespace scanning and fast fixed-point number parsing into a `[64]Operand` stack, dispatching packed `u32` operator tags directly to `comptime` sinks (`ExtractSink`, `RedactSink`, `RenderSink`).
- **Candidate 2B (flat page-Arena `PageTape` IR):** Execute graphics state (`q`/`Q`/`cm`), Form XObject expansion, font decoding, clip checks, and `SourceSpan` byte-range tracking once into contiguous arrays (`[]GlyphQuad`, `[]RuleSeg`, `[]PathCmd`, `[]ImageBox`) inside `PageScratch`.
- **Decision gate:** Compare plain text extraction latency (if 2B stays within 10% of 2A), Form XObject-heavy documents, and per-page arena bytes. Staying under 10% overhead strongly favors 2B because it avoids re-parsing during Slice 3 redaction and Slice 4 256 px banded WASM rendering.

#### Fork 3 (Slice 2): Reading order and table recovery

- **Candidate 3A (top-down recursive XY-Cut++ plus planar rule graph and whitespace projection):** Peel full-width spanning headers first, recursively split columns on XY projection profiles, intersect vector `RuleSeg` grids first, and fall back to column-interval histograms for borderless tables.
- **Candidate 3B (bottom-up nearest-neighbor visibility graph, Docstrum/Voronoi style):** Link right and bottom neighbor glyph runs, prune edges crossing vector rules, derive topological reading order from connected components, and extract 2D lattice subgraphs (including merged cells) as tables.
- **Decision gate:** Reading-order edit distance, table TEDS score on 2-column papers and Japanese/US financial tables, and layout runtime under 0.5 ms per page.

#### Fork 4 (Slice 4): 2D vector and glyph rasterizer

- **Candidate 4A (64x64 L1-resident tile or sparse-strip `@Vector` SIMD):** Bin geometry into L1-resident tiles and composite isolated transparency groups in cache for multi-core scaling and low memory overhead.
- **Candidate 4B (256 px horizontal band analytic scanline AET plus `@Vector` span blending):** Compute exact analytic area coverage per scanline (`MuPDF`/`AGG` style) inside reusable 256 px bands for crisp small text and low edge memory on dense CAD drawings.
- **Decision gate:** Page SSIM against `mutool draw -r 150`, single-core and multi-core render time, and completion of A4 300 DPI pages with transparency groups inside the WASM 64 MiB `BudgetAllocator`.

## Deterministic benchmark runner and four-layer oracle

### Frozen engine swap ABI (`bench/abi.zig`)

Running external CLI subprocesses across thousands of PDFs wastes seconds in `fork`/`exec` overhead and hides microsecond parser gains. Parallel agents swap engines behind a frozen C-ABI vtable in `bench/abi.zig` (which Arena and Hillclimb agents must not edit) loaded by `zig-out/bin/skive-bench`:

```zig
pub const SkiveBenchStats = extern struct {
    pages_processed: u64,
    glyphs_extracted: u64,
    streams_decompressed_bytes: u64,
    needs_ocr_pages: u64,
    peak_arena_bytes: u64,
};

pub const SkiveEngineVTable = extern struct {
    abi_version: u32 = 1,
    name: [*:0]const u8,
    extract_utf8: ExtractFn,
    extract_markdown: ?ExtractFn = null,
    extract_json: ?ExtractFn = null,
};
```

Every run records `SkiveBenchStats` alongside timing so skipped work or silent errors fail immediately instead of showing up as fake speedups. Cold-start CLI timings are measured separately with `hyperfine`.

### Four-layer deterministic oracle

`pdftotext` and `mutool` disagree on whitespace, column order, and ligatures on 30 to 40% of wild PDFs. Exact full-string equality against either tool produces false failures. `skive` validates output in four layers without LLMs:

1. **Gate 1 (safety and determinism, 100.0% required across `manifest-full.tsv`):** Zero panics, zero Zig `ReleaseSafe` or `wasm32` traps, zero `std.testing.allocator` leaks, zero per-file timeouts, zero `BudgetAllocator(64 MiB)` overflows, and 100% UTF-8 SHA-256 identity across `threads=1`, `threads=N`, and `wasm32`.
2. **Gate 2 (container and stream bit-exact parity, 100.0% required on valid PDFs):** For every file opened cleanly by `qpdf` or `mutool`, `page_count`, `MediaBox`/`CropBox`/`Rotate`, and decompressed stream SHA-256 match `qpdf --qdf` or `mutool clean -d` bit-for-bit.
3. **Gate 3 (character-multiset agreement oracle):** Compute Unicode NFKC plus whitespace-stripped codepoint and character 3-gram multiset F1 per page.
   - Consensus subset (`pdftotext -raw` and `mutool draw -F txt` agree at >= 99.0%): `skive` must reach F1 >= 99.5% with zero regressed files compared to baseline.
   - Zero-reward-hacking & multi-encoding parity: Gate 1 strictly validates raw UTF-8 and rejects NUL/disallowed C0 control bytes and lone surrogates across `extract`, `markdown`, and `json` (covering UTF-8, UTF-16BE/LE, ISO-2022-JP, CJK CID, and legacy encodings). Gate 3 reports raw un-clamped scores (no `sanitizeUtf8`, no score clamping, no `U+FFFD == U+FFFD` matching credit, no fake-bold/envelope waivers), flags `ufffd_regressions` when a clean reference oracle exists (ignoring C0-polluted oracle output), enforces word-boundary `word_f1` & line-shattering checks, and evaluates `markdown` (GFM table pipe balance, cross-mode character & order conservation) and `json` (`triage`/`needs_ocr` consistency and 100% `GroundedSpan` UTF-8 boundary invariants).
   - Divergent/single-oracle subset: require honest non-`U+FFFD` character recall (`>= 0.85`) against the reference union (rejecting `"a" * N` / `U+FFFD * N` garbage) and flag any >1% drop in non-whitespace characters.
   - Synthetic and golden fixtures (tables, multi-column layouts, Japanese vertical/CID, redaction): 100% exact match required.
4. **Gate 4 (edit and render round-trip, Slices 3 and 4):** Edited PDFs pass `qpdf --check` with exit 0; redacted tokens disappear completely (0 matches) from both `qpdf --qdf` raw streams and `pdftotext` while non-redacted text remains 100% intact; rendered pages meet per-page SSIM thresholds against `mutool draw -r 150`.

### Measurement protocol and Hillclimb stopping rules

- Build native engines with `-Doptimize=ReleaseFast`. Measure WASM binary size with `ReleaseSmall` and WASM speed with both `ReleaseSmall` and `ReleaseFast`.
- Separate single-thread comparisons (`threads=1` against `pdftotext` and `mutool`) from multi-thread scaling runs.
- Run at least 7 alternating pairs (`A, B, A, B...`) and report median plus min-max range. Capture a separate `perf stat` or `perf record` profile to name the limiter; treat runs without a named limiter as inconclusive.
- Log every experiment in gitignored `decision.tsv` with columns `id, hypothesis, worktree, before_ms, after_ms, delta_pct, range_ms, wasm_bytes, gate_status, limiter, verdict`.
- Accept one hypothesis per commit only when Gates 1 through 3 pass, median improvement exceeds run-to-run range on `manifest-fast.tsv`, and `manifest-full.tsv` has zero regressions (or speed stays neutral while deleting code).
- Stop Slice 1 Hillclimb when single-thread `manifest-fast.tsv` median throughput reaches >= 1.5x `mutool draw -F txt` and >= 2.5x `pdftotext` after at least 12 iterations, or when the largest profiled hotspot drops below 8% and five consecutive hypotheses fail to beat noise.

## Benchmark and compatibility PDF corpus

All benchmark PDFs stay outside git in gitignored `bench/corpus/`. [bench/corpus-sources.json](../bench/corpus-sources.json) defines every verified source, and [scripts/fetch-corpus.py](../scripts/fetch-corpus.py) downloads, verifies SHA-256 digests, probes metadata with strict per-file timeouts, and writes deterministic `manifest-fast.tsv` and `manifest-full.tsv` files (`sha256\trel_path\tbytes\tsource\tcategory\tpages`).

### Tiered corpus lineup

| Source | Tier | Provenance and path | Role and stressed PDF features | License / handling |
| --- | --- | --- | --- | --- |
| `py-pdf-benchmarks` | 0 | 14 arXiv PDFs, `GeoTopo.pdf`, and `source2e.pdf` (1,617 pages from `latex-base-dev.zip`) | Baseline throughput comparison against `PyMuPDF`, `pdftotext`, and `Tika`; 2-column papers and 1,600+ page RSS | BSD-3-Clause manifest; public PDFs fetched locally |
| `pdf20examples` | 0 | `pdf-association/pdf20examples` (`master`) | PDF 2.0 UTF-8 strings, offset-start headers, incremental 1.7-to-2.0 saves, output intents | Public PDF Association examples |
| `soumu-whitepaper` | 0 / 3 | MIC Information and Communications White Paper R07, R06, R05 (`00zentai.pdf`, 83.8 MB total) | Large 200+ page Japanese CIDFont, `ToUnicode`, multi-column layouts, dense statistical tables | Japan Government Standard Terms (CC BY 4.0 compatible) |
| `killerpdf-fuzz` | 0 | `SteveTheKiller/KillerPDF-Corpus` `v1.8.1` `fuzz` archive (verified SHA-256) | 80 intentionally malformed and fuzzed PDFs for zero-crash and safe-rejection gates | Local evaluation fetch only |
| `tabula-java` | 1 | `tabulapdf/tabula-java` (`src/test/resources/technology/tabula`) | Financial, budget, multi-column, and encrypted table extraction test files | MIT |
| `safedocs` | 1 | `pdf-association/safedocs` (`main`) | Compacted syntax, content stream dialects, Type 3 cycle traps | Apache-2.0 |
| `qpdf` | 1 | `qpdf/qpdf` (`qpdf/qtest/qpdf`, sparse checkout) | `/ObjStm`, hybrid XRef, R2-R6 encryption (including empty-password files), linearization, damaged XRef recovery | Apache-2.0 |
| `pdfjs-test` | 1 / 3 | `mozilla/pdf.js` (`test/pdfs`, sparse checkout) | Browser regression PDFs: vertical CJK text, AcroForm/XFA forms, JBIG2/CCITT/bilevel scans, transparency | Apache-2.0 |
| `cc-main-0000` | 2 / 3 | Digital Corpora `CC-MAIN-2021-31-PDF-UNTRUNCATED` `0000.zip` (1,000 PDFs, 1.27 GB) plus `cc-provenance-20230324-1k.csv` and `tika-20230714-1k.csv` | Wild web PDF compatibility, non-standard generators, mixed scans, and provenance/Tika language tagging | AWS Open Data / Common Crawl Terms (local fetch only) |
| `verapdf-corpus` | 1 | `veraPDF/veraPDF-corpus` (`staging`) | Atomic ISO 32000-1/2, PDF/A-1 to 4, and PDF/UA-1 to 2 compliance tests | CC BY 4.0 |
| `killerpdf-standards` | 1 | `SteveTheKiller/KillerPDF-Corpus` `v1.8.1` `standards` archive (verified SHA-256) | Aggregated standards compliance and parser edge cases | Local evaluation fetch only |
| OSS regression suites (16 sources) | 1 / 2 | `openpreserve-format-corpus`, `pdfium-tests`, `hayro-tests`, `pdfcpu-samples`, `pdfbox-tests`, `pymupdf-tests`, `pdfplumber-tests`, `poppler-tests`, `pypdf-resources`, `py-pdf-sample-files`, `pdfminer-samples`, `pdf-rs-tests`, `unstructured-docs`, `lopdf-assets`, `killerpdf-regression-09`, `killerpdf-regression-10` | Real-world parser bug regressions, horror/handbuilt PDFs, OSS-Fuzz cases, and cross-engine parity fixtures (11,000+ unique files) | Mixed OSS (CC0 / MIT / Apache-2.0 / BSD-3 / GPL-2 / AGPL-3 local fetch only) |
| `cc-main-0001`, `govdocs1-000` | 2 | Digital Corpora `CC-MAIN-2021-31-PDF-UNTRUNCATED` `0001.zip` (1,000 PDFs) and `GovDocs1` `000.zip` (102 PDFs) | Additional wild web PDFs and legacy US government documents | AWS Open Data / Public Domain (local fetch only) |
| Multilingual & non-Latin corpora (11 sources) | 1 / 3 | `docling-sources`, `arabic-pdf-corpus`, `japanese-fixtures`, `hebrew-lost-in-extraction`, `adobe-japan1`/`gb1`/`cns1`/`kr`, `official-multilingual-docs`/`large`, `cc-main-multilingual` (`http_zip_members` from `bench/cc-multilingual-members.json`, 727 PDFs across 23 non-Latin tags incl. 191 dirty/broken/legacy-producer cases) | Japanese vertical/CID, Simplified & Traditional Chinese, Korean/Hancom, Arabic/Persian/Urdu RTL, Hebrew RTL, Indic, Thai/SE Asian, Cyrillic, and Greek scripts | MIT / BSD-3 / Public UN & gov / Common Crawl (local fetch only) |
| `semantics-primary`, `semantics-primary-large`, `cc-semantics-primary` | 1 / 2 | 63 live-verified Semantics primary-source PDFs (B2B DPAs/SOC2s, FDA 510(k)s, multilingual semiconductor datasheets, SEC EDGAR, municipal minutes, central banks, NIST/ITU/UN/arXiv) plus 195 HTTP Range-fetched `CC-MAIN-2021-31-PDF-UNTRUNCATED` primary-source PDFs (`bench/cc-semantics-primary-members.json`: 38 regulatory/health, 38 public tenders/agendas/courts, 43 industrial datasheets/SDS/ISO, 38 corporate IR/central banks, 38 standards/energy/legal; 248 total in `semantics_primary` category) | Real primary-source filings, technical datasheets, legal/compliance docs, and macroeconomic reports across Semantics domains | Public primary sources / Common Crawl (SHA-256 verified, local fetch only) |

### Fast versus full tiers and safety

- `manifest-fast.tsv` (`--tier fast`): Tier 0 pinned files plus a deterministic stratified sample of 247 unique files (193.5 MiB, bounded to 220 to 260) covering all 11 required categories (`invoice_forms`, `two_column_papers`, `financial_tables`, `japanese_cjk_vertical`, `multilingual_non_latin`, `semantics_primary`, `objstm_hybrid_xref`, `empty_password_encrypted`, `large_200_plus_pages`, `scanned_outlined`, `malformed_fuzz`). Designed for fast inner-loop verification.
- `manifest-full.tsv` (`--tier full`): All 19,280 deduplicated files (7,404.2 MiB payload; ~15 GiB on disk including cached archives) across all 43 sources for Arena final selection and pre-merge compatibility checks.
- Security rule: Wild and fuzz PDFs may contain hostile structures. Run `pdfinfo`, `qpdf`, `mutool`, and `skive-bench` with strict per-file timeouts and without network access or elevated privileges.

Regenerate manifests and verify SHA-256 digests:

```sh
python3 scripts/fetch-corpus.py --tier fast
python3 scripts/fetch-corpus.py --tier full
```

## Vertical delivery slices and acceptance gates

### Roadmap

- **Slice 0 (frozen benchmark runner, corpus manifests, C-ABI foundation):** `libskive.a`, `SkiveEngineVTable` (`bench/abi.zig`), `skive-bench`, four-layer oracle baseline (`pdftotext`, `mutool`, `qpdf`), and verified `manifest-fast.tsv` plus `manifest-full.tsv`. Freeze `bench/` before starting Slice 1 Arena work.
- **Slice 1 (core container, filters, decryption, text extraction, CLI/C-ABI/WASM):** Implement pre-settled core foundations (`ByteSource`, `XRef` plus recovery, `/ObjStm` 24-slot / 8 MiB `ObjStmCache` LRU, R2-R6 empty-password decrypt, CJK/CMap/`ToUnicode` 5-step resolution), run Arena Fork 1 and Arena Fork 2, graft winning mechanisms, and run profile-driven Hillclimb.
- **Slice 2 (layout, tables, Markdown and Grounded JSON, `PageTriage`, C-ABI packaging):** Run Arena Fork 3 (XY-Cut++ versus visibility graph), implement five-class `PageTriage`, and ship `libskive.a` ready to link into the Rust `semantics` worker (the `semantics`-side FFI integration lands in the `semantics` repository as a follow-up).
- **Slice 3 (structural editing, optimization, true redaction):** Implement `EditOverlay`, merge/split, single-generation GC writer, and true redaction (`qpdf` replacement).
- **Slice 4 (2D page renderer):** Run Arena Fork 4 (64x64 tile SIMD versus 256 px band AET), implement glyph outlines, image codecs, transparency groups, and RGBA/PNG output (`MuPDF` replacement).

### Slice 0 acceptance checks

1. `nix develop -c zig build test wasm lib bench` succeeds with zero warnings and emits `zig-out/bin/skive`, `zig-out/lib/libskive.a`, `zig-out/bin/skive.wasm`, and `zig-out/bin/skive-bench`.
2. Re-running `python3 scripts/fetch-corpus.py --tier full` skips already-downloaded files, verifies SHA-256 digests, emits byte-for-byte identical `manifest-fast.tsv` (200 to 250 PDFs across all 9 required categories) and `manifest-full.tsv` (3,000+ PDFs), and passes `python3 -m unittest scripts/test_fetch_corpus.py`.
3. `skive-bench` records reference baselines (`mutool` and `pdftotext`) and proves oracle sensitivity via automated negative tests: a dummy engine dropping 1 character fails Gate 3, and a no-op engine fails `SkiveBenchStats` (`glyphs_extracted == 0`).

### Slice 1 acceptance checks

1. Zero panics, zero `ReleaseSafe` or WASM traps, zero leaks, and zero timeouts across every file in `manifest-full.tsv`.
2. `page_count` matches on >= 99.5% of PDFs opened by `qpdf` or `mutool` (including damaged XRef recovery, hybrid `/XRefStm`, `/ObjStm`, `/Predictor 12`, and R2-R6 empty-password encryption), and sampled `/FlateDecode` plus Predictor outputs match `qpdf` SHA-256 at 100.0%.
3. Consensus subset character-multiset F1 >= 99.5%, golden CJK and synthetic fixtures at 100%, and 100% UTF-8 SHA-256 parity across `threads=1`, `threads=16`, and `wasm32-freestanding`.
4. Single-thread `manifest-fast.tsv` median beats both `pdftotext` and `mutool draw -F txt` with a named `perf` limiter; multi-thread runs scale without lock contention; `zig-out/bin/skive.wasm` (`ReleaseSmall`) builds cleanly and is non-empty (raw and `gzip -9` sizes logged); and 100 consecutive extractions of a 200+ page PDF inside `BudgetAllocator(64 MiB)` stay <= 48 MiB with flat high-water memory.
