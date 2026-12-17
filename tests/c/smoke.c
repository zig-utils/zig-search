/* Links the static library through the public header and checks the full C ABI end to end. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "zig_search.h"

int main(void) {
  if (zig_search_version_v1() > 999999u) return 1;

  unsigned long tag = (unsigned long)time(NULL);
  char path[256];
  snprintf(path, sizeof(path), "/tmp/zig_search_c_smoke_%lu", tag);
  char snap[256];
  snprintf(snap, sizeof(snap), "/tmp/zig_search_c_smoke_snap_%lu", tag);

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
  if (strstr((const char *)got, "Dune") == NULL) return 6;
  zig_search_free_v1(got, got_len);

  const char *q = "{\"q\":\"hobbit\",\"filter\":\"year < 1950\",\"count\":true}";
  uint8_t *res = NULL;
  size_t res_len = 0;
  if (zig_search_search_v1(col, q, strlen(q), &res, &res_len) != ZIG_SEARCH_OK) return 7;
  if (strstr((const char *)res, "The Hobbit") == NULL) return 8;
  zig_search_free_v1(res, res_len);

  const char *vq = "{\"vector\":{\"field\":\"emb\",\"values\":[0,1,0,0],\"k\":1}}";
  if (zig_search_search_v1(col, vq, strlen(vq), &res, &res_len) != ZIG_SEARCH_OK) return 9;
  if (strstr((const char *)res, "Dune") == NULL) return 10;
  zig_search_free_v1(res, res_len);

  if (zig_search_stats_v1(col, &res, &res_len) != ZIG_SEARCH_OK) return 11;
  if (strstr((const char *)res, "\"documents\":2") == NULL) return 12;
  zig_search_free_v1(res, res_len);

  if (zig_search_snapshot_v1(col, snap) != ZIG_SEARCH_OK) return 13;
  if (zig_search_delete_v1(col, "1", 1) != ZIG_SEARCH_OK) return 14;
  if (zig_search_commit_v1(col) != ZIG_SEARCH_OK) return 15;
  if (zig_search_optimize_v1(col) != ZIG_SEARCH_OK) return 16;

  zig_search_close_v1(col);
  return 0;
}
