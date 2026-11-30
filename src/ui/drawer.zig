const page_controls = @import("browse_filters.zig");
const std = @import("std");
const i18n = @import("../core/i18n.zig");
const dvui = @import("dvui");
const icons = @import("icons");
const state = @import("../core/state.zig");
const theme = @import("theme.zig");
const search = @import("../services/search.zig");
const transfers = @import("../services/transfers.zig");
const tmdb = @import("../services/tmdb.zig");
const youtube = @import("../services/youtube.zig");
const queue = @import("../services/queue.zig");
const watch_history = @import("../player/watch_history.zig");
const comics = @import("../services/comics.zig");
const anime = @import("../services/anime.zig");
const rss = @import("../services/rss.zig");
const jellyfin_ui = @import("jellyfin_ui.zig");
const ai_chat = @import("../services/ai_chat.zig");
const plugin_mod = @import("../services/plugins.zig");
const logs = @import("../core/logs.zig");
const logs_pure = @import("../core/logs_pure.zig");
const components = @import("components.zig");

// Compacted Logs view: consecutive identical lines collapse into one ×N row.
// File-scope, UI-thread-only scratch (sized to the log ring cap) so the per-frame
// run-building pass doesn't churn the stack. See renderLogsContent + logs_pure.
const LogRun = struct { idx: usize, count: usize };
var log_runs: [1024]LogRun = undefined;
const settings_mod = @import("settings.zig");

var drawer_last_mouse_x: f32 = -1;

// ══════════════════════════════════════════════════════════
// Rail layout constants (production polish — Phase: drawer)
// ══════════════════════════════════════════════════════════
// Rail = fixed-geometry: a square icon button + side padding each side.
// Spacing within/between groups and the corner radius come from theme tokens
// (no inline magic numbers). Active state: a single 2px accent left indicator
// (no boxed fill). Hover: bg_hover lift. Focus: dvui's built-in ring on
// tab_index'd buttons.
const RAIL_W: f32 = 56; // fixed control width
const RAIL_SIDE_PAD: f32 = theme.spacing.sm;
const BTN_SIZE: f32 = 40; // fixed control size
const ICON_GLYPH: f32 = 22; // fixed glyph size
const ICON_GAP: f32 = theme.spacing.xs;
const GROUP_GAP: f32 = theme.spacing.lg;
const RADIUS_SM = theme.dims.rad_sm;

// Minimum drawer content width — used both as the auto-clamp floor and as the
// interactive drag minimum so they can't drift apart.
const MIN_DRAWER_W: f32 = 560;

// Transparent color used as the "no fill" baseline for icon buttons.
const TRANSPARENT: dvui.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

// Bumped each time the drawer transitions closed→open so the open fade-in
// re-triggers (AnimateWidget only auto-starts on the first frame of an id).
var drawer_open_seq: usize = 0;
var drawer_was_open: bool = false;

// ── Source groups (collapsible accordion) ───────────────────────────────────
// The Sources section grew to ~15 stacked icons. Fold them into media-type
// groups so the rail stays short: each group is a header icon that expands to
// reveal its sources inline. The group holding the active tab is always shown.
const RailGroup = enum { movies_tv, video, anime, reading, audio, web };
const rail_group_count = @typeInfo(RailGroup).@"enum".field_names.len;
var group_expanded = @as([rail_group_count]bool, @splat(false));

/// Which group a source tab belongs to (null = not a grouped source, e.g. a
/// Find-&-Manage or Configure tab that stays top-level). This switch is the
/// single source of truth the feature test asserts every source is covered by.
fn groupOf(tab: state.DrawerTab) ?RailGroup {
    return switch (tab) {
        .TMDB, .Drama, .Jellyfin, .Plex => .movies_tv,
        .YouTube, .Iptv => .video,
        .Anime, .Comics => .anime,
        .Novels, .Vndb, .Opds => .reading,
        .Podcasts, .Radio, .Audiobooks, .Music => .audio,
        .Web, .RSS, .Wallpapers => .web,
        else => null,
    };
}

fn groupLabel(g: RailGroup) []const u8 {
    return switch (g) {
        .movies_tv => i18n.t(.nav_movies_tv),
        .video => i18n.t(.nav_group_video),
        .anime => i18n.t(.nav_anime),
        .reading => i18n.t(.nav_group_reading),
        .audio => i18n.t(.nav_group_audio),
        .web => i18n.t(.nav_group_web),
    };
}

fn groupIcon(g: RailGroup) []const u8 {
    const l = icons.tvg.lucide;
    return switch (g) {
        .movies_tv => l.film,
        .video => l.youtube,
        .anime => l.swords,
        .reading => l.@"library-big",
        .audio => l.podcast,
        .web => l.globe,
    };
}

