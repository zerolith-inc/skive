#!/usr/bin/env python3
"""Idempotent PDF benchmark corpus fetcher and manifest generator for skive.

Uses Python 3 stdlib plus system curl, aws, git, unzip, and pdfinfo (zero pip deps).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import csv
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.parse
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CONFIG = REPO_ROOT / "bench" / "corpus-sources.json"
DEFAULT_CORPUS_DIR = REPO_ROOT / "bench" / "corpus"
MANIFEST_HEADER = "sha256\trel_path\tbytes\tsource\tcategory\tpages\n"
MARKER_FILENAME = ".fetch-complete.json"
PROBE_CACHE_FILENAME = ".probe-cache.json"

PAGES_RE = re.compile(r"^Pages:\s+(\d+)\s*$", re.MULTILINE)
ENCRYPTED_YES_RE = re.compile(r"^Encrypted:\s+yes\b", re.MULTILINE | re.IGNORECASE)


@dataclass(frozen=True)
class ProbeResult:
    pages: int
    encrypted_empty_pw: bool
    probe_error: bool


@dataclass(frozen=True)
class ManifestEntry:
    sha256: str
    rel_path: str
    size_bytes: int
    source: str
    category: str
    pages: int
    fast_eligible: bool
    pin_in_fast: bool


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


def run_cmd(cmd: list[str], cwd: Path | None = None, timeout: float | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        timeout=timeout,
        capture_output=True,
        text=True,
    )


def download_url(url: str, dest: Path, s3_uri: str | None = None) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(f".{dest.name}.tmp.{os.getpid()}")
    if tmp.exists():
        tmp.unlink()

    if s3_uri and shutil.which("aws"):
        res = run_cmd(["aws", "s3", "cp", "--no-sign-request", "--only-show-errors", s3_uri, str(tmp)])
        if res.returncode == 0 and tmp.is_file() and tmp.stat().st_size > 0:
            os.replace(tmp, dest)
            return
        if tmp.exists():
            tmp.unlink()

    res = run_cmd(
        [
            "curl",
            "-fsSL",
            "--retry",
            "3",
            "--retry-delay",
            "2",
            "--connect-timeout",
            "20",
            "-o",
            str(tmp),
            url,
        ]
    )
    if res.returncode != 0:
        if tmp.exists():
            tmp.unlink()
        raise RuntimeError(f"Failed to download {url}: {res.stderr.strip()}")
    os.replace(tmp, dest)


def source_extensions(source: dict[str, Any]) -> tuple[str, ...]:
    exts = source.get("extensions") or [".pdf"]
    return tuple(e.lower() for e in exts)


def safe_extract_zip_files(
    zip_path: Path,
    dest_dir: Path,
    extensions: tuple[str, ...] = (".pdf",),
) -> dict[str, dict[str, int | str]]:
    """Extract matching entries from zip_path into dest_dir, rejecting path traversal.

    Returns a mapping of posix relative path -> {"bytes": int, "sha256": str}.
    """
    dest_dir.mkdir(parents=True, exist_ok=True)
    dest_resolved = dest_dir.resolve()
    extracted: dict[str, dict[str, int | str]] = {}

    with zipfile.ZipFile(zip_path, "r") as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            raw_name = info.filename.replace("\\", "/")
            if not raw_name.lower().endswith(extensions):
                continue
            # Reject absolute paths or parent traversal components
            parts = [p for p in raw_name.split("/") if p not in ("", ".")]
            if raw_name.startswith("/") or ".." in parts or not parts:
                continue
            target = (dest_dir / Path(*parts)).resolve()
            try:
                rel_path = target.relative_to(dest_resolved).as_posix()
            except ValueError:
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            h = hashlib.sha256()
            size_bytes = 0
            with zf.open(info, "r") as src_fh, target.open("wb") as dst_fh:
                while True:
                    chunk = src_fh.read(1024 * 1024)
                    if not chunk:
                        break
                    dst_fh.write(chunk)
                    h.update(chunk)
                    size_bytes += len(chunk)
            extracted[rel_path] = {"bytes": size_bytes, "sha256": h.hexdigest()}
    return extracted


def verify_extracted_zip_files(
    src_dir: Path,
    marker: Any,
    archive_sha: str,
    extensions: tuple[str, ...],
    workers: int = 1,
) -> bool:
    """Verify marker metadata and every extracted file's existence, size, and SHA-256."""
    if not isinstance(marker, dict):
        return False
    if marker.get("archive_sha256") != archive_sha or marker.get("extensions") != list(extensions):
        return False
    files = marker.get("files")
    if not isinstance(files, dict):
        return False

    src_resolved = src_dir.resolve()
    to_hash: list[tuple[Path, str]] = []
    for rel_path, meta in files.items():
        if not isinstance(rel_path, str) or not rel_path or not isinstance(meta, dict):
            return False
        expected_bytes = meta.get("bytes")
        expected_sha = meta.get("sha256")
        if type(expected_bytes) is not int or expected_bytes < 0 or not isinstance(expected_sha, str):
            return False
        raw_target = src_dir / rel_path
        if raw_target.is_symlink():
            return False
        target = raw_target.resolve()
        try:
            target.relative_to(src_resolved)
        except ValueError:
            return False
        if not target.is_file():
            return False
        try:
            if target.stat().st_size != expected_bytes:
                return False
        except OSError:
            return False
        to_hash.append((target, expected_sha))

    actual_visible = {p.relative_to(src_dir).as_posix() for p in collect_source_files(src_dir, extensions=extensions)}
    if not actual_visible.issubset(files.keys()):
        return False

    def hash_matches(item: tuple[Path, str]) -> bool:
        path, expected_sha = item
        try:
            return sha256_file(path) == expected_sha
        except OSError:
            return False

    if workers > 1 and len(to_hash) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            return all(pool.map(hash_matches, to_hash))
    return all(hash_matches(item) for item in to_hash)


