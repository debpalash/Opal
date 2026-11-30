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
const episode_pure = @import("podcast_episode_pure.zig");
const anime_images = @import("anime_images.zig");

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
    // Populate the page on first open (no-op after the first fetch).
    loadPopularOnce();

    if (podcasts.retryEpisodesIfDue()) components.pollRefresh(500_000);
    const view = podcasts.snapshot();

    // Show page: the artwork's tint glows down from the top of the page
    // (premium pass, rule 1). get() drives the decode that tint() samples.
    const show_art = if (view.selected_idx != null) view.selected_artwork[0..view.selected_artwork_len] else "";
    if (show_art.len > 0) _ = anime_images.get(show_art);
    var pageroot = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .background = show_art.len > 0,
        .color_fill = if (show_art.len > 0) components.ambientFill(anime_images.tint(show_art)) else null,
    });
    defer pageroot.deinit();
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

// Listening progress for the episodes on the current page, looked up lazily
// (a few rows per frame) from the playback history and cached until the page
// changes. Read-only: the player remains the only writer.
const PROGRESS_UNKNOWN: f32 = -2;
const PROGRESS_NONE: f32 = -1;
const PROGRESS_LOOKUPS_PER_FRAME: usize = 6;
var progress_cache: [200]f32 = @splat(PROGRESS_UNKNOWN);
var progress_key: struct { selection: u64 = 0, offset: usize = 0, count: usize = 0 } = .{};

/// Cached progress for row i; null when the episode has none.
fn episodeProgress(view: *const Snapshot, i: usize, budget: *usize) ?episode_pure.Progress {
    if (i >= progress_cache.len) return null;
    if (progress_cache[i] == PROGRESS_UNKNOWN) {
        if (budget.* == 0) return null;
        budget.* -= 1;
        progress_cache[i] = PROGRESS_NONE;
        const e = &view.episodes[i];
        const enclosure = e.audio_url[0..@min(e.audio_url_len, e.audio_url.len)];
        var key_buf: [2048]u8 = undefined;
        const key = @import("../player/watch_history_pure.zig").persistedTarget(enclosure, &key_buf).identity;
        var pos: f64 = 0;
        var dur: f64 = 0;
        const db = @import("../core/db.zig");
        if ((key.len > 0 and db.watchGetProgress(key, &pos, &dur)) or
            (enclosure.len > 0 and !std.mem.eql(u8, key, enclosure) and db.watchGetProgress(enclosure, &pos, &dur)))
        {
            if (episode_pure.classify(pos, dur)) |p| progress_cache[i] = if (p.played) 2 else p.fraction;
        }
    }
    const v = progress_cache[i];
    if (v < 0) return null;
    return if (v > 1) .{ .fraction = 1, .played = true } else .{ .fraction = v, .played = false };
}

