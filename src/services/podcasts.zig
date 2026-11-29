//! Podcasts tab — keyless discovery via the iTunes Search API, streamed as
//! audio through mpv. Structurally a sibling of anime.zig: search → show →
//! episode list → play. All parsing lives in podcasts_pure.zig (tested); this
//! module owns async commands and race-free snapshot publication. The desktop
//! presentation lives in ui/podcasts_ui.zig.
//!
//! Flow:
//!   loadPopularOnce() → reliable fetch of Apple's top-shows chart → pure.parseTopChartIds
//!                       → reliable fetch itunes.apple.com/lookup?id=… (same result objects
//!                         as /search) → pure.parseItunes → results[]
//!                       Fires once per session so the page opens populated.
//!   searchPodcasts(q) → reliable fetch itunes.apple.com/search?media=podcast&term=…
//!                       → pure.parseItunes → state.app.podcasts.results[]
//!   loadEpisodes(idx) → reliable fetch of the show's feedUrl (RSS)
//!                       → pure.parseRssEpisodes → state.app.podcasts.episodes[]
//!   playEpisode(idx)  → playRecording → browser.playDirect → mpv

const std = @import("std");
const state = @import("../core/state.zig");
const logs = @import("../core/logs.zig");
const pure = @import("podcasts_pure.zig");
const reliable_fetch = @import("reliable_fetch.zig");
const io = @import("../core/io_global.zig");
const workers = @import("../core/workers.zig");
const LatestRequest = @import("../core/latest_request.zig").Gate;
const route_resilience = @import("../core/route_resilience_pure.zig");

var loading_fixture_for_test = false;
pub fn setLoadingFixtureForTest(enabled: bool) void {
    if (!@import("builtin").is_test) @compileError("Native loading fixture is test-only");
    loading_fixture_for_test = enabled;
    state.app.podcasts.result_count = 0;
    state.app.podcasts.fetch_error = false;
    state.app.podcasts.selected_idx = null;
    state.app.podcasts.episode_count = 0;
    state.app.podcasts.is_loading.store(enabled, .release);
}

pub fn setEpisodeFeedForTest(xml: []const u8) bool {
    if (!@import("builtin").is_test) @compileError("Offline episode fixture only");
    setLoadingFixtureForTest(true);
    state.app.podcasts.selected_idx = 0;
    copyField(&state.app.podcasts.selected_name, &state.app.podcasts.selected_name_len, "Archive");
    episode_selection +%= 1;
    return publishEpisodes(episode_request.current(), xml);
}

const alloc = @import("../core/alloc.zig").allocator;

const agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:121.0) Gecko/20100101 Firefox/121.0";

/// Opt-in fixture diagnostics for a provider that replied but did not paint.
/// Keep URLs (which can contain private feed tokens) out of diagnostic output.
fn trace(comptime format: []const u8, args: anytype) void {
    if (io.getenv("OPAL_PODCAST_TRACE")) |value| {
        if (std.mem.eql(u8, value, "1")) std.debug.print("[podcast-trace] " ++ format ++ "\n", args);
    }
}

// ── Thread-safety ──
// Detached workers publish into state.app.podcasts.* under `parse_mutex`, and a
// monotonic `search_request` drops stale results so fast re-searches never show
// out-of-order data (mirrors anime.zig). The two `*_loading` flags are atomic
// (read by UI + remote threads, written by workers).
var parse_mutex: @import("../core/sync.zig").Mutex = .{};
var search_request: LatestRequest = .{};
var publication_gen: u64 = 0;
var episode_body: ?[]u8 = null;
var episode_offset: usize = 0;
var episode_selection: u64 = 0;
var episode_total: usize = 0;
var selected_feed: [300]u8 = undefined;
var selected_feed_len: usize = 0;
var selected_artwork: [300]u8 = undefined;
var selected_artwork_len: usize = 0;
var episode_request: @import("../core/latest_request.zig").Gate = .{};
var episode_failed: std.atomic.Value(bool) = .init(false);
var episode_retry_count: std.atomic.Value(u8) = .init(0);
var episode_retry_at_ms: std.atomic.Value(i64) = .init(0);

/// Immutable reader view shared by desktop and remote presentations. Provider
/// records contain only fixed buffers, so copying under the feature lock severs
/// every pointer/slice relationship with worker-owned publication arrays.
pub const Snapshot = struct {
    generation: u64,
    results: [50]pure.Podcast,
    result_count: usize,
    episodes: [200]pure.Episode,
    episode_count: usize,
    episode_offset: usize,
    episode_selection: u64,
    episode_total: usize,
    selected_idx: ?usize,
    selected_name: [160]u8,
    selected_name_len: usize,
    selected_artwork: [300]u8,
    selected_artwork_len: usize,
    fetch_error: bool,
    showing_popular: bool,
    loading: bool,
    episodes_loading: bool,
    episodes_failed: bool,
};

// Desktop view storage stays off the UI stack. Workers only write the publication
// arrays, and the owner thread refreshes these rows when their generation changes.
var desktop_view: Snapshot = undefined;
var desktop_generation: ?u64 = null;
pub fn snapshot() *const Snapshot {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    copySnapshotLocked(&desktop_view, desktop_generation != publication_gen);
    desktop_generation = publication_gen;
    return &desktop_view;
}

pub fn copySnapshot(out: *Snapshot) void {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    copySnapshotLocked(out, true);
}

