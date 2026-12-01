//! A selected title owns its metadata and source checks until the dialog closes.
const std = @import("std");
const dvui = @import("dvui");
const components = @import("components.zig");
const icons = @import("icons");
const anime_images = @import("anime_images.zig");
const media_card = @import("media_card.zig");
const theme = @import("theme.zig");
const state = @import("../core/state.zig");
const tmdb = @import("../services/tmdb.zig");
const resolver = @import("../services/resolver.zig");
const plugins = @import("../services/plugin_repo.zig");
const release = @import("../services/release_status_pure.zig");
const wanted = @import("../services/wanted.zig");
const Backend = resolver.FilmBackend;
const libraries = [_]Backend{ .local, .jellyfin, .plex };
const sources = [_]Backend{ .stremio, .plugins, .archive, .yts, .indexers, .torznab };
const backends = std.meta.tags(Backend);
const Setup = enum { closed, choose, jellyfin, plex };
const check_timeout_ms = 15_000;

var open = false;
var film: state.TmdbItem = .{};
var setup: Setup = .closed;
var install: ?plugins.StarterInstall = null;
var checked_sources = false;
var deadline_ms: i64 = 0;
var timed_out = false;
var owner_route: @import("../core/router.zig").Route = .home;

var mutex: @import("../core/sync.zig").Mutex = .{};
var generation = std.atomic.Value(u64).init(0);
var pending: usize = 0;
var offers: [backends.len]resolver.FilmOffer = @splat(.{});
var libraries_checked: std.EnumSet(Backend) = .empty;

// ── Release window (TMDB release_dates) and the Wanted list ──
var rel_mutex: @import("../core/sync.zig").Mutex = .{};
var rel_generation = std.atomic.Value(u64).init(0);
var rel_dates: ?release.Dates = null;
var rel_loading = false;
/// Wanted-list id for this film, looked up once per dialog (and after add).
var wanted_id: ?i64 = null;

fn filmYear() u16 {
    return std.fmt.parseInt(u16, film.year[0..film.year_len], 10) catch 0;
}

fn startReleaseFetch() void {
    const id = rel_generation.fetchAdd(1, .acq_rel) + 1;
    rel_mutex.lock();
    rel_dates = null;
    rel_loading = false;
    rel_mutex.unlock();
    const t = &state.app.tmdb;
    if (isTv() or film.id <= 0 or t.api_key_len == 0) return;
    var key: [256]u8 = undefined;
    const key_len = @min(t.api_key_len, key.len);
    @memcpy(key[0..key_len], t.api_key[0..key_len]);
    rel_mutex.lock();
    rel_loading = true;
    rel_mutex.unlock();
    @import("../core/workers.zig").spawn(releaseWorker, .{ id, film.id, key, key_len }) catch finishRelease(id, null);
}

fn releaseWorker(id: u64, tmdb_id: i32, key: [256]u8, key_len: usize) void {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/3/movie/{d}/release_dates", .{tmdb_id}) catch return finishRelease(id, null);
    @import("../core/rate_limit.zig").acquire("tmdb-release", 20.0);
    const gpa = @import("../core/alloc.zig").allocator;
    const body = @import("../services/tmdb_api.zig").tmdbApiOwned(path, key[0..key_len], 256 * 1024);
    defer if (body) |b| gpa.free(b);
    finishRelease(id, if (body) |b| release.parseReleaseDates(gpa, b, "US") else null);
}

fn finishRelease(id: u64, dates: ?release.Dates) void {
    rel_mutex.lock();
    defer rel_mutex.unlock();
    if (rel_generation.load(.acquire) != id) return;
    rel_dates = dates;
    rel_loading = false;
    state.wakeUi();
}

fn resetChecks() void {
    mutex.lock();
    defer mutex.unlock();
    _ = generation.fetchAdd(1, .acq_rel);
    pending = 0;
    offers = @splat(.{});
    libraries_checked = .empty;
    checked_sources = false;
    deadline_ms = 0;
    timed_out = false;
}

fn publish(id: u64, backend: Backend, result: resolver.FilmOffer) void {
    mutex.lock();
    defer mutex.unlock();
    if (generation.load(.acquire) != id) return;
    offers[@backingInt(backend)] = result;
    pending -= 1;
    state.wakeUi();
}

