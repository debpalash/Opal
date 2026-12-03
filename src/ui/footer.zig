const std = @import("std");
const i18n = @import("../core/i18n.zig");
const dvui = @import("dvui");
const icons = @import("icons");
// Pure (io-free, dvui-free) player-bar logic — clock formatting, scrub
// geometry, transport state. Unit-tested in footer_pure.zig; the bar routes
// through it so the tested logic is the shipped logic.
const footer_pure = @import("footer_pure.zig");
const c = @import("../core/c.zig");
const state = @import("../core/state.zig");
const player = @import("../player/player.zig");
const stream_gate = @import("../player/stream_gate.zig");
const logs = @import("../core/logs.zig");
const search = @import("../services/search.zig");
const transfers = @import("../services/transfers.zig");
const skip_segments = @import("../services/skip_segments.zig");
const skip_policy = @import("../services/skip_policy_pure.zig");
const theme = @import("theme.zig");
const metadata_dialog = @import("metadata_dialog.zig");
const components = @import("components.zig");
const pickers = @import("pickers.zig");

// ── Local module state ──
// Toggle between elapsed-and-total ("00:42/01:30") and elapsed-and-remaining
// ("00:42/-00:48") display. Survives across frames; cycled by clicking the
// time label.
var time_show_remaining: bool = false;

// Active toolbar dropdown — only one open at a time. We use stable id values
// derived from the picker kind. -1 = none.
pub const PickerKind = enum(i32) { none = -1, chapter = 0, aspect = 1, audio = 2, sub = 3, lang = 4, playlist = 5, ar = 6, subs = 7, audio_device = 8, quality = 9, more = 10 };
// NOTE: `.subs` (the Find-Subtitles panel) is NOT driven by `open_picker` —
// its open state is `state.app.sub_picker_open`, which auto-search and the
// keyless engine also set. It has a PickerKind purely so its chip records an
// anchor rect and the panel can drop up from it like every other control.
/// pub so input.zig's staged-Escape chain can peel an open picker popover
/// (audio/sub/chapter/aspect/lang/playlist) before touching bigger surfaces.
pub var open_picker: PickerKind = .none;
/// Last frame's bar fit (and width) so the More menu lists only the transport
/// controls the bar shed. Defaults show everything (mobile has no bar).
var more_menu_bar_fit: footer_pure.BarLayout = footer_pure.barLayout(0);
var more_menu_bar_pt: f32 = 0;
/// More menu content height measured last frame — sizes the panel to fit.
var more_menu_content_h: f32 = 1000;
pub const MediaLayoutForTest = struct {
    menu_count: usize = 0,
    youtube_quality: dvui.Rect.Physical = .{},
    menu: [32]dvui.Rect.Physical = @splat(.{}),
    dock_close: dvui.Rect.Physical = .{},
    dock_play: dvui.Rect.Physical = .{},
    player_close: dvui.Rect.Physical = .{},
    torrent: [4]dvui.Rect.Physical = @splat(.{}),
};
var media_layout_for_test: MediaLayoutForTest = .{};
pub fn mediaLayoutForTest() MediaLayoutForTest {
    if (!@import("builtin").is_test) @compileError("Media layout capture is test-only");
    var snapshot = media_layout_for_test;
    snapshot.player_close = close_button_rect;
    return snapshot;
}

/// On-screen rect of each picker's chip, in dvui NATURAL units, recorded as the
/// chip is laid out. The drop-up panels anchor to this: they float ABOVE their
/// chip with no backdrop, so they need to know where the chip actually landed.
/// Indexed by @intFromEnum(PickerKind); .none (-1) has no slot.
pub var picker_anchor: [11]dvui.Rect.Natural = @as([11]dvui.Rect.Natural, @splat(.{}));

pub fn anchorFor(kind: PickerKind) dvui.Rect.Natural {
    const i = @backingInt(kind);
    if (i < 0 or i >= picker_anchor.len) return .{};
    const a = picker_anchor[@intCast(i)];
    const r = footer_pure.anchorAboveScrub(.{ .x = a.x, .y = a.y, .w = a.w, .h = a.h }, scrub_row_top);
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

/// Top of the desktop scrub row (natural units), so drop-ups open above the
/// clocks instead of covering the total-time label. Null until drawn.
var scrub_row_top: ?f32 = null;

fn recordAnchor(kind: PickerKind, r: dvui.Rect.Physical) void {
    const i = @backingInt(kind);
    if (i < 0 or i >= picker_anchor.len) return;
    picker_anchor[@intCast(i)] = r.toNatural();
    // Language and online search share the CC trigger. Keep their drop-ups
    // attached while a window resize or fullscreen switch moves that trigger.
    if (kind == .sub) {
        picker_anchor[@intCast(@backingInt(PickerKind.lang))] = r.toNatural();
        picker_anchor[@intCast(@backingInt(PickerKind.subs))] = r.toNatural();
    }
    // Secondary panels share More after their menu item disappears. Refresh
    // those anchors each frame, without moving panels opened from CC.
    if (kind == .more) {
        for ([_]PickerKind{ .aspect, .chapter, .audio_device, .playlist }) |secondary| {
            picker_anchor[@intCast(@backingInt(secondary))] = r.toNatural();
        }
    }
}

// Persist the close-button screen rect across frames so we can hover-test it
// before the button is rendered (one frame of lag is acceptable for hover).
var close_button_rect: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

// Physical rect of the in-player control panel, captured each frame it draws.
// grid.zig uses it to keep video-cell click handling (pause toggle / cell
// select) out of the control-bar band — those buttons render AFTER the grid,
// so the grid can't rely on `handled` flags to avoid double-firing.
var scrubber_wheel_rect: dvui.Rect.Physical = .{};
var control_panel_rect: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

/// True when a physical mouse point lies within the control panel captured
/// last frame (one frame of lag — fine for click exclusion).
pub fn mouseInControlPanel(p: dvui.Point.Physical) bool {
    const r = control_panel_rect;
    return p.x >= r.x and p.x <= r.x + r.w and p.y >= r.y and p.y <= r.y + r.h;
}

/// True while any in-player picker popover is open — main.zig holds the
/// control overlay visible so a popover can't outlive its anchor bar.
pub fn pickerOpen() bool {
    return open_picker != .none or state.app.sub_picker_open;
}

/// Close every player control popover, including the online subtitle finder
/// whose open flag lives in AppState because its workers outlive this module.
pub fn closePickers() void {
    open_picker = .none;
    pickers.clearPlaylistSnapshot();
    state.app.sub_picker_open = false;
}

/// All footer picker chips share one open slot.
fn togglePicker(kind: PickerKind) void {
    const from_overflow = open_picker == .more;
    const was_open = open_picker == kind and !state.app.sub_picker_open;
    closePickers();
    if (!was_open) {
        if (from_overflow and kind != .more) {
            // Hidden secondary chips inherit the persistent overflow trigger.
            if (kind != .audio and kind != .sub and kind != .quality) picker_anchor[@intCast(@backingInt(kind))] = anchorFor(.more);
        }
        open_picker = kind;
    }
}

// ── Helpers ──

/// Pretty-format a duration in seconds as H:MM:SS or M:SS (when under 1h).
///
/// Routed through footer_pure so the shipped clock IS the tested clock. The
/// short form no longer zero-pads minutes ("0:42", not "00:42") — that is the
/// convention every mainstream player uses, and it is covered by the boundary
/// tests in footer_pure (59s → 0:59, 3599s → 59:59, 3600s → 1:00:00).
fn formatHmsBuf(buf: []u8, sec: u32) []const u8 {
    return footer_pure.formatTime(buf, sec);
}

/// Returns true when the mouse is over the given screen rect this frame.
fn mouseOverRect(rect: dvui.Rect.Physical) bool {
    return state.app.last_mouse_x >= rect.x and state.app.last_mouse_x <= rect.x + rect.w and state.app.last_mouse_y >= rect.y and state.app.last_mouse_y <= rect.y + rect.h;
}

// Player chrome uses fixed neutral ink and a dark translucent surface. Theme
// text colors can be intentionally warm/dim, which is attractive on app
// panels but loses contrast when the backdrop is a bright moving frame.
const player_text = theme.player_text;
const player_text_muted = theme.player_text_muted;

fn playerControlFill(active: bool) dvui.Color {
    return theme.playerGlass(if (active) 218 else 174);
}

fn playerControlHover() dvui.Color {
    return theme.playerGlass(230);
}

/// Player transport icons stay visually bare over the video. Render the SVG
/// eight times in near-black at one physical pixel offsets, then once in its
/// foreground color. This produces a real glyph outline without rectangular
/// button tiles and remains readable over both white and black frames.
fn playerButtonIcon(
    src: std.builtin.SourceLocation,
    name: []const u8,
    tvg_bytes: []const u8,
    init_opts: dvui.ButtonWidget.InitOptions,
    icon_opts: dvui.IconRenderOptions,
    opts: dvui.Options,
) bool {
    const defaults = dvui.Options{ .padding = dvui.Rect.all(4), .label = .{ .text = name } };
    var bare_opts = opts;
    bare_opts.color_fill = @import("color_compat.zig").wrap(theme.transparent);
    bare_opts.color_fill_press = @import("color_compat.zig").wrap(playerControlHover());
    var bw: dvui.ButtonWidget = undefined;
    bw.init(src, init_opts, defaults.override(bare_opts));
    bw.processEvents();
    bw.drawBackground();

    const rs = bw.data().contentRectScale();
    const side = @min(rs.r.w, rs.r.h);
    const base = dvui.Rect.Physical{
        .x = rs.r.x + (rs.r.w - side) * 0.5,
        .y = rs.r.y + (rs.r.h - side) * 0.5,
        .w = side,
        .h = side,
    };
    const outline = theme.player_icon_outline;
    const step = @max(@as(f32, 1), rs.s);
    const offsets = [_]dvui.Point{
        .{ .x = -step, .y = -step }, .{ .x = 0, .y = -step },   .{ .x = step, .y = -step },
        .{ .x = -step, .y = 0 },     .{ .x = step, .y = 0 },    .{ .x = -step, .y = step },
        .{ .x = 0, .y = step },      .{ .x = step, .y = step },
    };
    for (offsets) |off| {
        var outlined_rs = rs;
        outlined_rs.r = base;
        outlined_rs.r.x += off.x;
        outlined_rs.r.y += off.y;
        dvui.renderIcon(name, tvg_bytes, outlined_rs, .{ .colormod = outline }, icon_opts) catch {};
    }
    var icon_rs = rs;
    icon_rs.r = base;
    dvui.renderIcon(name, tvg_bytes, icon_rs, .{ .colormod = if (opts.color_text) |value| value.toColor() else player_text }, icon_opts) catch {};

    const clicked = bw.clicked();
    bw.drawFocus();
    bw.deinit();
    return clicked;
}

pub fn aspectDropdownMenu(ctx: *c.mpv.mpv_handle, id_extra: usize) void {
    const aspect_c = c.mpv.mpv_get_property_string(ctx, "video-aspect-override");
    defer if (aspect_c != null) c.mpv.mpv_free(@ptrCast(aspect_c));

    const aspect_val = if (aspect_c != null) std.mem.span(aspect_c) else "-1";
    var current_ar: []const u8 = "Auto";
    if (std.mem.eql(u8, aspect_val, "16:9") or std.mem.startsWith(u8, aspect_val, "1.77")) current_ar = "16:9";
    if (std.mem.eql(u8, aspect_val, "4:3") or std.mem.startsWith(u8, aspect_val, "1.33")) current_ar = "4:3";
    if (std.mem.eql(u8, aspect_val, "21:9") or std.mem.startsWith(u8, aspect_val, "2.33")) current_ar = "21:9";

    var btn_lbl: [32]u8 = undefined;
    const label = @import("opal-fmt").bufPrintZ(&btn_lbl, "{s}", .{current_ar}) catch "AR";

    if (dvui.menuItemLabel(@src(), label, .{ .submenu = true }, .{ .id_extra = id_extra, .gravity_y = 0.5, .color_fill = @import("color_compat.zig").wrap(theme.transparent), .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary) })) |r| {
        var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
        defer fw.deinit();
        var menu = dvui.menu(@src(), .vertical, .{ .background = true, .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface), .border = dvui.Rect.all(1), .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle) });
        defer menu.deinit();

        const modes = [_][]const u8{ "-1", "16:9", "4:3", "21:9" };
        const mode_labels = [_][]const u8{ "Auto", "16:9", "4:3", "21:9" };

        for (modes, 0..) |mode, k| {
            if (dvui.menuItemLabel(@src(), mode_labels[k], .{}, .{ .id_extra = k, .expand = .horizontal, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary) })) |_| {
                var set_cmd_buf: [64]u8 = undefined;
                if (@import("opal-fmt").bufPrintZ(&set_cmd_buf, "set video-aspect-override \"{s}\"", .{mode})) |cmd| {
                    _ = c.mpv.mpv_command_string(ctx, cmd.ptr);
                } else |_| {}
            }
        }
    }
}

pub fn trackDropdownMenu(ctx: *c.mpv.mpv_handle, track_type: []const u8) void {
    var count: i64 = 0;
    _ = c.mpv.mpv_get_property(ctx, "track-list/count", c.mpv.MPV_FORMAT_INT64, &count);

    var active_title: []const u8 = "None";
    var active_buf: [32]u8 = undefined;

    for (0..@as(usize, @intCast(@max(@as(i64, 0), count)))) |i| {
        var qtype_buf: [64]u8 = undefined;
        const type_query = @import("opal-fmt").bufPrintZ(&qtype_buf, "track-list/{d}/type", .{i}) catch continue;
        const t_type_c = c.mpv.mpv_get_property_string(ctx, type_query.ptr);
        if (t_type_c != null) {
            defer c.mpv.mpv_free(@ptrCast(t_type_c));
            if (std.mem.eql(u8, std.mem.span(t_type_c), track_type)) {
                var qsel_buf: [64]u8 = undefined;
                const sel_query = @import("opal-fmt").bufPrintZ(&qsel_buf, "track-list/{d}/selected", .{i}) catch continue;
                const sel_c = c.mpv.mpv_get_property_string(ctx, sel_query.ptr);
                if (sel_c != null) {
                    defer c.mpv.mpv_free(@ptrCast(sel_c));
                    if (std.mem.eql(u8, std.mem.span(sel_c), "yes")) {
                        var qlang_buf: [64]u8 = undefined;
                        const lang_q = @import("opal-fmt").bufPrintZ(&qlang_buf, "track-list/{d}/lang", .{i}) catch continue;
                        const lang_c = c.mpv.mpv_get_property_string(ctx, lang_q.ptr);
                        if (lang_c != null) {
                            defer c.mpv.mpv_free(@ptrCast(lang_c));
                            active_title = std.fmt.bufPrint(&active_buf, "{s}", .{std.mem.span(lang_c)}) catch "Err";
                        } else {
                            var qtitle_buf: [64]u8 = undefined;
                            const title_q = @import("opal-fmt").bufPrintZ(&qtitle_buf, "track-list/{d}/title", .{i}) catch continue;
                            const title_c = c.mpv.mpv_get_property_string(ctx, title_q.ptr);
                            if (title_c != null) {
                                defer c.mpv.mpv_free(@ptrCast(title_c));
                                active_title = std.fmt.bufPrint(&active_buf, "{s}", .{std.mem.span(title_c)}) catch "Err";
                            }
                        }
                    }
                }
            }
        }
    }

    var btn_lbl: [80]u8 = undefined;
    const is_aud = std.mem.eql(u8, track_type, "audio");
    const label = @import("opal-fmt").bufPrintZ(&btn_lbl, "{s}", .{active_title}) catch "Trax";
    const kind_id: usize = if (is_aud) 1 else 2;

    // mpv track lang/title is untrusted metadata — validate before dvui.
    if (dvui.menuItemLabel(@src(), @import("../core/text.zig").safeUtf8(label), .{ .submenu = true }, .{ .id_extra = kind_id, .gravity_y = 0.5, .color_fill = @import("color_compat.zig").wrap(theme.transparent), .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary) })) |r| {
        var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
        defer fw.deinit();
        var menu = dvui.menu(@src(), .vertical, .{ .background = true, .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface), .border = dvui.Rect.all(1), .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle) });
        defer menu.deinit();

        for (0..@as(usize, @intCast(@max(@as(i64, 0), count)))) |i| {
            var qtype_buf: [64]u8 = undefined;
            const type_query = @import("opal-fmt").bufPrintZ(&qtype_buf, "track-list/{d}/type", .{i}) catch continue;
            const t_type_c = c.mpv.mpv_get_property_string(ctx, type_query.ptr);
            if (t_type_c != null) {
                defer c.mpv.mpv_free(@ptrCast(t_type_c));
                if (std.mem.eql(u8, std.mem.span(t_type_c), track_type)) {
                    var t_id: i64 = 0;
                    var qid_buf: [64]u8 = undefined;
                    const id_query = @import("opal-fmt").bufPrintZ(&qid_buf, "track-list/{d}/id", .{i}) catch continue;
                    _ = c.mpv.mpv_get_property(ctx, id_query.ptr, c.mpv.MPV_FORMAT_INT64, &t_id);

                    var row_name: []const u8 = "Unknown Track";
                    var name_buf: [64]u8 = undefined;

                    var qlang_buf: [64]u8 = undefined;
                    const lang_q = @import("opal-fmt").bufPrintZ(&qlang_buf, "track-list/{d}/lang", .{i}) catch continue;
                    const lang_c = c.mpv.mpv_get_property_string(ctx, lang_q.ptr);

                    if (lang_c != null) {
                        defer c.mpv.mpv_free(@ptrCast(lang_c));
                        row_name = std.fmt.bufPrint(&name_buf, "{s}", .{std.mem.span(lang_c)}) catch "Err";
                    } else {
                        var qtitle_buf: [64]u8 = undefined;
                        const title_q = @import("opal-fmt").bufPrintZ(&qtitle_buf, "track-list/{d}/title", .{i}) catch continue;
                        const title_c = c.mpv.mpv_get_property_string(ctx, title_q.ptr);
                        if (title_c != null) {
                            defer c.mpv.mpv_free(@ptrCast(title_c));
                            row_name = std.fmt.bufPrint(&name_buf, "{s}", .{std.mem.span(title_c)}) catch "Err";
                        } else {
                            row_name = std.fmt.bufPrint(&name_buf, "Track #{d}", .{i}) catch "Err";
                        }
                    }

                    if (dvui.menuItemLabel(@src(), @import("../core/text.zig").safeUtf8(row_name), .{}, .{ .id_extra = i, .expand = .horizontal, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary) })) |_| {
                        var set_cmd_buf: [64]u8 = undefined;
                        const prop = if (is_aud) "aid" else "sid";
                        if (@import("opal-fmt").bufPrintZ(&set_cmd_buf, "set {s} {d}", .{ prop, t_id })) |cmd| {
                            _ = c.mpv.mpv_command_string(ctx, cmd.ptr);
                        } else |_| {}
                        // Picking a track cancels a deliberate "no audio" intent.
                        if (is_aud) {
                            for (state.app.players.items) |p| {
                                if (p.mpv_ctx == ctx) p.audio_off_intent = false;
                            }
                        }
                    }
                }
            }
        }
    }
}

