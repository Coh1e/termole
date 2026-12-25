#include "main.h"
#include "cli.h"
#include <termole/cview.h>

#include <windows.h>
#include <shellapi.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

static termole_session* g_session;
static termole_cview* g_view;

static void env_text(const wchar_t* name, wchar_t* out, size_t capacity)
{
    if (!capacity) return;
    out[0] = L'\0';
    const DWORD length = GetEnvironmentVariableW(name, out, (DWORD)capacity);
    if (length == 0 || length >= capacity) out[0] = L'\0';
}

static int env_int(const wchar_t* name, int fallback)
{
    wchar_t buffer[32];
    env_text(name, buffer, sizeof(buffer) / sizeof(buffer[0]));
    return buffer[0] ? (int)wcstol(buffer, NULL, 10) : fallback;
}

static LRESULT CALLBACK window_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
    switch (message) {
    case WM_SIZE:
        if (g_view) {
            RECT client;
            GetClientRect(window, &client);
            MoveWindow(termole_cview_hwnd(g_view), 0, 0, client.right, client.bottom, TRUE);
        }
        return 0;
    case WM_CLOSE:
        DestroyWindow(window);
        return 0;
    case WM_TIMER:
        if (wparam == 1) {
            int running = 1;
            if (termole_session_is_running(g_session, &running) == TERMOLE_STATUS_OK && !running)
                DestroyWindow(window);
        }
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    default:
        return DefWindowProcW(window, message, wparam, lparam);
    }
}

int termole_cgui_run(HINSTANCE instance, const termole_cgui_options* options, int show)
{
    WNDCLASSEXW window_class;
    memset(&window_class, 0, sizeof(window_class));
    window_class.cbSize = sizeof(window_class);
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.lpfnWndProc = window_proc;
    window_class.hInstance = instance;
    window_class.hCursor = LoadCursorW(NULL, IDC_IBEAM);
    window_class.lpszClassName = L"TermoleCGui";
    if (!RegisterClassExW(&window_class)) return 1;

    wchar_t title[128];
    env_text(L"TERMOLE_CGUI_TITLE", title, sizeof(title) / sizeof(title[0]));
    if (!title[0]) wcscpy(title, L"Termole");
    int width = options->width ? options->width : env_int(L"TERMOLE_CGUI_WIDTH", 1000);
    int height = options->height ? options->height : env_int(L"TERMOLE_CGUI_HEIGHT", 640);
    if (width < 200) width = 200;
    if (height < 120) height = 120;
    HWND window = CreateWindowExW(0, L"TermoleCGui", options->title ? options->title : title,
                                  options->borderless ? WS_POPUP : WS_OVERLAPPEDWINDOW, CW_USEDEFAULT,
                                  CW_USEDEFAULT, width, height, NULL, NULL, instance, NULL);
    if (!window) return 1;
    termole_session_options session_options = options->session;
    if (!session_options.columns)
        session_options.columns = (uint16_t)env_int(L"TERMOLE_CGUI_COLUMNS", 80);
    if (!session_options.rows)
        session_options.rows = (uint16_t)env_int(L"TERMOLE_CGUI_ROWS", 24);
    if (termole_session_create(&session_options, &g_session) != TERMOLE_STATUS_OK) {
        fprintf(stderr, "termole: %s\n", termole_last_error());
        DestroyWindow(window);
        return 1;
    }
    termole_cview_options view_options = TERMOLE_CVIEW_OPTIONS_INIT;
    wchar_t font[64];
    env_text(L"TERMOLE_CGUI_FONT", font, sizeof(font) / sizeof(font[0]));
    view_options.font_family = options->font ? options->font : (font[0] ? font : L"Consolas");
    const int fallback_size = env_int(L"TERMOLE_CGUI_FONT_SIZE", 20);
    view_options.font_size = options->font_size ? options->font_size :
        (uint32_t)(fallback_size >= 8 && fallback_size <= 96 ? fallback_size : 20);
    wchar_t theme[16];
    env_text(L"TERMOLE_CGUI_THEME", theme, sizeof(theme) / sizeof(theme[0]));
    view_options.tui = options->session.tui != NULL;
    view_options.theme = options->theme ? options->theme == TERMOLE_THEME_LIGHT :
        wcscmp(theme, L"light") == 0;
    view_options.columns = options->config.has_size ? session_options.columns : 0;
    view_options.rows = options->config.has_size ? session_options.rows : 0;
    view_options.foreground = options->config.has_foreground ? options->config.foreground : UINT32_MAX;
    view_options.background = options->config.has_background ? options->config.background : UINT32_MAX;
    if (termole_cview_create(window, g_session, &view_options, &g_view) != TERMOLE_STATUS_OK) {
        fputs("termole: cannot create window\n", stderr);
        termole_session_destroy(g_session);
        DestroyWindow(window);
        return 1;
    }

    RECT client;
    GetClientRect(window, &client);
    MoveWindow(termole_cview_hwnd(g_view), 0, 0, client.right, client.bottom, TRUE);
    if (!share_listen()) {
        termole_cview_destroy(g_view);
        termole_session_destroy(g_session);
        DestroyWindow(window);
        return 1;
    }
    ShowWindow(window, show);
    if (!SetTimer(window, 1, 50, NULL)) {
        termole_cview_destroy(g_view);
        termole_session_destroy(g_session);
        DestroyWindow(window);
        return 1;
    }
    if (show != SW_HIDE) SetFocus(termole_cview_hwnd(g_view));
    startup_config current = options->config;
    MSG message;
    while (GetMessageW(&message, NULL, 0, 0) > 0) {
        if (message.message == WM_KEYDOWN && message.wParam == VK_F5 &&
            (GetKeyState(VK_CONTROL) & 0x8000) && (GetKeyState(VK_SHIFT) & 0x8000)) {
            if (message.lParam & (1L << 30)) continue;
            startup_config next;
            if (!config_prepare(options->path, options->script, &current, &next)) continue;
            wchar_t new_title[1024], new_font[256];
            if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, next.title, -1, new_title, 1024) ||
                !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, next.family, -1, new_font, 256))
                continue;
            termole_cview_options style = TERMOLE_CVIEW_OPTIONS_INIT;
            style.theme = view_options.theme;
            style.font_family = new_font[0] ? new_font : (font[0] ? font : L"Consolas");
            style.font_size = next.pixels ? (int)next.pixels :
                (fallback_size >= 8 && fallback_size <= 96 ? fallback_size : 20);
            style.foreground = next.has_foreground ? next.foreground : UINT32_MAX;
            style.background = next.has_background ? next.background : UINT32_MAX;
            if (termole_cview_restyle(g_view, &style) != TERMOLE_STATUS_OK) {
                fputs("termole: could not reload font\n", stderr);
                continue;
            }
            SetWindowTextW(window, next.has_title ? new_title : title);
            current = next;
            continue;
        }
        if ((message.message == WM_KEYDOWN || message.message == WM_LBUTTONDOWN ||
             message.message == WM_LBUTTONUP || message.message == WM_MOUSEMOVE) && message.hwnd == window &&
            options->session.tui && g_view) message.hwnd = termole_cview_hwnd(g_view);
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    termole_cview_destroy(g_view);
    g_view = NULL;
    int32_t code = 1;
    (void)termole_session_get_exit_code(g_session, &code);
    termole_session_destroy(g_session);
    g_session = NULL;
    return code;
}


