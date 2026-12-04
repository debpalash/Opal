const Translator = @import("translate_c").Translator;
const std = @import("std");
var windows_c_module: ?*std.Build.Module = null;
var compatibility_modules: [3]?*std.Build.Module = @splat(null);
const compatibility_names = [_][]const u8{ "opal-repeat", "opal-fmt", "opal-reflect" };

pub fn build(b: *std.Build) void {
    const version = @import("builtin").zig_version;
    if (comptime version.major == 0 and version.minor == 17) {
        buildSupported(b);
    } else {
        @compileError("Opal requires Zig 0.17.x; found " ++ @import("builtin").zig_version_string ++
            ". Use `mise install && mise exec -- zig build run` or select a Zig 0.17 compiler in PATH.");
    }
}

fn buildSupported(b: *std.Build) void {
    // Configuration reads environment, .env and installed native libraries,
    // and may rebuild the C++ wrapper. Zig 0.17 must not reuse that snapshot
    // after a prefix/toolchain/key changes. Artifact compilation stays cached.
    b.graph.poisonCache();
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Debug builds still compile dvui (and the SDL it builds) optimized: a
    // playing video drives one full UI frame per video frame, and an
    // unoptimized dvui made 1080p HEVC stutter under `zig build run` while
    // mpv needed only ~7 ms per frame. `-Ddebug-deps` keeps them in Debug
    // when stepping through dvui itself.
    const debug_deps = b.option(bool, "debug-deps", "Build dvui/SDL in Debug too (slow playback; for debugging dvui)") orelse false;
    const dvui_optimize = @import("src/core/build_optimize_pure.zig").dependencyOptimize(optimize, debug_deps);
    for ([_][]const u8{ "src/core/repeat_pure.zig", "src/core/fmt_compat.zig", "src/core/enum_compat.zig" }, 0..) |path, i| {
        compatibility_modules[i] = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize });
    }

    const headless = b.option(bool, "headless", "Build headless server (no SDL/X11 link)") orelse false;
    const native_prefix = b.option([]const u8, "native-prefix", "Native dependency prefix containing include/ and lib/");

    // Expose the headless flag to the app as a `build_options` import.
    const build_options = b.addOptions();
    build_options.addOption(bool, "headless", headless);
    // -Dfixture-seams: honour OPAL_ALLOW_LOOPBACK_DOWNLOAD outside Debug, for
    // CI's ReleaseSafe hermetic fixture binary. Release artifacts leave it off.
    build_options.addOption(bool, "fixture_seams", b.option(bool, "fixture-seams", "Honour test-only loopback fixture env vars in non-Debug builds (CI only)") orelse false);

    // Default API keys compiled into the binary so a fresh install works out of
    // the box — end users of a release build don't have to register their own.
    // Resolved at build time from env vars (release CI injects repo secrets),
    // falling back to a repo-root `.env` (gitignored) for local release builds.
    // Empty when unset, which just restores bring-your-own-key behavior. A
    // runtime env var / .env / Settings entry always OVERRIDES the embedded
    // value (see state.loadTmdbTokenFromEnv). NB: an embedded key is extractable
    // from the shipped binary — only bake in free, rate-limited keys (a TMDB
    // read token, an OMDb free key), never anything sensitive.
    // App version, read from build.zig.zon so there is ONE source of truth.
    // updater.zig used to carry its own `APP_VERSION` constant "kept in sync"
    // by hand; it drifted, and v0.6.1 shipped reporting itself as 0.6.0 in the
    // About page — and, worse, telling every 0.6.1 user an update was
    // available forever, because the update check compares this string to the
    // latest GitHub tag (issue #21).
    build_options.addOption([]const u8, "app_version", zonVersion(b));

    build_options.addOption([]const u8, "tmdb_default_token", embeddedKey(b, &.{ "OPAL_TMDB_TOKEN", "TMDB_API_TOKEN" }));
    build_options.addOption([]const u8, "omdb_default_key", embeddedKey(b, &.{ "OPAL_OMDB_KEY", "OMDB_API_KEY" }));
    const build_options_module = build_options.createModule();

    const exe = addBoundExecutable(b, .{
        .name = "opal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.use_llvm = true;
    const native_bindings: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = "opal-native-c",
        .c_source_file = b.path("src/core/native_bindings.h"),
        .target = target,
        .optimize = optimize,
        .extra_args = if (headless) &.{"-DOPAL_HEADLESS=1"} else &.{},
    });
    native_bindings.addIncludePath(b.path("src"));
    native_bindings.addIncludePath(b.path("ort"));
    const bindings_prefix = if (target.result.os.tag == .windows)
        (b.graph.environ_map.get("MINGW_PREFIX") orelse "C:/msys64/mingw64")
    else
        (b.graph.environ_map.get("HOMEBREW_PREFIX") orelse "/opt/homebrew");
    if (target.result.os.tag == .macos or target.result.os.tag == .windows)
        native_bindings.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{bindings_prefix}) });
    if (target.result.os.tag == .macos) {
        const sdk = b.graph.environ_map.get("SDKROOT") orelse std.mem.trim(u8, b.run(&.{ "xcrun", "--show-sdk-path" }), "\r\n ");
        native_bindings.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sdk}) });
        native_bindings.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk}) });
    }
    native_bindings.addIncludePath(b.dependency("ghostty", .{ .target = target, .optimize = .fast, .@"emit-lib-vt" = true, .simd = false }).path("include"));
    native_bindings.addIncludePath(b.dependency("dvui", .{ .target = target, .optimize = dvui_optimize, .backend = .sdl2 }).path("vendor/stb"));
    // Standalone tests need only SQLite. Keep GUI/media headers out of the
    // unit gate, including on runners that provision only libsqlite3-dev.
    const sqlite_bindings: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/core/sqlite_bindings.h"),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.os.tag == .macos or target.result.os.tag == .windows)
        sqlite_bindings.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{bindings_prefix}) });
    if (target.result.os.tag == .macos) {
        const sdk = b.graph.environ_map.get("SDKROOT") orelse std.mem.trim(u8, b.run(&.{ "xcrun", "--show-sdk-path" }), "\r\n ");
        sqlite_bindings.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{sdk}) });
    }
    if (target.result.os.tag == .windows) {
        const windows_bindings: Translator = .init(b.dependency("translate_c", .{}), .{
            .c_source_file = b.path("src/core/windows_bindings.h"),
            .target = target,
            .optimize = optimize,
        });
        windows_bindings.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{bindings_prefix}) });
        windows_c_module = windows_bindings.mod;
    }
    exe.root_module.addImport("opal-native-c", native_bindings.mod);
    if (target.result.os.tag == .windows) exe.root_module.addImport("opal-windows-c", native_bindings.mod);
    // Keep local debugging intact; shipping builds omit debug symbols.
    exe.root_module.strip = b.option(bool, "strip", "Strip executable debug symbols (default: release builds)") orelse (optimize != .debug);

    // Windows: embed an application manifest declaring Per-Monitor-V2 DPI
    // awareness. Windows reads this at process creation (before SDL_Init), so
    // the whole app renders at native pixel density instead of being bitmap-
    // stretched from a virtualized low resolution (the "looks low-res / blurry"
    // report). Also flips on longPathAware. No-op on macOS/Linux.
    if (target.result.os.tag == .windows) {
        exe.win32_manifest = b.path("packaging/windows/opal.manifest");
        // Embed the app icon (resource ID 1) so Explorer, the taskbar and
        // Alt-Tab show the Opal gem instead of the generic default exe icon.
        exe.root_module.addWin32ResourceFile(.{ .file = b.path("packaging/windows/opal.rc") });
        // GUI subsystem for the desktop build so launching the app does NOT pop
        // a console window alongside it. The headless server build keeps the
        // console subsystem (it's a CLI that logs to stdout). Child processes
        // are spawned with CREATE_NO_WINDOW (io_global) so they don't flash
        // their own consoles now that we have none to inherit.
        if (!headless) exe.subsystem = .windows;
    }

    // System SDL2 integration. On Wayland compositors (COSMIC DE, etc.) the bundled SDL2
    // only has X11 support (runs under XWayland) and window title updates are ignored.
    // Linux distributions provide a correctly linked SDL2 (and, on Wayland,
    // native Wayland support). Prefer it by default: Zig 0.16's linker rejects
    // the prebuilt SDL2 archive when it contains shared-library members such
    // as libX11.so. Users can still opt out with `-fsys=sdl2=false`.
    _ = b.systemIntegrationOption("sdl2", .{
        .default = target.result.os.tag == .linux,
    });
    const dvui_dep = b.dependency("dvui", .{
        .target = target,
        .optimize = dvui_optimize,
        // Opal uses SDL2. The default builds every backend and fetches unused
        // SDL3/Codeberg packages even for headless and system-SDL2 builds.
        .backend = .sdl2,
    });

    if (native_prefix) |prefix| {
        b.addSearchPrefix(prefix);
        const include: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/include", .{prefix}) };
        exe.root_module.addIncludePath(include);
        native_bindings.addIncludePath(include);
        sqlite_bindings.addIncludePath(include);
        // translate-c 2 has its own module flags: the executable's include
        // directories do not reach DVUI's generated SDL namespace.
        if (!headless) {
            const backend = dvui_dep.module("dvui_sdl2").import_table.get("backend").?;
            backend.addIncludePath(include);
            addTranslatedInclude(b, backend.import_table.get("sdl2-c").?, include);
        }
    }

    // Homebrew prefix for macOS lib/include paths. Apple Silicon installs to
    // /opt/homebrew (default); Intel macs use /usr/local. `brew shellenv`
    // exports HOMEBREW_PREFIX, so honor it when set.
    const brew_prefix = b.graph.environ_map.get("HOMEBREW_PREFIX") orelse "/opt/homebrew";

    // MSYS2 MINGW64 prefix for Windows lib/include paths. MSYS2 exports
    // MINGW_PREFIX inside a MINGW64 shell (e.g. C:/msys64/mingw64); honor it
    // when set, analogous to HOMEBREW_PREFIX on macOS.
    const mingw_prefix = b.graph.environ_map.get("MINGW_PREFIX") orelse "C:/msys64/mingw64";
    // MSYS2 install root (parent of the mingw64 prefix): `sh` lives in
    // <root>/usr/bin while the compiler and runtime DLLs live in
    // <prefix>/bin. Both are needed by build/run steps below because a plain
    // PowerShell/cmd session has neither on its PATH.
    const msys_root = std.fs.path.dirname(std.mem.trimEnd(u8, mingw_prefix, "/\\")) orelse "C:/msys64";
    const msys_path_prefix = b.fmt("{s}/bin;{s}/usr/bin", .{ mingw_prefix, msys_root });

    const is_windows = target.result.os.tag == .windows;
    const native_test_lib_path: ?[]const u8 = if (target.result.os.tag == .linux) blk: {
        const private_lib_path = (b.root.root_dir.path orelse ".");
        break :blk if (b.graph.environ_map.get("LD_LIBRARY_PATH")) |inherited|
            b.fmt("{s}:{s}", .{ private_lib_path, inherited })
        else
            private_lib_path;
    } else null;

    if (target.result.os.tag == .macos) {
        // Exercise the native About menu without any app bundle metadata.
        const about_compile = b.addSystemCommand(&.{ "clang", "-fobjc-arc", "-framework", "AppKit" });
        about_compile.addFileArg(b.path("tests/native_about.m"));
        about_compile.addArg("-o");
        const about_binary = about_compile.addOutputFileArg("opal-about-test");
        const about_run = b.addSystemCommand(&.{"env"});
        about_run.addFileArg(about_binary);
        about_run.setCwd(b.path("."));
        b.step("test-native-about", "Verify native About routing and capitalized app identity (macOS GUI)").dependOn(&about_run.step);
        // Cancellable native DNS is shared by desktop and headless clients.
        exe.root_module.linkFramework("CoreFoundation", .{});
        exe.root_module.linkFramework("CFNetwork", .{});
        exe.root_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{brew_prefix}) });
        exe.root_module.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{brew_prefix}) });
        // Native Now Playing card + hardware media keys (MPNowPlayingInfoCenter
        // / MPRemoteCommandCenter) — see src/macos/media_remote.m and its Zig
        // side src/player/media_remote.zig. Desktop only: it drags in the ObjC
        // runtime + Foundation, which the desktop build got transitively from
        // dvui's bundled SDL2 and which headless (Phase S1) no longer links.
        if (!headless) {
            exe.root_module.addCSourceFile(.{
                .file = b.path("src/macos/media_remote.m"),
                .flags = &[_][]const u8{ "-fobjc-arc", "-O2" },
            });
            exe.root_module.addCSourceFile(.{
                .file = b.path("src/macos/app_menu.m"),
                .flags = &[_][]const u8{ "-fobjc-arc", "-O2" },
            });
            exe.root_module.addCSourceFile(.{
                .file = b.path("src/macos/open_panel.m"),
                .flags = &[_][]const u8{ "-fobjc-arc", "-O2" },
            });
            exe.root_module.addCSourceFile(.{ .file = b.path("src/macos/lyrics_text.m"), .flags = &.{ "-fobjc-arc", "-O2" } });
            exe.root_module.addCSourceFile(.{ .file = b.path("src/macos/native_browser.m"), .flags = &.{ "-fobjc-arc", "-O2" } });
            exe.root_module.addCSourceFile(.{ .file = b.path("src/macos/live_wallpaper.m"), .flags = &.{ "-fobjc-arc", "-O2" } });
            exe.root_module.addCSourceFile(.{ .file = b.path("src/macos/browser_extensions.m"), .flags = &.{ "-fobjc-arc", "-O2" } });
            exe.root_module.addCSourceFile(.{ .file = b.path("src/macos/browser_security.m"), .flags = &.{ "-fobjc-arc", "-O2" } });
            exe.root_module.addCSourceFile(.{ .file = b.path("src/macos/browser_integration.m"), .flags = &.{ "-fobjc-arc", "-O2" } });
            exe.root_module.addCSourceFile(.{ .file = b.path("src/macos/updater.m"), .flags = &.{ "-fobjc-arc", "-O2" } });
            exe.root_module.linkFramework("ImageIO", .{});
            exe.root_module.linkFramework("Network", .{});
            exe.root_module.linkFramework("WebKit", .{});
            exe.root_module.linkFramework("QuartzCore", .{});
            exe.root_module.linkFramework("CoreGraphics", .{});
            exe.root_module.linkFramework("AppKit", .{});
            exe.root_module.linkFramework("MediaPlayer", .{});
        }
    } else if (is_windows) {
        // Windows (MinGW/MSYS2): headers + import libs from the MINGW64 prefix.
        // dvui's bundled SDL2 supplies the SDL symbols (like macOS), so only
        // SDL2 *headers* are needed from mingw64 (mingw-w64-SDL2 package).
        exe.root_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{mingw_prefix}) });
        exe.root_module.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{mingw_prefix}) });
        // Aro (zig 0.16's translate-c) predefines _FORTIFY_SOURCE=2 for
        // optimized builds; the MinGW fortify inline wrappers it then pulls
        // from <wchar.h> translate into Zig that fails AstGen ("unused local
        // constant"), breaking every @cImport in ReleaseSafe/ReleaseFast.
        // Force fortify off for every module that @cImports windows headers:
        // ours, dvui's (tinyfiledialogs), and dvui's sdl backend (SDL.h).
        exe.root_module.addCMacro("_FORTIFY_SOURCE", "0");
        exe.root_module.linkSystemLibrary("crypt32", .{});
        // Win32 window-procedure fixes the custom title bar can't get through
        // SDL: work-area-aware maximize and caption double-click. Desktop only
        // — it calls into SDL, which the headless build does not link.
        if (!headless) {
            exe.root_module.addCSourceFile(.{
                .file = b.path("src/ui/win_titlebar.c"),
                .flags = &[_][]const u8{"-O2"},
            });
        }
        const dvui_mod = dvui_dep.module("dvui_sdl2");
        dvui_mod.addCMacro("_FORTIFY_SOURCE", "0");
        if (dvui_mod.import_table.get("backend")) |backend_mod| {
            backend_mod.addCMacro("_FORTIFY_SOURCE", "0");
        }
    } else if (!headless) {
        // Non-macOS: link system SDL2. On macOS, dvui's bundled SDL2 is used
        // (avoids duplicate-class ObjC warnings when both static + dyn SDL2 load).
        exe.root_module.linkSystemLibrary("SDL2", .{});
    }

    if (headless) {
        // ── Phase S1: the server build links no GUI stack at all ──
        // dvui is swapped for a stub (src/core/dvui_headless.zig). This works
        // only because Zig analyzes reachable decls: `main == headlessEntry`
        // never references appFrame, so ui/* and every render* in services/*
        // are not compiled. See docs/headless-server-spec.md.
        const stub = b.createModule(.{
            .root_source_file = b.path("src/core/dvui_headless.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        // The stub's one real dependency: poster.zig decodes cover art through
        // dvui.c.stbi_*, and /poster serves it over HTTP. Compile dvui's OWN
        // vendored stb_image so the decoder is byte-for-byte the desktop one.
        stub.addImport("opal-native-c", native_bindings.mod);
        stub.addIncludePath(dvui_dep.path("vendor/stb"));
        stub.addCSourceFile(.{
            .file = dvui_dep.path("vendor/stb/stb_image_impl.c"),
            .flags = &[_][]const u8{"-O2"},
        });
        exe.root_module.addImport("dvui", stub);
    } else {
        // Add dvui_sdl2 which is a fully bundled standalone backend.
        exe.root_module.addImport("dvui", dvui_dep.module("dvui_sdl2"));
    }

    // Expose -Dheadless to the app code via @import("build_options").
    exe.root_module.addImport("build_options", build_options_module);

    // Fetch and bind TVG Icons library
    const icons_dep = b.dependency("icons", .{
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("icons", icons_dep.module("icons"));

    const tv_detail_tests = addBoundTest(b, .{
        .root_module = exe.root_module,
        .filters = &.{"TV detail"},
    });
    const run_tv_detail_tests = b.addRunArtifact(tv_detail_tests);
    if (is_windows) {
        run_tv_detail_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{
            msys_path_prefix,
            b.graph.environ_map.get("PATH") orelse "",
        }));
    }
    b.step("test-tv-detail", "Test production TV metadata and restore helpers").dependOn(&run_tv_detail_tests.step);

    const anime_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{ "Anime playback", "Anime provider" } });
    const run_anime_tests = b.addRunArtifact(anime_tests);
    if (is_windows) run_anime_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-anime", "Test anime episode publication and playback lifecycle").dependOn(&run_anime_tests.step);

    const browse_tests = addBoundTest(b, .{
        .root_module = exe.root_module,
        .filters = &.{ "Browse regression", "Radio action", "Comic catalog action", "Music action" },
    });
    const run_browse_tests = b.addRunArtifact(browse_tests);
    if (is_windows) run_browse_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{
        msys_path_prefix, b.graph.environ_map.get("PATH") orelse "",
    }));
    // Production links the private torrent wrapper beside the installed app.
    // Native test executables instead run from .zig-cache, so their $ORIGIN
    // cannot find the wrapper unless the test runner names the build root.
    if (native_test_lib_path) |test_lib_path| {
        for ([_]*std.Build.Step.Run{ run_tv_detail_tests, run_anime_tests, run_browse_tests }) |run_step| {
            run_step.setEnvironmentVariable("LD_LIBRARY_PATH", test_lib_path);
        }
    }
    b.step("test-browse", "Test production catalog parsing and asynchronous publication").dependOn(&run_browse_tests.step);
    const gallery_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native Search gallery offline SDL pixel capture"} });
    const run_gallery_tests = b.addRunArtifact(gallery_tests);
    if (is_windows) run_gallery_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-search-gallery", "Render the native search gallery in an isolated hidden SDL window").dependOn(&run_gallery_tests.step);
    const performance_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native Search performance"} });
    const run_performance_tests = b.addRunArtifact(performance_tests);
    if (is_windows) run_performance_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-search-performance", "Measure warmed native gallery scroll frames with owned maximum results").dependOn(&run_performance_tests.step);
    const image_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native WebP shared decoder and GPU upload"} });
    const run_image_tests = b.addRunArtifact(image_tests);
    if (is_windows) run_image_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-images", "Verify shared WebP decoding and native GPU pixels").dependOn(&run_image_tests.step);
    const media_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native media offline SDL fixture"} });
    const run_media_tests = b.addRunArtifact(media_tests);
    if (is_windows) run_media_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-media", "Render native playback controls in an isolated hidden SDL window").dependOn(&run_media_tests.step);
    const shell_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native shell offline route pixel capture"} });
    const run_shell_tests = b.addRunArtifact(shell_tests);
    if (is_windows) run_shell_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-shell", "Capture native shell routes with isolated offline fixtures").dependOn(&run_shell_tests.step);
    const update_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native updater"} });
    const run_update_tests = b.addRunArtifact(update_tests);
    if (is_windows) run_update_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-updater", "Verify update prompt layout and interactions").dependOn(&run_update_tests.step);
    const audio_output_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native shell offline audio connection"} });
    const run_audio_output_tests = b.addRunArtifact(audio_output_tests);
    if (is_windows) run_audio_output_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-audio-output", "Capture the audio connection prompt").dependOn(&run_audio_output_tests.step);
    const modal_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native global modals offline SDL pixel capture"} });
    const run_modal_tests = b.addRunArtifact(modal_tests);
    if (is_windows) run_modal_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-modals", "Capture native onboarding and dialogs in an isolated hidden SDL window").dependOn(&run_modal_tests.step);
    const activity_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native activity offline SDL pixel capture"} });
    activity_tests.use_llvm = true;
    const run_activity_tests = b.addRunArtifact(activity_tests);
    if (is_windows) run_activity_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-activity", "Capture native queue and transfers with isolated offline fixtures").dependOn(&run_activity_tests.step);
    const agent_tasks_ui_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native agent tasks offline"} });
    agent_tasks_ui_tests.use_llvm = true;
    const run_agent_tasks_ui_tests = b.addRunArtifact(agent_tasks_ui_tests);
    b.step("test-native-agent-tasks", "Capture the Agents page Tasks panel with isolated offline fixtures").dependOn(&run_agent_tasks_ui_tests.step);
    const operator_ui_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native operator activity offline"} });
    operator_ui_tests.use_llvm = true;
    const run_operator_ui_tests = b.addRunArtifact(operator_ui_tests);
    b.step("test-native-operator", "Capture the Agents page Activity tab with isolated offline fixtures").dependOn(&run_operator_ui_tests.step);
    const overview_ui_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native agents overview offline"} });
    overview_ui_tests.use_llvm = true;
    const run_overview_ui_tests = b.addRunArtifact(overview_ui_tests);
    b.step("test-native-overview", "Capture the Agents page Overview with isolated offline fixtures").dependOn(&run_overview_ui_tests.step);
    const popover_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{ "Native browser protections module", "Native browser protections load actual extensions" } });
    b.step("test-native-browser-popover", "Verify native extension popup sizing and lifecycle").dependOn(&b.addRunArtifact(popover_tests).step);
    const privacy_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native browser protections"} });
    const run_privacy_tests = b.addRunArtifact(privacy_tests);
    if (b.graph.environ_map.get("OPAL_UBOL_TEST_PACKAGE")) |package| run_privacy_tests.setEnvironmentVariable("OPAL_UBOL_TEST_PACKAGE", package);
    b.step("test-native-browser-privacy", "Verify actual WebKit extensions and browser protections").dependOn(&run_privacy_tests.step);
    const native_browser_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native embedded browser"} });
    const run_native_browser_tests = b.addRunArtifact(native_browser_tests);
    b.step("test-native-browser", "Verify embedded WebKit and desktop wallpaper on macOS").dependOn(&run_native_browser_tests.step);
    const browser_perf_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{ "Native embedded browser and macOS desktop wallpaper", "Native embedded browser performance" } });
    const run_browser_perf_tests = b.addRunArtifact(browser_perf_tests);
    b.step("test-native-browser-performance", "Exercise browser performance without screenshots").dependOn(&run_browser_perf_tests.step);
    const browser_keyboard_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{ "Native embedded browser and macOS desktop wallpaper", "Native embedded browser keyboard" } });
    const run_browser_keyboard_tests = b.addRunArtifact(browser_keyboard_tests);
    b.step("test-native-browser-keyboard", "Verify native browser typing and focus routing").dependOn(&run_browser_keyboard_tests.step);
    const comic_toolbar_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{ "Browse regression modules", "Native Browse comic reader toolbar" } });
    const run_comic_toolbar_tests = b.addRunArtifact(comic_toolbar_tests);
    b.step("test-native-comic-toolbar", "Verify compact comic toolbar layout and navigation").dependOn(&run_comic_toolbar_tests.step);
    const browser_hub_ui_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native browser hub"} });
    browser_hub_ui_tests.use_llvm = true;
    const run_browser_hub_ui_tests = b.addRunArtifact(browser_hub_ui_tests);
    b.step("test-native-browser-hub", "Capture the Browse > Web browser hub with isolated offline fixtures").dependOn(&run_browser_hub_ui_tests.step);
    const episode_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native TV episodes"} });
    const run_episode_tests = b.addRunArtifact(episode_tests);
    if (is_windows) run_episode_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-episodes", "Verify native episode cards and responsive playback controls").dependOn(&run_episode_tests.step);
    // Opt-in live model/SQLite integration. The Python launcher supplies an
    // isolated HOME, loopback model endpoint and synthetic episode transcripts.
    const horizon_device_tests = addBoundTest(b, .{
        .name = "horizon-device-tests",
        .root_module = exe.root_module,
        .filters = &.{"Horizon device validation"},
    });
    const install_horizon_device_tests = b.addInstallArtifact(horizon_device_tests, .{ .dest_dir = .{ .override = .bin } });
    b.step("build-horizon-device-tests", "Build opt-in real model and library integration fixture").dependOn(&install_horizon_device_tests.step);
    const toast_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native toast"} });
    const run_toast_tests = b.addRunArtifact(toast_tests);
    if (is_windows) run_toast_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-toast", "Verify toasts overlay expanded content without diagnostic borders").dependOn(&run_toast_tests.step);
    const native_suite = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{
        "Native updater", "Native toast", "Native Search", "Native WebP", "Native media offline", "Native shell offline", "Native global modals", "Native activity offline", "Native agent tasks offline", "Native operator activity offline", "Native agents overview offline", "Native browser hub", "Native embedded browser", "Native browser protections", "Native Browse", "Browse fanout", "Native torrent handoff", "Native TV episodes",
    } });
    const run_native_suite = b.addRunArtifact(native_suite);
    // The OpenGL readback fixture exercises the opt-in GPU renderer on Linux.
    if (target.result.os.tag == .linux) run_native_suite.setEnvironmentVariable("OPAL_VIDEO_RENDER", "gpu");
    if (is_windows) run_native_suite.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-ui", "Verify all native desktop fixtures with one compilation").dependOn(&run_native_suite.step);
    // CI runs this binary directly (no --listen): the runner then prints
    // "N/M test name..." per test, so a hung fixture names itself in the log
    // instead of only tripping the step timeout.
    const install_native_suite = b.addInstallArtifact(native_suite, .{ .dest_dir = .{ .override = .bin }, .dest_sub_path = "opal-native-ui-tests" });
    b.step("build-native-ui", "Build the native fixture suite binary without running it").dependOn(&install_native_suite.step);
    const torrent_handoff_tests = addBoundTest(b, .{ .root_module = exe.root_module, .filters = &.{"Native torrent handoff"} });
    const run_torrent_handoff_tests = b.addRunArtifact(torrent_handoff_tests);
    if (is_windows) run_torrent_handoff_tests.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    b.step("test-native-torrent-handoff", "Verify worker playback metadata does not destroy UI-owned textures").dependOn(&run_torrent_handoff_tests.step);
    const native_http_tests = addBoundTest(b, .{ .filters = &.{"Native HTTP"}, .root_module = b.createModule(.{
        .root_source_file = b.path("src/core/http_connection_native_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    if (target.result.os.tag == .macos) {
        native_http_tests.root_module.linkFramework("CoreFoundation", .{});
        native_http_tests.root_module.linkFramework("CFNetwork", .{});
    } else if (is_windows) native_http_tests.root_module.linkSystemLibrary("ws2_32", .{});
    const run_native_http_tests = b.addRunArtifact(native_http_tests);
    b.step("test-native-http", "Verify native TLS, DNS, body deadlines and cancellation").dependOn(&run_native_http_tests.step);
    const download_native_tests = addBoundTest(b, .{ .filters = &.{"Native download"}, .root_module = b.createModule(.{
        .root_source_file = b.path("src/download_engine_native_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    if (target.result.os.tag == .macos) {
        download_native_tests.root_module.linkFramework("CoreFoundation", .{});
        download_native_tests.root_module.linkFramework("CFNetwork", .{});
    } else if (is_windows) download_native_tests.root_module.linkSystemLibrary("ws2_32", .{});
    const run_download_native_tests = b.addRunArtifact(download_native_tests);
    b.step("test-native-downloads", "Verify streaming download cancellation and ownership on loopback").dependOn(&run_download_native_tests.step);
    const browse_fanout_tests = addBoundTest(b, .{ .filters = &.{"Browse fanout"}, .root_module = b.createModule(.{
        .root_source_file = b.path("src/browse_fanout_native_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    const run_browse_fanout_tests = b.addRunArtifact(browse_fanout_tests);
    b.step("test-browse-fanout", "Verify bounded parallel Browse provider work and stale publication").dependOn(&run_browse_fanout_tests.step);
    // Fixture rendering may synchronously inspect plugin/profile directories.
    // Isolate the child process even when callers run these targets directly.
    const native_profile_root = b.fmt(".zig-cache/native-fixture-profiles", .{});
    const native_capture_runs = [_]struct { run: *std.Build.Step.Run, name: []const u8 }{
        .{ .run = run_episode_tests, .name = "episodes" },
        .{ .run = run_gallery_tests, .name = "gallery" },
        .{ .run = run_performance_tests, .name = "performance" },
        .{ .run = run_browser_perf_tests, .name = "browser-performance" },
        .{ .run = run_native_browser_tests, .name = "browser" },
        .{ .run = run_browser_keyboard_tests, .name = "browser-keyboard" },
        .{ .run = run_comic_toolbar_tests, .name = "comic-toolbar" },
        .{ .run = run_media_tests, .name = "media" },
        .{ .run = run_shell_tests, .name = "shell" },
        .{ .run = run_update_tests, .name = "updater" },
        .{ .run = run_audio_output_tests, .name = "audio-output" },
        .{ .run = run_modal_tests, .name = "modals" },
        .{ .run = run_activity_tests, .name = "activity" },
        .{ .run = run_agent_tasks_ui_tests, .name = "agent-tasks" },
        .{ .run = run_operator_ui_tests, .name = "operator" },
        .{ .run = run_overview_ui_tests, .name = "overview" },
        .{ .run = run_browser_hub_ui_tests, .name = "browser-hub" },
        .{ .run = run_image_tests, .name = "images" },
        .{ .run = run_native_suite, .name = "suite" },
        .{ .run = run_torrent_handoff_tests, .name = "torrent-handoff" },
    };
    for (native_capture_runs) |fixture| {
        if (native_test_lib_path) |path| fixture.run.setEnvironmentVariable("LD_LIBRARY_PATH", path);
        const profile = std.fs.path.resolve(b.allocator, &.{ b.root.root_dir.path orelse ".", native_profile_root, fixture.name }) catch @panic("native fixture profile path");
        fixture.run.setEnvironmentVariable("HOME", profile);
        // Hidden fixture windows must not activate the test process on macOS:
        // each capture otherwise steals focus and yanks the user out of
        // fullscreen Spaces. SDL reads this hint from the environment.
        fixture.run.setEnvironmentVariable("SDL_MAC_BACKGROUND_APP", "1");
        fixture.run.setEnvironmentVariable("USERPROFILE", profile);
        fixture.run.setEnvironmentVariable("XDG_CONFIG_HOME", b.fmt("{s}/config", .{profile}));
        fixture.run.setEnvironmentVariable("XDG_CACHE_HOME", b.fmt("{s}/cache", .{profile}));
        fixture.run.setEnvironmentVariable("XDG_DATA_HOME", b.fmt("{s}/data", .{profile}));
        fixture.run.setEnvironmentVariable("APPDATA", b.fmt("{s}/config", .{profile}));
        fixture.run.setEnvironmentVariable("LOCALAPPDATA", b.fmt("{s}/cache", .{profile}));
    }

    // DPI-bypass sidecar (debpalash/zig-bypassdpi): a cross-platform userspace
    // proxy that fragments the TLS ClientHello so ISP DPI can't read the SNI.
    // Built as its own exe here and installed alongside `opal`; the app spawns it
    // as a managed subprocess when the Settings toggle is on (see
    // services/dpi_bypass.zig), and build-app.sh bundles it into Resources.
    // Built for every target now — the sidecar compiles on Windows since
    // zig-bypassdpi switched argv parsing to iterateAllocator (the old
    // std.process.Args.iterate() was a hard @compileError on Windows).
    const bypassdpi_dep = b.dependency("bypassdpi", .{
        .target = target,
        .optimize = optimize,
    });
    b.installArtifact(bypassdpi_dep.artifact("zig-bypassdpi"));

    // Link MPV and SQLite.
    // Windows: zig's -l search for windows-gnu only tries `{name}.dll`,
    // `{name}.lib` and `lib{name}.a` — it never finds MinGW `lib{name}.dll.a`
    // import libs, so pass those explicitly as linker objects.
    if (is_windows) {
        exe.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/libmpv.dll.a", .{mingw_prefix}) });
        exe.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/libsqlite3.dll.a", .{mingw_prefix}) });
    } else {
        exe.root_module.linkSystemLibrary("mpv", .{});
        exe.root_module.linkSystemLibrary("sqlite3", .{});
    }

    // Portable in-process WebP; use static decoder so bundles need no new dylib.
    addAgentAssets(b, exe.root_module);
    if (!headless) addGhosttyVt(b, exe.root_module, target);
    exe.root_module.addCSourceFile(.{ .file = b.path("src/core/webp_decode.c"), .flags = &.{"-O2"} });
    // Distros often ship no libwebp.a. An explicit -Dwebp-prefix or
    // $OPAL_WEBP_PREFIX wins. Otherwise auto-detect the first prefix that
    // really holds lib/libwebp.a: ~/.local/opal-webp, then Homebrew
    // ($HOMEBREW_PREFIX, /opt/homebrew, /usr/local). Never add a missing
    // prefix: addSearchPrefix on an absent dir fails the build with
    // "unable to open prefix directory".
    if (b.option([]const u8, "webp-prefix", "Prefix holding lib/libwebp.a and include/webp")) |p| {
        b.addSearchPrefix(p);
    } else if (b.graph.environ_map.get("OPAL_WEBP_PREFIX")) |p| {
        b.addSearchPrefix(p);
    } else {
        const local_webp: ?[]const u8 = if (b.graph.environ_map.get("HOME")) |home|
            b.fmt("{s}/.local/opal-webp", .{home})
        else
            null;
        const webp_candidates = [_]?[]const u8{ local_webp, brew_prefix, "/opt/homebrew", "/usr/local" };
        for (webp_candidates) |maybe_prefix| {
            const prefix = maybe_prefix orelse continue;
            const lib_a = b.fmt("{s}/lib/libwebp.a", .{prefix});
            std.Io.Dir.cwd().access(b.graph.io, lib_a, .{}) catch continue;
            b.addSearchPrefix(prefix);
            break;
        }
    }
    const shared_webp = b.option(bool, "system-webp", "Link the distro's shared libwebp") orelse false;
    exe.root_module.linkSystemLibrary("webp", if (shared_webp) .{} else .{ .preferred_link_mode = .static, .search_strategy = .no_fallback });

    // SQLite Vector DB. -DSQLITE_CORE makes sqlite-vec call the linked
    // sqlite3 directly instead of going through the extension API pointer —
    // required because db.zig registers it per-connection via a direct
    // sqlite3_vec_init() call (Apple's libsqlite3 does not support
    // process-global sqlite3_auto_extension, which used to fail silently
    // and left every vec0 CREATE TABLE a no-op on macOS).
    exe.root_module.addCSourceFile(.{
        .file = b.path("src/core/sqlite/sqlite-vec.c"),
        .flags = &[_][]const u8{ "-O3", "-fomit-frame-pointer", "-DSQLITE_CORE" },
    });

    // Libtorrent & C++ Linkage (Dynamic Shared Object isolating GCC C++ ABIs)
    // Checking modification times avoids recompiling the heavy C++ wrapper on every `zig build` iteration.
    // Windows note: zig's windows-gnu -l search tries `torrent_wrapper.dll`
    // first and MinGW-flavored lld links directly against a DLL, so name the
    // artifact `torrent_wrapper.dll` (no `lib` prefix). MSYS2 has sh + g++.
    // pkg-config supplies the TLS-backend defines the wrapper needs: since
    // libtorrent-rasterbar 2.0.13, config.hpp enables TORRENT_USE_RTC (WebRTC)
    // and hard-errors unless TORRENT_USE_OPENSSL/GNUTLS is also defined to match
    // how libtorrent was built. pkg-config --cflags emits the right -D flags
    // (and --libs the matching -lssl/-lcrypto); we keep -I{prefix}/include for
    // boost. Use the library fallback only if pkg-config fails, avoiding duplicate linkage.
    const compile_cmd = if (target.result.os.tag == .macos)
        b.fmt("if [ ! -f libtorrent_wrapper.so ] || [ build.zig -nt libtorrent_wrapper.so ] || [ src/torrent_wrapper.cpp -nt libtorrent_wrapper.so ] || [ src/torrent_memory.hpp -nt libtorrent_wrapper.so ]; then echo 'Compiling C++ torrent wrapper...'; g++ -std=c++17 -O3 -shared -fPIC -Wl,-headerpad_max_install_names -I{s}/include $(pkg-config --cflags libtorrent-rasterbar 2>/dev/null) -L{s}/lib src/torrent_wrapper.cpp -o libtorrent_wrapper.so $(pkg-config --libs libtorrent-rasterbar 2>/dev/null || echo -ltorrent-rasterbar); fi", .{ brew_prefix, brew_prefix })
    else if (is_windows)
        // pkg-config --cflags is REQUIRED here, same as the POSIX branches:
        // MSYS2's libtorrent-rasterbar (≥2.0.13) enables TORRENT_USE_RTC in
        // config.hpp, which hard-#errors unless the matching TLS backend define
        // (TORRENT_USE_OPENSSL/GNUTLS) is also passed. pkg-config emits it (plus
        // -lssl/-lcrypto/-lbcrypt/-lmswsock in --libs); the trailing
        // -ltorrent-rasterbar -lws2_32 -liphlpapi -lcrypt32 stay as a fallback
        // for an empty pkg-config.
        b.fmt("if [ ! -f torrent_wrapper.dll ] || [ src/torrent_wrapper.cpp -nt torrent_wrapper.dll ] || [ src/torrent_memory.hpp -nt torrent_wrapper.dll ]; then echo 'Compiling C++ torrent wrapper...'; g++ -std=c++17 -O3 -shared -I{s}/include $(pkg-config --cflags libtorrent-rasterbar 2>/dev/null) -L{s}/lib src/torrent_wrapper.cpp -o torrent_wrapper.dll $(pkg-config --libs libtorrent-rasterbar 2>/dev/null || echo -ltorrent-rasterbar) -lws2_32 -liphlpapi -lcrypt32; fi", .{ mingw_prefix, mingw_prefix })
    else
        // -Wl,-soname is REQUIRED: without it the .so has no SONAME, so the
        // linker records the ABSOLUTE build path (/src/libtorrent_wrapper.so)
        // as the exe's DT_NEEDED — which breaks the moment the binary runs
        // anywhere but the build dir (the Docker runtime stage failed exactly
        // this way). With a SONAME the NEEDED is just the name, resolved via
        // rpath / ldconfig (/usr/local/lib) wherever it's installed. The
        // wrapper's own $ORIGIN runpath also lets a rootless/private bundle put
        // libtorrent beside it; an executable RUNPATH is not transitive through
        // dependent DSOs. -z relro -z now (full RELRO): this g++ call bypasses
        // the distro's hardening LDFLAGS, so namcap flagged the wrapper as
        // lacking full RELRO.
        "if [ ! -f libtorrent_wrapper.so ] || [ src/torrent_wrapper.cpp -nt libtorrent_wrapper.so ] || [ src/torrent_memory.hpp -nt libtorrent_wrapper.so ]; then echo 'Compiling C++ torrent wrapper...'; g++ -std=c++17 -O3 -shared -fPIC -Wl,-soname,libtorrent_wrapper.so -Wl,-z,relro -Wl,-z,now -Wl,-rpath,'$ORIGIN' $(pkg-config --cflags libtorrent-rasterbar 2>/dev/null) src/torrent_wrapper.cpp -o libtorrent_wrapper.so $(pkg-config --libs libtorrent-rasterbar 2>/dev/null || echo -ltorrent-rasterbar); fi";

    // Only invoke the host g++ when it can actually produce a wrapper for the
    // target (native builds). Cross-compiling (e.g. windows from macOS for a
    // semantic-analysis check) would otherwise emit a host-ABI object under the
    // target's expected name and confuse the link.
    var native_wrapper_compile: ?*std.Build.Step = null;
    if (b.graph.host.result.os.tag == target.result.os.tag) {
        // Windows: sh, g++ and pkg-config all live inside MSYS2, which a plain
        // PowerShell/cmd session does NOT have on its PATH — a bare "sh" then
        // aborts the whole build with a bare `FileNotFound`. Locate the shell
        // under the MSYS2 root (MINGW_PREFIX's parent) and hand the step a PATH
        // carrying both MSYS2 bin dirs, so the toolchain resolves inside the
        // script too (g++/pkg-config are in mingw64/bin, sh in usr/bin).
        const shell: []const u8 = if (is_windows)
            b.findProgram(.{ .names = &.{ b.fmt("{s}/usr/bin/sh", .{msys_root}), "sh" } }) orelse
                std.debug.panic("MSYS2 shell not found: no `sh` on PATH and none at {s}/usr/bin. Install MSYS2 (see docs) or set MINGW_PREFIX to your mingw64 prefix.", .{msys_root})
        else
            "sh";
        const compile_wrapper = b.addSystemCommand(&.{ shell, "-c", compile_cmd });
        native_wrapper_compile = &compile_wrapper.step;
        if (is_windows) {
            compile_wrapper.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{
                msys_path_prefix,
                b.graph.environ_map.get("PATH") orelse "",
            }));
        }
        exe.step.dependOn(&compile_wrapper.step);
    }

    // A plain `zig build` should produce a runnable prefix, not just a binary
    // that needs LD_LIBRARY_PATH (or a manual DLL copy) to find our wrapper.
    // Release bundles may still move the DSO into their own platform layout.
    if (native_wrapper_compile) |compile_step| {
        const wrapper_name = if (is_windows) "torrent_wrapper.dll" else "libtorrent_wrapper.so";
        const install_wrapper = b.addInstallBinFile(b.path(wrapper_name), wrapper_name);
        install_wrapper.step.dependOn(compile_step);
        b.getInstallStep().dependOn(&install_wrapper.step);
    }

    if (target.result.os.tag == .linux) {
        // Link the ELF DSO directly. addLibraryPath() makes Zig automatically
        // append that absolute directory to DT_RUNPATH, even when explicit
        // portable $ORIGIN paths are also present. The wrapper has a SONAME, so
        // the resulting DT_NEEDED remains the portable basename.
        exe.root_module.addObjectFile(b.path("libtorrent_wrapper.so"));
    } else {
        exe.root_module.addLibraryPath(b.path("."));
        exe.root_module.linkSystemLibrary("torrent_wrapper", .{});
    }
    // An absolute checkout RUNPATH is useful for an unbundled Debug dev run,
    // but must never leak into distributed Linux binaries: on a developer
    // machine it shadows the installed wrapper, and on every other machine it
    // is a dead/non-reproducible path. macOS's bundle rewrite still needs the
    // build-tree lookup before install_name_tool lays out Frameworks.
    if (!is_windows and (target.result.os.tag == .macos or optimize == .debug)) {
        exe.root_module.addRPath(b.path("."));
    }
    // Packaged-install layouts (deb/rpm/.run/tarball): let the installed
    // binary find libtorrent_wrapper.so relative to itself — next to the
    // binary (tarball) or in ../lib/opal (/usr/bin + /usr/lib/opal).
    if (target.result.os.tag != .macos and !is_windows) {
        exe.root_module.addRPathSpecial("$ORIGIN");
        exe.root_module.addRPathSpecial("$ORIGIN/../lib/opal");
    }
    // For .app bundles: let the binary find libtorrent_wrapper.so in
    // Contents/Frameworks/ when launched via Finder/NSWorkspace (CWD=/).
    if (target.result.os.tag == .macos) {
        exe.root_module.addRPathSpecial("@executable_path");
        exe.root_module.addRPathSpecial("@executable_path/../Frameworks");
        // Reserve enough header space so install_name_tool can rewrite LC_LOAD_DYLIB
        // entries after the bundle is laid out (scripts/build-app.sh).
        exe.headerpad_max_install_names = true;
    }

    // OCR via ONNX Runtime (PP-OCR pipeline) — optional, gated by -Docr.
    // Default off: onnxruntime isn't a standard Arch/Debian package and the
    // manga/video frame OCR features are only used by a subset of users.
    // Build with `-Docr=true` to enable (requires `onnxruntime` installed:
    // Arch: `pacman -S onnxruntime-cpu`, macOS: `brew install onnxruntime`).
    const enable_ocr = b.option(bool, "ocr", "Enable OCR via ONNX Runtime (default: auto-detect)") orelse false;
    if (enable_ocr) {
        exe.root_module.addCSourceFile(.{
            .file = b.path("ort/ocr_ort.c"),
            .flags = &[_][]const u8{ "-O2", "-Wno-unused-result" },
        });
        exe.root_module.addIncludePath(b.path("ort"));
        exe.root_module.addLibraryPath(b.path("ort"));
        if (is_windows) {
            // ONNXRUNTIME_DIR: root of a vendored Microsoft onnxruntime release
            // (github.com/microsoft/onnxruntime, onnxruntime-win-x64-<ver>.zip —
            // include/*.h + lib/onnxruntime.{lib,dll}). MSYS2 has no onnxruntime
            // package for the MINGW64 environment, and the UCRT64 one links a
            // different CRT than zig's x86_64-windows-gnu output — mixing them is
            // what produced the "entry point strtod could not be located" launch
            // failure in v0.1.0 (issue #3). The MS build is MSVC-compiled but
            // exposes a pure C ABI, and its onnxruntime.lib is a plain COFF
            // import lib that zig's lld links fine from the gnu target.
            if (b.graph.environ_map.get("ONNXRUNTIME_DIR")) |ort_dir| {
                exe.root_module.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{ort_dir}) });
                exe.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/onnxruntime.lib", .{ort_dir}) });
            } else {
                // No vendored dir: fall back to a MinGW-built import lib under
                // MINGW_PREFIX for anyone who has one (see the mpv/sqlite3 note
                // above on why .dll.a needs addObjectFile).
                exe.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/libonnxruntime.dll.a", .{mingw_prefix}) });
            }
        } else {
            exe.root_module.linkSystemLibrary("onnxruntime", .{});
            exe.root_module.addRPath(b.path("ort"));
        }
    }
    // Surface OCR availability to the app source via `@import("ocr_build_options")`.
    const ocr_build_options = b.addOptions();
    ocr_build_options.addOption(bool, "has_ocr", enable_ocr);
    exe.root_module.addOptions("ocr_build_options", ocr_build_options);

    exe.root_module.addIncludePath(b.path("src"));

    b.installArtifact(exe);

    // opal-mcp: the Model Context Protocol server agents launch over stdio. It
    // is std-only on purpose (no GUI, no libmpv/libtorrent), so it starts
    // instantly and cannot become a second player. See docs/agent-native.md.
    const mcp_exe = addBoundExecutable(b, .{
        .name = "opal-mcp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mcp_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const install_mcp = b.addInstallArtifact(mcp_exe, .{});
    b.getInstallStep().dependOn(&install_mcp.step);
    b.step("opal-mcp", "Build only the opal-mcp bridge (no GUI dependencies)").dependOn(&install_mcp.step);

    // Test tool: drives the native casting client (cast_net.zig) against
    // loopback fake receivers only (tests/features/test_cast_native.py).
    const cast_probe = addBoundExecutable(b, .{
        .name = "opal-cast-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cast_probe_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.step("cast-probe", "Build the loopback-only native casting probe used by the cast integration tests").dependOn(&b.addInstallArtifact(cast_probe, .{}).step);

    // Test tool: feeds a transcript through the assistant's scene-jump path
    // (tests/features/test_scene_jump.py).
    const scene_probe = addBoundExecutable(b, .{
        .name = "opal-scene-jump-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/scene_jump_probe_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.step("scene-jump-probe", "Build the transcript-driven scene-jump probe used by the voice feature test").dependOn(&b.addInstallArtifact(scene_probe, .{}).step);

    // Dev probe for the live-caption chunk pipeline (not installed).
    const babel_live = addBoundExecutable(b, .{
        .name = "babel-live",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/babel_live_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_babel_live = b.addRunArtifact(babel_live);
    run_babel_live.addPassthruArgs();
    b.step("babel-live", "Run the live-caption pipeline on a media file (dev probe)").dependOn(&run_babel_live.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    // opal.exe imports libmpv-2.dll / libsqlite3-0.dll, and torrent_wrapper.dll
    // pulls in libtorrent, boost, openssl and libstdc++ — all MSYS2 DLLs. A GUI
    // (subsystem:windows) exe that can't resolve them dies in a modal loader
    // dialog with nothing on stderr, so give the child the MSYS2 bin dir even
    // when the launching shell has no MSYS2 on PATH.
    if (is_windows) {
        run_cmd.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{
            msys_path_prefix,
            b.graph.environ_map.get("PATH") orelse "",
        }));
    }

    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);
    // ── Fast build: use `zig build -Doptimize=ReleaseSafe` ──
    // Note: a separate exe with different optimize level causes UBSan
    // linker mismatch with dvui's bundled SDL2, so we use the standard
    // -Doptimize flag instead.

    // ── Unit Tests (pure Zig modules only) ──
    const test_step = b.step("test", "Run unit tests");
    const test_key_writer = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/core/sqlite_key_writer.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    test_key_writer.root_module.addImport("opal-native-c", sqlite_bindings.mod);
    if (is_windows) {
        test_key_writer.root_module.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{mingw_prefix}) });
        test_key_writer.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/libsqlite3.dll.a", .{mingw_prefix}) });
    } else {
        test_key_writer.root_module.linkSystemLibrary("sqlite3", .{});
    }
    if (target.result.os.tag == .macos) {
        test_key_writer.root_module.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{brew_prefix}) });
        test_key_writer.root_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{brew_prefix}) });
    }
    test_key_writer.use_llvm = true; // the self-hosted backend hits a linker error here
    const run_key_writer = b.addRunArtifact(test_key_writer);
    if (is_windows) run_key_writer.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    test_step.dependOn(&run_key_writer.step);
    const test_library_projection = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/remote_library_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_library_projection).step);

    const test_catalog_projection = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/remote_catalog_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_catalog_projection).step);

    const test_youtube_projection = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/test_remote_youtube_projection.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_youtube_projection).step);

    // Executable torrent-search seam: nova2 must survive being launched by
    // Zig's std.Io.Threaded child runtime. This is intentionally offline; the
    // Python selftest exercises only the app-mode pool dispatcher.
    const test_nova2_spawn = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/nova2_spawn_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_nova2_spawn.use_llvm = true;
    test_nova2_spawn.root_module.addImport("io_global", b.createModule(.{
        .root_source_file = b.path("src/core/io_global.zig"),
        .target = target,
        .optimize = optimize,
    }));
    test_step.dependOn(&b.addRunArtifact(test_nova2_spawn).step);

    // Cross-boundary modules (anything importing core/io_global.zig) run
    // against a MockIo: fake clock, virtual sleep, temp-dir CWD. The root
    // sits at src/ so services/ -> ../core imports stay inside the module.
    const test_io_seam = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/io_seam_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_io_seam).step);

    const test_scrobble_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/scrobble_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_scrobble_pure).step);

    const test_m3u = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/m3u.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_m3u).step);

    const test_playback_snapshot_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/playback_snapshot_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_playback_snapshot_pure).step);

    const test_agent_launch_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/agent_launch_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    addAgentAssets(b, test_agent_launch_pure.root_module);
    test_agent_launch_pure.use_llvm = true; // the self-hosted backend hits a linker error here
    const run_test_agent_launch = b.addRunArtifact(test_agent_launch_pure);
    test_step.dependOn(&run_test_agent_launch.step);
    // Embedded terminal: libghostty-vt snapshotting and the pty.
    const test_terminal = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/terminal_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const terminal_bindings: Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/core/terminal_bindings.h"),
        .target = target,
        .optimize = optimize,
    });
    terminal_bindings.addIncludePath(b.dependency("ghostty", .{ .target = target, .optimize = .fast, .@"emit-lib-vt" = true, .simd = false }).path("include"));
    test_terminal.root_module.addImport("opal-native-c", terminal_bindings.mod);
    addGhosttyVt(b, test_terminal.root_module, target);
    test_terminal.use_llvm = true;
    const run_test_terminal = b.addRunArtifact(test_terminal);
    test_step.dependOn(&run_test_terminal.step);
    b.step("test-terminal", "Test the embedded terminal (libghostty-vt and pty)").dependOn(&run_test_terminal.step);

    const test_operator_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/operator_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_operator_pure.use_llvm = true; // the self-hosted backend hits a linker error here
    const run_test_operator = b.addRunArtifact(test_operator_pure);
    test_step.dependOn(&run_test_operator.step);
    const test_operator_endpoint_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/operator_endpoint_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_operator_endpoint_pure.use_llvm = true;
    const run_test_operator_endpoint_pure = b.addRunArtifact(test_operator_endpoint_pure);
    test_step.dependOn(&run_test_operator_endpoint_pure.step);
    const test_operator_names = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/operator_names_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_operator_names.use_llvm = true;
    const run_test_operator_names = b.addRunArtifact(test_operator_names);
    test_step.dependOn(&run_test_operator_names.step);
    const test_operator_view = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/operator_view_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_operator_view.use_llvm = true;
    const run_test_operator_view = b.addRunArtifact(test_operator_view);
    test_step.dependOn(&run_test_operator_view.step);
    const test_operator_search_help = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/operator_search_help_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_operator_search_help.use_llvm = true;
    const run_test_operator_search_help = b.addRunArtifact(test_operator_search_help);
    test_step.dependOn(&run_test_operator_search_help.step);
    const test_operator_picks = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/operator_picks_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_operator_picks.use_llvm = true;
    const run_test_operator_picks = b.addRunArtifact(test_operator_picks);
    test_step.dependOn(&run_test_operator_picks.step);
    const test_operator_step = b.step("test-operator", "Test the background operator (jobs, validation, gating, names, Activity wording)");
    test_operator_step.dependOn(&run_test_operator.step);
    test_operator_step.dependOn(&run_test_operator_endpoint_pure.step);
    test_operator_step.dependOn(&run_test_operator_names.step);
    test_operator_step.dependOn(&run_test_operator_view.step);
    test_operator_step.dependOn(&run_test_operator_search_help.step);
    test_operator_step.dependOn(&run_test_operator_picks.step);

    const test_overview_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/agents_overview_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_overview_pure.use_llvm = true;
    const run_test_overview = b.addRunArtifact(test_overview_pure);
    test_step.dependOn(&run_test_overview.step);
    b.step("test-overview", "Test the Agents Overview wording and activity-feed merge").dependOn(&run_test_overview.step);
    const test_ask_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/ask_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_ask_pure.use_llvm = true;
    const run_test_ask = b.addRunArtifact(test_ask_pure);
    test_step.dependOn(&run_test_ask.step);
    b.step("test-ask", "Test Ask Opal (policy, argv, prompt, answer and action validation)").dependOn(&run_test_ask.step);

    const test_agent_tasks_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/agent_tasks_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_agent_tasks_pure.use_llvm = true; // the self-hosted backend hits a linker error here
    const run_test_agent_tasks = b.addRunArtifact(test_agent_tasks_pure);
    test_step.dependOn(&run_test_agent_tasks.step);
    const test_agent_tasks_view = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/agent_tasks_view_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_agent_tasks_view.use_llvm = true;
    const run_test_agent_tasks_view = b.addRunArtifact(test_agent_tasks_view);
    test_step.dependOn(&run_test_agent_tasks_view.step);
    const test_agent_step = b.step("test-agent", "Test agent launching, setup text and scheduled tasks");
    test_agent_step.dependOn(&run_test_agent_launch.step);
    test_agent_step.dependOn(&run_test_agent_tasks.step);
    test_agent_step.dependOn(&run_test_agent_tasks_view.step);
    const test_agent_setup_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/agent_setup_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_agent_setup_pure).step);

    const test_wanted_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/wanted_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_wanted_pure.use_llvm = true; // the self-hosted backend hits a linker error here
    const run_test_wanted = b.addRunArtifact(test_wanted_pure);
    test_step.dependOn(&run_test_wanted.step);
    b.step("test-wanted", "Test the wanted list's matching, scoring and retry policy").dependOn(&run_test_wanted.step);

    const test_ops_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/ops_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_ops_pure = b.addRunArtifact(test_ops_pure);
    test_step.dependOn(&run_test_ops_pure.step);
    const test_openapi_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/openapi_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_openapi_pure.root_module.addAnonymousImport("openapi_json", .{ .root_source_file = b.path("docs/openapi.json") });
    test_openapi_pure.use_llvm = true; // the self-hosted backend hits a linker error here
    const run_test_openapi_pure = b.addRunArtifact(test_openapi_pure);
    test_step.dependOn(&run_test_openapi_pure.step);
    const test_ops_step = b.step("test-ops", "Test the agent operation registry, MCP server core and OpenAPI spec");
    test_ops_step.dependOn(&run_test_ops_pure.step);
    test_ops_step.dependOn(&run_test_openapi_pure.step);

    const test_auto_subs_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/auto_subs_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_auto_subs_pure).step);

    // Babel (v10 7.5): live captions, subtitle translation, episode recaps.
    for ([_][]const u8{
        "src/services/live_captions_pure.zig",
        "src/services/translate_pure.zig",
        "src/services/recap_pure.zig",
        "src/services/next_episode_pure.zig",
        "src/services/addon_repo_pure.zig",
        "src/services/addon_index_pure.zig",
        "src/core/i18n_pure.zig",
        "src/services/moments_pure.zig",
        "src/services/llm_oneshot_pure.zig",
    }) |babel_pure| {
        const test_babel_pure = addBoundTest(b, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(babel_pure),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(test_babel_pure).step);
    }

    const test_position_save_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/position_save_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_position_save_pure).step);

    const test_paths = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/paths.zig"),
            .target = target,
            .optimize = optimize,
            // paths.zig uses std.c (getenv); Linux requires explicit libc.
            .link_libc = true,
        }),
    });
    test_paths.use_llvm = true;
    test_step.dependOn(&b.addRunArtifact(test_paths).step);

    const test_text = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/text.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_text).step);

    // Untrusted artwork must be dimension/byte bounded before stb allocates
    // decompressed RGBA memory.
    const test_image_limits_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/image_limits_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_image_limits_pure).step);

    const test_image_downscale_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/image_downscale_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_image_downscale_pure).step);

    const test_voice = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/voice_filter.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_voice).step);

    const test_voice_setup_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/voice_setup_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_voice_setup_pure).step);

    const test_plugins_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/plugins_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_plugins_pure).step);

    // Plugin `require` allow-list, one-time permission grant, Lua prelude.
    const test_plugin_permissions_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/plugin_permissions_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_plugin_permissions_pure).step);

    // Shared scraper limiter: per-host keys, refill math, full-registry recycling.
    const test_rate_limit_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/rate_limit_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_rate_limit_pure).step);

    // Untrusted plugin process lifecycle: process-tree containment, output
    // cap, deadline, exit status, and watchdog failure cleanup.
    const test_bounded_process = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/bounded_process.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_bounded_process.use_llvm = true;
    test_step.dependOn(&b.addRunArtifact(test_bounded_process).step);

    // Native/unsafe plugin approval hashes the deterministic complete tree and
    // rejects symlinks or other special files.
    const test_plugins_trust = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/plugins_trust.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_plugins_trust).step);

    const test_sync_outbox = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/sync_outbox_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_sync_outbox).step);

    // Headless account auth: bcrypt hash/verify + credential validation.
    const test_auth_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/auth_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_auth_pure).step);

    // Web UI toggle: loopback URL construction + header tooltip states.
    const test_remote_url_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/remote_url_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_remote_url_pure).step);

    // Web UI access page: bind mode, port validation, token masking, password
    // change rules.
    const test_access_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/access_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // The browser-principal test walks every route in the committed OpenAPI spec.
    test_access_pure.root_module.addAnonymousImport("openapi_json", .{ .root_source_file = b.path("docs/openapi.json") });
    const run_test_access = b.addRunArtifact(test_access_pure);
    test_step.dependOn(&run_test_access.step);

    // Direct browser link: pairing code state machine, token rules, candidate
    // validation and body sizing, plus the paired-browser route allowlist.
    const test_browser_link_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/browser_link_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_browser_link = b.addRunArtifact(test_browser_link_pure);
    test_step.dependOn(&run_test_browser_link.step);
    const test_remote_body_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/remote_body_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_remote_body = b.addRunArtifact(test_remote_body_pure);
    test_step.dependOn(&run_test_remote_body.step);
    const test_browser_page_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/browser_page_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_browser_page = b.addRunArtifact(test_browser_page_pure);
    test_step.dependOn(&run_test_browser_page.step);
    const test_browser_fetch_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/browser_fetch_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_browser_fetch = b.addRunArtifact(test_browser_fetch_pure);
    test_step.dependOn(&run_test_browser_fetch.step);
    const test_fetch_target_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/fetch_target_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_fetch_target = b.addRunArtifact(test_fetch_target_pure);
    test_step.dependOn(&run_test_fetch_target.step);
    const test_browser_tabs_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/browser_tabs_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_browser_tabs = b.addRunArtifact(test_browser_tabs_pure);
    test_step.dependOn(&run_test_browser_tabs.step);
    const test_browser_hub_view = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/browser_hub_view_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_browser_hub_view = b.addRunArtifact(test_browser_hub_view);
    test_step.dependOn(&run_test_browser_hub_view.step);
    const test_browser_step = b.step("test-browser", "Test the browser link (pairing, tokens, candidates, route allowlist)");
    test_browser_step.dependOn(&run_test_browser_link.step);
    test_browser_step.dependOn(&run_test_browser_page.step);
    test_browser_step.dependOn(&run_test_browser_fetch.step);
    test_browser_step.dependOn(&run_test_browser_tabs.step);
    test_browser_step.dependOn(&run_test_browser_hub_view.step);
    test_browser_step.dependOn(&run_test_remote_body.step);
    test_browser_step.dependOn(&run_test_access.step);

    // Web settings API: key registry + value validation.
    const test_settings_api_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/settings_api_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_settings_api_pure).step);

    // Rich web player interface: action allowlist and bounded values. Keeping
    // this pure means the security contract is tested without linking mpv.
    const test_player_api_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/player_api_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_player_api_pure).step);

    // Browser playability rules for the web UI's "Play here" destination.
    const test_playback_target_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/playback_target_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_playback_target_pure).step);

    // One canonical media/action identity shared by native and the remote API.
    const test_media_identity_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/media_identity_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_media_identity_pure).step);

    // Failed-login throttling for the web auth routes.
    const test_login_rate_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/login_rate_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_login_rate_pure).step);

    // Fixed-memory per-client/global request budgets. The table deliberately
    // fails closed under identity spray and excludes normal media polling.
    const test_remote_limits_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/remote_limits_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_remote_limits_pure).step);

    // Conditional-GET header parsing for the static asset cache, isolated from
    // the socket and filesystem implementation in remote_static.zig.
    const test_remote_static_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/remote_static_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_remote_static_pure).step);

    // First-admin bootstrap: IP/localhost Host allowlist and same-authority
    // Origin policy, isolated from the socket/database implementation.
    const test_setup_policy_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/setup_policy_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_setup_policy_pure).step);

    // Logs view: level-tag normalization + consecutive-duplicate collapsing.
    const test_logs_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/logs_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_logs_pure).step);

    // Log ingestion is the single seam for mpv/curl/plugin diagnostics. Keep
    // signed URLs, userinfo, bearer headers and tracker passkeys out of both
    // the in-app ring and the authenticated /api/logs response.
    const test_log_redact_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/log_redact_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_log_redact_pure).step);

    // Sensitive scratch data: random private workspaces, exclusive owner-only
    // files, traversal rejection, and recursive cleanup.
    const test_secure_temp = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/secure_temp.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_secure_temp.use_llvm = true;
    test_step.dependOn(&b.addRunArtifact(test_secure_temp).step);

    const test_deps = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/deps_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_deps).step);

    const test_env = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/env.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_env).step);

    const test_workers = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/workers.zig"),
            .target = target,
            .optimize = optimize,
            // workers.zig pulls std.c; Linux requires explicit libc.
            .link_libc = true,
        }),
    });
    test_workers.use_llvm = true;
    test_step.dependOn(&b.addRunArtifact(test_workers).step);

    const test_chrome = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/chrome_autohide.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_chrome).step);

    const test_resume = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/resume_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_resume).step);

    // Control-bar drop-ups: anchored-above / right-aligned / clamp-to-window
    // placement math + the click-outside hit test (ui/pickers.zig routes every
    // popover through it).
    const test_dropup_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/dropup_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_dropup_pure).step);

    // Input gestures: the double-tap window shared by F F (ui/input.zig) and
    // double-click-to-fullscreen (ui/grid.zig).
    const test_input_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/input_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_input_pure).step);

    // Player control bar: clock formatting, scrub geometry (pointer→fraction,
    // fraction→gravity), torrent buffered-ahead analysis, seek throttle, volume
    // ramp, transport state, responsive collapse.
    //
    // ON THE SHIPPED PATH (footer.zig calls these, so the tests cover real
    // behaviour): formatTime, formatTrailing, percentToFrac, fractionAt,
    // pieceMapFraction, shouldSeek, shouldPrioritize, volumeFraction,
    // volumePercent.
    //
    // Control-bar decisions: clock formatting and label widths, scrub-band
    // paint geometry, hover-chip placement, buffered-ahead range, the seek
    // throttle, the volume ramp, the transport state machine, and the
    // width-based collapse order. All of it is wired into footer.zig — a test
    // there asserts no export goes unreachable.
    const test_search_reading_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/search_reading_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_search_reading_pure).step);
    const test_search_content_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/search_content_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_search_content_pure).step);
    const test_search_preview_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/search_preview_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_search_preview_pure).step);
    const test_search_gallery_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ui/search_gallery_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_search_gallery_pure).step);
    const test_artwork_tint_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/core/artwork_tint_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_artwork_tint_pure).step);
    const test_podcast_episode_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ui/podcast_episode_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_podcast_episode_pure).step);
    const test_anime_episode_card_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/anime_episode_card_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_anime_episode_card_pure).step);
    const test_catalog_card_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/catalog_card_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_catalog_card_pure).step);
    const test_release_status_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/release_status_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_release_status_pure).step);
    const test_power_policy_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/core/power_policy_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_power_policy_pure).step);
    const test_phone_nav_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ui/phone_nav_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_phone_nav_pure).step);
    const test_settings_phone_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ui/settings_phone_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_settings_phone_pure).step);

    const test_search_view_pure = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/search_view_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_search_view_pure).step);
    const test_search_scope = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/search_scope_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_search_scope = b.addRunArtifact(test_search_scope);
    test_step.dependOn(&run_search_scope.step);
    b.step("test-search-scope", "Check contextual search scope and global removal").dependOn(&run_search_scope.step);

    const test_footer_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/footer_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_footer_pure).step);

    // Playback loading screen: art-URL resolution for every source (TMDB
    // fragment vs. an absolute music-server cover), splitting a summary into
    // rotating fact cards, which card is showing, and the meta line.
    const test_loading_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/loading_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_loading_pure).step);

    // Shared media card geometry: cover aspects, measured footers, row pitch.
    const test_media_card_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/media_card_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_media_card_pure).step);

    // Launch never restores a saved fullscreen window state.
    const test_window_geometry_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/window_geometry_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_window_geometry_pure).step);

    // Installed-source table: capacity (sized in FIELDS, not sources), the
    // filename-safety rule shared by install/uninstall, and the overflow
    // report that must never be silent again.
    const test_source_config_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/source_config_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_source_config_pure).step);

    // Per-source mirror failover: candidate ordering (base first, then the
    // `mirrors` list), last-good rotation, and 200-OK challenge-page detection.
    // mirrors.zig routes every selection decision through these.
    const test_mirrors_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/mirrors_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_mirrors_pure).step);

    // Audio EQ preset → af spec, video-filter clamp, download-limit sanitize —
    // the persist-and-replay mapping shared by settings.zig + player.zig init.
    const test_av_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/av_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_av_pure).step);

    // YouTube browse: suggestion-JSON parse, channel-URL validation, duration/
    // view-count formatting — youtube.zig routes through these.
    const test_youtube_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/youtube_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_youtube_pure).step);

    // Winamp-style audio visualisers: the mpv lavfi-complex filter graph. Pure
    // because a theme colour is spliced into an ffmpeg graph — it must be
    // validated, not interpolated — and because every style has to keep
    // `asplit [ao]` or the visualiser silently costs you the audio.
    const test_visualizer_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/visualizer_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_visualizer_pure).step);

    // Keyless subtitle providers: media-name → query/show/season/episode parse.
    const test_subs_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/subtitles_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_subs_pure).step);

    // Plex: restored-session section load trigger + stale-worker publish guard.
    const test_plex_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/plex_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_plex_pure).step);

    // Anime NSFW filter: Jikan rating classification + sfw query param.
    const test_anime_catalog = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/anime_catalog_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_anime_catalog).step);
    const test_anime_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/anime_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_anime_pure).step);

    // `lists` anime source plugin: anime-airing.json → anime index rows.
    const test_anime_lists_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/anime_lists_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_anime_lists_pure).step);

    // AniList metadata parsing (Page.media[] iterator + malformed-JSON regression).
    const test_anilist_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/anilist_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_anilist_pure).step);

    // Podcasts: iTunes JSON + podcast RSS episode parsing (malformed regressions).
    const test_podcasts_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/podcasts_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_podcasts_pure).step);

    // Internet Radio: RadioBrowser station-search JSON parsing (numeric fields +
    // url_resolved/url fallback + malformed-JSON regressions).
    const test_radio_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/radio_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_radio_pure).step);

    // Live TV / IPTV: iptv-org streams.json parsing, m3u8 recognition, the
    // NSFW/accept gate, the query filter, and the <base>/streams.json builder.
    const test_iptv_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/iptv_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_iptv_pure).step);

    // App-wide stream health: the probe classifier shared by Live TV and Radio
    // (iptv_pure.zig re-exports these names; services/link_health.zig routes
    // every probe worker through classify()).
    const test_link_health_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/link_health_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_link_health_pure).step);

    // YouTube InnerTube fast search: POST body building, the videoRenderer
    // iterator, duration/view-count/published text parsing, the YYYYMMDD
    // conversion, the thumbnail-URL builder, and the channel-row rejection
    // shared with the yt-dlp line parser.
    const test_youtube_innertube_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/youtube_innertube_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_youtube_innertube_pure).step);

    const test_youtube_player_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/youtube_player_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_youtube_player_pure).step);
    const handoff_tests = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/services/browser_handoff_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(handoff_tests).step);
    const comic_handoff_tests = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/services/comic_handoff_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(comic_handoff_tests).step);
    const updater_tests = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/services/updater_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(updater_tests).step);
    const updater_archive_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/updater_archive.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(updater_archive_tests).step);

    // mpv ytdl-raw-options: the exact option string handed to mpv, incl. the
    // regression guard that no YouTube player client is ever pinned again.
    const test_ytdl_opts_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/ytdl_opts_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_ytdl_opts_pure).step);

    // yt-dlp helper updater: exact release-asset checksum matching and strict
    // staged version-probe output validation before atomic publication.
    const test_ytdlp_update_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/ytdlp_update_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_ytdlp_update_pure).step);

    const test_install_identity_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/install_identity_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_install_identity_pure).step);

    // mpv per-request HTTP headers: comma-safe joining for `http-header-fields`
    // and the Origin-from-Referer derivation. player.zig routes through these.
    const test_http_headers_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/http_headers_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_http_headers_pure).step);

    // Typed mpv load seam: replace clears persistent HTTP state; every queue
    // entry receives its own UA/headers without append mutating current media.
    const test_playback_load_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/playback_load_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_playback_load_pure).step);

    // An idle torrent pane: a refused torrent (executable / nothing playable)
    // shows a terminal state, never "Buffering first video parts..." forever.
    const test_torrent_pane_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/torrent_pane_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_torrent_pane_pure).step);

    // A media-version fallback stays armed through demux/decoder setup, is
    // consumed once on a pre-playback failure, and cannot switch mid-stream.
    const test_playback_fallback_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/playback_fallback_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_playback_fallback_pure).step);

    // Hardware-decoder feedback waits until mpv has a real video decoder and
    // distinguishes software fallback from unavailable/early property states.
    const test_hwdec_feedback_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/hwdec_feedback_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_hwdec_feedback_pure).step);

    // DPI-bypass sidecar: mode validation, the "127.0.0.1:<port>" builder, and
    // the enabled&&running proxy gate. dpi_bypass.zig routes through these.
    const test_proxy_url_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/proxy_url_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_proxy_url_pure).step);

    const test_dpi_bypass_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/dpi_bypass_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_dpi_bypass_pure).step);

    // Jellyfin image-proxy URL building + item-id validation (SSRF/injection
    // gate for the web /api/jellyfin/poster proxy).
    const test_jellyfin_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/jellyfin_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_jellyfin_pure).step);

    // Unified Downloads list: the merge/dedup identity ladder. A finished torrent
    // exists in all three sources at once (seeding + on disk + in history), so the
    // list must fold it into ONE row — while NEVER collapsing two different
    // releases that share a title (a wrong merge mis-attributes pause/delete).
    const test_transfers_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/transfers_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_transfers_pure).step);

    // Cold-start torrent opens are never discarded while the DHT/session worker
    // initializes: preserve FIFO order, bounded capacity and source integrity.
    const test_torrent_open_queue = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/torrent_open_queue.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_torrent_open_queue).step);

    // Durable torrent restart stores only canonical v1/v2 swarm identities;
    // private trackers, passkeys, peers and descriptive fields are stripped.
    const test_torrent_intent_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/torrent_intent_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_torrent_intent_pure).step);

    // Comics sources — MangaDex URL building + allocation-free JSON scanning.
    // The ids land straight in a request path, so isValidId() is a security gate;
    // the parsers must also survive a truncated body and must never confuse
    // `"data"` with `"dataSaver"` (wrong image set) or an author relationship
    // with `cover_art` (wrong cover).
    const test_comics_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/comics_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_comics_pure).step);

    // Reader quality: page-cache budget, huge-page downscale, spread/RTL order,
    // zoom, resume keys, archive-path + link safety (reader_pure), and the
    // bounded CBZ reader over generated fixture archives (cbz_pure).
    const test_reader_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/reader_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_reader_pure).step);
    const test_cbz_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/cbz_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_cbz_pure).step);

    inline for (.{ "expanded_reading_pure", "reading_provider_pure", "music_audius_pure", "audio_sources_pure", "source_request_pure", "anime_hianime_pure", "stremio_pure", "stream_source_pure", "comicfury_pure", "webcomic_sources_pure", "western_comics_pure", "western_publishers_pure", "wallpapers_pure", "wallpaper_desktop_pure", "native_browser_pure", "browser_privacy_pure", "embedded_tabs_pure" }) |module| {
        const source_test = addBoundTest(b, .{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/" ++ module ++ ".zig"),
            .target = target,
            .optimize = optimize,
        }) });
        test_step.dependOn(&b.addRunArtifact(source_test).step);
    }

    // TV tracking engine — the single definition of "what do I watch next?".
    // Next-up must cross season boundaries, return the GAP rather than the
    // frontier, and clamp to what has actually aired (TMDB's episode_count
    // counts announced episodes, so an unclamped search invents a phantom
    // episode that Resume would then hunt for on an indexer).
    const test_tv_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/tv_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_tv_pure).step);

    // Resource meters: thresholds, clamping and formatting. A NaN reaching a bar's
    // width draws a garbage rect; a divide-by-zero on a machine reporting 0 total
    // RAM must not become an infinite bar; and a media player DECODING VIDEO must
    // not light the meter red, or people learn to ignore it.
    const test_sysmon_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/sysmon_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_sysmon_pure).step);

    // Torrent streaming readiness: WHAT each container makes the demuxer read
    // before it can open a file. An MKV's Cues + Tags sit at EOF, so a 33%-
    // downloaded file never starts unless the tail is fetched too — head progress
    // is irrelevant. MP4 needs its moov (which +faststart puts at the front, so no
    // tail at all); AVI needs idx1; MPEG-TS needs nothing.
    const test_container_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/container_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_container_pure).step);

    // EZTV release calendar: feed-URL building + a STRING-AWARE parse of the
    // get-torrents payload (a '}' or an escaped '"' inside a release title must
    // not split the object and mis-pair fields across torrents — same class of
    // bug as the FROM/HotD id corruption), plus the live relative-time label
    // that the render site recomputes from the stored epoch every frame.
    const test_eztv_calendar_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/eztv_calendar_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_eztv_calendar_pure).step);

    // Workspace name sanitization (path-traversal / separator neutralization).
    const test_workspace_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/workspace_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_workspace_pure).step);

    // Deferred-navigation slot encode/decode (u4 saturating-add regression).
    const test_nav_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/nav_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_nav_pure).step);

    const test_intent = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/ai_intent_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_intent).step);

    const test_rank = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/resolver_rank.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_rank).step);

    // Recall (7.1): NL constraint parser, subtitle chunker, rank fusion, snippets.
    const test_recall_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/recall_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_recall_pure).step);

    // Storage page accounting: byte formatting at every unit boundary, the
    // percent-of-total clamp, and the guard that user data is never one-click
    // removable (losing opal.db is unrecoverable).
    const test_storage_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/storage_usage_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_storage_pure).step);

    const test_route_resilience_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/route_resilience_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_route_resilience_pure).step);

    // TMDB pure string helpers: string-aware results splitter (FROM/HotD id-corruption
    // regression) + HTTPS→HTTP fallback rewrite.
    const test_tmdb_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/tmdb_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_tmdb_pure).step);

    // UI-position restore across restarts: snapshot framing, staleness, enum/id
    // validation and scroll settling (ui/ui_restore.zig routes through it).
    const test_ui_restore_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/ui_restore_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_ui_restore_pure).step);

    // Cast: catt / atvscript scan parsing, catt / atvremote argv, loopback-URL refusal.
    const test_cast_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/cast_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_cast_pure).step);

    // Native casting wire formats: Cast v2 framing / payloads / sender state
    // machine / mDNS, and DLNA SSDP / description / SOAP / HTTP framing.
    inline for (.{ "src/services/cast_v2_pure.zig", "src/services/dlna_pure.zig", "src/services/scene_jump_pure.zig" }) |cast_src| {
        const t = addBoundTest(b, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(cast_src),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // Zero-key Cinemeta catalog response splitting and stable fallback ids.
    const test_cinemeta_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/cinemeta_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_cinemeta_pure).step);

    // Keyless Movies & TV: Cinemeta meta -> TMDB-shaped detail documents,
    // category/genre mapping, id -> IMDb identity table.
    const test_cinemeta_meta_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/cinemeta_meta_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_cinemeta_meta_pure = b.addRunArtifact(test_cinemeta_meta_pure);
    test_step.dependOn(&run_test_cinemeta_meta_pure.step);
    const keyless_test_step = b.step("test-keyless", "Test keyless Movies & TV detail shaping, catalog mapping, tracking and the keyless Asian drama feed");
    keyless_test_step.dependOn(&run_test_cinemeta_meta_pure.step);

    // One command for the agent-native suites (CI runs this).
    const agentic_test_step = b.step("test-agentic", "Run the agent-native suites: operator, agent, ops, terminal, wanted, browser, ask, keyless");
    for ([_][]const u8{ "test-operator", "test-agent", "test-ops", "test-terminal", "test-wanted", "test-browser", "test-ask", "test-overview" }) |name| {
        agentic_test_step.dependOn(&b.top_level_steps.get(name).?.step);
    }
    agentic_test_step.dependOn(keyless_test_step);

    // Keyless Asian Drama page: TVmaze schedule/search/episodes parsing and
    // mapping onto the drama grid rows (fixtures are trimmed live captures).
    const test_drama_tvmaze_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/drama_tvmaze_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_drama_tvmaze_pure.use_llvm = true;
    const run_test_drama_tvmaze_pure = b.addRunArtifact(test_drama_tvmaze_pure);
    test_step.dependOn(&run_test_drama_tvmaze_pure.step);
    keyless_test_step.dependOn(&run_test_drama_tvmaze_pure.step);

    // Internet Archive JSON parsing: advancedsearch docs[] iteration
    // (order-independent id/title/year) + metadata files[] best-video pick +
    // a malformed-JSON regression case.
    const test_archive_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/archive_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_archive_pure).step);

    // NASA images-api JSON parsing: search items[] iteration (asset href/title/
    // year, pagination-link exclusion) + collection.json best-mp4 pick +
    // malformed-JSON regression. Reuses archive_pure's field extractors.
    const test_nasa_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/nasa_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_nasa_pure).step);

    // Wikimedia Commons JSON parsing: query.pages{} iteration (title/url/mime/
    // size/duration, File: prefix strip, descriptionurl disambiguation) +
    // malformed-JSON regression. Reuses archive_pure's field extractors.
    const test_commons_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/commons_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_commons_pure).step);

    // Wikipedia trivia lookup: disambiguated-title building + JSON extract
    // parsing (rejects disambiguation pages / too-short extracts).
    const test_wikipedia_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/wikipedia_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_wikipedia_pure).step);

    // Device-aware Auto scale: neutral 1.0× floor, upward panel adjustment,
    // persisted legacy normalization, and manual clamp bounds.
    const test_scale_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/scale_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_scale_pure).step);

    const test_event_loop_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/event_loop_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_event_loop_pure).step);

    // Windows title-bar control hitboxes must follow the scaled player
    // overlay without pushing buttons outside a laptop-sized viewport.
    const test_titlebar_geometry = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/titlebar_geometry.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_titlebar_geometry).step);

    // Window drag handle / resize hit-test geometry (SDL_SetWindowHitTest on
    // macOS, Windows and Linux).
    const test_titlebar_hit = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/titlebar_hit_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_titlebar_hit).step);

    // Download for offline: queue state machine, quota, Range resume, size
    // verification and the progress merge (version + last writer).
    const test_offline = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/offline_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_offline).step);

    // Runtime display probe: Linux EDID/sysfs fallback plus the shared Auto
    // scale seam used by startup and Settings.
    const test_display_info = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/display_info.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_display_info.use_llvm = true;
    test_step.dependOn(&b.addRunArtifact(test_display_info).step);

    // Media file classification: playable vs executable/archive (torrent
    // file auto-selection safety).
    const test_media_ext = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/media_ext.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_media_ext).step);

    // Dependency optimize policy (dvui optimized in Debug app builds).
    const test_build_optimize = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/build_optimize_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_build_optimize).step);

    // GPU video policy and render-slot rotation (player/gpu_video_pure.zig).
    const test_gpu_video = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/gpu_video_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_gpu_video).step);

    // Download safety: file-list malware verdict, persistent info-hash
    // blocklist, quarantine / Mark-of-the-Web values (torrent_guard.zig).
    const test_download_safety_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/download_safety_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_download_safety_pure).step);

    // Browser media streaming: HTTP Range parsing, content types, SRT→VTT.
    const test_remote_stream_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/remote_stream_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_remote_stream_pure = b.addRunArtifact(test_remote_stream_pure);
    test_step.dependOn(&run_test_remote_stream_pure.step);
    keyless_test_step.dependOn(&run_test_remote_stream_pure.step);

    // Continuum (7.4): stream decision matrix, ffmpeg argv, segment names,
    // signed stream tokens, handoff payload.
    const test_stream_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/stream_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_stream_pure = b.addRunArtifact(test_stream_pure);
    test_step.dependOn(&run_test_stream_pure.step);
    keyless_test_step.dependOn(&run_test_stream_pure.step);

    // Download-root confinement: component-by-component no-follow opens and
    // regular-file enforcement for stream/subtitle/transcode endpoints.
    const test_remote_stream_path = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/remote_stream_path.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_remote_stream_path).step);

    // Canonical application version and release-derived user-agent strings.
    const test_app_meta = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/app_meta.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_app_meta.root_module.addImport("build_options", build_options_module);
    test_step.dependOn(&b.addRunArtifact(test_app_meta).step);

    const test_display_name = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/display_name_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_display_name).step);

    // Release-name parsing + matching for Home's library artwork.
    const test_release_name = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/release_name_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_release_name).step);

    // /api/host must expose the same version injected from build.zig.zon.
    const test_remote_host = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/remote_host_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_remote_host.root_module.addImport("build_options", build_options_module);
    test_step.dependOn(&b.addRunArtifact(test_remote_host).step);

    const test_remote_auth = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/remote_auth_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_remote_auth).step);

    // TV calendar: air-date math, countdown labels, TMDB next-episode parse,
    // EZTV availability extraction.
    const test_tv_calendar_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/tv_calendar_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_tv_calendar_pure).step);

    // TVmaze keyless enrichment: show-id extraction, next-episode + episode
    // air-date parsing (nested _links objects), airs-label formatting,
    // malformed-JSON regression.
    const test_tvmaze_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/tvmaze_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_tvmaze_pure).step);

    // Keyless TV tracking: Cinemeta series facts (season map, aired frontier,
    // next episode), TVmaze overlay, synthetic-identity rules, IMDb-by-title
    // picking, poster URLs and scrobble external ids.
    const test_keyless_tv_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/keyless_tv_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_keyless_tv_pure.use_llvm = true; // the self-hosted backend hits a linker error here
    const run_test_keyless_tv = b.addRunArtifact(test_keyless_tv_pure);
    test_step.dependOn(&run_test_keyless_tv.step);
    keyless_test_step.dependOn(&run_test_keyless_tv.step);

    // Duplicate-show merge (a show tracked keyless, later re-tracked with a TMDB
    // key): the pure planner, and the executor against an in-memory SQLite.
    const test_tv_merge_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/tv_merge_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_tv_merge_pure.use_llvm = true;
    const run_test_tv_merge_pure = b.addRunArtifact(test_tv_merge_pure);
    test_step.dependOn(&run_test_tv_merge_pure.step);
    keyless_test_step.dependOn(&run_test_tv_merge_pure.step);
    const test_tv_merge = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/tv_merge.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_tv_merge.root_module.addImport("opal-native-c", sqlite_bindings.mod);
    test_tv_merge.use_llvm = true;
    if (is_windows) {
        test_tv_merge.root_module.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{mingw_prefix}) });
        test_tv_merge.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/libsqlite3.dll.a", .{mingw_prefix}) });
    } else {
        test_tv_merge.root_module.linkSystemLibrary("sqlite3", .{});
    }
    if (target.result.os.tag == .macos) {
        test_tv_merge.root_module.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{brew_prefix}) });
        test_tv_merge.root_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{brew_prefix}) });
    }
    const run_test_tv_merge = b.addRunArtifact(test_tv_merge);
    if (is_windows) run_test_tv_merge.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    test_step.dependOn(&run_test_tv_merge.step);
    keyless_test_step.dependOn(&run_test_tv_merge.step);

    // OMDb ratings enrichment: real IMDb / RT / Metacritic parse from the OMDb
    // body (Ratings[] source matching, Metacritic "88/100" → "88", N/A → absent),
    // IMDb-id extraction + normalization, scores/details formatting, and a
    // malformed-JSON + missing-fields regression.
    const test_omdb_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/omdb_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_omdb_pure).step);

    // Browser pure helpers: smart address bar (host vs search heuristic),
    // query percent-encoding, keypress-vs-text forwarding (double-type
    // regression), content routing.
    const test_browser_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/browser_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_browser_pure).step);

    // JSON string unescaping (yt-dlp titles rendered "You’ve" raw).
    const test_json_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/json_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_json_pure).step);

    // Synced lyrics (lrclib.net): /api/get + /api/search URL building with
    // percent-encoding, syncedLyrics/plainLyrics JSON extraction, the LRC
    // timeline parse (metadata tags, multi-timestamp lines, sorting) and the
    // active-line lookup that drives the music tab's highlight.
    const test_lyrics_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/lyrics_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_lyrics_pure).step);

    // Play-queue row width budget. dvui's horizontal box starves later siblings
    // instead of shrinking earlier ones, so an uncapped title label used to eat
    // the row and leave the move/play/remove buttons at zero width. These tests
    // pin the arithmetic that keeps the action strip reserved at every UI scale.
    const test_queue_layout_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/queue_layout_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_queue_layout_pure).step);

    // Live TV SQLite catalog: LIKE-pattern escaping/lowercasing and the adult
    // group denylist that keeps porn out of the 100k-channel directory.
    const test_iptv_catalog_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/iptv_catalog_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_iptv_catalog_pure).step);

    // Curated Live TV source registry: id safety, per-kind install body, URL
    // classification for the custom-playlist box.
    const test_iptv_sources = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/iptv_sources.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_iptv_sources).step);

    // yt-dlp format selection: the -f string must deprioritize AV1 (av01) so
    // GPUs without an AV1 decoder (Apple Silicon pre-M3) get a decodable stream
    // instead of a black frame, while keeping an any-codec last resort.
    const test_ytdl_format_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/ytdl_format_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_ytdl_format_pure).step);

    // Playback milestone ordering: stale render notifications from the old
    // file must not be reported as the replacement load's first frame.
    const test_playback_timing_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/playback_timing_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_playback_timing_pure).step);

    // Home console display helpers (hex-hash watch-history names).
    const test_home_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/home_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_home_pure).step);
    const test_tv_layout = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/tv_layout_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_tv_layout).step);
    const test_local_library_layout = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/local_library_layout_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_local_library_layout).step);
    const test_browse_layout = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/browse_layout_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_browse_layout).step);
    const test_shell_layout = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ui/shell_layout_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_shell_layout).step);
    const test_shell_tabs = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/ui/shell_tabs_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_shell_tabs).step);
    const test_episode_art = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/episode_art_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_episode_art).step);

    // Pipeline test imports ai_intent_pure + resolver_rank siblings.
    const test_pipeline = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/ai_pipeline_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_pipeline).step);

    const test_search = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/search_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_search).step);

    // Pure page-router (Route + back/forward history rings).
    const test_router = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/router.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_router).step);

    // Pure headless-mode detection (env precedence + OS gating).
    const test_headless = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/headless_detect.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_headless).step);

    // Torznab/Prowlarr/Jackett XML item parsing: order-independent torznab:attr
    // extraction, magnet/enclosure/link selection, malformed-XML regression.
    const test_torznab_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/torznab_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_torznab_pure).step);
    const test_ios_media = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/services/ios_media_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(test_ios_media).step);
    const test_android = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/android_pure_tests.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(test_android).step);
    const test_mobile_layout = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/ui/mobile_layout_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(test_mobile_layout).step);
    // Live TV recording (#240): due/missed windows, late-start length, ffmpeg
    // argv (no header injection), local file names, persisted job list.
    const test_recorder_pure = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/services/recorder_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(test_recorder_pure).step);
    const test_apibay = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/services/apibay_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(test_apibay).step);
    const test_player_chrome = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/ui/player_chrome_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(test_player_chrome).step);
    const test_rail_autohide = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/ui/rail_autohide_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(test_rail_autohide).step);
    const test_ios_uitest = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/ui/ios_uitest_pure.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(test_ios_uitest).step);
    inline for (.{ "platform_pure", "sdl_result_pure" }) |name| {
        const mobile_test = addBoundTest(b, .{ .root_module = b.createModule(.{ .root_source_file = b.path("src/core/" ++ name ++ ".zig"), .target = target, .optimize = optimize }) });
        test_step.dependOn(&b.addRunArtifact(mobile_test).step);
    }
    const test_catalog_schema = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/core/catalog_schema.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    test_catalog_schema.root_module.addImport("opal-native-c", sqlite_bindings.mod);
    if (is_windows) {
        test_catalog_schema.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib/libsqlite3.dll.a", .{mingw_prefix}) });
    } else test_catalog_schema.root_module.linkSystemLibrary("sqlite3", .{});
    if (target.result.os.tag == .macos) test_catalog_schema.root_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{brew_prefix}) });
    const run_catalog_schema = b.addRunArtifact(test_catalog_schema);
    if (is_windows) run_catalog_schema.setEnvironmentVariable("PATH", b.fmt("{s};{s}", .{ msys_path_prefix, b.graph.environ_map.get("PATH") orelse "" }));
    test_step.dependOn(&run_catalog_schema.step);

    const test_jackett = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/jackett_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_jackett).step);

    // Search-result meta line: size/seed/leech formatting and field omission.
    const test_search_meta_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/search_meta_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_search_meta_pure).step);

    // UI motion + type-scale math (easing, pulse, line-height).
    const test_theme_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ui/theme_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_theme_pure).step);

    // Type-as-you-go search: debounce, min-length and duplicate suppression.
    const test_live_search_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/live_search_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_live_search_pure).step);

    // EZTV JSON feed: field extraction, tt-prefix, URL building.
    const test_eztv_api_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/eztv_api_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_eztv_api_pure).step);

    // macOS media-key bridge: remote-command decode + Control Center seek
    // clamp + Now Playing playback rate (media_remote.zig routes the polled
    // commands through these).
    const test_media_remote_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/media_remote_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_media_remote_pure).step);

    // mpv audio-device-list JSON parsing (audio output picker): escaped
    // quotes, truncated input, capacity clamps. ui/pickers.zig and the
    // Settings Playback device list both route through this parser.
    const test_av_device_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/av_device_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_av_device_pure).step);

    // Single-instance forwarding: /api/open request-URL building + argument
    // percent-encoding (magnet '&'/'=' must not split the query) + arg
    // classification.
    const test_single_instance_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/single_instance_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_single_instance_pure).step);

    // Seconds-accurate, path-keyed resume: eligibility thresholds (30s floor /
    // 95% finished ceiling), local-path-vs-URL key selection, legacy name-key
    // fallback, display-name basename.
    const test_watch_history_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/watch_history_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_watch_history_pure).step);

    const test_secret_store = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/secret_store.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    if (is_windows) {
        test_secret_store.root_module.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{mingw_prefix}) });
        test_secret_store.root_module.linkSystemLibrary("crypt32", .{});
    }
    test_secret_store.use_llvm = true; // the self-hosted backend hits a linker error here
    test_step.dependOn(&b.addRunArtifact(test_secret_store).step);

    // Playlist advance engine — nextIndex/prevIndex across repeat modes
    // (off/all/one) plus the seeded deterministic shuffle permutation.
    // player.zig's auto-advance and the drawer's prev/next buttons route
    // through these via playlist.zig.
    const test_playlist_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/playlist_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_playlist_pure).step);

    // Durable queue playback reuses the playlist repeat/shuffle engine while
    // resolving the current row by stable SQLite identity.
    const test_queue_playback_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/queue_playback_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_queue_playback_pure).step);

    // Scam/malware torrent heuristics (exe/scr/archive "movies", password
    // bait, implausible sizes). search.zig rows and resolver.playItem route
    // through assess() to badge and block risky results.
    const test_torrent_risk_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/torrent_risk_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_torrent_risk_pure).step);

    // VirusTotal deep links: magnet info-hash extraction (hex + base32 btih)
    // and gui/search + gui/file URL building. Pure — the app never contacts
    // the VT API; lookups are user-triggered browser deep links only.
    const test_virustotal_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/virustotal_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_virustotal_pure).step);

    // Local taste engine pure logic: deterministic token-hash featurizer,
    // recency decay, negative abandon weighting, cosine scoring.
    const test_taste_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/taste_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_taste_pure).step);

    // Segmented HTTP downloader math: planSegments exact-coverage property,
    // resume-range merge, token-bucket refill, backoff schedule, rolling speed
    // window, sidecar JSON round-trip (download_engine.zig routes through it).
    const test_download_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/download_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_download_pure).step);

    // Audiobookshelf client: login-token extraction, libraries/items JSON parse,
    // stream/cover URL building (item-id injection gate), Bearer header, and
    // saved-progress parse — all against captured ABS sample payloads.
    const test_audiobookshelf_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/audiobookshelf_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_audiobookshelf_pure).step);

    // Stable provider-route parsing, progress validity/deduplication, and the
    // exact bounded JSON payload used by non-blocking server progress sync.
    const test_server_progress_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/server_progress_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_server_progress_pure).step);

    // OPDS reading-server client: Atom feed entry parsing (nav vs acquisition,
    // cover thumbnail-vs-full preference, XML-entity decode), relative→absolute
    // href resolution, Basic-auth header base64, content-type → reader-route
    // (EPUB-before-zip ordering so an ebook never mis-routes to the comics
    // reader), and truncated/garbage-XML must-not-crash cases.
    const test_opds_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/opds_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_opds_pure).step);

    const test_novels_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/novels_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_novels_pure).step);

    // Anime-Skip pure logic: GraphQL body build + JSON escape, response parse
    // (best-episode pick + ascending sort), point-marker → [start,end) range
    // conversion, and the shouldSkip boundary/latch decision. anime_skip.zig
    // routes through these.
    const test_anime_skip_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/anime_skip_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_anime_skip_pure).step);

    // Perception (skip intros/credits for any series): audio fingerprints,
    // cross-episode alignment + chapter-title classifier, episode/sibling
    // parsing + cache blobs, and the merged skip policy. markers.zig and
    // skip_segments.zig route through these.
    for ([_][]const u8{
        "src/services/fingerprint_pure.zig",
        "src/services/marker_match_pure.zig",
        "src/services/markers_pure.zig",
        "src/services/skip_policy_pure.zig",
        // Perceptual duplicate hashing + automatic chapters (ROADMAP 7.2);
        // phash.zig and auto_chapters.zig route through these.
        "src/services/phash_pure.zig",
        "src/services/auto_chapters_pure.zig",
    }) |perception_src| {
        const t = addBoundTest(b, .{
            .root_module = b.createModule(.{
                .root_source_file = b.path(perception_src),
                .target = target,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // gallery-dl backend pure logic: URL→backend classification (gallery/art/
    // booru hosts vs video hosts), the argv builder (discrete args, `--` guard,
    // no shell injection), and stdout parsing (downloaded/skipped/ignore).
    // services/gallerydl.zig routes production through these.
    const test_gallerydl_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/gallerydl_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_gallerydl_pure).step);

    // VNDB catalog pure logic: request-body builders (JSON-escaped search query),
    // response parse into fixed buffers, and the SFW filter (isSfw) that drops
    // sexual/violence-flagged covers at parse time. services/vndb.zig routes
    // through parseVns, so the tested filter IS the shipped filter.
    const test_vndb_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/vndb_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_vndb_pure).step);

    // Live-action Asian drama + tokusatsu: TMDB discover/search parsing (origin
    // extraction + drama-vs-toku split), origin-country classification, discover
    // path building, resolver-query sanitization, and malformed-JSON no-crash.
    // services/drama.zig routes production parsing/classification through these.
    const test_drama_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/drama_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_drama_pure).step);

    // Anime airing-schedule pure logic: AniList airingSchedules GraphQL body +
    // week-window math, response parse into fixed Slot buffers, weekday
    // bucketing (day boundaries), and airingAt→local HH:MM formatting (the Zig
    // 0.16 signed-zero-pad workaround). anime_schedule.zig routes through these.
    const test_anime_schedule_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/anime_schedule_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_anime_schedule_pure).step);

    // HeanCms/Iken manga source engine: API-host derivation (:// → ://api.),
    // /query URL building (brackets encoded — curl glob-abort trap), series +
    // chapter + page parsing (both new chapter_data.images and old data[] page
    // shapes), paywall (price>0) skip, and the heancms:<slug> reader route —
    // all against embedded HeanCms JSON samples. comics.zig routes through these.
    const test_manga_heancms_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/manga_heancms_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_manga_heancms_pure).step);

    // MangaThemesia manga engine — the generic base-URL-driven scraper for the
    // ~143 sites on the WPMangaThemesia WordPress theme. Pure HTML extraction:
    // the browse/search URL (one endpoint, `order`-switched), the IMAGE-ATTR rule
    // (data-src → data-lazy-src → srcset → src, relative→absolute), search-grid /
    // details / chapter parse, and page images from BOTH `div#readerarea img` and
    // the JS-embedded `"images":[…]` fallback. comics.zig routes through these.
    const test_manga_themesia_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/manga_themesia_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_manga_themesia_pure).step);

    // Madara manga engine (one base-URL-driven scraper → ~332 WordPress "Madara"
    // sites): URL builders (popular/latest/search) + AJAX chapter body, the shared
    // image-attr rule (data-src → … → srcset-highest → src) + relative→absolute
    // resolve, and the search-grid / chapter-list / page-image scanners. comics.zig
    // routes all Madara parsing through here, against embedded real-ish HTML.
    const test_manga_madara_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/manga_madara_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_manga_madara_pure).step);

    // Suwayomi-Server (Tachidesk) source engine — REST URL building + search/
    // chapter/page JSON extraction (routes the whole Mihon extension ecosystem).
    const test_manga_suwayomi_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/manga_suwayomi_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_manga_suwayomi_pure).step);

    // Mihon/Tachiyomi extension-repo support — curated repos, index.min.json
    // parsing (extension/source ingest) + Suwayomi /api/v1/extension/* builders.
    const test_mihon_repo_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/mihon_repo_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_mihon_repo_pure).step);

    // Subsonic/OpenSubsonic music engine — MD5 token auth + search/stream/cover
    // URL building + song JSON extraction (one engine covers Navidrome/Airsonic/…).
    const test_music_subsonic_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/music_subsonic_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_music_subsonic_pure).step);

    const test_music_youtube = addBoundTest(b, .{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/services/music_youtube_pure.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(test_music_youtube).step);

    // JioSaavn music source — public search URL + song JSON parse + cover upgrade
    // (playback delegated to mpv/yt-dlp via the perma_url).
    const test_music_jiosaavn_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/music_jiosaavn_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_music_jiosaavn_pure).step);

    const test_music_download_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/music_download_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_music_download_pure).step);

    // Music discovery (ListenBrainz + MusicBrainz) — seed collection, name
    // normalisation/dedupe, similar-artist ranking, studio-album release-type
    // filtering, cache keys + TTL expiry, backoff, and the URL builders.
    const test_music_discovery_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/music_discovery_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_music_discovery_pure.root_module.addImport("build_options", build_options_module);
    test_step.dependOn(&b.addRunArtifact(test_music_discovery_pure).step);

    // Home "For You" rail — tmdb_items poster_path → URL and the score chip.
    const test_recommendations_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/recommendations_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_recommendations_pure).step);

    const test_iptv_playlist_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/iptv_playlist_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_iptv_playlist_pure).step);

    // Live TV programme guide: XMLTV parsing, +HHMM/DST time maths, channel
    // matching, now/next, programme search, stale verdict, bounded gunzip.
    const test_epg_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/epg_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_epg_pure).step);

    const test_library_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/library_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_library_pure).step);
    const test_library_sync_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/library_sync_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_library_sync_pure).step);
    const test_profiles_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/profiles_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_profiles_pure).step);
    const test_maturity_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/maturity_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_maturity_pure).step);
    const test_tvdb_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/tvdb_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_tvdb_pure).step);
    const test_reliable_fetch_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/reliable_fetch_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_reliable_fetch_pure).step);
    const test_http_std_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/http_std_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_http_std_pure).step);
    const test_resolver_dedup_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{ .root_source_file = b.path("src/services/resolver_dedup_pure.zig"), .target = target, .optimize = optimize }),
    });
    test_step.dependOn(&b.addRunArtifact(test_resolver_dedup_pure).step);
    const test_resolver_lifecycle_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/resolver_lifecycle_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_resolver_lifecycle_pure).step);

    // Anti-block scrape fetch — pure block detection (Cloudflare / DDoS-Guard /
    // captcha interstitial recognition). Keyed on challenge-only markers so a
    // normal page with a "Cloudflare" footer badge is NOT flagged; a 503+cf-ray
    // or a "Just a moment…" body IS. scrape_fetch.zig routes needsBrowser() /
    // parseStatus() through this so the tested logic is the shipped logic.
    const test_scrape_fetch_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/scrape_fetch_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_scrape_fetch_pure).step);

    // Extraction order (plain, then paired browser, then anti-detect engine)
    // and typed outcomes. No browser tier without the user's opt-in;
    // scrape_fetch.zig executes exactly this plan.
    const test_extraction_policy_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/extraction_policy_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_extraction_policy_pure).step);

    // Recoverable helper installs: the pure step machine, and the file half
    // run against a temporary directory with a local fixture (no network).
    const test_helper_install_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/helper_install_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_helper_install_pure).step);
    const test_helper_install = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/helper_install.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_helper_install).step);

    // Light-novel source engines — the chapter-TEXT container extraction per
    // engine (.text-left / epcontent / .chapter-content / #chr-content), the
    // readwn standalone list/detail/chapter parse + browse/search URL builders,
    // and the REUSE of manga_madara_pure / manga_themesia_pure for the shared
    // Madara-novel / lightnovelwp frameworks. novels.zig routes through this.
    const test_novel_sources_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/novel_sources_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_novel_sources_pure).step);

    // Anime video extractors — the pure "lib/" layer that turns a streaming-host
    // EMBED page into a real playable stream URL. Covers the Dean-Edwards
    // P.A.C.K.E.R unpacker (StreamWish/Filemoon/VidHide/Mp4Upload), the StreamTape
    // two-part token join, the DoodStream pass_md5 assembly, and the MegaCloud /
    // HiAnime getSources chain (sourceId + `_k` nonce scrape + URL build + JSON
    // parse). anime_extractors.zig routes every string/JSON decision through here
    // so the tested logic is the shipped logic.
    const test_anime_extractors_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/anime_extractors_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_anime_extractors_pure).step);

    // voice_backend.zig imports ../core/io_global which crosses the
    // src/ module boundary — skip its standalone test for now. The
    // interface/dispatch logic is covered indirectly when the main
    // exe builds + runs.

    // DooPlay anime engine (one base-URL-driven scraper → ~25 WordPress "DooPlay"
    // video sites): search/popular grid, div.sheader details, ul.episodios episode
    // list, and the doo_player_ajax EMBED chain (#playeroptionsul data-post/nume/
    // type → admin-ajax POST body → {"embed_url"} JSON parse). anime.zig routes all
    // DooPlay parsing through here so the tested logic is the shipped logic.
    const test_anime_dooplay_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/anime_dooplay_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_anime_dooplay_pure).step);

    // AnimeStream anime engine (one base-URL-driven scraper → ~20 WordPress
    // "AnimeStream" sites): REUSES manga_themesia_pure's SearchIter/details (shared
    // Themesia DOM) + adds the .eplister episode list and the server-option EMBED
    // extraction (base64 <iframe> decode, first-iframe fallback). anime.zig routes
    // all AnimeStream parsing through here so the tested logic is the shipped logic.
    const test_anime_animestream_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/anime_animestream_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_anime_animestream_pure).step);

    // Encrypted persistent content cache: the io-free format + policy — header
    // codec, key→filename hashing, staleness classification (fresh/stale/expired
    // boundaries + hard-max purge), and the size-cap eviction planner.
    // content_cache.zig routes every byte-level decision through this module.
    const test_content_cache_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/content_cache_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_content_cache_pure).step);

    // Music tab, source 2 — Jellyfin AUDIO: the /Items?IncludeItemTypes=Audio
    // search URL, the static `universal` stream URL, api_key-in-query auth, and
    // the brace-matched "Items" parse (Jellyfin emits Name before Id, so a
    // marker split shifted every title by one row).
    const test_music_jellyfin_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/music_jellyfin_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_music_jellyfin_pure).step);

    // Music tab, source 3 — Plex AUDIO: /search?type=10, the Part.key stream URL
    // (never the Metadata `key`), thumb covers, X-Plex-Token placement, the
    // server-relative path guard, and plex.json credential reuse.
    const test_music_plex_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/music_plex_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_music_plex_pure).step);

    // Live public tracker list: BOTH upstream separator styles (blank-line and
    // plain newline) parsed by one parser, scheme filter, host dedupe, the
    // MAX_TRACKERS cap, the 0.0.0.0 DNS-sinkhole reject, the baked-in offline
    // fallback and the daily-TTL refresh rule. Fixtures are the real upstream
    // files verbatim.
    const test_trackers_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/trackers_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_trackers_pure).step);

    // Stalled-torrent reannounce policy: stall detection on BYTES (not the
    // coarse float progress), the healthy-swarm no-op, min interval +
    // exponential backoff + attempt cap, give-up reported exactly once, and the
    // clock-went-backwards guard.
    const test_torrent_stall_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/torrent_stall_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_torrent_stall_pure).step);

    // Seek-aware piece deadlines: byte offset -> piece (multi-file offsets,
    // short last piece, piece-size boundaries), window clamping, header/tail
    // pins, and slide-vs-jump stale-deadline release.
    const test_torrent_deadline_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/player/torrent_deadline_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_torrent_deadline_pure).step);

    // Transfer policy: typed state transitions, restart rehydration, disk
    // guard, path containment, queue cap and seeding goals.
    const test_transfer_policy_pure = addBoundTest(b, .{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/services/transfer_policy_pure.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(test_transfer_policy_pure).step);
}

