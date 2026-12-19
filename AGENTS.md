# skive

Pure Zig PDF engine (MIT) producing a native CLI, a static C-ABI library (`libskive.a`), and a `wasm32-freestanding` module from one codebase.

## Commands

Run Zig commands inside `nix develop` (pinned to Zig 0.16.0):

- `nix develop -c zig build test` runs unit and integration tests.
- `nix develop -c zig build` builds the native CLI (`zig-out/bin/skive`, stripped in `Release*` modes).
- `nix develop -c zig build lib` builds the C-ABI static library (`zig-out/lib/libskive.a`).
- `nix develop -c zig build wasm` builds the `wasm32-freestanding` `ReleaseSmall` (`simd128`) module (`zig-out/bin/skive.wasm`).
- `nix develop -c zig build bench` builds the frozen in-process benchmark runner (`zig-out/bin/skive-bench`).
- `python3 -m unittest scripts/test_fetch_corpus.py` tests the corpus fetcher and manifest generator.
- `python3 scripts/fetch-corpus.py --tier fast` fetches Tier 0 plus stratified fast-loop PDFs into `bench/corpus/manifest-fast.tsv`.
- `python3 scripts/fetch-corpus.py --tier full` fetches the full compatibility corpus (3,000+ PDFs) and writes both `manifest-fast.tsv` and `manifest-full.tsv`.
- See `.agents/skills/skive-verify/SKILL.md` for self-cleaning end-to-end verification (`--fast`, `--formal`, `--full`).

## Invariants

- Keep core modules (`src/core`, `src/crypto`, `src/filter`, `src/font`, `src/content`, `src/extract`, `src/edit`, `src/render`) pure Zig with zero C dependencies, zero OS or filesystem calls, and zero `std.Io` instance dependencies. Keep platform adapters in `src/main.zig`, `src/c_api.zig`, and `src/wasm.zig`.
- Keep input PDFs immutable through `ByteSource` (native read-only `mmap` slice with budgeted stream fallback for `-` `stdin` / pipes, or WASM/HTTP `read_at` with 2 MiB `BlockCache`).
- Keep page execution lock-free via three phases: resource discovery, parallel immutable `ResourceTable` decode, and worker-owned `PageScratch` (including a bounded 24-slot / 8 MiB `ObjStmCache` LRU) reset between pages.
- Cap WASM allocations with a 64 MiB `BudgetAllocator`, reset the request-scoped `ArenaAllocator` after every request, and render in 256 px horizontal bands to stay inside Cloudflare Workers 128 MB isolate limits.
- Emit deterministic outputs (`threads=1`, `threads=N`, and `wasm32` must match UTF-8 SHA-256) with `GroundedSpan` locators and five-class `PageTriage` for `semantics`.
- Never edit frozen `bench/abi.zig` or `bench/` oracle rules during Arena or Hillclimb worktree runs.
- Zero-reward-hacking oracle: never sanitize candidate UTF-8, never clamp scores (`@max(cp_f1, ...)` / `@max(trigram_f1, ...)`), never reward `U+FFFD == U+FFFD` hits, never emit NUL/C0 control bytes or lone surrogates (across UTF-8, UTF-16BE/LE, ISO-2022-JP, CJK CID, and legacy encodings), and enforce all-mode (`extract` + `markdown` + `json` + `GroundedSpan` UTF-8 boundary) evaluation in `skive-bench`.
- Never report or accept performance numbers unless Gates 1 through 3 pass, `SkiveBenchStats` proves real work ran, alternating runs (`A, B, A, B...`, minimum 7 pairs) beat run-to-run noise, and a `perf` profile names the limiter.
- Record every Arena and Hillclimb trial in gitignored `decision.tsv`. Keep one accepted hypothesis per commit.
- Never commit PDFs into git. All corpus files live in gitignored `bench/corpus/` and are fetched from `bench/corpus-sources.json`.

See [docs/architecture.md](docs/architecture.md) for data structures, memory budgets, the four Arena forks, the four-layer oracle, and the Slice 0 through 4 plan.
