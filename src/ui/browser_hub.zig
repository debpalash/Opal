//! Native browser page with pairing, shared pages and streams in a modal.
//! Shared content is rendered from bounded, user-approved snapshots.

const brands = @import("brands.zig");
const std = @import("std");
const i18n = @import("../core/i18n.zig");
const dvui = @import("dvui");
const icons = @import("icons");
const theme = @import("theme.zig");
const surfaces = @import("service_surfaces.zig");
const components = @import("components.zig");
const state = @import("../core/state.zig");
const io_global = @import("../core/io_global.zig");
const link = @import("../services/browser_link.zig");
const link_pure = @import("../services/browser_link_pure.zig");
const shared = @import("../services/browser_page.zig");
const view_pure = @import("../services/browser_hub_view_pure.zig");
const wanted = @import("../services/wanted.zig");
const wanted_pure = @import("../services/wanted_pure.zig");

const ROW_H: f32 = 34;

var links: [link_pure.MAX_LINKS]link.Link = undefined;
var link_count: usize = 0;
var last_load_ms: i64 = 0;
var page: shared.UiView = .{};
var seen_page_id: u32 = 0;
var title_buf: [link_pure.MAX_TITLE + 1]u8 = std.mem.zeroes([link_pure.MAX_TITLE + 1]u8);
var message_buf: [160]u8 = undefined;
var message_len: usize = 0;
var workspace_open = false;
pub var workspace_modal_for_test: dvui.Rect.Physical = .{};
pub var test_title_entry_rect: dvui.Rect.Physical = .{};

/// Offline pixel tests render fixed data instead of reading the database and
/// the shared-page store.
pub const Fixture = struct {
    links: []const link.Link = &.{},
    page: shared.UiView = .{},
    pairing: link.PairingView = .{},
    now: i64 = 0,
};
var fixture_for_test: ?Fixture = null;

pub fn setRenderFixtureForTest(fixture: ?Fixture) void {
    fixture_for_test = fixture;
    seen_page_id = 0;
    message_len = 0;
    workspace_open = false;
    last_load_ms = 0;
}

fn say(text: []const u8) void {
    message_len = @min(text.len, message_buf.len);
    @memcpy(message_buf[0..message_len], text[0..message_len]);
}

fn refresh() void {
    if (@import("builtin").is_test) {
        if (fixture_for_test) |f| {
            link_count = @min(f.links.len, links.len);
            @memcpy(links[0..link_count], f.links[0..link_count]);
            page = f.page;
            syncTitle();
            return;
        }
    }
    const now = io_global.milliTimestamp();
    if (now - last_load_ms >= 1500) {
        last_load_ms = now;
        link_count = link.list(&links);
    }
    shared.uiView(&page);
    syncTitle();
}

/// A newly shared page puts its title in the editable box once; edits stick
/// until the next share.
fn syncTitle() void {
    if (!page.present) {
        seen_page_id = 0;
        return;
    }
    if (page.page_id == seen_page_id) return;
    seen_page_id = page.page_id;
    @memset(&title_buf, 0);
    const t = page.titleSlice();
    const n = @min(t.len, title_buf.len - 1);
    @memcpy(title_buf[0..n], t[0..n]);
    message_len = 0;
}

// ── Actions ──

fn addToWanted() void {
    const text = std.mem.sliceTo(&title_buf, 0);
    const parsed = wanted_pure.parseRequest(text) orelse {
        say("Type a title first, e.g. Dune 2021 or Severance S02E03");
        return;
    };
    switch (wanted.add(.{ .kind = parsed.kind, .title = parsed.title, .year = parsed.year, .season = parsed.season, .episode = parsed.episode })) {
        .added => say("Added to Wanted. Opal will search and download it."),
        .exists => say("Already on the Wanted list"),
        .invalid => |why| say(why),
        .full => say("The Wanted list is full"),
        .unavailable => say("Not available right now"),
    }
    state.wakeUi();
}

fn findSources() void {
    const text = std.mem.trim(u8, std.mem.sliceTo(&title_buf, 0), " ");
    if (text.len == 0) {
        say("Type a title first");
        return;
    }
    state.navigateToTab(.Search);
    @import("../services/search.zig").submitQuery(text);
    state.showToast("Searching all sources…");
}

fn dismissPage() void {
    shared.dismiss();
    page = .{};
    seen_page_id = 0;
    message_len = 0;
}