pub fn playlistDropdownMenu(p: *player.MediaPlayer) void {
    if (p.current_torrent_id < 0) return;

    const file_count = c.mpv.torrent_get_file_count(state.torrentSession(), p.current_torrent_id);
    if (file_count <= 1) return;

    if (dvui.menuItemLabel(@src(), "Files", .{ .submenu = true }, .{ .id_extra = 99, .gravity_y = 0.5, .color_fill = @import("color_compat.zig").wrap(theme.transparent), .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary) })) |r| {
        var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
        defer fw.deinit();
        var menu = dvui.menu(@src(), .vertical, .{ .background = true, .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface), .border = dvui.Rect.all(1), .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle) });
        defer menu.deinit();

        for (0..@as(usize, @intCast(@max(@as(c_int, 0), file_count)))) |i| {
            var name_buf: [256]u8 = undefined;
            c.mpv.torrent_get_file_name(state.torrentSession(), p.current_torrent_id, @intCast(i), &name_buf, 256);

            const size = c.mpv.torrent_get_file_size(state.torrentSession(), p.current_torrent_id, @intCast(i));
            const size_mb = @as(f64, @floatFromInt(size)) / 1024.0 / 1024.0;

            var lbl_buf: [300]u8 = undefined;
            const label = @import("opal-fmt").bufPrintZ(&lbl_buf, "{s} ({d:.1} MB)", .{ std.mem.sliceTo(&name_buf, 0), size_mb }) catch "File";

            if (dvui.menuItemLabel(@src(), label, .{}, .{
                .id_extra = i,
                .expand = .horizontal,
                .color_text = @import("color_compat.zig").wrap(if (p.selected_file_idx == @as(i32, @intCast(i))) theme.colors.accent else theme.colors.text_primary),
            })) |_| {
                if (p.selected_file_idx != @as(i32, @intCast(i))) {
                    // Stop current playback immediately
                    _ = c.mpv.mpv_command_string(p.mpv_ctx, "stop");

                    // Deprioritize old file, prioritize new one
                    const old_idx = p.selected_file_idx;
                    if (old_idx >= 0 and old_idx < file_count) {
                        c.mpv.torrent_set_file_priority(state.torrentSession(), p.current_torrent_id, old_idx, 0);
                    }
                    p.selected_file_idx = @as(i32, @intCast(i));
                    // 7 = "play this now", the same priority the auto-pick path
                    // uses. It is also the only value that clears ready_flag so
                    // apply_streaming_window re-runs for the new file; at 4 the
                    // file got no streaming window and started slowly.
                    c.mpv.torrent_set_file_priority(state.torrentSession(), p.current_torrent_id, @intCast(i), 7);
                    // Gates are keyed by (torrent, file) — release the old one so
                    // repeated episode switching can't fill the 16-slot table and
                    // make isReady() degrade to "ready" with nothing buffered.
                    stream_gate.reset(p.current_torrent_id);
                    p.torrent_is_ready = false; // Re-trigger load poll
                }
            }
        }
    }
}

pub fn subLanguageDropdown() void {
    const current_lang = state.app.sub_lang_buf[0..state.app.sub_lang_len];
    var btn_lbl: [16]u8 = undefined;
    const label = @import("opal-fmt").bufPrintZ(&btn_lbl, "{s}", .{current_lang}) catch "lang";

    if (dvui.menuItemLabel(@src(), label, .{ .submenu = true }, .{ .id_extra = 300, .gravity_y = 0.5, .color_fill = @import("color_compat.zig").wrap(theme.transparent), .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary) })) |r| {
        var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
        defer fw.deinit();
        var menu = dvui.menu(@src(), .vertical, .{ .background = true, .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface), .border = dvui.Rect.all(1), .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle) });
        defer menu.deinit();

        const langs = [_][]const u8{ "eng", "spa", "fre", "ger", "por", "ita", "dut", "pol", "rus", "chi", "jpn", "kor", "ara", "hin", "tur" };
        const lang_names = [_][]const u8{ "English", "Spanish", "French", "German", "Portuguese", "Italian", "Dutch", "Polish", "Russian", "Chinese", "Japanese", "Korean", "Arabic", "Hindi", "Turkish" };

        for (langs, 0..) |l, k| {
            if (dvui.menuItemLabel(@src(), lang_names[k], .{}, .{ .id_extra = k, .expand = .horizontal, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary) })) |_| {
                @memcpy(state.app.sub_lang_buf[0..l.len], l);
                state.app.sub_lang_len = l.len;
                // Language changed — re-run the current subtitle search with it.
                @import("../player/subtitles.zig").refire(&state.app.sub_engine);
            }
        }
    }
}

/// Small source/language chip — pill outline, small font, quiet color.
fn subChip(text: []const u8, id_extra: usize) void {
    var f = dvui.themeGet().font_body;
    f.size = theme.font_size.small;
    var chip = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        .border = dvui.Rect.all(1),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .corners = dvui.CornerRect.all(theme.radius.pill),
        .padding = .{ .x = theme.spacing.sm, .y = 1, .w = theme.spacing.sm, .h = 1 },
        .margin = .{ .x = theme.spacing.xs, .y = 0, .w = 0, .h = 0 },
        .gravity_y = 0.5,
    });
    defer chip.deinit();
    _ = dvui.label(@src(), "{s}", .{text}, .{
        .id_extra = id_extra,
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .font = f,
        .gravity_y = 0.5,
    });
}

/// Inline spinner + status label row (ai_chat catalog-rail pattern). Keeps its
/// own repaint chain alive via dvui.refresh.
fn subStatusRow(text: []const u8, id_extra: usize) void {
    var lrow = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .margin = .{ .x = 0, .y = theme.spacing.xs, .w = 0, .h = theme.spacing.xs },
    });
    defer lrow.deinit();
    dvui.spinner(@src(), .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
        .min_size_content = .{ .w = 12, .h = 12 },
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
    });
    _ = dvui.label(@src(), "{s}", .{text}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        .gravity_y = 0.5,
    });
    dvui.refresh(null, @src(), null);
}

/// Quick-access subtitle finder. The footer chip opens this modal AND kicks a
/// keyless search (rest.opensubtitles.org + Gestdown/Addic7ed) immediately —
/// no account needed. When an opensubtitles.com API key is configured, its
/// results are appended under their own section.
pub fn renderSubPicker() void {
    if (!state.app.sub_picker_open) return;
    const subs = @import("../services/subtitles.zig"); // keyed: opensubtitles.com
    const engine_mod = @import("../player/subtitles.zig"); // keyless engine
    const engine = &state.app.sub_engine;
    const auto_subs = @import("../services/auto_subs.zig");
    const auto_sub_status = auto_subs.statusSnapshot();
    const text_mod = @import("../core/text.zig");
    const has_key = state.app.opensub_api_key_len > 0;

    // Same backdrop-less drop-up as the controls to its left — anchored above its
    // own chip, no scrim dimming the video you're picking subtitles FOR.
    var win = pickers.beginDropUp(@src(), .subs, 600, 460, &state.app.sub_picker_open);
    defer win.deinit();

    pickers.dropUpTitle(@src(), icons.tvg.lucide.search, "Find subtitles");

    var pad = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .padding = .{ .x = theme.spacing.md, .y = theme.spacing.sm, .w = theme.spacing.md, .h = theme.spacing.sm },
    });
    defer pad.deinit();

    const engine_busy = engine.state == .searching or engine.state == .downloading;

    // ── Search row: free-text query + one accent action ──
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .margin = .{ .x = 0, .y = theme.spacing.xs, .w = 0, .h = theme.spacing.xs },
        });
        defer row.deinit();

        var te = dvui.textEntry(@src(), .{
            .text = .{ .buffer = &state.app.sub_search_buf },
            .placeholder = "Search a title — e.g. The Boys S01E01",
        }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 200, .h = 20 },
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
            .color_text = @import("color_compat.zig").wrap(player_text),
            .border = dvui.Rect.all(1),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .gravity_y = 0.5,
        });
        const enter = te.enter_pressed;
        te.deinit();

        // Primary action — the single accent affordance in this view.
        const go = dvui.button(@src(), if (engine_busy) "Searching…" else "Search", .{}, .{
            .color_fill = @import("color_compat.zig").wrap(theme.colors.accent),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_on_accent),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .padding = .{ .x = theme.spacing.md, .y = theme.spacing.xs, .w = theme.spacing.md, .h = theme.spacing.xs },
            .gravity_y = 0.5,
            .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
        });
        if ((go or enter) and !engine_busy) {
            const q_len = std.mem.indexOfScalar(u8, &state.app.sub_search_buf, 0) orelse 0;
            const lang = if (state.app.sub_lang_len > 0) state.app.sub_lang_buf[0..state.app.sub_lang_len] else "en";
            if (q_len > 0) {
                engine_mod.searchQuery(engine, state.app.sub_search_buf[0..q_len]);
                if (has_key and !subs.is_searching.load(.acquire)) subs.searchByQuery(state.app.sub_search_buf[0..q_len], lang);
            } else {
                engine_mod.searchFromActivePlayer(engine);
                if (has_key and !subs.is_searching.load(.acquire)) subs.autoSearchFromPlayer(false);
            }
        }

        // Re-detect from the playing file — quiet secondary.
        if (dvui.button(@src(), "Auto", .{}, .{
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .padding = .{ .x = theme.spacing.md, .y = theme.spacing.xs, .w = theme.spacing.md, .h = theme.spacing.xs },
            .gravity_y = 0.5,
            .margin = .{ .x = theme.spacing.xs, .y = 0, .w = 0, .h = 0 },
        })) {
            if (!engine_busy) {
                engine_mod.searchFromActivePlayer(engine);
                if (has_key and !subs.is_searching.load(.acquire)) subs.autoSearchFromPlayer(false);
            }
        }

        // Whisper generation — last resort, quiet.
        const gen_label = if (auto_subs.in_progress.load(.acquire)) "Generating…" else "Whisper";
        var gen_wd: dvui.WidgetData = undefined;
        if (dvui.button(@src(), gen_label, .{}, .{
            .data_out = &gen_wd,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .padding = .{ .x = theme.spacing.md, .y = theme.spacing.xs, .w = theme.spacing.md, .h = theme.spacing.xs },
            .gravity_y = 0.5,
            .margin = .{ .x = theme.spacing.xs, .y = 0, .w = 0, .h = 0 },
        })) {
            if (!auto_subs.in_progress.load(.acquire)) auto_subs.transcribeCurrent();
        }
        components.tip(@src(), gen_wd, "Transcribe the audio locally (whisper)");
    }

    // ── Babel: live captions + translate the active track ──
    @import("babel_ui.zig").pickerRow();

    // ── Context line: active query + search language ──
    {
        var meta = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .margin = .{ .x = 0, .y = 0, .w = 0, .h = theme.spacing.xs },
        });
        defer meta.deinit();
        if (engine.query_len > 0) {
            var q_buf: [160]u8 = undefined;
            const q_show = text_mod.safeUtf8Buf(engine.query_buf[0..@min(engine.query_len, 120)], &q_buf);
            var lbl_buf: [176]u8 = undefined;
            const lbl = std.fmt.bufPrint(&lbl_buf, "Looking for: {s}", .{q_show}) catch "Looking for subtitles";
            _ = dvui.label(@src(), "{s}", .{lbl}, .{
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
                .gravity_y = 0.5,
            });
        }
        {
            var sp = dvui.box(@src(), .{}, .{ .expand = .horizontal });
            sp.deinit();
        }
        const lang = if (state.app.sub_lang_len > 0) state.app.sub_lang_buf[0..state.app.sub_lang_len] else "eng";
        var lang_buf: [24]u8 = undefined;
        const lang_lbl = std.fmt.bufPrint(&lang_buf, "Language: {s}", .{lang}) catch "Language";
        _ = dvui.label(@src(), "{s}", .{lang_lbl}, .{
            .id_extra = 57001,
            .color_text = @import("color_compat.zig").wrap(player_text_muted),
            .gravity_y = 0.5,
        });
    }

    // ── Live status while any worker runs ── (worker states have no UI wake
    // of their own — the spinner row's refresh keeps the modal repainting.)
    if (engine.state == .searching) {
        subStatusRow("Scouring OpenSubtitles and Addic7ed…", 57010);
    } else if (engine.state == .downloading) {
        subStatusRow("Downloading subtitle…", 57011);
    } else if (subs.is_searching.load(.acquire) or subs.is_downloading.load(.acquire)) {
        subStatusRow("Checking opensubtitles.com…", 57012);
    } else if (auto_subs.in_progress.load(.acquire)) {
        subStatusRow("Transcribing with whisper…", 57013);
    }

    if (auto_sub_status.len > 0 and !auto_subs.in_progress.load(.acquire)) {
        _ = dvui.label(@src(), "{s}", .{auto_sub_status.text[0..auto_sub_status.len]}, .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .margin = .{ .x = 0, .y = theme.spacing.xs, .w = 0, .h = theme.spacing.xs },
        });
    }

    const keyed_count = if (has_key) subs.result_count else 0;
    const any_busy = engine_busy or subs.is_searching.load(.acquire) or auto_subs.in_progress.load(.acquire);

    // ── Empty state ──
    if (engine.result_count == 0 and keyed_count == 0 and !any_busy) {
        if (engine.state == .failed) {
            components.emptyState(icons.tvg.lucide.captions, "Nothing surfaced", "Try a shorter title, or switch the search language from the globe chip.");
        } else {
            components.emptyState(icons.tvg.lucide.captions, "Search the open providers", "No account needed — results come straight from OpenSubtitles and Addic7ed.");
        }
        if (!has_key) {
            _ = dvui.label(@src(), "Add an OpenSubtitles.com key in Settings › Subtitles for more results.", .{}, .{
                .id_extra = 57020,
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
                .gravity_x = 0.5,
            });
        }
        return;
    }

    // ── Results ──
    var scroll = dvui.scrollArea(@src(), .{}, .{
        .expand = .both,
        .background = false,
    });
    defer scroll.deinit();

    // Keyless results — full experience, no key required.
    if (engine.result_count > 0) {
        components.sectionHeader("Open providers");
        for (0..engine.result_count) |ri| {
            const r = &engine.results[ri];
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = ri + 58000,
                .expand = .horizontal,
                .background = true,
                .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .corners = dvui.CornerRect.all(theme.radius.md),
                .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
                .margin = .{ .x = 0, .y = 2, .w = 0, .h = 0 },
            });
            defer row.deinit();

            // Name — untrusted + worker-written; validate a snapshot so an
            // invalid/mid-codepoint byte can't panic dvui.
            var nm_buf: [160]u8 = undefined;
            _ = dvui.label(@src(), "{s}", .{text_mod.safeUtf8Buf(r.movie_name[0..@min(r.movie_name_len, 120)], &nm_buf)}, .{
                .id_extra = ri + 58100,
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                .gravity_y = 0.5,
                .expand = .horizontal,
            });

            if (r.lang_len > 0) {
                var fl_buf: [16]u8 = undefined;
                subChip(text_mod.safeUtf8Buf(r.lang[0..r.lang_len], &fl_buf), ri + 58200);
            }
            subChip(engine_mod.sourceName(r.source), ri + 58300);

            if (engine.loaded_idx == @as(i32, @intCast(ri))) {
                _ = dvui.icon(@src(), "sub-loaded", icons.tvg.lucide.check, .{}, .{
                    .id_extra = ri + 58450,
                    .color_text = @import("color_compat.zig").wrap(theme.colors.success),
                    .min_size_content = theme.iconSize(.xs),
                    .gravity_y = 0.5,
                    .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 2, .h = 0 },
                });
                _ = dvui.label(@src(), "Loaded", .{}, .{
                    .id_extra = ri + 58400,
                    .color_text = @import("color_compat.zig").wrap(theme.colors.success),
                    .gravity_y = 0.5,
                    .margin = .{ .x = 0, .y = 0, .w = theme.spacing.xs, .h = 0 },
                });
            } else if (engine.state == .downloading and engine.selected_idx == ri) {
                dvui.spinner(@src(), .{
                    .id_extra = ri + 58400,
                    .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
                    .min_size_content = .{ .w = 12, .h = 12 },
                    .gravity_y = 0.5,
                    .margin = .{ .x = theme.spacing.sm, .y = 0, .w = theme.spacing.xs, .h = 0 },
                });
            } else {
                if (dvui.button(@src(), "Download", .{}, .{
                    .id_extra = ri + 58500,
                    .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
                    .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                    .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
                    .corners = dvui.CornerRect.all(theme.radius.sm),
                    .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
                    .gravity_y = 0.5,
                    .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
                })) {
                    engine_mod.downloadIndex(engine, ri);
                }
            }
        }
    }

    // Keyed results — appended under their own section when a key exists.
    if (has_key) {
        if (subs.result_count > 0 or subs.search_error_len > 0) {
            components.sectionHeader("OpenSubtitles.com");
        }
        if (subs.search_error_len > 0 and subs.result_count == 0 and !subs.is_searching.load(.acquire)) {
            var err_buf: [128]u8 = undefined;
            _ = dvui.label(@src(), "{s}", .{text_mod.safeUtf8Buf(subs.search_error[0..subs.search_error_len], &err_buf)}, .{
                .id_extra = 57030,
                .color_text = @import("color_compat.zig").wrap(theme.colors.warning),
                .margin = .{ .x = 0, .y = theme.spacing.xs, .w = 0, .h = theme.spacing.xs },
            });
        }
        for (0..subs.result_count) |ri| {
            const r = &subs.results[ri];
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = ri + 59000,
                .expand = .horizontal,
                .background = true,
                .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .corners = dvui.CornerRect.all(theme.radius.md),
                .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
                .margin = .{ .x = 0, .y = 2, .w = 0, .h = 0 },
            });
            defer row.deinit();

            if (r.release_len > 0) {
                var rel_buf: [128]u8 = undefined;
                _ = dvui.label(@src(), "{s}", .{text_mod.safeUtf8Buf(r.release[0..@min(r.release_len, 70)], &rel_buf)}, .{
                    .id_extra = ri + 59100,
                    .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                    .gravity_y = 0.5,
                    .expand = .horizontal,
                });
            } else {
                var sp = dvui.box(@src(), .{}, .{ .id_extra = ri + 59150, .expand = .horizontal });
                sp.deinit();
            }
            if (r.download_count > 0) {
                var dc_buf: [16]u8 = undefined;
                const dc_str = std.fmt.bufPrint(&dc_buf, "{d}", .{r.download_count}) catch "";
                _ = dvui.icon(@src(), "dl-ic", icons.tvg.lucide.@"arrow-down", .{}, .{
                    .id_extra = ri + 59200,
                    .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
                    .min_size_content = theme.iconSize(.xs),
                    .max_size_content = .{ .w = 12, .h = 12 },
                    .gravity_y = 0.5,
                });
                _ = dvui.label(@src(), "{s}", .{dc_str}, .{
                    .id_extra = ri + 59300,
                    .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
                    .gravity_y = 0.5,
                    .margin = .{ .x = 0, .y = 0, .w = theme.spacing.xs, .h = 0 },
                });
            }
            if (r.hearing_impaired) {
                _ = dvui.label(@src(), "CC", .{}, .{
                    .id_extra = ri + 59400,
                    .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
                    .gravity_y = 0.5,
                    .margin = .{ .x = 0, .y = 0, .w = theme.spacing.xs, .h = 0 },
                });
            }
            if (r.lang_len > 0) {
                var fl_buf: [16]u8 = undefined;
                subChip(text_mod.safeUtf8Buf(r.language[0..r.lang_len], &fl_buf), ri + 59500);
            }
            subChip("OS.com", ri + 59600);
            if (dvui.button(@src(), if (subs.is_downloading.load(.acquire)) "…" else "Download", .{}, .{
                .id_extra = ri + 59700,
                .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
                .gravity_y = 0.5,
                .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
            })) {
                if (!subs.is_downloading.load(.acquire) and r.file_id > 0) {
                    subs.downloadSubtitle(r.file_id);
                }
            }
        }
    } else {
        // Quiet upsell — one line, never blocks the keyless flow.
        _ = dvui.label(@src(), "Add an OpenSubtitles.com key in Settings › Subtitles for more results.", .{}, .{
            .id_extra = 57040,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
            .margin = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = 0 },
        });
    }
}

// ── Scrubber renderer ──
// Stacked layers from bottom to top:
//   1. Base track    (4px tall, `bg_elevated`)
//   2. Buffered fill (4px, `accent_dim`) — torrent download coverage
//   3. Played fill   (4px, `accent_primary`) — overlays buffered
//   4. Chapter pips  (2px wide, `text_tertiary`) — only when has_metadata
//   5. Hover knob    (8px circle, `accent_primary`) — appears on hover;
//      track expands to 6px on hover.
/// Cutout insets (px, natural) that the mobile bar pads its content by while
/// its background still spans the full width. Set by the mobile frame.
pub var mobile_side_inset: @import("mobile_layout_pure.zig").Insets = .{};

