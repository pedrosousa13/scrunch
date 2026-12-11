#ifndef SCRUNCH_GHOSTSCRIPT_H
#define SCRUNCH_GHOSTSCRIPT_H
#include <stddef.h>

/* Runs Ghostscript with argv (argv[0] is the program name) on the file descriptors `input`
 * (read) and `output` (written), which argv names as "scrunch-input.pdf" and
 * "scrunch-output.pdf". Returns Ghostscript's code: 0 on success, negative on an error. Up to
 * errors_size - 1 bytes of what Ghostscript printed as errors go in `errors`. */
int scrunch_gs_run(int input, int output, int argc, const char *const *argv, char *errors, size_t errors_size);

#endif
