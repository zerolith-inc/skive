#!/usr/bin/env node
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const REPO_ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const DEFAULT_WASM_PATH = path.join(REPO_ROOT, "zig-out/bin/skive.wasm");
const PEAK_LIMIT_BYTES = 48 * 1024 * 1024;

function sha256(buf) {
  return crypto.createHash("sha256").update(buf).digest("hex");
}

async function loadSkiveWasm(wasmPath = DEFAULT_WASM_PATH) {
  const wasmBytes = fs.readFileSync(wasmPath);
  let activeFd = -1;
  let activeLen = 0;
  let instance = null;

  const imports = {
    env: {
      skive_host_read_at(offsetBig, destPtr, destLen) {
        if (activeFd < 0) return -1;
        const offset = Number(offsetBig);
        if (!Number.isSafeInteger(offset) || offset < 0) return -1;
        if (offset >= activeLen || destLen === 0) return 0;
        const toRead = Math.min(destLen >>> 0, activeLen - offset);
        const mem = new Uint8Array(instance.exports.memory.buffer, destPtr >>> 0, toRead);
        try {
          return fs.readSync(activeFd, mem, 0, toRead, offset);
        } catch {
          return -1;
        }
      },
    },
  };

  const result = await WebAssembly.instantiate(wasmBytes, imports);
  instance = result.instance;
  const ex = instance.exports;

  function assertZeroLeaks(context) {
    const cur = ex.skive_wasm_current_bytes() >>> 0;
    if (cur !== 0) {
      throw new Error(`${context}: skive_wasm_current_bytes=${cur} (expected 0)`);
    }
  }

  function parseHeader(pdfBuf) {
    const ptr = ex.skive_alloc(pdfBuf.length) >>> 0;
    if (ptr === 0) throw new Error("skive_alloc failed for header");
    try {
      new Uint8Array(ex.memory.buffer, ptr, pdfBuf.length).set(pdfBuf);
      const ver = ex.skive_parse_header(ptr, pdfBuf.length);
      return ver;
    } finally {
      ex.skive_free(ptr, pdfBuf.length);
      assertZeroLeaks("parseHeader");
    }
  }

  function extractInMemory(mode, pdfBuf) {
    const fnName =
      mode === "utf8"
        ? "skive_extract_utf8"
        : mode === "markdown"
          ? "skive_extract_markdown"
          : mode === "json"
            ? "skive_extract_json"
            : null;
    if (!fnName) throw new Error(`unknown in-memory mode: ${mode}`);

    const pdfPtr = ex.skive_alloc(pdfBuf.length) >>> 0;
    if (pdfPtr === 0) throw new Error(`skive_alloc(${pdfBuf.length}) failed`);
    const slotsPtr = ex.skive_alloc(8) >>> 0;
    if (slotsPtr === 0) {
      ex.skive_free(pdfPtr, pdfBuf.length);
      throw new Error("skive_alloc(8) failed");
    }

    let outPtr = 0;
    let outLen = 0;
    try {
      new Uint8Array(ex.memory.buffer, pdfPtr, pdfBuf.length).set(pdfBuf);
      const rc = ex[fnName](pdfPtr, pdfBuf.length, slotsPtr, slotsPtr + 4);
      const view = new DataView(ex.memory.buffer);
      outPtr = view.getUint32(slotsPtr, true);
      outLen = view.getUint32(slotsPtr + 4, true);
      if (rc !== 0) {
        throw new Error(`${fnName} failed with rc=${rc}`);
      }
      const copied = Buffer.from(new Uint8Array(ex.memory.buffer, outPtr, outLen));
      return copied;
    } finally {
      if (outPtr !== 0 && outLen !== 0) {
        ex.skive_free(outPtr, outLen);
      }
      ex.skive_free(slotsPtr, 8);
      ex.skive_free(pdfPtr, pdfBuf.length);
      assertZeroLeaks(fnName);
    }
  }

  function extractPaged(mode, filePath) {
    const fnName =
      mode === "utf8"
        ? "skive_extract_paged_utf8"
        : mode === "markdown"
          ? "skive_extract_paged_markdown"
          : mode === "json"
            ? "skive_extract_paged_json"
            : null;
    if (!fnName) throw new Error(`unknown paged mode: ${mode}`);

    const st = fs.statSync(filePath);
    const fd = fs.openSync(filePath, "r");
    const slotsPtr = ex.skive_alloc(8) >>> 0;
    if (slotsPtr === 0) {
      fs.closeSync(fd);
      throw new Error("skive_alloc(8) failed");
    }

    activeFd = fd;
    activeLen = st.size;
    let outPtr = 0;
    let outLen = 0;
    try {
      const rc = ex[fnName](BigInt(st.size), slotsPtr, slotsPtr + 4);
      const view = new DataView(ex.memory.buffer);
      outPtr = view.getUint32(slotsPtr, true);
      outLen = view.getUint32(slotsPtr + 4, true);
      if (rc !== 0) {
        throw new Error(`${fnName} failed with rc=${rc}`);
      }
      const copied = Buffer.from(new Uint8Array(ex.memory.buffer, outPtr, outLen));
      return copied;
    } finally {
      activeFd = -1;
      activeLen = 0;
      fs.closeSync(fd);
      if (outPtr !== 0 && outLen !== 0) {
        ex.skive_free(outPtr, outLen);
      }
      ex.skive_free(slotsPtr, 8);
      assertZeroLeaks(fnName);
    }
  }

  function querySizeInMemory(mode, pdfBuf) {
    const fnName =
      mode === "utf8"
        ? "skive_extract_utf8"
        : mode === "markdown"
          ? "skive_extract_markdown"
          : mode === "json"
            ? "skive_extract_json"
            : null;
    if (!fnName) throw new Error(`unknown in-memory mode: ${mode}`);

    const pdfPtr = ex.skive_alloc(pdfBuf.length) >>> 0;
    if (pdfPtr === 0) throw new Error(`skive_alloc(${pdfBuf.length}) failed`);
    const lenPtr = ex.skive_alloc(4) >>> 0;
    if (lenPtr === 0) {
      ex.skive_free(pdfPtr, pdfBuf.length);
      throw new Error("skive_alloc(4) failed");
    }

    try {
      new Uint8Array(ex.memory.buffer, pdfPtr, pdfBuf.length).set(pdfBuf);
      const rc = ex[fnName](pdfPtr, pdfBuf.length, 0, lenPtr);
      const outLen = new DataView(ex.memory.buffer).getUint32(lenPtr, true);
      if (rc !== 0) {
        throw new Error(`${fnName} size-only failed with rc=${rc}`);
      }
      return outLen;
    } finally {
      ex.skive_free(lenPtr, 4);
      ex.skive_free(pdfPtr, pdfBuf.length);
      assertZeroLeaks(`${fnName} (out_ptr=0)`);
    }
  }

  function querySizePaged(mode, filePath) {
    const fnName =
      mode === "utf8"
        ? "skive_extract_paged_utf8"
        : mode === "markdown"
          ? "skive_extract_paged_markdown"
          : mode === "json"
            ? "skive_extract_paged_json"
            : null;
    if (!fnName) throw new Error(`unknown paged mode: ${mode}`);

    const st = fs.statSync(filePath);
    const fd = fs.openSync(filePath, "r");
    const lenPtr = ex.skive_alloc(4) >>> 0;
    if (lenPtr === 0) {
      fs.closeSync(fd);
      throw new Error("skive_alloc(4) failed");
    }

    activeFd = fd;
    activeLen = st.size;
    try {
      const rc = ex[fnName](BigInt(st.size), 0, lenPtr);
      const outLen = new DataView(ex.memory.buffer).getUint32(lenPtr, true);
      if (rc !== 0) {
        throw new Error(`${fnName} size-only failed with rc=${rc}`);
      }
      return outLen;
    } finally {
      activeFd = -1;
      activeLen = 0;
      fs.closeSync(fd);
      ex.skive_free(lenPtr, 4);
      assertZeroLeaks(`${fnName} (out_ptr=0)`);
    }
  }

  return {
    exports: ex,
    parseHeader,
    extractInMemory,
    extractPaged,
    querySizeInMemory,
    querySizePaged,
    currentBytes: () => ex.skive_wasm_current_bytes() >>> 0,
    peakBytes: () => ex.skive_wasm_peak_bytes() >>> 0,
    memoryBytes: () => ex.memory.buffer.byteLength,
    resetPeak: () => ex.skive_budget_reset_peak(),
  };
}

