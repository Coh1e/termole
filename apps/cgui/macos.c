#include "cli.h"
#include "gui/software.h"
#include "platform/posix_view.h"
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdlib.h>
#include <math.h>

/* AppKit calls use the native ABI, including the x86-64 CGRect return convention. */
#define SEND(result, ...) ((result (*)(id, SEL, ##__VA_ARGS__))objc_msgSend)
#define CLASS(name) ((id)objc_getClass(name))
#define SEL_OF(name) sel_registerName(name)
#define GET(obj, name) SEND(id)((obj), SEL_OF(name))
#define CALL(obj, name) SEND(void)((obj), SEL_OF(name))

static CGRect view_bounds(id view)
{
#if defined(__x86_64__)
    CGRect bounds;
    ((void (*)(CGRect *, id, SEL))objc_msgSend_stret)(&bounds, view, SEL_OF("bounds"));
    return bounds;
#else
    return SEND(CGRect)(view, SEL_OF("bounds"));
#endif
}

typedef struct {
    CTFontRef face;
    CGContextRef scratch;
    uint32_t *mask;
    termole_font font;
} mac_font;

static const uint32_t *glyph(void *context, const termole_cell *cell)
{
    mac_font *f = context;
    char text[4 * TERMOLE_CELL_MAX_CODEPOINTS + 1];
    size_t length;
    if (termole_cell_text(cell, text, sizeof(text), &length) != TERMOLE_CORE_OK) return NULL;
    CFStringRef string = CFStringCreateWithBytes(NULL, (const UInt8 *)text, length,
                                                 kCFStringEncodingUTF8, false);
    if (!string) return NULL;
    CTFontSymbolicTraits traits = 0;
    if (cell->attributes & TERMOLE_CELL_BOLD) traits |= kCTFontBoldTrait;
    if (cell->attributes & TERMOLE_CELL_ITALIC) traits |= kCTFontItalicTrait;
    CTFontRef variant = traits ? CTFontCreateCopyWithSymbolicTraits(f->face, 0, NULL,
                                                                   traits, traits) : NULL;
    const void *keys[] = {kCTFontAttributeName, kCTForegroundColorFromContextAttributeName};
    const void *values[] = {variant ? variant : f->face, kCFBooleanTrue};
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, values, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef run = CFAttributedStringCreate(NULL, string, attributes);
    CTLineRef line = CTLineCreateWithAttributedString(run);
    CGContextClearRect(f->scratch, CGRectMake(0, 0, f->font.width * 2, f->font.height));
    CGContextSetRGBFillColor(f->scratch, 1, 1, 1, 1);
    CGContextSetTextPosition(f->scratch, 0, ceil(CTFontGetDescent(f->face)));
    CTLineDraw(line, f->scratch);
    CGContextFlush(f->scratch);
    CFRelease(line);
    CFRelease(run);
    CFRelease(attributes);
    if (variant) CFRelease(variant);
    CFRelease(string);
    return f->mask;
}

static bool load_font(mac_font *f, CGColorSpaceRef rgb, const startup_config *config)
{
    CFStringRef name = CFStringCreateWithCString(NULL, config->family[0] ? config->family : "Menlo",
                                                kCFStringEncodingUTF8);
    if (!name) return false;
    f->face = CTFontCreateWithName(name, config->pixels ? config->pixels : 17, NULL);
    CFRelease(name);
    if (!f->face) return false;
    UniChar ch = 'M';
    CGGlyph g;
    if (!CTFontGetGlyphsForCharacters(f->face, &ch, &g, 1)) return false;
    int w = (int)ceil(CTFontGetAdvancesForGlyphs(f->face, kCTFontOrientationHorizontal, &g, NULL, 1));
    int h = (int)ceil(CTFontGetAscent(f->face)) + (int)ceil(CTFontGetDescent(f->face));
    if (w < 1 || h < 1 || w > 256 || h > 256) return false;
    f->font = (termole_font){w, h, config->foreground, config->background, f, glyph};
    f->scratch = CGBitmapContextCreate(NULL, 2*w, h, 8, 8*w, rgb,
        kCGBitmapByteOrder32Host | kCGImageAlphaPremultipliedFirst);
    if (!f->scratch) return false;
    f->mask = CGBitmapContextGetData(f->scratch);
    return f->mask != NULL;
}

