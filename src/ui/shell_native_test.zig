//! Actual full-shell pixels with explicit offline fixtures and isolated HOME.
const std = @import("std");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const router = @import("../core/router.zig");
const theme = @import("theme.zig");
const alloc = @import("../core/alloc.zig").allocator;
const search = @import("../services/search.zig");
const resolver = @import("../services/resolver.zig");
const capture = @import("native_capture.zig");
const Case = struct { name: []const u8, route: router.Route, tab: state.DrawerTab = .TMDB, settings: state.SettingsTab = .General, plugin: router.PluginTab = .sources, sidebar: ?bool = null, navigate_anime: bool = false, hover_sidebar: bool = false, fullscreen_comics: bool = false, toggle_sidebar: bool = false, ui_scale: f32 = 1, scope: ?search.scope_model.Scope = null, remove_scope: bool = false, clear_query: bool = false, clear_query_click: bool = false, submit_query: bool = false, navigate_movies: bool = false, nav_api: bool = false, ranking_fixture: bool = false, comic_reader: bool = false, novels_empty: bool = false, anime_episodes: bool = false, wallpaper_performance: bool = false, reading_mode: bool = false, continue_fixture: enum { empty, populated, hidden, filtered } = .empty };
var current: Case = undefined;
var first_frame = true;
var preset: theme.ThemePreset = .midnight;
var fixture_rows: ?[]resolver.ResolvedItem = null;
const library = @import("../services/local_library.zig");
const local_ui = @import("local_library_ui.zig");
var local_items: [3]library.Item = undefined;
var local_roots: [1]library.Root = undefined;
var frames: usize = 0;
var captured: usize = 0;
var saved_episode_y: f32 = 0;
fn captureCase(size: [2]u32) !void {
    const io = @import("../core/io_global.zig");
    if (io.getenv("OPAL_SHELL_CASE") orelse io.getenv("OPAL_NATIVE_CASE")) |filter| {
        var names = std.mem.splitScalar(u8, filter, ',');
        var selected = false;
        while (names.next()) |name| {
            if (name.len > 0 and std.mem.startsWith(u8, current.name, name)) selected = true;
        }
        if (!selected) return;
    }
    try capture.capture(size[0], size[1], current.name, setup, draw, cleanup);
    captured += 1;
}
fn field(buffer: []u8, len: *usize, value: []const u8) void {
    len.* = @min(buffer.len, value.len);
    @memcpy(buffer[0..len.*], value[0..len.*]);
}
fn setup() !void {
    @import("connections.zig").resetEditorForTest();
    if (std.mem.eql(u8, current.name, "wallpaper-accounts")) @import("connections.zig").editWallpapers();
    if (std.mem.startsWith(u8, current.name, "jackett-")) {
        @import("connections.zig").editJackett();
        @import("jackett_connection.zig").setFixtureForTest(std.mem.eql(u8, current.name, "jackett-connection"));
    }
    @import("shell.zig").setSidebarFixtureForTest(current.sidebar);
    state.app.sidebar_closed_groups = 0b11100;
    theme.active_preset = preset;
    state.app.page_shell_enabled = true;
    state.app.ui_scale = current.ui_scale;
    state.app.fullscreen_player_idx = if (current.fullscreen_comics) 0 else null;
    state.app.router.current = current.route;
    search.enterSearchContext(.global, "");
    search.setSearchScope(current.scope orelse .all);
    state.app.browse_source = current.tab;
    if (current.nav_api) state.navigateToTabNow(current.tab);
    state.app.settings_tab = current.settings;
    state.app.plugin_tab = current.plugin;
    @import("../services/plugins.zig").setSourceFixtureForTest(current.route == .plugins and current.plugin == .sources);
    state.app.config_loaded.store(current.route == .settings, .release);
    if (current.route == .history) {
        const history = @import("../player/watch_history.zig");
        const names = [_][]const u8{ "Cowboy Bebop — Session 01: Asteroid Blues", "A very long movie title with director commentary and multilingual audio", "夜明けの物語 — Chapter one" };
        history.count = names.len;
        for (names, 0..) |name, i| {
            history.entries[i] = .{ .percent = @as(f64, @floatFromInt(i + 1)) * 24 };
            field(&history.entries[i].name, &history.entries[i].name_len, name);
        }
    }
    state.app.content_cache_enabled = false;
    state.app.taste_enabled = false;

    if (current.route == .home) seedContinueFixture();
    if (current.comic_reader) {
        field(&state.app.comic.title, &state.app.comic.title_len, "Beck - Mongolian Chop Squad — A very long chapter title");
        state.app.comic.page_count = 87;
        state.app.comic.current_page = 0;
        state.app.comic.dl_progress.store(87, .release);
    }
    if (current.tab == .RSS) {
        const rss = @import("../services/rss.zig");
        rss.setNativeFixtureForTest(true);
        rss.item_count = 8;
        for (rss.items[0..8], 0..) |*item, i| {
            item.* = .{ .seeds = 42, .peers = 7, .size_bytes = 1024 * 1024 * 900 };
            field(&item.title, &item.title_len, if (i % 2 == 0) "New stories and ideas from independent publishers" else "A film collection — Exploring the world through cinema");
            if (i % 2 == 0) {
                field(&item.url, &item.url_len, "https://example.invalid/article");
                field(&item.date, &item.date_len, "Thu, 29 Oct 2026");
            } else field(&item.magnet, &item.magnet_len, "magnet:?xt=urn:btih:0000000000000000000000000000000000000000");
        }
    }
    first_frame = true;
    frames = 0;
    if (std.mem.eql(u8, current.name, "podcast-episode-back")) {
        var buf: [8192]u8 = undefined;
        var xml = std.Io.Writer.fixed(&buf);
        try xml.writeAll("<rss><channel>");
        for (0..60) |i| try xml.print("<item><title>Recording {d}</title><enclosure url='https://example.test/{d}.wav'/></item>", .{ i, i });
        try xml.writeAll("</channel></rss>");
        try std.testing.expect(@import("../services/podcasts.zig").setEpisodeFeedForTest(buf[0..xml.end]));
    }
    if (current.navigate_anime) @import("../services/anime.zig").setLoadingFixtureForTest(true);
    if (current.route == .watching) {
        for (&local_items, 0..) |*item, i| {
            item.* = .{ .id = @intCast(i + 1), .size = 2_400_000_000 };
            field(&item.title, &item.title_len, "A long offline library title — episode with multilingual subtitles and director commentary");
            field(&item.path, &item.path_len, "/offline-fixture/long-folder-name/representative-episode-with-a-long-filename.mkv");
            field(&item.kind, &item.kind_len, "video");
        }
        local_roots[0] = .{ .id = 1 };
        field(&local_roots[0].path, &local_roots[0].path_len, "/offline-fixture/representative-library-root-with-a-long-folder-name");
        local_ui.setFixtureForTest(&local_items, &local_roots, local_items[0]);
    }
    if (current.route == .search) {
        const rows = try alloc.alloc(resolver.ResolvedItem, 8);
        fixture_rows = rows;
        const names = [_][]const u8{ "Reacher", "千と千尋の神隠し — Spirited Away", "Offline anime fixture", "Offline comic fixture", "Offline book fixture", "Offline song fixture", "Offline podcast fixture", "Unmatched release fixture" };
        for (rows, 0..) |*row, i| {
            row.* = .{};
            row.source = switch (i) {
                0, 1 => .tmdb,
                2 => .anime,
                3 => .comics,
                4 => .novels,
                5 => .music,
                6 => .podcast,
                else => .torrent,
            };
            row.catalog_id = if (i < 2) @intCast(i + 1) else 0;
            field(&row.catalog_kind, &row.catalog_kind_len, if (i == 0) "tv" else "movie");
            field(&row.name, &row.name_len, names[i]);
            field(&row.summary, &row.summary_len, "Offline layout fixture. Covers and content are representative geometry; provider availability and playback are not asserted.");
            field(&row.url, &row.url_len, names[i]);
            field(&row.poster_url, &row.poster_url_len, "fixture://offline-cover");
            row.match_pct = 100;
            row.year = 2022;
        }
        if (current.ranking_fixture) {
            const ranked_names = [_][]const u8{ "Arsene Lupin", "Lupin III: The First", "Lupin", "Lupin's Tales", "Lupin", "LUPIN ZERO", "Belfort & Lupin", "Lupine" };
            const ranks = [_]u16{ 1, 2, 1, 2, 6, 3, 4, 5 };
            for (rows, 0..) |*row, i| {
                row.source = .tmdb;
                row.catalog_id = @intCast(i + 1);
                row.catalog_rank = ranks[i];
                field(&row.name, &row.name_len, ranked_names[i]);
                field(&row.catalog_kind, &row.catalog_kind_len, if (i == 0 or i == 1 or i == 4) "movie" else "tv");
                row.year = if (i == 2) 2021 else 2020;
                row.score = resolver.rankForTest(row.*, "lupin");
            }
        }
        const fixture_query = if (current.ranking_fixture) "lupin" else "Offline layout fixtures";
        resolver.clearResults();
        resolver.results_mutex.lock();
        @memcpy(resolver.results[0..rows.len], rows);
        resolver.result_count = rows.len;
        field(&resolver.resolver_query, &resolver.resolver_query_len, fixture_query);
        resolver.results_mutex.unlock();
        search.setUniversalQuery(fixture_query);
        search.setSearchScope(current.scope orelse .all);
    } else @memset(&state.app.magnet_buf, 0);
}
fn texture(index: usize) !dvui.Texture {
    var rgba: [64 * 96 * 4]u8 = undefined;
    for (0..64 * 96) |p| {
        rgba[p * 4] = @intCast(35 + index * 15);
        rgba[p * 4 + 1] = @intCast(40 + p / 64);
        rgba[p * 4 + 2] = @intCast(100 + index * 12);
        rgba[p * 4 + 3] = 255;
    }
    return dvui.Texture.fromImageSource(.{ .pixels = .{ .rgba = &rgba, .width = 64, .height = 96, .interpolation = .linear } });
}
fn draw() !void {
    @import("components.zig").beginFrame();
    @import("settings.zig").beginFrame();
    try @import("brands.zig").verifyForTest();
    if (std.mem.eql(u8, current.name, "wallpaper-gallery-motion") and @import("../core/io_global.zig").getenv("OPAL_TEST_WALLPAPER_VIDEO") != null) {
        @import("../core/io_global.zig").sleep(100 * std.time.ns_per_ms);
        if (frames >= 6) try std.testing.expect(@import("../services/wallpapers.zig").motionReadyForTest());
    }

    @import("components.zig").clearToggleBoundsForTest();
    if (frames == 0) {
        // Hidden fixtures must not inherit the user's live pointer position.
        const viewport = dvui.windowRectPixels();
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = .{ .x = viewport.w - 8, .y = viewport.h - 8 } });
    }
    if (std.mem.eql(u8, current.name, "podcast-episode-back")) {
        if (frames == 2) {
            const center = @import("shell.zig").sidebarBoundsForTest().content.center();
            _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = center });
            _ = try dvui.currentWindow().addEventMouseWheel(-600, .vertical, null);
        }
        if (frames == 4) {
            saved_episode_y = @import("podcasts_ui.zig").episodeScrollYForTest();
            try std.testing.expect(saved_episode_y > 0);
            state.gotoPlayer();
        }
        if (frames == 6) state.app.router.goBack();
    }
    if (std.mem.eql(u8, current.name, "sidebar-library-search") and (frames == 2 or frames == 4 or frames == 6)) {
        const shell = @import("shell.zig");
        const rect = switch (frames) {
            2 => shell.sidebarPrimaryBoundsForTest()[2],
            4 => shell.listen_heading_for_test,
            else => shell.sidebarPrimaryBoundsForTest()[1],
        };
        try std.testing.expect(rect.w > 0 and rect.h > 0);
        const window = dvui.currentWindow();
        _ = try window.addEventMouseMotion(.{ .pt = rect.center() });
        _ = try window.addEventMouseButton(.left, .press);
        _ = try window.addEventMouseButton(.left, .release);
    }
    if (current.hover_sidebar and (frames == 2 or frames == 5)) {
        const bounds = @import("shell.zig").sidebarBoundsForTest();
        const point = if (frames == 2)
            dvui.Point.Physical{ .x = bounds.sidebar.x + 20, .y = bounds.sidebar.y + 20 }
        else
            dvui.Point.Physical{ .x = bounds.content.x + bounds.content.w - 20, .y = bounds.content.y + 20 };
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = point });
    }
    if (current.toggle_sidebar and (frames == 4 or frames == 6)) {
        const toggle = @import("shell.zig").sidebarToggleBoundsForTest();
        try std.testing.expect(toggle.w > 0 and toggle.h > 0);
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = toggle.center() });
        _ = try dvui.currentWindow().addEventMouseButton(.left, .press);
        _ = try dvui.currentWindow().addEventMouseButton(.left, .release);
    }
    if (current.navigate_movies and frames == 2) {
        const bounds = @import("shell.zig").sidebarMoviesBoundsForTest();
        try std.testing.expect(bounds.w > 0);
        const window = dvui.currentWindow();
        _ = try window.addEventMouseMotion(.{ .pt = bounds.center() });
        _ = try window.addEventMouseButton(.left, .press);
        _ = try window.addEventMouseButton(.left, .release);
    }
    if (current.submit_query and frames == 4) {
        const bounds = @import("shell.zig").queryBoundsForTest();
        try std.testing.expect(bounds.w > 0);
        const window = dvui.currentWindow();
        _ = try window.addEventMouseMotion(.{ .pt = bounds.center() });
        _ = try window.addEventMouseButton(.left, .press);
        _ = try window.addEventMouseButton(.left, .release);
    }
    if (current.submit_query and frames == 5) {
        try std.testing.expect(@import("shell.zig").queryFocusedForTest());
        @memcpy(state.app.magnet_buf[0..5], "test\x00");
        _ = try dvui.currentWindow().addEventKey(.{ .code = .enter, .action = .down, .mod = .none });
    }
    if (current.remove_scope and frames == 4) {
        const bounds = @import("shell.zig").scopeRemoveBoundsForTest();
        try std.testing.expect(bounds.w > 0 and bounds.h > 0);
        const window = dvui.currentWindow();
        _ = try window.addEventMouseMotion(.{ .pt = bounds.center() });
        _ = try window.addEventMouseButton(.left, .press);
        _ = try window.addEventMouseButton(.left, .release);
    }
    if (current.clear_query and frames == 4) search.clearShellSearch();
    if (current.clear_query_click and frames == 4) {
        const bounds = @import("shell.zig").clearQueryBoundsForTest();
        try std.testing.expect(bounds.w > 0);
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = bounds.center() });
        _ = try dvui.currentWindow().addEventMouseButton(.left, .press);
        _ = try dvui.currentWindow().addEventMouseButton(.left, .release);
    }
    if (current.clear_query_click and frames == 5) _ = try dvui.currentWindow().addEventText(.{ .text = "moon" });
    if (current.navigate_anime and frames == 4) {
        const bounds = @import("shell.zig").sidebarAnimeBoundsForTest();
        try std.testing.expect(bounds.w > 0 and bounds.h > 0);
        const window = dvui.currentWindow();
        _ = try window.addEventMouseMotion(.{ .pt = bounds.center() });
        _ = try window.addEventMouseButton(.left, .press);
        _ = try window.addEventMouseButton(.left, .release);
    }
    if (current.navigate_anime and frames == 5) _ = try dvui.currentWindow().addEventKey(.{ .code = .tab, .action = .down, .mod = .none });

    if (first_frame and current.route == .browse and current.tab == .Anime) {
        var items: [8]state.AnimeResult = undefined;
        for (&items, 0..) |*item, i| {
            item.* = .{ .anilist_id = @intCast(i + 1), .year = 2025, .score = 8.8, .episodes = 24, .poster_attempted = true };
            field(&item.name, &item.name_len, "A long anime title — The Extraordinary Adventure Beyond the Horizon");
            field(&item.atype, &item.atype_len, "TV");
            item.poster_tex = try texture(i);
        }
        @import("../services/anime.zig").setNativeFixtureForTest(&items);
        if (current.anime_episodes) try @import("../services/anime.zig").setEpisodeNativeFixtureForTest();
    }
    if (first_frame and current.route == .browse and (current.tab == .Comics or current.tab == .Novels)) {
        var textures: [8]dvui.Texture = undefined;
        for (&textures, 0..) |*art, i| art.* = try texture(i);
        if (current.tab == .Comics) @import("../services/comics.zig").setNativeFixtureForTest(&textures) else @import("../services/novels.zig").setNativeFixtureForTest(if (current.novels_empty) &.{} else &textures);
        if (current.novels_empty) for (textures) |art| dvui.textureDestroyLater(art);
    }
    if (first_frame and current.route == .browse and (current.tab == .Iptv or current.tab == .Radio or current.tab == .Drama)) {
        var textures: [8]dvui.Texture = undefined;
        for (&textures, 0..) |*art, i| art.* = try texture(i);
        switch (current.tab) {
            .Iptv => @import("../services/iptv.zig").setNativeFixtureForTest(&textures),
            .Radio => @import("../services/radio.zig").setNativeFixtureForTest(&textures),
            else => @import("../services/drama.zig").setNativeFixtureForTest(&textures),
        }
    }
    if (first_frame and (current.route == .home or (current.route == .browse and current.tab == .TMDB))) {
        state.app.tmdb.loaded_once = true;
        state.app.tmdb.view = .Search;
        for (0..8) |i| {
            var item: state.TmdbItem = .{ .id = @intCast(i + 1), .rating = 8.7, .poster_attempted = true };
            field(&item.title, &item.title_len, "A long cinema title — The Extraordinary Journey Beyond the Horizon");
            field(&item.year, &item.year_len, "2025");
            field(&item.media_type, &item.media_type_len, "movie");
            field(&item.overview, &item.overview_len, "Offline visual fixture for title clipping, poster proportions and card actions.");
            item.poster_tex = try texture(i);
            if (current.route == .home) try state.app.tmdb.watchlist.append(alloc, item) else try state.app.tmdb.results.append(alloc, item);
        }
    }
    if (first_frame and current.route == .browse and current.tab == .Wallpapers) {
        @import("../services/wallpapers.zig").setNativeFixtureForTest();
        if (current.wallpaper_performance) @import("../services/wallpapers.zig").setLargeFixtureForTest();
        if (std.mem.startsWith(u8, current.name, "wallpaper-gallery")) {
            const wallpaper = @import("../services/wallpapers.zig");
            wallpaper.openGalleryForTest(2);
            if (std.mem.eql(u8, current.name, "wallpaper-gallery-apply")) wallpaper.setApplyFixtureForTest();
            try std.testing.expect(wallpaper.galleryKey(.right));
            try std.testing.expect(wallpaper.galleryKey(.left));
            if (std.mem.eql(u8, current.name, "wallpaper-gallery-zoom")) wallpaper.actualSizeForTest();
            if (@import("../core/io_global.zig").getenv("OPAL_TEST_WALLPAPER_ORIGINAL")) |path| {
                const bytes = try @import("../core/io_global.zig").cwdReadFileAlloc(path, alloc, 32 * 1024 * 1024);
                defer alloc.free(bytes);
                try @import("wallpaper_image.zig").seedForTest("https://fixture.test/wallpaper-2.jpg", bytes);
            }
        }
        if (std.mem.eql(u8, current.name, "wallpaper-gallery-motion")) {
            if (@import("../core/io_global.zig").getenv("OPAL_TEST_WALLPAPER_VIDEO")) |path| @import("../services/wallpapers.zig").setMotionFixtureForTest(path);
        }
        for (0..6) |i| {
            var url: [128]u8 = undefined;
            @import("anime_images.zig").seedForTest(try std.fmt.bufPrint(&url, "https://fixture.test/wallpaper-{d}.jpg", .{i}), try texture(i));
        }
    }
    if (first_frame and current.route == .browse and current.tab == .YouTube) {
        state.app.yt.loaded_once = true;
        state.app.yt.last_fetch_s = 9_999_999_999;
        for (0..8) |i| {
            var item: state.YtItem = .{ .duration = 3661, .views = 1234567, .thumb_attempted = true };
            field(&item.title, &item.title_len, if (i == 1) "世界の音楽と映画 — A journey through cinema and music" else "A long video title — Exploring the world through cinema and music");
            field(&item.uploader, &item.uploader_len, "Offline fixture channel");
            // A completed decode burst exercises the per-frame GPU upload cap.
            const pixels = try alloc.alloc(u8, 160 * 90 * 4);
            for (0..160 * 90) |pixel| {
                pixels[pixel * 4] = @intCast(35 + i * 15);
                pixels[pixel * 4 + 1] = @intCast(40 + pixel / 160);
                pixels[pixel * 4 + 2] = @intCast(100 + i * 12);
                pixels[pixel * 4 + 3] = 255;
            }
            if (i == 2) {
                alloc.free(pixels);
                item.thumb_failed = true;
                item.thumb_attempts = 3;
            } else item.thumb_pixels = pixels;
            item.thumb_w = 160;
            item.thumb_h = 90;
            try state.app.yt.results.append(alloc, item);
        }
    }
    if (first_frame and current.route == .search) {
        // Only explicit fixtures receive test textures; no artwork worker runs.
        const rows = fixture_rows orelse return error.MissingFixture;
        // Fixture identities are copied by the production view cache; expose
        // only its test snapshot here rather than a different renderer.
        for (rows, 0..) |*row, i| {
            const art = try texture(i);
            search.setGalleryTextureForTest(resolver.content.identity(row.*), row.poster_url[0..row.poster_url_len], art, art.width, art.height);
        }
    }
    first_frame = false;
    var thumbnails_before: usize = 0;
    for (state.app.yt.results.items) |item| {
        if (item.thumb_tex != null) thumbnails_before += 1;
    }
    const provider_mask = resolver.source_mask.load(.acquire);
    const render_start = @import("../core/io_global.zig").monotonicMilliTimestamp();
    @import("shell.zig").desktop_reading_autohide = current.reading_mode;
    defer @import("shell.zig").desktop_reading_autohide = false;
    if (current.reading_mode and frames >= 2 and frames <= 3) {
        // Read down a long grid with the pointer mid-page (off every edge).
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = .{ .x = dvui.windowRectPixels().w * 0.6, .y = dvui.windowRectPixels().h * 0.6 } });
        _ = try dvui.currentWindow().addEventMouseWheel(-400, .vertical, null);
    }
    // Then rest the pointer on the top edge: the bar must peek as an overlay.
    if (current.reading_mode and frames == 5) _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = .{ .x = dvui.windowRectPixels().w * 0.5, .y = 2 } });
    if (current.wallpaper_performance and frames >= 2) {
        _ = try dvui.currentWindow().addEventMouseMotion(.{ .pt = .{ .x = dvui.windowRectPixels().w - 80, .y = 400 } });
        _ = try dvui.currentWindow().addEventMouseWheel(-800, .vertical, null);
    }
    if (current.fullscreen_comics) {
        var scaled = dvui.scale(@src(), .{ .scale = &state.app.ui_scale }, .{ .expand = .both });
        try @import("shell.zig").render();
        scaled.deinit();
    } else try @import("shell.zig").render();
    // Regression for "chrome always occupies the window while browsing":
    // reading down folds the top bar and rail away on desktop.
    if (current.reading_mode and frames == 7) {
        try std.testing.expect(@import("shell.zig").readingChromeHiddenForTest());
        try std.testing.expect(@import("shell.zig").readingPeekTopForTest());
        // Content takes the full width: no sidebar column left behind.
        try std.testing.expectEqual(@as(f32, 0), @import("shell.zig").sidebarBoundsForTest().sidebar.w);
    }
    if (frames == 7 and std.mem.eql(u8, current.name, "podcast-episode-back")) {
        try std.testing.expectEqual(router.Route.browse, state.app.router.current);
        try std.testing.expect(@import("podcasts_ui.zig").episodeScrollYForTest() >= saved_episode_y);
    }
    if (std.mem.eql(u8, current.name, "sidebar-library-search")) {
        if (frames == 3 or frames == 5) try std.testing.expectEqual(router.Route.library, state.app.router.current);
        if (frames >= 5) try std.testing.expect(state.app.sidebar_closed_groups & 2 != 0);
        if (frames == 7) {
            try std.testing.expectEqual(router.Route.search, state.app.router.current);
            try std.testing.expect(@import("shell.zig").queryFocusedForTest());
        }
    }
    if (current.route == .home and state.app.router.current == .home and frames >= 5) {
        try std.testing.expect(@import("home.zig").shelf_actions_visible_for_test);
        try std.testing.expectEqual(current.continue_fixture == .populated, @import("home.zig").continue_visible_for_test);
    }
    if (std.mem.eql(u8, current.name, "jackett-connection")) {
        const editor = @import("jackett_connection.zig");
        const ids = editor.field_label_ids_for_test;
        try std.testing.expect(ids[0] != ids[1]);
        for (ids) |id| try std.testing.expect(dvui.currentWindow().min_sizes.containsUsed(id) orelse false);
        if (frames >= 5) {
            const fields = editor.field_bounds_for_test;
            try std.testing.expect(fields[0].h > 40 and fields[1].h > 40);
            try std.testing.expect(fields[0].y + fields[0].h <= fields[1].y);
            const panel = editor.panel_bounds_for_test;
            try std.testing.expect(panel.w <= 900 * dvui.windowNaturalScale());
            for (fields) |rect| {
                try std.testing.expect(rect.x >= panel.x);
                try std.testing.expect(rect.x + rect.w <= panel.x + panel.w + 1);
            }
        }
    }
    if (current.wallpaper_performance and frames >= 4) {
        const stats = @import("../services/wallpapers.zig").nativeStatsForTest();
        try std.testing.expectEqual(@as(usize, 2000), stats.total);
        try std.testing.expect(stats.visible > 0 and stats.visible < 40);
        try std.testing.expect(stats.intersecting > 0);
        if (frames == 7) std.log.info("Wallpaper gallery: {d} loaded, {d} drawn; warmed render {d}ms", .{ stats.total, stats.visible, stats.render_ms });
    }
    if (current.route == .browse and current.tab == .YouTube and frames >= 4) {
        const elapsed = @import("../core/io_global.zig").monotonicMilliTimestamp() - render_start;
        std.log.info("YouTube warmed layout frame: {d}ms", .{elapsed});
    }
    if (current.novels_empty) try std.testing.expect(@import("../services/novels.zig").landingRequestedForTest());
    try std.testing.expectEqual(provider_mask, resolver.source_mask.load(.acquire));
    if (current.submit_query and frames >= 6) {
        const expected = search.scope_model.forTab(@tagName(current.tab));
        errdefer std.debug.print("Search submission fixture: {s}\n", .{current.name});
        try std.testing.expectEqual(if (current.tab == .Wallpapers) router.Route.browse else router.Route.search, state.app.router.current);
        try std.testing.expectEqual(expected, search.currentScope());
        if (current.tab != .Wallpapers) try std.testing.expectEqual(expected, resolver.requestScopeForTest());
        try std.testing.expect(@import("shell.zig").browseSourceActive(current.tab));
        try std.testing.expect(!@import("shell.zig").allContentActive());
    }
    if (current.ranking_fixture and frames >= 5) try std.testing.expectEqual(@as(i32, 3), search.firstRankedCatalogForTest());
    if (current.scope) |scope| {
        if (frames >= 5) {
            try std.testing.expectEqual(if (current.remove_scope) search.scope_model.Scope.all else scope, search.currentScope());
            if (current.remove_scope) try std.testing.expect(@import("shell.zig").allContentActive());
            if (current.remove_scope) try std.testing.expectEqualStrings("Offline layout fixtures", std.mem.sliceTo(&state.app.magnet_buf, 0));
            if (current.clear_query) try std.testing.expectEqual(@as(usize, 0), std.mem.sliceTo(&state.app.magnet_buf, 0).len);
            if (current.clear_query_click and frames >= 4) {
                try std.testing.expect(@import("shell.zig").queryFocusedForTest());
                try std.testing.expectEqualStrings(if (frames == 4) "" else "moon", std.mem.sliceTo(&state.app.magnet_buf, 0));
            }
            if (!current.remove_scope and !current.clear_query and !current.clear_query_click and !current.ranking_fixture) try std.testing.expectEqual(@as(usize, 1), search.visibleScopedRowsForTest());
        }
    }
    if (current.route == .browse and current.tab == .YouTube) {
        var thumbnails_after: usize = 0;
        for (state.app.yt.results.items) |item| {
            if (item.thumb_tex != null) thumbnails_after += 1;
        }
        try std.testing.expect(thumbnails_after >= thumbnails_before);
        try std.testing.expect(thumbnails_after - thumbnails_before <= 2);
        if (frames >= 4) try std.testing.expect(thumbnails_after > 0);
    }
    if (current.route == .plugins and current.plugin == .sources and frames >= 4) try @import("../services/plugins.zig").verifySourceLayoutForTest();
    frames += 1;
    if (current.navigate_anime and frames >= 5) {
        try std.testing.expectEqual(router.Route.browse, state.app.router.current);
        try std.testing.expectEqual(state.DrawerTab.Anime, state.app.browse_source);
        try std.testing.expect(dvui.focusedWidgetId() != null);
    }
    if (current.fullscreen_comics and frames >= 4) {
        const rect = @import("shell.zig").sidebarBoundsForTest().sidebar;
        // In fullscreen the hover drawer must remain on the left, with the
        // loaded comic grid fixed underneath it rather than moving the drawer.
        try std.testing.expectApproxEqAbs(dvui.windowRectPixels().x, rect.x, 1);
        try std.testing.expect(rect.y > dvui.windowRectPixels().y);
        const toggle = @import("shell.zig").sidebarToggleBoundsForTest();
        try std.testing.expect(toggle.w > 0 and toggle.h > 0);
        try std.testing.expect(toggle.y >= 0 and toggle.y + toggle.h <= rect.y + 1);
        try std.testing.expect(toggle.x + toggle.w <= dvui.windowRectPixels().w);
    }
    // Reading mode deliberately folds the rail away; layout checks skip it.
    if (frames >= 4 and current.route != .player and !current.reading_mode) {
        const bounds = @import("shell.zig").sidebarBoundsForTest();
        const primary = @import("shell.zig").sidebarPrimaryBoundsForTest();
        const home = primary[0];
        const search_row = primary[1];
        const library_row = primary[2];
        try std.testing.expect(home.h > 0 and search_row.h > 0 and library_row.h > 0);
        try std.testing.expectApproxEqAbs(home.y + home.h, search_row.y, 1);
        try std.testing.expectApproxEqAbs(search_row.y + search_row.h, library_row.y, 1);
        const viewport = dvui.windowRectPixels();
        try std.testing.expect(bounds.sidebar.w > 0 and bounds.content.w > 0);
        try std.testing.expect(bounds.sidebar.x >= viewport.x);
        // The Movies click also leaves the pointer over the collapsed rail
        // until the query-field click on the following frame.
        const overlaying = (current.hover_sidebar and frames <= 5) or (current.navigate_anime and frames >= 5 and current.sidebar == false) or (current.navigate_movies and frames == 4 and viewport.w / dvui.windowNaturalScale() < 900);
        if (!overlaying) try std.testing.expect(bounds.sidebar.x + bounds.sidebar.w <= bounds.content.x + 1);
        if (overlaying) {
            // Revealing labels must not shift or shrink the page underneath.
            const rail_end = bounds.sidebar.x + 48 * state.app.ui_scale * dvui.windowNaturalScale();
            try std.testing.expect(bounds.content.x >= rail_end);
            try std.testing.expect(bounds.content.x <= rail_end + 16 * state.app.ui_scale * dvui.windowNaturalScale());
        }
        try std.testing.expect(bounds.content.x + bounds.content.w <= viewport.x + viewport.w + 1);
        if (current.sidebar) |expanded| {
            // Clicking a rail item leaves the pointer over it, so hover expansion
            // remains active during the navigation fixture.
            const expected: f32 = if (expanded or (current.navigate_anime and frames >= 5) or (current.hover_sidebar and frames <= 5) or (current.toggle_sidebar and frames >= 5 and frames <= 6)) 208 else 48;
            // Shrinking a pinned sidebar needs one DVUI measurement frame;
            // check its settled width on the following frame as well.
            if ((!current.hover_sidebar or frames == 5 or frames == 8) and !(current.toggle_sidebar and frames == 7))
                try std.testing.expectApproxEqAbs(expected * state.app.ui_scale * dvui.windowNaturalScale(), bounds.sidebar.w, 1);
        }
    }
    if (current.route == .settings and frames >= 4) {
        try std.testing.expect(state.app.config_loaded.load(.acquire));
        const toggles = @import("components.zig").toggleBoundsForTest();
        if (current.settings == .General) try std.testing.expect(toggles.len > 0);
        for (toggles) |bounds| {
            try std.testing.expect(bounds.pill.w > 0 and bounds.pill.h > 0);
            try std.testing.expect(bounds.pill.x >= bounds.row.x and bounds.pill.x + bounds.pill.w <= bounds.row.x + bounds.row.w + 1);
        }
    }
    if (current.route == .browse and current.tab == .Anime and !current.anime_episodes and frames >= 4) {
        const toolbar = @import("../services/anime.zig").nativeToolbarRectForTest();
        const height = @import("browse_layout_pure.zig").toolbarHeight(dvui.themeGet().font_body.size);
        try std.testing.expect(toolbar.h > 0 and toolbar.h <= height * dvui.windowNaturalScale() + 1);
    }
    if (current.route == .browse and current.tab == .Novels and frames >= 4) {
        const viewport = dvui.windowRectPixels();
        for (@import("../services/novels.zig").nativeCardRectsForTest()) |card| {
            try std.testing.expect(card.w > 0 and card.h > 0);
            try std.testing.expect(card.x >= viewport.x and card.x + card.w <= viewport.x + viewport.w + 1);
        }
    }
    if (current.route == .watching and frames >= 4) {
        const rows = local_ui.layoutRowsForTest();
        try std.testing.expect(rows[0].y + rows[0].h <= rows[1].y + 1);
        try std.testing.expect(rows[1].y + rows[1].h <= rows[2].y + 1);
        const editor = local_ui.editorFieldsForTest();
        try std.testing.expect(editor[0].h > 0 and editor[1].h > 0);
        try std.testing.expect(@abs(editor[0].h - editor[1].h) <= 1);
    }
}
fn seedContinueFixture() void {
    const pure = @import("../services/library_pure.zig");
    const Row = struct { kind: []const u8, title: []const u8, next: []const u8 = "", resume_secs: f64, duration_secs: f64, pinned: bool = false };
    const rows = [_]Row{
        .{ .kind = "tv", .title = "A long cinema title — The Return of the Fixture", .next = "S2 E4", .resume_secs = 900, .duration_secs = 2700, .pinned = true },
        .{ .kind = "movie", .title = "Short Film", .resume_secs = 3600, .duration_secs = 6000 },
        .{ .kind = "podcast", .title = "Morning Briefing", .resume_secs = 300, .duration_secs = 1800 },
        .{ .kind = "comics", .title = "Graphic Novel Volume One", .next = "Page 12 of 40", .resume_secs = 12, .duration_secs = 40 },
    };
    var items: [rows.len]pure.LibraryItem = undefined;
    for (rows, &items, 0..) |row, *item, i| {
        item.* = .{};
        field(&item.kind, &item.kind_len, row.kind);
        field(&item.title, &item.title_len, row.title);
        field(&item.next_label, &item.next_label_len, row.next);
        var id: [8]u8 = undefined;
        field(&item.item_id, &item.item_id_len, std.fmt.bufPrint(&id, "fx{d}", .{i}) catch "fx");
        item.resume_secs = row.resume_secs;
        item.duration_secs = row.duration_secs;
        item.percent = pure.percentOf(row.resume_secs, row.duration_secs);
        item.home_pinned = row.pinned;
    }
    const store = @import("../services/library_store.zig");
    switch (current.continue_fixture) {
        .empty => store.seedContinueForTest(&.{}, 0),
        .hidden => store.seedContinueForTest(&.{}, 2),
        .filtered => {
            field(&items[0].title, &items[0].title_len, "Adults only");
            store.seedContinueForTest(items[0..1], 0);
        },
        .populated => store.seedContinueForTest(&items, 0),
    }
}

