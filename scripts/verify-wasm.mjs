#!/usr/bin/env node
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const REPO_ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");
const CORPUS_ROOT = process.env.SKIVE_CORPUS_DIR
  ? path.resolve(process.env.SKIVE_CORPUS_DIR)
  : path.join(REPO_ROOT, "bench/corpus");
const DEFAULT_WASM_PATH = path.join(REPO_ROOT, "zig-out/bin/skive.wasm");
const PEAK_LIMIT_BYTES = 48 * 1024 * 1024;
const WASM_BUDGET_LIMIT_BYTES = 64 * 1024 * 1024;

export const SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY = 1 << 0;
export const SKIVE_EXTRACT_FLAG_NO_SPANS = 1 << 1;

function sha256(buf) {
  return crypto.createHash("sha256").update(buf).digest("hex");
}

async function loadSkiveWasm(wasmPath = DEFAULT_WASM_PATH) {
  const wasmBytes = fs.readFileSync(wasmPath);
  let activeFd = -1;
  let activeBuf = null;
  let activeLen = 0;
  let failAfterReads = -1;
  let readCount = 0;
  let instance = null;

  const imports = {
    env: {
      skive_host_read_at(offsetBig, destPtr, destLen) {
        readCount++;
        if (failAfterReads >= 0 && readCount > failAfterReads) return -1;
        const offset = Number(offsetBig);
        if (!Number.isSafeInteger(offset) || offset < 0) return -1;
        if (offset >= activeLen || destLen === 0) return 0;
        const toRead = Math.min(destLen >>> 0, activeLen - offset);
        const mem = new Uint8Array(instance.exports.memory.buffer, destPtr >>> 0, toRead);
        if (activeBuf !== null) {
          mem.set(activeBuf.subarray(offset, offset + toRead));
          return toRead;
        }
        if (activeFd < 0) return -1;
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
      return ex.skive_parse_header(ptr, pdfBuf.length);
    } finally {
      ex.skive_free(ptr, pdfBuf.length);
      assertZeroLeaks("parseHeader");
    }
  }

  function resolveMemFn(mode, useOpts) {
    if (mode === "utf8") return useOpts ? "skive_extract_utf8_opts" : "skive_extract_utf8";
    if (mode === "markdown") return useOpts ? "skive_extract_markdown_opts" : "skive_extract_markdown";
    if (mode === "json") return useOpts ? "skive_extract_json_opts" : "skive_extract_json";
    throw new Error(`unknown in-memory mode: ${mode}`);
  }

  function resolvePagedFn(mode, useOpts) {
    if (mode === "utf8") return useOpts ? "skive_extract_paged_utf8_opts" : "skive_extract_paged_utf8";
    if (mode === "markdown") return useOpts ? "skive_extract_paged_markdown_opts" : "skive_extract_paged_markdown";
    if (mode === "json") return useOpts ? "skive_extract_paged_json_opts" : "skive_extract_paged_json";
    throw new Error(`unknown paged mode: ${mode}`);
  }

  function extractInMemory(mode, pdfBuf, flags = undefined) {
    const useOpts = flags !== undefined;
    const fnName = resolveMemFn(mode, useOpts);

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
      const rc = useOpts
        ? ex[fnName](pdfPtr, pdfBuf.length, slotsPtr, slotsPtr + 4, flags >>> 0)
        : ex[fnName](pdfPtr, pdfBuf.length, slotsPtr, slotsPtr + 4);
      const view = new DataView(ex.memory.buffer);
      outPtr = view.getUint32(slotsPtr, true);
      outLen = view.getUint32(slotsPtr + 4, true);
      if (rc !== 0) {
        throw new Error(`${fnName} failed with rc=${rc}`);
      }
      if (outPtr === 0) {
        throw new Error(`${fnName} returned outPtr=0 on SKIVE_OK (len=${outLen})`);
      }
      return Buffer.from(new Uint8Array(ex.memory.buffer, outPtr, outLen));
    } finally {
      if (outPtr !== 0) {
        ex.skive_free(outPtr, outLen);
      }
      ex.skive_free(slotsPtr, 8);
      ex.skive_free(pdfPtr, pdfBuf.length);
      assertZeroLeaks(fnName);
    }
  }

  function extractPagedBuffer(mode, pdfBuf, flags = undefined, failAt = -1) {
    const useOpts = flags !== undefined;
    const fnName = resolvePagedFn(mode, useOpts);
    const slotsPtr = ex.skive_alloc(8) >>> 0;
    if (slotsPtr === 0) throw new Error("skive_alloc(8) failed");

    activeBuf = pdfBuf;
    activeLen = pdfBuf.length;
    failAfterReads = failAt;
    readCount = 0;
    let outPtr = 0;
    let outLen = 0;
    try {
      const rc = useOpts
        ? ex[fnName](BigInt(pdfBuf.length), slotsPtr, slotsPtr + 4, flags >>> 0)
        : ex[fnName](BigInt(pdfBuf.length), slotsPtr, slotsPtr + 4);
      const view = new DataView(ex.memory.buffer);
      outPtr = view.getUint32(slotsPtr, true);
      outLen = view.getUint32(slotsPtr + 4, true);
      if (rc !== 0) {
        throw new Error(`${fnName} failed with rc=${rc}`);
      }
      if (outPtr === 0) {
        throw new Error(`${fnName} returned outPtr=0 on SKIVE_OK (len=${outLen})`);
      }
      return Buffer.from(new Uint8Array(ex.memory.buffer, outPtr, outLen));
    } finally {
      activeBuf = null;
      activeLen = 0;
      failAfterReads = -1;
      readCount = 0;
      if (outPtr !== 0) {
        ex.skive_free(outPtr, outLen);
      }
      ex.skive_free(slotsPtr, 8);
      assertZeroLeaks(fnName);
    }
  }

  function extractPaged(mode, filePath, flags = undefined) {
    const useOpts = flags !== undefined;
    const fnName = resolvePagedFn(mode, useOpts);

    const st = fs.statSync(filePath);
    const fd = fs.openSync(filePath, "r");
    const slotsPtr = ex.skive_alloc(8) >>> 0;
    if (slotsPtr === 0) {
      fs.closeSync(fd);
      throw new Error("skive_alloc(8) failed");
    }

    activeFd = fd;
    activeLen = st.size;
    failAfterReads = -1;
    readCount = 0;
    let outPtr = 0;
    let outLen = 0;
    try {
      const rc = useOpts
        ? ex[fnName](BigInt(st.size), slotsPtr, slotsPtr + 4, flags >>> 0)
        : ex[fnName](BigInt(st.size), slotsPtr, slotsPtr + 4);
      const view = new DataView(ex.memory.buffer);
      outPtr = view.getUint32(slotsPtr, true);
      outLen = view.getUint32(slotsPtr + 4, true);
      if (rc !== 0) {
        throw new Error(`${fnName} failed with rc=${rc}`);
      }
      if (outPtr === 0) {
        throw new Error(`${fnName} returned outPtr=0 on SKIVE_OK (len=${outLen})`);
      }
      return Buffer.from(new Uint8Array(ex.memory.buffer, outPtr, outLen));
    } finally {
      activeFd = -1;
      activeLen = 0;
      fs.closeSync(fd);
      if (outPtr !== 0) {
        ex.skive_free(outPtr, outLen);
      }
      ex.skive_free(slotsPtr, 8);
      assertZeroLeaks(fnName);
    }
  }

  function querySizeInMemory(mode, pdfBuf) {
    const fnName = resolveMemFn(mode, false);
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
    const fnName = resolvePagedFn(mode, false);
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
    extractPagedBuffer,
    querySizeInMemory,
    querySizePaged,
    assertZeroLeaks,
    setPagedFault: (buf, failAt) => {
      activeBuf = buf;
      activeLen = buf ? buf.length : 0;
      failAfterReads = failAt;
      readCount = 0;
    },
    currentBytes: () => ex.skive_wasm_current_bytes() >>> 0,
    peakBytes: () => ex.skive_wasm_peak_bytes() >>> 0,
    memoryBytes: () => ex.memory.buffer.byteLength,
    resetPeak: () => ex.skive_budget_reset_peak(),
  };
}