fn playCandidate(c: *const shared.UiCand, queue_only: bool) void {
    _ = shared.playFromUi(page.page_id, c.id, queue_only) catch |e| {
        state.showToastTyped(switch (e) {
            error.stale, error.not_shared => "That page was replaced: share it again",
            error.missing => "That stream is not available",
            error.busy => "Opal is busy opening other media, try again",
        }, .warning);
        return;
    };
    if (queue_only) {
        state.showToastTyped("Queued", .success);
    } else {
        state.showToastTyped("Playing", .success);
    }
}

// ── Drawing ──

fn smallFont() dvui.Font {
    var f = dvui.themeGet().font_body;
    f.size = theme.font_size.small;
    return f;
}

fn availableWidth() f32 {
    const parent_width = dvui.parentGet().data().contentRect().w;
    if (parent_width > 0) return parent_width;
    return @import("../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale) - 60;
}

fn compactLayout() bool {
    return availableWidth() < 420;
}

fn narrowLayout() bool {
    return availableWidth() < 300;
}

fn cardBox(src: std.builtin.SourceLocation, id_extra: usize) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .vertical }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        .corners = theme.dims.rad_md,
        .border = dvui.Rect.all(1),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .padding = .{ .x = 14, .y = 10, .w = 14, .h = 10 },
        .margin = .{ .x = 0, .y = 0, .w = 0, .h = 10 },
    });
}

fn cardTitle(src: std.builtin.SourceLocation, text: []const u8, icon: []const u8) void {
    var row = dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .h = 8 } });
    defer row.deinit();
    _ = dvui.icon(@src(), "", icon, .{}, .{ .min_size_content = theme.iconSize(.sm), .color_text = @import("color_compat.zig").wrap(theme.colors.accent), .gravity_y = 0.5, .margin = .{ .w = 8 } });
    _ = dvui.label(src, "{s}", .{text}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .margin = .{ .x = 0, .y = 0, .w = 0, .h = 4 },
    });
}

/// Wrapped text. A plain dvui.label never wraps, so a long sentence would push
/// the whole card wider than the window.
fn note(src: std.builtin.SourceLocation, text: []const u8, color: dvui.Color) void {
    var tl = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .margin = .{ .x = 0, .y = 2, .w = 0, .h = 4 },
        .padding = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    });
    defer tl.deinit();
    tl.addText(text, .{ .color_text = @import("color_compat.zig").wrap(color) });
}

fn nowSeconds() i64 {
    if (@import("builtin").is_test) {
        if (fixture_for_test) |f| if (f.now != 0) return f.now;
    }
    return io_global.timestamp();
}

fn pairingNow() link.PairingView {
    if (@import("builtin").is_test) {
        if (fixture_for_test) |f| return f.pairing;
    }
    return link.pairingView();
}

