#define _POSIX_C_SOURCE 200809L
#include <termole/tui.h>
#include "modules.h"
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#ifdef _WIN32
#include <windows.h>
#include <io.h>
#include <fcntl.h>
#else
#include <poll.h>
#include <unistd.h>
#include <time.h>
#ifdef __APPLE__
#include <crt_externs.h>
#define environ (*_NSGetEnviron())
#else
extern char **environ;
#endif
#endif

enum { KEY, MOUSE, RESIZE, DATA, END, EVENTS };
enum { DISPLAY, OUTPUT, DIAGNOSTIC };
enum { MAX_TIMERS = 64 };
typedef struct {
    JSValue callback;
    uint64_t due;
    uint32_t id, repeat;
} timer_slot;

struct tui_program {
    JSContext *ctx;
    JSRuntime *runtime;
    JSValue events[EVENTS];
    timer_slot timers[MAX_TIMERS];
    uint32_t next_id;
    termole_vt *vt;
    uint64_t deadline, revision;
    int cols, rows, code;
    bool done, pipe_io, pipe_error, eof;
    char input[16384 + 4];
    size_t tail;
};

static uint64_t milliseconds(void)
{
#ifdef _WIN32
    return GetTickCount64();
#else
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
#endif
}

static int interrupted(JSRuntime *rt, void *opaque)
{
    (void)rt;
    return milliseconds() >= ((tui_program *)opaque)->deadline;
}

static JSValue dimensions(JSContext *ctx, JSValueConst self, int argc, JSValueConst *args)
{
    (void)self; (void)argc; (void)args;
    tui_program *app = JS_GetContextOpaque(ctx);
    JSValue result = JS_NewObject(ctx);
    JS_SetPropertyStr(ctx, result, "cols", JS_NewInt32(ctx, app->cols));
    JS_SetPropertyStr(ctx, result, "rows", JS_NewInt32(ctx, app->rows));
    return result;
}

static JSValue output(JSContext *ctx, JSValueConst self, int argc, JSValueConst *args, int stream)
{
    (void)self;
    tui_program *app = JS_GetContextOpaque(ctx);
    if (!argc || !JS_IsString(args[0])) return JS_ThrowTypeError(ctx, "expected text");
    size_t size;
    const char *bytes = JS_ToCStringLen(ctx, &size, args[0]);
    if (!bytes) return JS_EXCEPTION;
    bool ok = true;
    JSValue result = JS_UNDEFINED;
    if (stream == 3) result = JS_NewInt32(ctx, termole_text_width(bytes, size));
    else if ((stream == OUTPUT && app->pipe_io) || (stream == DIAGNOSTIC && app->pipe_error)) {
        FILE *file = stream == OUTPUT ? stdout : stderr;
        ok = fwrite(bytes, 1, size, file) == size && !fflush(file);
    } else {
        ok = termole_vt_feed(app->vt, bytes, size) == TERMOLE_CORE_OK;
        ++app->revision;
    }
    JS_FreeCString(ctx, bytes);
    return ok ? result : JS_ThrowInternalError(ctx, "write failed");
}

static JSValue listen_event(JSContext *ctx, JSValueConst self, int argc, JSValueConst *args, int event)
{
    (void)self;
    tui_program *app = JS_GetContextOpaque(ctx);
    if (!argc || !JS_IsFunction(ctx, args[0])) return JS_ThrowTypeError(ctx, "expected callback");
    JS_FreeValue(ctx, app->events[event]);
    app->events[event] = JS_DupValue(ctx, args[0]);
    return JS_UNDEFINED;
}

static JSValue finish(JSContext *ctx, JSValueConst self, int argc, JSValueConst *args)
{
    (void)self;
    tui_program *app = JS_GetContextOpaque(ctx);
    int32_t code = 0;
    if (argc && (!JS_IsNumber(args[0]) || JS_ToInt32(ctx, &code, args[0]) < 0))
        return JS_ThrowTypeError(ctx, "expected exit code");
    if (!app->done) app->code = code;
    app->done = true;
    return JS_UNDEFINED;
}