async function runSelfTest(wasmPath = DEFAULT_WASM_PATH) {
  const rt = await loadSkiveWasm(wasmPath);
  const ex = rt.exports;

  for (const name of [
    "skive_extract_utf8_opts",
    "skive_extract_markdown_opts",
    "skive_extract_json_opts",
    "skive_extract_paged_utf8_opts",
    "skive_extract_paged_markdown_opts",
    "skive_extract_paged_json_opts",
  ]) {
    if (!(name in ex)) {
      throw new Error(`missing required WASM export: ${name}`);
    }
  }
  if ("skive_budget_current_bytes" in ex || "skive_budget_peak_bytes" in ex) {
    throw new Error("duplicate skive_budget_{current,peak}_bytes exports still present");
  }

  const offsetHdr = Buffer.from(" ".repeat(2048) + "%PDF-2.0\n1 0 obj << >> endobj\n");
  if (rt.parseHeader(offsetHdr) !== 20) {
    throw new Error(`expected offset >1KiB header version 20, got ${rt.parseHeader(offsetHdr)}`);
  }

  const blankPdf = Buffer.from(
    "%PDF-1.7\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" +
      "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n" +
      "3 0 obj << /Type /Page /Parent 2 0 R >> endobj\n" +
      "trailer << /Size 4 /Root 1 0 R >>\n%%EOF\n",
  );
  const zeroPagePdf = Buffer.from(
    "%PDF-1.7\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" +
      "2 0 obj << /Type /Pages /Kids [] /Count 0 /MediaBox [0 0 612 792] >> endobj\n" +
      "trailer << /Size 3 /Root 1 0 R >>\n%%EOF\n",
  );
  if (rt.extractInMemory("markdown", blankPdf).length !== 0) {
    throw new Error("expected 0-byte markdown on blankPdf");
  }
  if (rt.extractPagedBuffer("markdown", blankPdf).length !== 0) {
    throw new Error("expected 0-byte paged markdown on blankPdf");
  }
  if (rt.extractInMemory("utf8", zeroPagePdf).length !== 0) {
    throw new Error("expected 0-byte utf8 on zeroPagePdf");
  }

  const minimalPdf = Buffer.from(
    "%PDF-1.7\n" +
      "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" +
      "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj\n" +
      "3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n" +
      "4 0 obj << /Length 39 >>\nstream\nBT /F1 12 Tf 72 720 Td (Hello WASM) Tj ET\nendstream\nendobj\n" +
      "5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n" +
      "trailer << /Size 6 /Root 1 0 R >>\n%%EOF\n",
  );
  const flagsBoth = SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY | SKIVE_EXTRACT_FLAG_NO_SPANS;
  const jsonMem = rt.extractInMemory("json", minimalPdf, flagsBoth);
  const jsonPaged = rt.extractPagedBuffer("json", minimalPdf, flagsBoth);
  if (sha256(jsonMem) !== sha256(jsonPaged)) {
    throw new Error("WASM json_opts in-memory != paged_json_opts");
  }
  const parsed = JSON.parse(jsonMem.toString("utf8"));
  if ("spans" in parsed.pages[0] || parsed.pages[0].markdown !== "Hello WASM") {
    throw new Error(`unexpected json_opts payload: ${jsonMem.toString("utf8")}`);
  }

  const garbledPdf = Buffer.from(
    "%PDF-1.7\n" +
      "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" +
      "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj\n" +
      "3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n" +
      "4 0 obj << /Length 51 >>\nstream\nBT /F1 12 Tf 72 720 Td <01020102010201020102> Tj ET\nendstream\nendobj\n" +
      "5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Custom /ToUnicode 6 0 R >> endobj\n" +
      "6 0 obj << /Length 157 >>\nstream\n" +
      "/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n" +
      "1 begincodespacerange <00> <FF> endcodespacerange\n" +
      "2 beginbfchar <01> <E001> <02> <E002> endbfchar\n" +
      "endcmap\nendstream\nendobj\n" +
      "trailer << /Size 7 /Root 1 0 R >>\n%%EOF\n",
  );
  if (rt.extractInMemory("utf8", garbledPdf, SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY).length !== 0) {
    throw new Error("expected garbledPdf utf8_opts(BORN_DIGITAL_ONLY) to be 0 bytes");
  }
  if (rt.extractPagedBuffer("markdown", garbledPdf, SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY).length !== 0) {
    throw new Error("expected garbledPdf paged_markdown_opts(BORN_DIGITAL_ONLY) to be 0 bytes");
  }

  const p = ex.skive_alloc(minimalPdf.length) >>> 0;
  const s = ex.skive_alloc(8) >>> 0;
  new Uint8Array(ex.memory.buffer, p, minimalPdf.length).set(minimalPdf);
  if (ex.skive_extract_json_opts(p, minimalPdf.length, s, s + 4, 0x80000000) !== 1) {
    throw new Error("expected INVALID_ARG (1) for unknown WASM flag bits");
  }
  if (ex.skive_extract_utf8_opts(p, minimalPdf.length, s, s + 4, SKIVE_EXTRACT_FLAG_NO_SPANS) !== 1) {
    throw new Error("expected INVALID_ARG (1) for NO_SPANS on WASM utf8_opts");
  }
  if (ex.skive_extract_markdown_opts(p, minimalPdf.length, s, s + 4, SKIVE_EXTRACT_FLAG_NO_SPANS) !== 1) {
    throw new Error("expected INVALID_ARG (1) for NO_SPANS on WASM markdown_opts");
  }
  if (ex.skive_extract_paged_utf8_opts(BigInt(minimalPdf.length), s, s + 4, SKIVE_EXTRACT_FLAG_NO_SPANS) !== 1) {
    throw new Error("expected INVALID_ARG (1) for NO_SPANS on WASM paged_utf8_opts");
  }
  if (ex.skive_extract_paged_markdown_opts(BigInt(minimalPdf.length), s, s + 4, SKIVE_EXTRACT_FLAG_NO_SPANS) !== 1) {
    throw new Error("expected INVALID_ARG (1) for NO_SPANS on WASM paged_markdown_opts");
  }
  ex.skive_free(s, 8);
  ex.skive_free(p, minimalPdf.length);
  rt.assertZeroLeaks("unknown flags");

  for (let failAt = 0; failAt <= 5; failAt++) {
    const slots = ex.skive_alloc(8) >>> 0;
    rt.setPagedFault(minimalPdf, failAt);
    const rc = ex.skive_extract_paged_json_opts(BigInt(minimalPdf.length), slots, slots + 4, flagsBoth);
    const view = new DataView(ex.memory.buffer);
    const op = view.getUint32(slots, true);
    const ol = view.getUint32(slots + 4, true);
    if (rc === 0 && op !== 0) ex.skive_free(op, ol);
    rt.setPagedFault(null, -1);
    ex.skive_free(slots, 8);
    rt.assertZeroLeaks(`paged I/O fault failAt=${failAt}`);
  }

  {
    const pdfPtr = ex.skive_alloc(minimalPdf.length) >>> 0;
    const slots = ex.skive_alloc(8) >>> 0;
    new Uint8Array(ex.memory.buffer, pdfPtr, minimalPdf.length).set(minimalPdf);
    const baseUsed = rt.currentBytes();
    let sawOom = 0;
    for (let rem = 256; rem <= 256 * 1024; rem = Math.floor(rem * 1.4)) {
      const hogLen = WASM_BUDGET_LIMIT_BYTES - baseUsed - rem;
      const hog = ex.skive_alloc(hogLen) >>> 0;
      if (!hog) continue;
      const before = rt.currentBytes();
      for (const fn of ["skive_extract_utf8", "skive_extract_markdown", "skive_extract_json"]) {
        const rc = ex[fn](pdfPtr, minimalPdf.length, slots, slots + 4);
        const view = new DataView(ex.memory.buffer);
        const op = view.getUint32(slots, true);
        const ol = view.getUint32(slots + 4, true);
        if (rc === 0) {
          if (op !== 0) ex.skive_free(op, ol);
        } else {
          sawOom++;
        }
        if (rt.currentBytes() !== before) {
          throw new Error(`WASM OOM leak in ${fn} at rem=${rem}: ${rt.currentBytes()} !== ${before}`);
        }
      }
      ex.skive_free(hog, hogLen);
    }
    ex.skive_free(slots, 8);
    ex.skive_free(pdfPtr, minimalPdf.length);
    rt.assertZeroLeaks("synthetic OOM sweep");
    if (sawOom === 0) throw new Error("expected synthetic OOM sweep to trigger budget rejections");
  }

  console.log(
    `PASS WASM self-test (>1KiB header, non-zero 0B sentinel, *_opts flags, I/O fault & OOM zero-leak, cur_bytes=${rt.currentBytes()}, wasm_mem=${(rt.memoryBytes() / (1024 * 1024)).toFixed(2)} MiB)`,
  );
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
    const out = paged ? rt.extractPaged("utf8", filePath) : rt.extractInMemory("utf8", pdfBuf);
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
  await runSelfTest(wasmPath);

  const pr6531 = path.join(CORPUS_ROOT, "sources/pdfjs-test/test/pdfs/pr6531_2.pdf");
  const source2e = path.join(CORPUS_ROOT, "sources/py-pdf-benchmarks/source2e.pdf");
  const soumu = path.join(CORPUS_ROOT, "sources/soumu-whitepaper/soumu_r07_00zentai.pdf");

  {
    const rt = await loadSkiveWasm(wasmPath);
    const prBuf = fs.readFileSync(pr6531);
    for (const mode of ["utf8", "markdown", "json"]) {
      const memOut = rt.extractInMemory(mode, prBuf);
      const pagedOut = rt.extractPaged(mode, pr6531);
      if (memOut.length === 0) {
        throw new Error(`pr6531_2.pdf ${mode}: expected non-empty output`);
      }
      if (sha256(memOut) !== sha256(pagedOut)) {
        throw new Error(`pr6531_2.pdf ${mode}: memory != paged`);
      }
      if (mode === "markdown" && !memOut.toString("utf8").includes("Bluebeam should be encrypting this.")) {
        throw new Error(`pr6531_2.pdf markdown missing expected text: ${memOut.toString("utf8")}`);
      }
      if (rt.querySizeInMemory(mode, prBuf) !== memOut.length) {
        throw new Error(`pr6531_2.pdf ${mode} size-only mem mismatch`);
      }
      if (rt.querySizePaged(mode, pr6531) !== pagedOut.length) {
        throw new Error(`pr6531_2.pdf ${mode} size-only paged mismatch`);
      }
    }
    console.log("PASS pr6531_2.pdf: memory == paged SHA-256 parity + out_ptr=0 zero-leak across utf8/markdown/json");
  }

  {
    const rt = await loadSkiveWasm(wasmPath);
    const s2eBuf = fs.readFileSync(source2e);
    const mdMem = rt.extractInMemory("markdown", s2eBuf);
    const mdPaged = rt.extractPaged("markdown", source2e);
    if (mdMem.length === 0 || sha256(mdMem) !== sha256(mdPaged)) {
      throw new Error(`source2e.pdf markdown memory/paged mismatch`);
    }
    const jsNoSpans = rt.extractPaged("json", source2e, SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY | SKIVE_EXTRACT_FLAG_NO_SPANS);
    if (jsNoSpans.length === 0) {
      throw new Error("source2e.pdf paged json_opts returned 0 bytes");
    }
    const peakMiB = (rt.peakBytes() / (1024 * 1024)).toFixed(2);
    const memMiB = (rt.memoryBytes() / (1024 * 1024)).toFixed(2);
    console.log(
      `PASS source2e.pdf markdown & paged-json(no-spans): md_bytes=${mdMem.length} json_bytes=${jsNoSpans.length} peak_bytes=${peakMiB} MiB wasm_mem=${memMiB} MiB cur_bytes=${rt.currentBytes()}`,
    );
  }

  {
    const rt = await loadSkiveWasm(wasmPath);
    const mdPaged = rt.extractPaged("markdown", soumu);
    const jsNoSpans = rt.extractPaged("json", soumu, SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY | SKIVE_EXTRACT_FLAG_NO_SPANS);
    if (mdPaged.length === 0 || jsNoSpans.length === 0) {
      throw new Error("soumu_r07_00zentai.pdf paged extraction returned 0 bytes");
    }
    const peakMiB = (rt.peakBytes() / (1024 * 1024)).toFixed(2);
    const memMiB = (rt.memoryBytes() / (1024 * 1024)).toFixed(2);
    console.log(
      `PASS soumu_r07_00zentai.pdf paged-markdown & paged-json(no-spans): md_bytes=${mdPaged.length} json_bytes=${jsNoSpans.length} peak_bytes=${peakMiB} MiB wasm_mem=${memMiB} MiB cur_bytes=${rt.currentBytes()}`,
    );
  }
}