int wmain(int argc, wchar_t** argv)
{
    termole_cgui_options options = { .session = TERMOLE_SESSION_OPTIONS_INIT };
    cli_options cli = {0};
    int status = parse_cli(argc, argv, &cli);
    if (status >= 0) return status;
    options.config = cli.config;
    options.borderless = cli.borderless;
    options.path = cli.path;
    options.script = cli.script;
    wchar_t title[1024], family[256];
    if (cli.config.has_title) {
        if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, cli.config.title, -1, title, 1024)) return 2;
        options.title = title;
    }
    if (cli.config.family[0]) {
        if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, cli.config.family, -1, family, 256)) return 2;
        options.font = family;
    }
    options.font_size = cli.config.pixels;
    if (cli.config.has_size) {
        options.session.columns = cli.config.columns;
        options.session.rows = cli.config.rows;
    }
    if (cli.tui.path) options.session.tui = &cli.tui;
    if (!cli.tui.path && cli.pipe_io) {
        options.session.stdin_handle = GetStdHandle(STD_INPUT_HANDLE);
        options.session.stdout_handle = GetStdHandle(STD_OUTPUT_HANDLE);
        if (!options.session.stdin_handle || !options.session.stdout_handle) return 1;
        if (cli.pipe_error) {
            options.session.stderr_handle = GetStdHandle(STD_ERROR_HANDLE);
            if (!options.session.stderr_handle) return 1;
        }
    }
    wchar_t **shell_args = NULL;
    if (!cli.tui.path && cli.first == argc && cli.config.shell[0]) {
        wchar_t shell[4096];
        int count = 0;
        if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, cli.config.shell, -1, shell, 4096)) return 2;
        shell_args = CommandLineToArgvW(shell, &count);
        if (!shell_args || !count) return 2;
        options.session.program = shell_args[0];
        options.session.arguments = (const wchar_t* const*)(shell_args + 1);
        options.session.argument_count = (uint32_t)(count - 1);
    }
    if (!cli.tui.path && cli.first < argc) {
        options.session.program = argv[cli.first++];
        options.session.arguments = (const wchar_t* const*)(argv + cli.first);
        options.session.argument_count = (uint32_t)(argc - cli.first);
    }
    STARTUPINFOW startup = {0};
    GetStartupInfoW(&startup);
    int show = startup.dwFlags & STARTF_USESHOWWINDOW ? startup.wShowWindow : SW_SHOWNORMAL;
    int result = termole_cgui_run(GetModuleHandleW(NULL), &options, show);
    share_stop();
    if (shell_args) LocalFree(shell_args);
    return result;
}
