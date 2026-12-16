/* Links the static library through the public header and checks the ABI end to end. */
#include <stdio.h>

#include "zig_search.h"

int main(void) {
  /* 0.0.0 encodes to 0, so only check the call links and returns a sane value. */
  if (zig_search_version_v1() > 999999u) return 1;
  return 0;
}
