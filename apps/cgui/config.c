#include <limits.h>
#include "config.h"
#include <tomlc17.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

static const startup_config defaults = {
    .title = "Termole", .columns = 80, .rows = 24,
    .foreground = 0xcccccc, .background = 0x0c0c0c
};

static bool number(const char **text, unsigned *out)
{
    const char *p = *text;
    unsigned n = 0;
    while (*p >= '0' && *p <= '9') {
        n = n * 10 + (unsigned)(*p++ - '0');
        if (n > 1000) return false;
    }
    if (!n) return false;
    *text = p;
    *out = n;
    return true;
}

static bool parse_font(startup_config *c, const char *text)
{
    size_t suffix = strcspn(text, ":");
    size_t len = strcspn(text, ",:");
    while (len && text[len-1] == ' ') --len;
    if (!len || len >= sizeof(c->family)) return false;
    memcpy(c->family, text, len);
    c->family[len] = 0;
    text += suffix;
    c->pixels = 0;
    if (!*text) return true;
    bool points = !strncmp(text, ":size=", 6);
    if (points) text += 6;
    else if (!strncmp(text, ":pixelsize=", 11)) text += 11;
    else return false;
    unsigned size;
    if (!number(&text, &size) || *text) return false;
    c->pixels = points ? (size * 4 + 1) / 3 : size;
    return c->pixels >= 6 && c->pixels <= 96;
}

bool config_assign(startup_config *c, const char *section, const char *key, const char *s)
{


    if (!strcmp(section, "colors")) {
        if (*s == '#') ++s;
        if (strlen(s) != 6 || strspn(s, "0123456789abcdefABCDEF") != 6) return false;
        uint32_t rgb = (uint32_t)strtoul(s, NULL, 16);
        if (!strcmp(key, "foreground")) {
            c->foreground = rgb;
            c->has_foreground = true;
        } else if (!strcmp(key, "background")) {
            c->background = rgb;
            c->has_background = true;
        } else return false;
        return true;
    }
    if (strcmp(section, "main")) return false;
    if (!strcmp(key, "font")) return parse_font(c, s);
    if (!strcmp(key, "shell")) {
        if (!*s || strlen(s) >= sizeof(c->shell)) return false;
        strcpy(c->shell, s);
        return true;
    }
    if (!strcmp(key, "title")) {
        if (strlen(s) >= sizeof(c->title)) return false;
        strcpy(c->title, s);
        c->has_title = true;
        return true;
    }
    if (!strcmp(key, "initial-window-size-chars")) {
        unsigned w, h;
        if (!number(&s, &w) || *s++ != 'x' || !number(&s, &h) || *s) return false;
        c->columns = (uint16_t)w;
        c->rows = (uint16_t)h;
        c->has_size = true;
        return true;
    }
    return false;
}

/* Recognize settings from older themes separately from misspelled keys.
   They must not prevent launching a program during the migration. */
static bool legacy_key(const char *section, const char *key)
{
    static const char *keys[] = {
        "main.font-size-adjustment", "main.pad", "main.locked-title",
        "cursor.style", "cursor.beam-thickness", "cursor.unfocused-style",
        "cursor.blink", "cursor.blink-rate", "mouse.hide-when-typing",
        "scrollback.lines", "scrollback.multiplier", "scrollback.indicator-position",
        "scrollback.indicator-format", "key-bindings.color-theme-toggle",
        "colors.cursor", "colors.selection-background", "colors.selection-foreground",
        "colors.jump-labels", "colors.search-box-match", "colors.search-box-no-match",
        "colors.scrollback-indicator"
    };
    if (!strcmp(section, "colors")) {
        const char *digit = !strncmp(key, "regular", 7) ? key+7 :
                            !strncmp(key, "bright", 6) ? key+6 : NULL;
        if (digit && *digit >= '0' && *digit <= '7' && !digit[1]) return true;
    }
    char name[96];
    if (snprintf(name, sizeof(name), "%s.%s", section, key) >= (int)sizeof(name)) return false;
    for (size_t i = 0; i < sizeof(keys)/sizeof(keys[0]); ++i)
        if (!strcmp(keys[i], name)) return true;
    return false;
}

