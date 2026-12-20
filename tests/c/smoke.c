/* Links the static library through the public header and checks the full C ABI end to end. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#if defined(_WIN32)
#include <process.h>
#define getpid_compat() ((unsigned long)_getpid())
#else
#include <dirent.h>
#include <unistd.h>
#define getpid_compat() ((unsigned long)getpid())
#endif

#include "zig_search.h"

static void remove_dir_simple(const char *dir) {
#if !defined(_WIN32)
  DIR *d = opendir(dir);
  if (d) {
    struct dirent *ent;
    char child[512];
    while ((ent = readdir(d)) != NULL) {
      if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
      snprintf(child, sizeof(child), "%s/%s", dir, ent->d_name);
      unlink(child);
    }
    closedir(d);
    rmdir(dir);
  }
#else
  (void)dir;
#endif
}

/* Bounded substring search for non-NUL-terminated buffers returned by the C ABI. */
static int contains_bytes(const uint8_t *haystack, size_t hay_len, const char *needle) {
  size_t nlen = strlen(needle);
  if (nlen == 0) return 1;
  if (haystack == NULL || hay_len < nlen) return 0;
  for (size_t i = 0; i + nlen <= hay_len; i++) {
    if (memcmp(haystack + i, needle, nlen) == 0) return 1;
  }
  return 0;
}

int main(void) {
  if (zig_search_version_v1() > 999999u) return 1;

  const char *tmp = getenv("TMPDIR");
  if (tmp == NULL || tmp[0] == '\0') tmp = "/tmp";
  unsigned long tag = (unsigned long)time(NULL);
  unsigned long pid = getpid_compat();
  char path[384];
  snprintf(path, sizeof(path), "%s/zig_search_c_smoke_%lu_%lu", tmp, tag, pid);
  char snap[384];
  snprintf(snap, sizeof(snap), "%s/zig_search_c_smoke_snap_%lu_%lu", tmp, tag, pid);

  const char *schema =
      "{\"fields\":[\"title\"],\"columns\":[{\"name\":\"year\",\"type\":\"int\"}],"
      "\"vectors\":[{\"name\":\"emb\",\"dims\":4,\"metric\":\"cosine\",\"quantization\":\"int8\"}],"
      "\"sync\":false}";

  zig_search_collection *col = NULL;
  if (zig_search_open_v1(path, schema, &col) != ZIG_SEARCH_OK || col == NULL) {
    fprintf(stderr, "open failed: %s\n", zig_search_last_error_v1());
    return 2;
  }

  const char *docs =
      "{\"id\":\"1\",\"title\":\"The Hobbit\",\"year\":1937,\"emb\":[1,0,0,0]}\n"
      "{\"id\":\"2\",\"title\":\"Dune\",\"year\":1965,\"emb\":[0,1,0,0]}\n";
  if (zig_search_put_v1(col, docs, strlen(docs)) != ZIG_SEARCH_OK) return 3;
  if (zig_search_commit_v1(col) != ZIG_SEARCH_OK) return 4;

  uint8_t *got = NULL;
  size_t got_len = 0;
  if (zig_search_get_v1(col, "2", 1, &got, &got_len) != ZIG_SEARCH_OK) return 5;
  if (!contains_bytes(got, got_len, "Dune")) return 6;
  zig_search_free_v1(got, got_len);

  const char *q = "{\"q\":\"hobbit\",\"filter\":\"year < 1950\",\"count\":true}";
  uint8_t *res = NULL;
  size_t res_len = 0;
  if (zig_search_search_v1(col, q, strlen(q), &res, &res_len) != ZIG_SEARCH_OK) return 7;
  if (!contains_bytes(res, res_len, "The Hobbit")) return 8;
  zig_search_free_v1(res, res_len);

  const char *vq = "{\"vector\":{\"field\":\"emb\",\"values\":[0,1,0,0],\"k\":1}}";
  if (zig_search_search_v1(col, vq, strlen(vq), &res, &res_len) != ZIG_SEARCH_OK) return 9;
  if (!contains_bytes(res, res_len, "Dune")) return 10;
  zig_search_free_v1(res, res_len);

  if (zig_search_stats_v1(col, &res, &res_len) != ZIG_SEARCH_OK) return 11;
  if (!contains_bytes(res, res_len, "\"documents\":2")) return 12;
  zig_search_free_v1(res, res_len);

  if (zig_search_schema_v1(col, &res, &res_len) != ZIG_SEARCH_OK) return 17;
  if (!contains_bytes(res, res_len, "\"title\"")) return 18;
  zig_search_free_v1(res, res_len);

  if (zig_search_page_v1(col, NULL, 10, &res, &res_len) != ZIG_SEARCH_OK) return 19;
  if (!contains_bytes(res, res_len, "\"documents\":[")) return 20;
  zig_search_free_v1(res, res_len);

  if (zig_search_snapshot_v1(col, snap) != ZIG_SEARCH_OK) return 13;
  char restored[384];
  snprintf(restored, sizeof(restored), "%s/zig_search_c_smoke_rest_%lu_%lu", tmp, tag, pid);
  if (zig_search_restore_v1(snap, restored) != ZIG_SEARCH_OK) return 21;
  if (zig_search_delete_v1(col, "1", 1) != ZIG_SEARCH_OK) return 14;
  if (zig_search_commit_v1(col) != ZIG_SEARCH_OK) return 15;
  if (zig_search_optimize_v1(col) != ZIG_SEARCH_OK) return 16;

  zig_search_close_v1(col);
  remove_dir_simple(restored);
  remove_dir_simple(snap);
  remove_dir_simple(path);
  return 0;
}