fn mobileBarButton(src: std.builtin.SourceLocation, id: usize, icon: []const u8, active: bool, tooltip: []const u8, kind: PickerKind) bool {
    const ml = @import("mobile_layout_pure.zig");
    var wd: dvui.WidgetData = undefined;
    const hit = playerButtonIcon(src, "mobile-bar", icon, .{}, .{}, .{
        .id_extra = id,
        .data_out = &wd,
        .color_fill = @import("color_compat.zig").wrap(playerControlFill(active)),
        .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
        .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
        .color_text = @import("color_compat.zig").wrap(if (active) theme.colors.accent else player_text),
        .border = dvui.Rect.all(0),
        .corners = dvui.CornerRect.all(theme.radius.sm),
        .gravity_y = 0.5,
        // Outer margin 0: dvui's default button margin (4) overflowed the
        // fixed-height row and pushed the icons ~4pt below the labels/track.
        .margin = dvui.Rect.all(0),
        .label = .{ .text = tooltip },
        .padding = dvui.Rect.all(ml.BAR_ICON_PAD),
        .min_size_content = .{ .w = ml.BAR_ICON, .h = ml.BAR_ICON },
        .max_size_content = .{ .w = ml.BAR_ICON, .h = ml.BAR_ICON },
    });
    if (kind != .none) recordAnchor(kind, wd.borderRectScale().r);
    components.tip(@src(), wd, tooltip);
    return hit;
}

/// Compact mobile transport: a single full-width row. Everything else
/// (fullscreen, picture, seek +/-10s, aspect, chapters, close...) stays behind
/// the more (ellipsis) popover.
fn renderMobileBar(active_p: *player.MediaPlayer, toggle_icon: []const u8, percent_pos: f64, time_pos: f64, duration: f64, now_ms: i64) void {
    const ml = @import("mobile_layout_pure.zig");
    const inset = mobile_side_inset;
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = ml.BAR_HEIGHT },
        .max_size_content = .{ .w = 0, .h = ml.BAR_HEIGHT },
        .padding = .{ .x = inset.left, .y = 0, .w = inset.right, .h = 0 },
    });
    defer row.deinit();

    if (mobileBarButton(@src(), 1, toggle_icon, false, "Play/Pause", .none)) active_p.togglePause();
    renderScrubber(active_p, percent_pos, time_pos, duration, now_ms);
    var aud_buf: [32]u8 = undefined;
    const aud = currentTrackChipText(active_p.mpv_ctx, "audio", &aud_buf);
    if (mobileBarButton(@src(), 2, icons.tvg.lucide.music, aud.active, "Audio track", .audio)) togglePicker(.audio);
    var sub_buf: [32]u8 = undefined;
    const sub = currentTrackChipText(active_p.mpv_ctx, "sub", &sub_buf);
    if (mobileBarButton(@src(), 3, icons.tvg.lucide.captions, sub.active, "Subtitles", .sub)) togglePicker(.sub);
    if (mobileBarButton(@src(), 4, icons.tvg.lucide.@"ellipsis-vertical", open_picker == .more, "Playback options", .more)) togglePicker(.more);
}

/// Touch seek over the full-height band (>= 44pt hit area). dvui.slider always
/// draws a hollow ring knob we cannot restyle, so mobile owns the input and
/// paints a solid accent dot itself. Returns true when the fraction changed.
fn mobileSeekInput(fraction: *f32) bool {
    const ml = @import("mobile_layout_pure.zig");
    var hit = dvui.box(@src(), .{}, .{ .expand = .both, .min_size_content = .{ .w = 100, .h = ml.BAR_HEIGHT } });
    defer hit.deinit();
    const rs = hit.data().contentRectScale();
    var changed = false;
    for (dvui.events()) |*e| {
        if (!dvui.eventMatch(e, .{ .id = hit.data().id, .r = rs.r })) continue;
        if (e.evt != .mouse) continue;
        const me = e.evt.mouse;
        var p: ?dvui.Point.Physical = null;
        if (me.action == .press and me.button.pointer()) {
            dvui.captureMouse(hit.data(), e.num);
            e.handle(@src(), hit.data());
            p = me.p;
        } else if (me.action == .motion and dvui.captured(hit.data().id)) {
            e.handle(@src(), hit.data());
            p = me.p;
        } else if (me.action == .release and me.button.pointer() and dvui.captured(hit.data().id)) {
            dvui.captureMouse(null, e.num);
            dvui.dragEnd(me.button);
            e.handle(@src(), hit.data());
        }
        if (p) |pp| {
            fraction.* = ml.seekFraction(pp.x, rs.r.x, rs.r.w);
            changed = true;
        }
    }
    return changed;
}

fn renderScrubber(
    active_p: *player.MediaPlayer,
    percent_pos: f64,
    time_pos: f64,
    duration: f64,
    now_ms: i64,
) void {
    // IINA-style scrub row: elapsed time on the left, the seek band filling
    // the middle, total/remaining on the right (click the right label to
    // toggle, same as IINA).
    // 26 is a FLOOR, not a cap. The row used to also set
    // `max_size_content.h = 26`, which clipped its own text: the elapsed/total
    // clocks lost their descenders and the hover-time chip (label + padding +
    // rounded background) was cut off top and bottom. Nothing in the row wants
    // to be tall — the fills are painted rather than sized (see below), the
    // seek slider asks for track_h, and the rest are single-line labels — so
    // letting the row take its natural height cannot run away, and a later
    // type-ramp change can no longer clip it.
    const mobile_bar = comptime @import("../core/platform_pure.zig").mobile;
    // Mobile: fill the bar row vertically so labels, track and thumb share the
    // icon buttons' centre line (a natural-height row sat at the top).
    var srow = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = if (mobile_bar) .both else .horizontal,
        .min_size_content = .{ .w = 0, .h = if (mobile_bar) @import("mobile_layout_pure.zig").BAR_HEIGHT else 26 },
        .padding = .{ .x = theme.spacing.md, .y = 0, .w = theme.spacing.md, .h = 0 },
    });
    defer srow.deinit();
    scrub_row_top = if (mobile_bar) null else srow.data().borderRectScale().r.toNatural().y;

    const safe_time = @max(0.0, if (std.math.isNan(time_pos)) 0.0 else time_pos);
    const safe_dur = @max(0.0, if (std.math.isNan(duration)) 0.0 else duration);
    const t_sec: u32 = @intFromFloat(safe_time);
    const d_sec: u32 = @intFromFloat(safe_dur);

    // Both clocks reserve the width of the WIDEST string they can ever print
    // for this duration, so the seek band does not shift sideways when the
    // elapsed time rolls 9:59 → 10:00 (or 59:59 → 1:00:00) — the band used to
    // twitch a few pixels on every such rollover.
    const elapsed_w = footer_pure.timeLabelWidth(d_sec, false);
    const trailing_w = footer_pure.timeLabelWidth(d_sec, true);

    // Both clocks are formatted from `t_sec`, which only changes once per second,
    // yet the render path runs at display rate — so ~59 of every 60 frames
    // re-derived a byte-identical string. Memoize on the inputs: the label is only
    // rebuilt when the displayed value actually moves.
    const ElapsedClock = struct {
        var valid: bool = false;
        var sec: u32 = 0;
        var text: [16]u8 = undefined;
        var len: usize = 0;

        fn get(now_sec: u32) []const u8 {
            if (!valid or sec != now_sec) {
                var buf: [16]u8 = undefined;
                const out = footer_pure.formatTime(&buf, now_sec);
                @memcpy(text[0..out.len], out);
                len = out.len;
                sec = now_sec;
                valid = true;
            }
            return text[0..len];
        }
    };

    const TrailingClock = struct {
        var valid: bool = false;
        var last_t: u32 = 0;
        var last_d: u32 = 0;
        var remaining: bool = false;
        var text: [20]u8 = undefined;
        var len: usize = 0;

        fn get(elapsed_secs: u32, total_secs: u32, show_remaining: bool) []const u8 {
            if (!valid or last_t != elapsed_secs or last_d != total_secs or remaining != show_remaining) {
                var buf: [20]u8 = undefined;
                const out = footer_pure.formatTrailing(&buf, elapsed_secs, total_secs, show_remaining);
                @memcpy(text[0..out.len], out);
                len = out.len;
                last_t = elapsed_secs;
                last_d = total_secs;
                remaining = show_remaining;
                valid = true;
            }
            return text[0..len];
        }
    };

    {
        _ = dvui.label(@src(), "{s}", .{ElapsedClock.get(t_sec)}, .{
            .color_text = @import("color_compat.zig").wrap(player_text),
            .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
            .gravity_y = 0.5,
            .min_size_content = .{ .w = elapsed_w, .h = 0 },
            .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
        });
    }

    var scrub_band = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
    });
    defer {
        scrub_band.deinit();
        // Right: duration (or remaining) — rendered after the band so it sits
        // at the row's right edge; click toggles total/remaining.
        // Reserve width explicitly: the scrub band above is `.expand = .both`, so
        // without a min size this box lands after the band has already claimed
        // the row and renders at ~0px — the total time was invisible.
        var dur_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_y = 0.5,
            // Sized for the longest string this duration can produce (the
            // signed "-H:MM:SS" remaining form is the widest), not a magic 58.
            .min_size_content = .{ .w = trailing_w, .h = 0 },
            .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
            .padding = .{ .x = 2, .y = 2, .w = 2, .h = 2 },
            .corners = dvui.CornerRect.all(theme.radius.sm),
        });
        if (dvui.clicked(dur_box.data(), .{})) time_show_remaining = !time_show_remaining;
        components.tip(@src(), dur_box.data().*, if (time_show_remaining) i18n.t(.player_show_total) else i18n.t(.player_show_remaining));
        // Unknown duration (live/streaming, or not probed yet) reads as "--:--"
        // rather than a misleading 0:00. Routed through footer_pure so the
        // remaining-time arithmetic — including the d_sec < t_sec case, which
        // the old inline version fell through to showing the TOTAL instead of a
        // clamped "-0:00" — is the tested one.
        const dur_str = TrailingClock.get(t_sec, d_sec, time_show_remaining);
        _ = dvui.label(@src(), "{s}", .{dur_str}, .{
            .color_text = @import("color_compat.zig").wrap(player_text_muted),
            .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
            .gravity_y = 0.5,
        });
        dur_box.deinit();
    }

    const band_rect = scrub_band.data().contentRectScale().r;
    scrubber_wheel_rect = band_rect;
    const hovered = mouseOverRect(band_rect);
    const track_h: f32 = if (hovered) 6 else 4;

    // The overlay spans the FULL band height: the transparent slider that
    // captures seek drags fills it, so the grab target is the whole 26px
    // band — the drawn line stays thin (track_h). It used to be clamped to
    // the 4-6px visual track, which made drags miss more often than not.
    var track_overlay = dvui.overlay(@src(), .{
        .expand = .both,
    });
    defer track_overlay.deinit();

    const track_rs = track_overlay.data().contentRectScale();
    const track_rect = track_rs.r;
    // Layers 1-5 are PAINTED, not built as widgets. As boxes they sized
    // themselves with `min_size_content.w = track_rect.w * frac`, and a child's
    // min size propagates up to the parent's derived min (dvui takes
    // max(specified, derived)) — so the band's minimum ratcheted toward the
    // whole row and left the trailing duration label 0px wide from the third
    // frame on. Nothing here is interactive (the seek is the transparent
    // slider below), so a plain fill is both correct and cheaper. Geometry
    // comes from footer_pure so the placement rules are unit-tested.
    const px = track_rs.s; // logical → physical
    const th_px = track_h * px;
    const fillRounded = struct {
        fn f(b: footer_pure.BarRect, color: dvui.Color, radius: f32) void {
            if (b.w <= 0 or b.h <= 0) return;
            const r: dvui.Rect.Physical = .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
            r.fill(dvui.CornerRect.Physical.all(radius), .{ .color = .{ .color = color } });
        }
    }.f;

    // 1. Base track — thin visual line centered in the tall band.
    fillRounded(
        footer_pure.fillBar(track_rect.x, track_rect.y, track_rect.w, track_rect.h, th_px, 1.0),
        theme.playerGlass(210),
        th_px * 0.5,
    );

    // 2. Torrent download coverage — TWO bars, because overall completion and
    // "will the next minute play" are different questions and only the second
    // one predicts a stall. A dim leading bar shows total completion; a
    // brighter segment starting at the playhead shows the CONTIGUOUS run that
    // is actually downloaded ahead of you. When that segment collapses to the
    // playhead, nothing is buffered ahead and playback is about to stall.
    //
    // The piece-map fetch + scan used to run every frame (~30fps); both numbers
    // are cached at ~2Hz keyed on the torrent id (same idiom as PipCache below —
    // switching to a different torrent invalidates it immediately).
    const played_frac = footer_pure.percentToFrac(percent_pos);
    if (active_p.current_torrent_id >= 0) {
        const BufCache = struct {
            var tid: i32 = -1;
            var last_ms: i64 = 0;
            var frac: f32 = 0.0;
            var ahead_end: f32 = 0.0;
            var ahead_from: f32 = 0.0;
        };
        if (BufCache.tid != active_p.current_torrent_id or now_ms - BufCache.last_ms > 500) {
            BufCache.tid = active_p.current_torrent_id;
            BufCache.last_ms = now_ms;
            BufCache.frac = 0.0;
            BufCache.ahead_end = played_frac;
            BufCache.ahead_from = played_frac;
            var map_buf: [2048]u8 = undefined;
            const map_len = c.mpv.torrent_get_piece_map(state.torrentSession(), active_p.current_torrent_id, &map_buf, 2048);
            if (map_len > 0) {
                const n: usize = @intCast(@max(@as(c_int, 0), map_len));
                const map = map_buf[0..@min(n, map_buf.len)];
                BufCache.frac = footer_pure.pieceMapFraction(map);
                BufCache.ahead_end = footer_pure.bufferedAheadEnd(map, played_frac);
            }
        }
        fillRounded(
            footer_pure.fillBar(track_rect.x, track_rect.y, track_rect.w, track_rect.h, th_px, BufCache.frac),
            theme.colors.bg_hover,
            th_px * 0.5,
        );
        fillRounded(
            footer_pure.fillSegment(track_rect.x, track_rect.y, track_rect.w, track_rect.h, th_px, BufCache.ahead_from, BufCache.ahead_end),
            theme.colors.accent_dim,
            th_px * 0.5,
        );
    }

    // 3. Played fill — painted on top of the buffered bars.
    fillRounded(
        footer_pure.fillBar(track_rect.x, track_rect.y, track_rect.w, track_rect.h, th_px, played_frac),
        theme.colors.accent,
        th_px * 0.5,
    );

    // 4. Chapter pips — only after metadata is loaded. Chapter times are
    // CACHED (refreshed at most every 2s per player): they only change on
    // file load, but this block used to make up to 65 synchronous mpv IPC
    // calls per frame for the whole time the scrubber was visible.
    if (active_p.has_metadata and duration > 0) {
        const PipCache = struct {
            var fracs: [64]f32 = undefined;
            var count: usize = 0;
            var ctx_key: usize = 0;
            var last_ms: i64 = 0;
        };
        const pc_key = @intFromPtr(active_p.mpv_ctx);
        if (PipCache.ctx_key != pc_key or now_ms - PipCache.last_ms > 2000) {
            PipCache.ctx_key = pc_key;
            PipCache.last_ms = now_ms;
            PipCache.count = 0;
            var ch_count: i64 = 0;
            _ = c.mpv.mpv_get_property(active_p.mpv_ctx, "chapter-list/count", c.mpv.MPV_FORMAT_INT64, &ch_count);
            if (ch_count > 1) {
                const max_pips: i64 = @min(ch_count, 64);
                var ci: i64 = 0;
                while (ci < max_pips) : (ci += 1) {
                    var q_buf: [64]u8 = undefined;
                    const q = @import("opal-fmt").bufPrintZ(&q_buf, "chapter-list/{d}/time", .{ci}) catch continue;
                    var t: f64 = 0;
                    _ = c.mpv.mpv_get_property(active_p.mpv_ctx, q.ptr, c.mpv.MPV_FORMAT_DOUBLE, &t);
                    if (std.math.isNan(t) or t <= 0 or t >= duration) continue;
                    PipCache.fracs[PipCache.count] = @floatCast(t / duration);
                    PipCache.count += 1;
                }
            }
        }
        for (PipCache.fracs[0..PipCache.count]) |pip_frac| {
            fillRounded(
                footer_pure.markerAt(track_rect.x, track_rect.y, track_rect.w, track_rect.h, 2 * px, th_px, pip_frac),
                player_text_muted,
                0,
            );
        }
    }

    // 5. Knob. Desktop: small dot on hover. Mobile: always a solid accent dot,
    // vertically centred on the track (a round box widget — painted rects here
    // come out square).
    if (mobile_bar) {
        const ml = @import("mobile_layout_pure.zig");
        const cr = track_overlay.data().contentRect();
        const cx = ml.thumbCenterX(0, cr.w, played_frac, ml.THUMB_DIA);
        var dot = dvui.box(@src(), .{}, .{
            .rect = .{ .x = cx - ml.THUMB_DIA / 2, .y = ml.centeredTop(cr.h / 2, ml.THUMB_DIA), .w = ml.THUMB_DIA, .h = ml.THUMB_DIA },
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.accent),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.all(100),
            .padding = .{},
            .margin = .{},
        });
        dot.deinit();
    } else if (hovered) {
        const knob_px = 8 * px;
        fillRounded(
            footer_pure.markerAt(track_rect.x, track_rect.y, track_rect.w, track_rect.h, knob_px, knob_px, footer_pure.percentToFrac(percent_pos)),
            theme.colors.accent,
            knob_px * 0.5,
        );
    }

    // Interactive transparent slider — captures the seek input.
    // `color_bar` matters: dvui's slider paints its filled portion with
    // `color_bar orelse theme.highlight.fill`, which ignores color_fill. Left
    // unset it drew dvui's default blue bar OVER the five Opal-styled layers
    // above, so the buffered fill, the accent played fill and the chapter pips
    // were painted every frame and then completely hidden. Transparent here
    // keeps the slider input-only, which is what the comment always claimed.
    const invisible = theme.transparent;
    var slider_pct: f32 = @floatCast(percent_pos / 100.0);
    if (std.math.isNan(slider_pct)) slider_pct = 0.0;
    if (if (mobile_bar) mobileSeekInput(&slider_pct) else dvui.slider(@src(), .{ .fraction = &slider_pct, .color_bar = invisible }, .{
        .expand = .both,
        .min_size_content = .{ .w = 100, .h = track_h },
        .color_fill = @import("color_compat.zig").wrap(invisible),
        .color_text = @import("color_compat.zig").wrap(invisible),
        .color_border = @import("color_compat.zig").wrap(invisible),
        .background = false,
        .border = dvui.Rect.all(0),
    })) {
        const S = struct {
            var last_seek_ms: i64 = 0;
            var last_seek_pct: f64 = -1.0;
        };
        const seek_pct = @as(f64, slider_pct * 100.0);
        // Throttle routed through footer_pure: the tests pin BOTH halves of the
        // rule — a fast drag is rate-limited, but a big jump (a click far from
        // the playhead) is never swallowed by the rate limit.
        if (footer_pure.shouldSeek(now_ms, S.last_seek_ms, seek_pct, S.last_seek_pct)) {
            var buf: [64]u8 = undefined;
            if (@import("opal-fmt").bufPrintZ(&buf, "seek {d:.2} absolute-percent+keyframes", .{seek_pct})) |seek_cmd| {
                _ = c.mpv.mpv_command_string(active_p.mpv_ctx, seek_cmd.ptr);
            } else |_| {}

            if (active_p.current_torrent_id >= 0 and footer_pure.shouldPrioritize(now_ms, S.last_seek_ms)) {
                @import("../player/torrent_deadlines.zig").seekToPercent(state.torrentSession(), active_p.current_torrent_id, active_p.selected_file_idx, seek_pct);
            }

            S.last_seek_ms = now_ms;
            S.last_seek_pct = seek_pct;
        }
    }

    // Hover-only timestamp chip above the cursor. It is CENTRED on the pointer
    // and clamped inside the track: `gravity_x = frac` alone anchored the
    // chip's left edge near 0 and its right edge near 1, so the preview drifted
    // up to a full chip-width away from the pixel it was describing, and read
    // furthest-off at exactly the two ends people scrub to most.
    if (hovered and duration > 0) {
        const mouse_x = state.app.last_mouse_x;
        const frac = footer_pure.fractionAt(mouse_x, band_rect.x, band_rect.w);
        const hover_time = frac * @as(f32, @floatCast(duration));
        const ht_sec = @as(u32, @intFromFloat(@max(0.0, hover_time)));
        var ht_buf: [16]u8 = undefined;
        const ht_str = footer_pure.formatTime(&ht_buf, ht_sec);
        const chip_w = footer_pure.hoverChipWidth(d_sec);

        var chip = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.playerGlass(228)),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .min_size_content = .{ .w = chip_w, .h = 0 },
            .padding = .{ .x = theme.spacing.xs, .y = 1, .w = theme.spacing.xs, .h = 1 },
            .gravity_x = footer_pure.centeredGravityX(mouse_x, band_rect.x, band_rect.w, chip_w),
            .gravity_y = 0.0,
            .margin = .{ .x = 0, .y = 0, .w = 0, .h = 4 },
        });
        defer chip.deinit();
        _ = dvui.label(@src(), "{s}", .{ht_str}, .{
            .color_text = @import("color_compat.zig").wrap(player_text),
            .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
            .gravity_x = 0.5,
            .gravity_y = 0.5,
        });
    }
}