static void keypress(posix_view *v, id event)
{
    const char *seq = NULL;
    switch (SEND(unsigned short)(event, SEL_OF("keyCode"))) {
    case 123: seq = posix_modes(v).application_cursor ? "\033OD" : "\033[D"; break;
    case 124: seq = posix_modes(v).application_cursor ? "\033OC" : "\033[C"; break;
    case 125: seq = posix_modes(v).application_cursor ? "\033OB" : "\033[B"; break;
    case 126: seq = posix_modes(v).application_cursor ? "\033OA" : "\033[A"; break;
    case 117: seq = "\033[3~"; break;
    case 115: seq = "\033[H"; break;
    case 119: seq = "\033[F"; break;
    case 116: seq = "\033[5~"; break;
    case 121: seq = "\033[6~"; break;
    default:
        seq = SEND(const char *)(GET(event, "characters"), SEL_OF("UTF8String"));
    }
    if (seq) posix_send(v, seq, strlen(seq));
}

static bool paint(id view, mac_font *f, CGColorSpaceRef rgb, termole_frame *frame,
                  int w, int h, bool focused)
{
    if (w <= 0 || h <= 0 || (size_t)w * h > 64000000) return false;
    CGContextRef surface = CGBitmapContextCreate(NULL, w, h, 8, 4*w, rgb,
        kCGBitmapByteOrder32Host | kCGImageAlphaNoneSkipFirst);
    if (!surface) return false;
    bool ok = termole_render(CGBitmapContextGetData(surface), w, h, &f->font, frame, focused);
    CGImageRef image = ok ? CGBitmapContextCreateImage(surface) : NULL;
    CGContextRelease(surface);
    if (!image) return false;
    id native = SEND(id, CGImageRef, CGSize)(GET(CLASS("NSImage"), "alloc"),
        SEL_OF("initWithCGImage:size:"), image, CGSizeMake(w, h));
    CGImageRelease(image);
    SEND(void, id)(view, SEL_OF("setImage:"), native);
    CALL(native, "release");
    return native != nil;
}

static void set_title(id window, const char *text)
{
    CFStringRef title = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
    if (title) {
        SEND(void, id)(window, SEL_OF("setTitle:"), (id)title);
        CFRelease(title);
    }
}

static void release_font(mac_font *f)
{
    if (f->scratch) CGContextRelease(f->scratch);
    if (f->face) CFRelease(f->face);
}