fn copySnapshotLocked(out: *Snapshot, copy_rows: bool) void {
    out.generation = publication_gen;
    out.result_count = @min(state.app.podcasts.result_count, state.app.podcasts.results.len);
    out.episode_count = @min(state.app.podcasts.episode_count, state.app.podcasts.episodes.len);
    if (copy_rows) {
        @memcpy(out.results[0..out.result_count], state.app.podcasts.results[0..out.result_count]);
        @memcpy(out.episodes[0..out.episode_count], state.app.podcasts.episodes[0..out.episode_count]);
    }
    out.episode_offset = episode_offset;
    out.episode_selection = episode_selection;
    out.episode_total = episode_total;
    out.selected_idx = state.app.podcasts.selected_idx;
    out.selected_name = state.app.podcasts.selected_name;
    out.selected_name_len = @min(state.app.podcasts.selected_name_len, state.app.podcasts.selected_name.len);
    out.selected_artwork = selected_artwork;
    out.selected_artwork_len = selected_artwork_len;
    out.fetch_error = state.app.podcasts.fetch_error;
    out.showing_popular = state.app.podcasts.showing_popular;
    out.loading = state.app.podcasts.is_loading.load(.acquire);
    out.episodes_loading = state.app.podcasts.episodes_loading.load(.acquire);
    out.episodes_failed = episode_failed.load(.acquire);
}

pub fn copyArtwork(idx: usize, out: []u8) usize {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    if (idx >= state.app.podcasts.result_count) return 0;
    const row = state.app.podcasts.results[idx];
    const n = @min(row.artwork_len, out.len);
    @memcpy(out[0..n], row.artwork[0..n]);
    return n;
}

pub fn closeEpisodes() void {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    episode_request.cancel(&state.app.podcasts.episodes_loading);
    episode_failed.store(false, .release);
    episode_retry_count.store(0, .release);
    episode_retry_at_ms.store(0, .release);
    if (episode_body) |body| alloc.free(body);
    episode_body = null;
    episode_offset = 0;
    episode_total = 0;
    state.app.podcasts.selected_idx = null;
    state.app.podcasts.episode_count = 0;
    publication_gen +%= 1;
}

const countries = @import("countries_pure.zig");
pub var country_index: std.atomic.Value(usize) = .init(0);

const SearchJob = struct {
    country: usize = 0,
    generation: u32,
    query: [256]u8,
    query_len: usize,
};

// ══════════════════════════════════════════════════════════
// Encrypted on-disk content cache — Popular-chart stale-while-revalidate.
//
// Mirrors tmdb_api.zig's browse-grid wiring: the fresh popular chart is
// serialized (through the tested content_cache_pure Writer/Reader) and stored to
// disk so the next cold start paints the Popular grid INSTANTLY instead of a
// blank box + spinner. results[] is a FIXED [50]Podcast array and the cover
// pixel/texture state lives in the parallel fixed pod_posters[] (never
// reallocated), so — unlike the TMDB ArrayList — there are no *Item pointers to
// dangle: seeding just fills rows under parse_mutex. Gated on
// content_cache_enabled; TTL reuses the shared browse SWR window.
// ══════════════════════════════════════════════════════════
const content_cache = @import("../core/content_cache.zig");
const ccp = @import("../core/content_cache_pure.zig");
const PODCASTS_CACHE_TTL_S: i64 = @import("browse_cache.zig").TTL_S;
const PODCASTS_CACHE_KEY = "podcasts:popular";
const PODCASTS_BLOB_CAP: usize = 64 * 1024;

fn serializePodcast(w: *ccp.Writer, p: pure.Podcast) void {
    w.blob(p.name[0..@min(p.name_len, p.name.len)]);
    w.blob(p.feed_url[0..@min(p.feed_url_len, p.feed_url.len)]);
    w.blob(p.artwork[0..@min(p.artwork_len, p.artwork.len)]);
    w.blob(p.artist[0..@min(p.artist_len, p.artist.len)]);
}

fn copyField(dst: []u8, len: *usize, src: []const u8) void {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
    len.* = n;
}

/// Reads one show from `r`; null when the blob is truncated.
fn deserializePodcast(r: *ccp.Reader) ?pure.Podcast {
    var p = pure.Podcast{};
    copyField(&p.name, &p.name_len, r.blob() orelse return null);
    copyField(&p.feed_url, &p.feed_url_len, r.blob() orelse return null);
    copyField(&p.artwork, &p.artwork_len, r.blob() orelse return null);
    copyField(&p.artist, &p.artist_len, r.blob() orelse return null);
    return p;
}

/// SWR write — persist the fresh Popular chart. Called from popularWorker while
/// Serializes a short owned snapshot under parse_mutex; writes disk after unlock.
fn putPopularCache(generation: u32) void {
    if (country_index.load(.acquire) != 0) return;
    if (!state.app.content_cache_enabled) return;
    const buffer = alloc.alloc(u8, PODCASTS_BLOB_CAP) catch return;
    defer alloc.free(buffer);
    var writer = ccp.Writer.init(buffer);
    {
        parse_mutex.lock();
        defer parse_mutex.unlock();
        if (!search_request.isCurrent(generation) or !state.app.podcasts.showing_popular or state.app.podcasts.result_count == 0) return;
        const count: u16 = @intCast(@min(state.app.podcasts.result_count, state.app.podcasts.results.len));
        writer.u16v(count);
        for (state.app.podcasts.results[0..count]) |row| serializePodcast(&writer, row);
    }
    const blob = writer.done() orelse return;
    content_cache.put(PODCASTS_CACHE_KEY, blob, PODCASTS_CACHE_TTL_S);
}

/// SWR read — seed the Popular grid from disk so it paints instantly on cold
/// start. Popular worker only (from popularWorker), and ONLY when results[] is
/// empty. results[] is a fixed array, so no capacity reservation is needed.
fn seedPopularFromCache(generation: u32) void {
    if (country_index.load(.acquire) != 0) return;
    if (!state.app.content_cache_enabled) return;
    const buf = alloc.alloc(u8, PODCASTS_BLOB_CAP) catch return;
    defer alloc.free(buf);
    const hit = content_cache.get(PODCASTS_CACHE_KEY, buf) orelse return;
    var r = ccp.Reader.init(hit.bytes);
    const n = r.u16v() orelse return;
    parse_mutex.lock();
    defer parse_mutex.unlock();
    if (!search_request.isCurrent(generation) or state.app.podcasts.result_count != 0) return; // a fetch beat us under the lock
    var i: usize = 0;
    while (i < n and i < state.app.podcasts.results.len) : (i += 1) {
        state.app.podcasts.results[i] = deserializePodcast(&r) orelse break;
    }
    state.app.podcasts.result_count = i;
    if (i > 0) state.app.podcasts.showing_popular = true;
    publication_gen +%= 1;
    if (i > 0) state.wakeUi();
}

