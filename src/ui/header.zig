const std = @import("std");
const i18n = @import("../core/i18n.zig");
const dvui = @import("dvui");
const icons = @import("icons");
const c = @import("../core/c.zig");
const state = @import("../core/state.zig");
const logs = @import("../core/logs.zig");
const search = @import("../services/search.zig");
const transfers = @import("../services/transfers.zig");
const theme = @import("theme.zig");
const metadata_dialog = @import("metadata_dialog.zig");
const components = @import("components.zig");

pub fn handleClipboardPaste() void {
    const clip_text = dvui.clipboardText();
    if (clip_text.len == 0) return;

    if (std.mem.startsWith(u8, clip_text, "magnet:?")) {
        const searcher = @import("../services/search.zig");
        searcher.loadTorrentToPlayer(clip_text);
    } else if (@import("../services/projectjav.zig").isProjectJavUrl(clip_text)) {
        @import("../services/projectjav.zig").fetchTorrents(clip_text);
        logs.pushLog("info", "paste", "Fetching ProjectJav torrents...", false);
    } else {
        // Use smart routing to pick mpv/comic/browser
        const browser = @import("../services/browser.zig");
        browser.loadContent(clip_text[0..clip_text.len]);

        if (std.mem.startsWith(u8, clip_text, "http://") or std.mem.startsWith(u8, clip_text, "https://")) {
            logs.pushLog("info", "paste", "Routing pasted URL...", false);
        } else {
            logs.pushLog("info", "paste", "Loading file", false);
        }
    }
}

// ══════════════════════════════════════════════════════════════════
// Ephemeral header state (must live outside state.zig per constraint).
// `stream_key_open` toggles the click-to-reveal popover; the modal
// floating window closes itself on click-out via its `open_flag`.
// ══════════════════════════════════════════════════════════════════
const HeaderState = struct {
    var stream_key_open: bool = false;
};

/// Where the top-nav "Donate" button points. Single source of truth — retarget
/// the button by editing this one constant.
/// Points at the same Ko-fi page Settings › About already links to. A GitHub
/// Sponsors URL was the obvious guess, but that page may not exist — and a nav
/// button that opens a 404 is worse than no nav button.
pub const DONATE_URL = "https://ko-fi.com/debpalash";

/// Top-nav "Donate" chip: heart glyph + label, opens `DONATE_URL` in the system
/// browser. Built like `shell.navLink` (whole-row click target, hover lifts the
/// fill) so it sits flush with the rest of the nav, but it's an action, not a
/// route — no active state. Lives here so the page shell keeps a one-line call
/// site. Reuses `settings.openExternal` (the existing macOS `open` / Windows
/// `start` / `xdg-open` launcher) rather than spawning its own child process.
pub fn donateButton() void {
    const player_overlay = state.app.page_shell_enabled and state.app.router.current == .player;
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .min_size_content = .{ .w = 0, .h = 24 },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(if (player_overlay) theme.transparent else theme.colors.bg_elevated),
        .corners = dvui.CornerRect.all(theme.radius.md),
        .padding = .{ .x = theme.spacing.sm, .y = 2, .w = theme.spacing.sm, .h = 2 },
        .margin = .{ .x = 2, .y = 0, .w = 2, .h = 0 },
        // Cross-axis only: the nav is a horizontal box, so gravity_x here would
        // fight the layout and overlap its neighbours.
        .gravity_y = 0.5,
    });
    defer row.deinit();

    var hovered = false;
    const activated = dvui.clicked(row.data(), .{ .hovered = &hovered });
    if (hovered) row.data().options.color_fill = @import("color_compat.zig").wrap(if (player_overlay) theme.playerGlass(42) else theme.colors.bg_hover);
    row.drawBackground();

    dvui.icon(@src(), "Donate", icons.tvg.lucide.heart, .{}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.danger),
        .min_size_content = theme.iconSize(.sm),
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = theme.spacing.xs, .h = 0 },
    });
    _ = dvui.label(@src(), "{s}", .{i18n.t(.header_donate)}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .gravity_y = 0.5,
    });

    if (activated) {
        @import("settings.zig").openExternal(DONATE_URL);
    }
}

/// Shell-facing accessors — the stream-key chip/popover logic lives here, but
/// the page shell (default UI) never renders the legacy header, so it needs a
/// way to reach the popover from its overflow menu.
pub fn hasStreamToken() bool {
    return activeStreamToken() != null;
}
pub fn toggleStreamKeyPopover() void {
    HeaderState.stream_key_open = !HeaderState.stream_key_open;
}
pub fn renderStreamKeyPopoverIfOpen() void {
    if (HeaderState.stream_key_open) renderStreamKeyPopover();
}

