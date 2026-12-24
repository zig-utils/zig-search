/*
 * zig-search C ABI.
 *
 * Every symbol carries a version suffix. A breaking change adds a new suffix next to the old
 * symbol rather than changing it. Option structs begin with their own size so fields can be
 * appended without breaking older callers.
 */
#ifndef ZIG_SEARCH_H
#define ZIG_SEARCH_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int32_t zig_search_status;

enum {
  ZIG_SEARCH_OK = 0,
  ZIG_SEARCH_INVALID_ARGUMENT = 1,
  ZIG_SEARCH_NOT_FOUND = 2,
  ZIG_SEARCH_EXISTS = 3,
  ZIG_SEARCH_IO_ERROR = 4,
  ZIG_SEARCH_OUT_OF_MEMORY = 5,
  ZIG_SEARCH_INTERNAL = 6
};

typedef struct zig_search_collection zig_search_collection;

/* Library version encoded as major * 10000 + minor * 100 + patch. */
uint32_t zig_search_version_v1(void);

/* Frees a buffer allocated and returned by a zig_search_*_v1 function. */
void zig_search_free_v1(uint8_t *ptr, size_t len);

/* Thread-local null-terminated message describing the most recent error, or "". */
const char *zig_search_last_error_v1(void);

/*
 * Opens an existing collection at `path`, or creates one if `schema_json` is non-NULL
 * and no collection exists there yet. A collection that is there keeps the schema it was
 * created with, whatever `schema_json` says: see zig_search_schema_v1.
 *
 * `schema_json` shape:
 *   { "id": "id", "fields": ["title"], "columns": [{"name":"year","type":"int"}],
 *     "vectors": [{"name":"emb","dims":64,"metric":"cosine","quantization":"int8"}],
 *     "sync": true }
 */
zig_search_status zig_search_open_v1(
    const char *path,
    const char *schema_json,
    zig_search_collection **out_handle);

/* Closes a collection handle and releases all associated resources. */
void zig_search_close_v1(zig_search_collection *handle);

/* Adds or replaces one JSON document, or a newline-delimited batch of JSON documents. */
zig_search_status zig_search_put_v1(
    zig_search_collection *handle,
    const char *json,
    size_t json_len);

/* Deletes a document by its string id. Returns ZIG_SEARCH_OK whether or not it existed. */
zig_search_status zig_search_delete_v1(
    zig_search_collection *handle,
    const char *id,
    size_t id_len);

/* Persists pending writes and refreshes search visibility. */
zig_search_status zig_search_commit_v1(zig_search_collection *handle);

/* Compacts segments and removes deleted tombstones. */
zig_search_status zig_search_optimize_v1(zig_search_collection *handle);

/* Retrieves a stored document JSON by id. Caller frees `*out_json` via zig_search_free_v1. */
zig_search_status zig_search_get_v1(
    zig_search_collection *handle,
    const char *id,
    size_t id_len,
    uint8_t **out_json,
    size_t *out_len);

/*
 * Executes a lexical, vector kNN, or hybrid RRF search described by `query_json`.
 * Returns a JSON response buffer; caller frees `*out_json` via zig_search_free_v1.
 */
zig_search_status zig_search_search_v1(
    zig_search_collection *handle,
    const char *query_json,
    size_t query_json_len,
    uint8_t **out_json,
    size_t *out_len);

/* Returns collection stats as JSON. Caller frees `*out_json` via zig_search_free_v1. */
zig_search_status zig_search_stats_v1(
    zig_search_collection *handle,
    uint8_t **out_json,
    size_t *out_len);

/* Creates a hard-link point-in-time snapshot at `dest_path`. */
zig_search_status zig_search_snapshot_v1(
    zig_search_collection *handle,
    const char *dest_path);

/* Restores a snapshot from `snapshot_path` into `dest_path`, in place of the collection there,
 * which must not be open. Nothing is changed when the snapshot is not whole, or when
 * `dest_path` holds anything that is not a collection's. */
zig_search_status zig_search_restore_v1(
    const char *snapshot_path,
    const char *dest_path);

/* Returns the collection schema as JSON. Caller frees `*out_json` via zig_search_free_v1. */
zig_search_status zig_search_schema_v1(
    zig_search_collection *handle,
    uint8_t **out_json,
    size_t *out_len);

/*
 * Paginates live documents using an optional opaque cursor string (NULL or "" for first page).
 * Returns JSON `{"documents":[...],"next":"..."|null}`. Caller frees `*out_json` via zig_search_free_v1.
 */
zig_search_status zig_search_page_v1(
    zig_search_collection *handle,
    const char *cursor,
    size_t limit,
    uint8_t **out_json,
    size_t *out_len);

#ifdef __cplusplus
}
#endif

#endif /* ZIG_SEARCH_H */