/// Render one collapsible group: a header icon that toggles expansion, then its
/// source tabs when open. The group containing the active tab is force-expanded
/// so the current source is always reachable without a click.
fn renderGroup(g: RailGroup, gi: usize) void {
    const shell = @import("shell.zig");
    const contains_active = if (groupOf(state.app.drawer_tab)) |ag| ag == g else false;
    if (contains_active) group_expanded[gi] = true;
    const open = group_expanded[gi];

    // Header row: group icon (accent-tinted when it holds the active tab) + a
    // chevron cue. Clicking toggles the group.
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = 4200 + gi,
            .expand = .horizontal,
            .min_size_content = .{ .w = RAIL_W - 2 * RAIL_SIDE_PAD, .h = BTN_SIZE },
            .margin = .{ .x = RAIL_SIDE_PAD, .y = ICON_GAP / 2, .w = RAIL_SIDE_PAD, .h = ICON_GAP / 2 },
        });
        defer row.deinit();
        var wd: dvui.WidgetData = undefined;
        if (dvui.buttonIcon(@src(), "", groupIcon(g), .{}, .{}, .{
            .data_out = &wd,
            .id_extra = 4200 + gi,
            .color_fill = @import("color_compat.zig").wrap(TRANSPARENT),
            .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
            // Group headers are section labels, not items: tertiary ink. The
            // group holding the active tab is force-expanded, so the active
            // tab's own accent glyph carries the selection (accent discipline).
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
            .border = dvui.Rect.all(0),
            .corners = RADIUS_SM,
            .padding = dvui.Rect.all((BTN_SIZE - ICON_GLYPH) / 2),
            .min_size_content = .{ .w = BTN_SIZE, .h = BTN_SIZE },
            .max_size_content = .{ .w = BTN_SIZE, .h = BTN_SIZE },
            .gravity_x = 0.5,
            .gravity_y = 0.5,
        })) {
            group_expanded[gi] = !group_expanded[gi];
        }
        // Chevron cue (down = open, right = closed), dim + small at the edge.
        _ = dvui.icon(@src(), "chev", if (open) icons.tvg.lucide.@"chevron-down" else icons.tvg.lucide.@"chevron-right", .{}, .{
            .id_extra = 4200 + gi,
            .min_size_content = .{ .w = 10, .h = 10 },
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
            .gravity_y = 0.5,
        });
        components.tipId(@src(), wd, groupLabel(g), 4200 + gi);
    }

    if (!open) return;
    // Sources for this group (compact labels; ids kept distinct per tab).
    switch (g) {
        .movies_tv => {
            renderRailTab(.TMDB, shell.iconForTab(.TMDB), i18n.t(.nav_movies_tv), 4);
            renderRailTab(.Drama, shell.iconForTab(.Drama), i18n.t(.nav_drama), 21);
            renderRailTab(.Jellyfin, shell.iconForTab(.Jellyfin), "Jellyfin", 12);
            renderRailTab(.Plex, shell.iconForTab(.Plex), "Plex", 13);
        },
        .video => {
            renderRailTab(.YouTube, shell.iconForTab(.YouTube), "YouTube", 5);
            renderRailTab(.Iptv, shell.iconForTab(.Iptv), i18n.t(.nav_live_tv), 23);
        },
        .anime => {
            renderRailTab(.Anime, shell.iconForTab(.Anime), i18n.t(.nav_anime), 6);
            renderRailTab(.Comics, shell.iconForTab(.Comics), i18n.t(.nav_comics), 9);
        },
        .reading => {
            renderRailTab(.Novels, shell.iconForTab(.Novels), i18n.t(.nav_novels), 20);
            renderRailTab(.Vndb, shell.iconForTab(.Vndb), i18n.t(.nav_visual_novels), 22);
            renderRailTab(.Opds, shell.iconForTab(.Opds), i18n.t(.nav_books), 17);
        },
        .audio => {
            renderRailTab(.Music, shell.iconForTab(.Music), i18n.t(.nav_music), 24);
            renderRailTab(.Podcasts, shell.iconForTab(.Podcasts), i18n.t(.nav_podcasts), 7);
            renderRailTab(.Radio, shell.iconForTab(.Radio), i18n.t(.nav_radio), 8);
            renderRailTab(.Audiobooks, shell.iconForTab(.Audiobooks), i18n.t(.nav_audiobooks), 18);
        },
        .web => {
            renderRailTab(.Web, shell.iconForTab(.Web), i18n.t(.nav_browser), 10);
            renderRailTab(.RSS, shell.iconForTab(.RSS), "RSS", 11);
            renderRailTab(.Wallpapers, shell.iconForTab(.Wallpapers), i18n.t(.nav_wallpapers), 25);
        },
    }
}