async function main() {
  const args = process.argv.slice(2);
  if (args.length === 0) {
    console.error(
      "usage: verify-wasm.mjs self-test | checks | stress [--runs N] | " +
        "<header|utf8|markdown|json|paged-utf8|paged-markdown|paged-json> <pdf> | " +
        "<utf8-opts|markdown-opts|json-opts|paged-utf8-opts|paged-markdown-opts|paged-json-opts> <pdf> <flags>",
    );
    process.exit(2);
  }

  const mode = args[0];
  if (mode === "self-test") {
    await runSelfTest(DEFAULT_WASM_PATH);
    return;
  }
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

    const source2e = path.join(CORPUS_ROOT, "sources/py-pdf-benchmarks/source2e.pdf");
    const soumu = path.join(CORPUS_ROOT, "sources/soumu-whitepaper/soumu_r07_00zentai.pdf");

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
    process.stdout.write(rt.extractInMemory(mode, pdfBuf));
  } else if (mode === "utf8-opts" || mode === "markdown-opts" || mode === "json-opts") {
    const subMode = mode.slice(0, -"-opts".length);
    const flags = Number.parseInt(args[2] ?? "0", 10);
    const pdfBuf = fs.readFileSync(filePath);
    process.stdout.write(rt.extractInMemory(subMode, pdfBuf, flags));
  } else if (mode === "paged-utf8" || mode === "paged-markdown" || mode === "paged-json") {
    const subMode = mode.slice("paged-".length);
    process.stdout.write(rt.extractPaged(subMode, filePath));
  } else if (mode === "paged-utf8-opts" || mode === "paged-markdown-opts" || mode === "paged-json-opts") {
    const subMode = mode.slice("paged-".length, -"-opts".length);
    const flags = Number.parseInt(args[2] ?? "0", 10);
    process.stdout.write(rt.extractPaged(subMode, filePath, flags));
  } else {
    console.error(`unknown mode: ${mode}`);
    process.exit(2);
  }
}

main().catch((err) => {
  console.error(err?.stack || String(err));
  process.exit(1);
});