// Tracks URL-input focus across frames so the outer box can show the accent
// focus ring (resting = hairline). One-frame lag, matching components.searchInput.
const UrlInputState = struct {
    var had_focus: bool = false;
};

/// Truncate a URL-ish string into a stack buffer using `first8…last8`
/// when it's longer than the limit. Keeps magnet hashes and HTTP paths
/// from leaking the middle (which is where IDs/tokens often live).
fn truncMiddle(out: []u8, src: []const u8, max_chars: usize) []const u8 {
    if (src.len <= max_chars) {
        const n = @min(src.len, out.len);
        @memcpy(out[0..n], src[0..n]);
        return out[0..n];
    }
    const head: usize = 8;
    const tail: usize = 8;
    const ellipsis = "…";
    var idx: usize = 0;
    const h = @min(head, out.len);
    @memcpy(out[idx..][0..h], src[0..h]);
    idx += h;
    if (idx + ellipsis.len <= out.len) {
        @memcpy(out[idx..][0..ellipsis.len], ellipsis);
        idx += ellipsis.len;
    }
    const t = @min(tail, out.len - idx);
    if (src.len >= t) {
        @memcpy(out[idx..][0..t], src[src.len - t ..]);
        idx += t;
    }
    return out[0..idx];
}

/// Compute the active player's stream token (16 hex chars) or null.
fn activeStreamToken() ?[]const u8 {
    if (state.app.players.items.len == 0) return null;
    if (state.app.active_player_idx >= state.app.players.items.len) return null;
    const p = state.app.players.items[state.app.active_player_idx];
    if (!p.proxy_handle.isValid()) return null;
    return p.proxy_handle.token[0..];
}

