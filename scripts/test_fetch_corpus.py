#!/usr/bin/env python3
"""Behavior tests for scripts/fetch-corpus.py and bench/corpus-sources.json."""

from __future__ import annotations

import hashlib
import http.server
import importlib.util
import re
import json
import os
import shutil
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
FETCH_SCRIPT = REPO_ROOT / "scripts" / "fetch-corpus.py"
SOURCES_JSON = REPO_ROOT / "bench" / "corpus-sources.json"

REQUIRED_CATEGORIES = [
    "invoice_forms",
    "two_column_papers",
    "financial_tables",
    "japanese_cjk_vertical",
    "multilingual_non_latin",
    "semantics_primary",
    "objstm_hybrid_xref",
    "empty_password_encrypted",
    "large_200_plus_pages",
    "scanned_outlined",
    "malformed_fuzz",
]


def make_minimal_pdf(tag: str) -> bytes:
    """Create a minimal valid 1-page PDF with unique content for distinct SHA-256."""
    body = (
        f"%PDF-1.4\n"
        f"% {tag}\n"
        f"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
        f"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
        f"3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>\nendobj\n"
    )
    xref_pos = len(body.encode("ascii"))
    full = (
        body
        + "xref\n0 4\n"
        + "0000000000 65535 f \n"
        + "0000000010 00000 n \n"
        + "0000000060 00000 n \n"
        + "0000000115 00000 n \n"
        + f"trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n"
    )
    return full.encode("ascii")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class CountingHTTPHandler(http.server.SimpleHTTPRequestHandler):
    """Serve a local directory with HTTP Range support while recording requests and User-Agents."""

    serve_dir: Path
    request_counts: dict[str, int]
    range_requests: list[tuple[str, str]]
    full_get_counts: dict[str, int]
    user_agents: list[str]

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(self.serve_dir), **kwargs)

    def do_GET(self) -> None:
        self.request_counts[self.path] = self.request_counts.get(self.path, 0) + 1
        ua = self.headers.get("User-Agent", "")
        if ua:
            self.user_agents.append(ua)
        range_hdr = self.headers.get("Range")
        if range_hdr and range_hdr.startswith("bytes="):
            self.range_requests.append((self.path, range_hdr))
            file_path = Path(self.translate_path(self.path))
            if not file_path.is_file():
                self.send_error(404, "File not found")
                return
            data = file_path.read_bytes()
            total = len(data)
            spec = range_hdr[len("bytes="):].strip()
            m_suffix = re.fullmatch(r"-(\d+)", spec)
            m_range = re.fullmatch(r"(\d+)-(\d*)", spec)
            if m_suffix:
                length = int(m_suffix.group(1))
                start = max(0, total - length)
                end = total - 1
            elif m_range:
                start = int(m_range.group(1))
                end = int(m_range.group(2)) if m_range.group(2) else total - 1
                end = min(end, total - 1)
            else:
                self.send_error(416, "Requested Range Not Satisfiable")
                return
            if start >= total or start > end:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{total}")
                self.end_headers()
                return
            chunk = data[start : end + 1]
            self.send_response(206)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            self.send_header("Content-Length", str(len(chunk)))
            self.end_headers()
            self.wfile.write(chunk)
            return
        self.full_get_counts[self.path] = self.full_get_counts.get(self.path, 0) + 1
        super().do_GET()

    def log_message(self, format: str, *args) -> None:
        return


class LocalFileServer:
    """Context manager for a local threaded HTTP file server."""

    def __init__(self, serve_dir: Path) -> None:
        self.serve_dir = serve_dir
        self.request_counts: dict[str, int] = {}
        self.range_requests: list[tuple[str, str]] = []
        self.full_get_counts: dict[str, int] = {}
        self.user_agents: list[str] = []
        handler_cls = type(
            "BoundCountingHandler",
            (CountingHTTPHandler,),
            {
                "serve_dir": serve_dir,
                "request_counts": self.request_counts,
                "range_requests": self.range_requests,
                "full_get_counts": self.full_get_counts,
                "user_agents": self.user_agents,
            },
        )
        self.httpd = socketserver.TCPServer(("127.0.0.1", 0), handler_cls)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def __enter__(self) -> "LocalFileServer":
        self.thread.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=5)