// ══════════════════════════════════════════════════════════
// Popular — Apple top-shows chart → iTunes lookup
//
// So the page opens with content instead of an empty search box. Both hops are
// keyless and go through the SAME curl helper + the SAME pure.parseItunes the
// search path uses (the /lookup endpoint answers with search's result objects),
// so a popular card is byte-for-byte a search card and its click handler is the
// existing loadEpisodes(). One fetch per session, latched by `popular_fetched`.
// ══════════════════════════════════════════════════════════

const POPULAR_LIMIT: usize = 30; // ≤ results[] capacity (50)

/// One-shot latch. renderContent() calls this every frame, so every call after
/// the first is a single atomic load. Atomic (not a plain bool) because
/// searchPodcasts — which also arms it, to keep the chart from landing on top of
/// a user's results — is reachable from the remote-API thread.
var popular_fetched: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var feeds_changed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn invalidateSourceFeeds() void {
    feeds_changed.store(true, .release);
}

pub fn loadPopularOnce() void {
    if (@import("builtin").is_test and loading_fixture_for_test) return;
    const refresh = feeds_changed.load(.acquire) and state.app.podcasts.showing_popular;
    if (!refresh and popular_fetched.load(.acquire)) return;
    // Same first-start gate as the trending/tv-calendar fetches: don't latch
    // until config has published (the poster daemon's disk cache needs the db
    // open, and a cold launch would otherwise burn the one shot on a no-op).
    if (!state.app.config_loaded.load(.acquire)) return;
    // A search already landed (remote API, or a restored session) — leave it be.
    if (!refresh and state.app.podcasts.result_count > 0) {
        popular_fetched.store(true, .release);
        return;
    }
    if (state.app.podcasts.is_loading.load(.acquire)) return;
    feeds_changed.store(false, .release);

    // The worker seeds cached rows before its independent provider requests.

    parse_mutex.lock();
    if (state.app.podcasts.is_loading.load(.acquire) or (!refresh and popular_fetched.load(.acquire))) {
        parse_mutex.unlock();
        return;
    }
    popular_fetched.store(true, .release);
    state.app.podcasts.showing_popular = true;
    state.app.podcasts.fetch_error = false;
    // Take a generation like a search does, so a user search fired while the
    // chart is in flight supersedes it instead of racing it into results[].
    const my_gen = search_request.begin(&state.app.podcasts.is_loading);
    parse_mutex.unlock();

    workers.spawn(popularWorker, .{SearchJob{ .generation = my_gen, .query = undefined, .query_len = 0, .country = country_index.load(.acquire) }}) catch {
        search_request.finish(my_gen, &state.app.podcasts.is_loading);
    };
}

fn publishShows(generation: u32, rows: []const pure.Podcast, failed: bool) void {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    if (!search_request.isCurrent(generation)) return;
    if (rows.len > 0 or !failed) {
        const n = @min(rows.len, state.app.podcasts.results.len);
        @memcpy(state.app.podcasts.results[0..n], rows[0..n]);
        state.app.podcasts.result_count = n;
        publication_gen +%= 1;
    }
    state.app.podcasts.fetch_error = failed;
    state.wakeUi();
}

fn popularWorker(job: SearchJob) void {
    if (job.country == 0) seedPopularFromCache(job.generation);
    startDirectoryGroup(job);
}

const DirectoryGroup = struct {
    job: SearchJob,
    next_feed: std.atomic.Value(usize) = .init(0),
    feeds: [256]@import("../core/source_config.zig").FieldSnapshot = undefined,
    feed_count: usize = 0,
    rows: [50]pure.Podcast = undefined,
    count: usize = 0,
    progress: pure.ProgressivePublication = .{},
};

fn startDirectoryGroup(job: SearchJob) void {
    const group = alloc.create(DirectoryGroup) catch {
        search_request.finish(job.generation, &state.app.podcasts.is_loading);
        return;
    };
    group.* = .{ .job = job };
    group.feed_count = @import("../core/source_config.zig").copyFields("feed", &group.feeds);
    defer finishDirectoryPart(group);
    const jobs: [6]usize = .{ 0, 1, 2, 2, 2, 2 };
    const count = 2 + @min(group.feed_count, 4);
    @import("browse_fanout.zig").run(usize, jobs[0..count], group, performDirectoryPart, .{
        .limit = 4,
        .cancel_epoch = .{ .epoch32 = .{ .value = &search_request.generation, .expected = job.generation } },
    });
}

fn finishDirectoryPart(group: *DirectoryGroup) void {
    var cache = false;
    parse_mutex.lock();
    if (search_request.isCurrent(group.job.generation)) {
        if (group.progress.clearOnFinish()) {
            state.app.podcasts.result_count = 0;
            publication_gen +%= 1;
        }
        state.app.podcasts.fetch_error = !group.progress.succeeded;
        search_request.finish(group.job.generation, &state.app.podcasts.is_loading);
        cache = state.app.podcasts.showing_popular and group.count > 0;
    }
    parse_mutex.unlock();
    if (cache) putPopularCache(group.job.generation);
    alloc.destroy(group);
    state.wakeUi();
}

fn publishDirectoryPart(group: *DirectoryGroup, rows: []const pure.Podcast, succeeded: bool) void {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    if (!search_request.isCurrent(group.job.generation)) {
        trace("discard stale publication generation={d} rows={d}", .{ group.job.generation, rows.len });
        return;
    }
    _ = group.progress.accept(rows.len, succeeded);
    trace("accept publication generation={d} rows={d} success={} prior={d}", .{ group.job.generation, rows.len, succeeded, group.count });
    if (rows.len == 0) return;
    group.count = pure.appendUnique(&group.rows, group.count, rows);
    @memcpy(state.app.podcasts.results[0..group.count], group.rows[0..group.count]);
    state.app.podcasts.result_count = group.count;
    state.app.podcasts.fetch_error = false;
    publication_gen +%= 1;
    state.wakeUi();
}