pub fn renderHeader() void {
    // Outer toolbar — fixed 38px height (IINA-compact), single source of
    // horizontal padding.
    var header_hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .border = .{ .x = 0, .y = 0, .w = 0, .h = 1 },
        .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
        .min_size_content = .{ .w = 0, .h = 38 },
        .max_size_content = .{ .w = 99999, .h = 38 },
    });
    defer header_hbox.deinit();

    // ════════════════════════════════════════
    // ZONE 1 — Left: logo + title
    // ════════════════════════════════════════
    {
        var left = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_y = 0.5,
            .padding = .{ .x = 0, .y = 0, .w = theme.spacing.md, .h = 0 },
        });
        defer left.deinit();

        // Logo / brand mark — the Opal gem (shared embed with shell.zig).
        _ = dvui.image(@src(), .{
            .source = .{ .imageFile = .{ .bytes = @embedFile("opal_logo_64.png"), .name = "opal-brand" } },
        }, .{
            .gravity_y = 0.5,
            .min_size_content = theme.iconSize(.sm),
            .max_size_content = .{ .w = 16, .h = 16 },
            .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
        });

        // Title: now-playing basename, secondary by default; primary
        // when media is active (the closest stand-in for "premium" we have).
        renderTitleLabel();

        // Logo + title hold no controls, so the cluster is the window's drag
        // handle (SDL hit-test, titlebar_hit_pure) on every desktop OS.
        @import("titlebar.zig").setHeaderDragRect(left.data().borderRectScale().r);
    }

    // ════════════════════════════════════════
    // ZONE 2 — Center: primary actions
    //   add/remove screen, file-open, workspace save/load,
    //   url paste/drop input
    // ════════════════════════════════════════
    {
        var center = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .gravity_y = 0.5,
            .padding = .{ .x = 0, .y = 0, .w = theme.spacing.md, .h = 0 },
        });
        defer center.deinit();

        // Screen mgmt cluster (Add/Remove screen) retired — single-media mode.

        spacerSm(@src());
        {
            const ui = @import("ui.zig");
            ui.pollFileOpen();
            if (components.iconButton(@src(), icons.tvg.lucide.@"folder-open", i18n.t(.header_open_file), false)) {
                ui.triggerFileOpen();
            }
        }

        spacerSm(@src());
        if (components.iconButton(@src(), icons.tvg.lucide.save, i18n.t(.header_save_workspace), state.app.ws_save_open)) {
            state.app.ws_save_open = !state.app.ws_save_open;
            state.app.ws_load_open = false;
            if (state.app.ws_save_open) {
                @memset(&state.app.ws_name_input, 0);
            }
        }
        spacerSm(@src());
        if (components.iconButton(@src(), icons.tvg.lucide.upload, i18n.t(.header_load_workspace), state.app.ws_load_open)) {
            const workspace = @import("workspace.zig");
            workspace.scanWorkspaces();
            state.app.ws_load_open = !state.app.ws_load_open;
            state.app.ws_save_open = false;
        }

        // URL input — expands to fill remaining width when not docked in the grid.
        {
            var pad = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = theme.spacing.sm, .h = 0 } });
            pad.deinit();
        }
        if (!shouldUrlInputBeInGrid()) {
            renderUrlInput(false);
        } else {
            var sp = dvui.box(@src(), .{}, .{ .expand = .horizontal });
            sp.deinit();
        }
    }

    // ════════════════════════════════════════
    // ZONE 3 — Right: feature toggles + stream-key chip + chrome
    // ════════════════════════════════════════
    {
        var right = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_y = 0.5,
        });
        defer right.deinit();

        // Feature toggles cluster.
        if (components.iconButton(@src(), icons.tvg.lucide.link, i18n.t(.header_sync_playback), state.app.seek_sync)) {
            state.app.seek_sync = !state.app.seek_sync;
            state.markConfigDirty();
        }
        spacerSm(@src());
        if (components.iconButton(@src(), icons.tvg.lucide.cpu, i18n.t(.header_hwdec), state.app.hwdec_enabled)) {
            state.app.hwdec_enabled = !state.app.hwdec_enabled;
            state.markConfigDirty();
            const hw_val = if (state.app.hwdec_enabled) "auto" else "no";
            for (state.app.players.items) |p| {
                var hw_cmd: [64]u8 = undefined;
                if (@import("opal-fmt").bufPrintZ(&hw_cmd, "set hwdec {s}", .{hw_val})) |cmd| {
                    _ = c.mpv.mpv_command_string(p.mpv_ctx, cmd.ptr);
                } else |_| {}
            }
        }
        spacerSm(@src());
        renderWebUiButton();
        spacerSm(@src());
        if (components.iconButton(@src(), icons.tvg.lucide.@"eye-off", i18n.t(.header_incognito), state.app.incognito_mode)) {
            state.app.incognito_mode = !state.app.incognito_mode;
            if (state.app.incognito_mode) {
                state.showToast(i18n.t(.header_incognito_on));
            } else {
                state.showToast(i18n.t(.header_incognito_off));
            }
        }

        // Zone gap before chrome cluster.
        {
            var gap = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = theme.spacing.lg, .h = 0 } });
            gap.deinit();
        }

        // Stream-key chip — single button; on click toggles a click-to-reveal popover.
        if (activeStreamToken() != null) {
            if (components.iconButton(@src(), icons.tvg.lucide.key, "Stream Key (reveal)", HeaderState.stream_key_open)) {
                HeaderState.stream_key_open = !HeaderState.stream_key_open;
            }
            spacerSm(@src());
        }

        // Drawer toggle.
        const drawer_icon = if (state.app.drawer_open)
            icons.tvg.lucide.@"panel-right-close"
        else
            icons.tvg.lucide.@"panel-right-open";
        if (components.iconButton(@src(), drawer_icon, i18n.t(.header_toggle_drawer), state.app.drawer_open)) {
            state.app.drawer_open = !state.app.drawer_open;
        }

        // Cheatsheet / info popover toggle.
        spacerSm(@src());
        if (components.iconButton(@src(), icons.tvg.lucide.info, i18n.t(.header_shortcuts), state.app.cheatsheet_open)) {
            state.app.cheatsheet_open = !state.app.cheatsheet_open;
        }

        // Voice / conversation mode.
        spacerSm(@src());
        renderVoiceButton();

        // Theme cycler.
        spacerSm(@src());
        if (components.iconButton(@src(), icons.tvg.lucide.palette, i18n.t(.header_cycle_theme), false)) {
            theme.cycleTheme();
            state.showToast(theme.presetName(theme.active_preset));
        }

        // Settings.
        spacerSm(@src());
        const settings_active = state.app.drawer_open and state.app.drawer_tab == .Settings;
        if (components.iconButton(@src(), icons.tvg.lucide.settings, i18n.t(.nav_settings), settings_active)) {
            if (settings_active) {
                state.app.drawer_open = false;
            } else {
                state.app.drawer_open = true;
                state.app.drawer_tab = .Settings;
            }
        }
    }

    // ════════════════════════════════════════
    // STREAM-KEY POPOVER (modal floating window — closes on click-out via dvui).
    // ════════════════════════════════════════
    if (HeaderState.stream_key_open) renderStreamKeyPopover();
}

/// 8px horizontal gap — between buttons within a single zone.
/// Caller passes @src() so each spacer gets a unique widget id (dvui would
/// otherwise complain about duplicate IDs since this function is called many
/// times from one parent).
fn spacerSm(src: std.builtin.SourceLocation) void {
    var s = dvui.box(src, .{}, .{ .min_size_content = .{ .w = theme.spacing.sm, .h = 0 } });
    s.deinit();
}