/// Resolve a build-time default API key: the first matching build environment
/// variable wins; otherwise fall back to a `NAME=value` line in the repo-root
/// `.env` (gitignored). Returns "" when nothing is found, which the app treats
/// as "no embedded default". Never bakes a value into the repo — the source is
/// the build environment or an untracked .env.
/// `.version` from build.zig.zon — the single source of truth for the app
/// version. Imported rather than duplicated: a hand-maintained copy is what
/// shipped v0.6.1 reporting itself as "0.6.0".
fn zonVersion(_: *std.Build) []const u8 {
    return @import("build.zig.zon").version;
}

fn embeddedKey(b: *std.Build, names: []const []const u8) []const u8 {
    for (names) |name| {
        if (b.graph.environ_map.get(name)) |v| {
            if (v.len > 0) return b.dupe(v);
        }
    }
    // .env is optional; a missing file / read error just means "no default".
    const body = b.root.root_dir.handle.readFileAlloc(b.graph.io, ".env", b.allocator, .limited(64 * 1024)) catch return "";
    for (names) |name| {
        if (envFileValue(body, name)) |v| {
            if (v.len > 0) return b.dupe(v);
        }
    }
    return "";
}

/// Minimal `.env` lookup for build time: find a `NAME=value` line, skipping
/// blank and `#`-comment lines and stripping one layer of surrounding quotes.
/// Mirrors src/core/env.zig's runtime parser closely enough for key extraction.
fn envFileValue(body: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), name)) continue;
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (val.len >= 2 and (val[0] == '"' or val[0] == '\'') and val[val.len - 1] == val[0]) {
            val = val[1 .. val.len - 1];
        }
        return val;
    }
    return null;
}