fn renderBrowsers() void {
    var card = cardBox(@src(), 0);
    defer card.deinit();
    var identity = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .h = 12 } });
    surfaces.iconTile(@src(), icons.tvg.lucide.monitor, theme.colors.accent, 30);
    dvui.labelNoFmt(@src(), "Your browsers", .{}, .{ .font = dvui.themeGet().font_heading, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary), .gravity_y = 0.5, .margin = .{ .x = 10 } });
    identity.deinit();

    if (!state.app.web_remote_enabled) {
        note(@src(), "Browser access is off.", theme.colors.warning);
    }

    const now = nowSeconds();
    const compact = compactLayout();
    for (links[0..link_count], 0..) |*row, i| {
        var line = dvui.box(@src(), .{ .dir = if (compact) .vertical else .horizontal }, .{
            .id_extra = i,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = if (compact) ROW_H * 1.5 else ROW_H },
            .max_size_content = .{ .w = 100000, .h = if (compact) 100000 else ROW_H },
        });
        defer line.deinit();
        var name_row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        if (brands.forName(row.browserSlice())) |brand| dvui.icon(@src(), row.browserSlice(), brands.icon(brand), .{}, .{ .min_size_content = theme.iconSize(.sm), .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary), .gravity_y = if (compact) 0 else 0.5, .margin = .{ .w = 8 } });
        var seen_buf: [48]u8 = undefined;
        const seen = view_pure.seenText(&seen_buf, now, row.last_seen);
        const live = std.mem.eql(u8, seen, "connected");
        var name_buf: [96]u8 = undefined;
        const name = view_pure.clip(&name_buf, row.labelSlice(), if (compact) 24 else 40);
        _ = dvui.label(@src(), "{s}", .{name}, .{ .id_extra = i, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary), .gravity_y = if (compact) 0 else 0.5 });
        name_row.deinit();
        var browser_buf: [48]u8 = undefined;
        const browser = if (compact) view_pure.clip(&browser_buf, row.browserSlice(), 14) else row.browserSlice();
        if (compact) {
            _ = dvui.label(@src(), "{s} · {s}", .{ seen, browser }, .{
                .id_extra = i,
                .color_text = @import("color_compat.zig").wrap(if (live) theme.colors.success else theme.colors.text_secondary),
            });
        } else {
            _ = dvui.label(@src(), "{s}, {s}", .{ browser, seen }, .{
                .id_extra = i,
                .color_text = @import("color_compat.zig").wrap(if (live) theme.colors.success else theme.colors.text_secondary),
                .gravity_y = 0.5,
                .margin = .{ .x = 10, .y = 0, .w = 0, .h = 0 },
            });
        }
    }

    const view = pairingNow();
    if (link_count == 0) {
        note(@src(), if (view.active)
            "No browser paired yet. Install Opal Connect (extension/README.md), then enter this code on its setup page."
        else
            "Connect your browser to send pages and streams to Opal.", theme.colors.text_secondary);
    }
    if (view.active) {
        if (!@import("builtin").is_test) {
            // Re-arm once a second so the countdown moves under the gated frame loop.
            const tick_id = card.data().id;
            if (dvui.timerDoneOrNone(tick_id)) dvui.timer(tick_id, 1_000_000);
        }
        var big = dvui.themeGet().font_body;
        big.size = theme.font_size.title * 1.6;
        _ = dvui.label(@src(), "{s}", .{view.code[0..]}, .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
            .font = big,
            .margin = .{ .x = 0, .y = 4, .w = 0, .h = 2 },
        });
        note(@src(), "Expires in a couple of minutes; five wrong tries cancel it.", theme.colors.text_secondary);
    }
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .x = 0, .y = 4, .w = 0, .h = 0 } });
        defer row.deinit();
        if (!state.app.web_remote_enabled) {
            if (components.actionButton(@src(), "Open access settings", .primary, 31000)) {
                state.app.settings_tab = .WebUi;
                state.app.router.navigate(.settings);
            }
        } else if (components.actionButton(@src(), if (view.active) "New code" else "Pair a browser", .primary, 31000)) {
            if (!link.startPairing()) state.showToast("No entropy source: could not make a code");
        }
        if (view.active and components.actionButton(@src(), i18n.t(.common_cancel), .secondary, 31001)) link.cancelPairing();
    }
    const Help = struct {
        var open = false;
    };
    if (link_count == 0 and components.actionButton(@src(), if (Help.open) "Hide setup steps" else "Setup steps", .secondary, 31002)) Help.open = !Help.open;
    if (link_count == 0 and Help.open) {
        note(@src(), "Install steps: In Chrome or Edge, open chrome://extensions, enable Developer mode, then Load unpacked. In Firefox, open about:debugging and Load Temporary Add-on. Pair on the extension's setup page.", theme.colors.text_secondary);
    }
}

