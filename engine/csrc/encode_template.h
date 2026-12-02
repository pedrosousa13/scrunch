/* The body of one shim, shared by jpegli_shim.c and mozjpeg_shim.c. Before including it,
 * define ENC(name) to the library's function name (jpegli_name or jpeg_name), SHIM_NAME, and
 * FAST_BEFORE_DEFAULTS(cinfo) and FAST_AFTER_DEFAULTS(cinfo), which choose the library's
 * fastest settings for params->fast (before and after its set_defaults). */
#include <setjmp.h>
#include <stdlib.h>

/* Errors: the encoders call error_exit, which longjmps back into SHIM_NAME. In jpegli that
 * jump crosses C++ frames, which skips their destructors. That is acceptable here because:
 * - jpegli's JPEGLI_ERROR calls error_exit directly; jpegli is built with -fno-exceptions, so
 *   no exception or unwinding is involved, only the jump.
 * - Our destination manager below never suspends, so no encoder state is left half-written
 *   waiting to be resumed.
 * - jpegli allocates its working memory from its own pools, which jpegli_destroy_compress
 *   releases on the error path, as libjpeg's API requires.
 *
 * Everything the error path touches lives on the heap, not in automatic variables, so its
 * values are still valid after longjmp. */
typedef struct {
  struct jpeg_compress_struct cinfo;
  struct jpeg_error_mgr err;
  struct jpeg_destination_mgr dest;
  jmp_buf jump;
  /* The output. Owned here until success hands it to the caller; freed exactly once. */
  unsigned char *buffer;
  size_t capacity;
  size_t size;
} shim_state;

static void shim_error_exit(j_common_ptr cinfo) {
  shim_state *state = (shim_state *)cinfo->client_data;
  longjmp(state->jump, 1);
}

/* Our own in-memory destination: grows state->buffer with realloc, so state->buffer always
 * points at the one live allocation. (mozjpeg's jpeg_mem_dest frees the old buffer when it
 * grows and updates the caller's pointer only at the end, so the error path could not know
 * which buffer to free.) */
#define SHIM_INITIAL_CAPACITY 65536

static void shim_init_destination(j_compress_ptr cinfo) {
  shim_state *state = (shim_state *)cinfo->client_data;
  if (state->buffer == NULL) {
    state->buffer = malloc(SHIM_INITIAL_CAPACITY);
    if (state->buffer == NULL) longjmp(state->jump, 1);
    state->capacity = SHIM_INITIAL_CAPACITY;
  }
  state->dest.next_output_byte = state->buffer;
  state->dest.free_in_buffer = state->capacity;
}

/* Called when the buffer is full: double it and keep going. */
static boolean shim_empty_output_buffer(j_compress_ptr cinfo) {
  shim_state *state = (shim_state *)cinfo->client_data;
  size_t used = state->capacity;
  unsigned char *grown = realloc(state->buffer, used * 2);
  if (grown == NULL) longjmp(state->jump, 1); /* state->buffer is still valid and freed there. */
  state->buffer = grown;
  state->capacity = used * 2;
  state->dest.next_output_byte = grown + used;
  state->dest.free_in_buffer = state->capacity - used;
  return TRUE;
}

static void shim_term_destination(j_compress_ptr cinfo) {
  shim_state *state = (shim_state *)cinfo->client_data;
  state->size = state->capacity - state->dest.free_in_buffer;
}

static void shim_output_message(j_common_ptr cinfo) { (void)cinfo; }

int SHIM_NAME(const scrunch_jpeg_params *params, uint8_t **out, size_t *out_len) {
  *out = NULL;
  *out_len = 0;
  if (params->width == 0 || params->height == 0 || params->quality < 1 || params->quality > 100) {
    return 2;
  }
  shim_state *state = calloc(1, sizeof(shim_state));
  if (state == NULL) return 3;
  state->cinfo.err = ENC(std_error)(&state->err);
  state->err.error_exit = shim_error_exit;
  state->err.output_message = shim_output_message;
  state->cinfo.client_data = state;
  if (setjmp(state->jump)) {
    ENC(destroy_compress)(&state->cinfo);
    free(state->buffer);
    free(state);
    return 1;
  }
  ENC(create_compress)(&state->cinfo);
  state->dest.init_destination = shim_init_destination;
  state->dest.empty_output_buffer = shim_empty_output_buffer;
  state->dest.term_destination = shim_term_destination;
  state->cinfo.dest = &state->dest;
  state->cinfo.image_width = params->width;
  state->cinfo.image_height = params->height;
  state->cinfo.input_components = params->gray ? 1 : 3;
  state->cinfo.in_color_space = params->gray ? JCS_GRAYSCALE : JCS_RGB;
  if (params->fast) FAST_BEFORE_DEFAULTS(&state->cinfo);
  ENC(set_defaults)(&state->cinfo);
  ENC(set_quality)(&state->cinfo, params->quality, FALSE);
  if (params->fast) {
    FAST_AFTER_DEFAULTS(&state->cinfo);
  } else {
    ENC(simple_progression)(&state->cinfo);
    state->cinfo.optimize_coding = TRUE;
  }
  ENC(start_compress)(&state->cinfo, TRUE);
  for (size_t i = 0; i < params->marker_count; i++) {
    const scrunch_jpeg_marker *m = &params->markers[i];
    ENC(write_marker)(&state->cinfo, m->marker, m->data, (unsigned int)m->len);
  }
  size_t stride = (size_t)params->width * (params->gray ? 1 : 3);
  while (state->cinfo.next_scanline < state->cinfo.image_height) {
    JSAMPROW row = (JSAMPROW)(params->pixels + (size_t)state->cinfo.next_scanline * stride);
    ENC(write_scanlines)(&state->cinfo, &row, 1);
  }
  ENC(finish_compress)(&state->cinfo);
  ENC(destroy_compress)(&state->cinfo);
  *out = state->buffer;
  *out_len = state->size;
  free(state);
  return 0;
}