fn checkWorker(id: u64, backend: Backend, movie: state.TmdbItem) void {
    publish(id, backend, resolver.filmOffer(backend, &movie, .{ .epoch64 = .{ .value = &generation, .expected = id } }));
}

fn check(list: []const Backend) void {
    for (list) |backend| {
        if (!backend.enabled()) continue;
        if (std.mem.indexOfScalar(Backend, &libraries, backend) != null) libraries_checked.insert(backend);
        mutex.lock();
        pending += 1;
        const id = generation.load(.acquire);
        mutex.unlock();
        @import("../core/workers.zig").spawn(checkWorker, .{ id, backend, film }) catch publish(id, backend, .{ .failed = true });
    }
}

// Keep completed matches and invalidate slow replies when the title check ends.
fn expireIfDue(now: i64) void {
    mutex.lock();
    defer mutex.unlock();
    if (deadline_ms == 0 or now < deadline_ms or pending == 0) return;
    _ = generation.fetchAdd(1, .acq_rel);
    pending = 0;
    timed_out = true;
}

fn retryTitle() void {
    resetChecks();
    check(&libraries);
    check(&sources);
    deadline_ms = @import("../core/io_global.zig").monotonicMilliTimestamp() + check_timeout_ms;
    dvui.timer(dvui.Id.extendId(null, @src(), 0), check_timeout_ms * std.time.us_per_ms);
    checked_sources = true;
    setup = .closed;
}

pub fn render() void {
    if (tmdb.details_request) |item| {
        tmdb.details_request = null;
        film = item;
        owner_route = state.app.router.current;
        open = true;
        setup = .closed;
        install = null;
        resetChecks();
        if (comptime !@import("../core/platform_pure.zig").mobile) {
            if (!isTv()) check(&libraries);
        }
        startReleaseFetch();
        wanted_id = if (isTv()) null else wanted.lookup(.movie, film.title[0..film.title_len], filmYear());
    }
    if (!open) return;
    if (owner_route != state.app.router.current) {
        open = false;
        resetChecks();
        return;
    }

    const size = theme.fitWindowSize(.{ .w = 610, .h = 490 }, .{ .w = 260, .h = 200 });
    var win = dvui.floatingWindow(@src(), .{ .modal = true, .modal_alpha = components.backdropAlpha(), .open_flag = &open }, components.dialogOptions(.{
        .min_size_content = size,
        .max_size_content = dvui.Options.MaxSize.size(size),
        .color_fill = .{ .color = theme.colors.bg_surface },
        .corners = theme.dims.rad_md,
    }));
    defer win.deinit();
    components.sheet(win);
    win.dragAreaSet(components.dialogHeader("Details", &open));
    if (!open) {
        resetChecks();
        return;
    }
    var title_buf: [128]u8 = undefined;
    const title = @import("../core/text.zig").safeUtf8Buf(film.title[0..film.title_len], &title_buf);
    if (comptime !@import("../core/platform_pure.zig").mobile) {
        if (setup == .plex or setup == .jellyfin) {
            const connected = if (setup == .plex) @import("../services/plex.zig").connectionSnapshot().server_len > 0 else @import("../services/jellyfin.zig").connectionSnapshot().connected;
            if (@import("../services/profiles.zig").runningIsKid()) {
                setup = .closed;
            } else if (connected) {
                resetChecks();
                check(&libraries);
                setup = .closed;
            } else {
                {
                    var head = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{ .x = theme.spacing.lg, .y = theme.spacing.md, .w = theme.spacing.lg, .h = theme.spacing.sm } });
                    defer head.deinit();
                    components.heroTitle(@src(), title, true);
                }
                if (components.actionButton(@src(), "Back to title", .secondary, 0)) setup = .closed;
                if (setup == .plex) @import("../services/plex.zig").renderConnectionForm();
                if (setup == .jellyfin) @import("jellyfin_ui.zig").renderConnectionEditor();
                return;
            }
        }
    }
    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();
    var body = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = dvui.Rect.all(theme.spacing.lg) });
    defer body.deinit();
    renderHero(title);
    // Phones skip the library/source checks, but the release window is
    // still the first thing to know about a film ("In theaters since …").
    if ((comptime @import("../core/platform_pure.zig").mobile) and !isTv()) {
        const rel = releaseNow();
        renderReleaseLine(rel.status, rel.dates, rel.fallback, rel.wait);
    }
    if (isTv() or comptime @import("../core/platform_pure.zig").mobile) {
        if (components.heroButton(@src(), if (isTv()) icons.tvg.lucide.tv else icons.tvg.lucide.search, if (isTv()) "See episodes" else "Find sources", .primary, 0)) {
            open = false;
            tmdb.openOrSearch(&film);
        }
    } else renderAvailability();
}