pub fn renderDrawer() void {
    if (!state.app.drawer_open) {
        drawer_was_open = false;
        return;
    }
    if (!drawer_was_open) {
        drawer_was_open = true;
        drawer_open_seq +%= 1;
    }
    // Fade the drawer in on open — the largest chrome transition in the app
    // was an instant 560px pop while routes and toasts animate.
    var open_fade = dvui.animate(@src(), .{ .kind = .alpha, .duration = theme.motionDuration(theme.motion.base), .easing = theme.motion.enter }, .{
        .id_extra = drawer_open_seq,
        .expand = .vertical,
    });
    defer open_fade.deinit();

    // Expanded mode: use huge width so it fills the content area
    const is_expanded = state.app.drawer_expanded;
    const max_w = @as(f32, @floatFromInt(@max(state.app.win_w, 400)));
    const max_drawer_w = max_w * 0.85; // Allow up to 85% of window
    const w = if (is_expanded) @as(f32, 5000.0) else blk: {
        if (state.app.drawer_width_px < MIN_DRAWER_W) state.app.drawer_width_px = MIN_DRAWER_W;
        if (state.app.drawer_width_px > max_drawer_w) state.app.drawer_width_px = max_drawer_w;
        break :blk state.app.drawer_width_px;
    };

    // Drawer container — non-expanding horizontal layout with fixed width
    // In a horizontal split layout, this takes its width and the grid takes the rest
    var container = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .vertical,
        .min_size_content = .{ .w = if (is_expanded) 10 else w, .h = 10 },
        .max_size_content = if (is_expanded) .{ .w = std.math.floatMax(f32), .h = std.math.floatMax(f32) } else .{ .w = w, .h = std.math.floatMax(f32) },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
    });
    defer container.deinit();

    // Resize Handle Bar (hide when expanded)
    if (!state.app.drawer_expanded) {
        var drag_bar = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .vertical,
            .min_size_content = .{ .w = 14, .h = 10 },
            .background = true,
            // Borderless: separated by fill-tier alone (bg_app sits below bg_surface).
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        });

        const drag_bar_rect = drag_bar.data().borderRectScale().r;

        // Grab handle: 3 small dots stacked vertically in center
        {
            const handle_color = if (state.app.is_drawer_resizing)
                theme.colors.accent
            else
                theme.colors.text_tertiary;

            {
                var spacer_top = dvui.box(@src(), .{}, .{ .expand = .vertical });
                spacer_top.deinit();
            }
            for (0..3) |dot_i| {
                var dot = dvui.box(@src(), .{}, .{
                    .id_extra = dot_i,
                    .min_size_content = .{ .w = 3, .h = 3 },
                    .background = true,
                    .color_fill = @import("color_compat.zig").wrap(handle_color),
                    .corners = dvui.CornerRect.all(theme.radius.pill),
                    .margin = .{ .x = 4, .y = 1, .w = 4, .h = 1 },
                    .gravity_x = 0.5,
                });
                dot.deinit();
            }
            {
                var spacer_bot = dvui.box(@src(), .{}, .{ .expand = .vertical });
                spacer_bot.deinit();
            }
        }

        // Use global mouse state for reliable drag detection — dvui.events()
        // only delivers events within the widget's clip rect, which is too narrow
        // for comfortable dragging.
        for (dvui.events()) |*e| {
            if (e.evt == .mouse) {
                // Set resize cursor when hovering anywhere near the drag bar
                if (e.evt.mouse.action == .motion) {
                    if (e.evt.mouse.p.x >= drag_bar_rect.x - 6 and e.evt.mouse.p.x <= drag_bar_rect.x + drag_bar_rect.w + 6 and
                        e.evt.mouse.p.y >= drag_bar_rect.y and e.evt.mouse.p.y <= drag_bar_rect.y + drag_bar_rect.h)
                    {
                        dvui.cursorSet(.arrow_w_e);
                    }
                }

                if (e.evt.mouse.button == .left) {
                    if (e.evt.mouse.action == .press) {
                        // Wide hit target for initial grab
                        if (e.evt.mouse.p.x >= drag_bar_rect.x - 8 and e.evt.mouse.p.x <= drag_bar_rect.x + drag_bar_rect.w + 8 and
                            e.evt.mouse.p.y >= drag_bar_rect.y and e.evt.mouse.p.y <= drag_bar_rect.y + drag_bar_rect.h)
                        {
                            state.app.is_drawer_resizing = true;
                            drawer_last_mouse_x = e.evt.mouse.p.x;
                            e.handled = true;
                        }
                    }
                }
            }
        }

        // Handle drag motion and release globally (not clipped to widget)
        if (state.app.is_drawer_resizing) {
            dvui.cursorSet(.arrow_w_e);
            const mouse_x = state.app.last_mouse_x;

            // Check for mouse release via global mouse state
            // dvui events may miss release if cursor left the widget
            for (dvui.events()) |*e| {
                if (e.evt == .mouse and e.evt.mouse.button == .left and e.evt.mouse.action == .release) {
                    state.app.is_drawer_resizing = false;
                    state.markConfigDirty();
                }
            }

            // Track drag delta using global mouse position
            if (drawer_last_mouse_x >= 0 and mouse_x != drawer_last_mouse_x) {
                const delta = drawer_last_mouse_x - mouse_x;
                var new_w = state.app.drawer_width_px + delta;
                if (new_w < MIN_DRAWER_W) new_w = MIN_DRAWER_W;
                if (new_w > max_drawer_w) new_w = max_drawer_w;
                state.app.drawer_width_px = new_w;
                drawer_last_mouse_x = mouse_x;
            }
        }

        drag_bar.deinit();
    }

    // Main Drawer Content Box — horizontal: [tab_rail | content_panel]
    var content = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .both,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
    });
    defer content.deinit();

    // ══════════════════════════════════════════════════════════
    // Vertical Tab Rail (left side, fixed 48px wide).
    // Panel has no corner radius (touches window edge — requirement 4).
    // ══════════════════════════════════════════════════════════
    {
        var rail = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .vertical,
            .min_size_content = .{ .w = RAIL_W, .h = 10 },
            .max_size_content = .{ .w = RAIL_W, .h = std.math.floatMax(f32) },
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            // One hairline at the rail|content seam — a true structural break.
            .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
            .border = .{ .x = 0, .y = 0, .w = 1, .h = 0 },
            .padding = .{ .x = 0, .y = RAIL_SIDE_PAD, .w = 0, .h = RAIL_SIDE_PAD },
        });
        defer rail.deinit();

        // ── Group 1: Find & Manage ──
        // Icons come from shell.iconForTab so the rail and the page shell
        // speak one icon language (the rail used to give the same tabs
        // different glyphs — Anime even wore the app's brand mark). Ids are
        // numbered in VISUAL order: tab_index = id + 1, so keyboard focus
        // walks the rail top-to-bottom instead of jumping around.
        const shell = @import("shell.zig");
        renderRailTab(.Search, shell.iconForTab(.Search), i18n.t(.nav_search), 0);
        renderRailTab(.Downloads, shell.iconForTab(.Downloads), i18n.t(.nav_downloads), 1);
        renderRailTab(.Queue, shell.iconForTab(.Queue), i18n.t(.nav_queue), 2);
        renderRailTab(.History, shell.iconForTab(.History), i18n.t(.nav_history), 3);

        railGroupGap(0);

        // ── Group 2: Sources (collapsible media-type groups) ──
        inline for (.{ RailGroup.movies_tv, .video, .anime, .reading, .audio, .web }, 0..) |g, gi| {
            renderGroup(g, gi);
        }

        railGroupGap(1);

        // ── Group 3: Configure ──
        renderRailTab(.AI, shell.iconForTab(.AI), i18n.t(.nav_ai), 14);
        renderRailTab(.Plugins, shell.iconForTab(.Plugins), i18n.t(.nav_plugins), 15);
        renderRailTab(.Settings, shell.iconForTab(.Settings), i18n.t(.nav_settings), 16);

        // Spacer to push bottom controls to the bottom of the rail.
        {
            var spacer = dvui.box(@src(), .{}, .{ .expand = .vertical });
            spacer.deinit();
        }

        // ── Bottom controls group (Console / Expand / Close) ──
        renderBottomIcon(
            .{ .Tab = .Logs },
            icons.tvg.lucide.terminal,
            i18n.t(.drawer_console),
            100,
        );
        renderBottomIcon(
            .ExpandToggle,
            if (state.app.drawer_expanded) icons.tvg.lucide.@"minimize-2" else icons.tvg.lucide.@"maximize-2",
            if (state.app.drawer_expanded) i18n.t(.drawer_collapse) else i18n.t(.drawer_expand),
            101,
        );
        renderBottomIcon(
            .CloseDrawer,
            icons.tvg.lucide.@"panel-right-close",
            i18n.t(.drawer_hide),
            102,
        );
    }

    // ══════════════════════════════════════════════════════════
    // Content Panel (right side, fills remaining width)
    // ══════════════════════════════════════════════════════════
    {
        var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        });
        defer panel.deinit();

        // Body Routing
        renderTabContent(state.app.drawer_tab);
    }
}

