const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const c = @import("../core/c.zig");
const state = @import("../core/state.zig");
const player = @import("../player/player.zig");
const logs = @import("../core/logs.zig");
const search = @import("../services/search.zig");
const transfers = @import("../services/transfers.zig");
const theme = @import("theme.zig");
const metadata_dialog = @import("metadata_dialog.zig");
const components = @import("components.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");

pub const renderHeader = @import("header.zig").renderHeader;
pub const renderTabBar = @import("header.zig").renderTabBar;
pub const handleClipboardPaste = @import("header.zig").handleClipboardPaste;

pub const renderGrid = @import("grid.zig").renderGrid;
pub const computeGridColumns = @import("grid.zig").computeGridColumns;
pub const muteBackgroundPlayers = @import("grid.zig").muteBackgroundPlayers;

pub const aspectDropdownMenu = @import("footer.zig").aspectDropdownMenu;
pub const trackDropdownMenu = @import("footer.zig").trackDropdownMenu;
pub const playlistDropdownMenu = @import("footer.zig").playlistDropdownMenu;
pub const subLanguageDropdown = @import("footer.zig").subLanguageDropdown;
pub const renderLiquidGlassOverlay = @import("footer.zig").renderLiquidGlassOverlay;
pub const renderGlobalBottomTray = @import("footer.zig").renderGlobalBottomTray;
pub const renderToast = @import("footer.zig").renderToast;
pub const renderStatsOverlay = @import("footer.zig").renderStatsOverlay;

const FileOpenState = struct {
    var file_path: [2048]u8 = std.mem.zeroes([2048]u8);
    var file_path_len: usize = 0;
    var pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
    var thread: ?std.Thread = null;

    fn dialogWorker() void {
        const io_global = @import("../core/io_global.zig");
        const alloc = @import("../core/alloc.zig").allocator;

        var child = if (comptime builtin.os.tag == .windows) blk: {
            // Windows: native file dialog via PowerShell + WinForms
            const script =
                "Add-Type -AssemblyName System.Windows.Forms; " ++
                "$f = New-Object System.Windows.Forms.OpenFileDialog; " ++
                "$f.Title = 'Open Media File'; " ++
                "$f.Filter = 'Media files|*.mp4;*.mkv;*.avi;*.webm;*.mov;*.flv;*.m3u;*.m3u8;*.ts;*.mp3;*.flac;*.wav;*.ogg;*.m4a;*.opus|All files|*.*'; " ++
                "if ($f.ShowDialog() -eq 'OK') { Write-Output $f.FileName }";
            break :blk io_global.Child.init(
                &.{ "powershell", "-NoProfile", "-NonInteractive", "-Command", script },
                alloc,
            );
        } else blk: {
            // Linux: zenity file chooser
            break :blk io_global.Child.init(
                &.{ "zenity", "--file-selection", "--title=Open Media File", "--file-filter=Media files|*.mp4 *.mkv *.avi *.webm *.mov *.flv *.m3u *.m3u8 *.ts *.mp3 *.flac *.wav *.ogg *.m4a *.opus" },
                alloc,
            );
        };
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        child.spawn() catch |err| {
            std.debug.print("[FileOpen] spawn failed: {}\n", .{err});
            running.store(false, .release);
            return;
        };

        // Read stdout using streaming reads (readAll uses positional I/O
        // which silently returns 0 on pipes). Read BEFORE wait to avoid
        // pipe buffer deadlock.
        var n: usize = 0;
        if (child.stdout) |*stdout| {
            while (n < file_path.len) {
                const chunk = io_global.read(stdout, file_path[n..]) catch break;
                if (chunk == 0) break; // EOF
                n += chunk;
            }
        }

        // Also capture stderr for debugging
        var err_buf: [512]u8 = undefined;
        var err_n: usize = 0;
        if (child.stderr) |*stderr_pipe| {
            while (err_n < err_buf.len) {
                const chunk = io_global.read(stderr_pipe, err_buf[err_n..]) catch break;
                if (chunk == 0) break;
                err_n += chunk;
            }
        }

        const term = child.wait() catch |err| {
            std.debug.print("[FileOpen] wait failed: {}\n", .{err});
            running.store(false, .release);
            return;
        };

        if (err_n > 0) {
            std.debug.print("[FileOpen] stderr: {s}\n", .{err_buf[0..err_n]});
        }

        if (n > 0) {
            var plen = n;
            while (plen > 0 and (file_path[plen - 1] == '\n' or file_path[plen - 1] == '\r')) plen -= 1;
            file_path_len = plen;
            std.debug.print("[FileOpen] Got path: {s}\n", .{file_path[0..plen]});
            pending.store(true, .release);
        } else {
            std.debug.print("[FileOpen] No file selected (cancelled) exit={}\n", .{term});
        }
        running.store(false, .release);
    }
};