def extract_single_zip_member(zip_path: Path, member: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(f".{dest.name}.tmp.{os.getpid()}")
    with zipfile.ZipFile(zip_path, "r") as zf:
        with zf.open(member, "r") as src_fh, tmp.open("wb") as dst_fh:
            shutil.copyfileobj(src_fh, dst_fh, length=1024 * 1024)
    os.replace(tmp, dest)


def fetch_http_files(source: dict[str, Any], corpus_dir: Path) -> dict[str, str]:
    """Fetch individual HTTP files (with optional zip archive_member extraction).

    Returns mapping of rel_path -> explicit category.
    """
    src_id = source["id"]
    src_dir = corpus_dir / "sources" / src_id
    src_dir.mkdir(parents=True, exist_ok=True)
    archives_dir = corpus_dir / "archives"
    explicit_categories: dict[str, str] = {}

    for item in source["files"]:
        dest = src_dir / item["name"]
        expected_sha = item.get("sha256")
        if item.get("category"):
            explicit_categories[dest.relative_to(corpus_dir).as_posix()] = item["category"]

        needs_fetch = True
        if dest.is_file() and dest.stat().st_size > 0:
            if expected_sha:
                actual = sha256_file(dest)
                if actual == expected_sha:
                    needs_fetch = False
            else:
                needs_fetch = False

        if not needs_fetch:
            continue

        member = item.get("archive_member")
        if member:
            archive_name = f"{src_id}-{Path(urllib.parse.urlparse(item['url']).path).name}"
            archive_path = archives_dir / archive_name
            if not archive_path.is_file() or archive_path.stat().st_size == 0:
                download_url(item["url"], archive_path)
            extract_single_zip_member(archive_path, member, dest)
        else:
            download_url(item["url"], dest)

        if expected_sha:
            actual = sha256_file(dest)
            if actual != expected_sha:
                dest.unlink(missing_ok=True)
                raise RuntimeError(
                    f"SHA-256 mismatch for {src_id}/{item['name']}: expected {expected_sha}, got {actual}"
                )

    return explicit_categories


def fetch_zip_source(source: dict[str, Any], corpus_dir: Path, workers: int = 1) -> set[str]:
    """Fetch and extract a zip archive source. Returns set of .jp PDF filenames if provenance CSV exists."""
    src_id = source["id"]
    src_dir = corpus_dir / "sources" / src_id
    archives_dir = corpus_dir / "archives"
    archive_path = archives_dir / source["archive_name"]
    expected_sha = source.get("sha256")
    marker_path = src_dir / MARKER_FILENAME

    need_download = True
    if archive_path.is_file() and archive_path.stat().st_size > 0:
        if expected_sha:
            if sha256_file(archive_path) == expected_sha:
                need_download = False
        else:
            need_download = False

    if need_download:
        download_url(source["url"], archive_path, s3_uri=source.get("s3_uri"))
        if expected_sha:
            actual = sha256_file(archive_path)
            if actual != expected_sha:
                archive_path.unlink(missing_ok=True)
                raise RuntimeError(
                    f"SHA-256 mismatch for archive {archive_path.name}: expected {expected_sha}, got {actual}"
                )

    archive_sha = expected_sha if expected_sha else sha256_file(archive_path)
    extensions = source_extensions(source)

    need_extract = True
    if marker_path.is_file():
        try:
            marker = json.loads(marker_path.read_text(encoding="utf-8"))
            if verify_extracted_zip_files(src_dir, marker, archive_sha, extensions, workers=workers):
                need_extract = False
        except (OSError, json.JSONDecodeError):
            need_extract = True

    if need_extract:
        tmp_dir = src_dir.with_name(f".{src_dir.name}.tmp.{os.getpid()}")
        shutil.rmtree(tmp_dir, ignore_errors=True)
        extracted_files = safe_extract_zip_files(archive_path, tmp_dir, extensions=extensions)
        atomic_write_text(
            tmp_dir / MARKER_FILENAME,
            json.dumps(
                {
                    "archive_sha256": archive_sha,
                    "extensions": list(extensions),
                    "files": extracted_files,
                },
                indent=2,
                sort_keys=True,
            ),
        )
        if src_dir.exists():
            shutil.rmtree(src_dir)
        os.replace(tmp_dir, src_dir)

    jp_filenames: set[str] = set()
    prov_url = source.get("provenance_url")
    if prov_url:
        prov_path = archives_dir / f"{src_id}-provenance.csv"
        if not prov_path.is_file() or prov_path.stat().st_size == 0:
            download_url(prov_url, prov_path, s3_uri=source.get("provenance_s3_uri"))
        jp_filenames = parse_jp_provenance(prov_path)
    return jp_filenames


def parse_jp_provenance(csv_path: Path) -> set[str]:
    """Return PDF basenames whose provenance URL host ends with .jp."""
    jp_names: set[str] = set()
    try:
        with csv_path.open("r", encoding="utf-8", errors="replace", newline="") as fh:
            reader = csv.DictReader(fh)
            for row in reader:
                url = (row.get("url") or row.get("URL") or "").strip()
                fname = (
                    row.get("file_name")
                    or row.get("filename")
                    or row.get("name")
                    or row.get("pdf_name")
                    or ""
                ).strip()
                if not url or not fname:
                    continue
                host = (urllib.parse.urlparse(url).hostname or "").lower()
                if host.endswith(".jp"):
                    jp_names.add(Path(fname).name)
    except OSError:
        return jp_names
    return jp_names


def fetch_git_source(source: dict[str, Any], corpus_dir: Path) -> None:
    """Idempotently shallow-clone a git repo (full or sparse checkout)."""
    src_id = source["id"]
    src_dir = corpus_dir / "sources" / src_id
    marker_path = src_dir / MARKER_FILENAME
    expected_marker = {
        "url": source["url"],
        "branch": source["branch"],
        "sparse_paths": source.get("sparse_paths", []),
    }

    if marker_path.is_file() and (src_dir / ".git").exists():
        try:
            current = json.loads(marker_path.read_text(encoding="utf-8"))
            if current == expected_marker:
                return
        except json.JSONDecodeError:
            pass

    tmp_dir = src_dir.with_name(f".{src_dir.name}.tmp.{os.getpid()}")
    shutil.rmtree(tmp_dir, ignore_errors=True)
    tmp_dir.parent.mkdir(parents=True, exist_ok=True)

    sparse_paths = source.get("sparse_paths", [])
    is_local = Path(source["url"]).exists()
    cmd = ["git", "clone", "--depth", "1", "--branch", source["branch"]]
    if sparse_paths:
        if not is_local:
            cmd.append("--filter=blob:none")
        cmd.append("--sparse")
    cmd.extend([source["url"], str(tmp_dir)])

    res = run_cmd(cmd)
    if res.returncode != 0:
        shutil.rmtree(tmp_dir, ignore_errors=True)
        raise RuntimeError(f"git clone failed for {src_id}: {res.stderr.strip()}")

    if sparse_paths:
        res_sparse = run_cmd(["git", "sparse-checkout", "set", "--no-cone", *sparse_paths], cwd=tmp_dir)
        if res_sparse.returncode != 0:
            # Fallback to default cone mode if --no-cone is rejected
            res_sparse = run_cmd(["git", "sparse-checkout", "set", *sparse_paths], cwd=tmp_dir)
            if res_sparse.returncode != 0:
                shutil.rmtree(tmp_dir, ignore_errors=True)
                raise RuntimeError(f"git sparse-checkout failed for {src_id}: {res_sparse.stderr.strip()}")

    atomic_write_text(tmp_dir / MARKER_FILENAME, json.dumps(expected_marker, indent=2))
    if src_dir.exists():
        shutil.rmtree(src_dir)
    os.replace(tmp_dir, src_dir)


def probe_pdf(path: Path, timeout_sec: float) -> ProbeResult:
    """Run pdfinfo with strict timeout; never raises on malformed or hanging PDFs."""
    try:
        res = subprocess.run(
            ["pdfinfo", str(path)],
            timeout=timeout_sec,
            capture_output=True,
            text=True,
            errors="replace",
        )
    except (subprocess.TimeoutExpired, OSError):
        return ProbeResult(pages=-1, encrypted_empty_pw=False, probe_error=True)

    if res.returncode != 0:
        return ProbeResult(pages=-1, encrypted_empty_pw=False, probe_error=True)

    m_pages = PAGES_RE.search(res.stdout)
    pages = int(m_pages.group(1)) if m_pages else -1
    encrypted_empty_pw = bool(ENCRYPTED_YES_RE.search(res.stdout))
    return ProbeResult(pages=pages, encrypted_empty_pw=encrypted_empty_pw, probe_error=False)


def classify_pdf(
    rel_path: str,
    source_cfg: dict[str, Any],
    probe: ProbeResult,
    explicit_category: str | None,
    jp_filenames: set[str],
) -> str:
    """Assign a deterministic category to a PDF from explicit tags, probe signals, and path rules."""
    if explicit_category:
        return explicit_category

    name = Path(rel_path).name
    lower_path = rel_path.lower()
    lower_name = name.lower()
    default_cat = source_cfg["default_category"]

    if name in jp_filenames:
        return "japanese_cjk_vertical"

    if default_cat == "malformed_fuzz":
        return "malformed_fuzz"

    if probe.pages >= 200:
        return "large_200_plus_pages"

    if probe.encrypted_empty_pw:
        return "empty_password_encrypted"

    if any(k in lower_name for k in ("fuzz", "bad-", "bad_", "damaged", "corrupt", "malformed", "broken", "cycle", "loop", "crash", "hang")):
        return "malformed_fuzz"

    if any(k in lower_path for k in ("cjk", "vertical", "japan", "jpn", "tounicode", "cidfont", "shiftjis", "soumu", "edinet")):
        return "japanese_cjk_vertical"

    if any(k in lower_name for k in ("objstm", "xref", "hybrid", "incremental", "lineariz", "compacted", "offset start")):
        return "objstm_hybrid_xref"

    if any(k in lower_name for k in ("scan", "jbig2", "ccitt", "fax", "bilevel", "ocr", "outlined_text", "type3")):
        return "scanned_outlined"

    if any(k in lower_name for k in ("invoice", "form", "acroform", "xfa", "receipt", "tax")):
        return "invoice_forms"

    if any(k in lower_name for k in ("table", "financial", "budget", "balance", "campaign_donors", "voting_record", "12s0324", "eu-0")):
        return "financial_tables"

    if any(k in lower_name for k in ("multicolumn", "two_col", "2col", "tracemonkey", "arxiv")):
        return "two_column_papers"

    if probe.probe_error and default_cat in ("spec_compliance", "objstm_hybrid_xref"):
        return "malformed_fuzz"

    return default_cat


def collect_source_files(source_dir: Path, extensions: tuple[str, ...] = (".pdf",)) -> list[Path]:
    matched: list[Path] = []
    if not source_dir.exists():
        return matched
    for root, dirs, files in os.walk(source_dir):
        dirs[:] = sorted(d for d in dirs if d != ".git" and not d.startswith("."))
        for fname in sorted(files):
            if fname.lower().endswith(extensions):
                matched.append(Path(root) / fname)
    return matched


def load_probe_cache(cache_path: Path) -> dict[str, dict[str, Any]]:
    if not cache_path.is_file():
        return {}
    try:
        data = json.loads(cache_path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            return data
    except (OSError, json.JSONDecodeError):
        pass
    return {}


def build_entries(
    active_sources: list[dict[str, Any]],
    corpus_dir: Path,
    explicit_categories: dict[str, str],
    jp_filenames_by_source: dict[str, set[str]],
    probe_timeout: float,
    workers: int,
) -> list[ManifestEntry]:
    cache_path = corpus_dir / PROBE_CACHE_FILENAME
    probe_cache = load_probe_cache(cache_path)

    file_jobs: list[tuple[Path, dict[str, Any]]] = []
    for src in active_sources:
        src_dir = corpus_dir / "sources" / src["id"]
        for pdf_path in collect_source_files(src_dir, extensions=source_extensions(src)):
            file_jobs.append((pdf_path, src))

    def process_one(job: tuple[Path, dict[str, Any]]) -> tuple[ManifestEntry, tuple[str, dict[str, Any]]]:
        pdf_path, src = job
        rel_path = pdf_path.relative_to(corpus_dir).as_posix()
        size_bytes = pdf_path.stat().st_size
        digest = sha256_file(pdf_path)

        cached = probe_cache.get(digest)
        if cached is not None and cached.get("probe_timeout") == probe_timeout:
            probe = ProbeResult(
                pages=int(cached["pages"]),
                encrypted_empty_pw=bool(cached["encrypted_empty_pw"]),
                probe_error=bool(cached["probe_error"]),
            )
        else:
            probe = probe_pdf(pdf_path, probe_timeout)

        cat = classify_pdf(
            rel_path=rel_path,
            source_cfg=src,
            probe=probe,
            explicit_category=explicit_categories.get(rel_path),
            jp_filenames=jp_filenames_by_source.get(src["id"], set()),
        )
        entry = ManifestEntry(
            sha256=digest,
            rel_path=rel_path,
            size_bytes=size_bytes,
            source=src["id"],
            category=cat,
            pages=probe.pages,
            fast_eligible="fast" in src["tiers"],
            pin_in_fast=bool(src.get("pin_in_fast", False)),
        )
        cache_item = {
            "pages": probe.pages,
            "encrypted_empty_pw": probe.encrypted_empty_pw,
            "probe_error": probe.probe_error,
            "probe_timeout": probe_timeout,
        }
        return entry, (digest, cache_item)

    raw_entries: list[ManifestEntry] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        for entry, (digest, cache_item) in pool.map(process_one, file_jobs):
            raw_entries.append(entry)
            probe_cache[digest] = cache_item

    atomic_write_text(cache_path, json.dumps(probe_cache, sort_keys=True))

    # Deduplicate deterministically by sha256, preferring pinned / fast-eligible / earlier source order
    source_order = {src["id"]: idx for idx, src in enumerate(active_sources)}
    raw_entries.sort(
        key=lambda e: (
            0 if e.pin_in_fast else 1,
            0 if e.fast_eligible else 1,
            source_order.get(e.source, 999),
            e.rel_path,
        )
    )
    seen_sha: set[str] = set()
    deduped: list[ManifestEntry] = []
    for e in raw_entries:
        if e.sha256 in seen_sha:
            continue
        seen_sha.add(e.sha256)
        deduped.append(e)
    return deduped


def select_fast_entries(
    entries: list[ManifestEntry],
    cfg: dict[str, Any],
) -> list[ManifestEntry]:
    """Deterministically stratify fast-tier PDFs covering all required categories within target bounds."""
    required_cats: list[str] = list(cfg["required_categories"])
    quotas: dict[str, int] = dict(cfg.get("fast_category_quotas", {}))
    target_min = int(cfg.get("fast_target_min", 200))
    target_max = int(cfg.get("fast_target_max", 250))

    fast_pool = [e for e in entries if e.fast_eligible]
    selected: dict[str, ManifestEntry] = {}
    cat_counts: dict[str, int] = {c: 0 for c in required_cats}

    def add_entry(e: ManifestEntry) -> None:
        if e.sha256 in selected:
            return
        selected[e.sha256] = e
        cat_counts[e.category] = cat_counts.get(e.category, 0) + 1

    # 1. Include pinned Tier 0 baseline files first
    for e in sorted((x for x in fast_pool if x.pin_in_fast), key=lambda x: x.rel_path):
        add_entry(e)

    # 2. Fill each required category up to its configured quota
    by_cat: dict[str, list[ManifestEntry]] = {c: [] for c in required_cats}
    for e in sorted(fast_pool, key=lambda x: x.rel_path):
        if e.category in by_cat and e.sha256 not in selected:
            by_cat[e.category].append(e)

    for cat in required_cats:
        quota = quotas.get(cat, 20)
        for e in by_cat[cat]:
            if cat_counts.get(cat, 0) >= quota:
                break
            add_entry(e)

    # 3. Top up round-robin across required categories until target_min is reached
    if len(selected) < target_min:
        progress = True
        while len(selected) < target_min and progress:
            progress = False
            for cat in required_cats:
                if len(selected) >= target_min:
                    break
                for e in by_cat[cat]:
                    if e.sha256 not in selected:
                        add_entry(e)
                        progress = True
                        break

    # 4. If still under target_min, top up from remaining fast_pool (spec_compliance/wild_general)
    if len(selected) < target_min:
        for e in sorted(fast_pool, key=lambda x: x.rel_path):
            if len(selected) >= target_min:
                break
            add_entry(e)

    # 5. Enforce target_max cap by trimming non-pinned entries from the largest categories (keeping >= 1 per category)
    if len(selected) > target_max:
        while len(selected) > target_max:
            removable_cats = sorted(
                (
                    (cat_counts[c], c)
                    for c in cat_counts
                    if cat_counts[c] > 1
                    and any(not x.pin_in_fast and x.category == c for x in selected.values())
                ),
                reverse=True,
            )
            if not removable_cats:
                break
            _, drop_cat = removable_cats[0]
            candidates = sorted(
                (x for x in selected.values() if not x.pin_in_fast and x.category == drop_cat),
                key=lambda x: x.rel_path,
                reverse=True,
            )
            victim = candidates[0]
            del selected[victim.sha256]
            cat_counts[drop_cat] -= 1

    return sorted(selected.values(), key=lambda x: x.rel_path)


def write_manifest(path: Path, entries: list[ManifestEntry]) -> None:
    lines = [MANIFEST_HEADER]
    for e in sorted(entries, key=lambda x: x.rel_path):
        lines.append(f"{e.sha256}\t{e.rel_path}\t{e.size_bytes}\t{e.source}\t{e.category}\t{e.pages}\n")
    atomic_write_text(path, "".join(lines))


def summarize_manifest(label: str, entries: list[ManifestEntry]) -> str:
    total_bytes = sum(e.size_bytes for e in entries)
    cats: dict[str, int] = {}
    for e in entries:
        cats[e.category] = cats.get(e.category, 0) + 1
    cat_str = ", ".join(f"{k}={v}" for k, v in sorted(cats.items()))
    return f"{label}: {len(entries)} PDFs ({total_bytes / (1024 * 1024):.1f} MiB) [{cat_str}]"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Fetch and verify skive PDF benchmark corpora.")
    parser.add_argument(
        "--tier",
        choices=("fast", "full"),
        default="fast",
        help="Corpus tier to fetch: fast (Tier 0 + ~200-250 stratified PDFs) or full (3,000+ PDFs).",
    )
    parser.add_argument(
        "--corpus-dir",
        type=Path,
        default=DEFAULT_CORPUS_DIR,
        help=f"Target corpus directory (default: {DEFAULT_CORPUS_DIR}).",
    )
    parser.add_argument(
        "--config",
        type=Path,
        default=DEFAULT_CONFIG,
        help=f"Path to corpus-sources.json (default: {DEFAULT_CONFIG}).",
    )
    parser.add_argument(
        "--probe-timeout",
        type=float,
        default=3.0,
        help="Per-file pdfinfo timeout in seconds (default: 3.0).",
    )
    parser.add_argument(
        "--workers",
        type=int,
        default=min(16, os.cpu_count() or 4),
        help="Parallel worker threads for hashing and pdfinfo probing.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    cfg = json.loads(args.config.read_text(encoding="utf-8"))
    corpus_dir: Path = args.corpus_dir.resolve()
    corpus_dir.mkdir(parents=True, exist_ok=True)

    active_sources = [s for s in cfg["sources"] if args.tier in s["tiers"]]
    explicit_categories: dict[str, str] = {}
    jp_filenames_by_source: dict[str, set[str]] = {}

    for src in active_sources:
        stype = src["type"]
        print(f"[fetch] {src['id']} ({stype})...", flush=True)
        if stype == "http_files":
            explicit_categories.update(fetch_http_files(src, corpus_dir))
        elif stype in ("http_zip", "s3_or_http_zip"):
            jp_filenames_by_source[src["id"]] = fetch_zip_source(src, corpus_dir, workers=args.workers)
        elif stype in ("git_repo", "git_sparse"):
            fetch_git_source(src, corpus_dir)
        else:
            raise ValueError(f"Unsupported source type: {stype}")

    print(f"[verify] hashing and probing PDFs with {args.workers} workers...", flush=True)
    all_entries = build_entries(
        active_sources=active_sources,
        corpus_dir=corpus_dir,
        explicit_categories=explicit_categories,
        jp_filenames_by_source=jp_filenames_by_source,
        probe_timeout=args.probe_timeout,
        workers=args.workers,
    )

    fast_entries = select_fast_entries(all_entries, cfg)
    fast_manifest_path = corpus_dir / "manifest-fast.tsv"
    write_manifest(fast_manifest_path, fast_entries)
    print(summarize_manifest("manifest-fast.tsv", fast_entries), flush=True)

    if args.tier == "full":
        full_manifest_path = corpus_dir / "manifest-full.tsv"
        write_manifest(full_manifest_path, all_entries)
        print(summarize_manifest("manifest-full.tsv", all_entries), flush=True)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
