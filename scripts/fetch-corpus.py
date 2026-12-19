#!/usr/bin/env python3
"""Idempotent PDF benchmark corpus fetcher and manifest generator for skive.

Uses Python 3 stdlib plus system curl, aws, git, unzip, and pdfinfo (zero pip deps).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import csv
import gzip
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CONFIG = REPO_ROOT / "bench" / "corpus-sources.json"
DEFAULT_CORPUS_DIR = REPO_ROOT / "bench" / "corpus"
MANIFEST_HEADER = "sha256\trel_path\tbytes\tsource\tcategory\tpages\n"
MARKER_FILENAME = ".fetch-complete.json"
PROBE_CACHE_FILENAME = ".probe-cache.json"
HTTP_USER_AGENT = "SkiveCorpusFetcher/0.1 (Zerolith Inc; research@zerolith.co)"

PAGES_RE = re.compile(r"^Pages:\s+(\d+)\s*$", re.MULTILINE)
ENCRYPTED_YES_RE = re.compile(r"^Encrypted:\s+yes\b", re.MULTILINE | re.IGNORECASE)

JAPANESE_TLDS = (".jp",)
NON_LATIN_TLDS = (
    ".cn", ".tw", ".hk", ".mo",
    ".kr",
    ".sa", ".ae", ".eg", ".ir", ".qa", ".kw", ".jo", ".ma", ".tn", ".dz", ".iq", ".pk",
    ".il",
    ".in", ".bd", ".lk", ".np",
    ".th", ".vn", ".kh", ".mm", ".la",
    ".ru", ".ua", ".bg", ".rs", ".by", ".kz", ".gr", ".mk", ".am", ".ge",
)

JAPANESE_LANG_CODES = frozenset({"jpn", "ja", "ja-jp"})
NON_LATIN_LANG_CODES = frozenset({
    "zho", "zho-simp", "zho-trad", "zh", "zh-cn", "zh-tw", "zh-hk", "cmn", "yue",
    "kor", "ko", "ko-kr",
    "ara", "ar", "fas", "fa", "per", "urd", "ur", "pus", "snd", "uig",
    "heb", "he", "yid",
    "hin", "hi", "ben", "bn", "tam", "ta", "tel", "te", "mar", "mr", "guj", "gu",
    "kan", "kn", "mal", "ml", "pan", "pa", "ori", "or", "asm", "as", "nep", "ne",
    "sin", "si", "san", "sa",
    "tha", "th", "khm", "km", "mya", "my", "lao", "lo", "vie", "vi", "bod", "bo",
    "rus", "ru", "ukr", "uk", "bul", "bg", "srp", "sr", "bel", "be", "mkd", "mk",
    "ell", "el", "grc", "hye", "hy", "kat", "ka", "mon", "mn", "kaz", "kk",
})

# Token-boundary regexes so short codes don't match English words like "paper"/"summary"/"benchmark"
JAPANESE_PATH_RE = re.compile(
    r"(?:^|[^a-z0-9])(cjk|vertical|japan|japanese|jpn|tounicode|cidfont|shiftjis|soumu|edinet|kampo|adobe-japan\d*)(?:[^a-z0-9]|$)",
    re.IGNORECASE,
)
MULTILINGUAL_NON_LATIN_PATH_RE = re.compile(
    r"(?:^|[^a-z0-9])(zho|zho-simp|zho-trad|cns1|gb1|chinese|adobe-gb\d*|adobe-cns\d*|"
    r"kor|korea|korean|hangul|hancom|adobe-kr\d*|adobe-korea\d*|"
    r"ara|arabic|bidi|right_to_left|rtl|persian|farsi|urdu|"
    r"heb|hebrew|"
    r"hin|hindi|ben|bengali|tam|tamil|tel|telugu|mar|marathi|guj|gujarati|kan|kannada|mal|malayalam|pan|punjabi|deva|devanagari|indic|"
    r"tha|thai|khm|khmer|mya|myanmar|burmese|lao|vie|vietnamese|"
    r"rus|russian|ukr|ukrainian|bul|bulgarian|srp|serbian|bel|belarusian|ell|greek|cyrillic|non_latin|non-latin|multilingual)(?:[^a-z0-9]|$)",
    re.IGNORECASE,
)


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
            "-A",
            HTTP_USER_AGENT,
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


def resolve_safe_dest(base_dir: Path, raw_name: str) -> Path:
    """Resolve raw_name strictly inside base_dir, rejecting absolute paths, '..', or escaping symlinks."""
    norm = raw_name.replace("\\", "/").strip()
    parts = [part for part in norm.split("/") if part not in ("", ".")]
    if not norm or norm.startswith("/") or ".." in parts or not parts:
        raise ValueError(f"Unsafe relative path rejected: {raw_name!r}")
    base_resolved = base_dir.resolve()
    candidate = base_dir.joinpath(*parts)
    if candidate.is_symlink():
        raise ValueError(f"Symlink target rejected: {raw_name!r}")
    resolved = candidate.resolve()
    try:
        resolved.relative_to(base_resolved)
    except ValueError as exc:
        raise ValueError(f"Path escapes base directory: {raw_name!r}") from exc
    return resolved


def fetch_http_files(source: dict[str, Any], corpus_dir: Path) -> dict[str, str]:
    """Fetch individual HTTP files (with optional zip archive_member extraction).

    Returns mapping of rel_path -> explicit category.
    """
    src_id = source["id"]
    src_dir = corpus_dir / "sources" / src_id
    src_dir.mkdir(parents=True, exist_ok=True)
    archives_dir = corpus_dir / "archives"
    explicit_categories: dict[str, str] = {}

    corpus_resolved = corpus_dir.resolve()
    for item in source["files"]:
        dest = resolve_safe_dest(src_dir, item["name"])
        expected_sha = item.get("sha256")
        if item.get("category"):
            explicit_categories[dest.relative_to(corpus_resolved).as_posix()] = item["category"]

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


def fetch_zip_source(source: dict[str, Any], corpus_dir: Path, workers: int = 1) -> dict[str, str]:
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

    lang_categories: dict[str, str] = {}
    prov_url = source.get("provenance_url")
    if prov_url:
        prov_path = archives_dir / f"{src_id}-provenance.csv"
        if not prov_path.is_file() or prov_path.stat().st_size == 0:
            download_url(prov_url, prov_path, s3_uri=source.get("provenance_s3_uri"))
        lang_categories.update(parse_provenance_languages(prov_path))
    tika_url = source.get("tika_url")
    if tika_url:
        tika_suffix = ".csv.gz" if urllib.parse.urlparse(tika_url).path.endswith(".gz") else ".csv"
        tika_path = archives_dir / f"{src_id}-tika{tika_suffix}"
        if not tika_path.is_file() or tika_path.stat().st_size == 0:
            download_url(tika_url, tika_path, s3_uri=source.get("tika_s3_uri"))
        # Tika language detection overrides TLD heuristics when present
        lang_categories.update(parse_tika_languages(tika_path))
    return lang_categories


def classify_language_code(raw_code: str) -> str | None:
    """Map a Tika / ISO language tag to a corpus category, ignoring romanized (*-rom) tags."""
    if not raw_code:
        return None
    for part in re.split(r"[,;\s]+", raw_code.strip().lower()):
        if not part or part.endswith("-rom") or part.endswith("_rom"):
            continue
        if part in JAPANESE_LANG_CODES:
            return "japanese_cjk_vertical"
        if part in NON_LATIN_LANG_CODES:
            return "multilingual_non_latin"
    return None


def parse_provenance_languages(csv_path: Path) -> dict[str, str]:
    """Map PDF basenames to language categories from provenance URL TLDs."""
    lang_map: dict[str, str] = {}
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
                basename = Path(fname).name
                if host.endswith(JAPANESE_TLDS):
                    lang_map[basename] = "japanese_cjk_vertical"
                elif host.endswith(NON_LATIN_TLDS):
                    lang_map[basename] = "multilingual_non_latin"
    except OSError:
        return lang_map
    return lang_map


def parse_tika_languages(csv_path: Path) -> dict[str, str]:
    """Map PDF basenames to language categories from a Digital Corpora Tika metadata CSV (.csv or .csv.gz)."""
    lang_map: dict[str, str] = {}
    opener = gzip.open if csv_path.suffix == ".gz" else open
    try:
        with opener(csv_path, "rt", encoding="utf-8-sig", errors="replace", newline="") as fh:
            reader = csv.DictReader(fh)
            for row in reader:
                fname = (row.get("file_name") or "").strip()
                if not fname:
                    continue
                cat = classify_language_code(row.get("tika_eval_lang") or "")
                if cat:
                    lang_map[Path(fname).name] = cat
    except OSError:
        return lang_map
    return lang_map


def http_range_get(url: str, range_header: str, timeout: float = 60.0) -> tuple[bytes, str]:
    """Perform an HTTP GET with a Range header, requiring 206 Partial Content before reading body."""
    last_err: Exception | None = None
    for attempt in range(3):
        req = urllib.request.Request(
            url,
            headers={
                "User-Agent": HTTP_USER_AGENT,
                "Range": range_header,
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                status = getattr(resp, "status", None) or resp.getcode()
                if status != 206:
                    raise ValueError(
                        f"Server did not honor HTTP Range request for {url} ({range_header}): got HTTP {status}, expected 206"
                    )
                data = resp.read()
                content_range = resp.headers.get("Content-Range", "")
                return data, content_range
        except ValueError as exc:
            raise RuntimeError(str(exc)) from exc
        except urllib.error.HTTPError as exc:
            last_err = exc
            if 400 <= exc.code < 500 and exc.code != 429:
                break
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            last_err = exc
            if attempt == 2:
                break
    raise RuntimeError(f"HTTP Range GET failed for {url} ({range_header}): {last_err}")


def _parse_zip64_extra(extra: bytes, uncomp_size: int, comp_size: int, local_offset: int) -> tuple[int, int, int]:
    """Resolve ZIP64 extended information extra field (header ID 0x0001)."""
    pos = 0
    while pos + 4 <= len(extra):
        header_id, data_size = struct.unpack_from("<HH", extra, pos)
        pos += 4
        if header_id == 0x0001:
            end = pos + data_size
            cur = pos
            if uncomp_size == 0xFFFFFFFF and cur + 8 <= end:
                uncomp_size = struct.unpack_from("<Q", extra, cur)[0]
                cur += 8
            if comp_size == 0xFFFFFFFF and cur + 8 <= end:
                comp_size = struct.unpack_from("<Q", extra, cur)[0]
                cur += 8
            if local_offset == 0xFFFFFFFF and cur + 8 <= end:
                local_offset = struct.unpack_from("<Q", extra, cur)[0]
                cur += 8
            break
        pos += data_size
    return uncomp_size, comp_size, local_offset


def _read_remote_zip_directory(zip_url: str) -> tuple[int, dict[str, tuple[int, int, int, int]]]:
    """Fetch EOCD + Central Directory via 2 HTTP Range requests.

    Returns (total_size, {member_name: (local_header_offset, comp_size, uncomp_size, method)}).
    """
    tail, content_range = http_range_get(zip_url, "bytes=-65558")
    total_size = 0
    m_total = re.search(r"/(\d+)$", content_range)
    if m_total:
        total_size = int(m_total.group(1))
    else:
        total_size = len(tail)

    eocd_idx = tail.rfind(b"PK\x05\x06")
    if eocd_idx < 0 or eocd_idx + 22 > len(tail):
        raise RuntimeError(f"ZIP EOCD not found in tail of {zip_url}")

    cd_size, cd_offset = struct.unpack_from("<II", tail, eocd_idx + 12)
    if cd_size == 0xFFFFFFFF or cd_offset == 0xFFFFFFFF:
        loc_idx = tail.rfind(b"PK\x06\x07", 0, eocd_idx)
        if loc_idx < 0 or loc_idx + 20 > len(tail):
            raise RuntimeError(f"ZIP64 EOCD locator not found in {zip_url}")
        zip64_eocd_offset = struct.unpack_from("<Q", tail, loc_idx + 8)[0]
        z64_buf, _ = http_range_get(zip_url, f"bytes={zip64_eocd_offset}-{zip64_eocd_offset + 55}")
        if len(z64_buf) < 56 or z64_buf[:4] != b"PK\x06\x06":
            raise RuntimeError(f"Invalid ZIP64 EOCD in {zip_url}")
        cd_size, cd_offset = struct.unpack_from("<QQ", z64_buf, 40)

    cd_data, _ = http_range_get(zip_url, f"bytes={cd_offset}-{cd_offset + cd_size - 1}")
    entries: dict[str, tuple[int, int, int, int]] = {}
    pos = 0
    while pos + 46 <= len(cd_data) and cd_data[pos : pos + 4] == b"PK\x01\x02":
        method = struct.unpack_from("<H", cd_data, pos + 10)[0]
        comp_size, uncomp_size, fname_len, extra_len, comment_len = struct.unpack_from("<IIHHH", cd_data, pos + 20)
        local_offset = struct.unpack_from("<I", cd_data, pos + 42)[0]
        name_start = pos + 46
        name_end = name_start + fname_len
        extra_end = name_end + extra_len
        name = cd_data[name_start:name_end].decode("utf-8", errors="replace").replace("\\", "/")
        if 0xFFFFFFFF in (comp_size, uncomp_size, local_offset):
            uncomp_size, comp_size, local_offset = _parse_zip64_extra(
                cd_data[name_end:extra_end], uncomp_size, comp_size, local_offset
            )
        entries[name] = (local_offset, comp_size, uncomp_size, method)
        pos = extra_end + comment_len
    return total_size, entries


def _extract_remote_zip_member(
    zip_url: str,
    total_size: int,
    local_offset: int,
    comp_size: int,
    method: int,
    dest: Path,
    expected_sha: str | None,
) -> None:
    fetch_end = min(total_size - 1, local_offset + 30 + 1024 + comp_size + 1024)
    buf, _ = http_range_get(zip_url, f"bytes={local_offset}-{fetch_end}")
    if len(buf) < 30 or buf[:4] != b"PK\x03\x04":
        raise RuntimeError(f"Invalid local ZIP header at offset {local_offset} in {zip_url}")
    fname_len, extra_len = struct.unpack_from("<HH", buf, 26)
    data_start = 30 + fname_len + extra_len
    data_end = data_start + comp_size
    if data_end > len(buf):
        buf, _ = http_range_get(zip_url, f"bytes={local_offset}-{local_offset + data_end - 1}")
    raw = buf[data_start:data_end]
    if method == 0:
        payload = raw
    elif method == 8:
        payload = zlib.decompress(raw, -zlib.MAX_WBITS)
    else:
        raise RuntimeError(f"Unsupported ZIP compression method {method} in {zip_url}")
    if expected_sha:
        actual = hashlib.sha256(payload).hexdigest()
        if actual != expected_sha:
            raise RuntimeError(f"SHA-256 mismatch for {dest.name}: expected {expected_sha}, got {actual}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(f".{dest.name}.tmp.{os.getpid()}.{hash(dest.name) & 0xFFFF}")
    tmp.write_bytes(payload)
    os.replace(tmp, dest)


def fetch_http_zip_members(
    source: dict[str, Any],
    corpus_dir: Path,
    workers: int = 8,
    config_path: Path | None = None,
) -> dict[str, str]:
    """Fetch specific members from remote ZIP archives using HTTP Range requests.

    Returns mapping of rel_path -> explicit category.
    """
    src_id = source["id"]
    corpus_resolved = corpus_dir.resolve()
    src_dir = corpus_resolved / "sources" / src_id
    src_dir.mkdir(parents=True, exist_ok=True)
    explicit_categories: dict[str, str] = {}
    url_template = source.get("zip_url_template", "")
    if isinstance(source.get("members"), list):
        members: list[dict[str, Any]] = source["members"]
    elif source.get("members_file"):
        base = config_path.parent if config_path else REPO_ROOT / "bench"
        members_path = resolve_safe_dest(base, str(source["members_file"]))
        members = json.loads(members_path.read_text(encoding="utf-8"))
    else:
        members = []

    pending_by_zip: dict[str, list[tuple[dict[str, Any], Path]]] = {}
    for item in members:
        dest = resolve_safe_dest(src_dir, item["name"])
        expected_sha = item.get("sha256")
        if item.get("category"):
            explicit_categories[dest.relative_to(corpus_resolved).as_posix()] = item["category"]

        needs_fetch = True
        if dest.is_file() and dest.stat().st_size > 0:
            if expected_sha:
                if sha256_file(dest) == expected_sha:
                    needs_fetch = False
            else:
                needs_fetch = False
        if not needs_fetch:
            continue

        zip_url = item.get("zip_url")
        if not zip_url and url_template and item.get("shard") is not None:
            shard = str(item["shard"]).zfill(4)
            shard_group = f"{(int(shard) // 1000) * 1000:04d}-{(int(shard) // 1000) * 1000 + 999:04d}"
            zip_url = url_template.format(shard=shard, shard_group=shard_group)
        if not zip_url:
            raise ValueError(f"Missing zip_url for member {item.get('name')} in {src_id}")
        pending_by_zip.setdefault(zip_url, []).append((item, dest))

    if not pending_by_zip:
        return explicit_categories

    # Read each unique shard's EOCD + Central Directory once, then fetch member ranges in parallel
    def fetch_shard(args: tuple[str, list[tuple[dict[str, Any], Path]]]) -> list[tuple[str, int, int, int, int, Path, str | None]]:
        zip_url, items = args
        total_size, cd = _read_remote_zip_directory(zip_url)
        jobs = []
        for item, dest in items:
            member_name = item["member"].replace("\\", "/")
            if member_name not in cd:
                raise RuntimeError(f"Member {member_name} not found in central directory of {zip_url}")
            local_offset, comp_size, _uncomp_size, method = cd[member_name]
            jobs.append((zip_url, total_size, local_offset, comp_size, method, dest, item.get("sha256")))
        return jobs

    member_jobs: list[tuple[str, int, int, int, int, Path, str | None]] = []
    shard_workers = max(1, min(workers, 8, len(pending_by_zip)))
    with concurrent.futures.ThreadPoolExecutor(max_workers=shard_workers) as pool:
        for jobs in pool.map(fetch_shard, pending_by_zip.items()):
            member_jobs.extend(jobs)

    dl_workers = max(1, min(workers, 12, len(member_jobs)))
    with concurrent.futures.ThreadPoolExecutor(max_workers=dl_workers) as pool:
        futs = [pool.submit(_extract_remote_zip_member, *job) for job in member_jobs]
        for fut in concurrent.futures.as_completed(futs):
            fut.result()

    return explicit_categories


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
    lang_categories: dict[str, str],
) -> str:
    """Assign a deterministic category to a PDF from explicit tags, probe signals, and path rules."""
    if explicit_category:
        return explicit_category

    name = Path(rel_path).name
    lower_path = rel_path.lower()
    lower_name = name.lower()
    default_cat = source_cfg["default_category"]

    if name in lang_categories:
        return lang_categories[name]

    if default_cat == "malformed_fuzz":
        return "malformed_fuzz"

    if probe.pages >= 200:
        return "large_200_plus_pages"

    if probe.encrypted_empty_pw:
        return "empty_password_encrypted"

    if any(k in lower_name for k in ("fuzz", "bad-", "bad_", "damaged", "corrupt", "malformed", "broken", "cycle", "loop", "crash")) or re.search(r"(?<![a-z])hang(?![a-z])", lower_name):
        return "malformed_fuzz"

    if JAPANESE_PATH_RE.search(lower_path):
        return "japanese_cjk_vertical"

    if MULTILINGUAL_NON_LATIN_PATH_RE.search(lower_path):
        return "multilingual_non_latin"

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
    lang_categories_by_source: dict[str, dict[str, str]],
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
            lang_categories=lang_categories_by_source.get(src["id"], {}),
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
    lang_categories_by_source: dict[str, dict[str, str]] = {}

    for src in active_sources:
        stype = src["type"]
        print(f"[fetch] {src['id']} ({stype})...", flush=True)
        if stype == "http_files":
            explicit_categories.update(fetch_http_files(src, corpus_dir))
        elif stype in ("http_zip", "s3_or_http_zip"):
            lang_categories_by_source[src["id"]] = fetch_zip_source(src, corpus_dir, workers=args.workers)
        elif stype == "http_zip_members":
            explicit_categories.update(
                fetch_http_zip_members(src, corpus_dir, workers=args.workers, config_path=args.config)
            )
        elif stype in ("git_repo", "git_sparse"):
            fetch_git_source(src, corpus_dir)
        else:
            raise ValueError(f"Unsupported source type: {stype}")

    print(f"[verify] hashing and probing PDFs with {args.workers} workers...", flush=True)
    all_entries = build_entries(
        active_sources=active_sources,
        corpus_dir=corpus_dir,
        explicit_categories=explicit_categories,
        lang_categories_by_source=lang_categories_by_source,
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