pub fn triggerFileOpen() void {
    // UIKit document picker; the import copies the file and hands it to the
    // shared player through the dropped-file mailbox (mobile/ios/bridge.m).
    if (comptime builtin.abi.isAndroid()) return @import("../mobile/host.zig").pickFile();
    if (comptime builtin.os.tag == .ios) return @extern(*const fn () callconv(.c) void, .{ .name = "opal_ios_import" })();
    if (comptime builtin.os.tag == .macos) {
        if (comptime !build_options.headless) @import("../macos/open_panel.zig").show();
        return;
    }
    if (!FileOpenState.running.load(.acquire)) {
        FileOpenState.running.store(true, .release);
        FileOpenState.thread = @import("../core/workers.zig").spawnLegacy(FileOpenState.dialogWorker, .{}) catch blk: {
            FileOpenState.running.store(false, .release);
            break :blk null;
        };
    }
}

pub fn pollFileOpen() void {
    if (comptime builtin.os.tag == .macos and !build_options.headless) {
        const selected_len = @import("../macos/open_panel.zig").take(FileOpenState.file_path[0..]);
        if (selected_len > 0) {
            FileOpenState.file_path_len = selected_len;
            FileOpenState.pending.store(true, .release);
        }
    }
    if (FileOpenState.pending.load(.acquire)) {
        if (FileOpenState.file_path_len > 0) {
            @import("onboarding.zig").finish();
            const path = FileOpenState.file_path[0..FileOpenState.file_path_len];
            const browser = @import("../services/browser.zig");
            if (@import("../services/reader_pure.zig").isLocalComicArchive(path) or browser.routeContent(path) == .torrent)
                browser.loadContent(path)
            else
                browser.playDirect(.{ .url = path });
            logs.pushLog("info", "open", "Loaded local file", false);
        }
        FileOpenState.pending.store(false, .release);
        if (comptime builtin.os.tag != .macos) if (FileOpenState.thread) |t| {
            t.join();
            FileOpenState.thread = null;
        };
    }
}

// Arms the "replace current session?" confirm on a Load-workspace row; reset
// whenever the modal is (re)opened or another row is clicked.
var ws_load_armed: ?usize = null;