fn performDirectoryPart(group: *DirectoryGroup, job: usize) void {
    if (job < 2) directoryPartWorker(group, job) else feedLaneWorker(group);
}

fn directoryPartWorker(group: *DirectoryGroup, directory: usize) void {
    if (!search_request.isCurrent(group.job.generation)) return;
    const rows = alloc.alloc(pure.Podcast, 50) catch return;
    defer alloc.free(rows);
    const query = group.job.query[0..group.job.query_len];
    if (directory == 0 and group.job.country != 0) return;
    const region = countries.at(group.job.country).code;
    const market = if (region.len == 0) "US" else region;
    if (directory == 1 and query.len == 0) {
        const count = fetchApplePopular(rows, group.job.generation, market);
        publishDirectoryPart(group, rows[0..count], count > 0);
        return;
    }
    var enc: [768]u8 = undefined;
    const encoded = percentEncode(query, &enc);
    var url_buf: [1024]u8 = undefined;
    const url = if (directory == 0)
        (if (query.len == 0) "https://gpodder.net/toplist/30.json" else std.fmt.bufPrint(&url_buf, "https://gpodder.net/search.json?q={s}", .{encoded}) catch return)
    else
        std.fmt.bufPrint(&url_buf, "https://itunes.apple.com/search?media=podcast&limit=40&term={s}&country={s}", .{ encoded, market }) catch return;
    const body = fetchSearchBody(url, 512 * 1024, group.job.generation) orelse return;
    defer alloc.free(body);
    if (directory == 0) {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return;
        defer parsed.deinit();
        const count = pure.parseGpodderValue(parsed.value, rows) orelse return;
        publishDirectoryPart(group, rows[0..count], true);
    } else if (parseItunesBody(body, rows)) |count| publishDirectoryPart(group, rows[0..count], true);
}

fn feedLaneWorker(group: *DirectoryGroup) void {
    while (search_request.isCurrent(group.job.generation)) {
        const index = group.next_feed.fetchAdd(1, .acq_rel);
        if (index >= group.feed_count) return;
        const feed = group.feeds[index];
        if (group.job.country != 0) {
            var country_buf: [8]u8 = undefined;
            const country = @import("../core/source_config.zig").copyValue(feed.id[0..feed.id_len], "country", &country_buf) orelse continue;
            if (!std.ascii.eqlIgnoreCase(country, countries.at(group.job.country).code)) continue;
        }
        const url = feed.value[0..feed.value_len];
        if (!pure.isFeedUrl(url)) continue;
        trace("feed {d} fetch start generation={d}", .{ index, group.job.generation });
        const body = fetchPodcastFeed(url, group.job.generation, &search_request) orelse {
            trace("feed {d} fetch failed generation={d}", .{ index, group.job.generation });
            continue;
        };
        defer alloc.free(body);
        trace("feed {d} fetch complete bytes={d}", .{ index, body.len });
        const show = pure.parseFeedShow(body, url) orelse {
            trace("feed {d} parse failed", .{index});
            continue;
        };
        if (!pure.titleMatches(show.name[0..show.name_len], group.job.query[0..group.job.query_len])) {
            trace("feed {d} title excluded", .{index});
            publishDirectoryPart(group, &.{}, true);
            continue;
        }
        trace("feed {d} parsed and publishing", .{index});
        publishDirectoryPart(group, &.{show}, true);
    }
}

fn fetchApplePopular(rows: []pure.Podcast, generation: u32, country: []const u8) usize {
    var chart_url_buf: [128]u8 = undefined;
    const chart = fetchSearchBody(pure.buildCountryChartUrl(POPULAR_LIMIT, country, &chart_url_buf), 128 * 1024, generation) orelse return 0;
    defer alloc.free(chart);
    var ids_buf: [512]u8 = undefined;
    const ids = pure.parseTopChartIds(chart, &ids_buf);
    if (ids.len == 0) return 0;
    var lookup_url_buf: [640]u8 = undefined;
    const body = fetchSearchBody(pure.buildLookupUrl(ids, &lookup_url_buf), 512 * 1024, generation) orelse return 0;
    defer alloc.free(body);
    return parseItunesBody(body, rows) orelse 0;
}

// ══════════════════════════════════════════════════════════
// Search — iTunes Search API
// ══════════════════════════════════════════════════════════

pub fn searchPodcasts(query: []const u8) void {
    if (@import("builtin").is_test and loading_fixture_for_test) return;

    closeEpisodes();
    parse_mutex.lock();
    state.app.podcasts.fetch_error = false;
    state.app.podcasts.showing_popular = query.len == 0;
    // A search satisfies the "page opens with content" job — never let the
    // one-shot chart fetch land on top of the user's results afterwards.
    popular_fetched.store(true, .release);

    const my_gen = search_request.begin(&state.app.podcasts.is_loading);
    parse_mutex.unlock();
    var job: SearchJob = .{ .generation = my_gen, .query = undefined, .query_len = @min(query.len, 256), .country = country_index.load(.acquire) };
    @memcpy(job.query[0..job.query_len], query[0..job.query_len]);

    workers.spawn(searchWorker, .{job}) catch {
        search_request.finish(my_gen, &state.app.podcasts.is_loading);
    };
}

// Both directory searches are bounded snapshots with no offset cursor.
fn searchWorker(job: SearchJob) void {
    const query = job.query[0..job.query_len];
    if (pure.isFeedUrl(query)) {
        defer search_request.finish(job.generation, &state.app.podcasts.is_loading);
        const body = fetchPodcastFeed(query, job.generation, &search_request) orelse {
            publishShows(job.generation, &.{}, true);
            return;
        };
        defer alloc.free(body);
        const show = pure.parseFeedShow(body, query) orelse {
            publishShows(job.generation, &.{}, true);
            return;
        };
        publishShows(job.generation, &.{show}, false);
        return;
    }
    startDirectoryGroup(job);
}

