#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "skive.h"

typedef struct DynBuf {
    uint8_t *data;
    size_t len;
    size_t cap;
} DynBuf;

static int32_t dynbuf_append(void *ctx, const uint8_t *data_ptr, size_t data_len) {
    DynBuf *buf = (DynBuf *)ctx;
    if (data_len == 0) return SKIVE_OK;
    if (buf->len + data_len > buf->cap) {
        size_t new_cap = buf->cap == 0 ? 4096 : buf->cap;
        while (new_cap < buf->len + data_len) {
            new_cap *= 2;
        }
        uint8_t *next = (uint8_t *)realloc(buf->data, new_cap);
        if (!next) return SKIVE_ERR_MEMORY_BUDGET_EXCEEDED;
        buf->data = next;
        buf->cap = new_cap;
    }
    memcpy(buf->data + buf->len, data_ptr, data_len);
    buf->len += data_len;
    return SKIVE_OK;
}

static uint8_t *read_entire_file(const char *path, size_t *out_len) {
    FILE *fp = fopen(path, "rb");
    if (!fp) {
        fprintf(stderr, "verify-c-abi: failed to open '%s'\n", path);
        return NULL;
    }
    if (fseek(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        return NULL;
    }
    long sz = ftell(fp);
    if (sz < 0) {
        fclose(fp);
        return NULL;
    }
    rewind(fp);

    size_t len = (size_t)sz;
    uint8_t *buf = (uint8_t *)malloc(len > 0 ? len : 1);
    if (!buf) {
        fclose(fp);
        return NULL;
    }
    if (len > 0 && fread(buf, 1, len, fp) != len) {
        free(buf);
        fclose(fp);
        return NULL;
    }
    fclose(fp);
    *out_len = len;
    return buf;
}

static int write_stdout_all(const uint8_t *ptr, size_t len) {
    if (len == 0) return 0;
    if (fwrite(ptr, 1, len, stdout) != len) {
        fprintf(stderr, "verify-c-abi: short write to stdout\n");
        return 1;
    }
    return 0;
}

static int run_self_test(void) {
    if (SKIVE_VERSION_MAJOR != 0u || SKIVE_VERSION_MINOR != 1u || SKIVE_VERSION_PATCH != 2u ||
        strcmp(SKIVE_VERSION_STRING, "0.1.2") != 0) {
        fprintf(stderr, "self-test FAIL: unexpected SKIVE_VERSION_STRING '%s'\n", SKIVE_VERSION_STRING);
        return 1;
    }

    char offset_pdf[2100];
    memset(offset_pdf, ' ', 2048);
    const char *hdr_tail = "%PDF-2.0\n1 0 obj << >> endobj\n";
    memcpy(offset_pdf + 2048, hdr_tail, strlen(hdr_tail));
    int32_t ver = skive_parse_header((const uint8_t *)offset_pdf, 2048 + strlen(hdr_tail));
    if (ver != 20) {
        fprintf(stderr, "self-test FAIL: expected offset header version 20, got %d\n", ver);
        return 1;
    }

    const char *blank_pdf =
        "%PDF-1.7\n"
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] >> endobj\n"
        "3 0 obj << /Type /Page /Parent 2 0 R >> endobj\n"
        "trailer << /Size 4 /Root 1 0 R >>\n%%EOF\n";
    const char *zero_page_pdf =
        "%PDF-1.7\n"
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
        "2 0 obj << /Type /Pages /Kids [] /Count 0 /MediaBox [0 0 612 792] >> endobj\n"
        "trailer << /Size 3 /Root 1 0 R >>\n%%EOF\n";

    uint8_t *ptr = NULL;
    size_t len = 999;
    int32_t rc = skive_extract_markdown_alloc((const uint8_t *)blank_pdf, strlen(blank_pdf), 1, 0, &ptr, &len);
    if (rc != SKIVE_OK || ptr == NULL || len != 0) {
        fprintf(stderr, "self-test FAIL: blank_pdf markdown expected SKIVE_OK non-null len=0, got rc=%d ptr=%p len=%zu\n",
                rc, (void *)ptr, len);
        return 1;
    }
    skive_free_buffer(ptr, len);

    ptr = NULL;
    len = 999;
    rc = skive_extract_utf8_alloc((const uint8_t *)zero_page_pdf, strlen(zero_page_pdf), 1, 0, &ptr, &len);
    if (rc != SKIVE_OK || ptr == NULL || len != 0) {
        fprintf(stderr, "self-test FAIL: zero_page_pdf utf8 expected SKIVE_OK non-null len=0, got rc=%d ptr=%p len=%zu\n",
                rc, (void *)ptr, len);
        return 1;
    }
    skive_free_buffer(ptr, len);

    const char *minimal_pdf =
        "%PDF-1.7\n"
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >> endobj\n"
        "3 0 obj << /Type /Page /Parent 2 0 R /Contents 4 0 R >> endobj\n"
        "4 0 obj << /Length 38 >>\nstream\nBT /F1 12 Tf 72 720 Td (Hello C99) Tj ET\nendstream\nendobj\n"
        "5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> endobj\n"
        "trailer << /Size 6 /Root 1 0 R >>\n%%EOF\n";

    SkiveExtractOptions opts = {
        .threads = 2,
        .flags = SKIVE_EXTRACT_FLAG_BORN_DIGITAL_ONLY | SKIVE_EXTRACT_FLAG_NO_SPANS,
        .mem_budget_bytes = 0
    };
    ptr = NULL;
    len = 0;
    rc = skive_extract_json_with_options((const uint8_t *)minimal_pdf, strlen(minimal_pdf), &opts, &ptr, &len);
    if (rc != SKIVE_OK || ptr == NULL || len == 0) {
        fprintf(stderr, "self-test FAIL: json_with_options failed rc=%d\n", rc);
        return 1;
    }
    char *json_str = (char *)malloc(len + 1);
    if (!json_str) return 1;
    memcpy(json_str, ptr, len);
    json_str[len] = '\0';
    skive_free_buffer(ptr, len);
    if (strstr(json_str, "\"spans\":") != NULL || strstr(json_str, "\"Hello C99\"") == NULL) {
        fprintf(stderr, "self-test FAIL: unexpected json_with_options payload: %s\n", json_str);
        free(json_str);
        return 1;
    }
    free(json_str);

    SkiveExtractOptions tight_opts = { .threads = 1, .flags = 0, .mem_budget_bytes = 64 };
    ptr = (uint8_t *)0x1;
    len = 42;
    rc = skive_extract_utf8_with_options((const uint8_t *)minimal_pdf, strlen(minimal_pdf), &tight_opts, &ptr, &len);
    if (rc != SKIVE_ERR_MEMORY_BUDGET_EXCEEDED || ptr != NULL || len != 0) {
        fprintf(stderr, "self-test FAIL: tight budget expected MEMORY_BUDGET_EXCEEDED, got rc=%d ptr=%p len=%zu\n",
                rc, (void *)ptr, len);
        return 1;
    }

    SkiveExtractOptions bad_opts = { .threads = 1, .flags = 0x80000000u, .mem_budget_bytes = 0 };
    rc = skive_extract_markdown_with_options((const uint8_t *)minimal_pdf, strlen(minimal_pdf), &bad_opts, &ptr, &len);
    if (rc != SKIVE_ERR_INVALID_ARG) {
        fprintf(stderr, "self-test FAIL: bad flags expected INVALID_ARG, got rc=%d\n", rc);
        return 1;
    }

    SkiveExtractOptions no_spans_opts = { .threads = 1, .flags = SKIVE_EXTRACT_FLAG_NO_SPANS, .mem_budget_bytes = 0 };
    rc = skive_extract_utf8_with_options((const uint8_t *)minimal_pdf, strlen(minimal_pdf), &no_spans_opts, &ptr, &len);
    if (rc != SKIVE_ERR_INVALID_ARG) {
        fprintf(stderr, "self-test FAIL: utf8 NO_SPANS expected INVALID_ARG, got rc=%d\n", rc);
        return 1;
    }
    rc = skive_extract_markdown_with_options((const uint8_t *)minimal_pdf, strlen(minimal_pdf), &no_spans_opts, &ptr, &len);
    if (rc != SKIVE_ERR_INVALID_ARG) {
        fprintf(stderr, "self-test FAIL: markdown NO_SPANS expected INVALID_ARG, got rc=%d\n", rc);
        return 1;
    }

    const SkiveEngineVTable *vt = skive_bench_vtable();
    if (!vt || vt->abi_version != SKIVE_ABI_VERSION || !vt->extract_utf8 || !vt->extract_markdown || !vt->extract_json) {
        fprintf(stderr, "self-test FAIL: invalid skive_bench_vtable\n");
        return 1;
    }
    DynBuf dyn = {0};
    SkiveOutBuf out_buf = { .ctx = &dyn, .append = dynbuf_append };
    SkiveBenchStats stats = {0};
    rc = vt->extract_utf8((const uint8_t *)minimal_pdf, strlen(minimal_pdf), 1, 0, &out_buf, &stats);
    free(dyn.data);
    if (rc != SKIVE_OK || stats.pages_processed != 1 || stats.glyphs_extracted != 9) {
        fprintf(stderr, "self-test FAIL: vtable stats mismatch rc=%d pages=%llu glyphs=%llu\n",
                rc, (unsigned long long)stats.pages_processed, (unsigned long long)stats.glyphs_extracted);
        return 1;
    }
    DynBuf dyn_md = {0};
    SkiveOutBuf out_md = { .ctx = &dyn_md, .append = dynbuf_append };
    rc = vt->extract_markdown((const uint8_t *)minimal_pdf, strlen(minimal_pdf), 1, 0, &out_md, &stats);
    if (rc != SKIVE_OK || dyn_md.len == 0) {
        fprintf(stderr, "self-test FAIL: vtable extract_markdown failed rc=%d len=%zu\n", rc, dyn_md.len);
        free(dyn_md.data);
        return 1;
    }
    free(dyn_md.data);
    DynBuf dyn_js = {0};
    SkiveOutBuf out_js = { .ctx = &dyn_js, .append = dynbuf_append };
    rc = vt->extract_json((const uint8_t *)minimal_pdf, strlen(minimal_pdf), 1, 0, &out_js, &stats);
    if (rc != SKIVE_OK || dyn_js.len == 0) {
        fprintf(stderr, "self-test FAIL: vtable extract_json failed rc=%d len=%zu\n", rc, dyn_js.len);
        free(dyn_js.data);
        return 1;
    }
    free(dyn_js.data);

    printf("PASS C-ABI self-test (v%s, >1KiB header, non-null 0B sentinel, with_options, budget, vtable)\n",
           SKIVE_VERSION_STRING);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "self-test") == 0) {
        return run_self_test();
    }

    if (argc < 3) {
        fprintf(stderr,
                "usage: %s self-test | <header|utf8|markdown|json|vtable> <pdf> [threads] [mem_budget_bytes] | "
                "<utf8-opts|markdown-opts|json-opts> <pdf> <threads> <flags> [mem_budget_bytes]\n",
                argv[0]);
        return 2;
    }

    const char *mode = argv[1];
    const char *path = argv[2];
    uint32_t threads = 1;
    size_t mem_budget_bytes = 0;
    if (argc >= 4) {
        long parsed = strtol(argv[3], NULL, 10);
        if (parsed > 0) threads = (uint32_t)parsed;
    }

    size_t pdf_len = 0;
    uint8_t *pdf = read_entire_file(path, &pdf_len);
    if (!pdf) return 1;

    int exit_code = 0;

    if (strcmp(mode, "header") == 0) {
        int32_t ver = skive_parse_header(pdf, pdf_len);
        if (ver < 0) {
            fprintf(stderr, "verify-c-abi: skive_parse_header failed for '%s'\n", path);
            exit_code = 1;
        } else {
            printf("PDF %d.%d\n", ver / 10, ver % 10);
        }
    } else if (strcmp(mode, "utf8") == 0 || strcmp(mode, "markdown") == 0 || strcmp(mode, "json") == 0) {
        if (argc >= 5) {
            mem_budget_bytes = (size_t)strtoull(argv[4], NULL, 10);
        }
        uint8_t *out_ptr = NULL;
        size_t out_len = 0;
        int32_t rc = SKIVE_ERR_INVALID_ARG;
        if (strcmp(mode, "utf8") == 0) {
            rc = skive_extract_utf8_alloc(pdf, pdf_len, threads, mem_budget_bytes, &out_ptr, &out_len);
        } else if (strcmp(mode, "markdown") == 0) {
            rc = skive_extract_markdown_alloc(pdf, pdf_len, threads, mem_budget_bytes, &out_ptr, &out_len);
        } else {
            rc = skive_extract_json_alloc(pdf, pdf_len, threads, mem_budget_bytes, &out_ptr, &out_len);
        }
        if (rc != SKIVE_OK) {
            fprintf(stderr, "verify-c-abi: mode=%s threads=%u failed rc=%d for '%s'\n", mode, threads, rc, path);
            exit_code = 1;
        } else if (out_ptr == NULL) {
            fprintf(stderr, "verify-c-abi: mode=%s returned NULL out_ptr on SKIVE_OK\n", mode);
            exit_code = 1;
        } else {
            exit_code = write_stdout_all(out_ptr, out_len);
        }
        skive_free_buffer(out_ptr, out_len);
    } else if (strcmp(mode, "utf8-opts") == 0 || strcmp(mode, "markdown-opts") == 0 || strcmp(mode, "json-opts") == 0) {
        uint32_t flags = 0;
        if (argc >= 5) {
            flags = (uint32_t)strtoul(argv[4], NULL, 10);
        }
        if (argc >= 6) {
            mem_budget_bytes = (size_t)strtoull(argv[5], NULL, 10);
        }
        SkiveExtractOptions opts = {
            .threads = threads,
            .flags = flags,
            .mem_budget_bytes = mem_budget_bytes
        };
        uint8_t *out_ptr = NULL;
        size_t out_len = 0;
        int32_t rc = SKIVE_ERR_INVALID_ARG;
        if (strcmp(mode, "utf8-opts") == 0) {
            rc = skive_extract_utf8_with_options(pdf, pdf_len, &opts, &out_ptr, &out_len);
        } else if (strcmp(mode, "markdown-opts") == 0) {
            rc = skive_extract_markdown_with_options(pdf, pdf_len, &opts, &out_ptr, &out_len);
        } else {
            rc = skive_extract_json_with_options(pdf, pdf_len, &opts, &out_ptr, &out_len);
        }
        if (rc != SKIVE_OK) {
            fprintf(stderr, "verify-c-abi: mode=%s threads=%u flags=%u failed rc=%d for '%s'\n",
                    mode, threads, flags, rc, path);
            exit_code = 1;
        } else if (out_ptr == NULL) {
            fprintf(stderr, "verify-c-abi: mode=%s returned NULL out_ptr on SKIVE_OK\n", mode);
            exit_code = 1;
        } else {
            exit_code = write_stdout_all(out_ptr, out_len);
        }
        skive_free_buffer(out_ptr, out_len);
    } else if (strcmp(mode, "vtable") == 0) {
        const SkiveEngineVTable *vt = skive_bench_vtable();
        if (!vt || vt->abi_version != SKIVE_ABI_VERSION || !vt->extract_utf8) {
            fprintf(stderr, "verify-c-abi: invalid skive_bench_vtable\n");
            exit_code = 1;
        } else {
            DynBuf dyn = {0};
            SkiveOutBuf out_buf = { .ctx = &dyn, .append = dynbuf_append };
            SkiveBenchStats stats = {0};
            int32_t rc = vt->extract_utf8(pdf, pdf_len, threads, 64u * 1024u * 1024u, &out_buf, &stats);
            if (rc != SKIVE_OK || stats.pages_processed == 0) {
                fprintf(stderr, "verify-c-abi: vtable extract_utf8 failed rc=%d pages=%llu\n",
                        rc, (unsigned long long)stats.pages_processed);
                exit_code = 1;
            } else {
                exit_code = write_stdout_all(dyn.data, dyn.len);
            }
            free(dyn.data);
        }
    } else {
        fprintf(stderr, "verify-c-abi: unknown mode '%s'\n", mode);
        exit_code = 2;
    }

    free(pdf);
    return exit_code;
}