pub fn renderWorkspaceModals() void {
    const workspace = @import("workspace.zig");

    // ═══════════════════════════════════════════════════════
    // SAVE WORKSPACE MODAL — one dialog language app-wide: components.dialogHeader +
    // bg_surface + radius.lg (matches the stream-key popover / sub picker).
    // ═══════════════════════════════════════════════════════
    if (state.app.ws_save_open) {
        const dialog_size = theme.fitWindowSize(.{ .w = 360, .h = 120 }, .{ .w = 230, .h = 110 });
        var win = dvui.floatingWindow(@src(), .{
            .modal = true,
            .modal_alpha = components.backdropAlpha(),
            .open_flag = &state.app.ws_save_open,
        }, components.dialogOptions(.{
            .min_size_content = dialog_size,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .corners = dvui.CornerRect.all(theme.radius.lg),
        }));
        defer win.deinit();
        components.sheet(win);
        win.dragAreaSet(components.dialogHeader("Save Workspace", &state.app.ws_save_open));

        // Fade the dialog content in (dvui floating windows have no built-in
        // open animation; AnimateWidget self-drives its repaints).
        var fade = dvui.animate(@src(), .{ .kind = .alpha, .duration = theme.motionDuration(theme.motion.fast), .easing = theme.motion.enter }, .{ .expand = .both });
        defer fade.deinit();

        // Body
        {
            var body = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = .{ .x = theme.spacing.lg, .y = theme.spacing.md, .w = theme.spacing.lg, .h = theme.spacing.md },
            });
            defer body.deinit();

            _ = dvui.label(@src(), "Workspace name:", .{}, .{
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
                .margin = .{ .x = 0, .y = 0, .w = 0, .h = theme.spacing.xs },
            });

            var te = dvui.textEntry(@src(), .{
                .text = .{ .buffer = &state.app.ws_name_input },
                .placeholder = "e.g. Evening movies",
            }, .{
                .expand = .horizontal,
                .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
                .border = dvui.Rect.all(1),
                .corners = theme.dims.rad_md,
                .padding = .{ .x = theme.spacing.sm, .y = 6, .w = theme.spacing.sm, .h = 6 },
            });
            const enter_pressed = te.enter_pressed;
            te.deinit();

            {
                var gap = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = 0, .h = 10 } });
                gap.deinit();
            }

            var btn_row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer btn_row.deinit();

            if (dvui.button(@src(), "Save", .{}, .{
                .color_fill = @import("color_compat.zig").wrap(theme.colors.accent),
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_on_accent),
                .corners = theme.dims.rad_md,
                .border = dvui.Rect.all(0),
                .padding = .{ .x = theme.spacing.lg, .y = 6, .w = theme.spacing.lg, .h = 6 },
            }) or enter_pressed) {
                const name_len = std.mem.indexOfScalar(u8, &state.app.ws_name_input, 0) orelse state.app.ws_name_input.len;
                if (name_len > 0) {
                    workspace.saveWorkspaceNamed(@import("../core/alloc.zig").allocator, state.app.ws_name_input[0..name_len]);
                    state.app.ws_save_open = false;
                }
            }

            {
                var s = dvui.box(@src(), .{}, .{ .expand = .horizontal });
                s.deinit();
            }

            if (dvui.button(@src(), "Cancel", .{}, .{
                .color_fill = @import("color_compat.zig").wrap(theme.transparent),
                .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
                .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
                .corners = theme.dims.rad_md,
                .border = dvui.Rect.all(1),
                .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
                .padding = .{ .x = theme.spacing.lg, .y = 6, .w = theme.spacing.lg, .h = 6 },
            })) {
                state.app.ws_save_open = false;
            }
        }
    }

    // ═══════════════════════════════════════════════════════
    // LOAD WORKSPACE MODAL
    // ═══════════════════════════════════════════════════════
    if (state.app.ws_load_open) {
        const dialog_size = theme.fitWindowSize(.{ .w = 360, .h = 120 }, .{ .w = 230, .h = 110 });
        var win = dvui.floatingWindow(@src(), .{
            .modal = true,
            .modal_alpha = components.backdropAlpha(),
            .open_flag = &state.app.ws_load_open,
        }, components.dialogOptions(.{
            .min_size_content = dialog_size,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .corners = dvui.CornerRect.all(theme.radius.lg),
        }));
        defer win.deinit();
        components.sheet(win);
        win.dragAreaSet(components.dialogHeader("Load Workspace", &state.app.ws_load_open));

        var fade = dvui.animate(@src(), .{ .kind = .alpha, .duration = theme.motionDuration(theme.motion.fast), .easing = theme.motion.enter }, .{ .expand = .both });
        defer fade.deinit();

        // Body
        {
            var body = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = .{ .x = theme.spacing.lg, .y = theme.spacing.md, .w = theme.spacing.lg, .h = theme.spacing.md },
            });
            defer body.deinit();

            if (state.app.ws_count == 0) {
                _ = dvui.label(@src(), "No saved workspaces yet.", .{}, .{
                    .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
                    .margin = .{ .x = 0, .y = 12, .w = 0, .h = 4 },
                    .gravity_x = 0.5,
                });
                _ = dvui.label(@src(), "Save one first with the save button.", .{}, .{
                    .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
                    .gravity_x = 0.5,
                    .margin = .{ .x = 0, .y = 0, .w = 0, .h = 12 },
                });
            } else {
                // Loading replaces the whole session (players are torn down).
                // If media is loaded, require a second confirming click on the
                // same row instead of destroying playback on a stray click.
                var session_live = false;
                for (state.app.players.items) |p| {
                    if (p.current_url_len > 0) {
                        session_live = true;
                        break;
                    }
                }
                for (0..state.app.ws_count) |wi| {
                    const name = state.app.ws_names[wi][0..state.app.ws_name_lens[wi]];
                    const armed = ws_load_armed == wi;
                    var nb: [96]u8 = undefined;
                    const row_label: []const u8 = if (armed)
                        (std.fmt.bufPrint(&nb, "Replace current session with \u{201c}{s}\u{201d}?", .{@import("../core/text.zig").safeUtf8(name)}) catch "Replace current session?")
                    else
                        @import("../core/text.zig").safeUtf8(name);
                    if (dvui.button(@src(), row_label, .{}, .{
                        .id_extra = wi,
                        .expand = .horizontal,
                        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
                        .color_text = @import("color_compat.zig").wrap(if (armed) theme.colors.danger else theme.colors.text_primary),
                        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
                        .border = dvui.Rect.all(1),
                        .corners = theme.dims.rad_md,
                        .padding = .{ .x = theme.spacing.md, .y = theme.spacing.sm, .w = theme.spacing.md, .h = theme.spacing.sm },
                        .margin = .{ .x = 0, .y = 2, .w = 0, .h = 2 },
                    })) {
                        if (!session_live or armed) {
                            ws_load_armed = null;
                            workspace.loadWorkspaceNamed(@import("../core/alloc.zig").allocator, name);
                            state.app.ws_load_open = false;
                        } else {
                            ws_load_armed = wi;
                        }
                    }
                }
            }
        }
    } else {
        ws_load_armed = null;
    }
}

test "Native global modals offline SDL pixel capture: picking the first file keeps playback through prewarm" {
    const workers = @import("../core/workers.zig");
    const browser = @import("../services/browser.zig");
    workers.init();
    defer workers.beginShutdownAndDrain(0);
    browser.clearDeferredPlayback();
    state.app.onboarded = false;
    state.app.player_prewarm_ready.store(false, .release);
    try std.testing.expectEqual(@as(usize, 0), state.app.players.items.len);

    // A cancelled picker has no selected path and leaves Welcome available.
    pollFileOpen();
    try std.testing.expect(!state.app.onboarded);
    const path = "/fixture/My first movie.mkv";
    @memcpy(FileOpenState.file_path[0..path.len], path);
    FileOpenState.file_path_len = path.len;
    FileOpenState.pending.store(true, .release);
    pollFileOpen();
    try std.testing.expect(state.app.onboarded);
    const request = browser.popDeferredPlaybackForTest() orelse return error.LostPickedFile;
    try std.testing.expectEqualStrings(path, request.url.bytes[0..request.url.len]);
    pollFileOpen();
    try std.testing.expect(browser.popDeferredPlaybackForTest() == null);
}