async function runStressLoop({ label, wasmPath, filePath, paged, iterations }) {
  const rt = await loadSkiveWasm(wasmPath);
  const pdfBuf = paged ? null : fs.readFileSync(filePath);

  let expectedHash = null;
  let memRun1 = 0;
  let memRun2 = 0;
  let memRun100 = 0;
  let peakRun1 = 0;
  let peakRun2 = 0;
  let peakRun100 = 0;
  let outBytes = 0;

  const t0 = performance.now();
  for (let i = 1; i <= iterations; i++) {
    const out = paged
      ? rt.extractPaged("utf8", filePath)
      : rt.extractInMemory("utf8", pdfBuf);
    const h = sha256(out);
    if (i === 1) {
      expectedHash = h;
      outBytes = out.length;
    } else if (h !== expectedHash) {
      throw new Error(`${label} run #${i}: SHA-256 drift (${h} !== ${expectedHash})`);
    }

    const cur = rt.currentBytes();
    const peak = rt.peakBytes();
    const mem = rt.memoryBytes();
    if (cur !== 0) {
      throw new Error(`${label} run #${i}: current_bytes=${cur} !== 0`);
    }
    if (peak > PEAK_LIMIT_BYTES) {
      throw new Error(`${label} run #${i}: peak_bytes=${peak} > ${PEAK_LIMIT_BYTES}`);
    }
    if (mem > PEAK_LIMIT_BYTES) {
      throw new Error(`${label} run #${i}: memory.byteLength=${mem} > ${PEAK_LIMIT_BYTES}`);
    }
    if (i === 1) {
      memRun1 = mem;
      peakRun1 = peak;
    } else if (i === 2) {
      memRun2 = mem;
      peakRun2 = peak;
    } else if (i === iterations) {
      memRun100 = mem;
      peakRun100 = peak;
    }
  }
  const elapsedMs = performance.now() - t0;

  if (memRun100 !== memRun2) {
    throw new Error(
      `${label}: linear memory grew between run #2 (${memRun2}) and run #${iterations} (${memRun100})`,
    );
  }

  console.log(
    `PASS ${label} (${iterations}x ${paged ? "paged" : "in-memory"}): ` +
      `sha256=${expectedHash.slice(0, 16)}.. out_bytes=${outBytes} ` +
      `peak_bytes=${(peakRun100 / (1024 * 1024)).toFixed(2)} MiB (run1=${(peakRun1 / (1024 * 1024)).toFixed(2)}, run2=${(peakRun2 / (1024 * 1024)).toFixed(2)}) ` +
      `wasm_mem=${(memRun100 / (1024 * 1024)).toFixed(2)} MiB (run1=${(memRun1 / (1024 * 1024)).toFixed(2)}, run2=${(memRun2 / (1024 * 1024)).toFixed(2)}, run${iterations}=${(memRun100 / (1024 * 1024)).toFixed(2)}) ` +
      `cur_bytes=${rt.currentBytes()} elapsed=${(elapsedMs / 1000).toFixed(2)}s`,
  );
}