int main(int argc, char **argv)
{
    cli_options options = {0};
    int status = parse_cli(argc, argv, &options);
    if (status >= 0) return status;
    setenv("TERM", "xterm-256color", 1);
    /* Start the PTY before AppKit initializes background threads. */
    char *shell[] = {"/bin/sh", "-c", options.config.shell};
    bool configured = options.first == argc && options.config.shell[0] && !options.tui.path;
    posix_view *v = posix_open(configured ? shell : argv + options.first,
                               configured ? 3 : argc - options.first,
                               options.config.columns, options.config.rows,
                               options.pipe_io, options.pipe_error, &options.tui);
    if (!v) return 1;
    if (!share_listen()) { posix_close(v); return 1; }
    id pool = GET(CLASS("NSAutoreleasePool"), "new");
    id app = GET(CLASS("NSApplication"), "sharedApplication");
    SEND(BOOL, long)(app, SEL_OF("setActivationPolicy:"), 0);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    mac_font font = {0};
    int code = 1;
    if (!rgb || !load_font(&font, rgb, &options.config)) goto cleanup;
    CGRect rect = CGRectMake(0, 0, options.config.columns * font.font.width,
                             options.config.rows * font.font.height);
    id window = SEND(id, CGRect, unsigned long, unsigned long, BOOL)(GET(CLASS("NSWindow"), "alloc"),
        SEL_OF("initWithContentRect:styleMask:backing:defer:"), rect, options.borderless ? 0 : 15, 2, NO);
    if (!window) goto cleanup;
    SEND(void, BOOL)(window, SEL_OF("setReleasedWhenClosed:"), NO);
    set_title(window, options.config.title);
    id view = SEND(id, CGRect)(GET(CLASS("NSImageView"), "alloc"), SEL_OF("initWithFrame:"), rect);
    SEND(void, id)(window, SEL_OF("setContentView:"), view);
    if (options.tui.path) SEND(void, BOOL)(window, SEL_OF("setAcceptsMouseMovedEvents:"), YES);
    CALL(window, "center");
    CALL(app, "finishLaunching");
    SEND(void, id)(window, SEL_OF("makeKeyAndOrderFront:"), nil);
    SEND(void, BOOL)(app, SEL_OF("activateIgnoringOtherApps:"), YES);
    termole_frame frame = {0};
    bool focused = false;
    while (SEND(BOOL)(window, SEL_OF("isVisible"))) {
        id iteration = GET(CLASS("NSAutoreleasePool"), "new");
        id until = SEND(id, double)(CLASS("NSDate"), SEL_OF("dateWithTimeIntervalSinceNow:"), 0.016);
        id event = SEND(id, unsigned long, id, id, BOOL)(app,
            SEL_OF("nextEventMatchingMask:untilDate:inMode:dequeue:"), ~0UL, until,
            (id)kCFRunLoopDefaultMode, YES);
        bool reloaded = false;
        if (event) {
            unsigned long flags = SEND(unsigned long)(event, SEL_OF("modifierFlags"));
            unsigned long kind = SEND(unsigned long)(event, SEL_OF("type"));
            if (options.tui.path && ((kind >= 1 && kind <= 7) || kind == 22)) {
                const char *types[] = {"", "down", "up", "rightDown", "rightUp", "move", "move", "move"};
                const char *type = kind == 22 ?
                    (SEND(double)(event, SEL_OF("scrollingDeltaY")) > 0 ? "wheelUp" : "wheelDown") : types[kind];
                CGPoint pt = SEND(CGPoint)(event, SEL_OF("locationInWindow"));
                if (pt.y >= 0 && pt.y < rect.size.height)
                    posix_mouse(v, type, (int)pt.x / font.font.width,
                        (int)(rect.size.height - 1 - pt.y) / font.font.height);
            }
            if (SEND(unsigned long)(event, SEL_OF("type")) == 10 && !(flags & (1UL << 20))) {
                const unsigned long ctrl_shift = (1UL << 17) | (1UL << 18);
                if ((flags & ctrl_shift) == ctrl_shift && SEND(unsigned short)(event, SEL_OF("keyCode")) == 96) {
                    startup_config next;
                    mac_font candidate = {0};
                    if (config_prepare(options.path, options.script, &options.config, &next) &&
                        load_font(&candidate, rgb, &next)) {
                        release_font(&font);
                        font = candidate;
                        font.font.context = &font;
                        options.config = next;
                        set_title(window, next.title);
                        reloaded = true;
                    } else release_font(&candidate);
                } else keypress(v, event);
            } else SEND(void, id)(app, SEL_OF("sendEvent:"), event);
        }
        CGRect bounds = view_bounds(view);
        bool active = SEND(BOOL)(window, SEL_OF("isKeyWindow"));
        bool dirty = reloaded || active != focused || !CGSizeEqualToSize(rect.size, bounds.size);
        focused = active;
        if (reloaded || !CGSizeEqualToSize(rect.size, bounds.size)) {
            rect = bounds;
            int cols = (int)fmin(1000, fmax(1, bounds.size.width / font.font.width));
            int rows = (int)fmin(1000, fmax(1, bounds.size.height / font.font.height));
            posix_resize(v, cols, rows);
        }
        if (posix_refresh(v, &frame)) dirty = true;
        if (dirty && frame.cells)
            paint(view, &font, rgb, &frame, (int)rect.size.width, (int)rect.size.height, focused);
        CALL(app, "updateWindows");
        CALL(iteration, "drain");
        if (!posix_running(v)) { code = posix_wait(v); break; }
    }
    CALL(view, "release");
    CALL(window, "release");
cleanup:
    release_font(&font);
    if (rgb) CGColorSpaceRelease(rgb);
    CALL(pool, "drain");
    share_stop();
    posix_close(v);
    return code;
}