/// Now-playing basename: secondary by default, primary when media loaded.
fn renderTitleLabel() void {
    var clean_buf: [80]u8 = undefined;
    var clean_len: usize = 0;
    var media_loaded = false;

    if (state.app.players.items.len > 0 and state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        media_loaded = p.current_url_len > 0 or p.texture != null;
        if (p.current_url_len > 0 and p.current_url_len <= 2048) {
            const raw_path = p.current_url[0..p.current_url_len];
            var safe_path_buf: [2048]u8 = undefined;
            const full_path = @import("../player/watch_history_pure.zig").persistedTarget(raw_path, &safe_path_buf).identity;
            var basename: []const u8 = full_path;
            if (std.mem.lastIndexOfScalar(u8, full_path, '/')) |slash| {
                basename = full_path[slash + 1 ..];
            } else if (std.mem.lastIndexOfScalar(u8, full_path, '\\')) |bslash| {
                basename = full_path[bslash + 1 ..];
            }
            // For http(s):// or magnet: URLs, prefer middle-truncated full URL
            // over basename (which is often the same hash or 'stream').
            const looks_like_url =
                std.mem.startsWith(u8, full_path, "magnet:") or
                std.mem.startsWith(u8, full_path, "http://") or
                std.mem.startsWith(u8, full_path, "https://");
            if (looks_like_url and basename.len > 32) {
                const t = truncMiddle(&clean_buf, full_path, 28);
                clean_len = t.len;
            } else {
                // Strip extension (last dot if extension <= 5 chars).
                var name_end: usize = basename.len;
                {
                    var last_dot: ?usize = null;
                    for (basename, 0..) |bch, bci| {
                        if (bch == '.') last_dot = bci;
                    }
                    if (last_dot) |dot| {
                        if (basename.len - dot <= 6) name_end = dot;
                    }
                }
                // Replace dots/underscores with spaces, collapse repeats.
                for (basename[0..name_end]) |bch| {
                    if (clean_len >= clean_buf.len - 4) break;
                    const out_ch: u8 = if (bch == '.' or bch == '_') ' ' else bch;
                    if (out_ch == ' ' and clean_len > 0 and clean_buf[clean_len - 1] == ' ') continue;
                    clean_buf[clean_len] = out_ch;
                    clean_len += 1;
                }
                while (clean_len > 0 and clean_buf[clean_len - 1] == ' ') clean_len -= 1;
            }
        }
    }

    if (clean_len == 0) {
        _ = dvui.label(@src(), "Opal", .{}, .{
            .gravity_y = 0.5,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        });
        return;
    }

    // Truncate display to ~60 chars + ellipsis.
    const max_display: usize = 60;
    var name_buf: [80]u8 = undefined;
    const truncated = clean_len > max_display;
    // Byte-boundary cut can split a multi-byte codepoint — trim to a valid
    // UTF-8 boundary before dvui measures it.
    const display_slice = @import("../core/text.zig").safeUtf8(clean_buf[0..@min(clean_len, max_display)]);
    const written: []const u8 = if (truncated)
        (std.fmt.bufPrint(&name_buf, "{s}…", .{display_slice}) catch display_slice)
    else
        (std.fmt.bufPrint(&name_buf, "{s}", .{display_slice}) catch display_slice);
    _ = dvui.label(@src(), "{s}", .{written}, .{
        .gravity_y = 0.5,
        .color_text = @import("color_compat.zig").wrap(if (media_loaded) theme.colors.text_primary else theme.colors.text_secondary),
        .margin = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    });
}