async function runRegressionChecks(wasmPath = DEFAULT_WASM_PATH) {
  const pr6531 = path.join(REPO_ROOT, "bench/corpus/sources/pdfjs-test/test/pdfs/pr6531_2.pdf");
  const source2e = path.join(REPO_ROOT, "bench/corpus/sources/py-pdf-benchmarks/source2e.pdf");
  const soumu = path.join(REPO_ROOT, "bench/corpus/sources/soumu-whitepaper/soumu_r07_00zentai.pdf");

  // 1. Duplicate alias exports must be removed.
  {
    const rt = await loadSkiveWasm(wasmPath);
    if ("skive_budget_current_bytes" in rt.exports || "skive_budget_peak_bytes" in rt.exports) {
      throw new Error("duplicate skive_budget_{current,peak}_bytes exports still present");
    }

    // 2. pr6531_2.pdf memory == paged SHA-256 parity across utf8, markdown, json + out_ptr == 0 zero-leak.
    const prBuf = fs.readFileSync(pr6531);
    for (const mode of ["utf8", "markdown", "json"]) {
      const memOut = rt.extractInMemory(mode, prBuf);
      const pagedOut = rt.extractPaged(mode, pr6531);
      if (memOut.length === 0) {
        throw new Error(`pr6531_2.pdf ${mode}: expected non-empty output`);
      }
      const hMem = sha256(memOut);
      const hPaged = sha256(pagedOut);
      if (hMem !== hPaged) {
        throw new Error(
          `pr6531_2.pdf ${mode}: memory (${memOut.length}B, ${hMem}) != paged (${pagedOut.length}B, ${hPaged})`,
        );
      }
      if (mode === "markdown" && !memOut.toString("utf8").includes("Bluebeam should be encrypting this.")) {
        throw new Error(`pr6531_2.pdf markdown missing expected text: ${memOut.toString("utf8")}`);
      }

      const memQueryLen = rt.querySizeInMemory(mode, prBuf);
      if (memQueryLen !== memOut.length) {
        throw new Error(`pr6531_2.pdf ${mode} size-only mem: ${memQueryLen} !== ${memOut.length}`);
      }
      const pagedQueryLen = rt.querySizePaged(mode, pr6531);
      if (pagedQueryLen !== pagedOut.length) {
        throw new Error(`pr6531_2.pdf ${mode} size-only paged: ${pagedQueryLen} !== ${pagedOut.length}`);
      }
    }
    console.log("PASS pr6531_2.pdf: memory == paged SHA-256 parity + out_ptr=0 zero-leak across utf8/markdown/json");
  }

  // 3. Large PDF markdown & paged-markdown checks (source2e.pdf + soumu_r07_00zentai.pdf).
  {
    const rt = await loadSkiveWasm(wasmPath);
    const s2eBuf = fs.readFileSync(source2e);
    const mdMem = rt.extractInMemory("markdown", s2eBuf);
    const mdPaged = rt.extractPaged("markdown", source2e);
    if (mdMem.length === 0 || sha256(mdMem) !== sha256(mdPaged)) {
      throw new Error(`source2e.pdf markdown memory/paged mismatch (${mdMem.length} vs ${mdPaged.length})`);
    }
    const peakMiB = (rt.peakBytes() / (1024 * 1024)).toFixed(2);
    const memMiB = (rt.memoryBytes() / (1024 * 1024)).toFixed(2);
    console.log(
      `PASS source2e.pdf markdown & paged-markdown: out_bytes=${mdMem.length} sha256=${sha256(mdMem).slice(0, 16)}.. peak_bytes=${peakMiB} MiB wasm_mem=${memMiB} MiB cur_bytes=${rt.currentBytes()}`,
    );
  }

  {
    const rt = await loadSkiveWasm(wasmPath);
    const mdPaged = rt.extractPaged("markdown", soumu);
    if (mdPaged.length === 0) {
      throw new Error("soumu_r07_00zentai.pdf paged-markdown returned 0 bytes");
    }
    const peakMiB = (rt.peakBytes() / (1024 * 1024)).toFixed(2);
    const memMiB = (rt.memoryBytes() / (1024 * 1024)).toFixed(2);
    console.log(
      `PASS soumu_r07_00zentai.pdf paged-markdown: out_bytes=${mdPaged.length} sha256=${sha256(mdPaged).slice(0, 16)}.. peak_bytes=${peakMiB} MiB wasm_mem=${memMiB} MiB cur_bytes=${rt.currentBytes()}`,
    );
  }
}