/// Render just the body for a given tab (no rail/chrome). Shared by the drawer
/// and the page-shell so pages reuse the exact same content renderers.
pub fn renderTabContent(tab: state.DrawerTab) void {
    defer if (!state.app.page_shell_enabled) @import("title_details.zig").render();
    // Kid profiles: Settings / sources / AI setup / logs are locked.
    if (@import("profiles_ui.zig").blocksTab(tab)) return;
    // The Live TV programme-guide view is UI code in src/ui; services may not
    // import new UI modules, so the tab gets it injected here.
    if (tab == .Iptv) {
        const iptv = @import("../services/iptv.zig");
        iptv.guide_view = @import("live_tv_guide.zig").render;
        iptv.recordings_view = @import("recordings_ui.zig").render;
        iptv.record_channel = @import("recordings_ui.zig").openFor;
    }
    switch (tab) {
        .Search => {
            const connections = @import("connections.zig");
            switch (search.renderSearchContent(connections.hasContentLibrary)) {
                .results => if (!state.app.page_shell_enabled) connections.closeInlineEditor(),
                .connect_library => if (state.app.page_shell_enabled) {
                    components.emptyState(icons.tvg.lucide.search, "Search Opal", "Enter a title, artist, or show in the search field above.");
                } else if (@import("../services/profiles.zig").runningIsKid()) {
                    connections.closeInlineEditor();
                    components.emptyState(icons.tvg.lucide.library, "No libraries connected", "Search for a title, or ask a grown-up to connect a library.");
                } else connections.renderInline(),
            }
        },
        .Downloads => transfers.renderTransfersContent(renderAboveTransfers),
        .TMDB => tmdb.renderTmdbContent(),
        .YouTube => youtube.renderContent(),
        .Queue => queue.renderContent(),
        .Comics => comics.renderContent(),
        .Novels => @import("../services/novels.zig").renderContent(),
        .Vndb => @import("../services/vndb.zig").renderContent(),
        .Web => @import("browser_hub.zig").render(),
        .Anime => anime.renderContent(),
        .Drama => @import("../services/drama.zig").renderContent(),
        .Podcasts => @import("podcasts_ui.zig").renderContent(),
        .Radio => @import("../services/radio.zig").renderContent(),
        .Iptv => @import("../services/iptv.zig").renderContent(@import("live_tv_previews.zig")),
        .Music => @import("../services/music_subsonic.zig").renderContent(),
        .Wallpapers => @import("../services/wallpapers.zig").renderContent(),
        .History => renderHistoryContent(),
        .RSS => rss.renderContent(),
        .Jellyfin => jellyfin_ui.renderContent(),
        .Plex => @import("../services/plex.zig").renderContent(),
        .Audiobooks => @import("../services/audiobookshelf.zig").renderContent(),
        .Opds => @import("../services/opds.zig").renderContent(),
        .Plugins => plugin_mod.renderContent(),
        .Logs => renderLogsContent(),
        .Settings => settings_mod.renderSettingsContent(),
        // AI tab is live — renders the AI settings/config panel.
        .AI => settings_mod.renderAIContent(),
    }
}

