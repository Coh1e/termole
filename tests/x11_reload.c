#define _POSIX_C_SOURCE 200809L
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

static int save(const char *path, const char *text)
{
    FILE *file = fopen(path, "w");
    if (!file) return 0;
    int written = fputs(text, file);
    return fclose(file) == 0 && written >= 0;
}

static int reload(Display *d, Window win)
{
    XEvent e = {0};
    e.xkey.type = KeyPress;
    e.xkey.window = win;
    e.xkey.root = DefaultRootWindow(d);
    e.xkey.display = d;
    e.xkey.state = ControlMask | ShiftMask;
    e.xkey.keycode = XKeysymToKeycode(d, XK_F5);
    e.xkey.same_screen = True;
    int sent = XSendEvent(d, win, False, KeyPressMask, &e);
    XFlush(d);
    return sent;
}

static int matches(Display *d, Window win, const char *expected, unsigned long bg)
{
    char *title = NULL;
    if (!XFetchName(d, win, &title)) return 0;
    int ok = !strcmp(title, expected);
    XFree(title);
    if (!ok) return 0;
    XImage *image = XGetImage(d, win, 0, 0, 100, 20, AllPlanes, ZPixmap);
    if (!image) return 0;
    int red = 0, background = 0;
    for (int y = 0; y < 20; ++y) {
        for (int x = 0; x < 100; ++x) {
            unsigned long pixel = XGetPixel(image, x, y);
            if (pixel == bg) ++background;
            if ((pixel >> 16) > 150 && (pixel & 255) < 80) ++red;
        }
    }
    XDestroyImage(image);
    return red > 40 && background > 50;
}

static int probe(void)
{
    Display *d = XOpenDisplay(NULL);
    if (!d) return 2;
    Window root = DefaultRootWindow(d), parent, *children = NULL;
    unsigned count = 0;
    if (!XQueryTree(d, root, &root, &parent, &children, &count) || count != 1) return 3;
    Window win = children[0];
    XFree(children);
    printf("\033[2J\033[H\033[41m    \033[0m");
    fflush(stdout);
    for (int pass = 0; pass < 2; ++pass) {
        int seen = 0;
        for (int i = 0; i < 100 && !seen; ++i) {
            nanosleep(&(struct timespec){0, 20000000}, NULL);
            seen = matches(d, win, pass ? "After" : "Before", pass ? 0x123456 : 0x080808);
        }
        if (!seen) return 4 + pass;
        if (!pass) {
            if (!save("theme.js", "termole.set('main.title','After');"
                                  "termole.set('colors.background','123456');")) return 6;
        } else if (!save("theme.js", "termole.set('main.title','Broken');throw Error('bad theme');"))
            return 7;
        if (!reload(d, win)) return 8;
    }
    /* The resize is queued after the second reload. A repaint at the new
       width confirms that the terminal event loop has resumed. */
    XResizeWindow(d, win, 1100, 500);
    XFlush(d);
    for (int i = 0; i < 100; ++i) {
        nanosleep(&(struct timespec){0, 20000000}, NULL);
        struct winsize size;
        if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size) || size.ws_col == 93) continue;
        XImage *edge = XGetImage(d, win, 1098, 498, 1, 1, AllPlanes, ZPixmap);
        if (!edge) return 9;
        int painted = XGetPixel(edge, 0, 0) == 0x123456;
        XDestroyImage(edge);
        if (painted && matches(d, win, "After", 0x123456)) {
            XCloseDisplay(d);
            return 0;
        }
    }
    return 10;
}

int main(int argc, char **argv)
{
    if (argc == 1) return probe();
    char folder[] = "/tmp/termole-reload-XXXXXX";
    if (!mkdtemp(folder) || chdir(folder)) return 11;
    if (!save("app.js", "import './theme.js';") ||
        !save("theme.js", "termole.set('main.title','Before');"
                          "termole.set('colors.background','080808');")) return 12;
    pid_t child = fork();
    if (child == 0) {
        execl(argv[1], argv[1], "-c", argv[2], "--script", "app.js", "-e", argv[0], (char *)NULL);
        _exit(127);
    }
    int status;
    int ok = child > 0 && waitpid(child, &status, 0) == child && WIFEXITED(status);
    unlink("app.js");
    unlink("theme.js");
    if (chdir("/")) return 14;
    rmdir(folder);
    return ok ? WEXITSTATUS(status) : 13;
}
