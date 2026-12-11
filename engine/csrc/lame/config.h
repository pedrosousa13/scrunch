/* The configuration LAME's own configure script would write, for the engine's build of
 * libmp3lame (engine/build.rs, #139): a POSIX C compiler with the C99 headers, on macOS or
 * Linux. No SIMD intrinsics and no mpg123: the engine only encodes. */
#ifndef SCRUNCH_LAME_CONFIG_H
#define SCRUNCH_LAME_CONFIG_H

#define STDC_HEADERS 1
#define HAVE_STDINT_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FCNTL_H 1
#define HAVE_LIMITS_H 1
#define HAVE_STRCHR 1
#define HAVE_MEMCPY 1

typedef float ieee754_float32_t;
typedef double ieee754_float64_t;
typedef long double ieee854_float80_t;

#endif
