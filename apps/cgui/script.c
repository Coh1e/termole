#define _POSIX_C_SOURCE 200809L
#include "modules.h"
#include <quickjs.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

/* Runtime limits and evaluation lifetime follow the v0.1.1 C script host. */
static uint64_t now_ms(void)
{
#ifdef _WIN32
    return GetTickCount64();
#else
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
#endif
}

static int interrupt_eval(JSRuntime *runtime, void *opaque)
{
    (void)runtime;
    return now_ms() >= *(uint64_t *)opaque;
}

static JSValue set_option(JSContext *ctx, JSValueConst receiver, int argc, JSValueConst *argv)
{
    (void)receiver;
    if (argc != 2 || !JS_IsString(argv[0]) || !JS_IsString(argv[1]))
        return JS_ThrowTypeError(ctx, "termole.set expects a string key and value");
    size_t n, m;
    const char *key = JS_ToCStringLen(ctx, &n, argv[0]);
    if (!key) return JS_EXCEPTION;
    const char *value = JS_ToCStringLen(ctx, &m, argv[1]);
    if (!value) {
        JS_FreeCString(ctx, key);
        return JS_EXCEPTION;
    }
    startup_config *config = JS_GetContextOpaque(ctx);
    startup_config next = *config;
    const char *section = !strncmp(key, "main.", 5) ? "main" :
                          !strncmp(key, "colors.", 7) ? "colors" : NULL;
    bool ok = section && strlen(key) == n && strlen(value) == m &&
              config_assign(&next, section, key + strlen(section) + 1, value);
    JS_FreeCString(ctx, key);
    JS_FreeCString(ctx, value);
    if (!ok) return JS_ThrowTypeError(ctx, "invalid or unsupported configuration option");
    *config = next;
    return JS_UNDEFINED;
}

static bool evaluate(JSContext *ctx, const char *source, size_t length, const char *name)
{
    JSRuntime *rt = JS_GetRuntime(ctx);
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue api = JS_NewObject(ctx);
    bool ok = !JS_IsException(api) && JS_SetPropertyStr(ctx, api, "set",
        JS_NewCFunction(ctx, set_option, "set", 2)) >= 0;
    if (ok) ok = JS_SetPropertyStr(ctx, global, "termole", api) >= 0;
    else JS_FreeValue(ctx, api);
    JS_FreeValue(ctx, global);
    if (!ok) return false;
    JSValue result = JS_Eval(ctx, source, length, name, JS_EVAL_TYPE_MODULE);
    JSContext *job_ctx = ctx;
    int pending = 0;
    if (!JS_IsException(result)) {
        while ((pending = JS_ExecutePendingJob(rt, &job_ctx)) > 0) {
            if (interrupt_eval(rt, JS_GetRuntimeOpaque(rt))) {
                fputs("termole: startup script timed out\n", stderr);
                JS_FreeValue(ctx, result);
                return false;
            }
        }
    }
    if (JS_IsException(result) || pending < 0 ||
        JS_PromiseState(ctx, result) == JS_PROMISE_REJECTED) {
        JSValue exception = pending < 0 ? JS_GetException(job_ctx) :
            JS_IsException(result) ? JS_GetException(ctx) : JS_PromiseResult(ctx, result);
        const char *message = JS_ToCString(ctx, exception);
        fprintf(stderr, "termole: startup script: %s\n", message ? message : "evaluation failed");
        if (message) JS_FreeCString(ctx, message);
        JS_FreeValue(ctx, exception);
        ok = false;
    } else if (JS_PromiseState(ctx, result) == JS_PROMISE_PENDING) {
        fputs("termole: unresolved startup promise\n", stderr);
        ok = false;
    }
    JS_FreeValue(ctx, result);
    return ok;
}

bool config_script(const config_char *path, startup_config *out)
{
    char *name = script_path(path);
    size_t length;
    char *source = name ? script_source(name, &length) : NULL;
    if (!source) {
        fputs("termole: unreadable, oversized or invalid script\n", stderr);
        free(name);
        return false;
    }
    JSRuntime *rt = JS_NewRuntime();
    if (!rt) { free(source); free(name); return false; }
    script_enable_imports(rt);
    JS_SetMemoryLimit(rt, 16 * 1024 * 1024);
    JS_SetMaxStackSize(rt, 256 * 1024);
    JSContext *ctx = JS_NewContext(rt);
    startup_config next = *out;
    uint64_t deadline = now_ms() + 1000;
    bool ok = false;
    if (ctx) {
        JS_SetContextOpaque(ctx, &next);
        JS_SetRuntimeOpaque(rt, &deadline);
        JS_SetInterruptHandler(rt, interrupt_eval, &deadline);
        ok = evaluate(ctx, source, length, name);
        JS_FreeContext(ctx);
    }
    JS_FreeRuntime(rt);
    free(name);
    free(source);
    if (ok) *out = next;
    return ok;
}