/// Poster + title + one meta line + a three-line synopsis. The poster comes
/// from the shared URL cache (never `film.poster_tex`: that texture belongs to
/// the grid row this copy was taken from and can be freed under the dialog).
fn renderHero(title: []const u8) void {
    var hero = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = .{ .x = 0, .y = 0, .w = 0, .h = theme.spacing.lg },
    });
    defer hero.deinit();
    {
        var url_buf: [320]u8 = undefined;
        const url = @import("../core/loading_pure.zig").posterUrl(film.poster_path[0..film.poster_path_len], &url_buf);
        const tex = anime_images.get(url);
        var art = dvui.box(@src(), .{}, .{
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_elevated },
            .corners = dvui.CornerRect.all(theme.radius.lg),
            .box_shadow = theme.elevation.md(),
            .min_size_content = .{ .w = 96, .h = 144 },
            .max_size_content = .{ .w = 96, .h = 144 },
        });
        defer art.deinit();
        if (tex) |t| {
            _ = dvui.image(@src(), .{ .source = .{ .texture = t } }, .{ .expand = .both, .corners = dvui.CornerRect.all(theme.radius.lg) });
        } else if (url.len > 0 and !anime_images.failed(url)) {
            components.coverSkeleton(@src(), 0, theme.radius.lg);
        } else {
            media_card.placeholderTinted(if (isTv()) icons.tvg.lucide.tv else icons.tvg.lucide.film, anime_images.tint(url), theme.radius.lg);
        }
    }
    var info = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = .{ .x = theme.spacing.lg, .y = 0, .w = 0, .h = 0 },
    });
    defer info.deinit();
    components.heroTitle(@src(), title, true);
    var rating_buf: [16]u8 = undefined;
    const rating = if (film.rating > 0) (std.fmt.bufPrint(&rating_buf, "{d:.1}", .{film.rating}) catch "") else "";
    components.metaLine(@src(), &.{ if (isTv()) "TV" else "Film", film.year[0..film.year_len], rating });
    if (film.overview_len > 0) {
        var synopsis: [512]u8 = undefined;
        const font = dvui.themeGet().font_body.withLineHeight(theme.line_height.relaxed);
        var overview = dvui.textLayout(@src(), .{}, .{
            .background = false,
            .expand = .horizontal,
            .font = font,
            .color_text = .{ .color = theme.colors.text_secondary },
            .padding = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = 0 },
            .max_size_content = .{ .w = std.math.floatMax(f32), .h = font.lineHeight() * 3 },
        });
        overview.addText(@import("../core/text.zig").safeUtf8Buf(film.overview[0..film.overview_len], &synopsis), .{});
        overview.deinit();
    }
}

/// Status pill + one human line: "In theaters since Oct 16, 2026 · digital
/// expected around Nov 30, 2026" (release_status_pure.describe).
fn renderReleaseLine(status: release.Status, dates: release.Dates, fallback: ?release.Day, waiting: bool) void {
    if (isTv()) return;
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .x = 0, .y = 0, .w = 0, .h = theme.spacing.xs } });
    defer row.deinit();
    if (status == .unknown and waiting) {
        components.bodyText(@src(), "Checking release dates…", theme.colors.text_tertiary);
        return;
    }
    switch (status) {
        .upcoming => components.statusPill("Coming soon", .info),
        .in_theaters => components.statusPill("In theaters", .warn),
        .digital => components.statusPill("On digital", .success),
        .unknown => {},
    }
    var line_buf: [128]u8 = undefined;
    const line = release.describe(&line_buf, status, dates, fallback);
    var text = dvui.textLayout(@src(), .{}, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .background = false,
        .color_text = .{ .color = theme.colors.text_secondary },
        .padding = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
    });
    text.addText(line, .{});
    text.deinit();
}