/// Web UI toggle. Same switch as Settings › Web Remote Control (both drive
/// `state.app.web_remote_enabled`, so they stay in sync and it persists), with
/// one extra: turning it ON also opens http://127.0.0.1:41595 in the browser.
///
/// The open is deferred across frames rather than fired inline. `remote.start()`
/// only *spawns* the server thread — the socket is bound a moment later inside
/// serverLoop — so launching the browser immediately races the listen() and can
/// land on a refused connection. We poll `isListening()` each frame and bail
/// after a bounded number of frames so a failed bind can't arm this forever.
///
/// Public because the default UI is the page shell (`shell.zig`), not this
/// legacy header — `renderHeader` only runs when `page_shell_enabled` is off.
/// shell.zig calls this from its right-side action cluster the same way it
/// reuses `donateButton` / `hasStreamToken`, so one definition serves both.
pub fn renderWebUiButton() void {
    const remote = @import("../services/remote.zig");
    const remote_url = @import("../services/remote_url_pure.zig");
    const settings = @import("settings.zig");

    const S = struct {
        /// Frames left to wait for the listening socket. ~2s at 60fps.
        var open_pending: u16 = 0;
        const open_wait_frames: u16 = 120;
    };

    if (S.open_pending > 0) {
        if (remote.isListening()) {
            S.open_pending = 0;
            var url_buf: [160]u8 = undefined;
            var setup: [remote.SETUP_TOKEN_HEX_LEN]u8 = undefined;
            const url = if (remote.setupToken(&setup))
                remote_url.webUiSetupUrl(remote.port, &setup, &url_buf)
            else
                remote_url.webUiUrl(remote.port, &url_buf);
            if (url) |open_url| settings.openExternal(open_url);
        } else {
            S.open_pending -= 1;
            // Keep frames coming while waiting; an idle UI would otherwise stop
            // repainting and never notice the socket came up.
            dvui.refresh(null, @src(), null);
        }
    }

    const on = state.app.web_remote_enabled;
    var tip_buf: [96]u8 = undefined;
    // lanIp() shells out to `ipconfig` on its first call. Only pay for it once
    // the server is on, so the header's first frame stays free.
    const tip = remote_url.webUiTooltip(on, if (on) remote.lanIp() else "", remote.port, &tip_buf);

    const clicked = if (state.app.page_shell_enabled and state.app.router.current == .player)
        components.iconButtonOverlay(@src(), icons.tvg.lucide.globe, tip, on, true)
    else
        components.iconButton(@src(), icons.tvg.lucide.globe, tip, on);
    if (clicked) {
        state.app.web_remote_enabled = !on;
        state.markConfigDirty(); // persisted as web_remote — survives restarts
        if (state.app.web_remote_enabled) {
            remote.start();
            S.open_pending = S.open_wait_frames;
            state.showToast("Web UI starting on :41595");
        } else {
            S.open_pending = 0;
            remote.stop();
            state.showToast("Web UI stopped");
        }
    }
}

/// Voice / conversation mode button — phase-aware color override on top
/// of the standard iconButton hover/active treatment.
fn renderVoiceButton() void {
    const voice = @import("../services/ai_voice.zig");
    const voice_icon = if (voice.conv_phase == .speaking)
        icons.tvg.lucide.@"volume-2"
    else if (voice.conv_phase == .listening or voice.is_recording.load(.acquire))
        icons.tvg.lucide.mic
    else
        icons.tvg.lucide.headphones;

    if (components.iconButton(@src(), voice_icon, "Voice / conversation mode", voice.conversation_active.load(.acquire))) {
        voice.toggleConversation();
    }
}

/// Stream-key reveal popover.  Renders a small modal floating window with
/// the 16-hex token + Copy button.  Closes on click-out via `open_flag`.
fn renderStreamKeyPopover() void {
    const dialog_size = theme.fitWindowSize(.{ .w = 320, .h = 130 }, .{ .w = 230, .h = 110 });
    var win = dvui.floatingWindow(@src(), .{
        .modal = true,
        .modal_alpha = components.backdropAlpha(),
        .open_flag = &HeaderState.stream_key_open,
    }, components.dialogOptions(.{
        .min_size_content = dialog_size,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        .corners = dvui.CornerRect.all(theme.radius.lg),
    }));
    defer win.deinit();
    components.sheet(win);

    win.dragAreaSet(components.dialogHeader("Stream Key", &HeaderState.stream_key_open));

    var body = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .padding = .{ .x = theme.spacing.lg, .y = theme.spacing.md, .w = theme.spacing.lg, .h = theme.spacing.md },
    });
    defer body.deinit();

    // textLayout (wraps) — a single dvui.label never wraps, so this ~150-char
    // sentence either stretched the popover to full text width or clipped.
    {
        var tl = dvui.textLayout(@src(), .{}, .{
            .background = false,
            .max_size_content = dvui.Options.MaxSize.width(320),
            .margin = .{ .x = 0, .y = 0, .w = 0, .h = theme.spacing.sm },
            .padding = dvui.Rect.all(0),
        });
        tl.addText("Per-stream auth token for this player's local HTTP proxy. Treat it like a password — anyone with this key can read the active stream.", .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        });
        tl.deinit();
    }

    const token_slice = activeStreamToken() orelse {
        _ = dvui.label(@src(), "No active stream.", .{}, .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        });
        return;
    };

    // Token row: distinguished by fill-tier alone (no border).
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .corners = dvui.CornerRect.all(theme.radius.md),
        .padding = .{ .x = theme.spacing.md, .y = theme.spacing.sm, .w = theme.spacing.sm, .h = theme.spacing.sm },
    });
    defer row.deinit();

    _ = dvui.label(@src(), "{s}", .{token_slice}, .{
        .gravity_y = 0.5,
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
    });
    {
        var sp = dvui.box(@src(), .{}, .{ .expand = .horizontal });
        sp.deinit();
    }

    if (components.iconButton(@src(), icons.tvg.lucide.copy, "Copy to clipboard", false)) {
        dvui.clipboardTextSet(token_slice);
        state.showToast("Stream key copied");
    }
}

