const std = @import("std");

fn replaceOnce(a: std.mem.Allocator, source: []const u8, from: []const u8, to: []const u8) ![]u8 {
    if (std.mem.count(u8, source, from) != 1) return error.UnexpectedQuickJSVersion;
    return std.mem.replaceOwned(u8, a, source, from, to);
}

// Derive a private variant of the upstream job runner. Keep its reference
// counting and exception handling intact, including the realm held by a job.
fn realmRunner(a: std.mem.Allocator, source: []const u8) ![]const u8 {
    const signature = "int JS_ExecutePendingJob(JSRuntime *rt, JSContext **pctx)";
    const start = std.mem.indexOf(u8, source, signature) orelse return error.UnexpectedQuickJSVersion;
    const end = std.mem.indexOf(u8, source[start..], "\n}\n") orelse return error.UnexpectedQuickJSVersion;
    const runner = try replaceOnce(a, source[start..][0 .. end + 3], signature, "int termole_realm_job(JSRuntime *rt, JSContext *owner, int discard)");
    const scoped = try replaceOnce(a, runner, "e = list_entry(rt->job_list.next, JSJobEntry, link);",
        \\struct list_head *el;
        \\    list_for_each(el, &rt->job_list) {
        \\        e = list_entry(el, JSJobEntry, link);
        \\        if (e->realm == owner)
        \\            break;
        \\    }
        \\    if (el == &rt->job_list)
        \\        return 0;
    );
    const body = try replaceOnce(a, scoped, "JSContext *ctx;", "JSContext *ctx, **pctx = NULL;");
    return replaceOnce(a, body, "res = e->job_func(", "res = discard ? JS_UNDEFINED : e->job_func(");
}

// The normalize callback receives a C string, so enforce the complete JS
// specifier before QuickJS loses its byte length at the callback boundary.
fn checkModuleNames(a: std.mem.Allocator, source: []const u8) ![]const u8 {
    const imports = try replaceOnce(a, source, "cname = JS_AtomToCString(ctx, module_name1);",
        \\size_t specifier_len;
        \\    cname = JS_AtomToCStringLen(ctx, &specifier_len, module_name1);
        \\    if (cname && memchr(cname, 0, specifier_len)) {
        \\        JS_FreeCString(ctx, cname);
        \\        JS_ThrowReferenceError(ctx, "NUL in module specifier");
        \\        cname = NULL;
        \\    }
    );
    return replaceOnce(a, imports, "filename = JS_ToCString(ctx, specifier);",
        \\size_t specifier_len;
        \\    filename = JS_ToCStringLen(ctx, &specifier_len, specifier);
        \\    if (filename && memchr(filename, 0, specifier_len)) {
        \\        JS_FreeCString(ctx, filename);
        \\        JS_ThrowReferenceError(ctx, "NUL in module specifier");
        \\        goto exception;
        \\    }
    );
}

// QuickJS 2026-06-04 packs four opcodes into an int for code_match's
// va_arg(ap, int). Shift in uint32_t, then restore the argument type.
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = try std.process.Args.Iterator.Windows.init(a, init.minimal.args.vector);
    defer args.deinit();
    _ = args.next();
    const input = args.next() orelse return error.MissingSource;
    const output = args.next() orelse return error.MissingOutput;
    const cwd = std.Io.Dir.cwd();
    const source = try cwd.readFileAlloc(init.io, input, a, .limited(4 * 1024 * 1024));
    const shift = "((op4) << 24)";
    const fixed = try replaceOnce(a, source, shift, "((int)((uint32_t)(op4) << 24))");
    const runner = try realmRunner(a, source);
    // Match the byteLength getter for length-tracking views. The original
    // ta->length does not follow ArrayBuffer.resize; the element count does.
    const views = try replaceOnce(a, fixed, "*pbyte_length = ta->length;",
        \\*pbyte_length = ta->track_rab
        \\            ? (size_t)p->u.array.count << typed_array_size_log2(p->class_id)
        \\            : ta->length;
    );
    const checked = try checkModuleNames(a, views);
    try cwd.writeFile(init.io, .{ .sub_path = output, .data = try std.mem.concat(a, u8, &.{ checked, "\n", runner }) });

    // Only the terminal matcher uses GNU ERE backreferences. The JS runtime
    // still builds the unmodified libregexp.c from the pinned archive.
    const regex_input = args.next() orelse return error.MissingSource;
    const regex_output = args.next() orelse return error.MissingOutput;
    const regex = try cwd.readFileAlloc(init.io, regex_input, a, .limited(1024 * 1024));
    const participating = try replaceOnce(a, regex, "if (cptr1_start && cptr1_end) {",
        \\if ((!cptr1_start || !cptr1_end) && termole_re_ere_refs(s->opaque))
        \\                        goto no_match;
        \\                    if (cptr1_start && cptr1_end) {
    );
    // A nested capture that did not participate in a later iteration
    // retains its previous value. Normal VM backtracking still restores it.
    const retained = try replaceOnce(a, participating, "assert(val2 < s->capture_count);",
        \\assert(val2 < s->capture_count);
        \\                if (termole_re_ere_refs(s->opaque))
        \\                    break;
    );
    try cwd.writeFile(init.io, .{ .sub_path = regex_output, .data = try std.mem.concat(a, u8, &.{
        "extern int termole_re_ere_refs(void *);\n", retained,
    }) });
}