static bool apply_config(toml_result_t result, bool read_ok, startup_config *out)
{
    startup_config next = defaults;

    bool ok = result.ok && read_ok;
    if (!ok) fprintf(stderr, "termole: TOML: %s\n", result.ok ? "read error" : result.errmsg);
    toml_datum_t root = result.toptab;
    bool ignored = false;
    const char *theme = "colors-dark";
    if (ok) {
        toml_datum_t choice = toml_seek(root, "main.initial-color-theme");
        if (choice.type != TOML_UNKNOWN) {
            if (choice.type != TOML_STRING || strlen(choice.u.s) != (size_t)choice.u.str.len ||
                (strcmp(choice.u.s, "dark") && strcmp(choice.u.s, "light"))) {
                fputs("termole: invalid main.initial-color-theme\n", stderr);
                ok = false;
            } else if (!strcmp(choice.u.s, "light")) theme = "colors-light";
        }
    }
    for (int i = 0; ok && i < root.u.tab.size; ++i) {
        const char *section = root.u.tab.key[i];
        toml_datum_t table = root.u.tab.value[i];
        if (strlen(section) != (size_t)root.u.tab.len[i] || table.type != TOML_TABLE ||
            (strcmp(section, "main") && strcmp(section, "colors") &&
             strcmp(section, "colors-dark") && strcmp(section, "colors-light") &&
             strcmp(section, "cursor") && strcmp(section, "mouse") &&
             strcmp(section, "scrollback") && strcmp(section, "key-bindings"))) {
            fprintf(stderr, "termole: unsupported configuration section '%s'\n", section);
            ok = false;
            break;
        }
        bool themed = !strncmp(section, "colors-", 7);
        bool active = !themed || !strcmp(section, theme);
        if (themed) section = "colors";
        for (int j = 0; j < table.u.tab.size; ++j) {
            const char *key = table.u.tab.key[j];
            toml_datum_t val = table.u.tab.value[j];
            if (strlen(key) == (size_t)table.u.tab.len[j]) {
                if (!strcmp(section, "main") && !strcmp(key, "initial-color-theme")) continue;
                if (legacy_key(section, key)) { ignored = true; continue; }
            }
            startup_config unused = defaults;
            if (strlen(key) != (size_t)table.u.tab.len[j] || val.type != TOML_STRING ||
                strlen(val.u.s) != (size_t)val.u.str.len ||
                !config_assign(active ? &next : &unused, section, key, val.u.s)) {
                fprintf(stderr, "termole: invalid or unsupported option %s.%s\n", section, key);
                ok = false;
                break;
            }
        }
    }
    if (ok && ignored) fputs("termole: some legacy appearance and input settings are inactive\n", stderr);
    toml_free(result);
    if (ok) *out = next;
    return ok;
}

bool config_read(FILE *file, startup_config *out)
{
    toml_result_t result = toml_parse_file(file);
    return apply_config(result, !ferror(file), out);
}

bool config_read_text(const char *text, startup_config *out)
{
    size_t length = strlen(text);
    if (length > INT_MAX) return false;
    return apply_config(toml_parse(text, (int)length), true, out);
}

#ifdef _WIN32
#define PATH_TEXT(s) L##s
#define path_env _wgetenv
#define path_len wcslen
static bool absolute(const wchar_t *p)
{
    if (!p || !*p) return false;
    return (p[0] == L'\\' && p[1] == L'\\') ||
           (((p[0] >= 'a' && p[0] <= 'z') || (p[0] >= 'A' && p[0] <= 'Z')) &&
            p[1] == ':' && (p[2] == '/' || p[2] == L'\\'));
}
#else
#define PATH_TEXT(s) s
#define path_env getenv
#define path_len strlen
static bool absolute(const char *p) { return p && *p == '/'; }
#endif

static int read_path(const config_char *path, bool optional, startup_config *out)
{
#ifdef _WIN32
    FILE *file = _wfopen(path, L"rb");
#else
    FILE *file = fopen(path, "rb");
#endif
    if (!file) {
        if (optional && errno == ENOENT) return 0;
        perror("termole: configuration");
        return -1;
    }
    bool ok = config_read(file, out);
    if (ok) out->file_loaded = true;
    fclose(file);
    return ok ? 1 : -1;
}

static int read_default(const config_char *base, const config_char *suffix, startup_config *out)
{
    if (!absolute(base)) return 0;
    size_t n = path_len(base), m = path_len(suffix) + 1;
    config_char *path = malloc((n + m) * sizeof(*path));
    if (!path) return -1;
    memcpy(path, base, n * sizeof(*path));
    memcpy(path + n, suffix, m * sizeof(*path));
    int result = read_path(path, true, out);
    free(path);
    return result;
}

bool config_load(const config_char *path, startup_config *out)
{
    if (path) return read_path(path, false, out) == 1;
    const config_char *root = path_env(PATH_TEXT("XDG_CONFIG_HOME"));
    const config_char *suffix = PATH_TEXT("/termole/termole.toml");
    if (!absolute(root)) {
        root = path_env(PATH_TEXT("HOME"));
        if (!absolute(root)) root = path_env(PATH_TEXT("USERPROFILE"));
        suffix = PATH_TEXT("/.config/termole/termole.toml");
    }
    int result = read_default(root, suffix, out);
#ifdef _WIN32
    if (!result) result = read_default(_wgetenv(L"APPDATA"), L"/Termole/termole.toml", out);
#endif
    if (!result) *out = defaults;
    return result >= 0;
}

bool config_prepare(const config_char *path, const config_char *script,
                    const startup_config *previous, startup_config *next)
{
    startup_config candidate;
    if (!config_load(path, &candidate)) return false;
    if (previous && previous->file_loaded && !candidate.file_loaded) {
        fputs("termole: configuration disappeared, keeping previous settings\n", stderr);
        return false;
    }
    if (script && !config_script(script, &candidate)) return false;
    *next = candidate;
    return true;
}