// ══════════════════════════════════════════════════════════
// Episodes — a show's RSS feed
// ══════════════════════════════════════════════════════════

fn parseItunesBody(body: []const u8, out: []pure.Podcast) ?usize {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return null;
    defer parsed.deinit();
    return pure.parseItunesValue(parsed.value, out);
}

const PODCAST_EPISODE_CACHE_TTL_S: i64 = 6 * 60 * 60;
const PODCAST_FEED_CAP: usize = 8 * 1024 * 1024;

const EpisodeJob = struct {
    generation: u32,
    feed: [300]u8 = undefined,
    feed_len: usize = 0,
};

fn rssBodyValid(body: []const u8) bool {
    return route_resilience.isXmlFeed(body);
}

fn episodeCacheKey(out: []u8, feed: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(out, "podcasts:episodes:v1:{s}", .{feed}) catch null;
}

fn clearEpisodeFailure() void {
    episode_failed.store(false, .release);
    episode_retry_count.store(0, .release);
    episode_retry_at_ms.store(0, .release);
}

fn clearEpisodeFailureFor(generation: u32) void {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    if (episode_request.current() == generation) clearEpisodeFailure();
}

fn markEpisodeFailure(generation: u32) void {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    if (episode_request.current() != generation) return;
    const old = episode_retry_count.load(.acquire);
    const attempt = route_resilience.nextAttempt(old);
    episode_retry_count.store(attempt, .release);
    episode_retry_at_ms.store(io.milliTimestamp() + route_resilience.retryDelayMs(attempt), .release);
    episode_failed.store(true, .release);
    state.wakeUi();
}

pub fn loadEpisodes(idx: usize) void {
    if (@import("builtin").is_test and loading_fixture_for_test) return;
    _ = startEpisodes(idx, true);
}

pub fn startEpisodes(idx: usize, reset_retry: bool) bool {
    parse_mutex.lock();
    if ((reset_retry and idx >= state.app.podcasts.result_count) or (!reset_retry and state.app.podcasts.selected_idx != idx)) {
        parse_mutex.unlock();
        return false;
    }
    state.app.podcasts.selected_idx = idx;
    if (reset_retry) {
        episode_selection +%= 1;
        if (episode_body) |body| alloc.free(body);
        episode_body = null;
        episode_offset = 0;
        episode_total = 0;
        state.app.podcasts.episode_count = 0;
        state.app.podcasts.fetch_error = false;
        clearEpisodeFailure();
    }

    // Copy the selected show's name (episode-view header) + feed url for the
    // worker so it never reads results[] as it may be reordered by a new search.
    var job = EpisodeJob{ .generation = episode_request.begin(&state.app.podcasts.episodes_loading) };
    if (reset_retry) {
        const p = &state.app.podcasts.results[idx];
        const nlen = @min(p.name_len, state.app.podcasts.selected_name.len);
        @memcpy(state.app.podcasts.selected_name[0..nlen], p.name[0..nlen]);
        state.app.podcasts.selected_name_len = nlen;
        selected_artwork_len = @min(p.artwork_len, selected_artwork.len);
        @memcpy(selected_artwork[0..selected_artwork_len], p.artwork[0..selected_artwork_len]);
        selected_feed_len = @min(p.feed_url_len, selected_feed.len);
        @memcpy(selected_feed[0..selected_feed_len], p.feed_url[0..selected_feed_len]);
    }
    job.feed_len = selected_feed_len;
    @memcpy(job.feed[0..job.feed_len], selected_feed[0..job.feed_len]);
    publication_gen +%= 1;
    parse_mutex.unlock();

    workers.spawn(episodeWorker, .{job}) catch {
        episode_request.finish(job.generation, &state.app.podcasts.episodes_loading);
        markEpisodeFailure(job.generation);
    };
    return true;
}

pub fn retryEpisodesIfDue() bool {
    if (!episode_failed.load(.acquire)) return false;
    if (state.app.podcasts.episodes_loading.load(.acquire)) return true;
    if (io.milliTimestamp() < episode_retry_at_ms.load(.acquire)) return true;
    parse_mutex.lock();
    const selected = state.app.podcasts.selected_idx;
    parse_mutex.unlock();
    if (selected) |idx| _ = startEpisodes(idx, false);
    return true;
}

fn episodeWorker(job: EpisodeJob) void {
    defer {
        parse_mutex.lock();
        episode_request.finish(job.generation, &state.app.podcasts.episodes_loading);
        parse_mutex.unlock();
        state.wakeUi();
    }
    const url = job.feed[0..job.feed_len];
    if (url.len == 0) {
        markEpisodeFailure(job.generation);
        return;
    }

    const cache_buf = alloc.alloc(u8, PODCAST_FEED_CAP) catch {
        markEpisodeFailure(job.generation);
        return;
    };
    defer alloc.free(cache_buf);
    var key_buf: [340]u8 = undefined;
    const cache_key = episodeCacheKey(&key_buf, url);
    if (cache_key) |key| {
        if (content_cache.get(key, cache_buf)) |hit| {
            if (publishEpisodes(job.generation, hit.bytes)) {
                clearEpisodeFailureFor(job.generation);
                if (hit.staleness == .fresh) return;
            }
        }
    }

    var attempt: u8 = 0;
    while (attempt < 3) : (attempt += 1) {
        const body = fetchPodcastFeed(url, job.generation, &episode_request) orelse {
            if (attempt < 2) io.sleep((250 + @as(u64, attempt) * 500) * std.time.ns_per_ms);
            continue;
        };
        defer alloc.free(body);
        if (publishEpisodes(job.generation, body)) {
            if (cache_key) |key| content_cache.put(key, body, PODCAST_EPISODE_CACHE_TTL_S);
            clearEpisodeFailureFor(job.generation);
            return;
        }
        if (attempt < 2) io.sleep((250 + @as(u64, attempt) * 500) * std.time.ns_per_ms);
    }
    markEpisodeFailure(job.generation);
}