pub fn shouldUrlInputBeInGrid() bool {
    if (state.app.players.items.len == 0) return true;
    if (state.app.active_player_idx >= state.app.players.items.len) return true;
    const p = state.app.players.items[state.app.active_player_idx];
    if (p.provider != .mpv) return false;
    if (p.is_loading) return false;
    if (p.current_torrent_id >= 0) return false;
    if (p.texture != null) return false;
    return true;
}

pub fn renderUrlInput(is_large: bool) void {
    const transparent = theme.transparent;

    // Resting = hairline; focus = accent ring. Lags one frame (matches the
    // foundation's components.searchInput convention).
    const has_focus = UrlInputState.had_focus;

    var box_opts = dvui.Options{
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .corners = dvui.CornerRect.all(theme.radius.md),
        .border = dvui.Rect.all(1),
        .color_border = @import("color_compat.zig").wrap(if (has_focus) theme.colors.accent else theme.colors.border_subtle),
        .padding = .{ .x = 2, .y = 1, .w = 2, .h = 1 },
        .margin = .{ .x = 1, .y = 0, .w = 1, .h = 0 },
    };
    if (is_large) {
        const large_size = theme.fitWindowSize(.{ .w = 480, .h = 56 }, .{ .w = 220, .h = 56 });
        box_opts.min_size_content = large_size;
        box_opts.max_size_content = dvui.Options.MaxSize.size(large_size);
        box_opts.padding = .{ .x = 10, .y = 6, .w = 8, .h = 6 };
        box_opts.margin = .{ .x = 0, .y = 10, .w = 0, .h = 0 };
        box_opts.gravity_x = 0.5;
    } else {
        box_opts.expand = .horizontal;
    }

    var url_bar = dvui.box(@src(), .{ .dir = .horizontal }, box_opts);
    defer url_bar.deinit();

    var te_opts = dvui.Options{
        .expand = .both,
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_border = @import("color_compat.zig").wrap(transparent),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .color_text_press = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .background = false,
        .border = dvui.Rect.all(0),
        .corners = dvui.CornerRect.all(0),
        .padding = if (is_large) .{ .x = 10, .y = 12, .w = 6, .h = 12 } else .{ .x = 6, .y = 3, .w = 4, .h = 3 },
        .gravity_y = 0.5,
    };
    if (!is_large) {
        te_opts.min_size_content = .{ .w = 200, .h = 18 };
    }

    var te = dvui.textEntry(@src(), .{ .text = .{ .buffer = &state.app.magnet_buf }, .placeholder = if (is_large) i18n.t(.header_input_placeholder) else i18n.t(.header_input_placeholder_short) }, te_opts);
    const enter_pressed = te.enter_pressed;
    if (dvui.focusedWidgetIdInCurrentSubwindow()) |fid| {
        UrlInputState.had_focus = te.data().id == fid;
    } else {
        UrlInputState.had_focus = false;
    }
    te.deinit();

    // Inline memory-mode (Taste Receipts) toggle — flips search.memory_mode.
    // When on, an omnibox submit routes the text to search.memorySearch (a
    // conversational "?"-style taste lookup) instead of the normal media/AI
    // routing. Accent glyph when active; quiet tertiary when off.
    {
        const mem_on = search.memory_mode;
        var mem_wd: dvui.WidgetData = undefined;
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.brain, .{}, .{}, .{
            .data_out = &mem_wd,
            .gravity_y = 0.5,
            .color_text = @import("color_compat.zig").wrap(if (mem_on) theme.colors.accent else theme.colors.text_tertiary),
            .color_fill = @import("color_compat.zig").wrap(transparent),
            .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
            .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .border = dvui.Rect.all(0),
            .padding = dvui.Rect.all(theme.spacing.xs),
            .min_size_content = .{ .w = 18, .h = 18 },
        })) {
            search.memory_mode = !search.memory_mode;
        }
        if (!is_large) components.tip(@src(), mem_wd, "Taste search (ask your memory)");
    }

    // Inline play button
    var play_wd: dvui.WidgetData = undefined;
    const clicked_load = dvui.buttonIcon(@src(), "", icons.tvg.lucide.play, .{}, .{}, .{
        .data_out = &play_wd,
        .gravity_y = 0.5,
        .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .border = dvui.Rect.all(0),
        .padding = dvui.Rect.all(theme.spacing.xs),
    });
    if (!is_large) components.tip(@src(), play_wd, "Load URL / magnet");

    // Inline paste button
    var paste_wd: dvui.WidgetData = undefined;
    if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"clipboard-paste", .{}, .{}, .{
        .data_out = &paste_wd,
        .gravity_y = 0.5,
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .border = dvui.Rect.all(0),
        .padding = dvui.Rect.all(theme.spacing.xs),
    })) {
        handleClipboardPaste();
    }
    if (!is_large) components.tip(@src(), paste_wd, i18n.t(.header_paste));

    renderChatVoiceButtons(!is_large);

    // Handle Enter / Play click
    if (clicked_load or enter_pressed) submitInput();
}