// ══════════════════════════════════════════════════════════
// Rail Tab Helpers
// ══════════════════════════════════════════════════════════

/// Render one tab in the vertical rail.
///   - Active: bg_selected fill + accent glyph (no extra indicator bar).
///   - Hover:  bg_hover lift via dvui's color_fill_hover.
///   - Focus:  dvui draws its theme.focus ring automatically on tab_index'd buttons.
///   - Tooltip after 300ms hover via components.tip().
fn renderRailTab(tab: state.DrawerTab, icon_data: anytype, label: []const u8, id: usize) void {
    const active = state.app.drawer_tab == tab;
    const has_badge = tabHasBadge(tab);

    // Row container — sized so a 32px square button + 2px indicator fits with the rail's 8px side padding.
    // Vertical gap between rows is theme.spacing.xs (4px).
    // No boxed fill on the active row — the accent glyph + the 2px left
    // indicator carry selection (calm: state is signalled once, not boxed).
    var tab_item = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id,
        .expand = .horizontal,
        .min_size_content = .{ .w = RAIL_W - 2 * RAIL_SIDE_PAD, .h = BTN_SIZE },
        .margin = .{ .x = RAIL_SIDE_PAD, .y = ICON_GAP / 2, .w = RAIL_SIDE_PAD, .h = ICON_GAP / 2 },
    });
    defer tab_item.deinit();

    // 2px accent left indicator for the active tab. Reserves 2px on the inactive
    // tabs too so the icon never shifts when selection changes.
    {
        var indicator = dvui.box(@src(), .{}, .{
            .id_extra = id + 3000,
            .expand = .vertical,
            .min_size_content = .{ .w = 2, .h = 0 },
            // Spacer only — selection is bg_selected + accent glyph (premium
            // pass); a second accent bar double-signalled it.
            .background = false,
            .color_fill = @import("color_compat.zig").wrap(TRANSPARENT),
        });
        indicator.deinit();
    }

    // 32×32 icon button. The glyph itself is min-sized to 16×16 and centered.
    // tab_index is set so keyboard nav can land here; dvui will draw its
    // built-in focus ring (uses theme.focus color) when the button has focus.
    var wd: dvui.WidgetData = undefined;
    if (dvui.buttonIcon(@src(), "", icon_data, .{}, .{}, .{
        .data_out = &wd,
        .id_extra = id + 1000,
        .color_fill = @import("color_compat.zig").wrap(if (active) theme.colors.bg_selected else TRANSPARENT),
        .color_fill_hover = @import("color_compat.zig").wrap(if (active) theme.colors.bg_selected else theme.colors.bg_hover),
        .color_text = @import("color_compat.zig").wrap(if (active) theme.colors.accent else theme.colors.text_secondary),
        .border = dvui.Rect.all(0),
        .corners = RADIUS_SM,
        .padding = dvui.Rect.all((BTN_SIZE - ICON_GLYPH) / 2),
        .min_size_content = .{ .w = BTN_SIZE, .h = BTN_SIZE },
        .max_size_content = .{ .w = BTN_SIZE, .h = BTN_SIZE },
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .tab_index = @intCast(id + 1),
    })) {
        state.app.drawer_tab = tab;
    }
    // Tooltip appears after the user hovers for >300ms (dvui default delay).
    // All rail tabs share this source location + parent, so pass the tab id as
    // id_extra to avoid duplicate FloatingTooltip ids each frame.
    components.tipId(@src(), wd, label, id);

    // Notification dot — small, overlapping the right side of the row.
    if (has_badge) {
        const badge_color = tabBadgeColor(tab);
        var badge = dvui.box(@src(), .{}, .{
            .id_extra = id + 5000,
            .min_size_content = .{ .w = 6, .h = 6 },
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(badge_color),
            .corners = dvui.CornerRect.all(theme.radius.pill),
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = 2, .h = 0 },
        });
        badge.deinit();
    }
}

