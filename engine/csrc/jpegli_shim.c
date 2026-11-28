/* jpegli, from libjxl. See scrunch_jpeg.h. */
#include <stdio.h>

#include "lib/jpegli/encode.h"
#include "scrunch_jpeg.h"

#define ENC(name) jpegli_##name
#define SHIM_NAME scrunch_jpegli_encode
#include "encode_template.h"

/* The shims allocate the output with malloc and realloc. */
void scrunch_jpeg_free(uint8_t *buffer) { free(buffer); }