fn publishEpisodes(generation: u32, body: []const u8) bool {
    if (episode_request.current() != generation or !rssBodyValid(body)) return false;
    const owned_body = alloc.dupe(u8, body) catch return false;
    parse_mutex.lock();
    defer parse_mutex.unlock();
    if (episode_request.current() != generation or state.app.podcasts.selected_idx == null) {
        alloc.free(owned_body);
        return false;
    }
    const parsed = &state.app.podcasts.episodes;
    var page = pure.parseRssEpisodePage(body, parsed, episode_offset);
    if (page.count == 0 and page.total > 0) {
        episode_offset = ((page.total - 1) / parsed.len) * parsed.len;
        page = pure.parseRssEpisodePage(body, parsed, episode_offset);
    }
    if (episode_body) |old| alloc.free(old);
    episode_body = owned_body;
    episode_total = page.total;
    state.app.podcasts.episode_count = page.count;
    publication_gen +%= 1;
    logs.pushLog("info", "podcasts", "Episodes loaded (RSS)", false);
    state.wakeUi();
    return true;
}

/// Navigate the retained feed without network requests. A stale rendered page
/// cannot navigate a newer selection. Total counts only playable published RSS items.
pub fn changeEpisodePage(generation: u64, forward: bool) void {
    parse_mutex.lock();
    defer parse_mutex.unlock();
    if (generation != publication_gen) return;
    const body = episode_body orelse return;
    const size = state.app.podcasts.episodes.len;
    if (forward) {
        if (episode_offset + state.app.podcasts.episode_count >= episode_total) return;
        episode_offset += size;
    } else {
        episode_offset -|= size;
    }
    const page = pure.parseRssEpisodePage(body, &state.app.podcasts.episodes, episode_offset);
    state.app.podcasts.episode_count = page.count;
    episode_total = page.total;
    publication_gen +%= 1;
    state.wakeUi();
}

// ══════════════════════════════════════════════════════════
// Play — stream the audio enclosure URL through mpv
// ══════════════════════════════════════════════════════════

/// Play the selected recording through the shared direct media player.
pub fn playEpisode(idx: usize) void {
    _ = playEpisodeAtGeneration(idx, null);
}

/// Validate the row identity and copy it in one critical section. The player
/// receives owned metadata, never an index into a page that may have changed.
pub fn playEpisodeAtGeneration(idx: usize, generation: ?u64) bool {
    parse_mutex.lock();
    if ((generation != null and generation.? != publication_gen) or idx >= state.app.podcasts.episode_count or idx >= state.app.podcasts.episodes.len) {
        parse_mutex.unlock();
        return false;
    }
    const episode = state.app.podcasts.episodes[idx];
    const feed = selected_feed;
    const feed_len = selected_feed_len;
    const artwork = selected_artwork;
    const art_len = selected_artwork_len;
    const show = state.app.podcasts.selected_name;
    const show_len = state.app.podcasts.selected_name_len;
    parse_mutex.unlock();
    if (episode.audio_url_len == 0 or episode.audio_url_len > episode.audio_url.len) return false;
    var route_buf: [pure.max_feed_route]u8 = undefined;
    var public_buf: [2048]u8 = undefined;
    const enclosure = episode.audio_url[0..episode.audio_url_len];
    const public_target = @import("../player/watch_history_pure.zig").persistedTarget(enclosure, &public_buf);
    const route = if (public_target.reopen.len == 0 or public_target.reopen.len >= public_buf.len)
        pure.feedRoute(&route_buf, feed[0..feed_len], episode.fingerprint)
    else
        public_target.reopen;
    playRecording(episode.audio_url[0..episode.audio_url_len], route, artwork[0..art_len], episode.title[0..episode.title_len], show[0..show_len]);
    logs.pushLog("info", "podcasts", "Streaming podcast episode", false);
    return true;
}

// ══════════════════════════════════════════════════════════
// Listening resume (library_items mirror)
// ══════════════════════════════════════════════════════════
//
// The POSITION is already persisted: mpv's frame callback runs
// player.saveCurrentPosition → history.savePlaybackPosition every ~2s, which
// writes `watch_history` keyed by the enclosure URL, and player.tryResumePosition
// seeks back to it on the next load. So an episode already survives a restart.
//
// What was missing is IDENTITY — nothing wrote a `library_items` row, so an
// episode in progress never reached home's Continue rail, and the generic
// playback entry carries no show/episode/artwork. The tick below reads the
// position back out of the authoritative store and mirrors it into a real
// `podcast` row, rather than duplicating a second position store.

/// How often the now-playing mirror touches sqlite. The position it reads is
/// only refreshed every ~2s by the player, so anything tighter is wasted work.
const NP_INTERVAL_MS: i64 = 5000;

/// Keep the feed URL as the progress key even when a publisher's recording has moved.
fn playRecording(url: []const u8, identity: []const u8, art: []const u8, title: []const u8, show: []const u8) void {
    var buf: [160]u8 = undefined;
    const archive = pure.archivedRecording(url, &buf);
    @import("browser.zig").playDirect(.{
        .origin = .podcast,
        .url = url,
        .fallback_url = archive orelse "",
        .history_identity = if (archive != null and identity.len == 0) url else identity,
        .restore_target = identity,
        .art_url = art,
        .title = title,
        .subtitle = show,
    });
}

fn isPublicVideoUrl(url: []const u8) bool {
    if (!std.mem.startsWith(u8, url, "https://www.youtube.com/watch?v=")) return false;
    var buf: [128]u8 = undefined;
    const canonical = @import("../player/watch_history_pure.zig").persistedTarget(url, &buf).reopen;
    return canonical.len > 0 and std.mem.eql(u8, canonical, url);
}