/// The agent workspace ships the repo's skill and instructions inside the
/// binary. They live in `skills/` (where agent tooling expects them), outside
/// `src/`, so they are imported by name rather than by relative path.
/// libghostty-vt (terminal emulation core) for the embedded agent terminal.
/// Built from the pinned `ghostty` package as a static library; SIMD is off so
/// no C++ runtime is needed, and it is always optimised because a Debug
/// terminal parser is too slow to type into.
fn addGhosttyVt(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    const dep = b.dependency("ghostty", .{
        .target = target,
        .optimize = .fast,
        .@"emit-lib-vt" = true,
        .simd = false,
    });
    const vt = dep.artifact("ghostty-vt-static");
    // The terminal's Wuffs import otherwise emits weak calloc/free stubs for
    // no-libc builds. In a libc-linked Opal executable those stubs can satisfy
    // libwebp's allocation calls and make every WebP cover decode fail.
    vt.root_module.link_libc = true;
    module.linkLibrary(vt);
    module.addIncludePath(dep.path("include"));
}

fn addAgentAssets(b: *std.Build, module: *std.Build.Module) void {
    module.addAnonymousImport("skill_md", .{ .root_source_file = b.path("skills/opal-media/SKILL.md") });
    module.addAnonymousImport("agent_workspace_md", .{ .root_source_file = b.path("skills/opal-media/AGENT_WORKSPACE.md") });
}

