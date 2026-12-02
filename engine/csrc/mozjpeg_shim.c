/* mozjpeg: the fallback encoder when jpegli fails, and the lossless rewrite, which reads the
 * input JPEG's coefficients. See scrunch_jpeg.h. */
#include <stdio.h>

#include <jpeglib.h>

#include "scrunch_jpeg.h"

#define ENC(name) jpeg_##name
#define SHIM_NAME scrunch_mozjpeg_encode
/* mozjpeg's fastest profile, as libjpeg-turbo encodes: baseline scans, no trellis
 * quantization, the standard Huffman tables. */
#define FAST_BEFORE_DEFAULTS(cinfo) \
  jpeg_c_set_int_param((cinfo), JINT_COMPRESS_PROFILE, JCP_FASTEST)
#define FAST_AFTER_DEFAULTS(cinfo) ((cinfo)->optimize_coding = FALSE)
#include "encode_template.h"

/* The lossless rewrite (scrunch_jpeg.h). It reuses the template's state, error handler and
 * destination: the decompressor's errors longjmp to the same place as the compressor's. */
typedef struct {
  shim_state out;
  struct jpeg_decompress_struct dinfo;
  struct jpeg_error_mgr src_err;
} transcode_state;

int scrunch_mozjpeg_transcode(const uint8_t *input, size_t input_len,
                              const scrunch_jpeg_marker *markers, size_t marker_count,
                              uint8_t **out, size_t *out_len) {
  *out = NULL;
  *out_len = 0;
  if (input == NULL || input_len == 0) return 2;
  transcode_state *state = calloc(1, sizeof(transcode_state));
  if (state == NULL) return 3;
  shim_state *o = &state->out;
  state->dinfo.err = jpeg_std_error(&state->src_err);
  state->src_err.error_exit = shim_error_exit;
  state->src_err.output_message = shim_output_message;
  state->dinfo.client_data = o;
  o->cinfo.err = jpeg_std_error(&o->err);
  o->err.error_exit = shim_error_exit;
  o->err.output_message = shim_output_message;
  o->cinfo.client_data = o;
  if (setjmp(o->jump)) {
    jpeg_destroy_compress(&o->cinfo);
    jpeg_destroy_decompress(&state->dinfo);
    free(o->buffer);
    free(state);
    return 1;
  }
  jpeg_create_decompress(&state->dinfo);
  jpeg_create_compress(&o->cinfo);
  jpeg_mem_src(&state->dinfo, input, (unsigned long)input_len);
  jpeg_read_header(&state->dinfo, TRUE);
  jvirt_barray_ptr *coefficients = jpeg_read_coefficients(&state->dinfo);
  if (state->src_err.num_warnings != 0) longjmp(o->jump, 1);
  jpeg_copy_critical_parameters(&state->dinfo, &o->cinfo);
  jpeg_simple_progression(&o->cinfo);
  o->cinfo.optimize_coding = TRUE;
  o->dest.init_destination = shim_init_destination;
  o->dest.empty_output_buffer = shim_empty_output_buffer;
  o->dest.term_destination = shim_term_destination;
  o->cinfo.dest = &o->dest;
  jpeg_write_coefficients(&o->cinfo, coefficients);
  for (size_t i = 0; i < marker_count; i++) {
    const scrunch_jpeg_marker *m = &markers[i];
    jpeg_write_marker(&o->cinfo, m->marker, m->data, (unsigned int)m->len);
  }
  jpeg_finish_compress(&o->cinfo);
  jpeg_finish_decompress(&state->dinfo);
  if (state->src_err.num_warnings != 0) longjmp(o->jump, 1);
  jpeg_destroy_compress(&o->cinfo);
  jpeg_destroy_decompress(&state->dinfo);
  *out = o->buffer;
  *out_len = o->size;
  free(state);
  return 0;
}
