#pragma once
#include <stdbool.h>
#include "config.h"
#include "ipc/share.h"
#include <termole/tui.h>
#include "termole_licenses.h"
#include <stdio.h>
#include <string.h>
#ifdef _WIN32
#include <wchar.h>
#include <windows.h>
typedef wchar_t cli_char;
#define CLI_EQ(arg, literal) (wcscmp(arg, L##literal) == 0)
#else
typedef char cli_char;
#define CLI_EQ(arg, literal) (strcmp(arg, literal) == 0)
#endif

typedef struct {
    startup_config config;
    const cli_char *path, *script;
    tui_options tui;
    bool borderless, share;
    bool pipe_io;
    bool pipe_error;
    int first;
} cli_options;

static int parse_cli(int argc, cli_char **argv, cli_options *options)
{
    if (argc > 1 && CLI_EQ(argv[1], "cli")) return share_cli(argc - 2, argv + 2);
    const char *usage = "Usage: termole [--share] [-T TITLE] [-W COLSxROWS] [-c FILE] [--script FILE] [--pipe [--stderr]] [[-e | --] PROGRAM [ARG ...]]\n";
    const cli_char *path = NULL, *script = NULL, *title = NULL, *grid = NULL;
    int i = 1;
    for (; i < argc; ++i) {
        if (CLI_EQ(argv[i], "--version")) {
            return puts("Termole " TERMOLE_VERSION) < 0 ? 1 : 0;
        }
        if (CLI_EQ(argv[i], "--licenses")) {
            return fputs((const char *)termole_licenses, stdout) < 0 ? 1 : 0;
        }
        if (CLI_EQ(argv[i], "--help")) {
            fputs(usage, stdout);
            puts("       termole [--pipe [--stderr]] [--borderless] --js FILE [-- ARG ...]");
            puts("       termole cli list --server PID | cli info (--server PID --id ID | --current)");
            puts("       termole --version | --licenses");
            return 0;
        }
        if (CLI_EQ(argv[i], "-c") || CLI_EQ(argv[i], "--config")) {
            if (++i >= argc || !argv[i][0]) goto invalid;
            path = argv[i];
#ifdef _WIN32
        } else if (!wcsncmp(argv[i], L"--config=", 9)) {
#else
        } else if (!strncmp(argv[i], "--config=", 9)) {
#endif
            path = argv[i] + 9;
            if (!*path) goto invalid;
        } else if (CLI_EQ(argv[i], "--script")) {
            if (++i >= argc || !argv[i][0]) goto invalid;
            script = argv[i];
        } else if (CLI_EQ(argv[i], "-T") || CLI_EQ(argv[i], "--title")) {
            if (++i == argc) goto invalid;
            title = argv[i];
        } else if (CLI_EQ(argv[i], "-W")) {
            if (++i == argc) goto invalid;
            grid = argv[i];
        } else if (CLI_EQ(argv[i], "--js")) {
            if (++i >= argc || !argv[i][0]) goto invalid;
            options->tui.path = argv[i++];
            if (i < argc) {
                if (!CLI_EQ(argv[i], "--")) goto invalid;
                ++i;
            }
            options->tui.args = (const tui_char *const *)(argv + i);
            options->tui.count = argc - i;
            options->tui.pipe_io = options->pipe_io;
            options->tui.pipe_error = options->pipe_error;
            break;
        } else if (CLI_EQ(argv[i], "--borderless")) options->borderless = true;
        else if (CLI_EQ(argv[i], "--share")) options->share = true;
        else if (CLI_EQ(argv[i], "--pipe")) options->pipe_io = true;
        else if (CLI_EQ(argv[i], "--stderr")) options->pipe_error = true;
        else if (CLI_EQ(argv[i], "--") || CLI_EQ(argv[i], "-e")) {
            if (++i == argc) goto invalid;
            break;
        } else if (argv[i][0] == '-') goto invalid;
        else break;
    }
    if ((options->pipe_error && !options->pipe_io) || (options->pipe_io && !options->tui.path && i == argc) ||
        (!options->tui.path && i < argc && !argv[i][0])) goto invalid;
    options->first = i;
    options->path = path;
    options->script = script;
    if (!config_prepare(path, script, NULL, &options->config)) return 2;
    if (grid) {
        char text[32];
        size_t n = 0;
        while (grid[n]) {
            if (n == sizeof(text)-1 || (unsigned)grid[n] > 127) goto invalid;
            text[n] = (char)grid[n];
            ++n;
        }
        text[n] = 0;
        if (!config_assign(&options->config, "main", "initial-window-size-chars", text)) goto invalid;
    }
    if (title) {
#ifdef _WIN32
        if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, title, -1, options->config.title,
                                 sizeof(options->config.title), NULL, NULL)) goto invalid;
        options->config.has_title = true;
#else
        if (!config_assign(&options->config, "main", "title", title)) goto invalid;
#endif
    }
    if (!share_prepare(options->share, options->pipe_io)) return 1;
    return -1;
invalid:
    fputs(usage, stderr);
    return 2;
}
#undef CLI_EQ
