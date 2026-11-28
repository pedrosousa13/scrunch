/* mozjpeg, the fallback when jpegli fails. See scrunch_jpeg.h. */
#include <stdio.h>

#include <jpeglib.h>

#include "scrunch_jpeg.h"

#define ENC(name) jpeg_##name
#define SHIM_NAME scrunch_mozjpeg_encode
#include "encode_template.h"
