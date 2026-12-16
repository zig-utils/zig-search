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

typedef enum zig_search_status {
  ZIG_SEARCH_OK = 0,
  ZIG_SEARCH_INVALID_ARGUMENT = 1
} zig_search_status;

/* Library version encoded as major * 10000 + minor * 100 + patch. */
uint32_t zig_search_version_v1(void);

#ifdef __cplusplus
}
#endif

#endif /* ZIG_SEARCH_H */