// ── Picker icon-chip (icon + tiny value chip) ──
//
// Returns true when clicked. No resting chrome — the chip is bare text+icon,
// separated only by spacing. Hover paints a faint fill; the active (selected)
// value reads in text_primary while idle values stay text_tertiary. No accent
// here — accent is reserved for the single primary affordance (play/pause).
/// True when an mpv track language code loosely matches the wanted 2/3-letter
/// code (case-insensitive prefix either way, plus eng/en/english aliases).
fn langMatches(track_lang: []const u8, want: []const u8) bool {
    if (track_lang.len == 0 or want.len == 0) return false;
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    const tl = std.ascii.lowerString(a[0..@min(track_lang.len, a.len)], track_lang[0..@min(track_lang.len, a.len)]);
    const wl = std.ascii.lowerString(b[0..@min(want.len, b.len)], want[0..@min(want.len, b.len)]);
    if (std.mem.startsWith(u8, tl, wl) or std.mem.startsWith(u8, wl, tl)) return true;
    if (std.mem.startsWith(u8, wl, "en") and
        (std.mem.startsWith(u8, tl, "en") or std.mem.indexOf(u8, tl, "english") != null)) return true;
    return false;
}

/// One-click universal language: select the audio + subtitle tracks whose
/// language matches `lang`, turn subtitles on, and set the online/AI subtitle
/// search language — everything to one language from a single button instead of
/// visiting each picker.
pub fn applyUniversalLanguage(ctx: ?*c.mpv.mpv_handle, lang: []const u8) void {
    if (ctx == null) return;
    var count: i64 = 0;
    _ = c.mpv.mpv_get_property(ctx, "track-list/count", c.mpv.MPV_FORMAT_INT64, &count);
    var best_aid: i64 = -1;
    var best_sid: i64 = -1;
    var i: i64 = 0;
    while (i < count) : (i += 1) {
        var tq: [64]u8 = undefined;
        const tqz = @import("opal-fmt").bufPrintZ(&tq, "track-list/{d}/type", .{i}) catch continue;
        const tc = c.mpv.mpv_get_property_string(ctx, tqz.ptr) orelse continue;
        const is_audio = std.mem.eql(u8, std.mem.span(tc), "audio");
        const is_sub = std.mem.eql(u8, std.mem.span(tc), "sub");
        c.mpv.mpv_free(@ptrCast(tc));
        if (!is_audio and !is_sub) continue;
        var lq: [64]u8 = undefined;
        const lqz = @import("opal-fmt").bufPrintZ(&lq, "track-list/{d}/lang", .{i}) catch continue;
        const lc = c.mpv.mpv_get_property_string(ctx, lqz.ptr) orelse continue;
        const match = langMatches(std.mem.span(lc), lang);
        c.mpv.mpv_free(@ptrCast(lc));
        if (!match) continue;
        var idq: [64]u8 = undefined;
        const idqz = @import("opal-fmt").bufPrintZ(&idq, "track-list/{d}/id", .{i}) catch continue;
        var t_id: i64 = 0;
        _ = c.mpv.mpv_get_property(ctx, idqz.ptr, c.mpv.MPV_FORMAT_INT64, &t_id);
        if (is_audio and best_aid < 0) best_aid = t_id;
        if (is_sub and best_sid < 0) best_sid = t_id;
    }
    var cmd: [64]u8 = undefined;
    if (best_aid >= 0) {
        if (@import("opal-fmt").bufPrintZ(&cmd, "set aid {d}", .{best_aid})) |s| {
            _ = c.mpv.mpv_command_string(ctx, s.ptr);
        } else |_| {}
    }
    if (best_sid >= 0) {
        if (@import("opal-fmt").bufPrintZ(&cmd, "set sid {d}", .{best_sid})) |s| {
            _ = c.mpv.mpv_command_string(ctx, s.ptr);
        } else |_| {}
        _ = c.mpv.mpv_command_string(ctx, "set sub-visibility yes");
        state.app.subtitles_enabled = true;
    }
    // Drive the online / AI subtitle search language too. `lang` is often the
    // caller's own sub_lang_buf slice (the universal-language chip passes the
    // current value back in), so this must be alias-safe — a plain @memcpy here
    // panicked ("arguments alias"). setFixedBuf no-ops the identical-slice case.
    if (lang.len > 0) {
        @import("../core/text.zig").setFixedBuf(state.app.sub_lang_buf[0..], &state.app.sub_lang_len, lang);
        @import("../core/text.zig").setFixedBuf(state.app.audio_lang_buf[0..], &state.app.audio_lang_len, lang);
        state.markConfigDirty();
    }
    state.showToast(if (best_aid >= 0 or best_sid >= 0)
        "Language applied to audio & subtitles"
    else
        "No embedded track in that language — try Find subtitles");
}

fn pickerIconChip(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    icon: []const u8,
    chip_text: []const u8,
    is_active: bool,
    tooltip: []const u8,
    kind: PickerKind,
) bool {
    return pickerChipAtGravity(src, id_extra, icon, chip_text, is_active, tooltip, kind, 0.5);
}

fn pickerMenuChip(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    icon: []const u8,
    chip_text: []const u8,
    is_active: bool,
    tooltip: []const u8,
    kind: PickerKind,
) bool {
    return pickerChipAtGravity(src, id_extra, icon, chip_text, is_active, tooltip, kind, 0);
}

fn pickerChipAtGravity(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    icon: []const u8,
    chip_text: []const u8,
    is_active: bool,
    tooltip: []const u8,
    kind: PickerKind,
    gravity_y: f32,
) bool {
    const in_menu = gravity_y == 0;
    var btn = dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(playerControlFill(is_active)),
        .corners = dvui.CornerRect.all(theme.radius.sm),
        .padding = .{ .x = 8, .y = 0, .w = 8, .h = 0 },
        .margin = .{ .x = 2, .y = 0, .w = 0, .h = 0 },
        // Menu rows span the panel so hover fills line up instead of hugging
        // each label at a different width.
        .expand = if (in_menu) .horizontal else .none,
        .min_size_content = .{ .w = 0, .h = 30 },
        .max_size_content = .{ .w = std.math.floatMax(f32), .h = 30 },
        .gravity_y = gravity_y,
    });

    const btn_rect = btn.data().borderRectScale().r;
    if (@import("builtin").is_test and gravity_y == 0 and media_layout_for_test.menu_count < media_layout_for_test.menu.len) {
        media_layout_for_test.menu[media_layout_for_test.menu_count] = btn_rect;
        media_layout_for_test.menu_count += 1;
    }
    if (@import("builtin").is_test and kind == .quality) media_layout_for_test.youtube_quality = btn_rect;
    // The drop-up panel floats above this chip, so remember where it landed.
    if (kind != .none) recordAnchor(kind, btn_rect);
    var hovered_signal: bool = false;
    var activated = dvui.clicked(btn.data(), .{ .hovered = &hovered_signal });
    const btn_id = btn.data().id;
    dvui.tabIndexSet(btn_id, null, null);
    const focused = dvui.focusedWidgetId() == btn_id;
    if (focused) {
        for (dvui.events()) |*e| {
            if (!e.handled and e.evt == .key and e.evt.key.action == .down and e.evt.key.matchBind("activate")) {
                e.handle(@src(), btn.data());
                activated = true;
            }
        }
    }
    btn.data().options.color_fill = @import("color_compat.zig").wrap(if (hovered_signal) playerControlHover() else playerControlFill(is_active));
    btn.drawBackground();
    if (focused) btn.data().focusBorder();
    const wd_copy = btn.data().*;

    dvui.icon(@src(), "picker-ic", icon, .{}, .{
        .id_extra = id_extra,
        .color_text = @import("color_compat.zig").wrap(if (is_active) theme.colors.accent else player_text_muted),
        .min_size_content = .{ .w = 16, .h = 16 },
        .max_size_content = .{ .w = 16, .h = 16 },
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = if (chip_text.len > 0) 5 else 0, .h = 0 },
    });

    if (chip_text.len > 0) {
        _ = dvui.label(@src(), "{s}", .{chip_text}, .{
            .id_extra = id_extra,
            .color_text = @import("color_compat.zig").wrap(if (is_active) player_text else player_text_muted),
            .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
            .gravity_y = 0.5,
        });
    }

    btn.deinit();

    if (tooltip.len > 0) {
        components.tip(src, wd_copy, tooltip);
    }
    return activated;
}

// ── Querying helpers for the picker chips ──

// Throttle cache for the now-playing audio/subtitle chips. The track-list only
// changes on file load / track switch, but this was queried via BLOCKING mpv IPC
// every frame (per chip) — visible jank. Cache per chip (0=audio, 1=sub) keyed by
// the mpv ctx and refresh at most ~2x/sec.
const track_chip_cache = struct {
    var last_ms: [2]i64 = .{ 0, 0 };
    var ctx_key: [2]usize = .{ 0, 0 };
    var buf: [2][64]u8 = undefined;
    var len: [2]usize = .{ 0, 0 };
    var active: [2]bool = .{ false, false };
};

fn currentTrackChipText(
    ctx: *c.mpv.mpv_handle,
    track_type: []const u8,
    out_buf: []u8,
) struct { text: []const u8, active: bool } {
    const C = track_chip_cache;
    const slot: usize = if (std.mem.eql(u8, track_type, "audio")) 0 else 1;
    const key = @intFromPtr(ctx);
    const now = @import("../core/io_global.zig").milliTimestamp();

    // Serve from cache (no mpv IPC) unless stale (>500ms) or the player changed.
    if (!(C.ctx_key[slot] == key and now - C.last_ms[slot] < 500)) {
        var res_text: []const u8 = "Off";
        var res_active = false;
        var local: [64]u8 = undefined;

        var count: i64 = 0;
        _ = c.mpv.mpv_get_property(ctx, "track-list/count", c.mpv.MPV_FORMAT_INT64, &count);
        var i: i64 = 0;
        scan: while (i < count) : (i += 1) {
            var q_buf: [64]u8 = undefined;
            const tq = @import("opal-fmt").bufPrintZ(&q_buf, "track-list/{d}/type", .{i}) catch continue;
            const tc = c.mpv.mpv_get_property_string(ctx, tq.ptr);
            if (tc == null) continue;
            const matches = std.mem.eql(u8, std.mem.span(tc), track_type);
            c.mpv.mpv_free(@ptrCast(tc));
            if (!matches) continue;

            var sq_buf: [64]u8 = undefined;
            const sq = @import("opal-fmt").bufPrintZ(&sq_buf, "track-list/{d}/selected", .{i}) catch continue;
            const sc = c.mpv.mpv_get_property_string(ctx, sq.ptr);
            if (sc == null) continue;
            const selected_yes = std.mem.eql(u8, std.mem.span(sc), "yes");
            c.mpv.mpv_free(@ptrCast(sc));
            if (!selected_yes) continue;

            var lq_buf: [64]u8 = undefined;
            const lq = @import("opal-fmt").bufPrintZ(&lq_buf, "track-list/{d}/lang", .{i}) catch continue;
            const lc = c.mpv.mpv_get_property_string(ctx, lq.ptr);
            if (lc != null) {
                const lang_span = std.mem.span(lc);
                const ln = @min(lang_span.len, local.len);
                @memcpy(local[0..ln], lang_span[0..ln]);
                c.mpv.mpv_free(@ptrCast(lc));
                res_text = local[0..ln];
                res_active = true;
                break :scan;
            }
            res_text = "On";
            res_active = true;
            break :scan;
        }

        const cn = @min(res_text.len, C.buf[slot].len);
        @memcpy(C.buf[slot][0..cn], res_text[0..cn]);
        C.len[slot] = cn;
        C.active[slot] = res_active;
        C.ctx_key[slot] = key;
        C.last_ms[slot] = now;
    }

    const n = @min(C.len[slot], out_buf.len);
    @memcpy(out_buf[0..n], C.buf[slot][0..n]);
    return .{ .text = out_buf[0..n], .active = C.active[slot] };
}

// Audio-output-device chip state: "active" (highlighted) when a specific
// device is pinned (audio-device != "auto"). Cached like the track chips —
// the property read is a blocking mpv call and this renders every frame.
const device_chip_cache = struct {
    var last_ms: i64 = 0;
    var ctx_key: usize = 0;
    var active: bool = false;
};

fn currentAudioDevicePinned(ctx: *c.mpv.mpv_handle) bool {
    const C = device_chip_cache;
    const key = @intFromPtr(ctx);
    const now = @import("../core/io_global.zig").milliTimestamp();
    if (!(C.ctx_key == key and now - C.last_ms < 500)) {
        var pinned = false;
        const dc = c.mpv.mpv_get_property_string(ctx, "audio-device");
        if (dc != null) {
            pinned = !std.mem.eql(u8, std.mem.span(dc), "auto");
            c.mpv.mpv_free(@ptrCast(dc));
        }
        C.active = pinned;
        C.ctx_key = key;
        C.last_ms = now;
    }
    return C.active;
}

/// pub so pickers.zig's aspect popover can label the current mode; also used
/// by the toolbar aspect chip in this file.
pub fn currentAspectChipText(ctx: *c.mpv.mpv_handle) []const u8 {
    const configured = state.app.video_aspect_buf[0..state.app.video_aspect_len];
    if (std.mem.eql(u8, configured, "-1")) return switch (state.app.video_fill_mode) {
        .fit => "Auto",
        .balanced => "Balanced",
        .cover => "Fill",
    };
    // The footer aspect chip polls this every frame, but the override only
    // changes on user action — cache the mpv read at ~2Hz keyed on ctx (same
    // 500ms gate as the audio/sub track chips). Returned values are string
    // literals, so caching the slice is lifetime-safe.
    const Cache = struct {
        var key: usize = 0;
        var last_ms: i64 = 0;
        var text: []const u8 = "Auto";
    };
    const key = @intFromPtr(ctx);
    const now = @import("../core/io_global.zig").milliTimestamp();
    if (Cache.key == key and now - Cache.last_ms < 500) return Cache.text;

    const result: []const u8 = blk: {
        const aspect_c = c.mpv.mpv_get_property_string(ctx, "video-aspect-override");
        defer if (aspect_c != null) c.mpv.mpv_free(@ptrCast(aspect_c));
        if (aspect_c == null) break :blk "Auto";
        const v = std.mem.span(aspect_c);
        if (std.mem.eql(u8, v, "16:9") or std.mem.startsWith(u8, v, "1.77")) break :blk "16:9";
        if (std.mem.eql(u8, v, "4:3") or std.mem.startsWith(u8, v, "1.33")) break :blk "4:3";
        if (std.mem.eql(u8, v, "21:9") or std.mem.startsWith(u8, v, "2.33")) break :blk "21:9";
        if (std.mem.eql(u8, v, "239:100") or std.mem.startsWith(u8, v, "2.39")) break :blk "2.39:1";
        if (std.mem.eql(u8, v, "1:1")) break :blk "1:1";
        if (std.mem.eql(u8, v, "9:16")) break :blk "9:16";
        break :blk "Auto";
    };
    Cache.key = key;
    Cache.last_ms = now;
    Cache.text = result;
    return result;
}

fn currentChapterChipText(ctx: *c.mpv.mpv_handle, out_buf: []u8) struct { text: []const u8, count: i64 } {
    // Polled every frame by the footer chapter chip; cache the two mpv reads at
    // ~2Hz keyed on ctx (same 500ms gate as the track chips). The label is
    // re-formatted from cached values each call (cheap; no IPC).
    const Cache = struct {
        var key: usize = 0;
        var last_ms: i64 = 0;
        var count: i64 = 0;
        var current: i64 = -1;
    };
    const key = @intFromPtr(ctx);
    const now = @import("../core/io_global.zig").milliTimestamp();
    if (!(Cache.key == key and now - Cache.last_ms < 500)) {
        var ch_count: i64 = 0;
        _ = c.mpv.mpv_get_property(ctx, "chapter-list/count", c.mpv.MPV_FORMAT_INT64, &ch_count);
        var current_ch: i64 = -1;
        if (ch_count > 0) _ = c.mpv.mpv_get_property(ctx, "chapter", c.mpv.MPV_FORMAT_INT64, &current_ch);
        Cache.key = key;
        Cache.last_ms = now;
        Cache.count = ch_count;
        Cache.current = current_ch;
    }
    if (Cache.count <= 0) return .{ .text = "", .count = 0 };
    const s = std.fmt.bufPrint(out_buf, "{d}/{d}", .{ Cache.current + 1, Cache.count }) catch "";
    return .{ .text = s, .count = Cache.count };
}

const TorrentStatusCache = struct {
    var fixture_active: bool = false;
    var tid: i32 = -1;
    var last_ms: i64 = 0;
    var name: [512]u8 = std.mem.zeroes([512]u8);
    var name_len: usize = 0;
    var pct: f32 = 0.0;
    var dl_rate: c_int = 0;
    var seeds: c_int = 0;
};
pub fn setTorrentFixtureForTest(name: ?[]const u8) void {
    if (!@import("builtin").is_test) @compileError("Torrent fixture is test-only");
    TorrentStatusCache.fixture_active = name != null;
    if (name) |title| {
        TorrentStatusCache.tid = 42;
        TorrentStatusCache.name_len = @min(title.len, TorrentStatusCache.name.len);
        @memcpy(TorrentStatusCache.name[0..TorrentStatusCache.name_len], title[0..TorrentStatusCache.name_len]);
        TorrentStatusCache.pct = 0.375;
        TorrentStatusCache.dl_rate = 3670016;
        TorrentStatusCache.seeds = 128;
    } else TorrentStatusCache.tid = -1;
}

const ml_pure = @import("mobile_layout_pure.zig");

/// Opacity (0..1) the player chrome should have right now; the mobile Back
/// button uses it so it hides/fades with the transport bar.
pub fn chromeOpacityNow() f32 {
    if (!state.app.show_cell_overlay or state.app.active_player_idx >= state.app.players.items.len) return 0;
    const p = state.app.players.items[state.app.active_player_idx];
    const idle_ms = @import("../core/io_global.zig").milliTimestamp() - state.app.last_mouse_move_ms;
    return ml_pure.chromeOpacity(idle_ms, p.cached_paused or pickerOpen(), ml_pure.CHROME_HIDE_MS, ml_pure.CHROME_FADE_MS);
}

