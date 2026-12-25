#include <termole/tui.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#define PATH_TEXT(s) L##s
#else
#define PATH_TEXT(s) s
#endif
#define CHECK(test) do { if (!(test)) { fprintf(stderr, "failed: %s\n", #test); return 1; } } while (0)

static bool contains(termole_vt *vt, const char *expected)
{
    char text[4096];
    size_t len;
    return termole_vt_text(vt, text, sizeof(text), &len) == TERMOLE_CORE_OK &&
           strstr(text, expected) != NULL;
}

int main(void)
{
    termole_vt *vt = NULL;
    CHECK(termole_vt_create(80, 24, &vt) == TERMOLE_CORE_OK);
    tui_options options = {.path = PATH_TEXT("examples/tui/hello.js")};
    tui_program *app = tui_open(&options, vt, 80, 24);
    int code = -1;
    CHECK(app && tui_poll(app, &code));
    CHECK(contains(vt, "Hello Termole!") && contains(vt, "80 x 24"));
    CHECK(termole_vt_resize(vt, 60, 12) == TERMOLE_CORE_OK);
    tui_resize(app, 60, 12);
    CHECK(contains(vt, "60 x 12"));
    tui_key(app, "\033", 1);
    CHECK(!tui_poll(app, &code) && code == 0);
    tui_close(app);

    options.path = PATH_TEXT("examples/tui/confirm.js");
    for (int choose = 0; choose < 2; ++choose) {
        app = tui_open(&options, vt, 60, 12);
        CHECK(app && tui_poll(app, &code) && contains(vt, "Continue?"));
        if (choose) tui_key(app, "\t", 1);
        tui_key(app, "\r", 1);
        CHECK(!tui_poll(app, &code) && code == (choose ? 0 : 1));
        CHECK(contains(vt, choose ? "yes" : "no"));
        tui_close(app);
    }
    options.path = PATH_TEXT("tests/tui-mouse.js");
    app = tui_open(&options, vt, 60, 12);
    CHECK(app && tui_poll(app, &code));
    tui_mouse(app, "down", 3, 2);
    tui_mouse(app, "up", 3, 2);
    CHECK(!tui_poll(app, &code) && code == 42);
    tui_close(app);
    termole_vt_free(vt);
    return 0;
}