/// 16px gap between groups in the vertical rail. NO divider line — gaps only,
/// per polish requirement #5.
fn railGroupGap(id: usize) void {
    var gap = dvui.box(@src(), .{}, .{
        .id_extra = id + 9000,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = GROUP_GAP },
        .max_size_content = .{ .w = std.math.floatMax(f32), .h = GROUP_GAP },
    });
    gap.deinit();
}

/// Bottom-rail action identifier — distinguishes click handlers without a
/// new state struct (per project convention).
const BottomAction = union(enum) {
    Tab: state.DrawerTab,
    ExpandToggle,
    CloseDrawer,
};

/// Render one of the bottom-rail action icons. Shares the rail tab visual
/// language (hover lift, 32px button, 16px glyph, accent when active).
fn renderBottomIcon(action: BottomAction, icon_data: anytype, label: []const u8, id: usize) void {
    const is_active = switch (action) {
        .Tab => |t| state.app.drawer_tab == t,
        .ExpandToggle => state.app.drawer_expanded,
        .CloseDrawer => false,
    };

    var wd: dvui.WidgetData = undefined;
    const clicked = dvui.buttonIcon(@src(), "", icon_data, .{}, .{}, .{
        .data_out = &wd,
        .id_extra = id + 1000,
        .color_fill = @import("color_compat.zig").wrap(TRANSPARENT),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_text = @import("color_compat.zig").wrap(if (is_active) theme.colors.accent else theme.colors.text_secondary),
        .border = dvui.Rect.all(0),
        .corners = RADIUS_SM,
        .padding = dvui.Rect.all((BTN_SIZE - ICON_GLYPH) / 2),
        .min_size_content = .{ .w = BTN_SIZE, .h = BTN_SIZE },
        .max_size_content = .{ .w = BTN_SIZE, .h = BTN_SIZE },
        .margin = .{ .x = RAIL_SIDE_PAD, .y = ICON_GAP / 2, .w = RAIL_SIDE_PAD, .h = ICON_GAP / 2 },
        .gravity_x = 0.5,
        .tab_index = @intCast(id + 1),
    });
    // All bottom icons share this source location + parent, so pass the icon id
    // as id_extra to avoid duplicate FloatingTooltip ids each frame.
    components.tipId(@src(), wd, label, id);

    if (clicked) {
        switch (action) {
            .Tab => |t| state.app.drawer_tab = t,
            .ExpandToggle => {
                if (state.app.drawer_expanded) {
                    state.app.drawer_expanded = false;
                    state.app.drawer_width_px = state.app.drawer_saved_width;
                } else {
                    state.app.drawer_saved_width = state.app.drawer_width_px;
                    state.app.drawer_expanded = true;
                }
            },
            .CloseDrawer => {
                state.app.drawer_open = false;
                state.app.drawer_expanded = false;
            },
        }
    }
}

fn tabHasBadge(tab: state.DrawerTab) bool {
    return switch (tab) {
        .Search => search.is_searching.load(.acquire),
        .Queue => queue.queue_count > 0,
        else => false,
    };
}

fn tabBadgeColor(tab: state.DrawerTab) dvui.Color {
    return switch (tab) {
        .Search => theme.colors.accent,
        .Queue => theme.colors.accent,
        else => theme.colors.text_secondary,
    };
}

// ══════════════════════════════════════════════════════════
// Watch History Tab
// ══════════════════════════════════════════════════════════

