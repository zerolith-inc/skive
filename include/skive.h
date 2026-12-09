#ifndef SKIVE_H
#define SKIVE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SKIVE_VERSION_MAJOR 0u
#define SKIVE_VERSION_MINOR 1u
#define SKIVE_VERSION_PATCH 0u
#define SKIVE_VERSION_STRING "0.1.0"
#define SKIVE_ABI_VERSION 1u

typedef enum SkiveErrorCode {
    SKIVE_OK = 0,
    SKIVE_ERR_INVALID_ARG = 1,
    SKIVE_ERR_INVALID_PDF = 2,
    SKIVE_ERR_UNSUPPORTED_FEATURE = 3,
    SKIVE_ERR_ENCRYPTED = 4,
    SKIVE_ERR_MEMORY_BUDGET_EXCEEDED = 5,
    SKIVE_ERR_TIMEOUT = 6,
    SKIVE_ERR_IO_ERROR = 7,
    SKIVE_ERR_INTERNAL_ERROR = 8,
    SKIVE_ERR_NOT_IMPLEMENTED = 9
} SkiveErrorCode;

typedef struct SkiveBenchStats {
    uint64_t pages_processed;
    uint64_t glyphs_extracted;
    uint64_t streams_decompressed_bytes;
    uint64_t needs_ocr_pages;
    uint64_t peak_arena_bytes;
} SkiveBenchStats;

typedef int32_t (*SkiveAppendFn)(void *ctx, const uint8_t *data_ptr, size_t data_len);

typedef struct SkiveOutBuf {
    void *ctx;
    SkiveAppendFn append;
} SkiveOutBuf;

typedef int32_t (*SkiveExtractUtf8Fn)(
    const uint8_t *pdf_ptr,
    size_t pdf_len,
    uint32_t threads,
    size_t mem_budget_bytes,
    SkiveOutBuf *out_buf,
    SkiveBenchStats *out_stats
);

typedef struct SkiveEngineVTable {
    uint32_t abi_version;
    const char *name;
    SkiveExtractUtf8Fn extract_utf8;
} SkiveEngineVTable;

/**
 * Parses the PDF header version (`major * 10 + minor`), or returns `-1` on error.
 */
int32_t skive_parse_header(const uint8_t *ptr, size_t len);

/**
 * Extracts deterministic UTF-8 text (page-delimited by `\f`) into a newly allocated buffer.
 * Pass `mem_budget_bytes == 0` for unlimited memory, or a byte ceiling to enforce `SKIVE_ERR_MEMORY_BUDGET_EXCEEDED`.
 * On `SKIVE_OK`, caller must release `*out_ptr` via `skive_free_buffer(*out_ptr, *out_len)`.
 */
int32_t skive_extract_utf8_alloc(
    const uint8_t *pdf_ptr,
    size_t pdf_len,
    uint32_t threads,
    size_t mem_budget_bytes,
    uint8_t **out_ptr,
    size_t *out_len
);

/**
 * Extracts deterministic GFM Markdown with reading-order and table recovery into a newly allocated buffer.
 * Pass `mem_budget_bytes == 0` for unlimited memory, or a byte ceiling to enforce `SKIVE_ERR_MEMORY_BUDGET_EXCEEDED`.
 * On `SKIVE_OK`, caller must release `*out_ptr` via `skive_free_buffer(*out_ptr, *out_len)`.
 */
int32_t skive_extract_markdown_alloc(
    const uint8_t *pdf_ptr,
    size_t pdf_len,
    uint32_t threads,
    size_t mem_budget_bytes,
    uint8_t **out_ptr,
    size_t *out_len
);

/**
 * Extracts deterministic Grounded JSON (`pages[]`, `triage`, `needs_ocr`, `markdown`, `blocks[]`,
 * `tables[]`, `spans[]`) into a newly allocated buffer.
 * Pass `mem_budget_bytes == 0` for unlimited memory, or a byte ceiling to enforce `SKIVE_ERR_MEMORY_BUDGET_EXCEEDED`.
 * On `SKIVE_OK`, caller must release `*out_ptr` via `skive_free_buffer(*out_ptr, *out_len)`.
 */
int32_t skive_extract_json_alloc(
    const uint8_t *pdf_ptr,
    size_t pdf_len,
    uint32_t threads,
    size_t mem_budget_bytes,
    uint8_t **out_ptr,
    size_t *out_len
);

/**
 * Releases a buffer allocated by `skive_extract_*_alloc`. Safe to call with `NULL` or `len == 0`.
 */
void skive_free_buffer(uint8_t *ptr, size_t len);

/**
 * Returns the frozen benchmark engine vtable.
 */
const SkiveEngineVTable *skive_bench_vtable(void);

#ifdef __cplusplus
}
#endif

#endif /* SKIVE_H */
