//! A selected title owns its metadata and source checks until the dialog closes.
const std = @import("std");
const dvui = @import("dvui");
const components = @import("components.zig");
const theme = @import("theme.zig");
const state = @import("../core/state.zig");
const tmdb = @import("../services/tmdb.zig");
const resolver = @import("../services/resolver.zig");
const plugins = @import("../services/plugin_repo.zig");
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
    }
    if (!open) return;
    if (owner_route != state.app.router.current) {
        open = false;
        resetChecks();
        return;
    }

    const size = theme.fitWindowSize(.{ .w = 610, .h = 490 }, .{ .w = 260, .h = 200 });
    var win = dvui.floatingWindow(@src(), .{ .modal = true, .open_flag = &open }, .{
        .min_size_content = size,
        .max_size_content = dvui.Options.MaxSize.size(size),
        .color_fill = .{ .color = theme.colors.bg_surface },
        .corners = theme.dims.rad_md,
    });
    defer win.deinit();
    win.dragAreaSet(dvui.windowHeader("Details", "", &open));
    if (!open) {
        resetChecks();
        return;
    }
    var title_buf: [128]u8 = undefined;
    const title = @import("../core/text.zig").safeUtf8Buf(film.title[0..film.title_len], &title_buf);
    _ = dvui.label(@src(), "{s}", .{title}, .{ .font = dvui.themeGet().font_heading });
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
                if (components.actionButton(@src(), "Back to title", .secondary, 0)) setup = .closed;
                if (setup == .plex) @import("../services/plex.zig").renderConnectionForm();
                if (setup == .jellyfin) @import("jellyfin_ui.zig").renderConnectionEditor();
                return;
            }
        }
    }
    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();
    var body = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = dvui.Rect.all(12) });
    defer body.deinit();
    var meta: [64]u8 = undefined;
    const kind: []const u8 = if (isTv()) "TV" else "Film";
    const year = film.year[0..film.year_len];
    const text = if (film.rating > 0)
        std.fmt.bufPrint(&meta, "{s}  {s}  {d:.1}/10", .{ kind, year, film.rating }) catch kind
    else
        std.fmt.bufPrint(&meta, "{s}  {s}", .{ kind, year }) catch kind;
    components.bodyText(@src(), text, theme.colors.text_secondary);
    if (film.overview_len > 0) {
        var synopsis: [512]u8 = undefined;
        components.bodyText(@src(), @import("../core/text.zig").safeUtf8Buf(film.overview[0..film.overview_len], &synopsis), theme.colors.text_primary);
    }
    if (isTv() or comptime @import("../core/platform_pure.zig").mobile) {
        if (components.actionButton(@src(), if (isTv()) "See episodes" else "Find sources", .primary, 0)) {
            open = false;
            tmdb.openOrSearch(&film);
        }
    } else renderAvailability();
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
    var iter = ready.iterator();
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
        if (components.actionButton(@src(), label, .primary, @backingInt(backend))) {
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
    if (install) |result| components.bodyText(@src(), result.message(), if (result.failed > 0 or !result.ready()) theme.colors.warning else theme.colors.text_secondary);
    if (loading) {
        components.bodyText(@src(), if (checked_sources) "Checking availability…" else "Checking your library…", theme.colors.text_secondary);
    } else if (checked_sources and ready.count() == 0) {
        components.bodyText(@src(), if (timed_out) "No match from the sources that replied. Others timed out." else if (failed) "Some sources could not be reached. No match found yet." else "No matching copy found in the sources checked.", theme.colors.text_secondary);
    } else if (ready.count() == 0) {
        var name_buf: [64]u8 = undefined;
        var names: std.Io.Writer = .fixed(&name_buf);
        for (libraries) |lib| {
            if (!libraries_checked.contains(lib)) continue;
            if (names.buffered().len > 0) names.writeAll(", ") catch return;
            names.writeAll(switch (lib) {
                .local => "local files",
                .jellyfin => "Jellyfin / Emby",
                .plex => "Plex",
                else => unreachable,
            }) catch return;
        }
        var message_buf: [160]u8 = undefined;
        const message = if (names.buffered().len == 0)
            "Connect a library or check other sources for this film."
        else if (failed)
            std.fmt.bufPrint(&message_buf, "Could not finish checking {s}. You can try other sources.", .{names.buffered()}) catch return
        else
            std.fmt.bufPrint(&message_buf, "No match in {s}. Check other sources for this film.", .{names.buffered()}) catch return;
        components.bodyText(@src(), message, theme.colors.text_secondary);
    }
    if (!loading and ready.count() == 0 and components.actionButton(@src(), if (checked_sources) "Check again" else "Check availability", .primary, 0)) retryTitle();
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
