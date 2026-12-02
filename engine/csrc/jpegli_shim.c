/* jpegli, from libjxl. See scrunch_jpeg.h. */
#include <stdio.h>

#include "lib/jpegli/encode.h"
#include "scrunch_jpeg.h"

#define ENC(name) jpegli_##name
#define SHIM_NAME scrunch_jpegli_encode
/* Sequential (baseline) scans with the standard Huffman tables: one pass over the image. */
#define FAST_BEFORE_DEFAULTS(cinfo) ((void)(cinfo))
#define FAST_AFTER_DEFAULTS(cinfo)                                                             \
  do {                                                                                         \
    jpegli_set_progressive_level((cinfo), 0);                                                  \
    (cinfo)->optimize_coding = FALSE;                                                          \
  } while (0)
#include "encode_template.h"

/* The shims allocate the output with malloc and realloc. */
void scrunch_jpeg_free(uint8_t *buffer) { free(buffer); }
