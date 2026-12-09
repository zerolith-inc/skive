# skive

Pure Zig PDF engine (MIT) shipping native CLI, C-ABI, and `wasm32-freestanding` targets from one codebase.

## Commands

Run inside `nix develop`:

- `zig build test` — run unit and integration tests
- `zig build` — build native CLI (`zig-out/bin/skive`)
- `zig build wasm` — build `wasm32-freestanding` ReleaseSmall module (`zig-out/bin/skive.wasm`)

## Invariants

- Keep core modules pure Zig with zero C dependencies so cross-compilation and `wasm32-freestanding` always build cleanly.
- Keep input PDF bytes (`[]const u8`) immutable after load and share no mutable state across pages.
- Do not report or act on performance numbers without passing the oracle correctness gate (`pdftotext`, `mutool`, `qpdf`), alternating runs (`A, B, A, B`), reporting median and range, and naming the profiled limiter.
- Log hillclimb attempts in `decision.tsv` (gitignored), one hypothesis per commit for accepted changes.

See [docs/architecture.md](docs/architecture.md) for module layout and architectural forks.