pub fn renderLiquidGlassOverlay() void {
    if (!state.app.show_cell_overlay or state.app.players.items.len <= state.app.active_player_idx) return;

    const active_p = state.app.players.items[state.app.active_player_idx];
    if (active_p.provider != .mpv) return;
    const show_media_title = !active_p.is_loading and footer_pure.showMediaTitleInControls(@import("builtin").os.tag == .macos);

    // Hide transport/badges when no media: no texture, no torrent, no URL loaded.
    const has_media = active_p.texture != null or active_p.torrent_is_ready or active_p.current_torrent_id >= 0 or active_p.current_url_len > 0 or active_p.is_loading;
    if (!has_media) return;

    // Dismiss an existing picker before this frame's controls run. The press is
    // intentionally passed through, eliminating the old two-click interaction
    // for Back, Settings, Close, and switching directly between pickers.
    pickers.handleDropUpInput();

    // ── Auto-hide if playing and idle for 2.5s. Stay visible while a popover is open. ──
    // Pause state mirrors mpv "pause" via the player worker's event loop
    // (cached_paused) — avoids a per-frame mpv IPC read at ~30fps.
    const is_paused: bool = active_p.cached_paused;
    const now_ms = @import("../core/io_global.zig").milliTimestamp();
    // Smooth fade-out instead of a hard pop: hold full opacity until 2.5s idle,
    // then fade to 0 over ~220ms, then stop rendering. Held fully visible while
    // paused or a picker is open. dvui.alpha() multiplies alpha for everything
    // drawn until the paired alphaSet() restores it (same primitive AnimateWidget
    // uses). During video playback the mpv render callback keeps frames coming so
    // the fade advances; paused → chrome_held so no fade.
    const idle_ms = now_ms - state.app.last_mouse_move_ms;
    const chrome_held = is_paused or pickerOpen();
    const chrome_vis = ml_pure.chromeOpacity(idle_ms, chrome_held, ml_pure.CHROME_HIDE_MS, ml_pure.CHROME_FADE_MS);
    if (chrome_vis <= 0) return; // fully hidden
    // Self-drive the fade: main.zig only forces continuous repaints while idle
    // < hide threshold, and the mpv frame callback doesn't fire for audio-only /
    // buffering / still-image playback — so without this the overlay would render
    // once at ~full opacity and FREEZE visible. Requesting a frame through the
    // fade window animates it out.
    if (chrome_vis < 1.0) dvui.refresh(null, @src(), null);
    const prev_chrome_alpha = dvui.alpha(chrome_vis);
    defer dvui.alphaSet(prev_chrome_alpha);

    // ── Anchor: push the footer to the bottom of the active cell. ──
    var anchor = dvui.box(@src(), .{ .dir = .vertical }, .{ .gravity_y = 1.0, .expand = .horizontal });
    defer anchor.deinit();

    // ── Scrim: thin slices fading upward so the glass panel melts into the
    // video (the standard streaming-player treatment) instead of ending in a
    // hard border. Approximates a gradient — dvui has no gradient fill.
    {
        const scrim_alphas = [_]u8{ 8, 18, 32, 52, 76, 104 };
        inline for (scrim_alphas, 0..) |sa, si| {
            var sl = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = si + 9200,
                .expand = .horizontal,
                .background = true,
                .color_fill = @import("color_compat.zig").wrap(theme.playerGlass(sa)),
                .min_size_content = .{ .w = 0, .h = 4 },
                .max_size_content = .{ .w = 0, .h = 4 },
            });
            sl.deinit();
        }
    }

    // ── Footer panel: translucent glass (bg_glass, ~63% opaque) — the video
    // stays visible through the chrome; the scrim above keeps the transition
    // soft and the controls legible over bright scenes. ──
    var panel = dvui.overlay(@src(), .{
        .expand = .horizontal,
        .padding = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    });
    defer panel.deinit();
    control_panel_rect = panel.data().borderRectScale().r;

    // Bottom-edge gradient behind the controls. It is darkest only at the
    // physical edge and dissolves upward, avoiding a flat rectangular band.
    {
        var backdrop = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .gravity_y = 1.0 });
        const edge_alphas = [_]u8{ 92, 124, 156, 188, 202, 214 };
        inline for (edge_alphas, 0..) |alpha, i| {
            var slice = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = i + 9240,
                .expand = .horizontal,
                .background = true,
                .color_fill = @import("color_compat.zig").wrap(theme.playerGlass(alpha)),
                .min_size_content = .{ .w = 0, .h = footer_pure.BACKDROP_SLICE_HEIGHT },
                .max_size_content = .{ .w = 0, .h = footer_pure.BACKDROP_SLICE_HEIGHT },
            });
            slice.deinit();
        }
        backdrop.deinit();
    }
    var panel_content = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .gravity_y = 1.0 });
    defer panel_content.deinit();

    // ── Wheel on scrubber band = ±5s seek ──
    for (dvui.events()) |*ev| {
        switch (ev.evt) {
            .mouse => |mouse| {
                switch (mouse.action) {
                    .wheel_y => |wy| {
                        const r = scrubber_wheel_rect;
                        if (mouse.p.x >= r.x and mouse.p.x <= r.x + r.w and mouse.p.y >= r.y and mouse.p.y <= r.y + r.h) {
                            if (wy > 0) {
                                _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "seek 5");
                            } else {
                                _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "seek -5");
                            }
                            ev.handled = true;
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }

    // One coherent event-fed snapshot: the render path never blocks on mpv IPC.
    const playback = active_p.playbackSnapshot();
    const percent_pos = playback.percent();
    const time_pos = playback.time_pos;
    const duration = playback.duration;

    // What the bar SAYS it is doing, decided in one tested place. Previously
    // the only signal was the play/pause glyph, so a file still opening and a
    // stream stalled on an empty cache both looked exactly like "paused" — the
    // user had no way to tell "I pressed pause" from "this is buffering".
    const transport = footer_pure.transportState(
        active_p.is_loading,
        is_paused,
        playback.paused_for_cache,
    );
    const toggle_icon = if (is_paused) icons.tvg.lucide.play else icons.tvg.lucide.pause;

    // ═══════════════════════════════════════════════════════════════
    // ROW 1 — Scrubber + chapter pips + hover time-at-cursor
    // ═══════════════════════════════════════════════════════════════
    const compact = comptime @import("../core/platform_pure.zig").mobile;
    if (compact) {
        // One edge-to-edge row: play/pause | time | seek | time | audio, subs, more.
        renderMobileBar(active_p, toggle_icon, percent_pos, time_pos, duration, now_ms);
    } else {
        renderScrubber(active_p, percent_pos, time_pos, duration, now_ms);
    }

    // Name + stats were fetched every frame (torrent_get_name +
    // torrent_poll IPC at ~30fps); cache at ~2Hz keyed on the torrent id
    // (a torrent switch invalidates immediately).
    const StatusCache = TorrentStatusCache;
    if (!(@import("builtin").is_test and StatusCache.fixture_active) and active_p.current_torrent_id >= 0 and (StatusCache.tid != active_p.current_torrent_id or now_ms - StatusCache.last_ms > 500)) {
        StatusCache.tid = active_p.current_torrent_id;
        StatusCache.last_ms = now_ms;
        var t_name: [512]u8 = @splat(0);
        c.mpv.torrent_get_name(state.torrentSession(), active_p.current_torrent_id, &t_name, t_name.len);
        @memcpy(&StatusCache.name, &t_name);
        StatusCache.name_len = std.mem.indexOfScalar(u8, &t_name, 0) orelse t_name.len;
        var pct: f32 = 0.0;
        var dl_rate: c_int = 0;
        var seeds: c_int = 0;
        _ = c.mpv.torrent_poll(state.torrentSession(), active_p.current_torrent_id, active_p.selected_file_idx, null, 0, &pct, &dl_rate, &seeds);
        StatusCache.pct = pct;
        StatusCache.dl_rate = dl_rate;
        StatusCache.seeds = seeds;
    }
    // ═══════════════════════════════════════════════════════════════
    // ROW 2 — Controls: transport | time | volume | pickers | close
    // ═══════════════════════════════════════════════════════════════
    if (!compact) {
        var ctrl_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            // DVUI adds padding outside min_size_content: 36 + 2 + 2 = 40.
            .min_size_content = .{ .w = 0, .h = footer_pure.CONTROL_CONTENT_HEIGHT },
            .max_size_content = .{ .w = 0, .h = footer_pure.CONTROL_CONTENT_HEIGHT },
            .padding = .{ .x = theme.spacing.sm, .y = footer_pure.CONTROL_VERTICAL_PADDING, .w = theme.spacing.sm, .h = footer_pure.CONTROL_VERTICAL_PADDING },
        });
        defer ctrl_row.deinit();

        // Responsive collapse. The bar lives inside a grid CELL, so in a 3×3
        // workspace it can be ~400pt wide — the fixed layout simply overflowed
        // and clipped the close button off the end, leaving no way to shut the
        // player. Groups are shed widest-first (tested order in footer_pure)
        // so play/pause, the clocks, mute, the track chips and close always
        // fit. Measured in on-screen POINTS, not scaled layout units, for the
        // same reason the shell breakpoints are (see core/scale_pure.zig).
        const bar_pt = @import("../core/scale_pure.zig").layoutPoints(
            ctrl_row.data().rect.w,
            state.app.ui_scale,
        );
        const fit = footer_pure.barLayout(bar_pt);
        more_menu_bar_fit = fit;
        more_menu_bar_pt = bar_pt;

        var wd: dvui.WidgetData = undefined;
        const has_playlist = playback.playlist_count > 1 and fit.skip_buttons;

        // ── Previous episode ──
        //
        // Only for a tracked TV episode (state.playing_episode). A movie or a
        // one-off file has no "previous episode", and mpv's playlist-prev is a
        // different thing entirely — that's the button below, and it only appears
        // when there IS an mpv playlist.
        const tv_lib = @import("../services/tv_library.zig");
        const on_episode = tv_lib.playingEpisode() and fit.skip_buttons;
        if (on_episode) {
            const has_prev = tv_lib.neighborEpisode(-1) != null;
            if (playerButtonIcon(@src(), "ep-prev", icons.tvg.lucide.@"chevron-first", .{}, .{}, .{
                .data_out = &wd,
                .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
                .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
                .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
                .color_text = @import("color_compat.zig").wrap(if (has_prev) player_text else player_text_muted),
                .border = dvui.Rect.all(0),
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
                .min_size_content = .{ .w = 20, .h = 20 },
                .max_size_content = .{ .w = 20, .h = 20 },
            })) {
                if (has_prev) tv_lib.playNeighborEpisode(-1);
            }
            components.tip(@src(), wd, if (has_prev) i18n.t(.player_prev_episode) else i18n.t(.player_first_episode));
        }

        // ── Transport: skip-back | rewind | play/pause | forward | skip-forward ──
        if (has_playlist) {
            if (playerButtonIcon(@src(), "skip-prev", icons.tvg.lucide.@"skip-back", .{}, .{}, .{
                .data_out = &wd,
                .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
                .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
                .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
                .color_text = @import("color_compat.zig").wrap(if (playback.playlist_pos > 0) player_text else player_text_muted),
                .border = dvui.Rect.all(0),
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
                .min_size_content = .{ .w = 20, .h = 20 },
                .max_size_content = .{ .w = 20, .h = 20 },
            })) {
                _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "playlist-prev");
            }
            components.tip(@src(), wd, i18n.t(.player_prev_track));
        }

        // Rewind 10s — 32px square. Sheds with the rest of the skip group.
        if (fit.skip_buttons) if (playerButtonIcon(@src(), "rewind10", icons.tvg.lucide.rewind, .{}, .{}, .{
            .data_out = &wd,
            .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
            .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
            .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
            .color_text = @import("color_compat.zig").wrap(player_text),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .gravity_y = 0.5,
            .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
            .min_size_content = .{ .w = 20, .h = 20 },
            .max_size_content = .{ .w = 20, .h = 20 },
        })) {
            _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "seek -10");
        };
        if (fit.skip_buttons) components.tip(@src(), wd, i18n.t(.player_skip_back));

        // Play / Pause — bare icon, no resting fill: it reads as part of the
        // transport row rather than a stamped accent chip. Size (36px vs 32px)
        // still marks it as the primary affordance. The icon must be
        // text_primary, NOT text_on_accent — the latter is the dark ink meant to
        // sit on the bright accent fill, and without that fill it would be
        // near-invisible against the glass panel.
        if (playerButtonIcon(@src(), "toggle-pp", toggle_icon, .{}, .{}, .{
            .data_out = &wd,
            .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
            .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
            .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
            .color_text = @import("color_compat.zig").wrap(player_text),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.all(theme.radius.md),
            .gravity_y = 0.5,
            .padding = .{ .x = 7, .y = 7, .w = 7, .h = 7 },
            .min_size_content = .{ .w = 22, .h = 22 },
            .max_size_content = .{ .w = 22, .h = 22 },
            .margin = .{ .x = 2, .y = 0, .w = 2, .h = 0 },
        })) {
            active_p.togglePause();
        }
        components.tip(@src(), wd, i18n.t(.player_play_pause_key));

        // Status beside the transport: only the states the glyph cannot express
        // ("Loading…", "Buffering…"). Playing and a deliberate pause print
        // nothing — the icon already says it, and a permanent label there would
        // just be noise.
        {
            const status = footer_pure.transportLabel(transport);
            if (status.len > 0 and bar_pt >= 540) {
                _ = dvui.label(@src(), "{s}", .{status}, .{
                    .color_text = @import("color_compat.zig").wrap(if (footer_pure.transportBusy(transport)) theme.colors.accent else player_text_muted),
                    .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
                    .gravity_y = 0.5,
                    .margin = .{ .x = theme.spacing.xs, .y = 0, .w = theme.spacing.xs, .h = 0 },
                });
            }
        }

        if (has_playlist) {
            if (playerButtonIcon(@src(), "skip-next", icons.tvg.lucide.@"skip-forward", .{}, .{}, .{
                .data_out = &wd,
                .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
                .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
                .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
                .color_text = @import("color_compat.zig").wrap(if (playback.playlist_pos + 1 < playback.playlist_count) player_text else player_text_muted),
                .border = dvui.Rect.all(0),
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
                .min_size_content = .{ .w = 20, .h = 20 },
                .max_size_content = .{ .w = 20, .h = 20 },
            })) {
                _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "playlist-next");
            }
            components.tip(@src(), wd, i18n.t(.player_next_track));
        }

        // ── Next episode ──
        if (on_episode) {
            const has_next = tv_lib.neighborEpisode(1) != null;
            if (playerButtonIcon(@src(), "ep-next", icons.tvg.lucide.@"chevron-last", .{}, .{}, .{
                .data_out = &wd,
                .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
                .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
                .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
                .color_text = @import("color_compat.zig").wrap(if (has_next) player_text else player_text_muted),
                .border = dvui.Rect.all(0),
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
                .min_size_content = .{ .w = 20, .h = 20 },
                .max_size_content = .{ .w = 20, .h = 20 },
            })) {
                if (has_next) tv_lib.playNeighborEpisode(1);
            }
            // Greyed out rather than hidden when there's nothing next: a button
            // that vanishes mid-show is more confusing than one that's dim.
            components.tip(@src(), wd, if (has_next) i18n.t(.player_next_episode) else i18n.t(.player_no_next_episode));
            // Babel: spoiler-safe "Previously on…" recap (first minutes only).
            _ = @import("babel_ui.zig").recapButton();
        }

        // Picture preset — cycles Auto → Standard → HDR → Cinema → TV Show →
        // Vivid. On the transport bar rather than buried in Settings because it
        // is a per-viewing choice (a film at night wants different handling from
        // an episode at noon), and because `Auto` needs to be visible: it is the
        // only affordance that tells the user HDR material was detected and
        // corrected. The label doubles as the readout.
        if (fit.skip_buttons) {
            const av_pure = @import("../player/av_pure.zig");
            const cur = av_pure.picturePresetFromInt(state.app.picture_preset);
            // Show what Auto actually resolved to, not just "Auto" — otherwise
            // there is no way to tell whether the HDR correction is active.
            //
            // The Auto branch reads an mpv property, and `auto` is the default,
            // so this used to cost a blocking mpv_get_property_string (plus a
            // libmpv-internal malloc/free) on every rendered frame, contending
            // with the demux and render threads for the same handle. The answer
            // only moves when the file or the grade does, so it gets the same
            // 500 ms, ctx-keyed gate as the four sibling chips. Returned values
            // are string literals, so caching the slice is lifetime-safe.
            const Cache = struct {
                var key: usize = 0;
                var last_ms: i64 = 0;
                var text: []const u8 = "Auto";
            };
            const key = @intFromPtr(active_p.mpv_ctx);
            const now = @import("../core/io_global.zig").milliTimestamp();
            var label: []const u8 = undefined;
            if (cur != .auto) {
                label = av_pure.pictureLabel(cur);
            } else if (Cache.key == key and now - Cache.last_ms < 500) {
                label = Cache.text;
            } else {
                var gbuf: [32]u8 = undefined;
                const g = player.colorGammaOf(active_p, &gbuf);
                label = if (av_pure.isHdrVideo(g, "")) "Auto \u{00B7} HDR" else "Auto";
                Cache.key = key;
                Cache.last_ms = now;
                Cache.text = label;
            }
            if (pickerIconChip(
                @src(),
                710,
                icons.tvg.lucide.sparkles,
                label,
                cur != .auto,
                "Picture preset — Auto detects HDR and corrects it for this display",
                .none,
            )) {
                const next: u8 = (@backingInt(cur) + 1) % 6;
                state.app.picture_preset = next;
                // Apply to every open player, not just the active one — the
                // preset is a global viewing preference, and a second window
                // left on the old grade would look like a bug.
                for (state.app.players.items) |p| player.applyPicturePreset(p);
                state.markConfigDirty();
                dvui.refresh(null, @src(), null);
            }
        }

        // Fullscreen toggle. (This button used to seek +10s; seeking forward is
        // still on the right-arrow key, which is where it always was.)
        if (bar_pt >= 540) {
            const is_fs = state.app.fullscreen_player_idx != null;
            if (playerButtonIcon(@src(), "fullscreen", if (is_fs) icons.tvg.lucide.@"minimize-2" else icons.tvg.lucide.@"maximize-2", .{}, .{}, .{
                .data_out = &wd,
                .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
                .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
                .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
                .color_text = @import("color_compat.zig").wrap(if (is_fs) theme.colors.accent else player_text),
                .border = dvui.Rect.all(0),
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
                .min_size_content = .{ .w = 20, .h = 20 },
                .max_size_content = .{ .w = 20, .h = 20 },
            })) {
                // Same toggle the 'f' key drives (input.zig) — one fullscreen path,
                // not two. The active-player index is only stored when there IS an
                // active player, per the guard convention.
                if (state.app.fullscreen_player_idx == null) {
                    if (state.app.active_player_idx < state.app.players.items.len) {
                        state.app.fullscreen_player_idx = state.app.active_player_idx;
                    }
                } else {
                    state.app.fullscreen_player_idx = null;
                }
                dvui.refresh(null, @src(), null);
            }
            components.tip(@src(), wd, if (is_fs) i18n.t(.player_exit_fullscreen) else i18n.t(.player_fullscreen));
        }

        // The manual "Skip intro / Skip credits / Next episode" button lives
        // over the video (ui/skip_overlay.zig) so it stays visible while this
        // bar auto-hides; the overflow menu below keeps a chip for it.

        // ── Status badges — times moved to the scrub row (IINA layout:
        // elapsed left of the seek line, total/remaining right of it). ──
        // Purely informational text (playlist position, speed, A-B loop), so
        // it sheds before any control you can press.
        if (fit.status_badges and bar_pt >= 1400) {
            var time_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .gravity_y = 0.5,
                .margin = .{ .x = theme.spacing.sm, .y = 0, .w = theme.spacing.sm, .h = 0 },
            });

            // Playlist position / Speed / Loop badges.
            if (has_playlist) {
                var pl_buf: [16]u8 = undefined;
                if (@import("opal-fmt").bufPrintZ(&pl_buf, " \xC2\xB7 {d}/{d}", .{ playback.playlist_pos + 1, playback.playlist_count })) |pl_str| {
                    _ = dvui.label(@src(), "{s}", .{pl_str}, .{
                        .color_text = @import("color_compat.zig").wrap(player_text_muted),
                        .gravity_y = 0.5,
                    });
                } else |_| {}
            }
            if (@abs(playback.speed - 1.0) > 0.01) {
                var spd_buf: [16]u8 = undefined;
                if (@import("opal-fmt").bufPrintZ(&spd_buf, " \xC2\xB7 {d:.1}\xC3\x97", .{playback.speed})) |sp| {
                    _ = dvui.label(@src(), "{s}", .{sp}, .{
                        .color_text = @import("color_compat.zig").wrap(player_text_muted),
                        .gravity_y = 0.5,
                    });
                } else |_| {}
            }
            if (active_p.loop_a >= 0) {
                const loop_lbl = if (active_p.loop_b >= 0) " \xC2\xB7 A-B" else " \xC2\xB7 A..";
                _ = dvui.label(@src(), "{s}", .{loop_lbl}, .{
                    .color_text = @import("color_compat.zig").wrap(player_text_muted),
                    .gravity_y = 0.5,
                });
            }

            time_box.deinit();
        }

        // ── Volume: mute toggle + barely-there track, visually grouped ──
        // The glyph tracks the LEVEL, not just the mute flag: volume 0, a
        // whisper and full blast all wore the same "volume-2" speaker before,
        // so the icon carried no information unless you were muted.
        const is_muted = playback.muted;
        const m_icon = switch (footer_pure.volumeLevel(playback.volume, is_muted)) {
            .muted => icons.tvg.lucide.@"volume-x",
            .off => icons.tvg.lucide.volume,
            .low => icons.tvg.lucide.@"volume-1",
            .high => icons.tvg.lucide.@"volume-2",
        };
        if (playerButtonIcon(@src(), "mute-tog", m_icon, .{}, .{}, .{
            .data_out = &wd,
            .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
            .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
            .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
            .color_text = @import("color_compat.zig").wrap(if (is_muted) player_text_muted else player_text),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .gravity_y = 0.5,
            .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
            .min_size_content = .{ .w = 20, .h = 20 },
            .max_size_content = .{ .w = 20, .h = 20 },
            .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
        })) {
            _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "cycle mute");
        }
        components.tip(@src(), wd, if (is_muted) i18n.t(.player_unmute) else i18n.t(.player_mute));

        // 120px fixed slider — grouped tight against the mute icon, no boxed
        // chrome: faint trough, secondary (non-accent) fill. First group to go
        // when the bar narrows; the mute button (the essential control) stays.
        if (fit.volume_slider) {
            var slider_host = dvui.box(@src(), .{ .dir = .vertical }, .{
                .min_size_content = .{ .w = 120, .h = 20 },
                .max_size_content = .{ .w = 120, .h = 20 },
                .gravity_y = 0.5,
            });
            const slider_rect = slider_host.data().contentRectScale().r;
            const slider_hover = mouseOverRect(slider_rect);

            // Wheel over the volume group = ±5 volume (the scrubber band already
            // seeks on wheel; the volume slider ignored it).
            for (dvui.events()) |*ev| {
                if (ev.handled or ev.evt != .mouse) continue;
                const me = ev.evt.mouse;
                if (me.floating_win != dvui.subwindowCurrentId()) continue;
                switch (me.action) {
                    .wheel_y => |wy| {
                        if (me.p.x >= slider_rect.x and me.p.x <= slider_rect.x + slider_rect.w and
                            me.p.y >= slider_rect.y and me.p.y <= slider_rect.y + slider_rect.h)
                        {
                            _ = c.mpv.mpv_command_string(active_p.mpv_ctx, if (wy > 0) "add volume 5" else "add volume -5");
                            ev.handled = true;
                        }
                    },
                    else => {},
                }
            }

            const vol_f64: f64 = playback.volume;
            var vol_val: f32 = footer_pure.volumeFraction(vol_f64);
            if (dvui.slider(@src(), .{ .fraction = &vol_val, .color_bar = theme.colors.accent }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 120, .h = 4 },
                .max_size_content = .{ .w = 120, .h = 4 },
                .color_fill = @import("color_compat.zig").wrap(theme.playerGlass(210)),
                .color_text = @import("color_compat.zig").wrap(player_text_muted),
                .corners = dvui.CornerRect.all(theme.radius.xs),
                .gravity_y = 0.5,
                .background = true,
            })) {
                var set_vol_cmd: [64]u8 = undefined;
                if (@import("opal-fmt").bufPrintZ(&set_vol_cmd, "set volume {d}", .{footer_pure.volumePercent(@as(f64, vol_val) * 100.0)})) |cmd| {
                    _ = c.mpv.mpv_command_string(active_p.mpv_ctx, cmd.ptr);
                } else |_| {}
            }
            slider_host.deinit();

            // Hover-only percentage label.
            if (slider_hover) {
                const vol_pct = @as(i32, @intFromFloat(@max(0.0, @min(100.0, vol_f64))));
                var vol_pct_buf: [8]u8 = undefined;
                const vol_pct_str = std.fmt.bufPrint(&vol_pct_buf, "{d}%", .{vol_pct}) catch "0%";
                _ = dvui.label(@src(), "{s}", .{vol_pct_str}, .{
                    .color_text = @import("color_compat.zig").wrap(player_text_muted),
                    .gravity_y = 0.5,
                    .margin = .{ .x = 4, .y = 0, .w = 0, .h = 0 },
                });
            } else {
                var gap = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = 4, .h = 0 } });
                gap.deinit();
            }
        } // fit.volume_slider

        // Native macOS titlebar owns the filename. Retain only useful busy
        // status here; other desktops keep a measured title in this same strip.
        if (show_media_title or footer_pure.transportBusy(transport)) {
            // Expand into spare width without caching the label's old width as
            // a minimum: shrinking the window must leave the right controls room.
            var title_host = dvui.box(@src(), .{}, .{
                .expand = .horizontal,
                .gravity_y = 0.5,
                .max_size_content = .{ .w = 0, .h = footer_pure.CONTROL_CONTENT_HEIGHT },
            });
            const title_width = title_host.data().contentRect().w;
            const raw_title = if (!show_media_title or (bar_pt < 540 and footer_pure.transportBusy(transport)))
                footer_pure.transportLabel(transport)
            else if (active_p.current_torrent_id >= 0)
                StatusCache.name[0..StatusCache.name_len]
            else if (active_p.np_title_len > 0)
                active_p.np_title[0..@min(active_p.np_title_len, active_p.np_title.len)]
            else if (active_p.loading_title_len > 0)
                active_p.loading_title[0..@min(active_p.loading_title_len, active_p.loading_title.len)]
            else
                footer_pure.mediaFilename(active_p.current_url[0..active_p.current_url_len]);
            var title_copy: [512]u8 = undefined;
            const safe_title = @import("../core/text.zig").safeUtf8Buf(raw_title, &title_copy);
            var clipped: [515]u8 = undefined;
            const font = theme.mediaTitleFont(safe_title, dvui.themeGet().font_body);
            var title_end: usize = safe_title.len;
            if (font.textSizeEx(safe_title, .{}).w > title_width) {
                const ellipsis_width = font.textSizeEx("…", .{}).w;
                _ = font.textSizeEx(safe_title, .{ .max_width = @max(0, title_width - ellipsis_width), .end_idx = &title_end });
            }
            const label = footer_pure.compactTitle(&clipped, safe_title, if (title_width < font.textSizeEx("…", .{}).w) 0 else title_end);
            var title_wd: dvui.WidgetData = undefined;
            _ = dvui.label(@src(), "{s}", .{label}, .{
                .data_out = &title_wd,
                .font = font,
                .color_text = @import("color_compat.zig").wrap(player_text_muted),
                .gravity_y = 0.5,
                .gravity_x = 0.5,
            });
            components.tip(@src(), title_wd, safe_title);
            title_host.deinit();
        } else {
            var space = dvui.box(@src(), .{}, .{ .expand = .horizontal });
            space.deinit();
        }
        // Audio.
        {
            var aud_buf: [32]u8 = undefined;
            const aud = currentTrackChipText(active_p.mpv_ctx, "audio", &aud_buf);
            if (pickerIconChip(@src(), 702, icons.tvg.lucide.music, "", aud.active, "Audio track", .audio)) {
                togglePicker(.audio);
            }
        }

        if (active_p.isYoutubeSource()) {
            var quality_buf: [16]u8 = undefined;
            const height = if (active_p.youtube_active_height > 0) @as(i64, active_p.youtube_active_height) else active_p.cached_video_height;
            const quality = if (height > 0) std.fmt.bufPrint(&quality_buf, "{d}p", .{height}) catch "Quality" else "Quality";
            if (pickerIconChip(@src(), 710, icons.tvg.lucide.monitor, if (bar_pt >= 720) quality else "", open_picker == .quality, "YouTube stream quality", .quality)) togglePicker(.quality);
        }

        // Subs.
        {
            var sub_buf: [32]u8 = undefined;
            const sub = currentTrackChipText(active_p.mpv_ctx, "sub", &sub_buf);
            if (pickerIconChip(@src(), 703, icons.tvg.lucide.captions, "", sub.active, "Subtitles: tracks, language and online search", .sub)) {
                togglePicker(.sub);
            }
        }

        if (pickerIconChip(@src(), 712, icons.tvg.lucide.@"ellipsis-vertical", "", open_picker == .more, "More playback and transfer options", .more)) {
            togglePicker(.more);
        }
        // ── Close player — far right, semantic_error on hover ──
        // We use module-level state to carry hover across frames: read the
        // rect captured last frame, then update it after this frame's button
        // is laid out. One frame of lag is fine for a hover effect.
        {
            var spacer2 = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = theme.spacing.sm, .h = 0 } });
            spacer2.deinit();
        }

        const close_hovered_now = mouseOverRect(close_button_rect);
        if (playerButtonIcon(@src(), "close", icons.tvg.lucide.x, .{}, .{}, .{
            .data_out = &wd,
            .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
            .color_fill_hover = @import("color_compat.zig").wrap(playerControlHover()),
            .color_fill_press = @import("color_compat.zig").wrap(playerControlFill(true)),
            .color_text = @import("color_compat.zig").wrap(if (close_hovered_now) theme.colors.danger else player_text_muted),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .border = dvui.Rect.all(0),
            .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
            .min_size_content = .{ .w = 20, .h = 20 },
            .max_size_content = .{ .w = 20, .h = 20 },
            .gravity_y = 0.5,
            .margin = .{ .x = 2, .y = 0, .w = 0, .h = 0 },
        })) {
            state.app.pending_remove_player_idx = @as(i32, @intCast(state.app.active_player_idx));
        }
        // Capture the actual rendered rect for next frame's hover test.
        close_button_rect = wd.borderRectScale().r;
        components.tip(@src(), wd, i18n.t(.player_close));
    }

    // Secondary controls and transfer actions live above the single strip.
    if (open_picker == .more) {
        if (@import("builtin").is_test) {
            media_layout_for_test.menu_count = 0;
            media_layout_for_test.youtube_quality = .{};
        }
        var open = true;
        var fw = pickers.beginDropUp(@src(), .more, 300, footer_pure.moreMenuHeight(more_menu_content_h), &open);
        defer fw.deinit();
        pickers.dropUpTitle(@src(), icons.tvg.lucide.settings, "Playback options");
        var options_scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = false });
        defer options_scroll.deinit();
        // Content size from the previous layout pass; next frame fits to it.
        more_menu_content_h = options_scroll.si.virtual_size.h;
        const tv_lib = @import("../services/tv_library.zig");
        if (tv_lib.playingEpisode()) {
            if (pickerMenuChip(@src(), 717, icons.tvg.lucide.@"chevron-first", "Previous episode", tv_lib.neighborEpisode(-1) != null, "Previous episode", .none)) {
                if (tv_lib.neighborEpisode(-1) != null) tv_lib.playNeighborEpisode(-1);
            }
            if (pickerMenuChip(@src(), 718, icons.tvg.lucide.@"chevron-last", "Next episode", tv_lib.neighborEpisode(1) != null, "Next episode", .none)) {
                if (tv_lib.neighborEpisode(1) != null) tv_lib.playNeighborEpisode(1);
            }
        }
        if (playback.playlist_count > 1 and !more_menu_bar_fit.skip_buttons) {
            if (pickerMenuChip(@src(), 719, icons.tvg.lucide.@"skip-back", "Previous track", playback.playlist_pos > 0, "Previous track", .none)) _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "playlist-prev");
            if (pickerMenuChip(@src(), 720, icons.tvg.lucide.@"skip-forward", "Next track", playback.playlist_pos + 1 < playback.playlist_count, "Next track", .none)) _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "playlist-next");
        }
        if (skip_segments.current()) |cur| {
            if (pickerMenuChip(@src(), 721, icons.tvg.lucide.@"skip-forward", skip_policy.buttonLabel(cur.decision), true, "Skip this segment", .none)) skip_segments.requestSkip();
        }

        if (comptime @import("../core/platform_pure.zig").mobile) {
            if (pickerMenuChip(@src(), 730, icons.tvg.lucide.x, "Close player", false, "Close this player", .none)) {
                state.app.pending_remove_player_idx = @as(i32, @intCast(state.app.active_player_idx));
                closePickers();
            }
        }
        // Fullscreen, picture and ±10s duplicate bar buttons; list them only
        // once the bar has shed them (barLayout.skip_buttons).
        const shed = !more_menu_bar_fit.skip_buttons;
        if (more_menu_bar_pt < 540 and pickerMenuChip(@src(), 713, icons.tvg.lucide.@"maximize-2", "Fullscreen", false, "Toggle fullscreen", .none)) {
            if (state.app.fullscreen_player_idx != null) state.app.fullscreen_player_idx = null else state.app.fullscreen_player_idx = state.app.active_player_idx;
            closePickers();
        }
        const av_pure = @import("../player/av_pure.zig");
        const current_picture = av_pure.picturePresetFromInt(state.app.picture_preset);
        var picture_label_buf: [64]u8 = undefined;
        const picture_label = std.fmt.bufPrint(&picture_label_buf, "Picture: {s}", .{av_pure.pictureLabel(current_picture)}) catch "Picture preset";
        if (shed and pickerMenuChip(@src(), 714, icons.tvg.lucide.sparkles, picture_label, current_picture != .auto, "Cycle picture preset", .none)) {
            state.app.picture_preset = (state.app.picture_preset + 1) % 6;
            for (state.app.players.items) |p| player.applyPicturePreset(p);
            state.markConfigDirty();
        }
        if (shed and pickerMenuChip(@src(), 715, icons.tvg.lucide.rewind, "Back 10 seconds", false, "Seek back", .none)) _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "seek -10");
        if (shed and pickerMenuChip(@src(), 716, icons.tvg.lucide.@"fast-forward", "Forward 10 seconds", false, "Seek forward", .none)) _ = c.mpv.mpv_command_string(active_p.mpv_ctx, "seek 10");
        // Continuum: "Continue on…" each paired device (Settings > Device sync).
        {
            const handoff = @import("../services/handoff.zig");
            const ls = &state.app.lsync;
            for (ls.peers[0..ls.peer_count], 0..) |*peer, pi| {
                if (peer.urlText().len == 0) continue;
                var lbl_buf: [96]u8 = undefined;
                const host = @import("../services/stream_pure.zig").urlHost(peer.urlText()) orelse "device";
                const lbl = std.fmt.bufPrint(&lbl_buf, "Continue on {s}", .{host}) catch "Continue on device";
                if (pickerMenuChip(@src(), 722 + pi, icons.tvg.lucide.cast, lbl, handoff.busy(), "Hand playback to this device at the current second", .none)) {
                    if (handoff.startPeerJob(pi, false)) closePickers();
                }
            }
        }

        // This is a source control, so it remains reachable while loading,
        // after a low-resolution fallback, and when returning from audio only.
        if (active_p.isYoutubeSource()) {
            var quality_buf: [32]u8 = undefined;
            const height = if (active_p.youtube_active_height > 0) @as(i64, active_p.youtube_active_height) else active_p.cached_video_height;
            const quality = if (height > 0) std.fmt.bufPrint(&quality_buf, "Quality: {d}p", .{height}) catch "Quality" else "Stream quality";
            if (pickerMenuChip(@src(), 711, icons.tvg.lucide.monitor, quality, true, "YouTube stream quality", .quality)) togglePicker(.quality);
        }

        // Aspect — reports state rather than acting; sheds with the
        // secondary chips before anything you press to control playback.
        {
            const ar_text = currentAspectChipText(active_p.mpv_ctx);
            const ar_active = !std.mem.eql(u8, ar_text, "Auto");
            // A bare "Auto" beside "Picture: Auto" was ambiguous — name it.
            var ar_buf: [48]u8 = undefined;
            const ar_label = std.fmt.bufPrint(&ar_buf, "Aspect: {s}", .{ar_text}) catch ar_text;
            if (pickerMenuChip(@src(), 700, icons.tvg.lucide.ratio, ar_label, ar_active, "Framing & aspect", .aspect)) {
                togglePicker(.aspect);
            }
        }

        // Chapters — only when count > 1, and only while the picker chips fit.
        {
            var chp_buf: [16]u8 = undefined;
            const chp = currentChapterChipText(active_p.mpv_ctx, &chp_buf);
            if (chp.count > 1) {
                if (pickerMenuChip(@src(), 701, icons.tvg.lucide.bookmark, chp.text, true, "Chapters", .chapter)) {
                    togglePicker(.chapter);
                }
            }
        }

        // Audio output device (speaker chip — highlighted when a device is
        // pinned instead of "auto").
        {
            const dev_pinned = currentAudioDevicePinned(active_p.mpv_ctx);
            if (pickerMenuChip(@src(), 708, icons.tvg.lucide.speaker, "Output device", dev_pinned, "Audio output device", .audio_device)) {
                togglePicker(.audio_device);
            }
        }

        if (active_p.current_torrent_id < 0 and playback.playlist_count > 1) {
            if (pickerMenuChip(@src(), 707, icons.tvg.lucide.list, "Playlist", true, "Choose a queued track", .playlist)) togglePicker(.playlist);
        }

        // Files (torrent multi-file playlist).
        if (active_p.current_torrent_id >= 0) {
            const file_count = c.mpv.torrent_get_file_count(state.torrentSession(), active_p.current_torrent_id);
            if (file_count > 1) {
                var f_buf: [16]u8 = undefined;
                const f_chip = std.fmt.bufPrint(&f_buf, "{d}", .{file_count}) catch "";
                if (pickerMenuChip(@src(), 706, icons.tvg.lucide.list, f_chip, true, "Files in torrent", .playlist)) {
                    togglePicker(.playlist);
                }
            }
        }

        if (active_p.current_torrent_id >= 0) {
            var info_row = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = 18 },
                .padding = .{ .x = theme.spacing.md, .y = 2, .w = theme.spacing.md, .h = 2 },
            });
            defer info_row.deinit();

            const name_slice = StatusCache.name[0..StatusCache.name_len];
            const pct = StatusCache.pct;
            const seeds = StatusCache.seeds;
            const rate_mb = @as(f32, @floatFromInt(StatusCache.dl_rate)) / 1024.0 / 1024.0;

            // Untrusted torrent metadata, truncated at the 512-byte buffer (possibly
            // mid-codepoint) — validate before dvui (matches grid.zig).
            var info_title: [515]u8 = undefined;
            const safe_name = @import("../core/text.zig").safeUtf8(name_slice);
            const info_font = theme.mediaTitleFont(safe_name, dvui.themeGet().font_body);
            var info_wd: dvui.WidgetData = undefined;
            var name_end: usize = 0;
            _ = info_font.textSizeEx(safe_name, .{ .max_width = 270, .end_idx = &name_end });
            _ = dvui.label(@src(), "{s}", .{footer_pure.compactTitle(&info_title, safe_name, name_end)}, .{
                .data_out = &info_wd,
                .font = info_font,
                .color_text = @import("color_compat.zig").wrap(player_text_muted),
                .gravity_y = 0,
            });
            if (@import("builtin").is_test) media_layout_for_test.torrent[0] = info_wd.borderRectScale().r;

            var stat_buf: [80]u8 = undefined;
            if (@import("opal-fmt").bufPrintZ(&stat_buf, "{d:.1}% \xC2\xB7 {d:.1} MB/s \xC2\xB7 {d} seeds", .{ pct * 100.0, rate_mb, seeds })) |st| {
                _ = dvui.label(@src(), "{s}", .{st}, .{
                    .data_out = &info_wd,
                    .color_text = @import("color_compat.zig").wrap(player_text_muted),
                    .gravity_y = 0,
                });
                if (@import("builtin").is_test) media_layout_for_test.torrent[1] = info_wd.borderRectScale().r;
            } else |_| {}

            // Speed-limit cycle — also demoted.
            {
                var action = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = 26 } });
                defer action.deinit();
                const limit = state.app.download_rate_limit;
                var lim_buf: [48]u8 = undefined;
                const lim_label = if (limit == 0)
                    "Download limit: Unlimited"
                else blk: {
                    break :blk @import("opal-fmt").bufPrintZ(&lim_buf, "Download limit: {d} MB/s", .{@divTrunc(limit, 1024 * 1024)}) catch "Download limit";
                };
                if (dvui.button(@src(), lim_label, .{}, .{
                    .id_extra = 200,
                    .data_out = &info_wd,
                    .color_fill = @import("color_compat.zig").wrap(playerControlFill(false)),
                    .color_text = @import("color_compat.zig").wrap(player_text_muted),
                    .border = dvui.Rect.all(0),
                    .corners = dvui.CornerRect.all(theme.radius.sm),
                    .padding = .{ .x = 6, .y = 2, .w = 6, .h = 2 },
                    .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
                    .gravity_y = 0.5,
                })) {
                    const limits = [_]i32{ 0, 1 * 1024 * 1024, 2 * 1024 * 1024, 5 * 1024 * 1024, 10 * 1024 * 1024 };
                    var next_idx: usize = 0;
                    for (limits, 0..) |l, idx| {
                        if (l == limit and idx + 1 < limits.len) {
                            next_idx = idx + 1;
                            break;
                        }
                    }
                    state.app.download_rate_limit = limits[next_idx];
                    c.mpv.torrent_set_download_limit(state.torrentSession(), state.app.download_rate_limit);
                }
                if (@import("builtin").is_test) media_layout_for_test.torrent[2] = action.data().borderRectScale().r;
            }

            // Stop + delete — two-step confirm (same component as other destructive
            // actions in the app). The playing file's path is captured lazily INSIDE
            // the confirm branch (torrent_poll) rather than every frame — it is only
            // needed at teardown, and torrent_remove() invalidates it, so we grab it
            // just before removing.
            {
                var action = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = 26 } });
                defer action.deinit();
                if (@import("builtin").is_test) media_layout_for_test.torrent[3] = action.data().borderRectScale().r;
                if (components.confirmDangerButton(@src(), "Delete", 201)) {
                    const tid = active_p.current_torrent_id;
                    var del_path: [512]u8 = undefined;
                    var del_pct: f32 = 0;
                    var del_rate: c_int = 0;
                    var del_peers: c_int = 0;
                    const del_status = c.mpv.torrent_poll(state.torrentSession(), tid, active_p.selected_file_idx, &del_path, del_path.len, &del_pct, &del_rate, &del_peers);
                    if (transfers.deleteTorrentById(tid)) {
                        // Stop the active player/proxy before unlinking the stream
                        // file. Windows cannot remove a file while mpv holds it.
                        if (del_status >= 1) {
                            const plen = std.mem.indexOfScalar(u8, &del_path, 0) orelse del_path.len;
                            if (plen > 0) {
                                @import("../core/io_global.zig").deleteFileAbsolute(del_path[0..plen]) catch {
                                    @import("../core/logs.zig").pushLog("warn", "torrent", "Delete file failed", true);
                                    state.showToastTyped("Stream stopped, but file could not be deleted", .err);
                                    return;
                                };
                            }
                        }
                        state.showToast("Stopped and deleted");
                    }
                }
            }
        }
        if (!open) closePickers();
    }

    // ── Floating popovers (rendered last — they're free-positioned) ──
    pickers.renderChapterPickerPopover(active_p);
    pickers.renderQualityPickerPopover(active_p);
    pickers.renderAspectPickerPopover(active_p);
    pickers.renderTrackPickerPopover(active_p, "audio", .audio);
    pickers.renderTrackPickerPopover(active_p, "sub", .sub);
    pickers.renderAudioDevicePickerPopover(active_p);
    pickers.renderLangPickerPopover();
    pickers.renderPlaylistPickerPopover(active_p);
}

