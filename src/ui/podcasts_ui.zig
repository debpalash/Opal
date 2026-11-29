//! Desktop presentation for the Podcasts feature.

const browse_filters = @import("browse_filters.zig");
const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const state = @import("../core/state.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const media_card = @import("media_card.zig");
const cc = @import("color_compat.zig");
const safeUtf8Buf = @import("../core/text.zig").safeUtf8Buf;
const pure = @import("../services/podcasts_pure.zig");
const podcasts = @import("../services/podcasts.zig");
const tmdb_pure = @import("../services/tmdb_pure.zig");

const Snapshot = podcasts.Snapshot;
const loadPopularOnce = podcasts.loadPopularOnce;
const searchPodcasts = podcasts.searchPodcasts;
const loadEpisodes = podcasts.loadEpisodes;
const playEpisode = podcasts.playEpisode;
const closeEpisodes = podcasts.closeEpisodes;

const PodPoster = components.CoverSlot;

var pod_posters: [50]PodPoster = @as([50]PodPoster, @splat(.{}));

pub fn deinitPosters() void {
    for (&pod_posters) |*slot| slot.reset();
}

pub fn renderContent() void {
    var pageroot = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
    defer pageroot.deinit();

    // Populate the page on first open (no-op after the first fetch).
    loadPopularOnce();

    if (podcasts.retryEpisodesIfDue()) components.pollRefresh(500_000);
    const view = podcasts.snapshot();
    if (view.selected_idx == null) {
        renderSearchBar();
        var bar = browse_filters.begin(@src());
        defer bar.deinit();
        if (@import("country_filter.zig").render(@src(), podcasts.country_index.load(.acquire))) |country| podcasts.selectCountry(country);
    }

    if (view.fetch_error) {
        _ = dvui.label(@src(), "Failed to fetch — check your connection", .{}, .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.danger),
            .padding = .{ .x = 12, .y = 8, .w = 0, .h = 0 },
        });
    }

    if (view.selected_idx == null) {
        renderResults(view);
    } else {
        renderEpisodes(view);
    }
}

var show_feed_entry = false;

fn renderSearchBar() void {
    var row = browse_filters.begin(@src());
    defer row.deinit();

    const local_search = @import("browse_layout_pure.zig").showLocalSearch(state.app.page_shell_enabled);
    if (!local_search) {
        if (browse_filters.item(@src(), .{ .id = 91001, .label = "Add podcast feed", .icon = icons.tvg.lucide.plus, .active = show_feed_entry })) show_feed_entry = !show_feed_entry;
        if (!show_feed_entry) return;
    }

    const layout_w = @import("../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale);
    const search_w = @max(150, @min(280, layout_w - 280));

    const entered = components.toolbarSearch(@src(), &state.app.podcasts.search_buf, if (local_search) "Search podcasts or paste an RSS feed URL…" else "RSS feed URL…", search_w);
    const go = components.toolbarGo(@src(), if (local_search) "Search" else "Add feed");

    if (entered or go) {
        const q = std.mem.sliceTo(&state.app.podcasts.search_buf, 0);
        if (q.len > 0 and (local_search or std.mem.startsWith(u8, q, "https://") or std.mem.startsWith(u8, q, "http://"))) searchPodcasts(q);
    }

    if (state.app.podcasts.is_loading.load(.acquire)) {
        dvui.spinner(@src(), .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
            .min_size_content = theme.iconSize(.md),
            .gravity_y = 0.5,
            .margin = .{ .x = 8, .y = 0, .w = 0, .h = 0 },
        });
    }
}

// ── Card grid ──
// Popular shows and search results are the SAME record (parseItunes fills both),
// so they render through one grid: square cover + title + publisher, click →
// loadEpisodes(i), exactly as the old "Episodes" row button did.
const CARD_GAP: f32 = 6;
const CARD_TARGET_W: f32 = 170; // desired card width; columns derive from it
const CARD_FOOTER: media_card.Footer = .{ .title_lines = 1, .meta_lines = 1 }; // title + publisher