pub fn renderChatVoiceButtons(show_tips: bool) void {
    const transparent = theme.transparent;
    const voice = @import("../services/ai_voice.zig");
    const ai_chat_mod = @import("../services/ai_chat.zig");
    const mic_color: dvui.Color = if (voice.is_recording.load(.acquire))
        theme.colors.danger
    else
        theme.colors.text_tertiary;
    var mic_wd: dvui.WidgetData = undefined;
    if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.mic, .{}, .{}, .{
        .data_out = &mic_wd,
        .gravity_y = 0.5,
        .color_text = @import("color_compat.zig").wrap(mic_color),
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .border = dvui.Rect.all(0),
        .padding = dvui.Rect.all(theme.spacing.xs),
        .min_size_content = .{ .w = 18, .h = 18 },
    })) {
        @import("../core/logs.zig").pushLog("info", "mic", "button clicked", false);
        voice.toggleMicRecording();
    }
    if (show_tips) components.tip(@src(), mic_wd, "Mic / push-to-talk");

    // Emergency stop when anything is active
    const is_active = voice.conversation_active.load(.acquire) or voice.is_recording.load(.acquire) or voice.is_speaking.load(.acquire) or ai_chat_mod.is_generating.load(.acquire);
    if (is_active) {
        var stop_wd: dvui.WidgetData = undefined;
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.square, .{}, .{}, .{
            .data_out = &stop_wd,
            .gravity_y = 0.5,
            .color_text = @import("color_compat.zig").wrap(theme.colors.danger),
            .color_fill = @import("color_compat.zig").wrap(transparent),
            .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
            .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .border = dvui.Rect.all(0),
            .padding = dvui.Rect.all(theme.spacing.xs),
        })) {
            ai_chat_mod.stopAll();
        }
        if (show_tips) components.tip(@src(), stop_wd, i18n.t(.common_stop));
    }
}

/// Process the current input buffer (`state.app.magnet_buf`) through the same
/// adaptive intent contract as the page-shell omnibox: open media/addresses,
/// search plain text, use `?` for memory, and `>`/a trailing question mark for
/// the assistant. Clears the buffer when consumed.
pub fn submitInput() void {
    {
        const len = std.mem.indexOfScalar(u8, &state.app.magnet_buf, 0) orelse state.app.magnet_buf.len;
        if (len > 0) {
            const text = state.app.magnet_buf[0..len];

            // Memory-mode (Taste Receipts): a conversational "?"-style lookup
            // over the user's taste memory that fans seed titles into the
            // existing multi-source search. Takes priority over the normal
            // media/AI routing; the buffer is consumed either way.
            if (search.memory_mode) {
                search.memorySearch(text);
                @memset(&state.app.magnet_buf, 0);
                state.navigateToTabNow(.Search);
                return;
            }

            const browser_pure = @import("../services/browser_pure.zig");
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            switch (browser_pure.classifyOmnibox(trimmed)) {
                .empty => return,
                .memory => {
                    search.memorySearch(std.mem.trim(u8, trimmed[1..], " \t"));
                    @memset(&state.app.magnet_buf, 0);
                    state.navigateToTabNow(.Search);
                    return;
                },
                .assistant => {
                    // Ask Opal (the user's coding agent) takes it when switched on and installed;
                    // otherwise the local assistant below does. Never both.
                    if (@import("../services/ask.zig").tryRoute(trimmed)) {
                        @memset(&state.app.magnet_buf, 0);
                        return;
                    }
                    const prompt = if (trimmed[0] == '>') std.mem.trim(u8, trimmed[1..], " \t") else trimmed;
                    const ai_chat = @import("../services/ai_chat.zig");
                    const copy_len = @min(prompt.len, ai_chat.input_buf.len - 1);
                    @memset(&ai_chat.input_buf, 0);
                    @memcpy(ai_chat.input_buf[0..copy_len], prompt[0..copy_len]);
                    ai_chat.input_len = copy_len;
                    if (copy_len > 0) ai_chat.trySendMessage();
                    @memset(&state.app.magnet_buf, 0);
                    return;
                },
                .search => {
                    const searched_current = @import("../services/browser.zig").searchCurrentBrowse(trimmed);
                    if (!searched_current) {
                        search.submitQuery(trimmed);
                        state.navigateToTabNow(.Search);
                    }
                    @memset(&state.app.magnet_buf, 0);
                    return;
                },
                .open => {},
            }

            // [2049] not [2048]: when the dvui text entry is filled to exactly 2048
            // bytes it leaves NO null terminator, so len can be 2048 and writing the
            // terminator at null_term_uri[len] would be one past a [2048] buffer.
            var null_term_uri: [2049]u8 = undefined;
            @memcpy(null_term_uri[0..trimmed.len], trimmed);
            null_term_uri[trimmed.len] = 0;

            if (@import("../services/projectjav.zig").isProjectJavUrl(null_term_uri[0..trimmed.len])) {
                @import("../services/projectjav.zig").fetchTorrents(null_term_uri[0..trimmed.len]);
                @memset(&state.app.magnet_buf, 0);
                state.showToast("Fetching torrents…");
                return;
            }

            var normalized_buf: [2048]u8 = undefined;
            const normalized = browser_pure.resolveOpenTarget(null_term_uri[0..trimmed.len], &normalized_buf);
            var target_buf: [2048]u8 = undefined;
            const target_len = @min(normalized.len, target_buf.len);
            @memcpy(target_buf[0..target_len], normalized[0..target_len]);
            @memset(&state.app.magnet_buf, 0);
            state.showToast(switch (browser_pure.routeContent(target_buf[0..target_len])) {
                .mpv => "Preparing playback…",
                .comic_viewer => "Opening reader…",
                .torrent => "Opening torrent…",
                .web => "Opening in Web…",
            });
            @import("../services/browser.zig").loadContent(target_buf[0..target_len]);
        }
    }
}