fn renderHistoryContent() void {
    // Masthead — sectionHeader title on the left, count + text-only Clear on
    // the right. No header fill: separated by whitespace and fill-tier.
    if (watch_history.count > 0) {
        var hdr = page_controls.begin(@src());
        defer hdr.deinit();

        dvui.label(@src(), "{d} watched", .{watch_history.count}, .{ .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary), .gravity_y = 0.5 });

        if (watch_history.count > 0) {
            // Destructive: two-step arm — one stray click used to wipe the
            // entire watch history irreversibly.
            if (components.confirmDangerButton(@src(), "Clear All", 0)) {
                watch_history.clearAll();
                state.showToast("Watch history cleared");
            }
        }
    }

    if (watch_history.count == 0) {
        if (watch_history.backup_available) {
            // A cleared snapshot exists — offer the one-level undo.
            if (components.emptyStateCta(icons.tvg.lucide.history, "No watch history yet", "You cleared it — the last snapshot can be restored.", "Restore cleared history")) {
                watch_history.restoreBackup();
                state.showToast("Watch history restored");
            }
        } else if (components.emptyStateCta(icons.tvg.lucide.history, "No watch history yet", "Played items will appear here", "Browse")) {
            state.navigateToTab(.TMDB);
        }
        return;
    }

    // Scrollable list
    var scroll = dvui.scrollArea(@src(), .{}, .{
        .expand = .both,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
    });
    defer scroll.deinit();

    for (0..watch_history.count) |i| {
        const entry = &watch_history.entries[i];
        const name = entry.name[0..entry.name_len];
        const pct = @as(u8, @intFromFloat(std.math.clamp(entry.percent, 0.0, 100.0)));

        // Clickable row — click to resume playback. The old code used an
        // empty-label dvui.button as a SIBLING above the visible row, so the
        // actual click/hover target was an invisible one-line strip and
        // clicking the visible title did nothing. The row box itself is the
        // target now; its click is evaluated AFTER the children so the inner
        // remove-✕ button wins (it marks its events handled), and hover uses
        // last frame's state so the lift can be painted before the children.
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = i,
            .expand = .horizontal,
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .border = dvui.Rect.all(1),
            .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
            .corners = dvui.CornerRect.all(8),
            .margin = .{ .x = 6, .y = 3, .w = 6, .h = 3 },
            .padding = .{ .x = theme.spacing.md, .y = theme.spacing.sm, .w = theme.spacing.md, .h = theme.spacing.sm },
        });
        defer row.deinit();
        if (dvui.dataGet(null, row.data().id, "_hover", bool) orelse false) {
            row.data().options.color_fill = @import("color_compat.zig").wrap(theme.colors.bg_hover);
            row.drawBackground();
        }

        // Progress — quiet metadata, not a resting status hue.
        var pct_buf: [8]u8 = undefined;
        const pct_str = @import("opal-fmt").bufPrintZ(&pct_buf, "{d}%", .{pct}) catch "?";
        _ = dvui.label(@src(), "{s}", .{pct_str}, .{
            .id_extra = i + 5000,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
            .min_size_content = .{ .w = 32, .h = 0 },
            .gravity_y = 0.5,
        });

        // Title (extract basename for nicer display)
        var display_name = name;
        if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| {
            if (slash + 1 < name.len) display_name = name[slash + 1 ..];
        }
        dvui.labelNoFmt(@src(), @import("../core/text.zig").safeUtf8(display_name), .{}, .{
            .id_extra = i + 6000,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
            .expand = .horizontal,
            .max_size_content = dvui.Options.MaxSize.width(@max(80, scroll.data().contentRect().w - 140)),
            .gravity_y = 0.5,
        });

        // Remove button (processes its click before the row's, and marks it
        // handled — so removing an entry never also resumes it).
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.x, .{}, .{}, .{
            .id_extra = i + 7000,
            .color_fill = @import("color_compat.zig").wrap(TRANSPARENT),
            .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .padding = dvui.Rect.all(theme.spacing.xs),
        })) {
            watch_history.remove(i);
            return; // list shifted
        }

        var hovered = false;
        const clicked = dvui.clicked(row.data(), .{ .hovered = &hovered });
        dvui.dataSet(null, row.data().id, "_hover", hovered);
        if (clicked) {
            // resumePlayback forces known playback (magnet → torrent engine,
            // comics → reader, else straight into mpv) instead of loadContent's
            // auto-routing, which sends a bare title (no extension/domain) to
            // the web browser tab — creates a player on a cold start, so no
            // active-player guard needed; resume position is auto-applied by
            // tryResumePosition().
            const browser = @import("../services/browser.zig");
            if (entry.link_len > 0) {
                browser.resumePlayback(entry.link[0..entry.link_len]);
                state.showToast("Resuming playback…");
            } else {
                state.showToast("Can't resume — no saved link for this item");
            }
        }
    }
}

// ══════════════════════════════════════════════════════════
// Developer Logs Tab
// ══════════════════════════════════════════════════════════