static JSValue timer(JSContext *ctx, JSValueConst self, int argc, JSValueConst *args, int mode)
{
    (void)self;
    tui_program *app = JS_GetContextOpaque(ctx);
    if (mode == 2) {
        uint32_t id;
        if (!argc || JS_ToUint32(ctx, &id, args[0]) < 0) return JS_EXCEPTION;
        for (int i = 0; id && i < MAX_TIMERS; ++i) {
            timer_slot *slot = &app->timers[i];
            if (slot->id != id) continue;
            JS_FreeValue(ctx, slot->callback);
            slot->id = 0;
            break;
        }
        return JS_UNDEFINED;
    }
    int32_t delay = 0;
    if (!argc || !JS_IsFunction(ctx, args[0])) return JS_ThrowTypeError(ctx, "expected callback");
    if (argc > 1 && JS_ToInt32(ctx, &delay, args[1]) < 0) return JS_EXCEPTION;
    if (delay < 1) delay = 1;
    for (int i = 0; i < MAX_TIMERS; ++i) {
        timer_slot *slot = &app->timers[i];
        if (slot->id) continue;
        if (!++app->next_id) ++app->next_id;
        *slot = (timer_slot){JS_DupValue(ctx, args[0]), milliseconds() + delay,
                             app->next_id, mode ? (uint32_t)delay : 0};
        return JS_NewUint32(ctx, slot->id);
    }
    return JS_ThrowRangeError(ctx, "too many timers");
}

static void error_value(tui_program *app, JSValue exception)
{
    const char *message = JS_ToCString(app->ctx, exception);
    fprintf(stderr, "termole: TUI: %s\n", message ? message : "script error");
    if (message) JS_FreeCString(app->ctx, message);
    JS_FreeValue(app->ctx, exception);
    app->code = 1;
    app->done = true;
}

static void check_result(tui_program *app, JSValue result)
{
    JSContext *ctx = app->ctx;
    if (JS_IsException(result)) {
        error_value(app, JS_GetException(ctx));
        return;
    }
    JSContext *job = ctx;
    int pending;
    while ((pending = JS_ExecutePendingJob(app->runtime, &job)) > 0) {
        if (interrupted(app->runtime, app)) {
            error_value(app, JS_NewString(ctx, "job timeout"));
            break;
        }
    }
    if (pending < 0) error_value(app, JS_GetException(job));
    else if (JS_IsObject(result) && JS_PromiseState(ctx, result) == JS_PROMISE_REJECTED)
        error_value(app, JS_PromiseResult(ctx, result));
    JS_FreeValue(ctx, result);
}

static void invoke(tui_program *app, JSValue callback, JSValue arg)
{
    JSContext *ctx = app->ctx;
    if (!app->done && JS_IsFunction(ctx, callback)) {
        JSValue fn = JS_DupValue(ctx, callback);
        app->deadline = milliseconds() + 1000;
        check_result(app, JS_Call(ctx, fn, JS_UNDEFINED, !JS_IsUndefined(arg), &arg));
        JS_FreeValue(ctx, fn);
    }
    JS_FreeValue(ctx, arg);
}

static JSValue native_string(JSContext *ctx, const tui_char *s, size_t n)
{
#ifdef _WIN32
    if (!n) return JS_NewString(ctx, "");
    int len = WideCharToMultiByte(CP_UTF8, 0, s, (int)n, NULL, 0, NULL, NULL);
    char *text = js_malloc(ctx, len);
    if (!text) return JS_EXCEPTION;
    WideCharToMultiByte(CP_UTF8, 0, s, (int)n, text, len, NULL, NULL);
    JSValue value = JS_NewStringLen(ctx, text, len);
    js_free(ctx, text);
    return value;
#else
    return JS_NewStringLen(ctx, s, n);
#endif
}

static void environment_entry(JSContext *ctx, JSValue env, const tui_char *s)
{
    size_t n = 0;
    while (s[n] && s[n] != '=') ++n;
    if (!n || !s[n]) return;
    size_t end = n + 1;
    while (s[end]) ++end;
    JSValue key = native_string(ctx, s, n);
    JSAtom atom = JS_ValueToAtom(ctx, key);
    JS_FreeValue(ctx, key);
    JS_DefinePropertyValue(ctx, env, atom, native_string(ctx, s+n+1, end-n-1), JS_PROP_C_W_E);
    JS_FreeAtom(ctx, atom);
}