fn renderEpisodes(view: *const Snapshot) void {
    const layout_w = @import("../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale);
    const compact = layout_w < 700;

    if (progress_key.selection != view.episode_selection or progress_key.offset != view.episode_offset or progress_key.count != view.episode_count) {
        progress_cache = @splat(PROGRESS_UNKNOWN);
        progress_key = .{ .selection = view.episode_selection, .offset = view.episode_offset, .count = view.episode_count };
    }
    var lookup_budget: usize = PROGRESS_LOOKUPS_PER_FRAME;

    // Slim top bar: Back stays reachable while the hero scrolls away with the
    // list. No fill, no border — the ambient page fill shows through.
    {
        var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.sm, .w = theme.spacing.sm, .h = 0 },
        });
        defer bar.deinit();
        if (components.iconButton(@src(), icons.tvg.lucide.@"arrow-left", "Back", false)) {
            closeEpisodes();
            return;
        }
        if (view.episodes_loading) {
            dvui.spinner(@src(), .{
                .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
                .min_size_content = theme.iconSize(.md),
                .gravity_y = 0.5,
                .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
            });
        }
    }

    if (view.episode_count == 0) {
        renderShowHero(view, compact, null);
        if (view.episodes_loading)
            components.loadingState("Loading episodes…")
        else if (view.episodes_failed) {
            components.emptyState(icons.tvg.lucide.podcast, "Feed unavailable", "Reconnecting automatically. Cached episodes will stay available.");
            if (view.selected_idx) |idx| {
                var center = dvui.box(@src(), .{}, .{ .gravity_x = 0.5 });
                defer center.deinit();
                if (components.actionButton(@src(), "Retry now", .secondary, 52104)) loadEpisodes(idx);
            }
        } else components.emptyState(icons.tvg.lucide.podcast, "No episodes found", "This show did not publish a readable RSS episode list.");
        return;
    }

    if (view.episode_selection != scroll_selection or view.episode_offset != scroll_offset) {
        episode_scroll = .{};
        scroll_selection = view.episode_selection;
        scroll_offset = view.episode_offset;
    }
    // The hero lives INSIDE the episode scroll so the whole page scrolls as
    // one surface; the list's virtual window is offset by the hero's height.
    var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &episode_scroll }, .{
        .expand = .both,
        .background = false,
    });
    defer scroll.deinit();

    {
        var head = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer head.deinit();
        renderShowHero(view, compact, episodeProgress(view, 0, &lookup_budget));

        if (view.episode_count < view.episode_total) {
            var paging = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .padding = .{ .x = theme.spacing.xl, .y = 0, .w = theme.spacing.xl, .h = theme.spacing.sm },
            });
            defer paging.deinit();
            if (view.episode_offset > 0 and components.actionButton(@src(), "Previous episodes", .secondary, 52101))
                podcasts.changeEpisodePage(view.generation, false);
            _ = dvui.label(@src(), "{d}–{d} of {d} published episodes", .{ view.episode_offset + 1, view.episode_offset + view.episode_count, view.episode_total }, .{
                .color_text = cc.wrap(theme.colors.text_secondary),
                .gravity_y = 0.5,
                .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
            });
            if (view.episode_offset + view.episode_count < view.episode_total and components.actionButton(@src(), "Next episodes", .secondary, 52102))
                podcasts.changeEpisodePage(view.generation, true);
        }
        if (view.episodes_failed) _ = dvui.label(@src(), "Showing saved episodes. Reconnecting…", .{}, .{
            .color_text = cc.wrap(theme.colors.text_secondary),
            .padding = .{ .x = theme.spacing.xl, .y = 0, .w = theme.spacing.xl, .h = theme.spacing.sm },
        });
        components.sectionHeader("Episodes");
        hero_h = head.data().rect.h;
    }

    const row_h = episode_pure.rowHeight(media_card.titleFont().lineHeight(), media_card.metaFont().lineHeight());
    const win = tmdb_pure.visibleRows(view.episode_count, row_h, scroll.si.viewport.y - hero_h, scroll.si.viewport.h, 4);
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
        const progress = episodeProgress(view, i, &lookup_budget);
        const played = if (progress) |p| p.played else false;

        // Quiet row: no rest fill or hairline; hover lifts to bg_hover and
        // reveals the play glyph. Played episodes dim to tertiary ink.
        var button: dvui.ButtonWidget = undefined;
        button.init(@src(), .{}, .{
            .id_extra = i + view.episode_offset,
            .label = .{ .text = title },
            .expand = .horizontal,
            .background = true,
            .color_fill = cc.wrap(theme.transparent),
            .color_fill_hover = cc.wrap(theme.colors.bg_hover),
            .color_fill_press = cc.wrap(theme.colors.bg_pressed),
            .border = dvui.Rect.all(0),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .margin = .{ .x = theme.spacing.lg, .y = 0, .w = theme.spacing.lg, .h = 0 },
            .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.sm, .w = theme.spacing.md, .h = theme.spacing.sm },
            .min_size_content = .{ .w = 0, .h = row_h - 2 * theme.spacing.sm },
            .max_size_content = .{ .w = std.math.floatMax(f32), .h = row_h - 2 * theme.spacing.sm },
        });
        button.processEvents();
        button.drawBackground();
        const hovered = button.hovered() or button.focused();
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5 });
            defer row.deinit();
            // Fixed glyph slot: play on hover, a check when played, else empty —
            // the titles never shift as the pointer moves.
            {
                var slot = dvui.box(@src(), .{}, .{
                    .min_size_content = theme.iconSize(.md),
                    .max_size_content = .{ .w = theme.iconSize(.md).w, .h = theme.iconSize(.md).h },
                    .gravity_y = 0.5,
                });
                defer slot.deinit();
                if (hovered) {
                    dvui.icon(@src(), "Play episode", icons.tvg.lucide.play, .{}, .{ .min_size_content = theme.iconSize(.md), .color_text = cc.wrap(theme.colors.text_primary), .gravity_y = 0.5 });
                } else if (played) {
                    dvui.icon(@src(), "Played", icons.tvg.lucide.check, .{}, .{ .min_size_content = theme.iconSize(.sm), .color_text = cc.wrap(theme.colors.text_tertiary), .gravity_x = 0.5, .gravity_y = 0.5 });
                }
            }
            var col = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .gravity_y = 0.5, .margin = .{ .x = theme.spacing.md } });
            defer col.deinit();
            const font = theme.mediaTitleFont(title, media_card.titleFont());
            var wrapped: [420]u8 = undefined;
            const col_w = @max(1, col.data().contentRect().w);
            const shown = components.twoLineTitle(title, font, col_w, &wrapped);
            dvui.labelNoFmt(@src(), shown, .{}, .{ .font = font, .expand = .horizontal, .color_text = cc.wrap(if (played) theme.colors.text_tertiary else theme.colors.text_primary), .padding = dvui.Rect.all(0) });
            var duration_buf: [32]u8 = undefined;
            var date_buf: [40]u8 = undefined;
            const date = pure.displayDate(safeUtf8Buf(e.date[0..e.date_len], &date_buf));
            const duration = pure.displayDuration(e.duration[0..e.duration_len], &duration_buf);
            if (date.len + duration.len > 0) {
                _ = dvui.label(@src(), "{s}{s}{s}", .{ date, if (date.len > 0 and duration.len > 0) "  ·  " else "", duration }, .{
                    .font = media_card.metaFont(),
                    .expand = .horizontal,
                    .color_text = cc.wrap(if (played) theme.colors.text_tertiary else theme.colors.text_secondary),
                    .padding = .{ .y = theme.spacing.xxs },
                });
            }
            // In progress: 3px accent bar on a quiet track (rule 3).
            if (progress) |p| if (!p.played) {
                var track = dvui.box(@src(), .{}, .{
                    .expand = .horizontal,
                    .background = true,
                    .color_fill = cc.wrap(theme.colors.border_subtle),
                    .corners = dvui.CornerRect.all(theme.radius.pill),
                    .min_size_content = .{ .w = 0, .h = episode_pure.progress_track_h },
                    .max_size_content = .{ .w = std.math.floatMax(f32), .h = episode_pure.progress_track_h },
                    .margin = .{ .x = 0, .y = theme.spacing.xs, .w = 0, .h = 0 },
                });
                defer track.deinit();
                var fill = dvui.box(@src(), .{}, .{
                    .background = true,
                    .color_fill = cc.wrap(theme.colors.accent),
                    .corners = dvui.CornerRect.all(theme.radius.pill),
                    .min_size_content = .{ .w = col_w * p.fraction, .h = episode_pure.progress_track_h },
                    .max_size_content = .{ .w = col_w * p.fraction, .h = episode_pure.progress_track_h },
                });
                fill.deinit();
            };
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
    // Lazily resolved progress: come back for rows the budget skipped.
    for (win.first..win.last) |i| {
        if (i < progress_cache.len and progress_cache[i] == PROGRESS_UNKNOWN) {
            dvui.refresh(null, @src(), null);
            break;
        }
    }
}

