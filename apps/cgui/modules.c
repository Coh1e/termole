#define _XOPEN_SOURCE 700
#include "modules.h"
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>

static wchar_t *wide_path(const char *name)
{
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name, -1, NULL, 0);
    if (!n) return NULL;
    wchar_t *path = malloc((size_t)n * sizeof(*path));
    if (!path) return NULL;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name, -1, path, n)) {
        free(path);
        return NULL;
    }
    for (int i = 0; i < n; ++i) if (path[i] == '/') path[i] = L'\\';
    return path;
}
#endif

/* Use the filesystem spelling for cache keys, including the entry module. */
char *script_path(const config_char *path)
{
#ifdef _WIN32
    wchar_t *absolute = _wfullpath(NULL, path, 0);
    if (!absolute) return NULL;
    HANDLE file = CreateFileW(absolute, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE |
        FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    free(absolute);
    if (file == INVALID_HANDLE_VALUE) return NULL;
    DWORD cap = GetFinalPathNameByHandleW(file, NULL, 0, 0);
    wchar_t *final = cap ? malloc((size_t)cap * sizeof(*final)) : NULL;
    DWORD size = final ? GetFinalPathNameByHandleW(file, final, cap, 0) : 0;
    CloseHandle(file);
    if (!size || size >= cap) { free(final); return NULL; }
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, final, -1, NULL, 0, NULL, NULL);
    char *name = n ? malloc(n) : NULL;
    if (name && !WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, final, -1, name, n, NULL, NULL)) {
        free(name);
        name = NULL;
    }
    free(final);
    if (name) for (char *p = name; *p; ++p) if (*p == '\\') *p = '/';
    return name;
#else
    return realpath(path, NULL);
#endif
}

char *script_source(const char *name, size_t *length)
{
#ifdef _WIN32
    wchar_t *path = wide_path(name);
    if (!path) return NULL;
    FILE *file = _wfopen(path, L"rb");
    free(path);
#else
    FILE *file = fopen(name, "rb");
#endif
    if (!file) return NULL;
    const size_t cap = 1024 * 1024 + 1;
    char *source = malloc(cap);
    if (!source) { fclose(file); return NULL; }
    *length = fread(source, 1, cap, file);
    bool ok = !ferror(file) && *length < cap && !memchr(source, 0, *length);
    fclose(file);
    if (!ok) { free(source); return NULL; }
    source[*length] = 0;
    return source;
}

static char *normalize(JSContext *ctx, const char *base, const char *name, void *opaque)
{
    (void)opaque;
    const char *slash = strrchr(base, '/');
    if (!slash || (strncmp(name, "./", 2) && strncmp(name, "../", 3))) {
        JS_ThrowReferenceError(ctx, "expected a relative module path: %s", name);
        return NULL;
    }
    size_t prefix = (size_t)(slash + 1 - base);
    size_t size = strlen(name) + 1;
    char *joined = js_malloc(ctx, prefix + size);
    if (!joined) return NULL;
    memcpy(joined, base, prefix);
    memcpy(joined + prefix, name, size);
#ifdef _WIN32
    /* Extended-length Windows paths do not collapse dot components. */
    const char *plain = joined;
    if (!strncmp(joined, "//?/UNC/", 8)) {
        joined[6] = '/';
        plain += 6;
    } else if (!strncmp(joined, "//?/", 4)) plain += 4;
    wchar_t *wide = wide_path(plain);
    char *canonical = wide ? script_path(wide) : NULL;
    free(wide);
#else
    char *canonical = script_path(joined);
#endif
    js_free(ctx, joined);
    if (!canonical) {
        JS_ThrowReferenceError(ctx, "cannot resolve %s from %s", name, base);
        return NULL;
    }
    char *result = js_strdup(ctx, canonical);
    free(canonical);
    return result;
}

static JSModuleDef *load_module(JSContext *ctx, const char *name, void *opaque)
{
    (void)opaque;
    size_t length;
    char *source = script_source(name, &length);
    if (!source) {
        JS_ThrowReferenceError(ctx, "cannot read module %s (maximum 1 MiB)", name);
        return NULL;
    }
    JSValue compiled = JS_Eval(ctx, source, length, name, JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY);
    free(source);
    if (JS_IsException(compiled)) return NULL;
    JSModuleDef *module = JS_VALUE_GET_PTR(compiled);
    JS_FreeValue(ctx, compiled);
    return module;
}

void script_enable_imports(JSRuntime *rt)
{
    JS_SetModuleLoaderFunc(rt, normalize, load_module, NULL);
}