static void install(tui_program *app, const tui_options *opts)
{
    JSContext *ctx = app->ctx;
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue tty = JS_NewObject(ctx), in = JS_NewObject(ctx);
    JSValue out = JS_NewObject(ctx), err = JS_NewObject(ctx);
#define MAGIC(obj, name, fn, arity, id) JS_SetPropertyStr(ctx, obj, name, \
    JS_NewCFunctionMagic(ctx, fn, name, arity, JS_CFUNC_generic_magic, id))
    MAGIC(tty, "write", output, 1, DISPLAY);
    MAGIC(tty, "width", output, 1, 3);
    MAGIC(tty, "onKey", listen_event, 1, KEY);
    MAGIC(tty, "onMouse", listen_event, 1, MOUSE);
    MAGIC(tty, "onResize", listen_event, 1, RESIZE);
    MAGIC(in, "onData", listen_event, 1, DATA);
    MAGIC(in, "onEnd", listen_event, 1, END);
    MAGIC(out, "write", output, 1, OUTPUT);
    MAGIC(err, "write", output, 1, DIAGNOSTIC);
    MAGIC(global, "setTimeout", timer, 2, 0);
    MAGIC(global, "setInterval", timer, 2, 1);
    MAGIC(global, "clearTimeout", timer, 1, 2);
    MAGIC(global, "clearInterval", timer, 1, 2);
#undef MAGIC
    JS_SetPropertyStr(ctx, tty, "size", JS_NewCFunction(ctx, dimensions, "size", 0));
    JS_SetPropertyStr(ctx, global, "exit", JS_NewCFunction(ctx, finish, "exit", 1));
    JS_SetPropertyStr(ctx, global, "tty", tty);
    JS_SetPropertyStr(ctx, global, "stdin", in);
    JS_SetPropertyStr(ctx, global, "stdout", out);
    JS_SetPropertyStr(ctx, global, "stderr", err);
    JSValue args = JS_NewArray(ctx), env = JS_NewObjectProto(ctx, JS_NULL);
    for (int i = 0; i < opts->count; ++i) {
        size_t n = 0;
        while (opts->args[i][n]) ++n;
        JS_SetPropertyUint32(ctx, args, i, native_string(ctx, opts->args[i], n));
    }
#ifdef _WIN32
    wchar_t *block = GetEnvironmentStringsW();
    if (block) {
        for (wchar_t *s = block; *s; s += wcslen(s) + 1) environment_entry(ctx, env, s);
        FreeEnvironmentStringsW(block);
    }
#else
    for (char **s = environ; *s; ++s) environment_entry(ctx, env, *s);
#endif
    JS_SetPropertyStr(ctx, global, "args", args);
    JS_SetPropertyStr(ctx, global, "env", env);
    JS_FreeValue(ctx, global);
}

void tui_close(tui_program *app)
{
    if (!app) return;
    if (app->ctx) {
        for (int i = 0; i < EVENTS; ++i) JS_FreeValue(app->ctx, app->events[i]);
        for (int i = 0; i < MAX_TIMERS; ++i)
            if (app->timers[i].id) JS_FreeValue(app->ctx, app->timers[i].callback);
        JS_FreeContext(app->ctx);
    }
    if (app->runtime) JS_FreeRuntime(app->runtime);
    free(app);
}

tui_program *tui_open(const tui_options *opts, termole_vt *vt, int columns, int rows)
{
    char *name = script_path(opts->path);
    size_t length;
    char *source = name ? script_source(name, &length) : NULL;
    tui_program *app = source ? calloc(1, sizeof(*app)) : NULL;
    if (!app || !(app->runtime = JS_NewRuntime())) goto fail;
    JS_SetMemoryLimit(app->runtime, 16 * 1024 * 1024);
    JS_SetMaxStackSize(app->runtime, 256 * 1024);
    app->ctx = JS_NewContext(app->runtime);
    if (!app->ctx) goto fail;
    app->cols = columns;
    app->rows = rows;
    app->vt = vt;
    app->pipe_io = opts->pipe_io;
    app->pipe_error = opts->pipe_error;
    app->revision = 1;
    for (int i = 0; i < EVENTS; ++i) app->events[i] = JS_UNDEFINED;
#ifdef _WIN32
    if (app->pipe_io) _setmode(_fileno(stdout), _O_BINARY);
    if (app->pipe_error) _setmode(_fileno(stderr), _O_BINARY);
#endif
    JS_SetContextOpaque(app->ctx, app);
    install(app, opts);
    app->deadline = milliseconds() + 1000;
    JS_SetInterruptHandler(app->runtime, interrupted, app);
    check_result(app, JS_Eval(app->ctx, source, length, name, JS_EVAL_TYPE_GLOBAL));
    free(name);
    free(source);
    return app;
fail:
    free(name);
    free(source);
    tui_close(app);
    return NULL;
}