def init_local_git_repo(repo_dir: Path, files: dict[str, bytes]) -> None:
    """Create a local git repository containing the provided relative files."""
    repo_dir.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        dest = repo_dir / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(content)

    env = os.environ.copy()
    env.update(
        {
            "GIT_AUTHOR_NAME": "skive-test",
            "GIT_AUTHOR_EMAIL": "test@skive.local",
            "GIT_COMMITTER_NAME": "skive-test",
            "GIT_COMMITTER_EMAIL": "test@skive.local",
        }
    )
    subprocess.run(["git", "init", "-b", "main"], cwd=repo_dir, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run(["git", "add", "."], cwd=repo_dir, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run(["git", "commit", "-m", "init"], cwd=repo_dir, env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def parse_manifest(path: Path) -> tuple[list[str], list[dict[str, str]]]:
    lines = path.read_text(encoding="utf-8").splitlines()
    header = lines[0].split("\t")
    rows = []
    for line in lines[1:]:
        parts = line.split("\t")
        rows.append(dict(zip(header, parts)))
    return header, rows


class TestCorpusConfig(unittest.TestCase):
    def test_production_sources_json_valid_and_complete(self) -> None:
        self.assertTrue(SOURCES_JSON.is_file(), f"Missing {SOURCES_JSON}")
        cfg = json.loads(SOURCES_JSON.read_text(encoding="utf-8"))
        self.assertEqual(cfg["required_categories"], REQUIRED_CATEGORIES)
        self.assertGreaterEqual(cfg["fast_target_min"], 220)
        self.assertLessEqual(cfg["fast_target_max"], 260)

        source_ids = [s["id"] for s in cfg["sources"]]
        self.assertEqual(len(source_ids), len(set(source_ids)), "Duplicate source IDs")

        full_ids = set(source_ids)
        for required_source in [
            "py-pdf-benchmarks",
            "pdf20examples",
            "soumu-whitepaper",
            "killerpdf-fuzz",
            "safedocs",
            "qpdf",
            "pdfjs-test",
            "cc-main-0000",
            "verapdf-corpus",
            "killerpdf-standards",
        ]:
            self.assertIn(required_source, full_ids)

        valid_types = {"http_files", "http_zip", "s3_or_http_zip", "http_zip_members", "git_repo", "git_sparse"}
        for src in cfg["sources"]:
            self.assertIn(src["type"], valid_types)
            self.assertTrue(set(src["tiers"]).issubset({"fast", "full"}))


class TestFetchCorpusEndToEnd(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = Path(tempfile.mkdtemp(prefix="skive-corpus-test-"))
        self.http_dir = self.tmpdir / "http"
        self.http_dir.mkdir()
        self.corpus_dir = self.tmpdir / "corpus"

        # Build synthetic fixtures for HTTP, zip, archive_member, and git repo
        self.paper_pdf = make_minimal_pdf("two-column-paper-1")
        (self.http_dir / "paper1.pdf").write_bytes(self.paper_pdf)

        self.jp_pdf = make_minimal_pdf("soumu-jp-whitepaper")
        (self.http_dir / "jp_whitepaper.pdf").write_bytes(self.jp_pdf)
        self.arabic_pdf = make_minimal_pdf("arabic-non-latin-sample")
        (self.http_dir / "arabic_sample.pdf").write_bytes(self.arabic_pdf)
        self.semantics_pdf = make_minimal_pdf("semantics-primary-sample")
        (self.http_dir / "sec_10k_sample.pdf").write_bytes(self.semantics_pdf)

        # Single archive_member zip (like source2e.pdf inside latex-base-dev.zip)
        self.large_pdf = make_minimal_pdf("large-book-200p")
        member_zip_path = self.http_dir / "book_bundle.zip"
        with zipfile.ZipFile(member_zip_path, "w") as zf:
            zf.writestr("bundle/source2e.pdf", self.large_pdf)
            zf.writestr("bundle/README.txt", b"ignored")

        # Bulk zip with malformed PDF + .fuzz file + duplicate of paper1.pdf
        self.malformed_pdf = b"NOT A REAL PDF %%%% GARBAGE"
        self.malformed_fuzz = b"%PDF-1.4\n%%FUZZ-BROKEN\n"
        fuzz_zip_path = self.http_dir / "fuzz.zip"
        with zipfile.ZipFile(fuzz_zip_path, "w") as zf:
            zf.writestr("fuzz/bad_01.pdf", self.malformed_pdf)
            zf.writestr("fuzz/case_02.fuzz", self.malformed_fuzz)
            zf.writestr("fuzz/dup_paper.pdf", self.paper_pdf)
            zf.writestr("fuzz/notes.txt", b"not a pdf")
        self.fuzz_zip_sha = sha256_bytes(fuzz_zip_path.read_bytes())

        # Full-only zip with wild PDFs + provenance CSV
        self.wild_en_pdf = make_minimal_pdf("cc-wild-en-0001")
        self.wild_jp_pdf = make_minimal_pdf("cc-wild-jp-0002")
        wild_zip_path = self.http_dir / "wild_0000.zip"
        with zipfile.ZipFile(wild_zip_path, "w") as zf:
            zf.writestr("0000001.pdf", self.wild_en_pdf)
            zf.writestr("0000002.pdf", self.wild_jp_pdf)
        (self.http_dir / "provenance.csv").write_text(
            "file_name,url\n0000001.pdf,https://example.org/doc.pdf\n0000002.pdf,https://example.go.jp/report.pdf\n",
            encoding="utf-8",
        )

        # Local git repo covering remaining categories
        self.git_repo_dir = self.tmpdir / "local_git_repo"
        init_local_git_repo(
            self.git_repo_dir,
            {
                "sub/invoice_form.pdf": make_minimal_pdf("invoice-form"),
                "sub/financial_table.pdf": make_minimal_pdf("financial-table"),
                "sub/hybrid-xref-objstm.pdf": make_minimal_pdf("objstm-hybrid"),
                "sub/enc-empty-pw.pdf": make_minimal_pdf("empty-pw-enc"),
                "sub/scan_ccitt_bilevel.pdf": make_minimal_pdf("scanned-ccitt"),
                "ignored/outside_sparse.pdf": make_minimal_pdf("outside-sparse"),
            },
        )

        # Fake pdfinfo wrapper to test deterministic page counts, empty-pw encryption, malformed (-1), and timeout
        self.fake_bin_dir = self.tmpdir / "bin"
        self.fake_bin_dir.mkdir()
        self.fake_pdfinfo = self.fake_bin_dir / "pdfinfo"
        self.fake_pdfinfo.write_text(
            "#!/usr/bin/env python3\n"
            "import sys, time\n"
            "p = sys.argv[-1]\n"
            "if 'hang' in p:\n"
            "    time.sleep(5)\n"
            "    sys.exit(0)\n"
            "if 'bad_' in p:\n"
            "    sys.stderr.write('Syntax Error: Couldn\\'t find trailer dictionary\\n')\n"
            "    sys.exit(1)\n"
            "if 'source2e' in p:\n"
            "    print('Pages:          1617')\n"
            "    print('Encrypted:      no')\n"
            "    sys.exit(0)\n"
            "if 'enc-empty-pw' in p:\n"
            "    print('Pages:          3')\n"
            "    print('Encrypted:      yes (print:yes copy:no change:no addNotes:no algorithm:AES-256)')\n"
            "    sys.exit(0)\n"
            "print('Pages:          4')\n"
            "print('Encrypted:      no')\n",
            encoding="utf-8",
        )
        self.fake_pdfinfo.chmod(self.fake_pdfinfo.stat().st_mode | stat.S_IXUSR)

    def tearDown(self) -> None:
        shutil.rmtree(self.tmpdir, ignore_errors=True)

    def write_config(self, base_url: str, extra_sources: list[dict] | None = None) -> Path:
        sources = [
            {
                "id": "papers-fast",
                "tiers": ["fast", "full"],
                "type": "http_files",
                "default_category": "two_column_papers",
                "files": [
                    {
                        "name": "paper1.pdf",
                        "url": f"{base_url}/paper1.pdf",
                        "sha256": sha256_bytes(self.paper_pdf),
                        "category": "two_column_papers",
                    },
                    {
                        "name": "source2e.pdf",
                        "url": f"{base_url}/book_bundle.zip",
                        "archive_member": "bundle/source2e.pdf",
                        "sha256": sha256_bytes(self.large_pdf),
                        "category": "large_200_plus_pages",
                    },
                    {
                        "name": "jp_whitepaper.pdf",
                        "url": f"{base_url}/jp_whitepaper.pdf",
                        "sha256": sha256_bytes(self.jp_pdf),
                        "category": "japanese_cjk_vertical",
                    },
                    {
                        "name": "arabic_sample.pdf",
                        "url": f"{base_url}/arabic_sample.pdf",
                        "sha256": sha256_bytes(self.arabic_pdf),
                        "category": "multilingual_non_latin",
                    },
                    {
                        "name": "sec_10k_sample.pdf",
                        "url": f"{base_url}/sec_10k_sample.pdf",
                        "sha256": sha256_bytes(self.semantics_pdf),
                        "category": "semantics_primary",
                    },
                ],
            },
            {
                "id": "fuzz-fast",
                "tiers": ["fast", "full"],
                "type": "http_zip",
                "url": f"{base_url}/fuzz.zip",
                "archive_name": "fuzz.zip",
                "sha256": self.fuzz_zip_sha,
                "extensions": [".pdf", ".fuzz"],
                "default_category": "malformed_fuzz",
            },
            {
                "id": "git-samples",
                "tiers": ["fast", "full"],
                "type": "git_sparse",
                "url": str(self.git_repo_dir),
                "branch": "main",
                "sparse_paths": ["sub"],
                "default_category": "spec_compliance",
            },
            {
                "id": "wild-full",
                "tiers": ["full"],
                "type": "s3_or_http_zip",
                "s3_uri": "s3://nonexistent-bucket-for-test-fallback/wild_0000.zip",
                "url": f"{base_url}/wild_0000.zip",
                "archive_name": "wild_0000.zip",
                "provenance_url": f"{base_url}/provenance.csv",
                "default_category": "wild_general",
            },
        ]
        if extra_sources:
            sources.extend(extra_sources)

        cfg = {
            "required_categories": REQUIRED_CATEGORIES,
            "fast_target_min": 11,
            "fast_target_max": 16,
            "fast_category_quotas": {cat: 2 for cat in REQUIRED_CATEGORIES},
            "sources": sources,
        }
        cfg_path = self.tmpdir / "sources.json"
        cfg_path.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
        return cfg_path

    def run_fetcher(self, cfg_path: Path, tier: str, extra_args: list[str] | None = None) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env["PATH"] = f"{self.fake_bin_dir}:{env.get('PATH', '')}"
        cmd = [
            sys.executable,
            str(FETCH_SCRIPT),
            "--tier",
            tier,
            "--corpus-dir",
            str(self.corpus_dir),
            "--config",
            str(cfg_path),
            "--probe-timeout",
            "0.5",
        ]
        if extra_args:
            cmd.extend(extra_args)
        return subprocess.run(cmd, env=env, capture_output=True, text=True)

    def test_fast_and_full_manifest_generation_and_idempotency(self) -> None:
        with LocalFileServer(self.http_dir) as server:
            cfg_path = self.write_config(server.base_url)

            # First run: --tier fast
            res_fast = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res_fast.returncode, 0, f"stderr:\n{res_fast.stderr}\nstdout:\n{res_fast.stdout}")

            fast_manifest = self.corpus_dir / "manifest-fast.tsv"
            self.assertTrue(fast_manifest.is_file())
            self.assertFalse((self.corpus_dir / "manifest-full.tsv").exists())

            header, fast_rows = parse_manifest(fast_manifest)
            self.assertEqual(header, ["sha256", "rel_path", "bytes", "source", "category", "pages"])

            # All 9 required categories must be covered, deduplicated by sha256, and sparse-excluded file absent
            fast_cats = {r["category"] for r in fast_rows}
            self.assertEqual(fast_cats, set(REQUIRED_CATEGORIES))
            self.assertEqual(len({r["sha256"] for r in fast_rows}), len(fast_rows))
            self.assertTrue(all("outside_sparse.pdf" not in r["rel_path"] for r in fast_rows))

            # Malformed PDF and .fuzz file both included with pages == -1, notes.txt excluded
            by_name = {Path(r["rel_path"]).name: r for r in fast_rows}
            self.assertEqual(by_name["bad_01.pdf"]["pages"], "-1")
            self.assertEqual(by_name["bad_01.pdf"]["category"], "malformed_fuzz")
            self.assertIn("case_02.fuzz", by_name)
            self.assertEqual(by_name["case_02.fuzz"]["category"], "malformed_fuzz")
            self.assertNotIn("notes.txt", by_name)
            self.assertEqual(by_name["source2e.pdf"]["pages"], "1617")
            self.assertEqual(by_name["source2e.pdf"]["category"], "large_200_plus_pages")
            self.assertEqual(by_name["enc-empty-pw.pdf"]["category"], "empty_password_encrypted")

            # Verify every row sha256 & byte length matches real file on disk
            for r in fast_rows:
                fpath = self.corpus_dir / r["rel_path"]
                self.assertTrue(fpath.is_file(), f"Missing {fpath}")
                raw = fpath.read_bytes()
                self.assertEqual(r["sha256"], sha256_bytes(raw))
                self.assertEqual(int(r["bytes"]), len(raw))

            # Second run: --tier full (adds wild-full, keeps fast manifest identical, skips already-downloaded HTTP files)
            counts_before_full = dict(server.request_counts)
            res_full_1 = self.run_fetcher(cfg_path, "full")
            self.assertEqual(res_full_1.returncode, 0, f"stderr:\n{res_full_1.stderr}")

            # Fast HTTP files should NOT have been re-requested
            self.assertEqual(server.request_counts.get("/paper1.pdf"), counts_before_full.get("/paper1.pdf"))
            self.assertEqual(server.request_counts.get("/fuzz.zip"), counts_before_full.get("/fuzz.zip"))

            full_manifest = self.corpus_dir / "manifest-full.tsv"
            self.assertTrue(full_manifest.is_file())
            _, full_rows = parse_manifest(full_manifest)
            full_by_name = {Path(r["rel_path"]).name: r for r in full_rows}
            self.assertIn("0000001.pdf", full_by_name)
            self.assertIn("0000002.pdf", full_by_name)
            # Provenance CSV tags .jp URL as japanese_cjk_vertical
            self.assertEqual(full_by_name["0000002.pdf"]["category"], "japanese_cjk_vertical")

            manifest_fast_bytes_1 = fast_manifest.read_bytes()
            manifest_full_bytes_1 = full_manifest.read_bytes()

            # Third run: --tier full again -> ZERO new HTTP requests and byte-for-byte identical manifests
            counts_before_rerun = dict(server.request_counts)
            res_full_2 = self.run_fetcher(cfg_path, "full")
            self.assertEqual(res_full_2.returncode, 0, f"stderr:\n{res_full_2.stderr}")
            self.assertEqual(server.request_counts, counts_before_rerun)
            self.assertEqual(fast_manifest.read_bytes(), manifest_fast_bytes_1)
            self.assertEqual(full_manifest.read_bytes(), manifest_full_bytes_1)

            # Corrupt a pinned file on disk -> fetcher detects SHA-256 mismatch and re-downloads it
            paper_on_disk = self.corpus_dir / by_name["paper1.pdf"]["rel_path"]
            paper_on_disk.write_bytes(b"corrupted bytes")
            res_repair = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res_repair.returncode, 0, f"stderr:\n{res_repair.stderr}")
            self.assertEqual(sha256_bytes(paper_on_disk.read_bytes()), sha256_bytes(self.paper_pdf))
            self.assertEqual(server.request_counts["/paper1.pdf"], counts_before_rerun["/paper1.pdf"] + 1)

    def test_probe_timeout_does_not_hang_or_crash(self) -> None:
        hang_pdf = make_minimal_pdf("hang-test")
        (self.http_dir / "hang_file.pdf").write_bytes(hang_pdf)

        with LocalFileServer(self.http_dir) as server:
            extra = [
                {
                    "id": "hang-src",
                    "tiers": ["fast", "full"],
                    "type": "http_files",
                    "pin_in_fast": True,
                    "default_category": "malformed_fuzz",
                    "files": [
                        {
                            "name": "hang_file.pdf",
                            "url": f"{server.base_url}/hang_file.pdf",
                            "sha256": sha256_bytes(hang_pdf),
                            "category": "malformed_fuzz",
                        }
                    ],
                }
            ]
            cfg_path = self.write_config(server.base_url, extra_sources=extra)
            res = self.run_fetcher(cfg_path, "fast", extra_args=["--probe-timeout", "0.2"])
            self.assertEqual(res.returncode, 0, f"stderr:\n{res.stderr}")
            _, rows = parse_manifest(self.corpus_dir / "manifest-fast.tsv")
            by_name = {Path(r["rel_path"]).name: r for r in rows}
            self.assertIn("hang_file.pdf", by_name)
            self.assertEqual(by_name["hang_file.pdf"]["pages"], "-1")

    def test_zip_slip_traversal_rejected(self) -> None:
        evil_zip = self.http_dir / "evil.zip"
        with zipfile.ZipFile(evil_zip, "w") as zf:
            zf.writestr("../../escaped.pdf", make_minimal_pdf("escaped"))
            zf.writestr("safe/ok.pdf", make_minimal_pdf("safe-ok"))

        with LocalFileServer(self.http_dir) as server:
            extra = [
                {
                    "id": "evil-zip",
                    "tiers": ["fast", "full"],
                    "type": "http_zip",
                    "url": f"{server.base_url}/evil.zip",
                    "archive_name": "evil.zip",
                    "default_category": "malformed_fuzz",
                }
            ]
            cfg_path = self.write_config(server.base_url, extra_sources=extra)
            res = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res.returncode, 0, f"stderr:\n{res.stderr}")
            self.assertFalse((self.corpus_dir / "escaped.pdf").exists())
            self.assertFalse((self.corpus_dir / "sources" / "escaped.pdf").exists())

    def test_zip_extracted_file_truncation_and_corruption_restored(self) -> None:
        with LocalFileServer(self.http_dir) as server:
            cfg_path = self.write_config(server.base_url)

            res_initial = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res_initial.returncode, 0, f"stderr:\n{res_initial.stderr}")

            counts_after_initial = server.request_counts["/fuzz.zip"]
            bad_pdf = self.corpus_dir / "sources" / "fuzz-fast" / "fuzz" / "bad_01.pdf"
            case_fuzz = self.corpus_dir / "sources" / "fuzz-fast" / "fuzz" / "case_02.fuzz"
            self.assertEqual(bad_pdf.read_bytes(), self.malformed_pdf)
            self.assertEqual(case_fuzz.read_bytes(), self.malformed_fuzz)

            # Truncate an extracted PDF on disk and re-run -> must restore original bytes & SHA-256 from archive
            bad_pdf.write_bytes(self.malformed_pdf[:5])
            res_after_trunc = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res_after_trunc.returncode, 0, f"stderr:\n{res_after_trunc.stderr}")
            self.assertEqual(bad_pdf.read_bytes(), self.malformed_pdf)
            self.assertEqual(server.request_counts["/fuzz.zip"], counts_after_initial)

            _, rows_trunc = parse_manifest(self.corpus_dir / "manifest-fast.tsv")
            by_name_trunc = {Path(r["rel_path"]).name: r for r in rows_trunc}
            self.assertEqual(by_name_trunc["bad_01.pdf"]["sha256"], sha256_bytes(self.malformed_pdf))
            self.assertEqual(int(by_name_trunc["bad_01.pdf"]["bytes"]), len(self.malformed_pdf))

            # Flip a byte in an extracted file without changing its size -> SHA-256 check must restore it
            corrupted_same_len = bytes([self.malformed_fuzz[0] ^ 0xFF]) + self.malformed_fuzz[1:]
            case_fuzz.write_bytes(corrupted_same_len)
            res_after_flip = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res_after_flip.returncode, 0, f"stderr:\n{res_after_flip.stderr}")
            self.assertEqual(case_fuzz.read_bytes(), self.malformed_fuzz)
            self.assertEqual(server.request_counts["/fuzz.zip"], counts_after_initial)

            _, rows_flip = parse_manifest(self.corpus_dir / "manifest-fast.tsv")
            by_name_flip = {Path(r["rel_path"]).name: r for r in rows_flip}
            self.assertEqual(by_name_flip["case_02.fuzz"]["sha256"], sha256_bytes(self.malformed_fuzz))
            self.assertEqual(int(by_name_flip["case_02.fuzz"]["bytes"]), len(self.malformed_fuzz))

    def test_http_zip_members_range_fetch_idempotency_and_repair(self) -> None:
        ko_pdf = make_minimal_pdf("korean-hancom-member")
        zh_pdf = make_minimal_pdf("zh-simp-member")
        jp_pdf = make_minimal_pdf("jp-ichitaro-member")
        remote_zip = self.http_dir / "shard_0042.zip"
        with zipfile.ZipFile(remote_zip, "w") as zf:
            zf.writestr("0042001.pdf", ko_pdf, compress_type=zipfile.ZIP_STORED)
            zf.writestr("0042002.pdf", zh_pdf, compress_type=zipfile.ZIP_DEFLATED)
            zf.writestr("0042003.pdf", jp_pdf, compress_type=zipfile.ZIP_DEFLATED)
            zf.writestr("0042999.pdf", make_minimal_pdf("unselected-filler") * 50, compress_type=zipfile.ZIP_STORED)

        with LocalFileServer(self.http_dir) as server:
            extra = [
                {
                    "id": "cc-range-members",
                    "tiers": ["fast", "full"],
                    "type": "http_zip_members",
                    "pin_in_fast": True,
                    "default_category": "multilingual_non_latin",
                    "members": [
                        {
                            "name": "kor_0042001.pdf",
                            "zip_url": f"{server.base_url}/shard_0042.zip",
                            "member": "0042001.pdf",
                            "sha256": sha256_bytes(ko_pdf),
                            "category": "multilingual_non_latin",
                        },
                        {
                            "name": "zho_0042002.pdf",
                            "zip_url": f"{server.base_url}/shard_0042.zip",
                            "member": "0042002.pdf",
                            "sha256": sha256_bytes(zh_pdf),
                            "category": "multilingual_non_latin",
                        },
                        {
                            "name": "jpn_0042003.pdf",
                            "zip_url": f"{server.base_url}/shard_0042.zip",
                            "member": "0042003.pdf",
                            "sha256": sha256_bytes(jp_pdf),
                            "category": "japanese_cjk_vertical",
                        },
                    ],
                }
            ]
            cfg_path = self.write_config(server.base_url, extra_sources=extra)
            res = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res.returncode, 0, f"stderr:\n{res.stderr}\nstdout:\n{res.stdout}")

            # Must use HTTP Range requests and NEVER perform a full GET of shard_0042.zip
            self.assertEqual(server.full_get_counts.get("/shard_0042.zip", 0), 0)
            self.assertTrue(any(p == "/shard_0042.zip" for p, _ in server.range_requests))

            # Descriptive User-Agent must be sent
            self.assertTrue(any("SkiveCorpusFetcher/" in ua for ua in server.user_agents))

            # All 3 members extracted with exact content and category
            src_dir = self.corpus_dir / "sources" / "cc-range-members"
            self.assertEqual((src_dir / "kor_0042001.pdf").read_bytes(), ko_pdf)
            self.assertEqual((src_dir / "zho_0042002.pdf").read_bytes(), zh_pdf)
            self.assertEqual((src_dir / "jpn_0042003.pdf").read_bytes(), jp_pdf)
            self.assertFalse((src_dir / "0042999.pdf").exists())

            _, rows = parse_manifest(self.corpus_dir / "manifest-fast.tsv")
            by_name = {Path(r["rel_path"]).name: r for r in rows}
            self.assertEqual(by_name["kor_0042001.pdf"]["category"], "multilingual_non_latin")
            self.assertEqual(by_name["zho_0042002.pdf"]["category"], "multilingual_non_latin")
            self.assertEqual(by_name["jpn_0042003.pdf"]["category"], "japanese_cjk_vertical")

            # Re-run must issue ZERO HTTP requests
            counts_before = dict(server.request_counts)
            res_2 = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res_2.returncode, 0, f"stderr:\n{res_2.stderr}")
            self.assertEqual(server.request_counts, counts_before)

            # Corrupt one extracted member -> fetcher re-fetches ONLY via Range and restores it
            (src_dir / "zho_0042002.pdf").write_bytes(b"corrupted")
            res_3 = self.run_fetcher(cfg_path, "fast")
            self.assertEqual(res_3.returncode, 0, f"stderr:\n{res_3.stderr}")
            self.assertEqual((src_dir / "zho_0042002.pdf").read_bytes(), zh_pdf)
            self.assertEqual(server.full_get_counts.get("/shard_0042.zip", 0), 0)
            self.assertGreater(server.request_counts["/shard_0042.zip"], counts_before["/shard_0042.zip"])

    def test_http_zip_members_rejects_path_traversal_and_non_206_server(self) -> None:
        member_pdf = make_minimal_pdf("safe-member")
        remote_zip = self.http_dir / "shard_sec.zip"
        with zipfile.ZipFile(remote_zip, "w") as zf:
            zf.writestr("0001.pdf", member_pdf, compress_type=zipfile.ZIP_DEFLATED)

        with LocalFileServer(self.http_dir) as server:
            bad_extra = [
                {
                    "id": "evil-members",
                    "tiers": ["fast", "full"],
                    "type": "http_zip_members",
                    "default_category": "multilingual_non_latin",
                    "members": [
                        {
                            "name": "../../escaped_member.pdf",
                            "zip_url": f"{server.base_url}/shard_sec.zip",
                            "member": "0001.pdf",
                            "sha256": sha256_bytes(member_pdf),
                        }
                    ],
                }
            ]
            cfg_bad = self.write_config(server.base_url, extra_sources=bad_extra)
            res_bad = self.run_fetcher(cfg_bad, "fast")
            self.assertNotEqual(res_bad.returncode, 0)
            self.assertFalse((self.corpus_dir / "escaped_member.pdf").exists())
            self.assertFalse((self.corpus_dir / "sources" / "escaped_member.pdf").exists())

        no_range_httpd = socketserver.TCPServer(
            ("127.0.0.1", 0),
            lambda *a, **kw: http.server.SimpleHTTPRequestHandler(*a, directory=str(self.http_dir), **kw),
        )
        t = threading.Thread(target=no_range_httpd.serve_forever, daemon=True)
        t.start()
        try:
            nr_url = f"http://127.0.0.1:{no_range_httpd.server_address[1]}"
            with LocalFileServer(self.http_dir) as server:
                nr_extra = [
                    {
                        "id": "no-range-members",
                        "tiers": ["fast", "full"],
                        "type": "http_zip_members",
                        "default_category": "multilingual_non_latin",
                        "members": [
                            {
                                "name": "ok_0001.pdf",
                                "zip_url": f"{nr_url}/shard_sec.zip",
                                "member": "0001.pdf",
                                "sha256": sha256_bytes(member_pdf),
                            }
                        ],
                    }
                ]
                cfg_nr = self.write_config(server.base_url, extra_sources=nr_extra)
                res_nr = self.run_fetcher(cfg_nr, "fast")
                self.assertNotEqual(res_nr.returncode, 0)
                self.assertIn("206", res_nr.stderr)
        finally:
            no_range_httpd.shutdown()
            no_range_httpd.server_close()
            t.join(timeout=5)