const ReleaseNow = struct { status: release.Status, dates: release.Dates, fallback: ?release.Day, wait: bool };

/// Snapshot of the release worker's result, classified against today.
fn releaseNow() ReleaseNow {
    rel_mutex.lock();
    const dates = rel_dates orelse release.Dates{};
    const wait = rel_loading;
    rel_mutex.unlock();
    const today: release.Day = @intCast(@divFloor(@import("../core/io_global.zig").timestamp(), std.time.s_per_day));
    const fallback = release.parseDay(film.release_date[0..film.release_date_len]);
    return .{ .status = release.classify(dates, fallback, today), .dates = dates, .fallback = fallback, .wait = wait };
}

/// Add to the Wanted list (auto-grab), or — once on it — force a search now.
fn wantedButton(kind: components.ActionKind) void {
    if (wanted_id) |wid| {
        if (components.heroButton(@src(), icons.tvg.lucide.@"bell-ring", "Auto-grab on · check now", kind, 1)) {
            state.showToast(if (wanted.checkNow(wid)) "Searching for a copy now" else "Wanted item not found");
        }
        return;
    }
    if (components.heroButton(@src(), icons.tvg.lucide.@"bell-plus", "Auto-grab when available", kind, 1)) {
        switch (wanted.add(.{ .kind = .movie, .title = film.title[0..film.title_len], .year = filmYear() })) {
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

fn isTv() bool {
    return std.mem.eql(u8, film.media_type[0..film.media_type_len], "tv");
}

fn renderAvailability() void {
    expireIfDue(@import("../core/io_global.zig").monotonicMilliTimestamp());
    var ready: std.EnumSet(Backend) = .empty;
    var failed = false;
    mutex.lock();
    const loading = pending > 0;
    for (backends, &offers) |backend, *offer| {
        if (offer.item != null) ready.insert(backend);
        failed = failed or offer.failed;
    }
    mutex.unlock();
    // The first match is THE action; further matches are quieter alternatives.
    if (ready.count() > 0) {
        var iter = ready.iterator();
        var first = true;
        var offers_row = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal, .margin = .{ .x = 0, .y = 0, .w = 0, .h = theme.spacing.sm } });
        defer offers_row.deinit();
        while (iter.next()) |backend| {
            const label = switch (backend) {
                .local => "Play local file",
                .jellyfin => "Play from Jellyfin",
                .plex => "Play from Plex",
                .archive => "Play from Internet Archive",
                .stremio => "Play from stream addon",
                .plugins => "Play from plugin",
                .yts => "Play from YTS",
                .indexers => "Play from torrent index",
                .torznab => "Play from configured indexer",
            };
            const primary = first;
            first = false;
            if (components.heroButton(@src(), icons.tvg.lucide.play, label, if (primary) .primary else .secondary, @backingInt(backend))) {
                mutex.lock();
                const selected = offers[@backingInt(backend)].item;
                mutex.unlock();
                if (selected) |row| {
                    if (!@import("../services/profiles_maturity.zig").allowTmdb(&film)) return;
                    if (resolver.rowRejected(&row)) {
                        retryTitle();
                        return;
                    }
                    open = false;
                    resetChecks();
                    tmdb.stashMovie(&film);
                    resolver.playResolvedItem(&row);
                }
                return;
            }
        }
    }
    if (install) |result| components.bodyText(@src(), result.message(), if (result.failed > 0 or !result.ready()) theme.colors.warning else theme.colors.text_secondary);

    // Where the film is in its release window decides the primary action: a
    // film still in theaters is auto-grabbed when a copy appears (with an
    // explicit "Search anyway"); a film on digital is searched first.
    const rel = releaseNow();
    const status = rel.status;
    if (ready.count() == 0) renderReleaseLine(status, rel.dates, rel.fallback, rel.wait);

    if (loading) {
        components.bodyText(@src(), if (checked_sources) "Searching sources…" else "Checking your library…", theme.colors.text_tertiary);
    } else if (checked_sources and ready.count() == 0) {
        components.bodyText(@src(), if (timed_out) "No copy from the sources that replied. Others timed out." else if (failed) "Some sources could not be reached. No copy found yet." else "No copy found in the sources checked.", theme.colors.text_secondary);
    } else if (ready.count() == 0 and failed) {
        components.bodyText(@src(), "Could not finish checking your library.", theme.colors.text_tertiary);
    }

    const kid = @import("../services/profiles.zig").runningIsKid();
    if (!loading and ready.count() == 0) {
        var actions = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal, .margin = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = theme.spacing.xs } });
        defer actions.deinit();
        const search_label = if (checked_sources) "Search again" else if (release.grabFirst(status)) "Search anyway" else "Find sources";
        if (release.grabFirst(status) and !kid) {
            wantedButton(.primary);
            if (components.heroButton(@src(), icons.tvg.lucide.search, search_label, .secondary, 0)) retryTitle();
        } else {
            if (components.heroButton(@src(), icons.tvg.lucide.search, search_label, .primary, 0)) retryTitle();
            if (!kid) wantedButton(.secondary);
        }
    }
    if (wanted_id != null and ready.count() == 0) components.bodyText(@src(), "On your wanted list. Opal keeps checking and downloads the best copy when one appears.", theme.colors.text_tertiary);
    if (!@import("../services/profiles.zig").runningIsKid()) {
        if (setup == .closed and components.actionButton(@src(), "Connect a source", .secondary, 0)) setup = .choose;
        if (setup == .choose) {
            if (!@import("../services/jellyfin.zig").connectionSnapshot().connected and components.actionButton(@src(), "Connect Jellyfin / Emby", .secondary, 0)) setup = .jellyfin;
            if (@import("../services/plex.zig").connectionSnapshot().server_len == 0 and components.actionButton(@src(), "Connect Plex", .secondary, 0)) setup = .plex;
            components.bodyText(@src(), "Starter sources search torrent indexes for this film.", theme.colors.text_secondary);
        }
        const retry = if (install) |result| result.failed > 0 or !result.ready() else false;
        if ((setup == .choose or retry) and components.actionButton(@src(), if (retry) "Retry installation" else "Install starter sources", .secondary, 0)) {
            install = plugins.installStarterPack();
            if (install.?.ready()) retryTitle();
        }
    }
    if (checked_sources and ready.count() == 0 and components.actionButton(@src(), "View other search results", .secondary, 0)) {
        open = false;
        resetChecks();
        tmdb.sendToSearch(&film);
    }
}