/// Standalone suites share the compatibility helpers used by production.
fn addBoundTest(b: *std.Build, options: std.Build.TestOptions) *std.Build.Step.Compile {
    const test_compile = b.addTest(options);
    attachCompatibility(test_compile.root_module);
    if (!test_compile.root_module.import_table.contains("opal-windows-c")) {
        if (windows_c_module) |module| test_compile.root_module.addImport("opal-windows-c", module);
    }
    return test_compile;
}

fn attachCompatibility(module: *std.Build.Module) void {
    for (compatibility_names, compatibility_modules) |name, dependency| {
        if (dependency) |dep| module.addImport(name, dep);
    }
}
fn addBoundExecutable(b: *std.Build, options: std.Build.ExecutableOptions) *std.Build.Step.Compile {
    const compile = b.addExecutable(options);
    attachCompatibility(compile.root_module);
    return compile;
}

/// Generated Zig modules and their C generator have separate include flags.
fn addTranslatedInclude(b: *std.Build, module: *std.Build.Module, include: std.Build.LazyPath) void {
    module.addIncludePath(include);
    const generated = module.root_source_file.?.generated;
    const step = b.graph.generated_files.items[@backingInt(generated.index)];
    const translate = step.cast(std.Build.Step.Run) orelse @panic("C bindings must be generated by a run step");
    translate.addDirectoryArg2(include, .{ .prefix = "-I" });
}