fn renderSharedPage() void {
    var card = cardBox(@src(), 1);
    defer card.deinit();
    const compact = compactLayout();
    const narrow = narrowLayout();
    cardTitle(@src(), "Shared page", icons.tvg.lucide.@"file-text");

    if (!page.present) {
        surfaces.iconTile(@src(), icons.tvg.lucide.send, theme.colors.text_secondary, 32);
        note(@src(), "Nothing shared. Use “Share this page with Opal” in your browser. Only pages you explicitly share are sent.", theme.colors.text_secondary);
        return;
    }

    var clip_buf: [200]u8 = undefined;
    _ = dvui.label(@src(), "{s}", .{view_pure.clip(&clip_buf, page.titleSlice(), 80)}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .min_size_content = .{ .w = 0, .h = 20 },
    });
    var where_buf: [200]u8 = undefined;
    _ = dvui.label(@src(), "{s}", .{view_pure.clip(&where_buf, page.whereSlice(), 90)}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .font = smallFont(),
    });
    var size_buf: [32]u8 = undefined;
    var info_buf: [256]u8 = undefined;
    note(@src(), std.fmt.bufPrint(&info_buf, "{s}. {s}", .{ view_pure.textSizeText(&size_buf, page.text_len), view_pure.agentsText(page.agents, state.app.browser_share_agents) }) catch "", theme.colors.text_tertiary);

    _ = dvui.label(@src(), "Title to use (edit it if the page title has extra words)", .{}, .{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .font = smallFont(),
    });
    {
        // The editor fills the card's available width. A fixed 420px entry
        // pushed the card sideways on compact windows.
        var erow = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer erow.deinit();
        if (@import("builtin").is_test and fixture_for_test != null) {
            // The offscreen capture harness loses the rest of the frame behind a
            // text entry here (it is fine in the app), so fixtures draw the same
            // box as a label. Typing is exercised live, not in this test.
            var placeholder = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = components.TOOLBAR_INPUT_H },
                .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .background = true,
                .padding = .{ .x = 8, .y = 3, .w = 8, .h = 3 },
                .margin = .{ .x = 0, .y = 2, .w = 0, .h = 6 },
            });
            _ = dvui.label(@src(), "{s}", .{view_pure.clip(&clip_buf, std.mem.sliceTo(&title_buf, 0), 34)}, .{
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
                .gravity_y = 0.5,
            });
            test_title_entry_rect = placeholder.data().borderRectScale().r;
            placeholder.deinit();
        } else {
            var te = dvui.textEntry(@src(), .{ .text = .{ .buffer = &title_buf }, .placeholder = "Movie or show: Dune 2021, Severance S02E03" }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = components.TOOLBAR_INPUT_H },
                .gravity_y = 0.5,
                .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                .border = dvui.Rect.all(1),
                .corners = theme.dims.rad_sm,
                .padding = .{ .x = 8, .y = 3, .w = 8, .h = 3 },
                .margin = .{ .x = 0, .y = 2, .w = 0, .h = 6 },
            });
            te.deinit();
        }
    }
    if (!narrow) {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        if (components.actionButton(@src(), "Add to Wanted", .primary, 31010)) addToWanted();
        if (components.actionButton(@src(), "Find sources", .secondary, 31011)) findSources();
        if (!compact and components.actionButton(@src(), "Dismiss", .secondary, 31012)) dismissPage();
    } else {
        if (components.actionButton(@src(), "Add to Wanted", .primary, 31010)) addToWanted();
        if (components.actionButton(@src(), "Find sources", .secondary, 31011)) findSources();
    }
    if (compact and components.actionButton(@src(), "Dismiss", .secondary, 31012)) dismissPage();
    if (message_len > 0) note(@src(), message_buf[0..message_len], theme.colors.text_secondary);
}

fn renderStreams() void {
    var card = cardBox(@src(), 2);
    defer card.deinit();
    var head: [48]u8 = undefined;
    cardTitle(@src(), std.fmt.bufPrint(&head, "Detected streams ({d})", .{if (page.present) page.cand_count else 0}) catch "Detected streams", icons.tvg.lucide.play);

    if (!page.present or page.cand_count == 0) {
        note(@src(), if (page.present)
            "No streams came with this page. In the extension turn on Detect media, press play on the page, then share it again."
        else
            "Share a page to find streams you can play or queue.", theme.colors.text_secondary);
        return;
    }
    const compact = compactLayout();
    for (page.cands[0..page.cand_count], 0..) |*c, i| {
        var line = dvui.box(@src(), .{ .dir = if (compact) .vertical else .horizontal }, .{
            .id_extra = i,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = if (compact) ROW_H * 2 else ROW_H },
            .max_size_content = .{ .w = 100000, .h = if (compact) 100000 else ROW_H },
        });
        defer line.deinit();
        var info = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        _ = dvui.label(@src(), "{s}", .{@tagName(c.kind)}, .{
            .id_extra = i,
            .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
            .gravity_y = if (compact) 0 else 0.5,
            .min_size_content = .{ .w = 44, .h = 0 },
        });
        var label_buf: [200]u8 = undefined;
        _ = dvui.label(@src(), "{s}", .{view_pure.clip(&label_buf, c.labelSlice(), if (compact) 23 else 34)}, .{
            .id_extra = i,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
            .gravity_y = if (compact) 0 else 0.5,
        });
        info.deinit();
        var acts = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .gravity_x = 1.0, .gravity_y = if (compact) 0 else 0.5 });
        defer acts.deinit();
        if (components.actionButton(@src(), "Play", .primary, 31100 + i)) playCandidate(c, false);
        if (components.actionButton(@src(), "Queue", .secondary, 31200 + i)) playCandidate(c, true);
    }
}

