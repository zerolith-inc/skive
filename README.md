# skive

Pure Zig PDF engine built for native CLI, C-ABI libraries, and small WebAssembly modules.

## Goals

- Non-AGPL (MIT) single-codebase replacement for `PDFBox`, `MuPDF`, and `qpdf`.
- Fast text extraction, reading-order recovery, table extraction, structural editing, true redaction, and 2D page rendering.
- Zero C dependencies, zero shared mutable state across pages, and direct `wasm32-freestanding` output for Cloudflare Workers and browsers.

## Development

Enter the Nix shell to get the pinned Zig toolchain and PDF reference tools (`mupdf`, `poppler-utils`, `qpdf`, `hyperfine`).

```sh
nix develop
zig build test
zig build wasm
```

See [docs/architecture.md](docs/architecture.md) for the data layout, architectural bakeoff plan, and benchmarking workflow.