test "Native global modals offline SDL pixel capture: movie availability rejects remakes and stale replies" {
    const testing = std.testing;
    var movie: state.TmdbItem = .{};
    @memcpy(movie.title[0..4], "Dune");
    movie.title_len = 4;
    @memcpy(movie.year[0..4], "2021");
    movie.year_len = 4;

    var row: resolver.ResolvedItem = .{ .source = .jellyfin, .year = 1984, .jf_item_id_len = 1 };
    @memcpy(row.name[0..4], "Dune");
    row.name_len = 4;
    @memcpy(row.catalog_kind[0..5], "Movie");
    row.catalog_kind_len = 5;
    try testing.expect(!resolver.filmMatches(&movie, &row));
    row.year = 2021;
    try testing.expect(resolver.filmMatches(&movie, &row));
    @memcpy(row.catalog_kind[0..6], "Series");
    row.catalog_kind_len = 6;
    try testing.expect(!resolver.filmMatches(&movie, &row));

    resetChecks();
    const old = generation.load(.acquire);
    resetChecks();
    publish(old, .jellyfin, .{ .item = row });
    try testing.expect(offers[@backingInt(Backend.jellyfin)].item == null);
    try testing.expectEqual(@as(usize, 0), pending);

    const current = generation.load(.acquire);
    pending = 2;
    deadline_ms = 100;
    publish(current, .local, .{ .item = row });
    expireIfDue(99);
    try testing.expectEqual(@as(usize, 1), pending);
    expireIfDue(100);
    publish(current, .jellyfin, .{ .item = row });
    try testing.expect(timed_out);
    try testing.expect(offers[@backingInt(Backend.local)].item != null);
    try testing.expect(offers[@backingInt(Backend.jellyfin)].item == null);
    resetChecks();
}
