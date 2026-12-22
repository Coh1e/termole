const std = @import("std");

pub fn build(b: *std.Build) void {
    if (b.graph.host.result.os.tag != .windows or b.graph.host.result.cpu.arch != .x86_64)
        @panic("Termole requires Windows 10 1809 x64 or later");
    // A portable build must not depend on the build machine's CPU extensions.
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .os_version_min = .{ .windows = .win10_rs5 }, .abi = .gnu, .cpu_model = .baseline });
    const optimize = b.standardOptimizeOption(.{});
    // Optional ncurses data for clients. The single EXE never needs tic.
    const tic = b.option([]const u8, "tic", "Path to the ncurses terminfo compiler") orelse "tic";
    const compile_info = b.addSystemCommand(&.{ tic, "-x", "-o" });
    const database = compile_info.addOutputDirectoryArg2("terminfo", .{});
    compile_info.addArgs(&.{ "-e", "foot,foot-direct" });
    compile_info.addFileArg(b.path("third_party/foot/foot.info"));
    const install_info = b.addInstallDirectory(.{ .source_dir = database, .install_dir = .prefix, .install_subdir = "share/terminfo" });
    b.step("terminfo", "Compile and install foot and foot-direct under the build prefix").dependOn(&install_info.step);
    // Match the upstream VT release profile without weakening Termole's checks.
    const vt_optimize: std.lang.Optimize = if (optimize == .safe) .fast else optimize;
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = vt_optimize, .simd = true });
    b.installFile("LICENSE", "LICENSE");
    b.installFile("THIRD_PARTY_NOTICES.md", "THIRD_PARTY_NOTICES.md");
    b.installFile("README.md", "README.md");
    b.installFile("third_party/libghostty-vt/LICENSE", "licenses/libghostty-vt.txt");
    const vt = b.createModule(.{
        .root_source_file = b.path("src/vt.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    vt.addImport("ghostty", ghostty.module("ghostty-vt"));
    const metadata = b.addOptions();
    metadata.addOption([]const u8, "version", @import("build.zig.zon").version);
    const package_version = std.SemanticVersion.parse(@import("build.zig.zon").version) catch @panic("Invalid package version");
    metadata.addOption([]const u8, "firmware", b.fmt("{d:0>2}{d:0>2}{d:0>2}", .{ package_version.major, package_version.minor, package_version.patch }));
    const metadata_module = metadata.createModule();
    vt.addImport("metadata", metadata_module);
    vt.linkSystemLibrary("bcrypt", .{});
    // Windows 10 1809 ships the ICU common API in icuuc.dll.
    const icu_def = b.addWriteFiles().add("icuuc.def", "LIBRARY icuuc.dll\nEXPORTS\nu_charType\nu_hasBinaryProperty\nu_isupper\nu_islower\nu_foldCase\nu_toupper\nubrk_open\nubrk_next\nubrk_close\n");
    const icu = b.addSystemCommand(&.{ b.graph.zig_exe, "dlltool", "-m", "i386:x86-64", "-d" });
    icu.addFileArg(icu_def);
    icu.addArg("-l");
    vt.addObjectFile(icu.addOutputFileArg("icuuc.lib"));
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = vt }));
    const test_step = b.step("test", "Run all tests including desktop pixel checks");
    const vt_step = b.step("test-vt", "Run VT tests and the ConPTY protocol probe");
    vt_step.dependOn(&tests.step);
    test_step.dependOn(vt_step);
    const session = b.createModule(.{
        .root_source_file = b.path("src/session.zig"),
        .target = target,
        .optimize = optimize,
    });
    const user_paths = b.createModule(.{ .root_source_file = b.path("src/user_paths.zig"), .target = target, .optimize = optimize });
    const path_tests = b.addRunArtifact(b.addTest(.{ .root_module = user_paths }));
    test_step.dependOn(&path_tests.step);
    session.addImport("user_paths", user_paths);
    session.addImport("vt", vt);
    const conpty = "third_party/conpty/1.25.261109001/";
    session.addAnonymousImport("console-host", .{ .root_source_file = b.path(conpty ++ "OpenConsole.exe") });
    session.addAnonymousImport("console-dll", .{ .root_source_file = b.path(conpty ++ "conpty.dll") });
    session.linkSystemLibrary("bcrypt", .{});
    session.linkSystemLibrary("kernel32", .{});
    const session_tests = b.addRunArtifact(b.addTest(.{ .root_module = session }));
    test_step.dependOn(&session_tests.step);
    b.step("test-session", "Verify ConPTY launch, child lifetime and streams").dependOn(&session_tests.step);

    const app = b.addExecutable(.{
        .name = "termole",
        .win32_manifest = b.path("src/termole.manifest"),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    app.root_module.addWin32ResourceFile(.{ .file = b.path("src/termole.rc") });
    app.root_module.addImport("user_paths", user_paths);
    app.root_module.addImport("session", session);
    app.root_module.addImport("vt", vt);
    app.root_module.addImport("metadata", metadata_module);
    const toml = b.path("third_party/tomlc17");
    const parser = b.addTranslateC(.{
        .root_source_file = toml.path(b, "src/tomlc17.h"),
        .target = target,
        .optimize = optimize,
    });
    app.root_module.addImport("toml", parser.createModule());
    const js = b.path("third_party/quickjs/2026-06-04");
    const unpack = b.addSystemCommand(&.{ "tar.exe", "-xf" });
    unpack.addFileArg(js.path(b, "quickjs-2026-06-04.tar.xz"));
    unpack.addArg("-C");
    const engine = unpack.addOutputDirectoryArg2("quickjs", .{}).path(b, "quickjs-2026-06-04");
    const bindings = b.addTranslateC(.{
        .root_source_file = engine.path(b, "quickjs.h"),
        .target = target,
        .optimize = optimize,
    });
    app.root_module.addImport("quickjs", bindings.createModule());
    const prepare_js = b.addRunArtifact(b.addExecutable(.{
        .name = "prepare-quickjs",
        .root_module = b.createModule(.{ .root_source_file = b.path("scripts/prepare-quickjs.zig"), .target = b.graph.host, .optimize = .Debug }),
    }));
    prepare_js.addFileArg(engine.path(b, "quickjs.c"));
    const prepared_js = prepare_js.addOutputFileArg("quickjs.c");
    prepare_js.addFileArg(engine.path(b, "libregexp.c"));
    // Independent allocator and timeout hooks for non-scripted terminal windows.
    app.root_module.addCSourceFile(.{
        .file = prepare_js.addOutputFileArg("termole-regexp.c"),
        .flags = &.{
            "-std=gnu11",                                       "-Doffsetof=__builtin_offsetof",                              "-D_GNU_SOURCE",
            "-Dlre_parse_escape=termole_re_parse_escape",       "-Dlre_compile=termole_re_compile",                           "-Dlre_exec=termole_re_exec",
            "-Dlre_get_alloc_count=termole_re_get_alloc_count", "-Dlre_get_capture_count=termole_re_get_capture_count",       "-Dlre_get_flags=termole_re_get_flags",
            "-Dlre_get_groupnames=termole_re_get_groupnames",   "-Dlre_check_stack_overflow=termole_re_check_stack_overflow", "-Dlre_check_timeout=termole_re_check_timeout",
            "-Dlre_realloc=termole_re_realloc",
        },
    });
    const js_flags: []const []const u8 = &.{ "-std=gnu11", "-Doffsetof=__builtin_offsetof", "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2026-06-04\"" };
    app.root_module.addIncludePath(engine);
    app.root_module.addCSourceFile(.{ .file = prepared_js, .flags = js_flags });
    app.root_module.addCSourceFiles(.{
        .root = engine,
        .files = &.{ "dtoa.c", "cutils.c", "libregexp.c", "libunicode.c" },
        // Use the compiler's offsetof instead of cutils.h's null-pointer fallback.
        .flags = js_flags,
    });
    b.getInstallStep().dependOn(&b.addInstallFile(js.path(b, "LICENSE"), "licenses/quickjs.txt").step);
    app.root_module.addCSourceFile(.{ .file = toml.path(b, "src/tomlc17.c"), .flags = &.{"-std=c17"} });
    b.getInstallStep().dependOn(&b.addInstallFile(toml.path(b, "LICENSE"), "licenses/tomlc17.txt").step);
    const sdk = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add("sdk.h", "#include <windows.h>\n#include <winhttp.h>\n#include <shellscalingapi.h>\n#include <propsys.h>\n#include <wtsapi32.h>\n#include <dwmapi.h>\n#include <dwrite.h>\n#include <d2d1.h>\n#include <d3d11.h>\n#include <dxgi1_2.h>\n"),
        .target = target,
        .optimize = optimize,
    });
    const windows = sdk.createModule();
    const desktop_state = b.createModule(.{
        .root_source_file = b.path("tests/desktop_state.zig"),
        .target = target,
        .optimize = optimize,
    });
    desktop_state.addImport("sdk", windows);
    desktop_state.linkSystemLibrary("wtsapi32", .{});
    app.root_module.addImport("desktop_state", desktop_state);
    session.addImport("sdk", windows);
    app.root_module.addImport("sdk", windows);
    const hosted = b.addExecutable(.{
        .name = "hosted-test",
        .root_module = b.createModule(.{ .root_source_file = b.path("tests/hosted.zig"), .target = target, .optimize = optimize }),
    });
    hosted.root_module.addImport("sdk", windows);
    hosted.root_module.addImport("desktop_state", desktop_state);
    hosted.root_module.addImport("metadata", metadata_module);
    hosted.root_module.linkSystemLibrary("user32", .{});
    hosted.root_module.linkSystemLibrary("gdi32", .{});
    hosted.root_module.linkSystemLibrary("dwmapi", .{});
    hosted.root_module.linkSystemLibrary("advapi32", .{});
    const desktop = b.addRunArtifact(hosted);
    desktop.has_side_effects = true;
    desktop.addArg("--desktop");
    desktop.addArtifactArg(app);
    b.step("test-desktop", "Move the real pointer to resize a test window and sample DWM composition").dependOn(&desktop.step);
    const modes = b.addRunArtifact(hosted);
    modes.has_side_effects = true;
    modes.addArg("--check-modes");
    modes.addArtifactArg(app);
    modes.addArg("--config");
    modes.addFileArg(b.addWriteFiles().add("modes.toml", "[bell]\nsystem = false\n"));
    modes.addArg("--script");
    modes.addFileArg(b.addWriteFiles().add("modes.js",
        \\termole.on("bell", () => termole.send("bell-ok"));
        \\termole.on("promptStart", () => termole.send("A"));
        \\termole.on("inputStart", () => termole.send("B"));
        \\termole.on("commandStart", e => termole.send("C:" + e.command));
        \\termole.on("commandEnd", e => {
        \\  const info = termole.sessionInfo();
        \\  if (!termole.text("visible").includes("VTok")) return termole.send("!");
        \\  if (!termole.text("visible").includes("XX XX\nXX XX")) return termole.send("?");
        \\  if (!termole.text("visible").includes("edge!")) throw Error(JSON.stringify(termole.text("visible")));
        \\  if (!termole.text("visible").includes("e\u0301e\u0301e\u0301:ABABAB!")) throw Error(JSON.stringify(termole.text("visible")));
        \\  termole.send("D:" + e.exitCode + ":" + e.error + ":" + info.title + ":" + info.directoryUri);
        \\});
    ));
    modes.addArgs(&.{ "-L", "-o", "login-shell=false", "-t", "xterm", "-W", "47x13", "--" });
    modes.addArtifactArg(hosted);
    modes.addArg("--mode-probe");
    modes.addArg("login test 中文");
    modes.expectExitCode(0);
    modes.expectStdOutEqual("");
    modes.expectStdErrEqual("");
    vt_step.dependOn(&modes.step);
    const hosted_check = b.addRunArtifact(hosted);
    // Keep helper icon files inside the test workspace, including when the
    // launcher supplies a package-private Windows temporary directory.
    const test_tmp = b.root.joinString(b.allocator, ".zig-cache") catch @panic("OOM");
    const module_files = b.addWriteFiles();
    _ = module_files.add("project/init.js", "throw Error('unexpected project script');");
    _ = module_files.add("init.js", "if (globalThis.loaded) throw Error('duplicate import'); globalThis.loaded = true;");
    _ = module_files.add("enabled.js",
        \\import "./init.js";
        \\import "./INIT.JS";
        \\if (!globalThis.loaded) throw Error("missing module");
        \\termole.on("ready", () => termole.set("main.title", "trusted-ready"));
        \\termole.on("reload", () => termole.set("main.title", "trusted-reloaded"));
    );
    const hosted_files = [_]std.Build.LazyPath{
        module_files.add("hosted.js",
            \\termole.set("main.locked-title", true);
            \\function count(event) {
            \\  const value = termole.sharedGet("test/windows") ?? {count: 0};
            \\  termole.sharedSet("test/windows", {count: ++value.count});
            \\  termole.set("main.title", event.type + "-" + value.count);
            \\}
            \\termole.on("ready", count);
            \\termole.on("reload", count);
        ),
        b.addWriteFiles().add("control.js",
            \\termole.set("main.locked-title", true);
            \\termole.set("bell.system", false);
            \\termole.on("bell", () => termole.set("main.title", "controller-ok"));
            \\termole.on("ready", () => {
            \\  const sessions = termole.sessions();
            \\  if (sessions.length !== 3 || sessions.filter(s => s.current).length !== 1) throw Error();
            \\  const shell = sessions.find(s => !s.current && !s.pipe).id;
            \\  const pipe = sessions.find(s => s.pipe).id;
            \\  for (const s of sessions) {
            \\    const info = s.current ? termole.sessionInfo() : termole.sessionInfo(s.id);
            \\    if (info.id !== s.id || !info.cols || !info.rows || typeof info.visible !== "boolean") throw Error("session snapshot");
            \\  }
            \\  let errors = 0;
            \\  for (const bad of [0, -1, 1.5, NaN, '1', 2**32]) {
            \\    try { termole.closeSession(bad); } catch { errors++; }
            \\  }
            \\  if (errors !== 6) throw Error();
            \\  try { termole.send("x".repeat(1048577), shell); } catch { errors++; }
            \\  if (errors !== 7) throw Error();
            \\  termole.run("cmd.exe /d /c exit 65", result => {
            \\    if (result.error !== null || result.code !== 65 || result.stdout.byteLength || result.stderr.byteLength) throw Error();
            \\    const input = Uint8Array.from("!cls & echo HOSTED&echo SECOND\r!", c => c.charCodeAt(0));
            \\    termole.send(input.subarray(1, -1), shell);
            \\    input.fill(0);
            \\  });
            \\  let phase = 0;
            \\  let previousChild;
            \\  let launch = 0;
            \\  const expectedDirs = ["src", "tests", "src"];
            \\  const probe = 'powershell.exe -NoProfile -NonInteractive -Command "Write-Host ($env:TERMOLE_CHILD_MARK + [char]47 + (Get-Location).Path.Split([char]92)[-1]); Start-Sleep -Seconds 20"';
            \\  const timer = setInterval(() => {
            \\    if (phase === 0) {
            \\      if (!termole.text("visible", shell).startsWith("HOSTED\nSECOND")) return;
            \\      termole.selectBlock(3, 1, 1, 0, shell);
            \\      phase = 4;
            \\    } else if (phase === 4) {
            \\      if (termole.text("selected", shell) !== "OST\nECO") return;
            \\      if (termole.text("selected") !== null) throw Error("wrong selection owner");
            \\      termole.select(0, 0, 5, 0, shell);
            \\      phase = 1;
            \\    } else if (phase === 1) {
            \\      const snapshot = termole.text("selected", shell);
            \\      if (snapshot !== "HOSTED") return;
            \\      phase = -1;
            \\      termole.run('powershell.exe -NoProfile -NonInteractive -Command "[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput())"', snapshot, r => {
            \\        if (r.error || r.code !== 0 || String.fromCharCode(...new Uint8Array(r.stdout)) !== snapshot) throw Error();
            \\        termole.select(shell);
            \\        phase = 2;
            \\      });
            \\    } else if (phase === 2) {
            \\      if (termole.text("selected", shell) !== null) return;
            \\      for (const args of [[false], [""], ["\t"], ["abc\0def"], ["a".repeat(32767)], [null, 0], [null, shell, 1]]) {
            \\        try { termole.openTerminal(...args); } catch { continue; }
            \\        throw Error("accepted invalid launch");
            \\      }
            \\      termole.openTerminal(probe, shell);
            \\      phase = 5;
            \\    } else if (phase === 5) {
            \\      const child = termole.sessions().find(s => !sessions.some(old => old.id === s.id));
            \\      if (!child || child.pipe || !termole.text("visible", child.id).includes("from peer/" + expectedDirs[launch])) return;
            \\      previousChild = child.id;
            \\      termole.closeSession(child.id);
            \\      if (++launch === expectedDirs.length) {
            \\        termole.closeSession(pipe);
            \\        phase = 3;
            \\        return;
            \\      }
            \\      const host = launch === 1 ? "" : "remote.invalid";
            \\      termole.send("powershell.exe -NoProfile -NonInteractive -Command \"$p = [uri](Resolve-Path ../tests).Path; [Console]::Write([string][char]27 + ']7;file://" + host + "' + $p.AbsoluteUri.Substring(7) + [char]7)\"\r", shell);
            \\      phase = 6;
            \\    } else if (phase === 6) {
            \\      if (termole.sessions().some(s => s.id === previousChild)) return;
            \\      const uri = termole.sessionInfo(shell).directoryUri;
            \\      if (!uri?.endsWith("/tests") || !uri.startsWith(launch === 1 ? "file:///" : "file://remote.invalid/")) return;
            \\      termole.openTerminal(probe, shell);
            \\      phase = 5;
            \\    } else if (phase === 3 && !termole.sessions().some(s => s.id === pipe)) {
            \\      clearInterval(timer);
            \\      try { termole.send("exit 99\r", pipe); } catch {
            \\        termole.send("exit 43\r", shell);
            \\        termole.send("powershell.exe -NoProfile -Command [Console]::Write([char]7)\r");
            \\      }
            \\    }
            \\  }, 20);
            \\});
        ),
        b.addWriteFiles().add("hosted-env.toml",
            \\[main]
            \\term = "xterm-256color"
            \\[environment]
            \\TERMOLE_HOSTED_64C87B = "isolated"
        ),
        b.addWriteFiles().add("callback-error.js",
            \\termole.bind("F8", () => { throw Error("diagnostic while stderr is full"); });
            \\termole.on("ready", async () => { throw Error("peer\n失败"); });
        ),
        b.addWriteFiles().add("concurrent-input.js",
            \\termole.on("ready", () => {
            \\  let round = 0;
            \\  const timer = setInterval(() => {
            \\    const text = termole.text("visible");
            \\    if (text.includes("slow-ready")) {
            \\      clearInterval(timer);
            \\      const block = new Uint8Array(8192);
            \\      for (let i = 0; i < 128; ++i) termole.send(block.fill(65 + i % 26));
            \\      block.fill(0);
            \\      termole.sharedSet("input/queued", true);
            \\      termole.set("main.locked-title", true);
            \\      termole.set("main.title", "input-queued");
            \\    } else if ((round || text.includes("fast-ready")) && termole.sharedGet("input/queued")) {
            \\      if (round && !text.includes("ack-" + round + "!")) return;
            \\      termole.send(Uint8Array.of(65 + round % 26));
            \\      if (++round === 32) clearInterval(timer);
            \\    }
            \\  }, 10);
            \\});
        ),
        b.addWriteFiles().add("notice.js",
            \\let shown = false;
            \\termole.on("notification", e => {
            \\  shown = e.button === 0 && e.buttons[1] === "A&B" && e.body === "body text";
            \\});
            \\termole.on("notificationClick", e => {
            \\  termole.send(shown && e.button === 2 && e.buttons[1] === "A&B" ? "clicked" : "!");
            \\});
        ),
        b.addWriteFiles().add("pipe-selection.js",
            \\termole.bind("F6", () => {
            \\  if (termole.text("command-output") !== "历史\nABCDE\n末尾\n") throw Error("command snapshot mismatch");
            \\  termole.select(1, 0, 3, 0);
            \\  termole.set("main.locked-title", true);
            \\  termole.set("main.title", "pipe-selected-ready");
            \\});
        ),
    };
    const hosted_io = b.addRunArtifact(hosted);
    for ([_]*std.Build.Step.Run{ hosted_check, hosted_io }) |step| {
        // Window focus and delivery of ConPTY output vary between runs.
        step.has_side_effects = true;
        if (step == hosted_io) {
            step.addArg("--isolated");
            step.addArtifactArg(hosted);
            step.addArg("--no-capture");
        } else step.addArg("--pixels-only");
        step.addArtifactArg(app);
        for (hosted_files) |file| step.addFileArg(file);
        step.expectExitCode(0);
        step.expectStdOutEqual("");
        step.expectStdErrEqual("");
    }
    b.step("test-hosted", "Run Server, redirected streams and text pipe integration checks without pixel capture").dependOn(&hosted_io.step);
    const shells = b.addRunArtifact(hosted);
    shells.has_side_effects = true;
    shells.addArg("--isolated");
    shells.addArtifactArg(hosted);
    shells.addArg("--shell-driver");
    shells.addArtifactArg(app);
    shells.addFileArg(b.path("tests/shell-pipe.js"));
    shells.expectExitCode(0);
    shells.expectStdOutEqual("");
    shells.expectStdErrEqual("");
    b.step("test-shell", "Verify direct CMD and interactive PowerShell pipe results").dependOn(&shells.step);
    test_step.dependOn(&shells.step);

    // Explicit only: drives real foreground keys and uses the desktop clipboard.
    const paste = b.addSystemCommand(&.{ "pwsh", "-NoProfile", "-STA", "-File" });
    paste.addFileArg(b.path("tests/shell-paste.ps1"));
    paste.addArg("-Exe");
    paste.addArtifactArg(app);
    paste.has_side_effects = true;
    const tui = b.addSystemCommand(&.{ "pwsh", "-NoProfile", "-STA", "-File" });
    tui.addFileArg(b.path("tests/tui.ps1"));
    tui.addArg("-Exe");
    tui.addArtifactArg(app);
    tui.has_side_effects = true;
    b.step("test-tui", "Verify QuickJS programs and CMD/PowerShell results").dependOn(&tui.step);
    const dialogs = b.addSystemCommand(&.{ "pwsh", "-NoProfile", "-STA", "-File" });
    dialogs.addFileArg(b.path("tests/shell-paste.ps1"));
    dialogs.addArgs(&.{ "-Scripted", "-Exe" });
    dialogs.addArtifactArg(app);
    dialogs.has_side_effects = true;
    b.step("test-tui-paste", "Verify owned TUI windows on the active desktop").dependOn(&dialogs.step);
    b.step("test-shell-paste", "Check interactive paste prompts in CMD, Clink and PowerShell").dependOn(&paste.step);
    test_step.dependOn(&hosted_check.step);
    test_step.dependOn(&hosted_io.step);
    for ([_][]const u8{ "winhttp", "ws2_32", "user32", "imm32", "ole32", "advapi32", "shell32", "d2d1", "dwrite", "d3d11", "dxguid", "shcore", "dwmapi", "gdi32" }) |lib| app.root_module.linkSystemLibrary(lib, .{});
    b.installArtifact(app);
    // Shells decide whether to wait from the PE header before main runs.
    // The embedded policy suppresses console allocation for Explorer launches.
    app.subsystem = .console;
    b.step("single", "Install the standalone Termole executable only").dependOn(&b.addInstallFile(app.getEmittedBin(), "bin/termole.exe").step);
    app.root_module.addAnonymousImport("console-license", .{ .root_source_file = b.path(conpty ++ "LICENSE") });
    app.root_module.addAnonymousImport("project-license", .{ .root_source_file = b.path("LICENSE") });
    app.root_module.addAnonymousImport("notices", .{ .root_source_file = b.path("THIRD_PARTY_NOTICES.md") });
    inline for (.{ "uucode-LICENSE.md", "LICENSE_Bjoern_Hoehrmann", "LICENSE_unicode", "wuffs-LICENSE-MIT", "highway-LICENSE-BSD3", "simdutf-LICENSE-MIT" }) |file| {
        b.installFile("third_party/libghostty-vt/" ++ file, "licenses/" ++ file);
        app.root_module.addAnonymousImport(file, .{ .root_source_file = b.path("third_party/libghostty-vt/" ++ file) });
    }
    app.root_module.addAnonymousImport("vt-license", .{ .root_source_file = b.path("third_party/libghostty-vt/LICENSE") });
    app.root_module.addAnonymousImport("js-license", .{ .root_source_file = js.path(b, "LICENSE") });
    app.root_module.addAnonymousImport("toml-license", .{ .root_source_file = toml.path(b, "LICENSE") });
    const window_test_exe = b.addTest(.{ .root_module = app.root_module });
    const window_tests = b.addRunArtifact(window_test_exe);
    window_tests.has_side_effects = true;
    // Keep the full desktop probes out of each other's focus and modal loops.
    // The standalone test-hosted and test-input targets stay independent.
    hosted_check.step.dependOn(&window_tests.step);
    window_tests.step.dependOn(&modes.step);
    // Resolve the console probe relative to a test-only working directory.
    // The configuration tests also exercise relative src and tests paths.
    const fixtures = b.addWriteFiles();
    _ = fixtures.addCopyFile(hosted.getEmittedBin(), "hosted-test.exe");
    _ = fixtures.addCopyFile(app.getEmittedBin(), "termole.exe");
    _ = fixtures.add("log-probe.toml", "[main]\nterm='xterm'\n");
    _ = fixtures.add("src/.fixture", "");
    _ = fixtures.add("tests/.fixture", "");
    window_tests.setCwd(fixtures.getDirectory());
    const input_tests = b.addRunArtifact(b.addTest(.{ .root_module = app.root_module, .filters = &.{ "bindings.test.", "modified printable keys", "high resolution wheel", "system cursor resources", "OSC 99 split PNG", "only active notification clicks", "multi-button mouse capture", "URL labels", "regex.test.", "login shell defaults", "automatic log color", "native frame colors", "resize snaps only", "clipboard application commands", "OSC 52 ", "script and selection copy", "search editing", "prompt navigation keys", "font zoom keys", "bell actions", "IME follows", "Unicode entry edits" } }));
    const script_tests = b.addRunArtifact(b.addTest(.{ .root_module = app.root_module, .filters = &.{"script.test."} }));
    script_tests.setCwd(fixtures.getDirectory());
    b.step("test-script", "Verify QuickJS modules, callbacks and host integration").dependOn(&script_tests.step);
    const render_tests = b.addRunArtifact(b.addTest(.{ .root_module = app.root_module, .filters = &.{ "offscreen Direct2D", "grapheme and overflow", "render workers" } }));
    b.step("test-render", "Verify Direct2D pixels in memory without desktop capture").dependOn(&render_tests.step);
    input_tests.setCwd(fixtures.getDirectory());
    // Focus and keyboard layout can change between runs of the same binary.
    input_tests.has_side_effects = true;
    // A window station is process-wide. Run this probe before any other
    // test in its process can create a window or install a hook.
    const clipboard = b.createModule(.{ .root_source_file = b.path("tests/clipboard.zig"), .target = target, .optimize = optimize });
    clipboard.addImport("app", app.root_module);
    const delayed = b.addRunArtifact(b.addTest(.{ .name = "clipboard-test", .root_module = clipboard, .filters = &.{"isolated delayed clipboard"} }));
    delayed.has_side_effects = true;
    b.step("test-clipboard", "Verify delayed rendering on a private window station").dependOn(&delayed.step);
    b.step("test-input", "Verify URL labels, wheel accumulation and keyboard input through ConPTY").dependOn(&input_tests.step);
    test_step.dependOn(&window_tests.step);
    // This posts a real Windows banner. Keep it out of the default suite.
    const banner = b.addRunArtifact(app);
    banner.has_side_effects = true;
    banner.addArg("-c");
    banner.addFileArg(b.addWriteFiles().add("banner.toml", "[desktop-notifications]\ninhibit-when-focused=false\n"));
    banner.addArg("--");
    banner.addArtifactArg(hosted);
    banner.addArg("--tray-probe");
    banner.expectExitCode(0);
    b.step("test-notification", "Show a silent tray banner and verify OSC 99 status and close replies").dependOn(&banner.step);
    const cli = b.addRunArtifact(app);
    cli.addArgs(&.{ "--pipe", "--stderr", "-e", "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput());[Console]::Error.Write('diag');exit 37" });
    const payload = "\x00\xff\r\n\x80";
    cli.setStdIn(.{ .bytes = payload });
    cli.expectExitCode(37);
    cli.expectStdOutEqual(payload);
    cli.expectStdErrEqual("diag");
    test_step.dependOn(&cli.step);
    const scripted = b.addRunArtifact(hosted);
    // A real interactive cmd must not receive keys from the active desktop.
    scripted.has_side_effects = true;
    scripted.addArg("--isolated");
    scripted.addArtifactArg(hosted);
    scripted.addArg("--stream-driver");
    scripted.addArtifactArg(app);
    scripted.addFileArg(b.addWriteFiles().add("stream.js",
        \\Object.defineProperty(Object.prototype, "type", {set() { throw Error("unexpected event setter"); }});
        \\termole.on("ready", () => {
        \\  const timeout = setTimeout(() => termole.closeSession(termole.sessions().find(s => s.current).id), 15000);
        \\  const command = 'powershell.exe -NoProfile -NonInteractive -Command "$o=[Console]::OpenStandardOutput();$o.WriteByte(255);[Console]::OpenStandardInput().CopyTo($o);[Console]::Error.Write(\'diag\');exit 37"';
        \\  for (const bad of [{pipe:false}, {pipe:true, stderr:1}]) {
        \\    try { termole.run(command, bad, () => {}); throw Error("invalid pipe options accepted"); }
        \\    catch (e) { if (!(e instanceof TypeError)) throw e; }
        \\  }
        \\  const id = termole.run(command, {pipe:true, stderr:true}, result => {
        \\    if (result.done || result.error || result.stdout.byteLength !== 1 || new Uint8Array(result.stdout)[0] !== 255)
        \\      throw Error("expected greeting before EOF");
        \\    const other = termole.run('powershell.exe -NoProfile -NonInteractive -Command "[Console]::OpenStandardInput().CopyTo([Console]::OpenStandardOutput());exit 41"', {pipe:true, stderr:true}, () => { throw Error("stale callback"); });
        \\    if (!termole.writeTask(other, String(other), true)) throw Error("identity write");
        \\    termole.endTask(other);
        \\    try { termole.writeTask(id, "bad\ud800", true); throw Error("accepted malformed string"); }
        \\    catch (err) { if (!(err instanceof TypeError)) throw err; }
        \\    const data = new Uint8Array(196610);
        \\    data[1] = 128;
        \\    if (!termole.writeTask(id, data.subarray(1, -1), true)) throw Error("first write busy");
        \\    if (termole.writeTask(id, "early", true)) throw Error("missed backpressure");
        \\    data.fill(255);
        \\    termole.reload();
        \\  });
        \\});
        \\termole.on("reload", event => {
        \\  if (!(event.cols > 0 && event.rows > 0)) throw Error("missing reload dimensions");
        \\  // Sending the exit command does not confirm that the shell processed it.
        \\  setTimeout(() => termole.closeSession(termole.sessions().find(s => s.current).id), 15000);
        \\  const ids = termole.pipeTasks();
        \\  if (ids.length === 1) {
        \\    const id = ids[0];
        \\    let received = 0, writes = 0, diag = "";
        \\    termole.attachTask(id, result => {
        \\      if (result.error) throw Error(result.error);
        \\      if (result.writeComplete) writes++;
        \\      for (const b of new Uint8Array(result.stdout)) {
        \\        if (b !== ((id + received++) & 255)) throw Error("second reload binary mismatch");
        \\      }
        \\      diag += String.fromCharCode(...new Uint8Array(result.stderr));
        \\      if (!result.done) return;
        \\      if (received !== 262144 || writes !== 1 || result.code !== 37 || diag !== "diag")
        \\        throw Error("second reload lost completion");
        \\      termole.send(Uint8Array.from("exit 43\r", c => c.charCodeAt(0)).buffer);
        \\    });
        \\    return;
        \\  }
        \\  if (ids.length !== 2 || ids[0] === ids[1]) throw Error("missing pipe after reload");
        \\  let completed = 0, identity = "", identityWrites = 0;
        \\  function finish() {
        \\    if (++completed !== 2) return;
        \\    const buffer = new ArrayBuffer(4, {maxByteLength: 262146});
        \\    const data = new Uint8Array(buffer, 2);
        \\    buffer.resize(262146);
        \\    for (let i = 0; i < data.length; i++) data[i] = (id + i) & 255;
        \\    if (!termole.writeTask(id, data, true)) throw Error("third write busy");
        \\    buffer.resize(0);
        \\    termole.endTask(id);
        \\    let closed = false;
        \\    try { termole.writeTask(id, "bad"); } catch { closed = true; }
        \\    if (!closed) throw Error("accepted input after EOF");
        \\    termole.reload();
        \\  }
        \\  termole.attachTask(ids[1], result => {
        \\    if (result.writeComplete) identityWrites++;
        \\    identity += String.fromCharCode(...new Uint8Array(result.stdout));
        \\    if (!result.done) return;
        \\    if (result.error || result.code !== 41 || identity !== String(ids[1]) || identityWrites !== 1) throw Error("pipe identity changed");
        \\    finish();
        \\  });
        \\  const id = ids[0];
        \\  let received = 0, writes = 0;
        \\  termole.attachTask(id, result => {
        \\    if (result.error || result.done || result.stderr.byteLength) throw Error("unexpected first reload result");
        \\    if (result.writeComplete) {
        \\      if (++writes === 1) {
        \\        if (!termole.writeTask(id, new Uint8Array(131072), true)) throw Error("second write busy");
        \\      } else if (writes > 2) throw Error("duplicate completion");
        \\    }
        \\    for (const b of new Uint8Array(result.stdout)) {
        \\      if (b !== (received++ === 0 ? 128 : 0)) throw Error("binary mismatch");
        \\    }
        \\    if (writes === 2 && received === 327680) finish();
        \\  });
        \\});
    ));
    scripted.expectStdErrEqual("");
    scripted.expectStdOutEqual("");
    scripted.expectExitCode(0);
    test_step.dependOn(&scripted.step);
    b.step("test-pipe-reload", "Verify concurrent Pipe streams, EOF and write completion across two reloads").dependOn(&scripted.step);
    const cwd = b.addRunArtifact(app);
    cwd.addArgs(&.{ "--working-directory", "src", "--pipe", "cmd.exe", "/d", "/q", "/c", "if exist session.zig (echo cwd-ok) else (exit 9)" });
    cwd.setStdIn(.{ .bytes = "" });
    cwd.expectExitCode(0);
    cwd.expectStdOutEqual("cwd-ok\r\n");
    cwd.expectStdErrEqual("");
    test_step.dependOn(&cwd.step);
    const bad_cwd = b.addRunArtifact(app);
    bad_cwd.addArgs(&.{ "-D", "build.zig", "--", "cmd.exe", "/d", "/c", "exit 9" });
    bad_cwd.expectExitCode(1);
    bad_cwd.expectStdOutEqual("");
    bad_cwd.expectStdErrEqual("termole: InvalidWorkingDirectory\n");
    test_step.dependOn(&bad_cwd.step);
    const verify = b.addRunArtifact(app);
    verify.addArgs(&.{ "--check-config", "-c" });
    verify.addFileArg(b.addWriteFiles().add("check.toml", "[key-bindings]\nclipboard-copy='Control+Shift+v'\n"));
    verify.addArgs(&.{ "-o", "clipboard-test=false" });
    verify.expectExitCode(230);
    verify.expectStdErrEqual("termole: UnknownSetting\n");
    verify.expectStdOutEqual("");
    test_step.dependOn(&verify.step);
    const rejected = b.addRunArtifact(app);
    rejected.addArgs(&.{ "-C", "--script" });
    rejected.addFileArg(b.addWriteFiles().add("reject.js", "throw new Error('配置\\n错误\\x1b[31m');"));
    rejected.expectExitCode(230);
    rejected.expectStdOutEqual("");
    rejected.expectStdErrEqual("termole: ScriptEvaluation: 配置 错误 [31m\n");
    test_step.dependOn(&rejected.step);
    const detached = b.addRunArtifact(app);
    detached.addArgs(&.{ "--check-config", "--script" });
    detached.addFileArg(b.addWriteFiles().add("detached.js", "Promise.resolve().then(() => { throw new Error('detached failure'); });"));
    detached.expectExitCode(230);
    detached.expectStdOutEqual("");
    detached.expectStdErrEqual("termole: ScriptEvaluation: detached failure\n");
    test_step.dependOn(&detached.step);
    const valid = b.addRunArtifact(app);
    valid.addArgs(&.{ "-C", "--script" });
    valid.addFileArg(b.addWriteFiles().add("check.js",
        \\function check(x) { return typeof x === 'boolean'; }
        \\if (!check(true) || check('false')) throw Error('typeof');
        \\termole.set('key-bindings.clipboard-copy','Control+Shift+v');
    ));
    valid.addArgs(&.{ "--override=key-bindings.clipboard-paste=F9", "-o", "resize-by-cells=no", "--override", "scrollback.lines=42", "-o", "colors.background=123456" });
    valid.expectExitCode(0);
    valid.expectStdOutEqual("");
    valid.expectStdErrEqual("");
    test_step.dependOn(&valid.step);
    const layered = b.addRunArtifact(app);
    layered.addArg("--config");
    layered.addFileArg(b.addWriteFiles().add("layer.toml", "[environment]\nTERMOLE_LAYER='file'\n"));
    layered.addArg("--script");
    layered.addFileArg(b.addWriteFiles().add("layer.js", "termole.set('environment.TERMOLE_LAYER','script');"));
    layered.addArgs(&.{ "-o", "environment.TERMOLE_LAYER=first", "--override=environment.TERMOLE_LAYER=last=123", "--pipe", "--", "cmd.exe", "/d", "/q", "/c", "echo %TERMOLE_LAYER%" });
    layered.setStdIn(.{ .bytes = "" });
    layered.expectExitCode(0);
    layered.expectStdOutEqual("last=123\r\n");
    layered.expectStdErrEqual("");
    test_step.dependOn(&layered.step);
    const aliases = b.addRunArtifact(app);
    aliases.addArgs(&.{ "--term=cli-term", "-o", "term=generic", "-f", "Consolas:size=13", "--title=CLI test", "--app-id=Termole.Cli", "--pipe", "--", "cmd.exe", "/d", "/q", "/c", "echo %TERM%" });
    aliases.setStdIn(.{ .bytes = "" });
    aliases.expectExitCode(0);
    aliases.expectStdOutEqual("cli-term\r\n");
    aliases.expectStdErrEqual("");
    test_step.dependOn(&aliases.step);
    for ([_][]const u8{ "-v", "--version" }) |flag| {
        const version = b.addRunArtifact(app);
        version.addArgs(&.{ "--config", "not-loaded-for-version.toml", flag });
        version.expectExitCode(0);
        version.expectStdOutEqual("termole " ++ @import("build.zig.zon").version ++ "\n");
        version.expectStdErrEqual("");
        test_step.dependOn(&version.step);
    }
    const licenses = b.addRunArtifact(app);
    licenses.addArg("--licenses");
    licenses.expectStdOutMatch("--- console-license ---");
    licenses.expectStdErrEqual("");
    licenses.expectExitCode(0);
    test_step.dependOn(&licenses.step);
    const class_alias = b.addRunArtifact(app);
    class_alias.addArgs(&.{ "-C", "--class", "Termole.First", "--class=Termole.Second" });
    class_alias.expectExitCode(0);
    class_alias.expectStdOutEqual("");
    class_alias.expectStdErrEqual("");
    test_step.dependOn(&class_alias.step);
    const bad_class = b.addRunArtifact(app);
    bad_class.addArgs(&.{ "-C", "--class=invalid id", "-o", "app-id=Termole.Generic" });
    bad_class.expectExitCode(230);
    bad_class.expectStdOutEqual("");
    bad_class.expectStdErrEqual("termole: InvalidAppId\n");
    test_step.dependOn(&bad_class.step);
    const dimensions = b.addRunArtifact(app);
    dimensions.addArg("--config");
    dimensions.addFileArg(b.addWriteFiles().add("grid-font.toml", "[main]\nfont='TermoleMissingFont, Courier New, Segoe UI Emoji:size=15'\n"));
    dimensions.addArgs(&.{ "--window-size-chars=91x27", "--", "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "if ([Console]::WindowWidth -ne 91 -or [Console]::WindowHeight -ne 27) {exit 9}" });
    dimensions.expectExitCode(0);
    dimensions.expectStdOutEqual("");
    dimensions.expectStdErrEqual("");
    test_step.dependOn(&dimensions.step);
    for ([_]*std.Build.Step.Run{ cli, scripted, cwd, dimensions }) |probe|
        window_tests.step.dependOn(&probe.step);
    const FontCase = enum { warn, quiet, monospace };
    for ([_]FontCase{ .warn, .quiet, .monospace }) |font_case| {
        const proportional = b.addRunArtifact(app);
        proportional.addArgs(&.{ "-f", if (font_case == .monospace) "Consolas:size=13" else "TermoleMissingFont, Arial, Consolas:size=13" });
        if (font_case == .quiet) proportional.addArgs(&.{ "-o", "tweak.font-monospace-warn=false" });
        proportional.addArgs(&.{ "--pipe", "--", "cmd.exe", "/d", "/q", "/c", "echo font" });
        proportional.setStdIn(.{ .bytes = "" });
        proportional.expectExitCode(0);
        proportional.expectStdOutEqual("font\r\n");
        proportional.expectStdErrEqual(if (font_case == .warn) "termole: Arial: primary font appears proportional (disable with tweak.font-monospace-warn=false)\n" else "");
        isolatePaths(proportional, test_tmp);
        proportional.has_side_effects = true;
        window_tests.step.dependOn(&proportional.step);
        test_step.dependOn(&proportional.step);
    }
    const absent = b.addRunArtifact(app);
    absent.addArgs(&.{ "reload", "4294967295" });
    absent.expectExitCode(1);
    absent.expectStdOutEqual("");
    absent.expectStdErrEqual("termole: WindowNotFound\n");
    test_step.dependOn(&absent.step);
    const missing = b.addRunArtifact(app);
    missing.addArgs(&.{ "--pipe", "--", "termole-missing-23934.exe" });
    missing.setStdIn(.{ .bytes = "unused" });
    missing.expectExitCode(1);
    missing.expectStdOutEqual("");
    missing.expectStdErrEqual("termole: SpawnFailed\n");
    test_step.dependOn(&missing.step);
    const invalid = b.addRunArtifact(app);
    invalid.addArgs(&.{ "--pipe", "--" });
    invalid.expectExitCode(2);
    invalid.expectStdOutEqual("");
    invalid.expectStdErrEqual("termole [--borderless] [-c FILE] [--script FILE] [-o [SECTION.]KEY=VALUE]... [--working-directory DIR] [-W COLSxROWS | -w WIDTHxHEIGHT] [-m | -F] [-H | --pipe [--stderr]] [[-- | -e] PROGRAM [ARG ...]]\ntermole [OPTIONS] [--pipe [--stderr]] [--borderless] --js FILE [-- ARGS...]\ntermole --check-config [OPTIONS...]\ntermole reload PID\n-c, --config FILE    -o, --override [SECTION.]KEY=VALUE    -C, --check-config\n-f, --font FONT    -t, --term TERM    -T, --title TITLE    -a, --app-id ID\n-H, --hold (without --pipe)    -e PROGRAM [ARG ...]\n");
    test_step.dependOn(&invalid.step);

    const replay = b.addExecutable(.{
        .name = "vt-replay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/replay.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    replay.root_module.addImport("vt", vt);
    // Keep notifications and the extracted console runtime in the test cache.
    for ([_]*std.Build.Step.Run{ desktop, shells, delayed, banner, session_tests, window_tests, script_tests, input_tests, render_tests, modes, hosted_check, hosted_io, cli, scripted, cwd, bad_cwd, verify, rejected, detached, valid, layered, aliases, class_alias, bad_class, dimensions, absent, missing, invalid }) |run_step| {
        // The dedicated discovery probe supplies its own isolated profile.
        isolatePaths(run_step, test_tmp);
    }
    const run = b.addRunArtifact(replay);
    b.step("replay", "Read VT from stdin and write plain text").dependOn(&run.step);
    const bench = b.addRunArtifact(replay);
    bench.addArg("--bench-search");
    b.step("bench-search", "Measure smart search and navigation in 10000 lines").dependOn(&bench.step);
    const check = b.addRunArtifact(replay);
    check.setStdIn(.{ .bytes = "before\r\x1b[Kafter" });
    check.expectStdOutEqual("after");
    check.expectStdErrEqual("");
    test_step.dependOn(&check.step);
}

fn isolatePaths(step: *std.Build.Step.Run, root: []const u8) void {
    step.setEnvironmentVariable("TMP", root);
    step.setEnvironmentVariable("XDG_CONFIG_HOME", root);
    step.setEnvironmentVariable("XDG_CACHE_HOME", root);
    step.removeEnvironmentVariable("APPDATA");
}