static void read_input(tui_program *app)
{
    int count = 0;
    char *dst = app->input + app->tail;
    if (app->pipe_io) {
#ifdef _WIN32
        HANDLE file = GetStdHandle(STD_INPUT_HANDLE);
        DWORD type = GetFileType(file), available = 16384, n = 0;
        if (type == FILE_TYPE_PIPE) {
            if (!PeekNamedPipe(file, NULL, 0, NULL, &available, NULL)) available = 0;
            else if (!available) return;
        }
        if (type != FILE_TYPE_CHAR && available &&
            ReadFile(file, dst, available > 16384 ? 16384 : available, &n, NULL)) count = (int)n;
#else
        if (!isatty(STDIN_FILENO)) {
            struct pollfd fd = { STDIN_FILENO, POLLIN, 0 };
            int ready = poll(&fd, 1, 0);
            if (!ready || (ready < 0 && errno == EINTR)) return;
            count = (int)read(STDIN_FILENO, dst, 16384);
            if (count < 0 && (errno == EAGAIN || errno == EINTR)) return;
        }
#endif
    }
    size_t size = app->tail + (count > 0 ? (size_t)count : 0);
    size_t complete = size;
    if (count > 0) {
        size_t lead = size - 1;
        while (lead && size - lead < 4 && ((unsigned char)app->input[lead] & 0xc0) == 0x80)
            --lead;
        unsigned char ch = app->input[lead];
        size_t need = ch >= 0xf0 ? 4 : ch >= 0xe0 ? 3 : ch >= 0xc0 ? 2 : 1;
        if (size - lead < need) complete = lead;
    }
    if (complete) invoke(app, app->events[DATA], JS_NewStringLen(app->ctx, app->input, complete));
    app->tail = size - complete;
    memmove(app->input, app->input + complete, app->tail);
    if (count <= 0) {
        app->eof = true;
        invoke(app, app->events[END], JS_UNDEFINED);
    }
}

bool tui_poll(tui_program *app, int *code)
{
    if (!app->done && !app->eof) read_input(app);
    uint64_t now = milliseconds();
    for (int i = 0; !app->done && i < MAX_TIMERS; ++i) {
        timer_slot *slot = &app->timers[i];
        if (!slot->id || slot->due > now) continue;
        JSValue fn = JS_DupValue(app->ctx, slot->callback);
        if (slot->repeat) slot->due = now + slot->repeat;
        else {
            JS_FreeValue(app->ctx, slot->callback);
            slot->id = 0;
        }
        invoke(app, fn, JS_UNDEFINED);
        JS_FreeValue(app->ctx, fn);
    }
    *code = app->code;
    return !app->done;
}

void tui_key(tui_program *app, const char *bytes, size_t size)
{
    static const struct { const char *seq, *key; } names[] = {
        {"\r","Enter"}, {"\n","Enter"}, {"\t","Tab"}, {"\033","Escape"},
        {"\177","Backspace"}, {"\b","Backspace"}, {"\033[A","Up"}, {"\033[B","Down"},
        {"\033[C","Right"}, {"\033[D","Left"}, {"\033[H","Home"}, {"\033[F","End"},
        {"\033[2~","Insert"}, {"\033[3~","Delete"}, {"\033[5~","PageUp"}, {"\033[6~","PageDown"}
    };
    for (size_t i = 0; i < sizeof(names)/sizeof(names[0]); ++i) {
        if (size == strlen(names[i].seq) && !memcmp(bytes, names[i].seq, size)) {
            invoke(app, app->events[KEY], JS_NewString(app->ctx, names[i].key));
            return;
        }
    }
    if (size) invoke(app, app->events[KEY], JS_NewStringLen(app->ctx, bytes, size));
}

void tui_resize(tui_program *app, int columns, int rows)
{
    if (app->cols == columns && app->rows == rows) return;
    app->cols = columns;
    app->rows = rows;
    ++app->revision;
    invoke(app, app->events[RESIZE], dimensions(app->ctx, JS_UNDEFINED, 0, NULL));
}

void tui_mouse(tui_program *app, const char *type, int x, int y)
{
    if (!app || JS_IsUndefined(app->events[MOUSE])) return;
    JSContext *ctx = app->ctx;
    JSValue event = JS_NewObject(ctx);
    JS_SetPropertyStr(ctx, event, "type", JS_NewString(ctx, type));
    JS_SetPropertyStr(ctx, event, "x", JS_NewInt32(ctx, x));
    JS_SetPropertyStr(ctx, event, "y", JS_NewInt32(ctx, y));
    invoke(app, app->events[MOUSE], event);
}

uint64_t tui_revision(const tui_program *app) { return app->revision; }
