#pragma once
#include <stdbool.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char *const *argv;
    const char *working_directory;
    unsigned short columns, rows;
    bool pipe_io, pipe_error;
} PosixPtyOptions;

typedef struct {
    int master;
    pid_t child;
} PosixPty;

/* On success the caller owns master and must reap child. Errors set errno. */
bool spawn_posix_pty(const PosixPtyOptions *options, PosixPty *pty);
bool resize_posix_pty(int master, unsigned short columns, unsigned short rows);

#ifdef __cplusplus
}
#endif