/// Remember the episode just handed to mpv so `tickNowPlaying` can mirror it.
/// UI-THREAD ONLY (playEpisode / openDeepLink).
pub fn armNowPlaying(url: []const u8, art: []const u8, show: []const u8, title: []const u8) void {
    const p = &state.app.podcasts;
    if (state.app.incognito_mode or url.len == 0 or url.len > p.np_url.len or
        (!pure.publicUrl(url) and pure.parseFeedRoute(url) == null and !isPublicVideoUrl(url)))
    {
        p.np_active = false;
        return;
    }
    @memcpy(p.np_url[0..url.len], url);
    p.np_url_len = url.len;
    const al = if (pure.publicUrl(art) and art.len <= p.np_art.len) art.len else 0;
    @memcpy(p.np_art[0..al], art[0..al]);
    p.np_art_len = al;
    const sl = @min(show.len, p.np_show.len);
    @memcpy(p.np_show[0..sl], show[0..sl]);
    p.np_show_len = sl;
    const tl = @min(title.len, p.np_title.len);
    @memcpy(p.np_title[0..tl], title[0..tl]);
    p.np_title_len = tl;
    p.np_active = true;
    p.np_last_ms = 0; // mirror on the next tick
}

/// Keep the in-progress episode's `library_items` row fresh. UI-THREAD ONLY —
/// called once per frame from appFrame; self-throttled to NP_INTERVAL_MS.
///
/// Disarms as soon as the active player is playing something else, so a movie
/// started after an episode can never write into the podcast's row.
pub fn tickNowPlaying() void {
    drainFeedResume();
    const p = &state.app.podcasts;
    if (state.app.incognito_mode) p.np_active = false;
    if (!p.np_active) return;
    const now = io.milliTimestamp();
    if (now - p.np_last_ms < NP_INTERVAL_MS) return;
    p.np_last_ms = now;

    const url = p.np_url[0..p.np_url_len];
    if (state.app.active_player_idx >= state.app.players.items.len) {
        p.np_active = false;
        return;
    }
    const pl = state.app.players.items[state.app.active_player_idx];
    const cur = pl.current_url[0..@min(pl.current_url_len, pl.current_url.len)];
    if (!std.mem.eql(u8, cur, url) and !std.mem.eql(u8, pl.history_identity[0..pl.history_identity_len], url)) {
        p.np_active = false;
        return;
    }

    var pos: f64 = 0;
    var dur: f64 = 0;
    if (!@import("../core/db.zig").watchGetProgress(url, &pos, &dur)) return;
    if (!std.math.isFinite(pos) or !std.math.isFinite(dur) or pos <= 0 or dur <= 0) return;

    const show = p.np_show[0..p.np_show_len];
    const title = p.np_title[0..p.np_title_len];
    const art = p.np_art[0..p.np_art_len];
    var link_buf: [pure.max_enclosure_url + 1024]u8 = undefined;
    const link = pure.formatDeepLink(&link_buf, url, art, show, title);
    if (link.len == 0) return;
    @import("library_store.zig").upsertProgress(
        "podcast",
        url,
        if (title.len > 0) title else show,
        art,
        pos,
        dur,
        show,
        link,
    );
}

/// Reopen a podcast episode from a home library deep link
/// (`podcast|<url>|<artwork>|<show>|<title>`). Ignores links that aren't ours.
/// Playback resumes because mpv seeks to the stored `watch_history` position for
/// this URL (player.tryResumePosition) — the same path a fresh play takes.
pub fn openDeepLink(link: []const u8) void {
    const l = pure.parseDeepLink(link) orelse return state.showToast("This episode link is incomplete");
    if (pure.parseFeedRoute(l.url) != null) return resumeFeedRoute(l.url);
    playRecording(l.url, "", l.artwork, l.title, l.show);
    logs.pushLog("info", "podcasts", "Resuming podcast episode", false);
}

// Fetch fresh playback credentials off the owner thread. Results are consumed
// on the playback tick only while the initiating route and player still match.
var resume_gate: LatestRequest = .{};
var resume_loading = std.atomic.Value(bool).init(false);
var resume_mutex: @import("../core/sync.zig").Mutex = .{};
const ResumeJob = struct {
    generation: u32,
    key: [pure.max_feed_route]u8 = undefined,
    key_len: usize,
    load_serial: u64,
    route: ?@import("../core/router.zig").Route,
};
const ResumeResult = struct {
    job: ResumeJob,
    episode: ?pure.Episode = null,
    show: ?pure.Podcast = null,
    fetched: bool = false,
};
var resume_result: ResumeResult = undefined;
var resume_ready = std.atomic.Value(bool).init(false);

pub fn resumeFeedRoute(key: []const u8) void {
    if (pure.parseFeedRoute(key) == null) return;
    var job = ResumeJob{
        .generation = resume_gate.begin(&resume_loading),
        .key_len = key.len,
        .load_serial = @import("../player/player.zig").playbackSequence(),
        .route = if (state.onPlayOwnerThread()) state.app.router.current else null,
    };
    @memcpy(job.key[0..key.len], key);
    if (state.onPlayOwnerThread()) state.showToast("Opening episode…");
    workers.spawn(resumeFeedWorker, .{job}) catch publishResume(.{ .job = job });
}

fn resumeFeedWorker(job: ResumeJob) void {
    const route = pure.parseFeedRoute(job.key[0..job.key_len]) orelse return;
    var result = ResumeResult{ .job = job };
    if (fetchPodcastFeed(route.feed, job.generation, &resume_gate)) |body| {
        defer alloc.free(body);
        result.fetched = rssBodyValid(body);
        result.episode = pure.findEpisode(body, route.fingerprint);
        result.show = pure.parseFeedShow(body, route.feed);
    }
    publishResume(result);
}