fn renderHub() void {
    refresh();

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var col = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = .{ .x = 16, .y = 12, .w = 16, .h = 16 },
    });
    defer col.deinit();

    if (!@import("builtin").is_test) {
        // New shares arrive from the server thread; poll gently so the card appears
        // without a mouse move even when the frame loop is idle.
        const id = col.data().id;
        if (dvui.timerDoneOrNone(id)) dvui.timer(id, 2_000_000);
    }

    var status_buf: [48]u8 = undefined;
    surfaces.badge(@src(), std.fmt.bufPrint(&status_buf, "{d} paired", .{link_count}) catch "Browsers", theme.colors.text_secondary);
    const width = availableWidth();
    const wide = width > 760;
    const browser_width = width * 0.36;
    var columns = dvui.box(@src(), .{ .dir = if (wide) .horizontal else .vertical }, .{ .expand = .horizontal });
    defer columns.deinit();
    var left = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = if (wide) .none else .horizontal, .min_size_content = .{ .w = if (wide) browser_width else 0 }, .max_size_content = .{ .w = if (wide) browser_width else std.math.floatMax(f32), .h = std.math.floatMax(f32) }, .margin = .{ .w = if (wide) 12 else 0 } });
    renderBrowsers();
    left.deinit();
    var right = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    renderSharedPage();
    renderStreams();
    right.deinit();
}

pub fn browsing() bool {
    adoptBridgeRequest();
    return true;
}

pub fn renderWorkspaceAction() bool {
    const clicked = components.iconButton(@src(), icons.tvg.lucide.@"panels-top-left", "Pair browsers, shared pages and detected streams", workspace_open);
    if (clicked) {
        workspace_open = !workspace_open;
        state.wakeUi();
    }
    return clicked;
}
pub fn openWorkspace() void {
    workspace_open = true;
    state.wakeUi();
}
pub fn dismissWhenInactive() void {
    if (state.app.router.current != .browse or state.app.browse_source != .Web) workspace_open = false;
}
pub fn renderWorkspaceModal() void {
    if (@import("builtin").is_test) workspace_modal_for_test = .{};
    if (!workspace_open) return;
    for (dvui.events()) |*event| {
        if (!event.handled and event.evt == .key and event.evt.key.code == .escape and event.evt.key.action == .down) {
            event.handled = true;
            workspace_open = false;
            return;
        }
    }
    const size = theme.fitWindowSize(.{ .w = 880, .h = 620 }, .{ .w = 260, .h = 180 });
    var window = dvui.floatingWindow(@src(), .{ .modal = true, .modal_alpha = components.backdropAlpha(), .center_on = dvui.windowRect(), .window_avoid = .none, .open_flag = &workspace_open, .resize = .none }, components.dialogOptions(.{ .min_size_content = size, .max_size_content = dvui.Options.MaxSize.size(size), .color_fill = .{ .color = theme.colors.bg_surface }, .color_text = .{ .color = theme.colors.text_primary }, .corners = theme.dims.rad_lg, .border = dvui.Rect.all(1), .color_border = .{ .color = theme.colors.border_subtle } }));
    defer window.deinit();
    components.sheet(window);
    window.autoPosition();
    window.autoSize();
    window.dragAreaSet(components.dialogHeader("Browser connections", &workspace_open));
    if (@import("builtin").is_test) workspace_modal_for_test = window.data().borderRectScale().r;
    renderHub();
}

pub fn renderToolbar() void {
    if (comptime !@import("../services/native_browser.zig").supported) _ = renderWorkspaceAction();
    @import("../services/browser.zig").renderToolbar();
}
fn adoptBridgeRequest() void {
    if (@import("../services/browser.zig").takeBridgeViewRequest()) workspace_open = false;
}

test "Native browser hub reveals a service-requested destination once" {
    const browser = @import("../services/browser.zig");
    _ = browser.takeBridgeViewRequest();
    workspace_open = true;
    browser.requestBridgeView();
    try std.testing.expect(browsing());
    try std.testing.expect(!workspace_open);
    try std.testing.expect(!browser.takeBridgeViewRequest());
}

pub fn render() void {
    adoptBridgeRequest();
    var root = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
    defer root.deinit();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    renderToolbar();
    row.deinit();
    @import("browser_tabs.zig").render();
    @import("../services/browser.zig").renderPageContent();
    renderWorkspaceModal();
}

pub fn renderInShell() void {
    adoptBridgeRequest();
    @import("../services/browser.zig").renderPageContent();
    renderWorkspaceModal();
}