fn cleanup() void {
    if (std.mem.eql(u8, current.name, "podcast-episode-back")) {
        @import("../services/podcasts.zig").closeEpisodes();
        @import("../services/podcasts.zig").setLoadingFixtureForTest(false);
    }
    if (current.route == .home) @import("../services/library_store.zig").seedContinueForTest(&.{}, 0);
    state.app.fullscreen_player_idx = null;
    @import("../services/wallpapers.zig").deinit();
    @import("wallpaper_image.zig").deinit();
    @import("anime_images.zig").deinit();
    if (current.route == .history) @import("../player/watch_history.zig").count = 0;
    @import("../services/plugins.zig").setSourceFixtureForTest(false);
    state.app.comic.page_count = 0;
    state.app.comic.title_len = 0;
    @import("../services/rss.zig").setNativeFixtureForTest(false);
    @import("shell.zig").setSidebarFixtureForTest(null);
    if (current.navigate_anime) @import("../services/anime.zig").setLoadingFixtureForTest(false);
    search.shutdown();
    search.deinitGallery();
    if (fixture_rows) |rows| alloc.free(rows);
    fixture_rows = null;
    resolver.clearResults();
    local_ui.setFixtureForTest(null, null, null);
    @import("../services/tmdb.zig").freeImageBuffers();
    for (state.app.tmdb.results.items) |item| if (item.poster_tex) |art| dvui.textureDestroyLater(art);
    state.app.tmdb.results.deinit(alloc);
    state.app.tmdb.results = .empty;
    for (state.app.tmdb.watchlist.items) |item| if (item.poster_tex) |art| dvui.textureDestroyLater(art);
    state.app.tmdb.watchlist.deinit(alloc);
    state.app.tmdb.watchlist = .empty;
    for (state.app.yt.results.items) |item| {
        if (item.thumb_tex) |art| dvui.textureDestroyLater(art);
        if (item.thumb_pixels) |pixels| alloc.free(pixels);
    }
    state.app.yt.results.deinit(alloc);
    state.app.yt.results = .empty;
    for (state.app.anime.results[0..state.app.anime.result_count]) |*item| {
        if (item.poster_tex) |art| dvui.textureDestroyLater(art);
        item.poster_tex = null;
    }
    @import("../services/anime.zig").setNativeFixtureForTest(&.{});
    @import("../services/comics.zig").setNativeFixtureForTest(&.{});
    @import("../services/novels.zig").setNativeFixtureForTest(&.{});
    @import("../services/iptv.zig").setNativeFixtureForTest(&.{});
    @import("../services/radio.zig").setNativeFixtureForTest(&.{});
    @import("../services/drama.zig").setNativeFixtureForTest(&.{});
}
test "Native shell offline route pixel capture" {
    try resolver.verifyConnectedFeedForTest();
    try @import("browse_filters_native_test.zig").run();
    captured = 0;
    const workers = @import("../core/workers.zig");
    @import("../core/logs.zig").logs_allocator = alloc;
    defer @import("../core/logs.zig").deinit();
    workers.init();
    @import("../services/profiles.zig").initActive();
    // Render-time initial loads may be requested but are not admitted. This
    // harness performs no provider requests, background bootstrap or playback.
    workers.beginShutdownAndDrain(0);
    defer workers.finishShutdown();
    const cases = [_]Case{
        .{ .name = "fullscreen-comics-hover-scaled", .route = .browse, .tab = .Comics, .sidebar = false, .hover_sidebar = true, .fullscreen_comics = true, .ui_scale = 1.5 },
        .{ .name = "fullscreen-comics-toggle-scaled", .route = .browse, .tab = .Comics, .sidebar = false, .fullscreen_comics = true, .toggle_sidebar = true, .ui_scale = 1.5 },
        .{ .name = "fullscreen-comics-toggle", .route = .browse, .tab = .Comics, .sidebar = false, .fullscreen_comics = true, .toggle_sidebar = true },
        .{ .name = "fullscreen-comics-hover", .route = .browse, .tab = .Comics, .sidebar = false, .hover_sidebar = true, .fullscreen_comics = true },
        .{ .name = "anime-episodes", .route = .browse, .tab = .Anime, .anime_episodes = true },
        .{ .name = "ranking-lupin", .route = .search, .scope = .movies_tv, .ranking_fixture = true },
        .{ .name = "submit-movies-direct", .route = .browse, .tab = .TMDB, .submit_query = true },
        .{ .name = "submit-movies-sidebar", .route = .home, .tab = .TMDB, .submit_query = true, .navigate_movies = true },
        .{ .name = "submit-movies-navigation", .route = .browse, .tab = .TMDB, .submit_query = true, .nav_api = true },
        .{ .name = "submit-enter-youtube", .route = .browse, .tab = .YouTube, .submit_query = true },
        .{ .name = "submit-enter-wallpapers", .route = .browse, .tab = .Wallpapers, .submit_query = true },
        .{ .name = "submit-enter-music", .route = .browse, .tab = .Music, .submit_query = true },
        .{ .name = "scope-music", .route = .search, .scope = .music },
        .{ .name = "scope-remove", .route = .search, .scope = .music, .remove_scope = true },
        .{ .name = "scope-clear-click", .route = .search, .scope = .music, .clear_query_click = true },
        .{ .name = "scope-clear", .route = .search, .scope = .music, .clear_query = true },
        .{ .name = "wallpaper-large-grid", .route = .browse, .tab = .Wallpapers, .wallpaper_performance = true },
        .{ .name = "reading-hides-chrome", .route = .browse, .tab = .Wallpapers, .reading_mode = true },
        .{ .name = "home", .route = .home },
        .{ .name = "home-continue", .route = .home, .continue_fixture = .populated },
        .{ .name = "home-continue-hidden", .route = .home, .continue_fixture = .hidden },
        .{ .name = "home-continue-filtered", .route = .home, .continue_fixture = .filtered },
        .{ .name = "search", .route = .search },
        .{ .name = "sidebar-library-search", .route = .home, .sidebar = true },
        .{ .name = "podcast-episode-back", .route = .browse, .tab = .Podcasts },
        .{ .name = "library-connect", .route = .library, .clear_query = true },
        .{ .name = "watching", .route = .watching },
        .{ .name = "downloads", .route = .downloads },
        .{ .name = "queue", .route = .queue },
        .{ .name = "history", .route = .history },
        .{ .name = "assistant", .route = .assistant },
        .{ .name = "system", .route = .system },
        .{ .name = "player-empty", .route = .player },
        .{ .name = "connect", .route = .connect },
        .{ .name = "wallpaper-accounts", .route = .connect },
        .{ .name = "jackett-connection", .route = .connect },
        .{ .name = "jackett-setup", .route = .connect },
        .{ .name = "wallpaper-gallery", .route = .browse, .tab = .Wallpapers },
        .{ .name = "wallpaper-gallery-zoom", .route = .browse, .tab = .Wallpapers },
        .{ .name = "wallpaper-gallery-apply", .route = .browse, .tab = .Wallpapers },
        .{ .name = "wallpaper-gallery-motion", .route = .browse, .tab = .Wallpapers },
        .{ .name = "novels-empty", .route = .browse, .tab = .Novels, .novels_empty = true },
        .{ .name = "comic-reader", .route = .browse, .tab = .Comics, .comic_reader = true },
    };
    const browse = [_]state.DrawerTab{ .TMDB, .YouTube, .Iptv, .Anime, .Podcasts, .Radio, .Music, .Comics, .Web, .RSS, .Jellyfin, .Plex, .Audiobooks, .Opds, .Novels, .Vndb, .Drama, .Wallpapers };
    for ([_][2]u32{ .{ 1360, 1000 }, .{ 640, 800 } }) |size| {
        preset = .midnight;
        for (cases) |item| {
            current = item;
            try captureCase(size);
        }
        for ([_]bool{ true, false }) |expanded| {
            current = .{ .name = if (expanded) "sidebar-expanded" else "sidebar-rail", .route = .search, .sidebar = expanded };
            try captureCase(size);
            current = .{ .name = if (expanded) "sidebar-navigate-expanded" else "sidebar-navigate-rail", .route = .search, .sidebar = expanded, .navigate_anime = true };
            try captureCase(size);
        }
        current = .{ .name = "sidebar-hover", .route = .search, .sidebar = false, .hover_sidebar = true };
        try captureCase(size);
        for (browse) |tab| {
            var name: [64]u8 = undefined;
            current = .{ .name = try std.fmt.bufPrint(&name, "browse-{s}", .{@tagName(tab)}), .route = .browse, .tab = tab };
            try captureCase(size);
        }
        inline for (comptime @import("opal-reflect").fields(state.SettingsTab)) |entry| {
            var name: [64]u8 = undefined;
            current = .{ .name = try std.fmt.bufPrint(&name, "settings-{s}", .{entry.name}), .route = .settings, .settings = @fromBackingInt(@intCast(entry.value)) };
            try captureCase(size);
        }
        for (router.PLUGIN_TABS) |tab| {
            var name: [64]u8 = undefined;
            current = .{ .name = try std.fmt.bufPrint(&name, "plugins-{s}", .{@tagName(tab)}), .route = .plugins, .plugin = tab };
            try captureCase(size);
        }
        for ([_]theme.ThemePreset{ .ember, .nord }) |alternate| {
            preset = alternate;
            for ([_]Case{ cases[0], cases[1], .{ .name = "browse-TMDB", .route = .browse }, .{ .name = "settings-General", .route = .settings } }) |item| {
                var name: [96]u8 = undefined;
                current = item;
                current.name = try std.fmt.bufPrint(&name, "{s}-{s}", .{ item.name, @tagName(alternate) });
                try captureCase(size);
            }
        }
    }
    try std.testing.expect(captured > 0);
}

test "Native podcast country picker opens without duplicate widgets" {
    const Fixture = struct {
        var frame: usize = 0;

        fn drawPicker() !void {
            frame += 1;
            const window = dvui.currentWindow();
            if (frame == 3) {
                const scale = dvui.windowNaturalScale();
                const point: dvui.Point.Physical = .{ .x = 20 * scale, .y = 15 * scale };
                _ = try window.addEventMouseMotion(.{ .pt = point });
                _ = try window.addEventMouseButton(.left, .press);
                _ = try window.addEventMouseButton(.left, .release);
            }
            _ = @import("country_filter.zig").render(@src(), 0);
            if (frame == 3) try std.testing.expect(window.subwindows.stack.items.len > 1);
        }
    };
    Fixture.frame = 0;
    try capture.capture(640, 480, "podcast-country-picker", null, Fixture.drawPicker, null);
}
