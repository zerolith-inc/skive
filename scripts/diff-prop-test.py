#!/usr/bin/env python3
r"""
Structured PDF Differential & Formal-Vector Property Tester for skive.

1. Consumes deterministic JSON test vectors emitted by Lean 4 specifications in `formal/`:
   - `Rotation.json`: `/Rotate` (0, 90, 180, 270, negative & >=360 multiples) + shifted `CropBox`
   - `Intervals.json`: >12 nested `bfrange` overrides, `<FFFE>`/`<FFFF>` noncharacters, 1..4B codespaces
   - `CryptoParams.json`: ISO 32000-1/2 Table 20 key-length & revision matrix (`V=1..5`, `R=2..6`)
   - `GroundedSpan.json`: GFM table-cell `\` and `|` escaping + multi-page `--born-digital-only` spans
2. Synthesizes `N` seeded combinator PDFs mixing:
   - `header_offset` prefix bytes (`0`, `128`, `1500`)
   - Standard ASCII `xref` vs 30-object `/ObjStm` XRef-stream containers (exercising 24-slot LRU eviction)
   - Direct vs indirect `/Length`, `/Filter`, `/DecodeParms`, and indirect `/Columns` with PNG `/Predictor 12`
   - Empty-password encryption via `qpdf --encrypt "" "owner" 40/128/256`
   - `/Rotate` (`0`, `90`, `180`, `270`), inherited `/CropBox` clipping off-page decoys,
     Form XObjects inheriting parent `/Font`, and 24-char fake-bold CJK headings.
3. Validates every generated PDF with `qpdf --check`, executes `skive` (`extract`, `markdown`, `json`
   across `--threads 1` and `--threads 4`), asserts SHA-256 thread determinism, 100% `GroundedSpan`
   UTF-8 byte-slice & codepoint-boundary validity, decoy clipping, and token parity against
   `mutool draw -F txt` / `pdftotext`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

STANDARD_PADDING = bytes([
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41,
    0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80,
    0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
])

CJK_HEADING_24 = "第壱章情報通信白書令和八年度総合統計分析調査報告"
assert len(CJK_HEADING_24) == 24


@dataclass
class CheckFailure:
    suite: str
    case_id: str
    reason: str


# =============================================================================
# PDF Container, Predictor & RC4 Standard Security Handler Synthesizers
# =============================================================================


def make_stream_obj(data: bytes, extra_dict: str = "") -> bytes:
    extra = f" {extra_dict.strip()}" if extra_dict.strip() else ""
    return f"<< /Length {len(data)}{extra} >>\nstream\n".encode("ascii") + data + b"\nendstream"


def assemble_standard_xref_pdf(
    objs: Dict[int, bytes],
    root_num: int = 1,
    trailer_extra: bytes = b"",
    prefix: bytes = b"",
) -> bytes:
    max_num = max(objs.keys())
    body = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets: Dict[int, int] = {}
    for num in sorted(objs.keys()):
        offsets[num] = len(body)
        body += f"{num} 0 obj\n".encode("ascii") + objs[num] + b"\nendobj\n"
    xref_off = len(body)
    body += f"xref\n0 {max_num + 1}\n0000000000 65535 f \n".encode("ascii")
    for num in range(1, max_num + 1):
        if num in offsets:
            body += f"{offsets[num]:010d} 00000 n \n".encode("ascii")
        else:
            body += b"0000000000 65535 f \n"
    extra = (b" " + trailer_extra.strip()) if trailer_extra.strip() else b""
    body += (
        f"trailer\n<< /Size {max_num + 1} /Root {root_num} 0 R".encode("ascii")
        + extra
        + f" >>\nstartxref\n{xref_off}\n%%EOF\n".encode("ascii")
    )
    return prefix + bytes(body)


def assemble_xref_stream_pdf(
    in_file_objs: Dict[int, bytes],
    compressed_objs: List[Tuple[int, int, bytes]],
    root_num: int = 1,
    prefix: bytes = b"",
) -> bytes:
    """
    Assemble a PDF 1.7 container with `/Type /ObjStm` streams and a `/Type /XRef` stream.
    `compressed_objs` is a list of `(objstm_num, comp_obj_num, comp_body_bytes)`.
    Groups compressed objects by `objstm_num` so callers can create 30 distinct `/ObjStm`
    streams to force 24-slot `ObjStmCache` eviction.
    """
    all_in_file = dict(in_file_objs)
    by_stm: Dict[int, List[Tuple[int, bytes]]] = {}
    for stm_num, comp_num, comp_body in compressed_objs:
        by_stm.setdefault(stm_num, []).append((comp_num, comp_body))

    comp_index: Dict[int, Tuple[int, int]] = {}
    for stm_num, members in sorted(by_stm.items()):
        header_parts: List[bytes] = []
        body_parts: List[bytes] = []
        cur_off = 0
        for idx, (comp_num, comp_body) in enumerate(members):
            header_parts.append(f"{comp_num} {cur_off} ".encode("ascii"))
            body_parts.append(comp_body)
            cur_off += len(comp_body) + 1
            comp_index[comp_num] = (stm_num, idx)
        header_bytes = b"".join(header_parts)
        payload = header_bytes + b"\n".join(body_parts)
        comp_payload = zlib.compress(payload)
        all_in_file[stm_num] = (
            f"<< /Type /ObjStm /N {len(members)} /First {len(header_bytes)} "
            f"/Filter /FlateDecode /Length {len(comp_payload)} >>\nstream\n"
        ).encode("ascii") + comp_payload + b"\nendstream"

    max_existing = max(list(all_in_file.keys()) + list(comp_index.keys()))
    xref_stm_num = max_existing + 1
    size = xref_stm_num + 1

    body = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets: Dict[int, int] = {}
    for num in sorted(all_in_file.keys()):
        offsets[num] = len(body)
        body += f"{num} 0 obj\n".encode("ascii") + all_in_file[num] + b"\nendobj\n"

    xref_off = len(body)
    offsets[xref_stm_num] = xref_off

    raw_xref = bytearray()
    for num in range(size):
        if num == 0:
            raw_xref += struct.pack(">BIH", 0, 0, 65535)
        elif num in offsets:
            raw_xref += struct.pack(">BIH", 1, offsets[num], 0)
        elif num in comp_index:
            stm_num, idx_in_stm = comp_index[num]
            raw_xref += struct.pack(">BIH", 2, stm_num, idx_in_stm)
        else:
            raw_xref += struct.pack(">BIH", 0, 0, 65535)

    comp_xref = zlib.compress(bytes(raw_xref))
    body += (
        f"{xref_stm_num} 0 obj\n"
        f"<< /Type /XRef /Size {size} /Root {root_num} 0 R /W [1 4 2] "
        f"/Filter /FlateDecode /Length {len(comp_xref)} >>\nstream\n"
    ).encode("ascii") + comp_xref + f"\nendstream\nendobj\nstartxref\n{xref_off}\n%%EOF\n".encode("ascii")
    return prefix + bytes(body)


def encode_png_predictor12(raw: bytes, columns: int) -> bytes:
    rem = len(raw) % columns
    if rem != 0:
        raw = raw + (b" " * (columns - rem))
    out = bytearray()
    prev = bytes(columns)
    for row_off in range(0, len(raw), columns):
        row = raw[row_off : row_off + columns]
        row_idx = row_off // columns
        ftype = 1 if (row_idx % 2 == 0) else 2  # Alternate PNG Sub (1) and PNG Up (2)
        out.append(ftype)
        if ftype == 1:
            for j in range(columns):
                left = row[j - 1] if j > 0 else 0
                out.append((row[j] - left) & 0xFF)
        else:
            for j in range(columns):
                out.append((row[j] - prev[j]) & 0xFF)
        prev = row
    return zlib.compress(bytes(out))


def rc4_crypt(key: bytes, data: bytes) -> bytes:
    s = list(range(256))
    j = 0
    klen = len(key)
    for i in range(256):
        j = (j + s[i] + key[i % klen]) & 0xFF
        s[i], s[j] = s[j], s[i]
    i = 0
    j = 0
    out = bytearray(len(data))
    for idx, b in enumerate(data):
        i = (i + 1) & 0xFF
        j = (j + s[i]) & 0xFF
        s[i], s[j] = s[j], s[i]
        out[idx] = b ^ s[(s[i] + s[j]) & 0xFF]
    return bytes(out)


def pad_pdf_password(pw: bytes) -> bytes:
    return (pw + STANDARD_PADDING)[:32]


def derive_rc4_encrypt_dict_and_key(
    v: int,
    r: int,
    key_bits: int,
    file_id: bytes,
    p_val: int = -4,
) -> Tuple[bytes, bytes, bytes]:
    key_bytes = key_bits // 8
    owner_digest = hashlib.md5(pad_pdf_password(b"owner")).digest()
    if r >= 3:
        for _ in range(50):
            owner_digest = hashlib.md5(owner_digest).digest()
    owner_rc4_key = owner_digest[:key_bytes]
    o_acc = pad_pdf_password(b"")
    if r == 2:
        o_val = rc4_crypt(owner_rc4_key, o_acc)
    else:
        for i in range(20):
            o_acc = rc4_crypt(bytes(b ^ i for b in owner_rc4_key), o_acc)
        o_val = o_acc

    m = hashlib.md5()
    m.update(pad_pdf_password(b""))
    m.update(o_val)
    m.update(struct.pack("<i", p_val))
    m.update(file_id)
    digest = m.digest()
    if r >= 3:
        for _ in range(50):
            digest = hashlib.md5(digest[:key_bytes]).digest()
    file_key = digest[:key_bytes]

    if r == 2:
        u_val = rc4_crypt(file_key, STANDARD_PADDING)
    else:
        u_acc = hashlib.md5(STANDARD_PADDING + file_id).digest()
        for i in range(20):
            u_acc = rc4_crypt(bytes(b ^ i for b in file_key), u_acc)
        u_val = u_acc + (b"\x00" * 16)

    return file_key, o_val, u_val


def encrypt_rc4_object(file_key: bytes, obj_num: int, gen_num: int, plaintext: bytes) -> bytes:
    obj_salt = struct.pack("<I", obj_num)[:3] + struct.pack("<H", gen_num)[:2]
    digest = hashlib.md5(file_key + obj_salt).digest()
    subkey_len = min(len(file_key) + 5, 16)
    return rc4_crypt(digest[:subkey_len], plaintext)


# =============================================================================
# Subprocess Runners & Universal `skive` Invariant Checkers
# =============================================================================


def run_cmd(args: Sequence[str], timeout: float = 15.0) -> subprocess.CompletedProcess:
    return subprocess.run(list(args), capture_output=True, timeout=timeout)


def check_qpdf_valid(pdf_path: Path, allow_warnings: bool = False) -> Optional[str]:
    res = run_cmd(["qpdf", "--check", str(pdf_path)])
    if res.returncode == 0:
        return None
    if allow_warnings and res.returncode == 3:
        return None
    msg = (res.stdout + res.stderr).decode("utf-8", errors="replace").strip()
    return f"qpdf --check failed (exit {res.returncode}): {msg}"


def extract_mutool_text(pdf_path: Path) -> str:
    res = run_cmd(["mutool", "draw", "-F", "txt", str(pdf_path)])
    if res.returncode != 0:
        raise RuntimeError(f"mutool failed ({res.returncode}): {res.stderr.decode('utf-8', 'replace')}")
    return res.stdout.decode("utf-8", errors="replace")


def extract_pdftotext(pdf_path: Path, cropbox: bool = True, layout: bool = False) -> str:
    cmd = ["pdftotext"]
    if cropbox:
        cmd.append("-cropbox")
    if layout:
        cmd.append("-layout")
    cmd.extend([str(pdf_path), "-"])
    res = run_cmd(cmd)
    if res.returncode != 0:
        raise RuntimeError(f"pdftotext failed ({res.returncode}): {res.stderr.decode('utf-8', 'replace')}")
    return res.stdout.decode("utf-8", errors="replace")


def count_unescaped_pipes(line: str) -> int:
    bs_run = 0
    pipes = 0
    for ch in line:
        if ch == "\\":
            bs_run += 1
        elif ch == "|":
            if bs_run % 2 == 0:
                pipes += 1
            bs_run = 0
        else:
            bs_run = 0
    return pipes


def split_gfm_row_cells(line: str) -> List[str]:
    """Split a GFM table row `| c1 | c2 |` on unescaped `|` (even preceding backslashes)."""
    cells: List[str] = []
    cur: List[str] = []
    bs_run = 0
    for ch in line.strip():
        if ch == "\\":
            bs_run += 1
            cur.append(ch)
        elif ch == "|" and (bs_run % 2 == 0):
            cells.append("".join(cur))
            cur = []
            bs_run = 0
        else:
            bs_run = 0
            cur.append(ch)
    cells.append("".join(cur))
    # Leading and trailing `|` yield empty outer elements
    if len(cells) >= 2 and cells[0] == "" and cells[-1] == "":
        return [c.strip() for c in cells[1:-1]]
    return [c.strip() for c in cells]


@dataclass
class SkiveOutputs:
    extract_bytes: bytes
    markdown_bytes: bytes
    json_bytes: bytes
    json_doc: dict


def run_and_validate_skive_core(
    skive_bin: str,
    pdf_path: Path,
    extra_flags: Sequence[str] = (),
    vis_bounds: Optional[Tuple[float, float]] = None,
) -> Tuple[Optional[SkiveOutputs], Optional[str]]:
    """
    Runs `skive` (`extract`, `markdown`, `json`) at `--threads 1` and `--threads 4`,
    asserting exit 0, UTF-8 validity, SHA-256 thread parity, and 100% `GroundedSpan`
    byte-offset & character-boundary invariants.
    """
    results_t1: Dict[str, bytes] = {}
    for subcmd in ("extract", "markdown", "json"):
        r1 = run_cmd([skive_bin, subcmd, "--threads", "1", *extra_flags, str(pdf_path)])
        if r1.returncode != 0:
            err = r1.stderr.decode("utf-8", errors="replace").strip()
            return None, f"skive {subcmd} --threads 1 exited {r1.returncode} ({err})"
        r4 = run_cmd([skive_bin, subcmd, "--threads", "4", *extra_flags, str(pdf_path)])
        if r4.returncode != 0:
            err = r4.stderr.decode("utf-8", errors="replace").strip()
            return None, f"skive {subcmd} --threads 4 exited {r4.returncode} ({err})"
        h1 = hashlib.sha256(r1.stdout).hexdigest()
        h4 = hashlib.sha256(r4.stdout).hexdigest()
        if h1 != h4:
            return None, f"skive {subcmd} thread non-determinism: sha256(t1)={h1[:12]} != sha256(t4)={h4[:12]}"
        try:
            r1.stdout.decode("utf-8")
        except UnicodeDecodeError as exc:
            return None, f"skive {subcmd} emitted invalid UTF-8: {exc}"
        results_t1[subcmd] = r1.stdout

    try:
        jdoc = json.loads(results_t1["json"].decode("utf-8"))
    except json.JSONDecodeError as exc:
        return None, f"skive json emitted invalid JSON: {exc}"

    doc_md = results_t1["markdown"]
    pages = jdoc.get("pages")
    if not isinstance(pages, list):
        return None, "skive json missing 'pages' array"

    # Reconstruct multi-page "\n\n" markdown from per-page JSON and compare byte-for-byte
    non_empty_page_mds = [pg["markdown"].encode("utf-8") for pg in pages if pg.get("markdown")]
    reconstructed_doc_md = b"\n\n".join(non_empty_page_mds)
    if reconstructed_doc_md != doc_md:
        return (
            None,
            f"multi-page markdown mismatch: len(skive markdown)={len(doc_md)} vs len(joined json pages)={len(reconstructed_doc_md)}",
        )

    # Validate every GroundedSpan across all pages
    for pg in pages:
        p_idx = pg["index"]
        page_md = pg["markdown"].encode("utf-8")
        spans = pg.get("spans", [])
        if "--born-digital-only" in extra_flags and pg["triage"] in (
            "garbled_encoding",
            "image_only_scan",
            "vector_outlined_text",
        ):
            if len(page_md) != 0 or len(spans) != 0:
                return None, f"page {p_idx} ({pg['triage']}) not excluded by --born-digital-only"

        for s_i, sp in enumerate(spans):
            if sp["page"] != p_idx:
                return None, f"span {s_i} page={sp['page']} != page.index={p_idx}"
            off = sp["utf8_offset"]
            doc_off = sp["doc_utf8_offset"]
            length = sp["utf8_len"]
            if length <= 0:
                return None, f"page {p_idx} span {s_i} has non-positive utf8_len={length}"
            if off < 0 or off + length > len(page_md):
                return None, f"page {p_idx} span {s_i} out of page_md bounds ({off}+{length} > {len(page_md)})"
            if doc_off < 0 or doc_off + length > len(doc_md):
                return None, f"page {p_idx} span {s_i} out of doc_md bounds ({doc_off}+{length} > {len(doc_md)})"

            # UTF-8 character boundary check (start and end must not land on 0b10xxxxxx continuation bytes)
            if (page_md[off] & 0xC0) == 0x80:
                return None, f"page {p_idx} span {s_i} starts mid-codepoint at byte {off}"
            if off + length < len(page_md) and (page_md[off + length] & 0xC0) == 0x80:
                return None, f"page {p_idx} span {s_i} ends mid-codepoint at byte {off + length}"

            p_slice = page_md[off : off + length]
            d_slice = doc_md[doc_off : doc_off + length]
            if p_slice != d_slice:
                return (
                    None,
                    f"page {p_idx} span {s_i} doc_utf8_offset slice {d_slice!r} != page slice {p_slice!r}",
                )
            try:
                decoded_span = p_slice.decode("utf-8")
            except UnicodeDecodeError as exc:
                return None, f"page {p_idx} span {s_i} slice invalid UTF-8: {exc}"
            if not decoded_span.strip():
                return None, f"page {p_idx} span {s_i} slices whitespace-only bytes"

            bbox = sp["bbox_pt"]
            if len(bbox) != 4 or bbox[0] > bbox[2] + 1e-3 or bbox[1] > bbox[3] + 1e-3:
                return None, f"page {p_idx} span {s_i} inverted bbox_pt={bbox}"
            if bbox[0] < -0.5 or bbox[1] < -0.5:
                return None, f"page {p_idx} span {s_i} negative normalized bbox_pt={bbox}"
            if vis_bounds is not None:
                vw, vh = vis_bounds
                if bbox[2] > vw + 1.0 or bbox[3] > vh + 1.0:
                    return (
                        None,
                        f"page {p_idx} span {s_i} bbox_pt={bbox} exceeds rotated visible box [{vw}, {vh}]",
                    )

    return (
        SkiveOutputs(
            extract_bytes=results_t1["extract"],
            markdown_bytes=doc_md,
            json_bytes=results_t1["json"],
            json_doc=jdoc,
        ),
        None,
    )


# =============================================================================
# Suite 1: Formal Lean 4 Test-Vector Oracles
# =============================================================================


def run_lean_rotation_suite(skive_bin: str, vectors_dir: Path, workdir: Path) -> Tuple[int, List[CheckFailure]]:
    cases = json.loads((vectors_dir / "Rotation.json").read_text(encoding="utf-8"))
    failures: List[CheckFailure] = []
    ran = 0

    for case in cases:
        ran += 1
        cid = case["id"]
        mb = case["mediaBox"]
        cb = case["cropBox"]
        deg = case["rotateDeg"]
        vis_w = float(case["visWidth"])
        vis_h = float(case["visHeight"])

        cmds: List[str] = []
        dec = case["decoyOutsideCrop"]
        da, db, dc, dd, dtx, dty = dec["tm"]
        cmds.append(f"BT /F1 12 Tf {da} {db} {dc} {dd} {dtx} {dty} Tm ({dec['token']}) Tj ET")
        for tok in case["tokens"]:
            a, b, c, d, tx, ty = tok["tm"]
            cmds.append(f"BT /F1 12 Tf {a} {b} {c} {d} {tx} {ty} Tm ({tok['token']}) Tj ET")
        cs = "\n".join(cmds).encode("ascii")

        pdf_bytes = assemble_standard_xref_pdf({
            1: b"<< /Type /Catalog /Pages 2 0 R >>",
            2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            3: (
                f"<< /Type /Page /Parent 2 0 R /MediaBox [{mb[0]} {mb[1]} {mb[2]} {mb[3]}] "
                f"/CropBox [{cb[0]} {cb[1]} {cb[2]} {cb[3]}] /Rotate {deg} "
                f"/Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>"
            ).encode("ascii"),
            4: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
            5: make_stream_obj(cs),
        })
        pdf_path = workdir / f"lean_rot_{cid}.pdf"
        pdf_path.write_bytes(pdf_bytes)

        qerr = check_qpdf_valid(pdf_path)
        if qerr:
            failures.append(CheckFailure("Lean/Rotation", cid, qerr))
            continue

        out, serr = run_and_validate_skive_core(skive_bin, pdf_path, vis_bounds=(vis_w, vis_h))
        if serr or out is None:
            failures.append(CheckFailure("Lean/Rotation", cid, serr or "unknown failure"))
            continue

        ext_txt = out.extract_bytes.decode("utf-8")
        md_txt = out.markdown_bytes.decode("utf-8")
        decoy_tok = dec["token"]
        if decoy_tok in ext_txt or decoy_tok in md_txt:
            failures.append(CheckFailure("Lean/Rotation", cid, f"off-CropBox decoy {decoy_tok!r} leaked"))
            continue

        expected_order: List[str] = case["expectedOrder"]
        for tok in expected_order:
            if tok not in ext_txt:
                failures.append(
                    CheckFailure(
                        "Lean/Rotation",
                        cid,
                        f"token {tok!r} broken or missing in skive extract (got {ext_txt.split()!r})",
                    )
                )
                break
        else:
            positions = [md_txt.find(tok) for tok in expected_order]
            if any(p < 0 for p in positions) or positions != sorted(positions):
                failures.append(
                    CheckFailure(
                        "Lean/Rotation",
                        cid,
                        f"rotated reading-order mismatch in markdown: expected {expected_order}, got {md_txt.split()}",
                    )
                )

    return ran, failures


def run_lean_intervals_suite(skive_bin: str, vectors_dir: Path, workdir: Path) -> Tuple[int, List[CheckFailure]]:
    spec = json.loads((vectors_dir / "Intervals.json").read_text(encoding="utf-8"))
    failures: List[CheckFailure] = []
    ran = 0

    # 1. 15 nested bfrange overrides inside [0x0001, 0x00FF]
    ran += 1
    ivs = spec["nested15BfRange"]["intervals"]
    queries = spec["nested15BfRange"]["queries"]
    bfr_body = "\n".join(f"<{iv['lo']:04X}> <{iv['hi']:04X}> <{iv['base']:04X}>" for iv in ivs)
    cmap_15 = (
        "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
        "/CMapName /LeanNested15 def\n/CMapType 2 def\n"
        "1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n"
        f"{len(ivs)} beginbfrange\n{bfr_body}\nendbfrange\n"
        "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
    ).encode("ascii")
    hex_codes = "".join(f"{q['code']:04X}" for q in queries)
    expected_15 = "".join(chr(q["expectedCp"]) for q in queries)

    p15 = workdir / "lean_intervals_nested15.pdf"
    p15.write_bytes(
        assemble_standard_xref_pdf({
            1: b"<< /Type /Catalog /Pages 2 0 R >>",
            2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 8 0 R >>",
            4: b"<< /Type /Font /Subtype /Type0 /BaseFont /LeanCID /Encoding /Identity-H /DescendantFonts [5 0 R] /ToUnicode 7 0 R >>",
            5: b"<< /Type /Font /Subtype /CIDFontType2 /BaseFont /LeanCID /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 600 /FontDescriptor 6 0 R >>",
            6: b"<< /Type /FontDescriptor /FontName /LeanCID /Flags 4 /FontBBox [0 -200 1000 800] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>",
            7: make_stream_obj(cmap_15),
            8: make_stream_obj(f"BT /F1 12 Tf 1 0 0 1 60 700 Tm <{hex_codes}> Tj ET".encode("ascii")),
        })
    )
    qerr = check_qpdf_valid(p15)
    if qerr:
        failures.append(CheckFailure("Lean/Intervals", "nested15_bfrange", qerr))
    else:
        mt_txt = extract_mutool_text(p15).strip()
        pt_txt = extract_pdftotext(p15).strip()
        assert mt_txt == expected_15 and pt_txt == expected_15, "reference tools disagreed with Lean nested15"
        out, serr = run_and_validate_skive_core(skive_bin, p15)
        if serr or out is None:
            failures.append(CheckFailure("Lean/Intervals", "nested15_bfrange", serr or "unknown"))
        else:
            got = out.extract_bytes.decode("utf-8").strip()
            if got != expected_15:
                failures.append(
                    CheckFailure(
                        "Lean/Intervals",
                        "nested15_bfrange",
                        f"expected {expected_15!r} (matching Lean/mutool/pdftotext), got {got!r}",
                    )
                )

    # 2. Lean `noncharacterChecks` vector validation (<FFFE>/<FFFF>/surrogates vs valid scalars)
    ran += 1
    nc_checks = spec["noncharacterChecks"]
    bf_nc_lines: List[str] = []
    nc_hex_stream: List[str] = []
    expected_valid_cps: List[int] = []
    forbidden_bmp_nonchars: List[int] = []
    slot_idx = 0
    for item in nc_checks:
        cp = int(item["cp"])
        is_valid = bool(item["valid"])
        if cp > 0x10FFFF:
            assert not is_valid, f"Lean marked out-of-range cp {cp:#x} valid"
            continue
        src_code = 0x21 + slot_idx
        slot_idx += 1
        nc_hex_stream.append(f"{src_code:02X}")
        if cp <= 0xFFFF:
            bf_nc_lines.append(f"<{src_code:02X}> <{cp:04X}>")
        else:
            u = cp - 0x10000
            hi = 0xD800 | (u >> 10)
            lo = 0xDC00 | (u & 0x3FF)
            bf_nc_lines.append(f"<{src_code:02X}> <{hi:04X}{lo:04X}>")
        if is_valid:
            expected_valid_cps.append(cp)
        elif not (0xD800 <= cp <= 0xDFFF):
            forbidden_bmp_nonchars.append(cp)

    cmap_nonchar = (
        "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
        "/CMapName /LeanNonChar def\n/CMapType 2 def\n"
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n"
        f"{len(bf_nc_lines)} beginbfchar\n" + "\n".join(bf_nc_lines) + "\nendbfchar\n"
        "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
    ).encode("ascii")
    p_nc = workdir / "lean_intervals_nonchar.pdf"
    p_nc.write_bytes(
        assemble_standard_xref_pdf({
            1: b"<< /Type /Catalog /Pages 2 0 R >>",
            2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 6 0 R >>",
            4: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 33 /LastChar 90 /Widths [" + (b"600 " * 58) + b"] /ToUnicode 5 0 R >>",
            5: make_stream_obj(cmap_nonchar),
            6: make_stream_obj(f"BT /F1 12 Tf 1 0 0 1 60 700 Tm <{''.join(nc_hex_stream)}> Tj ET".encode("ascii")),
        })
    )
    qerr = check_qpdf_valid(p_nc)
    if qerr:
        failures.append(CheckFailure("Lean/Intervals", "nonchar_checks", qerr))
    else:
        out, serr = run_and_validate_skive_core(skive_bin, p_nc)
        if serr or out is None:
            failures.append(CheckFailure("Lean/Intervals", "nonchar_checks", serr or "unknown"))
        else:
            got = out.extract_bytes.decode("utf-8")
            bad_found = [hex(cp) for cp in forbidden_bmp_nonchars if chr(cp) in got and cp in (0xFFFE, 0xFFFF)]
            missing_valid = [hex(cp) for cp in expected_valid_cps if chr(cp) not in got]
            if bad_found:
                failures.append(
                    CheckFailure(
                        "Lean/Intervals",
                        "nonchar_checks",
                        f"unfiltered Unicode noncharacter {bad_found} emitted in output: {got.strip()!r}",
                    )
                )
            elif missing_valid:
                failures.append(
                    CheckFailure("Lean/Intervals", "nonchar_checks", f"missing valid mapped scalars {missing_valid}: {got!r}")
                )

    # 3. Multi-byte variable-length 1..4B codespacerange slicing
    ran += 1
    cs_test = spec["codespaceStreamTest"]
    in_bytes: List[int] = cs_test["inputBytes"]
    exp_tokens = cs_test["expectedTokens"]
    cid_lines: List[str] = []
    bf_lines: List[str] = []
    expected_chars: List[str] = []
    for idx, tok in enumerate(exp_tokens):
        blen = tok["byteLen"]
        code = tok["code"]
        dst_cp = ord("K") + idx
        cid_lines.append(f"<{code:0{blen * 2}X}> {idx + 1}")
        bf_lines.append(f"<{code:0{blen * 2}X}> <{dst_cp:04X}>")
        expected_chars.append(chr(dst_cp))
    expected_cs_str = "".join(expected_chars)

    enc_cmap_multi = (
        "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> def\n"
        "/CMapName /LeanMultiEnc-H def\n/CMapType 1 def\n/WMode 0 def\n"
        "4 begincodespacerange\n"
        "<00> <7F>\n<8140> <9FFC>\n<A00000> <AFFFFF>\n<F0000000> <F7FFFFFF>\n"
        "endcodespacerange\n"
        f"{len(cid_lines)} begincidchar\n" + "\n".join(cid_lines) + "\nendcidchar\n"
        "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
    ).encode("ascii")
    cmap_multi = (
        "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
        "/CMapName /LeanMultiCS def\n/CMapType 2 def\n"
        "4 begincodespacerange\n"
        "<00> <7F>\n<8140> <9FFC>\n<A00000> <AFFFFF>\n<F0000000> <F7FFFFFF>\n"
        "endcodespacerange\n"
        f"{len(bf_lines)} beginbfchar\n" + "\n".join(bf_lines) + "\nendbfchar\n"
        "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
    ).encode("ascii")
    stream_hex = "".join(f"{b:02X}" for b in in_bytes)
    p_cs = workdir / "lean_intervals_codespace1to4.pdf"
    p_cs.write_bytes(
        assemble_standard_xref_pdf({
            1: b"<< /Type /Catalog /Pages 2 0 R >>",
            2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 9 0 R >>",
            4: b"<< /Type /Font /Subtype /Type0 /BaseFont /LeanMulti /Encoding 7 0 R /DescendantFonts [5 0 R] /ToUnicode 8 0 R >>",
            5: b"<< /Type /Font /Subtype /CIDFontType2 /BaseFont /LeanMulti /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 600 /FontDescriptor 6 0 R >>",
            6: b"<< /Type /FontDescriptor /FontName /LeanMulti /Flags 4 /FontBBox [0 -200 1000 800] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>",
            7: make_stream_obj(enc_cmap_multi, "/Type /CMap /CMapName /LeanMultiEnc-H /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>"),
            8: make_stream_obj(cmap_multi),
            9: make_stream_obj(f"BT /F1 12 Tf 1 0 0 1 60 700 Tm <{stream_hex}> Tj ET".encode("ascii")),
        })
    )
    qerr = check_qpdf_valid(p_cs)
    if qerr:
        failures.append(CheckFailure("Lean/Intervals", "codespace_1_to_4_bytes", qerr))
    else:
        out, serr = run_and_validate_skive_core(skive_bin, p_cs)
        if serr or out is None:
            failures.append(CheckFailure("Lean/Intervals", "codespace_1_to_4_bytes", serr or "unknown"))
        else:
            got = out.extract_bytes.decode("utf-8").strip()
            if got != expected_cs_str:
                failures.append(
                    CheckFailure(
                        "Lean/Intervals",
                        "codespace_1_to_4_bytes",
                        f"expected {expected_cs_str!r}, got {got!r}",
                    )
                )

    return ran, failures


def build_crypto_vector_pdf(case: dict, token: str, workdir: Path) -> Tuple[Path, bool]:
    """
    Synthesize an encrypted PDF matching a `CryptoParams.json` vector.
    Returns `(pdf_path, check_with_qpdf)`.
    """
    cid = case["id"]
    v = case["v"]
    r = case["r"]
    top_len = case["topLength"]
    cf_len = case["cfLength"]
    expected_bits = case["expectedBits"] or 40
    out_path = workdir / f"lean_crypto_{cid}.pdf"

    if v == 4 and r == 4 and case["valid"] and (
        (top_len is None and cf_len is None) or (top_len == 40 and cf_len == 16)
    ):
        base_path = workdir / f"lean_crypto_base_{cid}.pdf"
        cs = f"BT /F1 12 Tf 72 700 Td ({token}) Tj ET".encode("ascii")
        base_path.write_bytes(
            assemble_standard_xref_pdf({
                1: b"<< /Type /Catalog /Pages 2 0 R >>",
                2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
                4: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
                5: make_stream_obj(cs),
            })
        )
        enc_tmp = workdir / f"lean_crypto_qpdf_{cid}.pdf"
        subprocess.run(
            ["qpdf", "--allow-weak-crypto", "--object-streams=disable", "--encrypt", "", "owner", "128", "--use-aes=y", "--", str(base_path), str(enc_tmp)],
            check=True,
            capture_output=True,
        )
        raw = enc_tmp.read_bytes()
        if top_len is None and cf_len is None:
            raw, _ = re.subn(rb"/Length 128", b"           ", raw, count=1)
            raw, _ = re.subn(rb"/Length 16", b"          ", raw, count=1)
        else:
            raw, n_rep = re.subn(rb"/Length 128", b"/Length 40 ", raw, count=1)
            assert n_rep == 1
        out_path.write_bytes(raw)
        return out_path, False

    if v == 5 and r == 6 and case["valid"]:
        # Generate real AES-256 R=6 via qpdf, then patch top-level /Length & /StdCF /Length
        base_path = workdir / f"lean_crypto_base_{cid}.pdf"
        cs = f"BT /F1 12 Tf 72 700 Td ({token}) Tj ET".encode("ascii")
        base_path.write_bytes(
            assemble_standard_xref_pdf({
                1: b"<< /Type /Catalog /Pages 2 0 R >>",
                2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
                4: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
                5: make_stream_obj(cs),
            })
        )
        enc_tmp = workdir / f"lean_crypto_qpdf_{cid}.pdf"
        subprocess.run(
            ["qpdf", "--object-streams=disable", "--encrypt", "", "owner", "256", "--", str(base_path), str(enc_tmp)],
            check=True,
            capture_output=True,
        )
        raw = enc_tmp.read_bytes()
        # Keep exact 11-byte width of `/Length 256` so xref offsets stay 100% valid for `qpdf --check`!
        if top_len is None:
            raw, _ = re.subn(rb"/Length 256", b"           ", raw, count=1)
        elif top_len != 256:
            rep = f"/Length {top_len}".encode("ascii").ljust(11, b" ")
            assert len(rep) == 11
            raw, _ = re.subn(rb"/Length 256", rep, raw, count=1)
        if cf_len == 256:
            raw, _ = re.subn(rb"/Length 32", b"/Length 256", raw, count=1)
            # Re-linearize unnecessary only if width matched; if width changed by 1 byte, only test when width matches
        out_path.write_bytes(raw)
        check_qpdf = (top_len in (None, 128, 40, 256)) and (cf_len != 256)
        return out_path, check_qpdf

    # Direct RC4 (V=1, V=2, V=4, or invalid V/R negative cases)
    cipher_bits = expected_bits if (40 <= expected_bits <= 128 and expected_bits % 8 == 0) else 40
    eff_r = r if r in (2, 3, 4) else 3
    file_id = hashlib.md5(f"lean-crypto-{cid}".encode("ascii")).digest()
    fkey, o_val, u_val = derive_rc4_encrypt_dict_and_key(v, eff_r, cipher_bits, file_id)

    raw_cs = f"BT /F1 12 Tf 72 700 Td ({token}) Tj ET".encode("ascii")
    enc_cs = encrypt_rc4_object(fkey, 5, 0, raw_cs)

    top_str = f" /Length {top_len}" if top_len is not None else ""
    cf_str = ""
    if v >= 4 or cf_len is not None:
        cf_len_part = f" /Length {cf_len}" if cf_len is not None else ""
        cfm = "/AESV3" if v == 5 else "/V2"
        cf_str = f" /CF << /StdCF << /AuthEvent /DocOpen /CFM {cfm}{cf_len_part} >> >> /StmF /StdCF /StrF /StdCF"

    enc_dict = (
        f"<< /Filter /Standard /V {v} /R {r}{top_str}{cf_str} /P -4 "
        f"/O <{o_val.hex()}> /U <{u_val.hex()}> >>"
    ).encode("ascii")

    fid_hex = file_id.hex()
    pdf_bytes = assemble_standard_xref_pdf(
        {
            1: b"<< /Type /Catalog /Pages 2 0 R >>",
            2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
            4: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            5: make_stream_obj(enc_cs),
            6: enc_dict,
        },
        trailer_extra=f"/Encrypt 6 0 R /ID [<{fid_hex}> <{fid_hex}>]".encode("ascii"),
    )
    out_path.write_bytes(pdf_bytes)
    # qpdf enforces explicit /Length on V>=2 even though ISO 32000-1 Table 20 specifies default 40
    qpdf_strict_ok = case["valid"] and not (v in (2, 4) and top_len is None) and not (v == 4 and (cf_len or 0) > 32)
    return out_path, qpdf_strict_ok


def run_lean_crypto_suite(skive_bin: str, vectors_dir: Path, workdir: Path) -> Tuple[int, List[CheckFailure]]:
    cases = json.loads((vectors_dir / "CryptoParams.json").read_text(encoding="utf-8"))
    failures: List[CheckFailure] = []
    ran = 0

    for case in cases:
        cid = case["id"]
        v = case["v"]
        r = case["r"]
        # V=3 is ISO Table 20 unpublished cipher; V=5/R=5 deprecated Acrobat 9 draft (qpdf emits R=6)
        if case["valid"] and (not case["standardCipher"] or (v == 5 and r == 5) or case.get("cfLength") == 256):
            continue

        ran += 1
        token = f"CRYPTO_VEC_{cid}"
        pdf_path, should_qpdf_check = build_crypto_vector_pdf(case, token, workdir)

        if case["valid"]:
            if should_qpdf_check and case.get("topLength") not in (0, 40, 128) or (v in (1, 2) and should_qpdf_check):
                qerr = check_qpdf_valid(pdf_path, allow_warnings=True)
                if qerr:
                    failures.append(CheckFailure("Lean/CryptoParams", cid, qerr))
                    continue

            if cid != "v4_r4_defaults_128" and cid != "v1_r3_stale_top_128_still40":
                mt_txt = extract_mutool_text(pdf_path).strip()
                if token not in mt_txt:
                    failures.append(CheckFailure("Lean/CryptoParams", cid, f"mutool failed oracle check on {cid}"))
                    continue

            out, serr = run_and_validate_skive_core(skive_bin, pdf_path)
            if serr or out is None:
                failures.append(CheckFailure("Lean/CryptoParams", cid, serr or "decryption failed"))
                continue
            got = out.extract_bytes.decode("utf-8").strip()
            if token not in got:
                failures.append(CheckFailure("Lean/CryptoParams", cid, f"expected {token!r}, got {got!r}"))
        else:
            # Negative test: skive must reject cleanly without crashing on a fatal signal (segfault/abort)
            res = run_cmd([skive_bin, "extract", str(pdf_path)])
            if res.returncode < 0:
                failures.append(
                    CheckFailure("Lean/CryptoParams", cid, f"crashed with signal {-res.returncode} on invalid params")
                )
            elif res.returncode == 0:
                failures.append(
                    CheckFailure("Lean/CryptoParams", cid, "unexpectedly accepted invalid encryption params")
                )

    return ran, failures


def run_lean_grounded_span_suite(skive_bin: str, vectors_dir: Path, workdir: Path) -> Tuple[int, List[CheckFailure]]:
    spec = json.loads((vectors_dir / "GroundedSpan.json").read_text(encoding="utf-8"))
    failures: List[CheckFailure] = []
    ran = 0

    # 1. Ruled GFM Table-Cell Escaping (`\` -> `\\`, `|` -> `\|`) across ASCII & CJK vectors
    for cell_case in spec["tableCellEscaping"]:
        ran += 1
        cid = f"cell_{cell_case['id']}"
        raw_cell: str = cell_case["raw"]
        expected_escaped: str = cell_case["escaped"]

        # Map each unique character of raw_cell into a custom Type1 /ToUnicode font so both ASCII and CJK work!
        uniq_chars = list(dict.fromkeys(raw_cell))
        char_to_code = {ch: 0x21 + idx for idx, ch in enumerate(uniq_chars)}
        bf_lines = "\n".join(f"<{code:02X}> <{ord(ch):04X}>" for ch, code in char_to_code.items())
        cmap_bytes = (
            "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
            "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
            "/CMapName /CellCMap def\n/CMapType 2 def\n"
            "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n"
            f"{len(char_to_code)} beginbfchar\n{bf_lines}\nendbfchar\n"
            "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
        ).encode("ascii")
        hex_payload = "".join(f"{char_to_code[ch]:02X}" for ch in raw_cell)
        widths = " ".join(["600"] * len(char_to_code))

        table_cs = "\n".join([
            "1 w",
            "70 700 m 490 700 l S",
            "70 660 m 490 660 l S",
            "70 620 m 490 620 l S",
            "70 620 m 70 700 l S",
            "320 620 m 320 700 l S",
            "490 620 m 490 700 l S",
            "BT /F1 11 Tf 1 0 0 1 82 675 Tm (FormulaExpr) Tj ET",
            "BT /F1 11 Tf 1 0 0 1 332 675 Tm (CountVal) Tj ET",
            f"BT /F2 11 Tf 1 0 0 1 82 635 Tm <{hex_payload}> Tj ET",
            "BT /F1 11 Tf 1 0 0 1 332 635 Tm (42) Tj ET",
        ]).encode("ascii")

        p_tbl = workdir / f"lean_gspan_{cid}.pdf"
        p_tbl.write_bytes(
            assemble_standard_xref_pdf({
                1: b"<< /Type /Catalog /Pages 2 0 R >>",
                2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> /Contents 7 0 R >>",
                4: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
                5: f"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 33 /LastChar {33 + len(char_to_code) - 1} /Widths [{widths}] /ToUnicode 6 0 R >>".encode("ascii"),
                6: make_stream_obj(cmap_bytes),
                7: make_stream_obj(table_cs),
            })
        )
        qerr = check_qpdf_valid(p_tbl)
        if qerr:
            failures.append(CheckFailure("Lean/GroundedSpan", cid, qerr))
            continue

        out, serr = run_and_validate_skive_core(skive_bin, p_tbl)
        if serr or out is None:
            failures.append(CheckFailure("Lean/GroundedSpan", cid, serr or "unknown"))
            continue

        md_lines = [ln for ln in out.markdown_bytes.decode("utf-8").splitlines() if ln.strip().startswith("|")]
        if len(md_lines) < 3:
            failures.append(CheckFailure("Lean/GroundedSpan", cid, f"expected 3-line GFM table, got {md_lines!r}"))
            continue

        for r_idx, row_ln in enumerate(md_lines):
            unesc_pipes = count_unescaped_pipes(row_ln)
            if unesc_pipes != 3:
                failures.append(
                    CheckFailure(
                        "Lean/GroundedSpan",
                        cid,
                        f"GFM row {r_idx} has {unesc_pipes} unescaped pipes (expected 3 for 2 cols): {row_ln!r}",
                    )
                )
                break
        else:
            data_cells = split_gfm_row_cells(md_lines[2])
            if len(data_cells) != 2 or data_cells[0] != expected_escaped:
                failures.append(
                    CheckFailure(
                        "Lean/GroundedSpan",
                        cid,
                        f"escaped cell mismatch: expected {expected_escaped!r}, got {data_cells!r}",
                    )
                )

    # 2. Multi-page "\n\n" concatenation + `--born-digital-only` filtering & span offsets
    ran += 1
    p0_cs = b"BT /F1 18 Tf 1 0 0 1 72 720 Tm (Heading One) Tj /F1 11 Tf 1 0 0 1 72 680 Tm (First born-digital paragraph.) Tj ET"
    # Page 1: 16 unmapped glyphs in Private Use Area (U+E001) -> garbled_encoding (>30% PUA/unmapped!)
    pua_cmap = (
        "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
        "/CMapName /GarbledPUA def\n/CMapType 2 def\n"
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n"
        "1 beginbfrange\n<41> <5A> <E001>\nendbfrange\n"
        "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
    ).encode("ascii")
    p1_cs = b"BT /F3 12 Tf 1 0 0 1 72 700 Tm (ABCDEFGHIJKLMNOP) Tj ET"
    p2_cs = "\n".join([
        "1 w",
        "70 700 m 450 700 l S",
        "70 660 m 450 660 l S",
        "70 620 m 450 620 l S",
        "70 620 m 70 700 l S",
        "260 620 m 260 700 l S",
        "450 620 m 450 700 l S",
        "BT /F1 11 Tf 1 0 0 1 82 675 Tm (ColA) Tj ET",
        "BT /F1 11 Tf 1 0 0 1 272 675 Tm (ColB) Tj ET",
        "BT /F1 11 Tf 1 0 0 1 82 635 Tm (\\\\|x\\\\|) Tj ET",
        "BT /F1 11 Tf 1 0 0 1 272 635 Tm (42) Tj ET",
    ]).encode("ascii")
    mp_pages = spec["multiPagePages"]
    assert len(mp_pages) == 4, f"expected 4 pages in GroundedSpan.json multiPagePages, got {len(mp_pages)}"
    # Page 3: large raster Image XObject (>=20% page area) + text -> `hybrid_partial_scan` matching Lean's multiPagePages[3]!
    p3_cs = b"q 560 0 0 500 26 80 cm /Im0 Do Q BT /F1 12 Tf 1 0 0 1 72 700 Tm (Final hybrid page summary.) Tj ET"

    p_multi = workdir / "lean_gspan_multipage_borndigital.pdf"
    p_multi.write_bytes(
        assemble_standard_xref_pdf({
            1: b"<< /Type /Catalog /Pages 2 0 R >>",
            2: b"<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 >>",
            3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources 7 0 R /Contents 11 0 R >>",
            4: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources 7 0 R /Contents 12 0 R >>",
            5: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources 7 0 R /Contents 13 0 R >>",
            6: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources 7 0 R /Contents 14 0 R >>",
            7: b"<< /Font << /F1 8 0 R /F3 9 0 R >> /XObject << /Im0 15 0 R >> >>",
            8: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
            9: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /ToUnicode 10 0 R >>",
            10: make_stream_obj(pua_cmap),
            11: make_stream_obj(p0_cs),
            12: make_stream_obj(p1_cs),
            13: make_stream_obj(p2_cs),
            14: make_stream_obj(p3_cs),
            15: make_stream_obj(zlib.compress(b"\xff" * (64 * 64)), "/Type /XObject /Subtype /Image /Width 64 /Height 64 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /FlateDecode"),
        })
    )
    qerr = check_qpdf_valid(p_multi)
    if qerr:
        failures.append(CheckFailure("Lean/GroundedSpan", "multipage_born_digital_only", qerr))
    else:
        out_all, err_all = run_and_validate_skive_core(skive_bin, p_multi)
        out_bd, err_bd = run_and_validate_skive_core(skive_bin, p_multi, extra_flags=["--born-digital-only"])
        if err_all or out_all is None:
            failures.append(CheckFailure("Lean/GroundedSpan", "multipage_all", err_all or "unknown"))
        elif err_bd or out_bd is None:
            failures.append(CheckFailure("Lean/GroundedSpan", "multipage_born_digital_only", err_bd or "unknown"))
        else:
            for exp_pg in mp_pages:
                p_idx = int(exp_pg["page"])
                exp_triage = exp_pg["triage"]
                exp_excl = bool(exp_pg["excludedWhenBornDigitalOnly"])
                got_pg = out_bd.json_doc["pages"][p_idx]
                if got_pg["triage"] != exp_triage:
                    failures.append(
                        CheckFailure(
                            "Lean/GroundedSpan",
                            "multipage_born_digital_only",
                            f"page {p_idx} triage mismatch: expected {exp_triage!r}, got {got_pg['triage']!r}",
                        )
                    )
                    break
                got_excl = len(got_pg["markdown"]) == 0
                if got_excl != exp_excl:
                    failures.append(
                        CheckFailure(
                            "Lean/GroundedSpan",
                            "multipage_born_digital_only",
                            f"page {p_idx} excluded={got_excl} != Lean excludedWhenBornDigitalOnly={exp_excl}",
                        )
                    )
                    break
            else:
                if "\ue001" in out_bd.markdown_bytes.decode("utf-8"):
                    failures.append(
                        CheckFailure(
                            "Lean/GroundedSpan",
                            "multipage_born_digital_only",
                            "garbled PUA glyph leaked into --born-digital-only markdown",
                        )
                    )

    return ran, failures


# =============================================================================
# Suite 2: Seeded Randomized Combinator Differential Property Tester
# =============================================================================


def build_cjk24_cmap() -> bytes:
    bf = "\n".join(f"<{0x21 + i:02X}> <{ord(ch):04X}>" for i, ch in enumerate(CJK_HEADING_24))
    return (
        "/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
        "/CMapName /CombCJK24 def\n/CMapType 2 def\n"
        "1 begincodespacerange\n<00> <FF>\nendcodespacerange\n"
        f"{len(CJK_HEADING_24)} beginbfchar\n{bf}\nendbfchar\n"
        "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
    ).encode("ascii")


def upright_tm_for_rotation(rot: int, crop: Tuple[int, int, int, int], vx: int, vy_from_top: int) -> str:
    """
    Place horizontal upright text at visual `(vx, visH - vy_from_top)` inside `crop`
    under clockwise `/Rotate` (`0`, `90`, `180`, `270`).
    """
    cx0, cy0, cx1, cy1 = crop
    if rot == 0:
        return f"1 0 0 1 {cx0 + vx} {cy1 - vy_from_top} Tm"
    if rot == 90:
        return f"0 1 -1 0 {cx0 + vy_from_top} {cy0 + vx} Tm"
    if rot == 180:
        return f"-1 0 0 -1 {cx1 - vx} {cy0 + vy_from_top} Tm"
    if rot == 270:
        return f"0 -1 1 0 {cx1 - vy_from_top} {cy1 - vx} Tm"
    raise ValueError(f"unsupported rotation {rot}")


def fake_bold_shift_for_rotation(rot: int) -> Tuple[float, float]:
    if rot == 0:
        return (0.12, 0.0)
    if rot == 90:
        return (0.0, 0.12)
    if rot == 180:
        return (-0.12, 0.0)
    return (0.0, -0.12)


def synthesize_combinator_case(
    case_idx: int,
    rng: random.Random,
    workdir: Path,
) -> Tuple[Path, dict]:
    # Stratified cyclic anchors on early cases + seeded random mixing across all N cases
    header_offset = [0, 128, 1500][case_idx % 3] if case_idx < 12 else rng.choice([0, 128, 1500])
    use_objstm_30 = (case_idx % 2 == 1) if case_idx < 12 else rng.choice([False, True])
    stream_mode = (
        ["raw", "flate_direct", "flate_indirect", "pred12_direct", "pred12_indirect_cols"][case_idx % 5]
        if case_idx < 15
        else rng.choice(["raw", "flate_direct", "flate_indirect", "pred12_direct", "pred12_indirect_cols"])
    )
    rotate = [0, 90, 180, 270][case_idx % 4] if case_idx < 16 else rng.choice([0, 90, 180, 270])
    enc_mode = (
        ["none", "40", "128_rc4", "128_aes", "256_aes"][case_idx % 5]
        if (not use_objstm_30 and case_idx < 20)
        else rng.choice(["none", "none", "40", "128_rc4", "128_aes", "256_aes"])
    )
    # Note: qpdf 40-bit and 128-bit RC4 cannot use /ObjStm (PDF 1.5 ObjStm requires V>=4 or unencrypted)
    if use_objstm_30 and enc_mode in ("40", "128_rc4"):
        enc_mode = "none"

    use_form_inherit = rng.choice([True, False]) if case_idx >= 8 else (case_idx % 2 == 0)
    use_cjk_fakebold = rng.choice([True, False]) if case_idx >= 8 else (case_idx % 3 == 0)
    num_pages = rng.choice([1, 2, 3]) if case_idx >= 6 else (2 if case_idx % 2 == 0 else 1)

    crop = (40, 50, 560, 750)  # Inherited from /Pages root; clips (4, 4) decoy inside MediaBox [0, 0, 612, 792]
    vis_w = float(crop[3] - crop[1]) if rotate in (90, 270) else float(crop[2] - crop[0])
    vis_h = float(crop[2] - crop[0]) if rotate in (90, 270) else float(crop[3] - crop[1])

    in_file: Dict[int, bytes] = {}
    compressed: List[Tuple[int, int, bytes]] = []
    next_id = 10

    def alloc_id() -> int:
        nonlocal next_id
        oid = next_id
        next_id += 1
        return oid

    # Fonts: /F1 Helvetica, /F2 24-char CJK ToUnicode font
    in_file[4] = b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"
    cmap_oid = alloc_id()
    in_file[cmap_oid] = make_stream_obj(build_cjk24_cmap())
    widths_24 = " ".join(["1000"] * 24)
    in_file[5] = (
        f"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 33 /LastChar 56 "
        f"/Widths [{widths_24}] /ToUnicode {cmap_oid} 0 R >>"
    ).encode("ascii")

    # Optional Form XObject omitting /Resources so it MUST inherit /F1 from parent /Page
    form_oid: Optional[int] = None
    form_tok = f"FORM_INH_{case_idx:03d}"
    if use_form_inherit:
        form_oid = alloc_id()
        fm_tm = upright_tm_for_rotation(rotate, crop, 55, 220)
        fm_cs = f"BT /F1 11 Tf {fm_tm} ({form_tok}) Tj ET".encode("ascii")
        in_file[form_oid] = make_stream_obj(fm_cs, "/Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << /ProcSet [/PDF /Text] >>")

    # Optional 30 compressed objects across 30 distinct /ObjStm streams (exceeds 24-slot ObjStmCache!)
    props_dict_oid: Optional[int] = None
    objstm_evict_tok = f"OBJSTM_EVICT_TOK_{case_idx:03d}_ABCDEF0123456789"
    if use_objstm_30:
        props_dict_oid = alloc_id()
        stm0 = alloc_id()
        prop_refs: List[bytes] = [
            f"/P00 << /ActualText ({objstm_evict_tok}) >>".encode("ascii")
        ]
        for k in range(1, 30):
            p_oid = alloc_id()
            p_stm = alloc_id()
            p_body = f"<< /ActualText (FILL_{case_idx:03d}_{k:02d}_ZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ) >>".encode("ascii")
            compressed.append((p_stm, p_oid, p_body))
            prop_refs.append(f"/P{k:02d} {p_oid} 0 R".encode("ascii"))
        props_body = b"<< " + b" ".join(prop_refs) + b" >>"
        compressed.append((stm0, props_dict_oid, props_body))

    def pack_content_stream(raw_cs: bytes) -> int:
        cs_oid = alloc_id()
        if stream_mode == "raw":
            in_file[cs_oid] = make_stream_obj(raw_cs)
        elif stream_mode == "flate_direct":
            comp = zlib.compress(raw_cs)
            in_file[cs_oid] = make_stream_obj(comp, "/Filter /FlateDecode")
        elif stream_mode == "flate_indirect":
            comp = zlib.compress(raw_cs)
            len_oid = alloc_id()
            flt_oid = alloc_id()
            in_file[len_oid] = str(len(comp)).encode("ascii")
            in_file[flt_oid] = b"/FlateDecode"
            in_file[cs_oid] = (
                f"<< /Length {len_oid} 0 R /Filter {flt_oid} 0 R >>\nstream\n".encode("ascii")
                + comp
                + b"\nendstream"
            )
        elif stream_mode == "pred12_direct":
            comp = encode_png_predictor12(raw_cs, 16)
            in_file[cs_oid] = make_stream_obj(
                comp, "/Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 16 >>"
            )
        else:  # pred12_indirect_cols
            comp = encode_png_predictor12(raw_cs, 16)
            len_oid = alloc_id()
            flt_oid = alloc_id()
            dp_oid = alloc_id()
            col_oid = alloc_id()
            in_file[len_oid] = str(len(comp)).encode("ascii")
            in_file[flt_oid] = b"/FlateDecode"
            in_file[col_oid] = b"16"
            in_file[dp_oid] = f"<< /Predictor 12 /Columns {col_oid} 0 R >>".encode("ascii")
            in_file[cs_oid] = (
                f"<< /Length {len_oid} 0 R /Filter {flt_oid} 0 R /DecodeParms {dp_oid} 0 R >>\nstream\n"
            ).encode("ascii") + comp + b"\nendstream"
        return cs_oid

    page_oids: List[int] = []
    expected_ordered_tokens_per_page: List[List[str]] = []
    decoy_token = f"DECOY_OFFCROP_{case_idx:03d}"

    for p_idx in range(num_pages):
        p_oid = alloc_id()
        page_oids.append(p_oid)
        lines: List[str] = []
        page_tokens: List[str] = []

        # Off-CropBox decoy at (6, 8) outside inherited CropBox [40, 50, 560, 750]
        lines.append(f"BT /F1 10 Tf 1 0 0 1 6 8 Tm ({decoy_token}) Tj ET")

        # Optional 24-char fake-bold CJK heading at top line (vy=55)
        if use_cjk_fakebold and p_idx == 0:
            hex24 = "".join(f"{0x21 + j:02X}" for j in range(24))
            tm1 = upright_tm_for_rotation(rotate, crop, 55, 55)
            dx, dy = fake_bold_shift_for_rotation(rotate)
            parts = tm1.split()
            tx_f = float(parts[4]) + dx
            ty_f = float(parts[5]) + dy
            tm2 = f"{parts[0]} {parts[1]} {parts[2]} {parts[3]} {tx_f:.2f} {ty_f:.2f} Tm"
            lines.append(f"BT /F2 13 Tf {tm1} <{hex24}> Tj ET")
            lines.append(f"BT /F2 13 Tf {tm2} <{hex24}> Tj ET")
            page_tokens.append(CJK_HEADING_24)

        t_top = f"P{p_idx}_TOP_{case_idx:03d}_BODY55_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        t_mid = f"P{p_idx}_MID_{case_idx:03d}"
        # Emit MID before TOP in content stream so rotated spatial reading order is tested!
        lines.append(f"BT /F1 12 Tf {upright_tm_for_rotation(rotate, crop, 55, 165)} ({t_mid}) Tj ET")
        lines.append(f"BT /F1 12 Tf {upright_tm_for_rotation(rotate, crop, 55, 110)} ({t_top}) Tj ET")
        page_tokens.extend([t_top, t_mid])

        if use_form_inherit and form_oid is not None and p_idx == 0:
            lines.append("/Fm1 Do")
            page_tokens.append(form_tok)

        if use_objstm_30 and props_dict_oid is not None and p_idx == 0:
            # Resolve P01..P29 first to evict ObjStm #0 from 24-slot cache, then read P00!
            for k in range(1, 30):
                tm_k = upright_tm_for_rotation(rotate, crop, 55 + (k % 6) * 65, 270 + (k // 6) * 22)
                lines.append(f"BT /F1 8 Tf {tm_k} /Span /P{k:02d} BDC (z) Tj EMC ET")
            tm_0 = upright_tm_for_rotation(rotate, crop, 55, 420)
            lines.append(f"BT /F1 10 Tf {tm_0} /Span /P00 BDC (x) Tj EMC ET")
            page_tokens.append(objstm_evict_tok)

        cs_oid = pack_content_stream("\n".join(lines).encode("ascii"))
        xobj_part = f" /XObject << /Fm1 {form_oid} 0 R >>" if (use_form_inherit and form_oid is not None) else ""
        prop_part = f" /Properties {props_dict_oid} 0 R" if (use_objstm_30 and props_dict_oid is not None) else ""
        in_file[p_oid] = (
            f"<< /Type /Page /Parent 2 0 R "
            f"/Resources << /Font << /F1 4 0 R /F2 5 0 R >>{xobj_part}{prop_part} >> "
            f"/Contents {cs_oid} 0 R >>"
        ).encode("ascii")
        expected_ordered_tokens_per_page.append(page_tokens)

    kids_str = " ".join(f"{oid} 0 R" for oid in page_oids)
    in_file[1] = b"<< /Type /Catalog /Pages 2 0 R >>"
    # Inherited /MediaBox, /CropBox, and /Rotate on /Pages root!
    in_file[2] = (
        f"<< /Type /Pages /Kids [{kids_str}] /Count {len(page_oids)} "
        f"/MediaBox [0 0 612 792] /CropBox [{crop[0]} {crop[1]} {crop[2]} {crop[3]}] "
        f"/Rotate {rotate} >>"
    ).encode("ascii")

    prefix_bytes = (b"%SKIVE-HEADER-OFFSET-PAD\n" * 80)[:header_offset]
    base_pdf_path = workdir / f"comb_raw_{case_idx:03d}.pdf"
    if use_objstm_30:
        raw_pdf = assemble_xref_stream_pdf(in_file, compressed, root_num=1, prefix=b"")
    else:
        raw_pdf = assemble_standard_xref_pdf(in_file, root_num=1, prefix=b"")
    base_pdf_path.write_bytes(raw_pdf)

    final_pdf_path = workdir / f"comb_{case_idx:03d}.pdf"
    if enc_mode == "none":
        unprefixed_path = base_pdf_path
        final_pdf_path.write_bytes(prefix_bytes + raw_pdf)
    else:
        enc_path = workdir / f"comb_enc_{case_idx:03d}.pdf"
        objstm_flag = "--object-streams=preserve" if use_objstm_30 else "--object-streams=disable"
        if enc_mode == "40":
            qcmd = ["qpdf", "--allow-weak-crypto", objstm_flag, "--encrypt", "", "owner", "40", "--", str(base_pdf_path), str(enc_path)]
        elif enc_mode == "128_rc4":
            qcmd = ["qpdf", "--allow-weak-crypto", objstm_flag, "--encrypt", "", "owner", "128", "--use-aes=n", "--", str(base_pdf_path), str(enc_path)]
        elif enc_mode == "128_aes":
            qcmd = ["qpdf", "--allow-weak-crypto", objstm_flag, "--encrypt", "", "owner", "128", "--use-aes=y", "--", str(base_pdf_path), str(enc_path)]
        else:
            qcmd = ["qpdf", objstm_flag, "--encrypt", "", "owner", "256", "--", str(base_pdf_path), str(enc_path)]
        subprocess.run(qcmd, check=True, capture_output=True)
        unprefixed_path = enc_path
        final_pdf_path.write_bytes(prefix_bytes + enc_path.read_bytes())

    meta = {
        "qpdf_check_path": final_pdf_path if header_offset < 1024 else unprefixed_path,
        "case_id": f"comb_{case_idx:03d}",
        "header_offset": header_offset,
        "use_objstm_30": use_objstm_30,
        "stream_mode": stream_mode,
        "enc_mode": enc_mode,
        "rotate": rotate,
        "use_form_inherit": use_form_inherit,
        "use_cjk_fakebold": use_cjk_fakebold,
        "vis_bounds": (vis_w, vis_h),
        "decoy_token": decoy_token,
        "expected_pages": expected_ordered_tokens_per_page,
    }
    return final_pdf_path, meta


def run_combinator_suite(
    skive_bin: str,
    num_cases: int,
    seed: int,
    workdir: Path,
) -> Tuple[int, List[CheckFailure]]:
    rng = random.Random(seed)
    failures: List[CheckFailure] = []

    for idx in range(num_cases):
        pdf_path, meta = synthesize_combinator_case(idx, rng, workdir)
        cid = (
            f"{meta['case_id']}[off={meta['header_offset']},objstm30={int(meta['use_objstm_30'])},"
            f"stm={meta['stream_mode']},enc={meta['enc_mode']},rot={meta['rotate']},"
            f"cjkfb={int(meta['use_cjk_fakebold'])}]"
        )

        qerr = check_qpdf_valid(meta['qpdf_check_path'])
        if qerr:
            failures.append(CheckFailure("Combinator", cid, qerr))
            continue

        # Cross-check generated PDF against mutool and pdftotext
        ref_pdf = meta['qpdf_check_path']
        mt_txt = extract_mutool_text(ref_pdf)
        pt_txt = extract_pdftotext(ref_pdf, cropbox=True)

        out, serr = run_and_validate_skive_core(skive_bin, pdf_path, vis_bounds=meta["vis_bounds"])
        if serr or out is None:
            failures.append(CheckFailure("Combinator", cid, serr or "unknown"))
            continue

        ext_txt = out.extract_bytes.decode("utf-8")
        md_txt = out.markdown_bytes.decode("utf-8")
        decoy = meta["decoy_token"]
        if decoy in ext_txt or decoy in md_txt:
            failures.append(CheckFailure("Combinator", cid, f"off-CropBox decoy {decoy!r} leaked"))
            continue

        # Verify expected tokens, reading order in markdown/json, fake-bold deduplication, and mutool/pdftotext parity
        failed_case = False
        for p_idx, p_tokens in enumerate(meta["expected_pages"]):
            page_md = out.json_doc["pages"][p_idx]["markdown"]
            positions: List[int] = []
            for tok in p_tokens:
                # Reference sanity: every non-ActualText token is in pdftotext, and every token is in mutool
                if not tok.startswith("OBJSTM_EVICT_TOK_"):
                    assert tok in pt_txt or tok in mt_txt, f"reference tools missing {tok!r} in {cid}"
                else:
                    if mutool_version_at_least(1, 24):
                        assert tok in mt_txt, f"mutool missing ActualText {tok!r} in {cid}"

                if tok not in ext_txt:
                    failures.append(CheckFailure("Combinator", cid, f"missing/corrupted token {tok!r} in skive extract"))
                    failed_case = True
                    break
                pos = page_md.find(tok)
                if pos < 0:
                    failures.append(CheckFailure("Combinator", cid, f"missing token {tok!r} on page {p_idx} markdown"))
                    failed_case = True
                    break
                positions.append(pos)

                if tok == CJK_HEADING_24:
                    # Must match pdftotext's single deduplicated heading (never doubled by 16-char ring buffer overflow!)
                    pt_count = pt_txt.count(CJK_HEADING_24)
                    ext_count = ext_txt.count(CJK_HEADING_24)
                    md_count = page_md.count(CJK_HEADING_24)
                    if ext_count != 1 or md_count != 1 or pt_count != 1:
                        failures.append(
                            CheckFailure(
                                "Combinator",
                                cid,
                                f"24-char fake-bold CJK heading count mismatch (extract={ext_count}, md={md_count}, pdftotext={pt_count})",
                            )
                        )
                        failed_case = True
                        break

            if failed_case:
                break
            if positions != sorted(positions):
                failures.append(
                    CheckFailure(
                        "Combinator",
                        cid,
                        f"page {p_idx} reading-order mismatch: expected {p_tokens}, positions={positions}",
                    )
                )
                break

    return num_cases, failures


# =============================================================================
# CLI Entrypoint
# =============================================================================


def ensure_tools_on_path() -> None:
    missing = [t for t in ("qpdf", "mutool", "pdftotext") if shutil.which(t) is None]
    if missing:
        raise SystemExit(
            f"error: missing required reference PDF tools on PATH: {', '.join(missing)} (run inside `nix develop`)"
        )


def generate_lean_vectors_fallback(repo_root: Path, out_dir: Path) -> None:
    lean_bin = shutil.which("lean") or "/tmp/lean-4.19.0/bin/lean"
    if not Path(lean_bin).is_file():
        raise SystemExit("error: --lean-vectors-dir not provided and `lean` binary not found")
    for name in ("Rotation", "Intervals", "CryptoParams", "GroundedSpan"):
        spec = repo_root / "formal" / f"{name}.lean"
        res = subprocess.run([lean_bin, "-DwarningAsError=true", "--run", str(spec)], capture_output=True, text=True)
        if res.returncode != 0:
            raise SystemExit(f"error: Lean spec {spec} failed:\n{res.stdout}\n{res.stderr}")
        (out_dir / f"{name}.json").write_text(res.stdout, encoding="utf-8")



def mutool_version_at_least(major: int, minor: int) -> bool:
    import re
    try:
        res = run_cmd(["mutool", "-v"], timeout=5.0)
        text = (res.stdout + res.stderr).decode("utf-8", "replace")
        m = re.search(r"(\d+)\.(\d+)", text)
        if not m:
            return False
        return (int(m.group(1)), int(m.group(2))) >= (major, minor)
    except Exception:
        return False


def _validate_skive_safe_utf8_no_c0(skive_bin: str, pdf_path: Path) -> Tuple[bool, str, str]:
    """Runs skive extract/markdown/json and asserts strict UTF-8 and zero NUL/disallowed C0."""
    res_ext = run_cmd([skive_bin, "extract", str(pdf_path)])
    if res_ext.returncode != 0:
        return False, "", f"extract exit {res_ext.returncode}"
    res_md = run_cmd([skive_bin, "markdown", str(pdf_path)])
    if res_md.returncode != 0:
        return False, "", f"markdown exit {res_md.returncode}"
    res_js = run_cmd([skive_bin, "json", str(pdf_path)])
    if res_js.returncode != 0:
        return False, "", f"json exit {res_js.returncode}"
    for label, raw in (("extract", res_ext.stdout), ("markdown", res_md.stdout), ("json", res_js.stdout)):
        try:
            raw.decode("utf-8", errors="strict")
        except UnicodeDecodeError as exc:
            return False, "", f"{label} invalid UTF-8: {exc}"
        for b in raw:
            if b < 0x20 and b not in (0x09, 0x0A, 0x0C, 0x0D):
                return False, "", f"{label} leaked C0 byte 0x{b:02x}"
    try:
        json.loads(res_js.stdout.decode("utf-8"))
    except Exception as exc:
        return False, "", f"json parse failed: {exc}"
    return True, res_ext.stdout.decode("utf-8"), ""


def _build_simple_pdf(stream_bytes: bytes, page_extra: str = "", font_dict: Optional[bytes] = None, extra_objs: Optional[dict] = None) -> bytes:
    if font_dict is None:
        font_dict = b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"
    objs = {
        1: b"<< /Type /Catalog /Pages 2 0 R >>",
        2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >>",
        3: f"<< /Type /Page /Parent 2 0 R /Contents 4 0 R {page_extra} >>".encode("ascii"),
        4: make_stream_obj(stream_bytes),
        5: font_dict,
    }
    if extra_objs:
        objs.update(extra_objs)
    return assemble_standard_xref_pdf(objs, root_num=1)


def run_encoding_and_edge_regression_suite(skive_bin: str, workdir: Path) -> Tuple[int, List[CheckFailure]]:
    failures: List[CheckFailure] = []
    ran = 0

    def check_case(cid: str, pdf_bytes: bytes, expect_token: Optional[str] = None, allow_classified_err: bool = False) -> None:
        nonlocal ran
        ran += 1
        path = workdir / f"edge_{cid}.pdf"
        path.write_bytes(pdf_bytes)
        if allow_classified_err:
            res = run_cmd([skive_bin, "extract", str(path)])
            if res.returncode < 0:
                failures.append(CheckFailure("EdgeRegressions", cid, f"crashed with signal {-res.returncode}"))
                return
            if res.returncode == 0:
                try:
                    raw = res.stdout
                    raw.decode("utf-8", errors="strict")
                    if any(b < 0x20 and b not in (0x09, 0x0A, 0x0C, 0x0D) for b in raw):
                        failures.append(CheckFailure("EdgeRegressions", cid, "leaked C0 byte"))
                except UnicodeDecodeError as exc:
                    failures.append(CheckFailure("EdgeRegressions", cid, f"invalid UTF-8: {exc}"))
            return
        ok, ext_txt, err = _validate_skive_safe_utf8_no_c0(skive_bin, path)
        if not ok:
            failures.append(CheckFailure("EdgeRegressions", cid, err))
            return
        if expect_token and expect_token not in ext_txt:
            failures.append(CheckFailure("EdgeRegressions", cid, f"expected token {expect_token!r}, got {ext_txt!r}"))

    # 1. Un-counter-rotated /Rotate 90, 180, 270
    for deg in (90, 180, 270):
        check_case(f"rotate_{deg}", _build_simple_pdf(b"BT /F1 12 Tf 72 720 Td (Rotated) Tj ET", page_extra=f"/Rotate {deg}"), "Rotated")

    # 2. Rotated Tm
    check_case("rotated_tm", _build_simple_pdf(b"BT /F1 12 Tf 0 1 -1 0 300 400 Tm (VertTm) Tj ET"), "VertTm")

    # 3. Negative font size -12 Tf
    check_case("neg_font_size", _build_simple_pdf(b"BT /F1 -12 Tf 72 720 Td (NegTf) Tj ET"), "NegTf")

    # 4. UTF-8 BOM /ActualText (valid and malformed bytes)
    utf8_bom_ok = b"\xef\xbb\xbf" + "HelloUTF8".encode("utf-8")
    check_case("utf8_bom_valid", _build_simple_pdf(b"/Span << /ActualText <" + utf8_bom_ok.hex().encode() + b"> >> BDC BT /F1 12 Tf 72 720 Td (X) Tj ET EMC"), "HelloUTF8")
    utf8_bom_bad = b"\xef\xbb\xbfA\xff\xfeB"
    check_case("utf8_bom_malformed", _build_simple_pdf(b"/Span << /ActualText <" + utf8_bom_bad.hex().encode() + b"> >> BDC BT /F1 12 Tf 72 720 Td (X) Tj ET EMC"))

    # 5. UTF-16BE /ActualText
    u16be = b"\xfe\xff" + "BE日本語".encode("utf-16-be")
    check_case("utf16be_actualtext", _build_simple_pdf(b"/Span << /ActualText <" + u16be.hex().encode() + b"> >> BDC BT /F1 12 Tf 72 720 Td (X) Tj ET EMC"), "BE日本語")

    # 6. UTF-16LE /ActualText
    u16le = b"\xff\xfe" + "LEテスト".encode("utf-16-le")
    check_case("utf16le_actualtext", _build_simple_pdf(b"/Span << /ActualText <" + u16le.hex().encode() + b"> >> BDC BT /F1 12 Tf 72 720 Td (X) Tj ET EMC"))

    # 7. ISO-2022-JP /ActualText (must never leak raw ESC 0x1B)
    iso2022 = b"\x1b$B$&$&\x1b(B"
    check_case("iso2022jp_actualtext", _build_simple_pdf(b"/Span << /ActualText <" + iso2022.hex().encode() + b"> >> BDC BT /F1 12 Tf 72 720 Td (JP) Tj ET EMC"))

    # 8. Nested /ActualText
    check_case("nested_actualtext", _build_simple_pdf(b"/Span << /ActualText (Outer) >> BDC /Span << /ActualText (Inner) >> BDC BT /F1 12 Tf 72 720 Td (Z) Tj ET EMC EMC"))

    # 9. Sparse /ParentTree MCIDs
    sparse_objs = {
        1: b"<< /Type /Catalog /Pages 2 0 R /StructTreeRoot 6 0 R >>",
        2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >>",
        3: b"<< /Type /Page /Parent 2 0 R /Contents 4 0 R /StructParents 0 >>",
        4: make_stream_obj(b"/P << /MCID 0 >> BDC BT /F1 12 Tf 72 720 Td (Sparse) Tj ET EMC"),
        5: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        6: b"<< /Type /StructTreeRoot /ParentTree 7 0 R >>",
        7: b"<< /Nums [0 [null null 8 0 R]] >>",
        8: b"<< /Type /StructElem /S /P >>",
    }
    check_case("sparse_parenttree", assemble_standard_xref_pdf(sparse_objs, root_num=1), "Sparse")

    # 10. /AP overlap
    ap_objs = {
        1: b"<< /Type /Catalog /Pages 2 0 R >>",
        2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >>",
        3: b"<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [6 0 R] >>",
        4: make_stream_obj(b"BT /F1 12 Tf 72 720 Td (Overlap) Tj ET"),
        5: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        6: b"<< /Type /Annot /Subtype /Widget /Rect [70 715 150 735] /AP << /N 7 0 R >> >>",
        7: make_stream_obj(b"BT /F1 12 Tf 0 0 Td (Overlap) Tj ET", "/Type /XObject /Subtype /Form /BBox [0 0 80 20] /Resources << /Font << /F1 5 0 R >> >>"),
    }
    check_case("ap_overlap", assemble_standard_xref_pdf(ap_objs, root_num=1), "Overlap")

    # 11. TrueType without /Widths
    tt_font = b"<< /Type /Font /Subtype /TrueType /BaseFont /Arial /Encoding /WinAnsiEncoding >>"
    check_case("truetype_no_widths", _build_simple_pdf(b"BT /F1 12 Tf 72 720 Td (NoWidths) Tj ET", font_dict=tt_font), "NoWidths")

    # 12. Tz < 100
    check_case("tz_50", _build_simple_pdf(b"BT /F1 12 Tf 50 Tz 72 720 Td (ScaledTz) Tj ET"), "ScaledTz")

    # 13. 1-byte CID Tw
    cid_cmap = (
        b"/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n"
        b"1 begincodespacerange <00> <FF> endcodespacerange\n"
        b"2 beginbfchar <20> <0020> <41> <0041> endbfchar\n"
        b"endcmap\n"
    )
    cid_font = b"<< /Type /Font /Subtype /Type0 /BaseFont /OneByteCID /Encoding /Identity-H /ToUnicode 6 0 R /DescendantFonts [7 0 R] >>"
    check_case(
        "one_byte_cid_tw",
        _build_simple_pdf(
            b"BT /F1 12 Tf 5 Tw 72 720 Td <412041> Tj ET",
            font_dict=cid_font,
            extra_objs={6: make_stream_obj(cid_cmap), 7: b"<< /Type /Font /Subtype /CIDFontType2 /BaseFont /OneByteCID >>"},
        ),
    )

    # 14. Combining marks via /ToUnicode
    comb_cmap = (
        b"/CIDInit /ProcSet findresource begin 12 dict begin begincmap\n"
        b"1 begincodespacerange <00> <FF> endcodespacerange\n"
        b"2 beginbfchar <41> <0065> <42> <0301> endbfchar\n"
        b"endcmap\n"
    )
    comb_font = b"<< /Type /Font /Subtype /Type1 /BaseFont /Custom /ToUnicode 6 0 R >>"
    check_case("combining_marks", _build_simple_pdf(b"BT /F1 12 Tf 72 720 Td <4142> Tj ET", font_dict=comb_font, extra_objs={6: make_stream_obj(comb_cmap)}))

    # 15. 17-step /Filter chain (must reject cleanly or handle without crash/C0/invalid UTF-8)
    data = b"BT /F1 12 Tf 72 720 Td (Chain17) Tj ET"
    for _ in range(17):
        data = zlib.compress(data)
    filters = " ".join(["/FlateDecode"] * 17)
    chain_objs = {
        1: b"<< /Type /Catalog /Pages 2 0 R >>",
        2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >>",
        3: b"<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>",
        4: make_stream_obj(data, f"/Filter [{filters}]"),
        5: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    }
    check_case("filter_chain_17", assemble_standard_xref_pdf(chain_objs, root_num=1), allow_classified_err=True)

    return ran, failures


def main() -> int:
    parser = argparse.ArgumentParser(description="Structured PDF differential property tester for skive.")
    parser.add_argument("--skive", default="./zig-out/bin/skive", help="Path to skive CLI binary")
    parser.add_argument("--lean-vectors-dir", default="", help="Directory containing Lean JSON vector outputs")
    parser.add_argument("--cases", type=int, default=80, help="Number of seeded combinator PDFs to test")
    parser.add_argument("--seed", type=int, default=20261218, help="PRNG seed for combinator generation")
    args = parser.parse_args()

    ensure_tools_on_path()
    skive_path = Path(args.skive).resolve()
    if not skive_path.is_file() or not os.access(skive_path, os.X_OK):
        print(f"error: skive binary not found or not executable: {skive_path}", file=sys.stderr)
        return 2

    repo_root = Path(__file__).resolve().parent.parent

    with tempfile.TemporaryDirectory(prefix="skive-diff-prop-") as tmp:
        tmpdir = Path(tmp)
        if args.lean_vectors_dir:
            vec_dir = Path(args.lean_vectors_dir).resolve()
        else:
            vec_dir = tmpdir / "lean_vectors"
            vec_dir.mkdir(parents=True, exist_ok=True)
            generate_lean_vectors_fallback(repo_root, vec_dir)

        for req in ("Rotation.json", "Intervals.json", "CryptoParams.json", "GroundedSpan.json"):
            if not (vec_dir / req).is_file():
                print(f"error: missing Lean vector file {vec_dir / req}", file=sys.stderr)
                return 2

        total_ran = 0
        all_failures: List[CheckFailure] = []

        suites = [
            ("Lean/Rotation", lambda: run_lean_rotation_suite(str(skive_path), vec_dir, tmpdir)),
            ("Lean/Intervals", lambda: run_lean_intervals_suite(str(skive_path), vec_dir, tmpdir)),
            ("Lean/CryptoParams", lambda: run_lean_crypto_suite(str(skive_path), vec_dir, tmpdir)),
            ("Lean/GroundedSpan", lambda: run_lean_grounded_span_suite(str(skive_path), vec_dir, tmpdir)),
            ("Combinator", lambda: run_combinator_suite(str(skive_path), args.cases, args.seed, tmpdir)),
            ("EdgeRegressions", lambda: run_encoding_and_edge_regression_suite(str(skive_path), tmpdir)),
        ]

        print(f"[diff-prop-test] skive={skive_path} cases={args.cases} seed={args.seed}")
        for sname, fn in suites:
            ran, fails = fn()
            total_ran += ran
            all_failures.extend(fails)
            status = "PASS" if not fails else f"FAIL ({len(fails)}/{ran} failed)"
            print(f"  - {sname:<20} {ran:>3} cases -> {status}")

        if all_failures:
            print(f"\n[diff-prop-test] FAILED: {len(all_failures)} failure(s) across {total_ran} cases:", file=sys.stderr)
            for f in all_failures[:25]:
                print(f"  * [{f.suite}] {f.case_id}: {f.reason}", file=sys.stderr)
            if len(all_failures) > 25:
                print(f"  ... and {len(all_failures) - 25} more failure(s)", file=sys.stderr)
            return 1

        print(f"\n[diff-prop-test] ALL {total_ran} DIFFERENTIAL & FORMAL-VECTOR CHECKS PASSED!")
        return 0


if __name__ == "__main__":
    sys.exit(main())
