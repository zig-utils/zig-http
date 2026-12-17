/* Links the static library through the public header. */
#include "zig_http.h"

int main(void) {
  if (http_version_v1() == 0) return 1;
  return 0;
}