// ── Persistent NOW-PLAYING media bar ──
//
// A Spotify/SoundCloud-style transport bar that lives at the very bottom of the
// app (above the thin torrent-activity strip) so playback stays controllable
// while the user browses any tab. It is intentionally robust for audio-only
// media (e.g. YouTube audio): it never needs a video texture — title, transport
// and scrubber render purely off mpv properties + the player's loading label.
//
// Rendered only when there is *active media*:
//   active_player_idx < players.items.len  AND  provider == .mpv
//   AND (p.has_metadata OR p.loading_label_len > 0)
// On the `.player` route the full in-player controls (renderLiquidGlassOverlay)
// already show, so we skip the bar there to avoid a duplicate transport. (Shell
// also gates this whole tray off the player route, but we guard here too.)

/// Returns the active mpv player when there is loaded/loading media to control,
/// else null. All callers MUST treat null as "no media bar". Player access is
/// guarded by the active-idx bound check before any indexing.
fn activeMediaPlayer() ?*player.MediaPlayer {
    if (state.app.active_player_idx >= state.app.players.items.len) return null;
    const p = state.app.players.items[state.app.active_player_idx];
    if (p.provider != .mpv) return null;
    // "Active media" mirrors the scrubber/overlay heuristic: metadata loaded,
    // or a loading label present (covers the audio-only / still-buffering case).
    if (!p.has_metadata and p.loading_label_len == 0) return null;
    return p;
}