fn renderLogsContent() void {
    // Controls masthead — sectionHeader title, no header fill/border.
    {
        var hdr = page_controls.begin(@src());
        defer hdr.deinit();

        if (page_controls.item(@src(), .{ .id = 93001, .label = "All activity", .icon = icons.tvg.lucide.@"scroll-text", .presentation = .icon_label, .active = !logs.show_only_errors })) logs.show_only_errors = false;
        if (page_controls.item(@src(), .{ .id = 93002, .label = "Errors", .icon = icons.tvg.lucide.@"circle-alert", .presentation = .icon_label, .active = logs.show_only_errors })) logs.show_only_errors = true;

        var copy_wd: dvui.WidgetData = undefined;
        if (dvui.buttonIcon(@src(), "Copy diagnostics", icons.tvg.lucide.copy, .{}, .{}, .{
            .data_out = &copy_wd,
            .color_fill = @import("color_compat.zig").wrap(TRANSPARENT),
            .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .corners = RADIUS_SM,
            .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
            .margin = .{ .x = 2, .y = 0, .w = 2, .h = 0 },
            .gravity_y = 0.5,
        })) {
            if (logs.diagnosticsSnapshot(logs.logs_allocator)) |snapshot| {
                defer logs.logs_allocator.free(snapshot);
                dvui.clipboardTextSet(snapshot);
                state.showToast("Diagnostics copied — sensitive values redacted");
            } else |_| {
                state.showToastTyped("Couldn't copy diagnostics", .warning);
            }
        }
        components.tip(@src(), copy_wd, "Copy recent redacted diagnostics");

        // Clear — two-step arm (was an unlabeled trash icon that wiped the
        // console in one click, with no tooltip either).
        if (components.confirmDangerButton(@src(), "Clear", 0)) {
            logs.clear(); // locked — never call unlocked clearAll() from the UI thread
        }
    }

    // Log entries
    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = true, .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app) });
    defer scroll.deinit();
    var inner = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs } });
    defer inner.deinit();

    // Keep count, empty-state decision and all entry reads under the same lock.
    // A worker may append or evict while this route is visible.
    logs.lockRead();
    defer logs.unlockRead();
    const count = logs.logCount();
    if (count == 0) {
        components.emptyState(icons.tvg.lucide.@"scroll-text", "No logs yet", "App activity will appear here");
        return;
    }

    // Hold the log lock across read+draw so a worker's pushLog eviction can't free
    // a text slice mid-draw (use-after-free). Validate UTF-8 — log text is
    // untrusted (mpv stderr / scraper output) and would otherwise panic dvui.
    //
    // Render only the most recent MAX_RENDER entries: the ring holds up to
    // 1024, and laying out a label per entry EVERY frame made the Logs tab the
    // most expensive page in the app while mostly drawing rows outside the
    // scroll viewport.
    const MAX_RENDER: usize = 200;
    const snap = logs.logCount();

    // Compact the FILTERED stream: collapse CONSECUTIVE identical lines (same
    // level+prefix+text) into one ×N row (see logs_pure.sameLine). Filter first
    // so an errors-only view collapses errors that were adjacent once the info
    // lines between them are hidden. Runs are built oldest→newest into a
    // file-scope buffer; the last MAX_RENDER runs render (newest are kept).
    const txt = @import("../core/text.zig");
    var nruns: usize = 0;
    var have_prev = false;
    var p_level: []const u8 = "";
    var p_prefix: []const u8 = "";
    var p_text: []const u8 = "";
    {
        var ci: usize = 0;
        while (ci < snap) : (ci += 1) {
            const l = logs.getLog(ci);
            if (logs.show_only_errors and !l.is_error) continue;
            if (have_prev and nruns > 0 and logs_pure.sameLine(p_level, p_prefix, p_text, l.level, l.prefix, l.text)) {
                log_runs[nruns - 1].count += 1;
            } else if (nruns < log_runs.len) {
                log_runs[nruns] = .{ .idx = ci, .count = 1 };
                nruns += 1;
            }
            have_prev = true;
            p_level = l.level;
            p_prefix = l.prefix;
            p_text = l.text;
        }
    }

    if (nruns > MAX_RENDER) {
        var note_buf: [80]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "Showing the last {d} of {d} lines", .{ MAX_RENDER, nruns }) catch "";
        _ = dvui.label(@src(), "{s}", .{note}, .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
            .margin = .{ .x = 0, .y = 1, .w = 0, .h = theme.spacing.xs },
        });
    }

    const first_run = if (nruns > MAX_RENDER) nruns - MAX_RENDER else 0;
    var ri: usize = first_run;
    while (ri < nruns) : (ri += 1) {
        const r = log_runs[ri];
        const l = logs.getLog(r.idx);
        const tag = logs_pure.levelTag(l.level);
        const tag_col = if (l.is_error)
            theme.colors.danger
        else if (std.mem.eql(u8, tag, "WRN"))
            theme.colors.warning
        else
            theme.colors.text_tertiary;
        const text_col = if (l.is_error) theme.colors.danger else theme.colors.text_secondary;

        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = ri + 70000, .expand = .horizontal, .margin = .{ .x = 0, .y = 1, .w = 0, .h = 1 } });
        defer row.deinit();
        // Level tag gutter (ERR/WRN/INF/…).
        _ = dvui.labelNoFmt(@src(), tag, .{}, .{ .id_extra = ri + 70100, .color_text = @import("color_compat.zig").wrap(tag_col), .gravity_y = 0.5 });
        // Source prefix, dimmed — so a line's origin is visible with many sources.
        if (l.prefix.len > 0) {
            _ = dvui.label(@src(), " {s}", .{txt.safeUtf8(l.prefix)}, .{ .id_extra = ri + 70200, .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary), .gravity_y = 0.5 });
        }
        // Message.
        _ = dvui.label(@src(), "  {s}", .{txt.safeUtf8(l.text)}, .{ .id_extra = ri + 70300, .color_text = @import("color_compat.zig").wrap(text_col), .gravity_y = 0.5 });
        // ×N collapse badge, right-aligned.
        if (r.count > 1) {
            {
                var sp = dvui.box(@src(), .{}, .{ .id_extra = ri + 70400, .expand = .horizontal });
                sp.deinit();
            }
            _ = dvui.label(@src(), "×{d}", .{r.count}, .{ .id_extra = ri + 70500, .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary), .gravity_y = 0.5 });
        }
    }
}

/// Panels above the transfer list: Wanted, then Offline (download for offline).
fn renderAboveTransfers() void {
    @import("wanted_ui.zig").render();
    @import("offline_ui.zig").render();
}