class TestMultilingualClassification(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        spec = importlib.util.spec_from_file_location("fetch_corpus", FETCH_SCRIPT)
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        sys.modules["fetch_corpus"] = mod
        spec.loader.exec_module(mod)
        cls.mod = mod

    def test_parse_provenance_languages_and_tika(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prov = Path(td) / "prov.csv"
            prov.write_text(
                "file_name,url\n"
                "001.pdf,https://www.example.co.jp/a.pdf\n"
                "002.pdf,https://www.example.cn/b.pdf\n"
                "003.pdf,https://www.example.kr/c.pdf\n"
                "004.pdf,https://www.example.sa/d.pdf\n"
                "005.pdf,https://www.example.ru/e.pdf\n"
                "006.pdf,https://www.example.org/f.pdf\n",
                encoding="utf-8",
            )
            cats = self.mod.parse_provenance_languages(prov)
            self.assertEqual(cats["001.pdf"], "japanese_cjk_vertical")
            self.assertEqual(cats["002.pdf"], "multilingual_non_latin")
            self.assertEqual(cats["003.pdf"], "multilingual_non_latin")
            self.assertEqual(cats["004.pdf"], "multilingual_non_latin")
            self.assertEqual(cats["005.pdf"], "multilingual_non_latin")
            self.assertNotIn("006.pdf", cats)

            tika = Path(td) / "tika.csv"
            tika.write_text(
                "file_name,tika_eval_lang\n"
                "0000010.pdf,jpn\n"
                "0000011.pdf,zho-simp\n"
                "0000012.pdf,kor\n"
                "0000013.pdf,ara\n"
                "0000014.pdf,hin-rom\n"
                "0000015.pdf,eng\n",
                encoding="utf-8",
            )
            tika_cats = self.mod.parse_tika_languages(tika)
            self.assertEqual(tika_cats["0000010.pdf"], "japanese_cjk_vertical")
            self.assertEqual(tika_cats["0000011.pdf"], "multilingual_non_latin")
            self.assertEqual(tika_cats["0000012.pdf"], "multilingual_non_latin")
            self.assertEqual(tika_cats["0000013.pdf"], "multilingual_non_latin")
            self.assertNotIn("0000014.pdf", tika_cats)
            self.assertNotIn("0000015.pdf", tika_cats)

    def test_classify_pdf_non_latin_without_english_false_positives(self) -> None:
        probe = self.mod.ProbeResult(pages=5, encrypted_empty_pw=False, probe_error=False)
        src = {"default_category": "wild_general"}
        self.assertEqual(
            self.mod.classify_pdf("sources/x/arabic_invoice.pdf", src, probe, None, {}),
            "multilingual_non_latin",
        )
        self.assertEqual(
            self.mod.classify_pdf("sources/x/hangul_test.pdf", src, probe, None, {}),
            "multilingual_non_latin",
        )
        self.assertEqual(
            self.mod.classify_pdf("sources/x/cyrillic_report.pdf", src, probe, None, {}),
            "multilingual_non_latin",
        )
        self.assertEqual(
            self.mod.classify_pdf("sources/x/adobe-japan1-sample.pdf", src, probe, None, {}),
            "japanese_cjk_vertical",
        )
        # Ensure short language codes do NOT trigger false positives on English words
        self.assertEqual(
            self.mod.classify_pdf("sources/x/paper_benchmark_summary_panel.pdf", src, probe, None, {}),
            "wild_general",
        )


if __name__ == "__main__":
    unittest.main()