/// The ~100px now-playing bar. Caller guarantees `p` is the active mpv player.
fn renderNowPlayingBar(p: *player.MediaPlayer) void {
    const show_media_title = footer_pure.showMediaTitleInControls(@import("builtin").os.tag == .macos);
    const text = @import("../core/text.zig");
    const queue = @import("../services/queue.zig");
    const transparent = theme.transparent;
    const now_ms = @import("../core/io_global.zig").milliTimestamp();

    // ── Transport state (cheap, every frame) ──
    // Pause mirrors mpv "pause" via the player worker (cached_paused) — no
    // per-frame mpv IPC read.
    const playback = p.playbackSnapshot();
    const is_paused = playback.paused;
    const percent_pos = playback.percent();
    const time_pos = playback.time_pos;
    const duration = playback.duration;
    const volume = playback.volume;

    // ── Full-width dock: scrubber above a balanced three-zone transport row. ──
    var bar = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 },
        .min_size_content = .{ .w = 0, .h = 86 },
        .max_size_content = .{ .w = 0, .h = 86 },
    });
    defer bar.deinit();

    // ── Row 1: scrubber + chapter pips (reused, identical seek behavior) ──
    renderScrubber(p, percent_pos, time_pos, duration, now_ms);

    // ── Row 2: [thumb + title] | [transport] | [time] | [volume] | [queue] ──
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = 48 },
        .max_size_content = .{ .w = 0, .h = 48 },
        .padding = .{ .x = theme.spacing.md, .y = theme.spacing.xs, .w = theme.spacing.md, .h = theme.spacing.xs },
    });
    defer row.deinit();

    // Condense secondary controls before they can push Stop/Close off a small
    // laptop viewport (or a larger UI scale). Keep title and transport usable.
    const bar_pt = @import("../core/scale_pure.zig").layoutPoints(row.data().rect.w, state.app.ui_scale);
    const compact = bar_pt < 760;
    const narrow = bar_pt < 640;
    const show_volume = !compact;
    const show_queue = !narrow;
    const show_skip = bar_pt >= 420;
    const side_min: f32 = if (narrow) 104.0 else 150.0;
    const side_w: f32 = std.math.clamp(bar_pt * 0.28, side_min, 360.0);

    var wd: dvui.WidgetData = undefined;

    // ── Other desktops retain context; macOS uses the native titlebar. ──
    if (show_media_title) {
        var left = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_y = 0.5,
            .min_size_content = .{ .w = side_w, .h = 0 },
            .max_size_content = .{ .w = side_w, .h = 48 },
            .corners = dvui.CornerRect.all(theme.radius.sm),
        });
        defer left.deinit();
        if (dvui.clicked(left.data(), .{})) state.app.router.navigate(.player);
        components.tip(@src(), left.data().*, i18n.t(.player_open));

        // Advance now-playing audio cover art (podcast/radio) — idempotent, so
        // the art still appears here even when the player grid isn't on screen.
        p.tickNowPlayingArt();

        // Thumbnail priority: now-playing audio cover, then any mpv-exposed
        // thumbnail, else a music/film glyph.
        if (p.np_art_tex) |np_tex| {
            _ = dvui.image(@src(), .{ .source = .{ .texture = np_tex } }, .{
                .min_size_content = .{ .w = 30, .h = 30 },
                .max_size_content = .{ .w = 30, .h = 30 },
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
            });
        } else if (p.thumb_texture != null) {
            _ = dvui.image(@src(), .{ .source = .{ .texture = p.thumb_texture.? } }, .{
                .min_size_content = theme.iconSize(.xl),
                .max_size_content = .{ .w = 32, .h = 32 },
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
            });
        } else {
            _ = dvui.icon(@src(), "np-glyph", icons.tvg.lucide.music, .{}, .{
                .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
                .min_size_content = .{ .w = 22, .h = 22 },
                .max_size_content = .{ .w = 22, .h = 22 },
                .gravity_y = 0.5,
                .margin = .{ .x = 4, .y = 0, .w = theme.spacing.sm, .h = 0 },
            });
        }

        // Title + optional subtitle stacked vertically. Prefer the rich
        // now-playing title (podcast episode / station); fall back to the load
        // label (works for any audio-only stream), else a generic label.
        var txt_col = dvui.box(@src(), .{ .dir = .vertical }, .{ .gravity_y = 0.5 });
        defer txt_col.deinit();

        const raw_title = if (p.np_title_len > 0)
            p.np_title[0..p.np_title_len]
        else if (p.loading_label_len > 0)
            p.loading_label[0..p.loading_label_len]
        else
            "Now Playing";
        // safeUtf8Buf (not plain safeUtf8): these buffers are mutated by workers,
        // so validating a slice into the live buffer can still let dvui re-read
        // mutated bytes mid-frame. Snapshot a stable copy first.
        var nt_buf: [128]u8 = undefined;
        var title = text.safeUtf8Buf(raw_title, &nt_buf);
        const title_width = @max(@as(f32, 0), side_w - 42);
        const font = theme.mediaTitleFont(title, dvui.themeGet().font_body);
        var end: usize = title.len;
        _ = font.textSizeEx(title, .{ .max_width = @max(0, title_width - font.textSizeEx("…", .{}).w), .end_idx = &end });
        var clipped: [128]u8 = undefined;
        title = footer_pure.compactTitle(&clipped, title, end);
        _ = dvui.label(@src(), "{s}", .{title}, .{
            .font = font,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
            .gravity_y = 0,
        });

        // Subtitle (show name / station codec·bitrate·country) — secondary tone,
        // only for now-playing audio, ellipsized to keep the left block bounded.
        if (p.np_subtitle_len > 0) {
            var st_buf: [192]u8 = undefined;
            var sub = text.safeUtf8Buf(p.np_subtitle[0..p.np_subtitle_len], &st_buf);
            const sub_font = theme.mediaTitleFont(sub, dvui.themeGet().font_body.withSize(11));
            var sub_end: usize = sub.len;
            _ = sub_font.textSizeEx(sub, .{ .max_width = @max(0, title_width - sub_font.textSizeEx("…", .{}).w), .end_idx = &sub_end });
            var sub_clip: [192]u8 = undefined;
            sub = footer_pure.compactTitle(&sub_clip, sub, sub_end);
            _ = dvui.label(@src(), "{s}", .{sub}, .{
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
                .font = sub_font,
                .gravity_y = 0,
            });
        }
    }

    // ── Center: transport (Previous | Play/Pause | Next) ──
    {
        var center = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_y = 0.5,
            .gravity_x = 0,
            .expand = if (show_media_title) .horizontal else .none,
        });
        defer center.deinit();

        if (show_media_title) {
            var sp = dvui.box(@src(), .{}, .{ .expand = .horizontal });
            sp.deinit();
        }

        if (show_skip) {
            // Previous — best-effort. No prev-queue API, so use mpv playlist-prev
            // (handles internal playlists / torrent files); harmless otherwise.
            if (dvui.buttonIcon(@src(), "np-prev", icons.tvg.lucide.@"skip-back", .{}, .{}, .{
                .data_out = &wd,
                .color_fill = @import("color_compat.zig").wrap(transparent),
                .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
                .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                .border = dvui.Rect.all(0),
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .padding = .{ .x = 7, .y = 7, .w = 7, .h = 7 },
                .min_size_content = .{ .w = 34, .h = 34 },
                .max_size_content = .{ .w = 34, .h = 34 },
            })) {
                _ = c.mpv.mpv_command_string(p.mpv_ctx, "playlist-prev");
            }
            components.tip(@src(), wd, i18n.t(.player_previous));
        }

        // Play / Pause — the single accent affordance.
        const toggle_icon = if (is_paused) icons.tvg.lucide.play else icons.tvg.lucide.pause;
        if (dvui.buttonIcon(@src(), "np-pp", toggle_icon, .{}, .{}, .{
            .data_out = &wd,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.accent),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_on_accent),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.all(theme.radius.pill),
            .gravity_y = 0.5,
            .padding = .{ .x = 6, .y = 4, .w = 6, .h = 4 },
            .min_size_content = .{ .w = 40, .h = 40 },
            .max_size_content = .{ .w = 40, .h = 40 },
            .margin = .{ .x = theme.spacing.sm, .y = 0, .w = theme.spacing.sm, .h = 0 },
        })) {
            p.togglePause();
        }
        components.tip(@src(), wd, i18n.t(.player_play_pause));
        if (@import("builtin").is_test) media_layout_for_test.dock_play = wd.borderRectScale().r;

        if (show_skip) {
            // Next — plays the next unplayed queue item.
            if (dvui.buttonIcon(@src(), "np-next", icons.tvg.lucide.@"skip-forward", .{}, .{}, .{
                .data_out = &wd,
                .color_fill = @import("color_compat.zig").wrap(transparent),
                .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
                .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                .border = dvui.Rect.all(0),
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .gravity_y = 0.5,
                .padding = .{ .x = 7, .y = 7, .w = 7, .h = 7 },
                .min_size_content = .{ .w = 34, .h = 34 },
                .max_size_content = .{ .w = 34, .h = 34 },
            })) {
                queue.playNextUnplayed(p);
            }
            components.tip(@src(), wd, i18n.t(.player_next_from_queue));
        }

        if (show_media_title) {
            var sp = dvui.box(@src(), .{}, .{ .expand = .horizontal });
            sp.deinit();
        }
    }

    // ── Right: volume, queue, open-player, close. Matches the left zone width
    // so the transport remains centered in the whole window. ──
    const dock_transport = footer_pure.transportState(p.is_loading, playback.paused, playback.paused_for_cache);
    if (!show_media_title and footer_pure.transportBusy(dock_transport)) {
        _ = dvui.label(@src(), "{s}", .{footer_pure.transportLabel(dock_transport)}, .{ .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary), .gravity_y = 0.5 });
    }
    var right = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_y = 0.5,
        .expand = if (show_media_title) .none else .horizontal,
        .min_size_content = .{ .w = if (show_media_title) side_w else 0, .h = 0 },
        .max_size_content = .{ .w = if (show_media_title) side_w else std.math.floatMax(f32), .h = 48 },
    });
    defer right.deinit();
    {
        var sp = dvui.box(@src(), .{}, .{ .expand = .horizontal });
        sp.deinit();
    }

    if (show_volume) {
        _ = dvui.icon(@src(), "np-vol-ic", icons.tvg.lucide.@"volume-2", .{}, .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .min_size_content = theme.iconSize(.sm),
            .max_size_content = .{ .w = 16, .h = 16 },
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = theme.spacing.xs, .h = 0 },
        });
        var vol_val: f32 = footer_pure.volumeFraction(volume);
        if (dvui.slider(@src(), .{ .fraction = &vol_val }, .{
            .min_size_content = .{ .w = 90, .h = 4 },
            .max_size_content = .{ .w = 90, .h = 4 },
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .corners = dvui.CornerRect.all(theme.radius.xs),
            .gravity_y = 0.5,
            .background = true,
            .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
        })) {
            var vc: [64]u8 = undefined;
            if (@import("opal-fmt").bufPrintZ(&vc, "set volume {d}", .{@as(i32, @intFromFloat(vol_val * 100.0))})) |cmd| {
                _ = c.mpv.mpv_command_string(p.mpv_ctx, cmd.ptr);
            } else |_| {}
        }
    }

    // Queue / playlist is secondary to transport and Stop on small screens.
    if (show_queue) {
        var q_buf: [16]u8 = undefined;
        const q_label = std.fmt.bufPrint(&q_buf, "{d}", .{queue.queue_count}) catch "";
        if (pickerIconChip(@src(), 720, icons.tvg.lucide.@"list-music", q_label, queue.queue_count > 0, "Queue / playlist", .none)) {
            state.app.router.navigate(.player);
        }
        // Inline torrent-files dropdown (no-op when single file / no torrent).
        var pl_menu = dvui.menu(@src(), .horizontal, .{ .gravity_y = 0.5 });
        defer pl_menu.deinit();
        playlistDropdownMenu(p);
    }

    if (dvui.buttonIcon(@src(), "np-open-player", icons.tvg.lucide.@"maximize-2", .{}, .{}, .{
        .data_out = &wd,
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .border = dvui.Rect.all(0),
        .corners = dvui.CornerRect.all(theme.radius.sm),
        .gravity_y = 0.5,
        .min_size_content = .{ .w = 32, .h = 32 },
        .max_size_content = .{ .w = 32, .h = 32 },
    })) {
        state.app.router.navigate(.player);
    }
    components.tip(@src(), wd, i18n.t(.player_open_full));

    // Closing the media player is not pausing: use the same removal path as
    // the in-player X so mpv stops and this bar disappears on the next frame.
    if (dvui.buttonIcon(@src(), "np-close", icons.tvg.lucide.x, .{}, .{}, .{
        .data_out = &wd,
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .border = dvui.Rect.all(0),
        .corners = dvui.CornerRect.all(theme.radius.sm),
        .gravity_y = 0.5,
        .min_size_content = .{ .w = 30, .h = 30 },
        .max_size_content = .{ .w = 30, .h = 30 },
    })) {
        state.app.pending_remove_player_idx = @as(i32, @intCast(state.app.active_player_idx));
    }
    components.tip(@src(), wd, i18n.t(.player_stop_close));
    if (@import("builtin").is_test) media_layout_for_test.dock_close = wd.borderRectScale().r;
}

