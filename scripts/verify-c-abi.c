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

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: %s <header|utf8|markdown|json|vtable> <pdf> [threads] [mem_budget_bytes]\n", argv[0]);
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
    if (argc >= 5) {
        unsigned long long parsed_budget = strtoull(argv[4], NULL, 10);
        mem_budget_bytes = (size_t)parsed_budget;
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