/// Height of the hero + paging block above the list (previous frame), so the
/// virtual row window lines up with the scrolled position.
var hero_h: f32 = 0;

/// Show hero (premium pass, rule 1): square cover (radius.lg, elevation.md),
/// heroTitle, a quiet meta line, and ONE primary heroButton.
fn renderShowHero(view: *const Snapshot, compact: bool, latest: ?episode_pure.Progress) void {
    var title_buf: [160]u8 = undefined;
    const title = safeUtf8Buf(view.selected_name[0..view.selected_name_len], &title_buf);
    // Publisher from the grid record the show was opened from (when it is
    // still the same show — a later search may have replaced the results).
    var artist_buf: [96]u8 = undefined;
    const artist: []const u8 = if (view.selected_idx) |idx| blk: {
        if (idx >= view.result_count) break :blk "";
        const p = &view.results[idx];
        if (!std.mem.eql(u8, p.name[0..@min(p.name_len, p.name.len)], view.selected_name[0..view.selected_name_len])) break :blk "";
        break :blk safeUtf8Buf(p.artist[0..@min(p.artist_len, p.artist.len)], &artist_buf);
    } else "";
    var count_buf: [32]u8 = undefined;
    const count: []const u8 = if (view.episode_total > 0)
        std.fmt.bufPrint(&count_buf, "{d} episode{s}", .{ view.episode_total, if (view.episode_total == 1) "" else "s" }) catch ""
    else
        "";
    var date_buf: [40]u8 = undefined;
    const latest_date: []const u8 = if (view.episode_count > 0 and view.episode_offset == 0)
        pure.displayDate(safeUtf8Buf(view.episodes[0].date[0..view.episodes[0].date_len], &date_buf))
    else
        "";

    const art: f32 = if (compact) 96 else 132;
    var hero = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = .{ .x = theme.spacing.xl, .y = theme.spacing.md, .w = theme.spacing.xl, .h = theme.spacing.xl },
    });
    defer hero.deinit();
    {
        var frame = dvui.box(@src(), .{}, .{
            .min_size_content = .{ .w = art, .h = art },
            .max_size_content = .{ .w = art, .h = art },
            .background = true,
            .color_fill = cc.wrap(theme.colors.bg_surface),
            .corners = dvui.CornerRect.all(theme.radius.lg),
            .box_shadow = theme.elevation.md(),
            .margin = .{ .x = 0, .y = 0, .w = theme.spacing.xl, .h = 0 },
        });
        defer frame.deinit();
        if (view.selected_idx) |idx| {
            if (idx < pod_posters.len) components.galleryCoverArt(@src(), 51001, &pod_posters[idx], view.selected_artwork[0..view.selected_artwork_len], icons.tvg.lucide.podcast, theme.radius.lg, art, art);
        }
    }
    var info = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .gravity_y = 0.5 });
    defer info.deinit();
    components.heroTitle(@src(), title, compact);
    components.metaLine(@src(), &.{ artist, count, latest_date });
    if (view.episode_count > 0 and view.episode_offset == 0) {
        var actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .margin = .{ .x = 0, .y = theme.spacing.lg, .w = 0, .h = 0 } });
        defer actions.deinit();
        if (components.heroButton(@src(), icons.tvg.lucide.play, episode_pure.heroPlayLabel(latest), .primary, 51010))
            _ = podcasts.playEpisodeAtGeneration(0, view.generation);
    }
}