/// Fill the card's cover area with the show's artwork, reusing the shared poster
/// daemon. Falls back to the podcast glyph while loading, when the show has no
/// artwork URL, or when the image can't be decoded. UI-thread only.
fn renderCover(i: usize, p: *const pure.Podcast) void {
    components.coverArt(@src(), i + 1000, &pod_posters[i], p.artwork[0..p.artwork_len], icons.tvg.lucide.podcast, 8);
}

/// One show card: square cover (clickable) + title + publisher subtitle,
/// through the shared media card.
fn renderCard(i: usize, card_w: f32, p: *const pure.Podcast) void {
    // Validate STABLE COPIES: a fetch worker can rewrite results[i] mid-frame
    // and dvui panics on invalid UTF-8 it reads after we validated.
    var name_buf: [160]u8 = undefined;
    const name = safeUtf8Buf(p.name[0..@min(p.name_len, p.name.len)], &name_buf);
    var artist_buf: [96]u8 = undefined;
    const artist = safeUtf8Buf(p.artist[0..@min(p.artist_len, p.artist.len)], &artist_buf);

    // min == max height → every card (and thus every row) has a uniform pitch.
    var card = media_card.begin(@src(), .{ .id = i, .width = card_w, .aspect = .square, .footer = CARD_FOOTER, .margin = CARD_GAP });
    defer card.end();
    renderCover(i, p);
    // Same click target as the old row's "Episodes" button.
    const open_cover = card.endCover();
    const open_title = media_card.title(name, 1);
    if (open_cover or open_title) loadEpisodes(i);
    if (artist.len > 0) media_card.meta(artist, i, .tertiary);
}

fn renderResults(view: *const Snapshot) void {
    const count = view.result_count;
    if (count == 0 and !view.loading) {
        components.emptyState(icons.tvg.lucide.podcast, "Find a podcast", "Search by show, topic, or publisher.");
        return;
    }

    var scroll = dvui.scrollArea(@src(), .{}, .{
        .expand = .both,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
    });
    defer scroll.deinit();

    // Responsive columns from the LIVE page width (one-frame lag; first paint
    // falls back to a sane default) — same shape as the TMDB gallery.
    const rect_w = scroll.data().rect.w;
    const avail_w: f32 = @max(240, (if (rect_w > 1) rect_w else 900) - 8);
    const cols: usize = @max(1, @as(usize, @intFromFloat(avail_w / CARD_TARGET_W)));
    const cols_f: f32 = @floatFromInt(cols);
    const card_w: f32 = @max(100, (avail_w - cols_f * 2 * CARD_GAP) / cols_f);
    if (count == 0) {
        components.coverSkeletonGrid(@src(), 48000, cols, card_w, card_w, media_card.footerHeight(CARD_FOOTER), 3);
        return;
    }

    const row_h = card_w + media_card.footerHeight(CARD_FOOTER) + 2 * CARD_GAP;
    const total_rows = (count + cols - 1) / cols;
    const win = tmdb_pure.visibleRows(total_rows, row_h, scroll.si.viewport.y, scroll.si.viewport.h, 2);

    if (win.first > 0) {
        var sp = dvui.box(@src(), .{}, .{
            .id_extra = 49998,
            .min_size_content = .{ .w = 1, .h = row_h * @as(f32, @floatFromInt(win.first)) },
        });
        sp.deinit();
    }

    var r: usize = win.first;
    while (r < win.last) : (r += 1) {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = r + 50000,
            .expand = .horizontal,
        });
        defer row.deinit();

        var c: usize = 0;
        while (c < cols and r * cols + c < count) : (c += 1) {
            const i = r * cols + c;
            renderCard(i, card_w, &view.results[i]);
        }
    }

    if (win.last < total_rows) {
        var sp = dvui.box(@src(), .{}, .{
            .id_extra = 49999,
            .min_size_content = .{ .w = 1, .h = row_h * @as(f32, @floatFromInt(total_rows - win.last)) },
        });
        sp.deinit();
    }
}

