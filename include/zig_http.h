/*
 * zig-http C ABI.
 *
 * The server is a Zig library: handlers are Zig functions. All that crosses the C ABI is the
 * version, so that a host can check which library it has loaded. Symbols carry a `_v1` suffix.
 */
#ifndef ZIG_HTTP_H
#define ZIG_HTTP_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* major * 10000 + minor * 100 + patch */
uint32_t http_version_v1(void);

#ifdef __cplusplus
}
#endif

#endif