async function main() {
  const args = process.argv.slice(2);
  if (args.length === 0) {
    console.error(
      "usage: verify-wasm.mjs <header|utf8|markdown|json|paged-utf8|paged-markdown|paged-json> <pdf> | checks | stress [--runs N]",
    );
    process.exit(2);
  }

  const mode = args[0];
  if (mode === "checks") {
    await runRegressionChecks(DEFAULT_WASM_PATH);
    return;
  }
  if (mode === "stress") {
    let iterations = 100;
    for (let i = 1; i < args.length; i++) {
      if (args[i] === "--runs" && i + 1 < args.length) {
        iterations = Number.parseInt(args[++i], 10);
      }
    }

    const source2e = path.join(REPO_ROOT, "bench/corpus/sources/py-pdf-benchmarks/source2e.pdf");
    const soumu = path.join(REPO_ROOT, "bench/corpus/sources/soumu-whitepaper/soumu_r07_00zentai.pdf");

    await runStressLoop({
      label: "source2e.pdf (1617p, 6.6 MiB)",
      wasmPath: DEFAULT_WASM_PATH,
      filePath: source2e,
      paged: false,
      iterations,
    });
    await runStressLoop({
      label: "soumu_r07_00zentai.pdf (256p, 39.2 MiB)",
      wasmPath: DEFAULT_WASM_PATH,
      filePath: soumu,
      paged: true,
      iterations,
    });
    return;
  }

  const filePath = args[1];
  if (!filePath) {
    console.error("missing <pdf> path");
    process.exit(2);
  }

  const rt = await loadSkiveWasm(DEFAULT_WASM_PATH);
  if (mode === "header") {
    const pdfBuf = fs.readFileSync(filePath);
    const ver = rt.parseHeader(pdfBuf);
    if (ver < 0) {
      console.error(`skive_parse_header failed: ${ver}`);
      process.exit(1);
    }
    process.stdout.write(`PDF ${Math.floor(ver / 10)}.${ver % 10}\n`);
  } else if (mode === "utf8" || mode === "markdown" || mode === "json") {
    const pdfBuf = fs.readFileSync(filePath);
    const out = rt.extractInMemory(mode, pdfBuf);
    process.stdout.write(out);
  } else if (mode === "paged-utf8" || mode === "paged-markdown" || mode === "paged-json") {
    const subMode = mode.slice("paged-".length);
    const out = rt.extractPaged(subMode, filePath);
    process.stdout.write(out);
  } else {
    console.error(`unknown mode: ${mode}`);
    process.exit(2);
  }
}

main().catch((err) => {
  console.error(err?.stack || String(err));
  process.exit(1);
});
