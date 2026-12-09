# Architecture and performance exploration plan

`skive` is a pure Zig PDF engine targeting native CLI binaries, C-ABI shared libraries, and small `wasm32-freestanding` modules from one codebase. Performance and binary size are core product properties, so major structural decisions are settled by parallel prototypes against a frozen benchmark and correctness oracle rather than guesswork.

## Core invariants

1. Input PDF bytes (`[]const u8`) stay immutable after load. Native callers pass a memory-mapped slice and WebAssembly callers pass a linear-memory slice.
2. Page processing shares no mutable state. Page extraction and page rendering take an immutable `Document`, an immutable shared `ResourceCache` (decoded fonts and CMaps), and a caller-owned page `ArenaAllocator`. Native builds fan out across threads without locks, and WebAssembly builds run the same code single-threaded.
3. Core modules have zero C dependencies. Compression, font parsing, vector rasterization, and cryptography live in pure Zig so cross-compilation and `wasm32-freestanding` remain first-class.
4. Correctness gates every benchmark. A faster run that drops glyphs, misreads an object stream, or skips work is rejected.

## Target budgets

- Core text extraction and structural edit `.wasm` size under 500 KB gzipped.
- Full engine with 2D renderer `.wasm` size under 1.5 MB gzipped.
- Peak RSS stays inside Cloudflare Workers memory limits (128 MB) on large multi-hundred-page documents.
- End-to-end text extraction faster than `pdftotext` and `mutool` on the reference corpus.

## Module layout

- `core`: XRef tables and streams, trailer chain, incremental updates, object streams (`/ObjStm`), lexer, object parser, stream filters, and decryption.
- `content`: content stream tokenizer, graphics state stack, font metrics, encoding tables, `CMap`, and `ToUnicode` decoding.
- `extract`: positioned glyph runs, word and line assembly, reading-order recovery, table detection, Markdown and JSON emitters, and `needs_ocr` classification.
- `edit`: sparse copy-on-write object overlay, merge and split, object stream packing, linearization, and true content-stream redaction.
- `render`: path flattening, clipping, transparency groups, glyph rasterization, image decoding, color conversion, and RGBA or PNG output.
- `targets`: thin wrappers for the native CLI (`src/main.zig`), C-ABI (`src/c_api.zig`), and WebAssembly exports (`src/wasm.zig`).

## Architectural forks to settle in parallel

Each fork below changes memory traffic, allocation count, or SIMD utilization by 2x or more. Before locking in the engine shape for a vertical slice, parallel agents implement 2 to 3 competing variants in isolated git worktrees and compare them on the frozen harness.

### Fork 1. Object storage and caching

- Variant A (lazy zero-copy + page arena): keep only a flat `XRefTable` and interned `NameId` table at open time. Parse objects on demand into a per-page `ArenaAllocator` and free the arena after each page. Cache decoded fonts and CMaps in an immutable table.
- Variant B (flat SoA pool): decode the object graph into `u32`-indexed structure-of-arrays slabs with 64-bit tagged values. Optimizes repeated traversal and structural edits at the cost of upfront memory and parse time.
- Variant C (hybrid zero-copy + copy-on-write overlay): use Variant A for read-only paths and attach a sparse `EditOverlay` (`ObjNum -> OwnedObject`) only when mutating or redacting.

### Fork 2. Content stream execution

- Variant A (single-pass pull parser): tokenize operators into a fixed stack (`[64]Operand`) and dispatch directly into a `comptime` sink (`TextSink`, `RenderSink`, `RedactSink`) with zero heap allocation per operator.
- Variant B (compact flat bytecode): compile a content stream once into a packed tag-and-operand buffer, then replay it for Form XObjects, tiled rendering, or redaction passes.

### Fork 3. Stream decompression

- Variant A: Zig `std.compress.flate`.
- Variant B: custom pure-Zig libdeflate-style Inflate using multi-bit lookup tables and wide word copies.

Flate decompression often dominates PDF text extraction runtime. Measuring Variant A against Variant B on real PDF streams tells us immediately whether decompression is the primary limiter.

### Fork 4. 2D page rasterizer

- Variant A (tile or sparse-strip SIMD rasterizer): bin geometry into L1-resident tiles or strips and composite spans with Zig `@Vector` SIMD. Scales across cores without lock contention.
- Variant B (analytic scanline active-edge table): sweep sorted edges per scanline with exact analytic coverage (`MuPDF` and `AGG` style) and `@Vector` span blending. Strong on dense thin text and complex CAD vector art.

## Parallel exploration and hillclimbing workflow

The exploration runs in three strict stages so parallel agents produce verified speedups rather than noisy micro-benchmarks.

### Stage 0. Build and freeze the harness

1. Assemble a fixed benchmark and differential-test corpus covering:
   - Single-page invoices and forms.
   - Multi-column financial filings with complex tables.
   - CJK (Japanese) PDFs with CIDFonts, vertical writing, and `ToUnicode` CMaps.
   - Large 200+ page documents for RSS and throughput scaling.
   - `/ObjStm` compressed cross-reference streams and incremental updates.
   - Vector-heavy diagrams and scanned image-only pages (`needs_ocr`).
2. Build one deterministic runner that checks correctness against `pdftotext`, `mutool`, and `qpdf`, then measures alternating runs (`A, B, A, B`), reporting median, min-max range, peak RSS, `.wasm` size, error count, and work count.
3. Freeze the harness before starting agent comparisons.

### Stage 1. Coarse architecture arena

1. Pick one vertical slice and spawn 2 to 3 parallel agents in separate git worktrees, one per architectural variant.
2. Run every variant through the frozen oracle and benchmark harness, and capture a CPU profile (`perf`) to identify each variant's limiter.
3. Pick one winning base by throughput, peak RSS, `.wasm` size, and code simplicity. Graft the best isolated mechanisms from losing variants by hand.

### Stage 2. Profile-driven micro hillclimb

1. Inspect the winning base's profile to identify the actual limiter (for example, Inflate inner loop, content lexer whitespace skipping, CMap binary search, or glyph compositing).
2. Fan out independent single-hypothesis experiments to parallel agents in separate worktrees.
3. Record every run in `decision.tsv` (gitignored) with hypothesis, before, after, delta, oracle result, and verdict (`kept` or `reverted`).
4. Keep a change only if it passes all oracle checks and moves the metric past run-to-run noise. One accepted hypothesis equals one commit.

## Vertical delivery slices

1. Slice 1 (Core + Text): frozen bench and oracle harness, PDF container (`XRef`, `/ObjStm`, Flate), content stream text extraction, CLI, C-ABI, and `wasm32-freestanding` exports.
2. Slice 2 (Layout): reading-order reconstruction, table extraction, structured Markdown and JSON output, and `needs_ocr` detection.
3. Slice 3 (Edit and Redact): `EditOverlay`, merge, split, stream optimization, and true redaction (`qpdf` replacement).
4. Slice 4 (Render): 2D rasterizer arena bakeoff, font and image decoding, transparency, and RGBA or PNG page rendering (`MuPDF` replacement).