fn publishResume(result: ResumeResult) void {
    resume_mutex.lock();
    defer resume_mutex.unlock();
    if (!resume_gate.isCurrent(result.job.generation)) return;
    resume_result = result;
    resume_ready.store(true, .release);
    resume_gate.finish(result.job.generation, &resume_loading);
    state.wakeUi();
}

fn drainFeedResume() void {
    if (!resume_ready.load(.acquire)) return;
    resume_mutex.lock();
    const result = resume_result;
    resume_ready.store(false, .release);
    resume_mutex.unlock();
    const job = &result.job;
    if (!resume_gate.isCurrent(job.generation) or job.load_serial != @import("../player/player.zig").playbackSequence()) return;
    if (job.route) |route| if (route != state.app.router.current) return;
    const episode = &(result.episode orelse {
        state.showToast(if (result.fetched) "The feed no longer identifies this episode" else "Could not load the podcast feed. Try again.");
        return;
    });
    const show = if (result.show) |*pod| pod.name[0..pod.name_len] else "";
    const art = if (result.show) |*pod| pod.artwork[0..pod.artwork_len] else "";
    playRecording(episode.audio_url[0..episode.audio_url_len], job.key[0..job.key_len], art, episode.title[0..episode.title_len], show);
}

// ══════════════════════════════════════════════════════════
// Helpers
// ══════════════════════════════════════════════════════════

/// Percent-encode `src` into `dst` (space, &, =, #, ?, %, + at minimum, plus
/// any non-alphanumeric that isn't URL-safe). Returns the encoded slice.
fn percentEncode(src: []const u8, dst: []u8) []const u8 {
    const hex = "0123456789ABCDEF";
    var out: usize = 0;
    for (src) |ch| {
        const safe = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or ch == '-' or ch == '_' or ch == '.' or ch == '~';
        if (safe) {
            if (out + 1 > dst.len) break;
            dst[out] = ch;
            out += 1;
        } else {
            if (out + 3 > dst.len) break;
            dst[out] = '%';
            dst[out + 1] = hex[ch >> 4];
            dst[out + 2] = hex[ch & 0xF];
            out += 3;
        }
    }
    return dst[0..out];
}

/// Fetch through the shared status-aware transport into a bounded heap buffer.
/// The transport drains oversized responses, so a large RSS feed cannot wedge
/// the worker while its child process is blocked on a full stdout pipe.
fn fetchSearchBody(url: []const u8, cap: usize, generation: u32) ?[]u8 {
    const buffer = alloc.alloc(u8, cap) catch return null;
    var headers: [16 * 1024]u8 = undefined;
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const response = reliable_fetch.request(url, buffer, &headers, .{
        .user_agent = agent,
        .timeout_secs = 10,
        .cancel_epoch = .{ .epoch32 = .{ .value = &search_request.generation, .expected = generation } },
    });
    if (!response.ok()) {
        trace("fetch failed generation={d} status={d} failure={s} latency_ms={d}", .{ generation, response.status, @tagName(response.failure), response.latency_ms });
        alloc.free(buffer);
        return null;
    }
    trace("fetch replied generation={d} bytes={d} status={d} latency_ms={d}", .{ generation, response.body.len, response.status, response.latency_ms });
    return alloc.realloc(buffer, response.body.len) catch {
        trace("fetch resize failed generation={d} bytes={d}", .{ generation, response.body.len });
        alloc.free(buffer);
        return null;
    };
}

fn fetchPodcastFeed(url: []const u8, generation: u32, gate: *const LatestRequest) ?[]u8 {
    if (!gate.isCurrent(generation)) return null;
    const yp = @import("podcasts_youtube_pure.zig");
    if (yp.channelId(url)) |id| {
        const yt = @import("youtube_innertube_pure.zig");
        var request_buf: [1024]u8 = undefined;
        const request = yt.buildChannelBrowseBody(id, &request_buf) orelse return null;
        const response = alloc.alloc(u8, 3 * 1024 * 1024) catch return null;
        defer alloc.free(response);
        @import("../core/rate_limit.zig").acquireUrl(yt.BROWSE_URL, 2.0);
        if (reliable_fetch.fetch(yt.BROWSE_URL, response, .{
            .post_body = request,
            .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
            .impersonate = false,
            .timeout_secs = 8,
            .cancel_epoch = .{ .epoch32 = .{ .value = &gate.generation, .expected = generation } },
        })) |json| {
            const output = alloc.alloc(u8, 128 * 1024) catch return null;
            if (yp.channelFeed(alloc, json, id, output)) |xml| {
                if (!gate.isCurrent(generation)) {
                    alloc.free(output);
                    return null;
                }
                return alloc.realloc(output, xml.len) catch {
                    alloc.free(output);
                    return null;
                };
            }
            alloc.free(output);
        }
    }
    const buffer = alloc.alloc(u8, PODCAST_FEED_CAP) catch return null;
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const body = reliable_fetch.fetch(url, buffer, .{ .user_agent = agent, .timeout_secs = 8, .cancel_epoch = .{ .epoch32 = .{ .value = &gate.generation, .expected = generation } } }) orelse {
        alloc.free(buffer);
        return null;
    };
    return alloc.realloc(buffer, body.len) catch {
        alloc.free(buffer);
        return null;
    };
}

fn fetchBody(url: []const u8, cap: usize) ?[]u8 {
    const buf = alloc.alloc(u8, cap) catch return null;
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const body = reliable_fetch.fetch(url, buf, .{
        .user_agent = agent,
        .timeout_secs = 10,
    }) orelse {
        alloc.free(buf);
        return null;
    };

    return alloc.realloc(buf, body.len) catch {
        alloc.free(buf);
        return null;
    };
}

// Desktop presentation lives in ui/podcasts_ui.zig.

pub fn selectCountry(index: usize) void {
    country_index.store(if (index < countries.all.len) index else 0, .release);
    parse_mutex.lock();
    state.app.podcasts.result_count = 0;
    parse_mutex.unlock();
    searchPodcasts(std.mem.sliceTo(&state.app.podcasts.search_buf, 0));
}