/// The thin torrent-activity strip — unchanged from the original tray. Rendered
/// below the now-playing bar (or alone, when nothing is playing).
fn renderTorrentActivityStrip() void {

    // Tally first — the strip only earns its space when a torrent is actually
    // present. Otherwise it sat at the bottom forever reading "0 Active / 0 Peers".
    //
    // This ran a torrent_poll for EVERY player on EVERY non-player tab, every
    // frame (~30fps). Cache the aggregate at ~2Hz. A cheap per-frame signature
    // over the players' torrent ids (no IPC) forces an immediate refresh when a
    // torrent is added / removed / switched; otherwise we serve the last tally.
    const Cache = struct {
        var last_ms: i64 = 0;
        var sig: u64 = 0;
        var total_dl: f32 = 0.0;
        var total_peers: i32 = 0;
        var total_active: i32 = 0;
        var any_torrent: bool = false;
    };
    const now_ms = @import("../core/io_global.zig").milliTimestamp();
    const active_tid: i32 = if (state.app.active_player_idx < state.app.players.items.len)
        state.app.players.items[state.app.active_player_idx].current_torrent_id
    else
        -1;
    const on_player_route = state.app.router.current == .player;
    var sig: u64 = 0;
    for (state.app.players.items) |p| {
        if (p.is_torrent and footer_pure.showTorrentActivity(on_player_route, active_tid, p.current_torrent_id)) {
            sig = sig *% 31 +% @as(u64, @intCast(p.current_torrent_id)) +% 1;
            sig = sig *% 31 +% @as(u64, @bitCast(@as(i64, p.selected_file_idx)));
        }
    }
    if (Cache.sig != sig or now_ms - Cache.last_ms > 500) {
        Cache.sig = sig;
        Cache.last_ms = now_ms;
        var total_dl: f32 = 0.0;
        var total_peers: i32 = 0;
        var total_active: i32 = 0;
        var any_torrent = false;
        for (state.app.players.items) |p| {
            if (p.is_torrent and footer_pure.showTorrentActivity(on_player_route, active_tid, p.current_torrent_id)) {
                any_torrent = true;
                var dl_rate: i32 = 0;
                var peers: i32 = 0;
                var pct: f32 = 0;
                _ = c.mpv.torrent_poll(state.torrentSession(), p.current_torrent_id, p.selected_file_idx, null, 0, &pct, &dl_rate, &peers);
                total_dl += @as(f32, @floatFromInt(dl_rate));
                total_peers += peers;
                if (dl_rate > 0) total_active += 1;
            }
        }
        Cache.total_dl = total_dl;
        Cache.total_peers = total_peers;
        Cache.total_active = total_active;
        Cache.any_torrent = any_torrent;
    }
    const total_dl = Cache.total_dl;
    const total_peers = Cache.total_peers;
    const total_active = Cache.total_active;
    const any_torrent = Cache.any_torrent;

    if (!any_torrent) return; // no bottom bar when there's nothing to report

    var b = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .border = dvui.Rect{ .x = 0, .y = 1, .w = 0, .h = 0 },
        .padding = .{ .x = theme.spacing.sm, .y = 1, .w = theme.spacing.sm, .h = 1 },
    });
    defer b.deinit();

    // Status glyphs are plain icons, not buttons: they were no-op buttonIcons
    // that showed a hand cursor and took focus without doing anything.
    // Single accent — the leading "Active" indicator. Everything else reads
    // on the neutral text ramp (rate brightens to text_primary when live).
    dvui.icon(@src(), "", icons.tvg.lucide.activity, .{}, .{
        .gravity_y = 0.5,
        .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
        .min_size_content = theme.iconSize(.sm),
        .margin = dvui.Rect.all(4),
        .padding = dvui.Rect.all(2),
    });
    _ = dvui.label(@src(), "{d} Active", .{total_active}, .{ .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary), .gravity_y = 0.5 });

    {
        var spacer = dvui.box(@src(), .{}, .{ .expand = .horizontal });
        spacer.deinit();
    }

    const mb_s = total_dl / (1024.0 * 1024.0);
    const rate_color = if (mb_s > 0.1) theme.colors.text_primary else theme.colors.text_tertiary;
    dvui.icon(@src(), "", icons.tvg.lucide.download, .{}, .{
        .gravity_y = 0.5,
        .color_text = @import("color_compat.zig").wrap(rate_color),
        .min_size_content = theme.iconSize(.sm),
        .margin = dvui.Rect.all(4),
        .padding = dvui.Rect.all(2),
    });
    var mb_str: [32]u8 = undefined;
    if (@import("opal-fmt").bufPrintZ(&mb_str, "{d:.2} MB/s", .{mb_s})) |msg| {
        _ = dvui.label(@src(), "{s}", .{msg}, .{
            .color_text = @import("color_compat.zig").wrap(rate_color),
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
        });
    } else |_| {}

    dvui.icon(@src(), "", icons.tvg.lucide.users, .{}, .{
        .gravity_y = 0.5,
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        .min_size_content = theme.iconSize(.sm),
        .margin = dvui.Rect.all(4),
        .padding = dvui.Rect.all(2),
    });
    _ = dvui.label(@src(), "{d} Peers", .{total_peers}, .{ .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary), .gravity_y = 0.5 });
}

/// The persistent bottom tray, rendered across every non-player tab by shell.zig.
/// Vertical stack:
///   [ NOW-PLAYING media bar — only when there is active media ]
///   [ thin torrent-activity strip — always, unchanged ]
/// When nothing is playing the tray looks exactly as it did before.
pub fn renderGlobalBottomTray() void {
    var stack = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer stack.deinit();

    // Media bar: only with active media, and never on the player route (the
    // in-player overlay owns transport there). Player access is guarded inside
    // activeMediaPlayer() before any indexing.
    if (state.app.router.current != .player) {
        if (activeMediaPlayer()) |p| {
            renderNowPlayingBar(p);
        }
    }

    renderTorrentActivityStrip();
}

/// One-shot "Resume last played?" banner shown on launch (top-center, below the
/// navbar). Resume reopens the saved link; the per-media seek (player.zig) jumps
/// to the stored position. Armed in main.zig from watch history. Dismisses itself
/// the moment anything is playing — including right after Resume opens a player.
pub fn renderResumePrompt() void {
    if (!state.app.resume_prompt_active) return;
    if (state.app.players.items.len > 0) {
        state.app.resume_prompt_active = false;
        return;
    }

    var anchor = dvui.overlay(@src(), .{ .expand = .both });
    defer anchor.deinit();

    // Fade in like the toast — the banner is the first thing a returning user
    // sees; popping in fully formed read as a glitch.
    var prompt_fade = dvui.animate(@src(), .{ .kind = .alpha, .duration = theme.motionDuration(theme.motion.base), .easing = theme.motion.enter }, .{ .expand = .both });
    defer prompt_fade.deinit();

    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = 0.5,
        .gravity_y = 0.08,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .corners = dvui.CornerRect.all(theme.radius.lg),
        .padding = .{ .x = theme.spacing.lg, .y = theme.spacing.sm, .w = theme.spacing.sm, .h = theme.spacing.sm },
        .box_shadow = .{
            .color = theme.colors.shadow,
            .offset = .{ .x = 0, .y = 4 },
            .fade = 20,
        },
    });
    defer bar.deinit();

    _ = dvui.icon(@src(), "", icons.tvg.lucide.play, .{}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
        .min_size_content = theme.iconSize(.sm),
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
    });

    var lb: [128]u8 = undefined;
    const label = @import("../core/text.zig").safeUtf8Buf(state.app.resume_prompt_label[0..state.app.resume_prompt_label_len], &lb);
    var msg_buf: [200]u8 = undefined;
    // Seconds-accurate rows show the exact timestamp ("Resume … at 43:12?");
    // legacy percent-only rows keep the percent form. formatDuration casts to
    // unsigned before {d:0>2} — zero-padded SIGNED ints print a forced "+".
    var ts_buf: [16]u8 = undefined;
    const ts = @import("../services/youtube_pure.zig").formatDuration(@intFromFloat(@max(state.app.resume_prompt_pos_secs, 0)), &ts_buf);
    const msg = if (state.app.resume_prompt_session)
        "Restore your previous session?"
    else if (ts.len > 0)
        std.fmt.bufPrint(&msg_buf, "Resume \u{201c}{s}\u{201d} at {s}?", .{ label, ts }) catch label
    else
        std.fmt.bufPrint(&msg_buf, "Resume \u{201c}{s}\u{201d} \u{b7} {d}%", .{ label, state.app.resume_prompt_pct }) catch label;
    _ = dvui.label(@src(), "{s}", .{msg}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = theme.spacing.md, .h = 0 },
    });

    if (dvui.button(@src(), if (state.app.resume_prompt_session) "Restore" else "Resume", .{}, .{
        .color_fill = @import("color_compat.zig").wrap(theme.colors.accent),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_on_accent),
        .corners = theme.dims.rad_sm,
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = theme.spacing.xs, .h = 0 },
    })) {
        // loadContent creates a player if none exists on a cold start.
        if (state.app.resume_prompt_session) {
            if (state.app.session_restore_count > 0) {
                @import("../services/tmdb.zig").armStoredEpisode(state.app.session_tv_id, state.app.session_tv_season, state.app.session_tv_episode, state.app.session_restore_urls[0][0..state.app.session_restore_lens[0]]);
                @import("../services/browser.zig").resumePlayback(state.app.session_restore_urls[0][0..state.app.session_restore_lens[0]]);
                if (state.app.active_player_idx < state.app.players.items.len) {
                    const p = state.app.players.items[state.app.active_player_idx];
                    p.restore_session_position = state.app.session_position;
                    p.resume_position_secs = state.app.session_position;
                    if (p.is_torrent and state.app.session_file_idx >= 0)
                        p.selected_file_idx = state.app.session_file_idx;
                    p.restore_session_paused = state.app.session_paused;
                    p.restore_session_speed = state.app.session_speed;
                    p.resume_seeked = false;
                }
            }
            state.app.router.navigate(state.app.session_route);
        } else {
            @import("../services/browser.zig").resumePlayback(state.app.resume_prompt_link[0..state.app.resume_prompt_link_len]);
        }
        state.app.resume_prompt_active = false;
    }

    // "\u{2715}" (✕) is not in the UI font and rendered as tofu — the
    // dismiss affordance is a lucide x icon button instead.
    const dismissed = if (state.app.resume_prompt_session)
        dvui.button(@src(), "Start Fresh", .{}, .{
            .color_fill = @import("color_compat.zig").wrap(theme.transparent),
            .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
            .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
            .border = dvui.Rect.all(0),
            .corners = theme.dims.rad_sm,
            .gravity_y = 0.5,
        })
    else
        components.iconButton(@src(), icons.tvg.lucide.x, i18n.t(.common_dismiss), false);
    if (dismissed) {
        if (state.app.resume_prompt_session) {
            state.app.session_saved = false;
            state.app.session_restore_count = 0;
            state.app.router.navigate(.home);
            state.app.config_dirty = true;
        }
        state.app.resume_prompt_active = false;
    }
}

pub var toast_rect_for_test: dvui.Rect = .{};
pub fn renderToast() void {
    if (state.app.toast_len == 0) return;
    const now = @import("../core/io_global.zig").milliTimestamp();
    if (now >= state.app.toast_expire) {
        state.app.toast_len = 0;
        return;
    }

    // A toast is a layer above the page, not another layout child after its
    // vertically expanded content. Use the parent's visible content bounds,
    // converted to child coordinates so UI scaling and titlebars stay correct.
    const parent = dvui.parentGet();
    const visible = parent.data().contentRectScale().r;
    const origin = parent.screenRectScale(.{});
    var toast_anchor = dvui.overlay(@src(), .{ .rect = .{
        .x = (visible.x - origin.r.x) / origin.s,
        .y = (visible.y - origin.r.y) / origin.s,
        .w = visible.w / origin.s,
        .h = visible.h / origin.s,
    } });
    defer toast_anchor.deinit();
    if (@import("builtin").is_test) toast_rect_for_test = toast_anchor.data().rect;

    // Fade each toast in. id_extra keyed on the monotonic toast_seq so every new
    // toast gets a fresh widget id → firstFrame true → the fade re-triggers
    // (AnimateWidget only auto-starts on the first frame of a given id). Using a
    // counter (not toast_expire) means back-to-back toasts still each fade in.
    var toast_fade = dvui.animate(@src(), .{ .kind = .alpha, .duration = theme.motionDuration(theme.motion.base), .easing = theme.motion.enter }, .{
        .id_extra = @as(usize, @truncate(state.app.toast_seq)),
        .expand = .both,
    });
    defer toast_fade.deinit();

    // Fade OUT over the final motion.base window instead of popping away.
    // Self-drive repaints through the fade (and request the expiry frame) so
    // the exit animates even when nothing else refreshes the UI.
    const remaining_ms = state.app.toast_expire - now;
    const fade_out_ms: i64 = @divTrunc(theme.motionDuration(theme.motion.base), 1000);
    if (remaining_ms <= fade_out_ms) {
        const t: f32 = @as(f32, @floatFromInt(remaining_ms)) / @as(f32, @floatFromInt(fade_out_ms));
        const prev = dvui.alpha(theme.motion.exit(std.math.clamp(t, 0.0, 1.0)));
        defer dvui.alphaSet(prev);
        dvui.refresh(null, @src(), null);
        renderToastBody();
        return;
    }
    // Ask for a frame at the moment the fade-out should begin, so an idle UI
    // still starts the exit on time (timer arms a wakeup that many µs out).
    dvui.timer(toast_anchor.data().id, @intCast(@max(1, (remaining_ms - fade_out_ms) * 1000)));
    renderToastBody();
}

fn renderToastBody() void {

    // Semantic colors based on toast type
    const toast_color = switch (state.app.toast_type) {
        .info => theme.colors.accent,
        .success => theme.colors.success,
        .warning => theme.colors.warning,
        .err => theme.colors.danger,
    };
    const toast_icon = switch (state.app.toast_type) {
        .info => icons.tvg.lucide.info,
        .success => icons.tvg.lucide.@"circle-check-big",
        .warning => icons.tvg.lucide.info,
        .err => icons.tvg.lucide.x,
    };

    // Toast container — top-center, flat elevated surface + one soft shadow.
    // No colored border; the type is conveyed by the icon hue alone.
    var toast_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = 0.5,
        .gravity_y = 0.06,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .corners = dvui.CornerRect.all(theme.radius.lg),
        .padding = .{ .x = theme.spacing.lg, .y = theme.spacing.md, .w = theme.spacing.lg, .h = theme.spacing.md },
        .box_shadow = .{
            .color = theme.colors.shadow,
            .offset = .{ .x = 0, .y = 4 },
            .fade = 20,
        },
    });
    defer toast_box.deinit();

    // Icon prefix — color carries the (transient) toast type signal.
    _ = dvui.icon(@src(), "", toast_icon, .{}, .{
        .color_text = @import("color_compat.zig").wrap(toast_color),
        .min_size_content = .{ .w = 14, .h = 14 },
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = theme.spacing.xs, .h = 0 },
    });

    // Toast text is written by background workers (subtitle/streamlink/cast) and
    // @min-truncated at 127 bytes — validate a snapshot copy so a non-UTF-8 or
    // mid-codepoint byte can't panic dvui.
    var tb: [128]u8 = undefined;
    _ = dvui.label(@src(), "{s}", .{@import("../core/text.zig").safeUtf8Buf(state.app.toast_buf[0..state.app.toast_len], &tb)}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .gravity_y = 0.5,
    });
}

/// Stats for Nerds — semi-transparent HUD in top-left corner.
/// Toggle with Ctrl+I (already wired in input.zig as media_info_open toggle —
/// this overlay uses a separate `stats_overlay_open` flag).
pub fn renderStatsOverlay() void {
    if (!state.app.stats_overlay_open) return;
    if (state.app.active_player_idx >= state.app.players.items.len) return;
    const p = state.app.players.items[state.app.active_player_idx];
    if (p.provider != .mpv) return;

    var overlay_anchor = dvui.overlay(@src(), .{ .expand = .both });
    defer overlay_anchor.deinit();

    var stats_box = dvui.box(@src(), .{ .dir = .vertical }, .{
        .gravity_x = 0.02,
        .gravity_y = 0.04,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .corners = dvui.CornerRect.all(theme.radius.lg),
        .padding = .{ .x = theme.spacing.md, .y = theme.spacing.sm, .w = theme.spacing.md, .h = theme.spacing.sm },
        .min_size_content = .{ .w = 220, .h = 0 },
        .box_shadow = .{
            .color = theme.colors.shadow,
            .offset = .{ .x = 0, .y = 4 },
            .fade = 20,
        },
    });
    defer stats_box.deinit();

    // Title — the single accent in this overlay.
    _ = dvui.label(@src(), "Stats for Nerds", .{}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
        .margin = .{ .x = 0, .y = 0, .w = 0, .h = theme.spacing.xs },
    });

    // SNAPSHOT the mpv reads (500ms TTL + a timer tick): ~10 synchronous
    // property reads per frame — 3 of them allocating string reads — contended
    // with the demux/render threads for the whole time the overlay was open.
    // Live stats still update twice a second, which is what the eye can use.
    const stat_props = [_][2][]const u8{
        .{ "video-codec", "Video" },
        .{ "audio-codec-name", "Audio" },
        .{ "hwdec-current", "HW Dec" },
    };
    const Snap = struct {
        var res: [48]u8 = undefined;
        var res_len: usize = 0;
        var br: [48]u8 = undefined;
        var br_len: usize = 0;
        var drop: [24]u8 = undefined;
        var drop_len: usize = 0;
        var strs: [stat_props.len][64]u8 = undefined;
        var str_lens: [stat_props.len]usize = @splat(0);
        var last_ms: i64 = 0;
        var last_ctx: usize = 0;
    };
    const now_ms = @import("../core/io_global.zig").milliTimestamp();
    const ctx_key = @intFromPtr(p.mpv_ctx);
    if (now_ms - Snap.last_ms > 500 or Snap.last_ctx != ctx_key) {
        Snap.last_ms = now_ms;
        Snap.last_ctx = ctx_key;

        var w: i64 = 0;
        var h: i64 = 0;
        var fps: f64 = 0;
        _ = c.mpv.mpv_get_property(p.mpv_ctx, "width", c.mpv.MPV_FORMAT_INT64, &w);
        _ = c.mpv.mpv_get_property(p.mpv_ctx, "height", c.mpv.MPV_FORMAT_INT64, &h);
        _ = c.mpv.mpv_get_property(p.mpv_ctx, "estimated-vf-fps", c.mpv.MPV_FORMAT_DOUBLE, &fps);
        Snap.res_len = if (std.fmt.bufPrint(&Snap.res, "{d}×{d} @ {d:.1} fps", .{ w, h, fps })) |sres| sres.len else |_| 0;

        var vbr: f64 = 0;
        var abr: f64 = 0;
        _ = c.mpv.mpv_get_property(p.mpv_ctx, "video-bitrate", c.mpv.MPV_FORMAT_DOUBLE, &vbr);
        _ = c.mpv.mpv_get_property(p.mpv_ctx, "audio-bitrate", c.mpv.MPV_FORMAT_DOUBLE, &abr);
        Snap.br_len = if (std.fmt.bufPrint(&Snap.br, "V: {d} kb/s  A: {d} kb/s", .{
            @as(i64, @intFromFloat(vbr / 1000.0)),
            @as(i64, @intFromFloat(abr / 1000.0)),
        })) |sbr| sbr.len else |_| 0;

        var dropped: i64 = 0;
        _ = c.mpv.mpv_get_property(p.mpv_ctx, "frame-drop-count", c.mpv.MPV_FORMAT_INT64, &dropped);
        Snap.drop_len = if (std.fmt.bufPrint(&Snap.drop, "{d}", .{dropped})) |sdrop| sdrop.len else |_| 0;

        for (stat_props, 0..) |prop, idx| {
            const val_ptr: ?[*:0]u8 = @ptrCast(c.mpv.mpv_get_property_string(p.mpv_ctx, @ptrCast(prop[0].ptr)));
            if (val_ptr) |vp| {
                const span = std.mem.span(vp);
                const n = @min(span.len, Snap.strs[idx].len);
                @memcpy(Snap.strs[idx][0..n], span[0..n]);
                Snap.str_lens[idx] = n;
                c.mpv.mpv_free(vp);
            } else {
                Snap.str_lens[idx] = 0;
            }
        }
    }
    // Tick a frame every 500ms while open so the numbers keep moving even
    // when nothing else repaints (re-arm pattern — 2 frames/s).
    const tick_id = stats_box.data().id;
    if (dvui.timerDoneOrNone(tick_id)) dvui.timer(tick_id, 500_000);

    renderStatRow("Resolution", Snap.res[0..Snap.res_len], 0);
    renderStatRow("Bitrate", Snap.br[0..Snap.br_len], 1);
    renderStatRow("Dropped", Snap.drop[0..Snap.drop_len], 2);
    for (stat_props, 0..) |prop, idx| {
        if (Snap.str_lens[idx] > 0) {
            renderStatRow(prop[1], @import("../core/text.zig").safeUtf8(Snap.strs[idx][0..Snap.str_lens[idx]]), idx + 10);
        } else {
            renderStatRow(prop[1], "—", idx + 10);
        }
    }
}

fn renderStatRow(label: []const u8, value: []const u8, id_extra: usize) void {
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .padding = .{ .x = 0, .y = 1, .w = 0, .h = 1 },
    });
    defer row.deinit();

    _ = dvui.label(@src(), "{s}", .{label}, .{
        .id_extra = id_extra + 100,
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .min_size_content = .{ .w = 80, .h = 0 },
    });
    _ = dvui.label(@src(), "{s}", .{value}, .{
        .id_extra = id_extra + 200,
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
    });
}
