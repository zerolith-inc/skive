# skive

Pure Zig PDF engine (MIT) built for a native CLI, a static C-ABI library (`libskive.a`), and small `wasm32-freestanding` modules for Cloudflare Workers and browsers.

## Goals

- Replace `PDFBox`, `MuPDF`, and `qpdf` with one zero-C-dependency Zig codebase.
- Extract text, reading order, tables, `GroundedSpan` locators, and five-class `PageTriage` (`needs_ocr`) deterministically across native threads and WebAssembly.
- Support structural editing, true content-stream redaction, and 256 px banded 2D page rendering inside Cloudflare Workers 128 MB isolate limits.

## Build and test

Enter the Nix shell to load pinned Zig 0.16.0 and reference PDF tools (`mupdf`, `poppler-utils`, `qpdf`, `hyperfine`):

```sh
nix develop
zig build test
zig build
zig build lib
zig build wasm
zig build bench
```

## Fetch the benchmark corpus

Benchmark PDFs are gitignored under `bench/corpus/` and managed via `bench/corpus-sources.json`:

```sh
python3 -m unittest scripts/test_fetch_corpus.py
python3 scripts/fetch-corpus.py --tier fast
python3 scripts/fetch-corpus.py --tier full
```

`--tier fast` builds `bench/corpus/manifest-fast.tsv` (209 stratified files, 157.0 MiB, covering all 9 required categories). `--tier full` adds large wild and specification suites (6,416 unique files, 2,187.2 MiB payload) and writes both `manifest-fast.tsv` and `manifest-full.tsv`.

See [docs/architecture.md](docs/architecture.md) for the full architecture, memory budgets, parallel Arena forks, deterministic oracle, and slice roadmap.
