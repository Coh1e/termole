#include "platform/posix_pty.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

static int reap(PosixPty pty)
{
    int status;
    int ok = waitpid(pty.child, &status, 0) == pty.child && WIFEXITED(status) &&
             WEXITSTATUS(status) == 0;
    close(pty.master);
    return ok;
}

int main(int argc, char **argv)
{
    if (argc == 2) {
        struct winsize size;
        if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size) || size.ws_col != 93 || size.ws_row != 27)
            return 2;
        if (fcntl(atoi(argv[1]), F_GETFD) != -1 || errno != EBADF) return 3;
        return 0;
    }

    char *first_args[] = {"/bin/sh", "-c", "exit 0", NULL};
    PosixPtyOptions options = {first_args, NULL, 80, 24, false, false};
    PosixPty first, second;
    if (!spawn_posix_pty(&options, &first)) return 1;
    char fd[32];
    snprintf(fd, sizeof fd, "%d", first.master);
    char *second_args[] = {argv[0], fd, NULL};
    options.argv = second_args;
    options.columns = 93;
    options.rows = 27;
    int ok = spawn_posix_pty(&options, &second) && reap(second);
    return reap(first) && ok ? 0 : 1;
}
