#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _DEFAULT_SOURCE
#endif
#include "platform/posix_pty.h"
#include <errno.h>
#include <fcntl.h>
#ifdef __APPLE__
#include <util.h>
#else
#include <pty.h>
#endif
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

bool resize_posix_pty(int master, unsigned short columns, unsigned short rows)
{
    struct winsize size = {.ws_col = columns, .ws_row = rows};
    return ioctl(master, TIOCSWINSZ, &size) == 0;
}

bool spawn_posix_pty(const PosixPtyOptions *options, PosixPty *pty)
{
    if (!options || !pty || !options->argv || !options->argv[0] || !*options->argv[0]) {
        errno = EINVAL;
        return false;
    }
    int master, slave;
    struct winsize size = {.ws_col = options->columns, .ws_row = options->rows};
    if (openpty(&master, &slave, NULL, NULL, &size) != 0) return false;

    /* Other sessions must not keep this terminal open across exec. */
    if (fcntl(master, F_SETFD, FD_CLOEXEC) < 0) goto fail;
    pid_t child = fork();
    if (child < 0) goto fail;
    if (child == 0) {
        close(master);
        if (setsid() < 0 || ioctl(slave, TIOCSCTTY, 0) < 0) _exit(126);
        if (!options->pipe_io && (dup2(slave, STDIN_FILENO) < 0 ||
                                 dup2(slave, STDOUT_FILENO) < 0)) _exit(126);
        if (!options->pipe_error && dup2(slave, STDERR_FILENO) < 0) _exit(126);
        if (slave > STDERR_FILENO) close(slave);
        if (options->working_directory && *options->working_directory &&
            chdir(options->working_directory) != 0) {
            _exit(126);
        }
        execvp(options->argv[0], options->argv);
        _exit(127);
    }

    close(slave);
    pty->master = master;
    pty->child = child;
    return true;

fail: {
        int saved = errno;
        close(master);
        close(slave);
        errno = saved;
        return false;
    }
}
