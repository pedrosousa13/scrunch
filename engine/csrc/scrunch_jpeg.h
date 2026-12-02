/* C shims around the JPEG encoders (jpegli, mozjpeg) and mozjpeg's lossless rewrite, which
 * also reads the input JPEG. Rust calls only these functions.
 *
 * libjpeg-style libraries report errors, in compression and decompression alike, by calling
 * error_exit, which must not return. The shims catch it with setjmp/longjmp, inside C, and
 * return an error code instead, so no Rust panic or C++ exception ever crosses a C or C++
 * frame. jpegli is built with -fno-exceptions. */
#ifndef SCRUNCH_JPEG_H
#define SCRUNCH_JPEG_H

#include <stddef.h>
#include <stdint.h>

/* A metadata segment to copy into the output: marker 0xE1..0xEF (APPn) or 0xFE (COM). */
typedef struct {
  uint8_t marker;
  const uint8_t *data;
  size_t len;
} scrunch_jpeg_marker;

typedef struct {
  /* RGB8 (or one gray byte per pixel when gray is set), rows top to bottom, no padding. */
  const uint8_t *pixels;
  uint32_t width;
  uint32_t height;
  int gray;
  /* 1..100, libjpeg scale. */
  int quality;
  /* Nonzero: the encoder's fastest settings (baseline scans, the standard Huffman tables),
   * for an image too large for the full encode to end in time. Larger output. */
  int fast;
  const scrunch_jpeg_marker *markers;
  size_t marker_count;
} scrunch_jpeg_params;

/* Encode with jpegli or mozjpeg: progressive, optimized Huffman tables, unless params->fast.
 * Return 0 and set *out (free with scrunch_jpeg_free) and *out_len on success; nonzero with
 * *out NULL on failure. */
int scrunch_jpegli_encode(const scrunch_jpeg_params *params, uint8_t **out, size_t *out_len);
int scrunch_mozjpeg_encode(const scrunch_jpeg_params *params, uint8_t **out, size_t *out_len);
void scrunch_jpeg_free(uint8_t *buffer);

/* Rewrite a JPEG without decoding its pixels, as jpegtran does, with mozjpeg: the same DCT
 * coefficients, written as progressive scans with optimized Huffman tables, plus `markers`.
 * The input's own APPn and COM segments are not copied; pass the ones to keep. Any libjpeg
 * warning (corrupt or truncated data) is a failure: the output would not be the same image.
 * Return 0 and set *out (free with scrunch_jpeg_free) and *out_len on success; nonzero with
 * *out NULL on failure. */
int scrunch_mozjpeg_transcode(const uint8_t *input, size_t input_len,
                              const scrunch_jpeg_marker *markers, size_t marker_count,
                              uint8_t **out, size_t *out_len);

#endif