/// Slim tab strip below the header — only rendered when 2+ players exist.
pub fn renderTabBar() void {
    if (state.app.players.items.len < 2) return;

    var tab_bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .border = .{ .x = 0, .y = 0, .w = 0, .h = 1 },
        .padding = .{ .x = theme.spacing.xs, .y = 0, .w = theme.spacing.xs, .h = 0 },
    });
    defer tab_bar.deinit();

    for (state.app.players.items, 0..) |p, i| {
        const is_active = i == state.app.active_player_idx;

        // Extract cleaned name from URL
        var tab_label: []const u8 = "Empty";
        var clean_buf: [40]u8 = undefined;
        var clean_len: usize = 0;

        if (p.current_url_len > 0 and p.current_url_len <= 2048) {
            const raw = p.current_url[0..p.current_url_len];
            var safe_buf: [2048]u8 = undefined;
            const full = @import("../player/watch_history_pure.zig").persistedTarget(raw, &safe_buf).identity;
            var basename: []const u8 = full;
            if (std.mem.lastIndexOfScalar(u8, full, '/')) |sl| {
                basename = full[sl + 1 ..];
            }
            // Strip extension
            var name_end: usize = basename.len;
            {
                var ld: ?usize = null;
                for (basename, 0..) |bch, bi| {
                    if (bch == '.') ld = bi;
                }
                if (ld) |d| {
                    if (basename.len - d <= 6) name_end = d;
                }
            }
            // Replace dots/underscores
            for (basename[0..@min(name_end, clean_buf.len)]) |bch| {
                if (clean_len >= clean_buf.len - 1) break;
                const out: u8 = if (bch == '.' or bch == '_') ' ' else bch;
                if (out == ' ' and clean_len > 0 and clean_buf[clean_len - 1] == ' ') continue;
                clean_buf[clean_len] = out;
                clean_len += 1;
            }
            while (clean_len > 0 and clean_buf[clean_len - 1] == ' ') clean_len -= 1;
            if (clean_len > 0) {
                // Truncate to ~25 chars
                tab_label = @import("../core/text.zig").safeUtf8(clean_buf[0..@min(clean_len, 25)]);
            }
        }

        // Tab button — active = accent TEXT only (no fill, no underline box).
        const transparent = theme.transparent;
        if (dvui.button(@src(), tab_label, .{}, .{
            .id_extra = i,
            .color_fill = @import("color_compat.zig").wrap(transparent),
            .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
            .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .color_text = @import("color_compat.zig").wrap(if (is_active) theme.colors.accent else theme.colors.text_tertiary),
            .color_border = @import("color_compat.zig").wrap(transparent),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .padding = .{ .x = theme.spacing.md, .y = theme.spacing.xs, .w = theme.spacing.md, .h = theme.spacing.xs },
            .margin = .{ .x = 1, .y = 0, .w = 1, .h = 0 },
        })) {
            state.app.active_player_idx = i;
        }
    }
}