// Keep the list viewport alive while the player owns the window.
var episode_scroll: dvui.ScrollInfo = .{};
pub fn episodeScrollYForTest() f32 {
    return episode_scroll.viewport.y;
}
var scroll_selection: ?u64 = null;
var scroll_offset: usize = 0;

fn renderEpisodes(view: *const Snapshot) void {
    // Show context stays visible while the episode list scrolls.
    {
        var hdr = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = .{ .x = 12, .y = 12, .w = 12, .h = 12 },
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        });
        defer hdr.deinit();

        if (dvui.buttonIcon(@src(), "Back", icons.tvg.lucide.@"arrow-left", .{}, .{}, .{
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .corners = theme.dims.rad_sm,
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = 8, .h = 0 },
        })) {
            closeEpisodes();
            return;
        }

        var title_buf: [160]u8 = undefined;
        const title = safeUtf8Buf(
            view.selected_name[0..view.selected_name_len],
            &title_buf,
        );
        if (view.selected_idx) |idx| {
            if (idx < pod_posters.len) components.galleryCoverArt(@src(), 51001, &pod_posters[idx], view.selected_artwork[0..view.selected_artwork_len], icons.tvg.lucide.podcast, 6, 48, 48);
        }
        {
            var info = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .gravity_y = 0.5, .margin = .{ .x = 10 } });
            defer info.deinit();
            dvui.labelNoFmt(@src(), title, .{}, .{ .expand = .horizontal, .font = theme.mediaTitleFont(title, dvui.themeGet().font_heading), .color_text = cc.wrap(theme.colors.text_primary), .padding = dvui.Rect.all(0) });
            if (view.episode_total > 0) _ = dvui.label(@src(), "{d} episode{s}", .{ view.episode_total, if (view.episode_total == 1) "" else "s" }, .{ .font = media_card.metaFont(), .color_text = cc.wrap(theme.colors.text_secondary), .padding = dvui.Rect.all(0) });
        }
        if (view.episodes_loading) {
            dvui.spinner(@src(), .{
                .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
                .min_size_content = theme.iconSize(.md),
                .gravity_y = 0.5,
            });
        }
    }

    if (view.episode_count == 0) {
        if (view.episodes_loading)
            components.loadingState("Loading episodes…")
        else if (view.episodes_failed) {
            components.emptyState(icons.tvg.lucide.podcast, "Feed unavailable", "Reconnecting automatically. Cached episodes will stay available.");
            if (view.selected_idx) |idx| {
                if (dvui.button(@src(), "Retry now", .{}, .{
                    .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                    .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
                    .corners = theme.dims.rad_sm,
                    .gravity_x = 0.5,
                    .padding = .{ .x = 10, .y = 5, .w = 10, .h = 5 },
                })) loadEpisodes(idx);
            }
        } else components.emptyState(icons.tvg.lucide.podcast, "No episodes found", "This show did not publish a readable RSS episode list.");
        return;
    }

    if (view.episode_count < view.episode_total) {
        var paging = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer paging.deinit();
        if (view.episode_offset > 0 and components.actionButton(@src(), "Previous episodes", .secondary, 52101))
            podcasts.changeEpisodePage(view.generation, false);
        _ = dvui.label(@src(), "{d}–{d} of {d} published episodes", .{ view.episode_offset + 1, view.episode_offset + view.episode_count, view.episode_total }, .{});
        if (view.episode_offset + view.episode_count < view.episode_total and components.actionButton(@src(), "Next episodes", .secondary, 52102))
            podcasts.changeEpisodePage(view.generation, true);
    }
    if (view.episodes_failed) _ = dvui.label(@src(), "Showing saved episodes. Reconnecting…", .{}, .{ .color_text = cc.wrap(theme.colors.text_secondary) });

    if (view.episode_selection != scroll_selection or view.episode_offset != scroll_offset) {
        episode_scroll = .{};
        scroll_selection = view.episode_selection;
        scroll_offset = view.episode_offset;
    }
    var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &episode_scroll }, .{
        .expand = .both,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
    });
    defer scroll.deinit();

    const row_h = @max(60, @ceil(2 * media_card.titleFont().lineHeight() + media_card.metaFont().lineHeight() + 12));
    const win = tmdb_pure.visibleRows(view.episode_count, row_h, scroll.si.viewport.y, scroll.si.viewport.h, 4);
    if (win.first > 0) {
        var sp = dvui.box(@src(), .{}, .{
            .id_extra = 69998,
            .min_size_content = .{ .w = 1, .h = row_h * @as(f32, @floatFromInt(win.first)) },
        });
        sp.deinit();
    }

    for (win.first..win.last) |i| {
        const e = &view.episodes[i];
        var title_buf: [200]u8 = undefined;
        const title = safeUtf8Buf(e.title[0..e.title_len], &title_buf);

        var button: dvui.ButtonWidget = undefined;
        button.init(@src(), .{}, .{
            .id_extra = i + view.episode_offset,
            .label = .{ .text = title },
            .expand = .horizontal,
            .background = true,
            .color_fill = cc.wrap(theme.colors.bg_surface),
            .color_fill_hover = cc.wrap(theme.colors.bg_hover),
            .color_fill_press = cc.wrap(theme.colors.bg_elevated),
            .color_border = cc.wrap(theme.colors.border_subtle),
            .border = .{ .h = 1 },
            .corners = dvui.CornerRect.all(0),
            .margin = dvui.Rect.all(0),
            .padding = .{ .x = 14, .w = 14 },
            .min_size_content = .{ .w = 0, .h = row_h - 1 },
            .max_size_content = .{ .w = std.math.floatMax(f32), .h = row_h - 1 },
        });
        button.processEvents();
        button.drawBackground();
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5 });
            defer row.deinit();
            dvui.icon(@src(), "Play episode", icons.tvg.lucide.play, .{}, .{ .min_size_content = theme.iconSize(.md), .color_text = cc.wrap(theme.colors.accent), .gravity_y = 0.5 });
            var col = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .gravity_y = 0.5, .margin = .{ .x = 12 } });
            defer col.deinit();
            const font = theme.mediaTitleFont(title, media_card.titleFont());
            var wrapped: [420]u8 = undefined;
            const shown = components.twoLineTitle(title, font, @max(1, col.data().contentRect().w), &wrapped);
            dvui.labelNoFmt(@src(), shown, .{}, .{ .font = font, .expand = .horizontal, .color_text = cc.wrap(theme.colors.text_primary), .padding = dvui.Rect.all(0) });
            var duration_buf: [32]u8 = undefined;
            var date_buf: [40]u8 = undefined;
            const date = pure.displayDate(safeUtf8Buf(e.date[0..e.date_len], &date_buf));
            const duration = pure.displayDuration(e.duration[0..e.duration_len], &duration_buf);
            if (date.len + duration.len > 0) {
                _ = dvui.label(@src(), "{s}{s}{s}", .{ date, if (date.len > 0 and duration.len > 0) "  ·  " else "", duration }, .{
                    .font = media_card.metaFont(),
                    .expand = .horizontal,
                    .color_text = cc.wrap(theme.colors.text_secondary),
                    .padding = .{ .y = 2 },
                });
            }
        }
        button.drawFocus();
        const clicked = button.clicked();
        button.deinit();
        if (clicked) _ = podcasts.playEpisodeAtGeneration(i, view.generation);
    }

    if (win.last < view.episode_count) {
        var sp = dvui.box(@src(), .{}, .{
            .id_extra = 69999,
            .min_size_content = .{ .w = 1, .h = row_h * @as(f32, @floatFromInt(view.episode_count - win.last)) },
        });
        sp.deinit();
    }
}
