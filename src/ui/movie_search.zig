//! Source comparison for a selected catalog film on the native Search page.
const std = @import("std");
const dvui = @import("dvui");
const components = @import("components.zig");
const icons = @import("icons");
const anime_images = @import("anime_images.zig");
const media_card = @import("media_card.zig");
const theme = @import("theme.zig");
const state = @import("../core/state.zig");
const search = @import("../services/search.zig");
const plugins = @import("../services/plugin_repo.zig");
const wanted = @import("../services/wanted.zig");

pub fn header(film: *const state.TmdbItem, width: f32) void {
    const title = film.title[0..film.title_len];
    const poster_w: f32 = if (width < 500) 68 else 96;
    var url_buf: [320]u8 = undefined;
    const url = @import("../core/loading_pure.zig").posterUrl(film.poster_path[0..film.poster_path_len], &url_buf);
    const tint = anime_images.tint(url);
    const stops = [_]dvui.Gradient.Stop{
        .{ .offset = 0, .color = components.tintOver(tint, theme.colors.bg_surface, 0.32) },
        .{ .offset = 0.85, .color = theme.colors.bg_surface },
    };
    var hero = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .gradient = .{ .linear = .{ .stops = &stops, .angle_degrees = 0 } } },
        .corners = dvui.CornerRect.all(theme.radius.lg),
        .padding = dvui.Rect.all(theme.spacing.md),
        .margin = .{ .h = theme.spacing.md },
    });
    defer hero.deinit();
    {
        const tex = anime_images.get(url);
        var art = dvui.box(@src(), .{}, .{
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_elevated },
            .corners = dvui.CornerRect.all(theme.radius.lg),
            .box_shadow = theme.elevation.md(),
            .min_size_content = .{ .w = poster_w, .h = poster_w * 1.5 },
            .max_size_content = .{ .w = poster_w, .h = poster_w * 1.5 },
        });
        defer art.deinit();
        if (tex) |t| {
            _ = dvui.image(@src(), .{ .source = .{ .texture = t } }, .{ .expand = .both, .corners = dvui.CornerRect.all(theme.radius.lg) });
        } else if (url.len > 0 and !anime_images.failed(url)) {
            components.coverSkeleton(@src(), 0, theme.radius.lg);
        } else {
            media_card.placeholderTinted(icons.tvg.lucide.film, anime_images.tint(url), theme.radius.lg);
        }
    }
    var info = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .padding = .{ .x = theme.spacing.lg, .y = 0, .w = 0, .h = 0 },
    });
    defer info.deinit();
    components.heroTitle(@src(), title, true);
    var rating_buf: [16]u8 = undefined;
    const rating = if (film.rating > 0) (std.fmt.bufPrint(&rating_buf, "{d:.1}/10", .{film.rating}) catch "") else "";
    components.metaLine(@src(), &.{ "Film", film.year[0..film.year_len], rating });
    if (width >= 500 and film.genre_text_len > 0) components.bodyText(@src(), film.genre_text[0..film.genre_text_len], theme.colors.text_tertiary);
    if (film.overview_len > 0) {
        const id = dvui.Id.extendId(info.data().id, @src(), @as(u32, @bitCast(film.id)));
        var expanded = dvui.dataGet(null, id, "synopsis", bool) orelse false;
        if (components.actionButton(@src(), if (expanded) "Hide synopsis" else "Synopsis", .secondary, 0)) {
            expanded = !expanded;
            dvui.dataSet(null, id, "synopsis", expanded);
        }
        if (expanded) components.bodyText(@src(), film.overview[0..film.overview_len], theme.colors.text_secondary);
    }
}

var wanted_generation: ?u32 = null;
var wanted_id: ?i64 = null;

fn filmYear(film: *const state.TmdbItem) u16 {
    return std.fmt.parseInt(u16, film.year[0..film.year_len], 10) catch 0;
}

pub fn sources(film: *const state.TmdbItem, count: usize, loading: bool, progress: @import("../services/resolver.zig").MovieProgress, filtered: bool, generation: u32) void {
    var buf: [96]u8 = undefined;
    const heading = if (count > 0)
        std.fmt.bufPrint(&buf, "{d} matching source{s}", .{ count, if (count == 1) "" else "s" }) catch "Matching sources"
    else "Sources";
    _ = dvui.label(@src(), "{s}", .{heading}, .{ .font = dvui.themeGet().font_heading, .color_text = .{ .color = theme.colors.text_primary }, .padding = .{ .y = theme.spacing.sm, .h = theme.spacing.sm } });
    if (loading) {
        var line: [96]u8 = undefined;
        const status = std.fmt.bufPrint(&line, "Searching · {d} of {d} checks complete", .{ progress.checked, progress.total }) catch "Searching sources…";
        const fraction = @as(f32, @floatFromInt(progress.checked)) / @as(f32, @floatFromInt(@max(1, progress.total)));
        components.ProgressBar(@src(), fraction, status, 0);
        return;
    }
    if (filtered) {
        components.bodyText(@src(), "No sources match these filters.", theme.colors.text_secondary);
        return;
    }
    if (count > 0 and !progress.cancelled) return;
    components.bodyText(@src(), if (progress.cancelled) "Search stopped." else if (progress.partial) "No matches from the sources that replied." else "No matching sources found.", theme.colors.text_secondary);
    var actions = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal, .padding = .{ .y = theme.spacing.md } });
    defer actions.deinit();
    if (components.actionButton(@src(), "Search again", .primary, 0)) search.submitMovie(film);
    if (count > 0 or @import("../services/profiles.zig").runningIsKid()) return;
    if (wanted_generation != generation) {
        wanted_id = wanted.lookup(.movie, film.title[0..film.title_len], filmYear(film));
        wanted_generation = generation;
    }
    wantedButton(film);
    if (components.actionButton(@src(), "Manage sources", .secondary, 2)) state.app.router.navigate(.connect);
    if (components.actionButton(@src(), "Install starter sources", .secondary, 3)) {
        const result = plugins.installStarterPack();
        state.showToast(result.message());
        if (result.ready()) search.submitMovie(film);
    }
}

fn wantedButton(film: *const state.TmdbItem) void {
    if (wanted_id) |wid| {
        if (components.heroButton(@src(), icons.tvg.lucide.@"bell-ring", "Auto-grab on · check now", .secondary, 1)) {
            state.showToast(if (wanted.checkNow(wid)) "Searching for a copy now" else "Wanted item not found");
        }
        return;
    }
    if (components.actionButton(@src(), "Auto-grab when available", .secondary, 1)) {
        switch (wanted.add(.{ .kind = .movie, .title = film.title[0..film.title_len], .year = filmYear(film) })) {
            .added, .exists => |id| {
                wanted_id = id;
                state.showToast("Added to Wanted — Opal will grab it when a copy appears");
            },
            .full => state.showToast("Wanted list is full"),
            .invalid => |why| state.showToast(why),
            .unavailable => state.showToast("Wanted list is unavailable right now"),
        }
    }
}
