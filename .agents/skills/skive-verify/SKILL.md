---
name: skive-verify
description: Use to run end-to-end runtime verification across Skive's pure-Zig PDF engine, native CLI, C-ABI static library (libskive.a), wasm32-freestanding module (skive.wasm), memory budgets, or Lean 4 formal invariants. During tight inner-loop edits to a single Zig module, a narrow `nix develop -c zig build test` suffices.
---

# skive-verify

Run the self-cleaning verification harness from the repo root (or any worktree):

```bash
bash .agents/skills/skive-verify/scripts/verify.sh --fast    # default: corpus-free e2e
bash .agents/skills/skive-verify/scripts/verify.sh --formal  # Lean 4.19.0 + diff-prop
bash .agents/skills/skive-verify/scripts/verify.sh --full    # fast + corpus targets + formal
```

The script auto-wraps Zig invocations in `nix develop -c` when `zig` is not on `PATH` and removes all `/tmp` scratch files via `trap` while printing durable evidence (sizes, SHA-256 digests, exit-code assertions) to stdout.

## Modes

- `--fast` (default, corpus-free): runs `scripts/test_fetch_corpus.py`, `zig build test --summary all`, builds `ReleaseFast` CLI / `libskive.a` / `skive-bench` and `ReleaseSmall` `skive.wasm`, verifies non-empty `skive.wasm` and logs its raw/gzipped sizes, runs `skive-bench self-check --runs 7`, compiles & runs `scripts/verify-c-abi.c self-test`, runs `scripts/verify-wasm.mjs self-test`, and runs a synthetic multi-target smoke check (CLI `mmap` vs stdin `-` vs C-ABI vs WASM) plus `--mem-budget 65536` stdin exit `5`.
- `--formal`: ensures `zig-out/bin/skive` is built, then runs `bash scripts/verify-formal.sh` (rejects `sorry`/`axiom`, checks Lean 4.19.0 proofs with `-DwarningAsError=true`, runs `scripts/diff-prop-test.py` against `qpdf`/`mutool`/`pdftotext`).
- `--full`: checks `bench/corpus` (or `$SKIVE_CORPUS_DIR`), then runs `--fast`, `bash scripts/verify-targets.sh` (cross-target corpus SHA-256 determinism + 100-run WASM flat-memory stress), and `bash scripts/verify-formal.sh`.

## Hard Invariants (Check Emitted Evidence)

- `zig-out/bin/skive.wasm` builds cleanly and is non-empty (raw and `gzip -9` sizes logged; no fixed 250 KB cap).
- UTF-8, Markdown, and JSON SHA-256 digests match identically across CLI (`mmap`, stdin `-`, `threads=N`), C-ABI (`libskive.a`), and WASM (`skive.wasm`).
- CLI returns classified exit codes (`1` corrupt, `2` usage, `4` encrypted, `5` memory budget, `7` I/O) with zero `/nix/store` stack-trace leaks on stderr.
- Lean 4.19.0 formal specs pass with zero `sorry`/`axiom` tokens and zero warnings.

## Prerequisites / Fallback

- If `--full` fails on missing corpus files, fetch them with `python3 scripts/fetch-corpus.py --tier fast` (or `--tier full` for the full 3,000+ PDF set), or point `SKIVE_CORPUS_DIR` at an existing corpus directory.
