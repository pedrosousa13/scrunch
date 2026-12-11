/* Runs Ghostscript (libgs, linked into the engine, which only the decoder helper links) on two
 * open file descriptors (#134). Ghostscript opens files only through the callouts below: the
 * names INPUT_NAME and OUTPUT_NAME map to the descriptors, and every other file it asks for is
 * refused. Its own init files and fonts are compiled in (COMPILE_INITS), so it needs no file of
 * its own. Scratch files go through Ghostscript's default, in the process's temporary folder,
 * the helper's own sandbox container. */
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "iapi.h"
#include "gp.h"
#include "ierrors.h"

#include "scrunch_ghostscript.h"

#define INPUT_NAME "scrunch-input.pdf"
#define OUTPUT_NAME "scrunch-output.pdf"

struct run {
    int input;
    int output;
    char *errors;
    size_t errors_size;
    size_t errors_len;
};

static int open_file(const gs_memory_t *mem, void *secret, const char *name, const char *mode, gp_file **file)
{
    struct run *run = secret;
    int fd;
    if (strcmp(name, INPUT_NAME) == 0 && mode[0] == 'r')
        fd = run->input;
    else if (strcmp(name, OUTPUT_NAME) == 0 && mode[0] == 'w')
        fd = run->output;
    else
        return gs_error_invalidfileaccess;
    gp_file *f = gp_file_FILE_alloc(mem);
    if (f == NULL)
        return gs_error_VMerror;
    int copy = dup(fd);
    FILE *stream = copy < 0 ? NULL : fdopen(copy, mode[0] == 'r' ? "rb" : "wb");
    if (stream == NULL && copy >= 0)
        close(copy);
    if (stream != NULL && fseeko(stream, 0, SEEK_SET) != 0) {
        fclose(stream);
        stream = NULL;
    }
    if (gp_file_FILE_set(f, stream, fclose) != 0)
        return gs_error_invalidfileaccess;
    *file = f;
    return 0;
}

static int refuse_pipe(const gs_memory_t *mem, void *secret, const char *name, char *rname, const char *mode,
                       gp_file **file)
{
    return gs_error_invalidfileaccess;
}

static int refuse_printer(const gs_memory_t *mem, void *secret, char *name, int binary, gp_file **file)
{
    return gs_error_invalidfileaccess;
}

static int refuse_handle(const gs_memory_t *mem, void *secret, char *name, const char *mode, gp_file **file)
{
    return gs_error_invalidfileaccess;
}

/* Keeps what Ghostscript prints, up to the buffer's size, for the error message. */
static int GSDLLCALL keep_errors(void *handle, const char *text, int len)
{
    struct run *run = handle;
    if (run->errors_size == 0)
        return len;
    size_t room = run->errors_size > run->errors_len + 1 ? run->errors_size - run->errors_len - 1 : 0;
    size_t n = (size_t)len < room ? (size_t)len : room;
    memcpy(run->errors + run->errors_len, text, n);
    run->errors_len += n;
    run->errors[run->errors_len] = 0;
    return len;
}

static int GSDLLCALL no_input(void *handle, char *buf, int len) { return 0; }

/* One run at a time: Ghostscript keeps some state per process. */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

int scrunch_gs_run(int input, int output, int argc, const char *const *argv, char *errors, size_t errors_size)
{
    struct run run = {input, output, errors, errors_size, 0};
    if (errors_size > 0)
        errors[0] = 0;
    gsapi_fs_t fs = {open_file, refuse_pipe, NULL, refuse_printer, refuse_handle};
    void *instance = NULL;
    pthread_mutex_lock(&lock);
    int code = gsapi_new_instance(&instance, &run);
    if (code >= 0) {
        gsapi_set_stdio(instance, no_input, keep_errors, keep_errors);
        code = gsapi_add_fs(instance, &fs, &run);
        if (code >= 0)
            code = gsapi_set_arg_encoding(instance, GS_ARG_ENCODING_UTF8);
        if (code >= 0)
            code = gsapi_init_with_args(instance, argc, (char **)argv);
        int exit_code = gsapi_exit(instance);
        if (code == 0 || code == gs_error_Quit)
            code = exit_code;
        gsapi_delete_instance(instance);
    }
    pthread_mutex_unlock(&lock);
    return code;
}
