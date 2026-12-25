#define _POSIX_C_SOURCE 200809L
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>

/* Runs as the child of Termole on an isolated Xvfb display. */
int main(void)
{
    if (!isatty(STDIN_FILENO) || !isatty(STDOUT_FILENO)) return 1;
    struct winsize size;
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size) || size.ws_col != 93 || size.ws_row != 27) return 7;
    Display *display = XOpenDisplay(NULL);
    if (!display) return 2;
    Window root = DefaultRootWindow(display), parent, *children = NULL, window = None;
    unsigned count = 0;
    if (!XQueryTree(display, root, &root, &parent, &children, &count)) return 3;
    for (unsigned i = 0; i < count; ++i) {
        char *name = NULL;
        if (XFetchName(display, children[i], &name)) {
            if (strcmp(name, "Termole configuration test") == 0) window = children[i];
            XFree(name);
        }
    }
    XFree(children);
    if (!window) return 4;
    printf("\033[2J\033[H\033[41;37mMMMM\033[0m");
    fflush(stdout);
    for (int i = 0; i < 100; ++i) {
        nanosleep(&(struct timespec){0, 20000000}, NULL);
        XImage *image = XGetImage(display, window, 0, 0, 100, 20, AllPlanes, ZPixmap);
        if (!image) return 5;
        int red = 0, white = 0, background = 0;
        for (int y = 0; y < 20; ++y) {
            for (int x = 0; x < 100; ++x) {
                unsigned long pixel = XGetPixel(image, x, y);
                if (pixel == 0x123456) ++background;
                if ((pixel >> 16) > 150 && (pixel & 255) < 80) ++red;
                if ((pixel & 255) > 135 && ((pixel >> 8) & 255) > 135) ++white;
            }
        }
        XDestroyImage(image);
        if (red > 50 && white > 10 && background > 50) {
            XCloseDisplay(display);
            return 0;
        }
    }
    return 6;
}
