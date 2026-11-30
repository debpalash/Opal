//! Live-action Asian drama browse module.
//!
//! Structural sibling of services/anime.zig: a card GRID → DETAIL → PLAY drill.
//! The catalog needs NO key. By default it comes from TVmaze (free, keyless):
//! the grid is the scripted Korean/Japanese/Chinese/Thai/Taiwanese shows on air
//! this week, a title search, and a per-show episode list in the detail view.
//! All TVmaze parsing and mapping lives in the tested drama_tvmaze_pure.zig.
//! When a TMDB key IS present the grid keeps using TMDB `/discover/tv` (richer
//! popularity ranking and deeper paging) through the tested drama_pure.zig; the
//! key is an optional extra, never a requirement. Playback hands the title to
//! the universal resolver (services/resolver.zig), which routes a torrent /
//! stremio stream into mpv — the same handoff anime.playEpisode uses.
//!
//! SOURCES (documented):
//!   • TVmaze schedule / search / episodes — STABLE, keyless. Metadata only.
//!   • TMDB /discover/tv                    — STABLE, only with a user key.
//!   • Universal resolver                   — BEST-EFFORT. Whatever indexers are live.
//! Dedicated drama stream scrapers (Kisskh / Asiaflix / GoPlay / Cineby) are NOT
//! compiled in (source neutrality); a scraper can be slotted behind the same seam.

const browse_filters = @import("../ui/browse_filters.zig");
const std = @import("std");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const drama_pure = @import("drama_pure.zig");
const tvmaze = @import("drama_tvmaze_pure.zig");
const theme = @import("../ui/theme.zig");
const components = @import("../ui/components.zig");
const media_card = @import("../ui/media_card.zig");
var detail_tint_cache: ?@import("../core/artwork_tint_pure.zig").Rgb = null;
var detail_tint_for: ?usize = null;
const icons = @import("icons");
const poster = @import("../core/poster.zig");
const logs = @import("../core/logs.zig");
const safeUtf8Buf = @import("../core/text.zig").safeUtf8Buf;
const sync = @import("../core/sync.zig");
const io_g = @import("../core/io_global.zig");
const LatestRequest = @import("../core/latest_request.zig").Gate;
const tmdb_pure = @import("tmdb_pure.zig");

const alloc = @import("../core/alloc.zig").allocator;

const agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:121.0) Gecko/20100101 Firefox/121.0";

/// SWR cache TTL — the popularity charts move slowly; a 30-min freshness window
/// keeps revisits instant while still refreshing within a session.
const CATALOG_TTL_S: i64 = 30 * 60;

// ── Worker → UI publish seam ──
// TMDB texture ops MUST run on the UI thread, so the fetch worker never touches
// results[]/textures directly. It parses into `pending` under `pending_mutex`;
// the UI thread drains it in applyPending() (frees old textures there, safe).
// The slot holds one batch at a time: a worker stages the next batch only after
// the UI thread has drained the previous one (see publishBatch).
var pending: [120]drama_pure.Item = undefined;
var pending_count: usize = 0;
var pending_ready: bool = false;
var pending_mutex: sync.Mutex = .{};

/// One lifecycle owns both the generation guard and the loading flag, so a late
/// worker can never clear the busy state of a newer catalog fetch.
var fetch_request: LatestRequest = .{};

/// Where the rows in results[] came from. Written by applyPending (the pump
/// thread), read by the UI and the web route, hence atomic.
const Source = enum(u8) { tvmaze, tmdb };
var rows_source: std.atomic.Value(u8) = .init(@intFromEnum(Source.tvmaze));
fn rowsAreTvmaze() bool {
    return rows_source.load(.acquire) == @intFromEnum(Source.tvmaze);
}
/// True while results[] holds a title search rather than the on-air feed.
var rows_are_search: std.atomic.Value(bool) = .init(false);
var search_text: [96]u8 = std.mem.zeroes([96]u8); // the query the visible search rows answer
var search_text_len: usize = 0; // guarded by pending_mutex

// ── Infinite-scroll pagination (TMDB source only) ──
// `current_page` is the highest TMDB discover page merged into results[];
// `more_available` clears when a page returns short or the fixed buffer fills.
// `loading_more` serializes append fetches so a single near-bottom scroll can't
// spawn a burst (mirrors comics/youtube). All read on the UI thread; the append
// worker runs under the same fetch_request guard so a fresh search drops it.
// The keyless TVmaze feed is one finite on-air window, so it never pages.
var current_page: u32 = 1;
var more_available: std.atomic.Value(bool) = .init(true);
var loading_more: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// Set by the worker under pending_mutex: true → applyPending() APPENDS onto
/// results[] (load-more, or later waves of the keyless feed); false → replaces
/// from index 0 (fresh fetch).
var pending_append: bool = false;
/// The TMDB page the staged `pending` items came from (UI thread reads it in
/// applyPending to advance `current_page`).
var pending_page: u32 = 1;
var pending_source: Source = .tvmaze;
var pending_search: bool = false;

/// TMDB `/discover/tv` returns 20 rows per page; a short page means the end.
const TMDB_PAGE_SIZE: usize = 20;

// ══════════════════════════════════════════════════════════
// Fetch (keyless: TVmaze feed/search; keyed: TMDB discover)
// ══════════════════════════════════════════════════════════

const Kind = enum { feed, search };
const CatalogJob = struct {
    generation: u32,
    page: u32,
    kind: Kind = .feed,
    source: Source = .tvmaze,
    key: [256]u8 = undefined,
    key_len: usize = 0,
    query: [96]u8 = undefined,
    query_len: usize = 0,
};
var catalog_failed: std.atomic.Value(bool) = .init(false);
fn catalogJob(generation: u32, page: u32) CatalogJob {
    var job = CatalogJob{ .generation = generation, .page = page, .key_len = @min(state.app.tmdb.api_key_len, 256) };
    @memcpy(job.key[0..job.key_len], state.app.tmdb.api_key[0..job.key_len]);
    // The key is optional extra richness: with one the grid uses TMDB discover,
    // without one it uses the keyless TVmaze feed.
    job.source = if (job.key_len > 0) .tmdb else .tvmaze;
    return job;
}
fn failCatalog(generation: u32) void {
    pending_mutex.lock();
    defer pending_mutex.unlock();
    if (!fetch_request.isCurrent(generation)) return;
    catalog_failed.store(true, .release);
    state.wakeUi();
}

/// Load the landing grid. Needs no key: TVmaze on-air feed, or TMDB discover when
/// a key is configured.
pub fn loadCatalog() void {
    if (state.app.drama.is_loading.load(.acquire)) return;
    startFetch(.feed, "");
}

/// Title search (TVmaze, keyless; scripted Asian-language shows only). An empty
/// query returns to the landing grid. Supersedes any fetch in flight.
pub fn searchTitle(query: []const u8) void {
    const q = std.mem.trim(u8, query, " \t\r\n");
    if (q.len == 0) {
        state.app.drama.is_loading.store(false, .release);
        startFetch(.feed, "");
        return;
    }
    startFetch(.search, q);
}

fn startFetch(kind: Kind, query: []const u8) void {
    state.app.drama.selected_idx = null;
    state.app.drama.last_fetch_s = @import("browse_cache.zig").now();
    state.app.drama.loaded_once = true;
    // Fresh landing feed resets pagination; applyPending() re-derives
    // more_available once page 1 lands.
    current_page = 1;
    more_available.store(kind == .feed, .release);
    pending_mutex.lock();
    const my_gen = fetch_request.begin(&state.app.drama.is_loading);
    pending_ready = false;
    catalog_failed.store(false, .release);
    loading_more.store(false, .release);
    const ql = @min(query.len, search_text.len);
    @memcpy(search_text[0..ql], query[0..ql]);
    search_text_len = if (kind == .search) ql else 0;
    pending_mutex.unlock();
    var job = catalogJob(my_gen, 1);
    job.kind = kind;
    if (kind == .search) job.source = .tvmaze;
    job.query_len = ql;
    @memcpy(job.query[0..ql], query[0..ql]);

    if (@import("../core/workers.zig").spawnLegacy(fetchWorker, .{job})) |t| {
        @import("../core/workers.zig").release(t); // never joined — detach to avoid leaking the handle
    } else |_| {
        fetch_request.finish(my_gen, &state.app.drama.is_loading);
    }
}

/// Infinite-scroll appender: fetch the NEXT TMDB discover page and merge it onto
/// the existing grid. Guarded by `loading_more` + the main `is_loading` so a
/// near-bottom scroll can't spawn a burst; runs under the current fetch_request so a
/// fresh landing feed supersedes it. No-op once `more_available` clears (short
/// page or the fixed buffer filled) and always a no-op for the keyless feed.
/// Mirrors comics.loadMoreResults.
pub fn loadMore() void {
    if (!more_available.load(.acquire)) return;
    if (state.app.tmdb.api_key_len == 0 or rowsAreTvmaze()) return;
    if (state.app.drama.is_loading.load(.acquire)) return;
    if (loading_more.load(.acquire)) return;
    if (state.app.drama.result_count == 0) return;
    if (state.app.drama.result_count >= state.app.drama.results.len) {
        more_available.store(false, .release);
        return;
    }
    if (loading_more.swap(true, .acq_rel)) return; // lost the race — another append in flight
    const my_gen = fetch_request.current(); // stay within the current generation
    const next = current_page + 1;
    const job = catalogJob(my_gen, next);
    catalog_failed.store(false, .release);
    if (@import("../core/workers.zig").spawnLegacy(loadMoreWorker, .{job})) |t| {
        @import("../core/workers.zig").release(t);
    } else |_| {
        loading_more.store(false, .release);
    }
}

fn fetchWorker(job: CatalogJob) void {
    defer fetch_request.finish(job.generation, &state.app.drama.is_loading);
    switch (job.kind) {
        .search => fetchSearch(job),
        .feed => if (job.source == .tmdb) fetchPage(job, false) else fetchFeed(job),
    }
}

fn loadMoreWorker(job: CatalogJob) void {
    defer if (fetch_request.isCurrent(job.generation)) loading_more.store(false, .release);
    fetchPage(job, true);
}

/// Stage one batch for the UI thread. Waits (bounded) for the UI to drain the
/// previous batch, then stages under the lock, re-checking the generation.
/// Returns false when superseded or when the batch could not be staged.
fn publishBatch(job: CatalogJob, items: []const drama_pure.Item, append: bool, page: u32) bool {
    var waited: usize = 0;
    while (true) : (waited += 1) {
        pending_mutex.lock();
        if (!fetch_request.isCurrent(job.generation)) {
            pending_mutex.unlock();
            return false;
        }
        if (!pending_ready) break; // lock still held
        pending_mutex.unlock();
        if (waited >= 100) return false; // the UI never drained it; drop rather than stall
        state.wakeUi();
        io_g.sleep(50 * std.time.ns_per_ms);
    }
    defer pending_mutex.unlock();
    const n = @min(items.len, pending.len);
    @memcpy(pending[0..n], items[0..n]);
    pending_count = n;
    pending_page = page;
    pending_append = append;
    pending_source = job.source;
    pending_search = job.kind == .search;
    pending_ready = true;
    state.wakeUi();
    return true;
}

/// Fetch one TMDB discover page and stage it into `pending` for the UI thread.
/// `append` decides whether applyPending() merges onto the grid or replaces it.
fn fetchPage(job: CatalogJob, append: bool) void {
    const my_gen = job.generation;
    const page = job.page;
    const key = job.key[0..job.key_len];

    var path_buf: [256]u8 = undefined;
    const path = drama_pure.discoverPath(page, &path_buf) orelse return;

    // Heap buffer — never a big stack buffer on a spawned thread (CLAUDE.md).
    const buf = alloc.alloc(u8, 256 * 1024) catch return;
    defer alloc.free(buf);

    const bytes = @import("tmdb_api.zig").tmdbApiIntoExpected(path, key, buf, .{ .epoch32 = .{ .value = &fetch_request.generation, .expected = my_gen } });
    if (bytes == 0 or !drama_pure.catalogDocumentUsable(buf[0..bytes])) {
        failCatalog(my_gen);
        return; // Keep useful old rows on refresh failure, not an empty publication.
    }

    // Parse into a local staging array (heap) before publishing.
    const items = alloc.alloc(drama_pure.Item, pending.len) catch return;
    defer alloc.free(items);
    const n = if (bytes > 0) drama_pure.parseDiscover(buf[0..bytes], items) else 0;

    if (!fetch_request.isCurrent(my_gen)) return; // superseded by a newer fetch
    if (!publishBatch(job, items[0..n], append, page)) return;

    var lb: [64]u8 = undefined;
    logs.pushLog("info", "drama", std.fmt.bufPrint(&lb, "Loaded {d} titles (TMDB p{d})", .{ n, page }) catch "Loaded", false);
}

// ── Keyless TVmaze ──

const MAX_PARALLEL = 8;

/// GET each url concurrently (one reliable-fetch worker each) into its own
/// buffer. `lens[i]` is the body length, 0 on failure (transport, non-2xx, or a
/// body that would overflow its buffer). Plain keyless HTTPS JSON.
fn getMany(urls: []const []const u8, bufs: []const []u8, lens: []usize) void {
    std.debug.assert(urls.len <= MAX_PARALLEL);
    const G = struct {
        fn one(url: []const u8, buf: []u8, len: *usize) void {
            @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
            const body = @import("reliable_fetch.zig").fetch(url, buf, .{ .keep_head_on_overflow = true, .user_agent = "Opal", .timeout_secs = 12, .impersonate = false }) orelse return;
            len.* = body.len;
        }
    };
    var threads: [MAX_PARALLEL]?std.Thread = @splat(null);
    for (urls, 0..) |url, i| {
        lens[i] = 0;
        threads[i] = @import("../core/workers.zig").spawnLegacy(G.one, .{ url, bufs[i], &lens[i] }) catch blk: {
            G.one(url, bufs[i], &lens[i]);
            break :blk null;
        };
    }
    for (threads[0..urls.len]) |t| if (t) |th| th.join();
}

const COUNTRY_BUF: usize = 384 * 1024;
const WEB_BUF: usize = 2 * 1024 * 1024;

/// Keyless landing feed: scripted Asian-language shows from the TVmaze broadcast
/// schedules (KR/JP/CN/TH) and the global web schedule over a four-day window.
/// Today is staged first so the grid appears fast; each later day appends only
/// the shows not already shown. Within a batch the shows are ranked by TVmaze's
/// popularity weight.
fn fetchFeed(job: CatalogJob) void {
    const my_gen = job.generation;
    const col_buf = alloc.alloc(tvmaze.Entry, 160) catch return;
    defer alloc.free(col_buf);
    var col = tvmaze.Collector{ .entries = col_buf };
    const stage = alloc.alloc(drama_pure.Item, pending.len) catch return;
    defer alloc.free(stage);

    // One buffer per request slot: four country schedules, then the web schedule.
    const n_req = tvmaze.SCHEDULE_COUNTRIES.len + 1;
    var bufs: [MAX_PARALLEL][]u8 = undefined;
    var allocated: usize = 0;
    defer for (bufs[0..allocated]) |b| alloc.free(b);
    for (0..n_req) |i| {
        const size = if (i < tvmaze.SCHEDULE_COUNTRIES.len) COUNTRY_BUF else WEB_BUF;
        bufs[i] = alloc.alloc(u8, size) catch return;
        allocated += 1;
    }

    const now_s = @import("browse_cache.zig").now();
    var published: usize = 0;
    var any_ok = false;
    for (tvmaze.FEED_DAY_OFFSETS) |off| {
        if (!fetch_request.isCurrent(my_gen)) return;
        var date_buf: [16]u8 = undefined;
        const date = tvmaze.dateString(now_s, off, &date_buf) orelse continue;
        var url_store: [MAX_PARALLEL][160]u8 = undefined;
        var urls: [MAX_PARALLEL][]const u8 = undefined;
        var count: usize = 0;
        for (tvmaze.SCHEDULE_COUNTRIES) |cc| {
            urls[count] = tvmaze.countryScheduleUrl(cc, date, &url_store[count]) orelse continue;
            count += 1;
        }
        urls[count] = tvmaze.webScheduleUrl(date, &url_store[count]) orelse continue;
        count += 1;
        if (count != n_req) continue;
        var lens: [MAX_PARALLEL]usize = undefined;
        getMany(urls[0..count], bufs[0..count], lens[0..count]);
        if (!fetch_request.isCurrent(my_gen)) return;

        for (0..count) |i| {
            if (lens[i] == 0) continue;
            const body = bufs[i][0..lens[i]];
            if (!tvmaze.isArrayDoc(alloc, body)) continue;
            any_ok = true;
            _ = tvmaze.parseSchedule(alloc, body, &col);
        }

        if (col.count > published) {
            const fresh = col.entries[published..col.count];
            tvmaze.sortByWeight(fresh);
            const take = @min(fresh.len, stage.len);
            for (fresh[0..take], 0..) |e, k| stage[k] = e.item;
            if (!publishBatch(job, stage[0..take], published > 0, 1)) return;
            published = col.count;
        }
    }
    if (!any_ok) {
        failCatalog(my_gen);
        return;
    }
    var lb: [80]u8 = undefined;
    logs.pushLog("info", "drama", std.fmt.bufPrint(&lb, "Loaded {d} titles (TVmaze on air)", .{published}) catch "Loaded", false);
}

fn fetchSearch(job: CatalogJob) void {
    const my_gen = job.generation;
    var enc_buf: [320]u8 = undefined;
    const enc = @import("../core/http.zig").urlEncode(job.query[0..job.query_len], &enc_buf);
    var url_buf: [400]u8 = undefined;
    const url = tvmaze.searchUrl(enc, &url_buf) orelse return;

    const buf = alloc.alloc(u8, COUNTRY_BUF) catch return;
    defer alloc.free(buf);
    var lens = [1]usize{0};
    getMany(&.{url}, &.{buf}, &lens);
    if (!fetch_request.isCurrent(my_gen)) return;
    if (lens[0] == 0 or !tvmaze.isArrayDoc(alloc, buf[0..lens[0]])) {
        failCatalog(my_gen);
        return;
    }
    const col_buf = alloc.alloc(tvmaze.Entry, pending.len) catch return;
    defer alloc.free(col_buf);
    var col = tvmaze.Collector{ .entries = col_buf };
    _ = tvmaze.parseSearch(alloc, buf[0..lens[0]], &col);
    const stage = alloc.alloc(drama_pure.Item, pending.len) catch return;
    defer alloc.free(stage);
    for (col.entries[0..col.count], 0..) |e, k| stage[k] = e.item;
    if (!publishBatch(job, stage[0..col.count], false, 1)) return;

    var lb: [80]u8 = undefined;
    logs.pushLog("info", "drama", std.fmt.bufPrint(&lb, "Search found {d} titles (TVmaze)", .{col.count}) catch "Search done", false);
}

// ── Episodes for the open title (TVmaze only) ──

const EP_CAP = 400;
var ep_mutex: sync.Mutex = .{};
var ep_id: [12]u8 = std.mem.zeroes([12]u8);
var ep_id_len: usize = 0;
var ep_items: [EP_CAP]tvmaze.Episode = undefined;
var ep_count: usize = 0;
const EpState = enum(u8) { idle, loading, ready, failed };
var ep_state: std.atomic.Value(u8) = .init(@intFromEnum(EpState.idle));
var ep_gen: std.atomic.Value(u32) = .init(0);

pub const EpisodeStatus = struct { state: []const u8, count: usize };

/// Snapshot of the episode list for `show_id` ("idle" when it is not the loaded one).
pub fn episodeStatus(show_id: []const u8) EpisodeStatus {
    ep_mutex.lock();
    defer ep_mutex.unlock();
    if (!std.mem.eql(u8, ep_id[0..ep_id_len], show_id)) return .{ .state = "idle", .count = 0 };
    const st: EpState = @enumFromInt(ep_state.load(.acquire));
    return .{ .state = @tagName(st), .count = ep_count };
}

pub fn episodeAt(show_id: []const u8, idx: usize) ?tvmaze.Episode {
    ep_mutex.lock();
    defer ep_mutex.unlock();
    if (!std.mem.eql(u8, ep_id[0..ep_id_len], show_id) or idx >= ep_count) return null;
    return ep_items[idx];
}

fn failEpisodes(g: u32) void {
    ep_mutex.lock();
    defer ep_mutex.unlock();
    if (ep_gen.load(.acquire) != g) return;
    ep_state.store(@intFromEnum(EpState.failed), .release);
    state.wakeUi();
}

fn episodeWorker(g: u32, id: [12]u8, id_len: usize) void {
    const buf = alloc.alloc(u8, 2 * 1024 * 1024) catch return failEpisodes(g);
    defer alloc.free(buf);
    var ub: [96]u8 = undefined;
    const url = tvmaze.episodesUrl(id[0..id_len], &ub) orelse return failEpisodes(g);
    var lens = [1]usize{0};
    getMany(&.{url}, &.{buf}, &lens);
    if (lens[0] == 0 or !tvmaze.isArrayDoc(alloc, buf[0..lens[0]])) return failEpisodes(g);
    const eps = alloc.alloc(tvmaze.Episode, EP_CAP) catch return failEpisodes(g);
    defer alloc.free(eps);
    const n = tvmaze.parseEpisodes(alloc, buf[0..lens[0]], eps);
    ep_mutex.lock();
    defer ep_mutex.unlock();
    if (ep_gen.load(.acquire) != g) return;
    @memcpy(ep_items[0..n], eps[0..n]);
    ep_count = n;
    ep_state.store(@intFromEnum(EpState.ready), .release);
    state.wakeUi();
}

/// Start (or retry after a failure) the episode fetch for a TVmaze row. No-op for
/// TMDB rows and when this show is already loaded or loading.
pub fn requestEpisodes(show_id: []const u8) void {
    if (!rowsAreTvmaze() or show_id.len == 0 or show_id.len > ep_id.len) return;
    ep_mutex.lock();
    const same = std.mem.eql(u8, ep_id[0..ep_id_len], show_id);
    const st: EpState = @enumFromInt(ep_state.load(.acquire));
    if (same and st != .failed) {
        ep_mutex.unlock();
        return;
    }
    @memcpy(ep_id[0..show_id.len], show_id);
    ep_id_len = show_id.len;
    ep_count = 0;
    ep_state.store(@intFromEnum(EpState.loading), .release);
    const my_gen = ep_gen.fetchAdd(1, .acq_rel) +% 1;
    ep_mutex.unlock();

    var id_copy: [12]u8 = std.mem.zeroes([12]u8);
    @memcpy(id_copy[0..show_id.len], show_id);
    if (@import("../core/workers.zig").spawnLegacy(episodeWorker, .{ my_gen, id_copy, show_id.len })) |t| {
        @import("../core/workers.zig").release(t);
    } else |_| failEpisodes(my_gen);
}

/// Drain worker-staged results into the live grid from a non-render caller.
///
/// Desktop calls this once per UI frame and headless calls it from its serve
/// loop. Keeping the publish pump global lets the web browse page progress even
/// while the desktop is on another tab.
///
/// Safe off the render thread in the headless build: the texture retire below
/// is a no-op there (textureCreate always fails, so poster_tex is always null)
/// and dvui.refresh is stubbed out.
pub fn pumpPending() void {
    applyPending();
}

pub fn resultCount() usize {
    pending_mutex.lock();
    defer pending_mutex.unlock();
    return @min(state.app.drama.result_count, state.app.drama.results.len);
}

pub fn hasMore() bool {
    return more_available.load(.acquire) and resultCount() < state.app.drama.results.len;
}

pub fn isLoadingMore() bool {
    return loading_more.load(.acquire);
}

/// "tvmaze" or "tmdb": which catalog the visible rows came from.
pub fn sourceName() []const u8 {
    return if (rowsAreTvmaze()) "tvmaze" else "tmdb";
}

pub fn isSearchResults() bool {
    return rows_are_search.load(.acquire);
}

pub fn catalogFailed() bool {
    return catalog_failed.load(.acquire);
}

pub fn resultRow(idx: usize) ?state.DramaResult {
    pending_mutex.lock();
    defer pending_mutex.unlock();
    if (idx >= state.app.drama.result_count or idx >= state.app.drama.results.len) return null;
    return state.app.drama.results[idx];
}

/// UI-THREAD ONLY — swap staged results into the live grid, freeing the old
/// cards' poster textures here (texture destroy must not run on a worker).
fn applyPending() void {
    pending_mutex.lock();
    defer pending_mutex.unlock();
    if (!pending_ready) return;
    pending_ready = false;

    const append = pending_append;
    const cap = state.app.drama.results.len;
    // Append merges from the current end; a fresh fetch retires old textures and
    // rewrites from index 0.
    const base = if (append) state.app.drama.result_count else 0;
    if (!append) {
        // Retire old poster textures/pixels (UI thread — safe).
        for (0..state.app.drama.result_count) |i| {
            const r = &state.app.drama.results[i];
            poster.deinitPoster(&r.poster_pixels, &r.poster_tex);
        }
    }
    rows_source.store(@intFromEnum(pending_source), .release);
    rows_are_search.store(pending_search, .release);

    var written: usize = 0;
    while (written < pending_count and base + written < cap) : (written += 1) {
        const src = &pending[written];
        var r = &state.app.drama.results[base + written];
        r.* = .{}; // reset all lazy-poster fields
        @memcpy(r.id[0..src.id_len], src.id[0..src.id_len]);
        r.id_len = src.id_len;
        @memcpy(r.name[0..src.name_len], src.name[0..src.name_len]);
        r.name_len = src.name_len;
        @memcpy(r.overview[0..src.overview_len], src.overview[0..src.overview_len]);
        r.overview_len = src.overview_len;
        @memcpy(r.poster_path[0..src.poster_path_len], src.poster_path[0..src.poster_path_len]);
        r.poster_path_len = src.poster_path_len;
        @memcpy(r.year[0..src.year_len], src.year[0..src.year_len]);
        r.year_len = src.year_len;
        r.vote = src.vote;
        r.origin = @intFromEnum(src.origin);
    }
    state.app.drama.result_count = base + written;

    // Pagination bookkeeping: only the TMDB feed pages. A short page (< a full
    // TMDB page) or a filled buffer means there's nothing more to pull.
    if (pending_source == .tvmaze) {
        more_available.store(false, .release);
    } else {
        current_page = pending_page;
        if (pending_count < TMDB_PAGE_SIZE or state.app.drama.result_count >= cap) {
            more_available.store(false, .release);
        } else if (!append) {
            more_available.store(true, .release);
        }
    }
    state.wakeUi();
}

// ══════════════════════════════════════════════════════════
// Play — hand the title to the universal resolver → mpv
// ══════════════════════════════════════════════════════════

pub fn playSelected() void {
    const idx = state.app.drama.selected_idx orelse return;
    if (idx >= state.app.drama.result_count) return;
    if (state.app.drama.stream_loading.load(.acquire)) return;
    state.app.drama.stream_loading.store(true, .release);

    // The stream_loading atomic (checked+set above) serializes entry, so the
    // struct statics can't be overwritten by a concurrent spawn.
    const S = struct {
        var name_buf: [160]u8 = undefined;
        var name_len: usize = 0;

        fn worker() void {
            defer state.app.drama.stream_loading.store(false, .release);
            const name = @This().name_buf[0..@This().name_len];

            var q_buf: [160]u8 = undefined;
            const query = drama_pure.buildResolverQuery(name, &q_buf);
            if (query.len == 0) return;

            var qz: [192]u8 = undefined;
            const qzs = @import("opal-fmt").bufPrintZ(&qz, "{s}", .{query}) catch return;

            logs.pushLog("info", "drama", "Resolving stream via universal search…", false);
            const resolver = @import("resolver.zig");
            const resolver_generation = resolver.resolveTracked(qzs, "tv");

            var waited: usize = 0;
            while (resolver.isResolving() and waited < 120) : (waited += 1) {
                if (!resolver.generationIsCurrent(resolver_generation)) return;
                io_g.sleep(100 * std.time.ns_per_ms);
            }

            var chosen_url: [2048]u8 = undefined;
            var chosen_len: usize = 0;
            var chosen_src: resolver.SourceType = .torrent;
            if (!resolver.lockResultsForGeneration(resolver_generation)) return;
            for (0..resolver.result_count) |i| {
                const item = resolver.results[i];
                switch (item.source) {
                    .torrent, .stremio, .anime, .youtube, .local => {
                        const ul = @min(item.url_len, chosen_url.len);
                        @memcpy(chosen_url[0..ul], item.url[0..ul]);
                        chosen_len = ul;
                        chosen_src = item.source;
                        break;
                    },
                    else => {},
                }
            }
            resolver.unlockResultsForGeneration();

            if (chosen_len == 0) {
                logs.pushLog("error", "drama", "No streams found. Try universal search.", true);
                return;
            }

            if (!resolver.generationIsCurrent(resolver_generation)) return;
            const url = chosen_url[0..chosen_len];
            if (chosen_src == .torrent) {
                @import("search.zig").loadTorrentToPlayer(url);
            } else {
                playUrlDirect(url); // load_file + gotoPlayer (guarded)
            }
            logs.pushLog("info", "drama", "Playing selected title", false);
        }
    };

    const r = &state.app.drama.results[idx];
    const nl = @min(r.name_len, S.name_buf.len);
    @memcpy(S.name_buf[0..nl], r.name[0..nl]);
    S.name_len = nl;

    if (@import("../core/workers.zig").spawnLegacy(S.worker, .{})) |t| {
        @import("../core/workers.zig").release(t);
    } else |_| {
        state.app.drama.stream_loading.store(false, .release);
    }
}

/// Load a direct stream/URL into the active player and reveal it. Creates a
/// player if none exists; guarded by `active_player_idx < players.items.len`
/// (CLAUDE.md). Used for resolver HTTP streams (mpv + ytdl handles the
/// extraction). UI-thread-safe entry too.
pub fn playUrlDirect(url: []const u8) void {
    if (url.len == 0) return;
    if (state.app.players.items.len == 0) {
        if (@import("../player/player.zig").acquire(alloc)) |np| {
            state.app.players.append(alloc, np) catch {
                np.deinit(alloc);
                return;
            };
            state.app.active_player_idx = 0;
        } else |_| return;
    }
    if (state.app.active_player_idx >= state.app.players.items.len) return;
    const p = state.app.players.items[state.app.active_player_idx];
    p.provider = .mpv;
    var url_z: [2049]u8 = undefined;
    const len = @min(url.len, 2048);
    @memcpy(url_z[0..len], url[0..len]);
    url_z[len] = 0;
    p.load_file(@as([*c]const u8, @ptrCast(&url_z[0])));
    state.gotoPlayer();
}

// ══════════════════════════════════════════════════════════
// UI
// ══════════════════════════════════════════════════════════

pub fn setLoadingFixtureForTest(enabled: bool) void {
    if (!@import("builtin").is_test) @compileError("Browse loading fixture is test-only");
    state.app.drama.is_loading.store(enabled, .release);
    state.app.drama.result_count = 0;
    state.app.drama.selected_idx = null;
    state.app.drama.loaded_once = true;
}

/// Offline pixel fixture: one on-air-feed row per texture through the real
/// grid, posters pre-uploaded (no fetch), the SWR stamp pinned fresh and paging
/// off so no catalog load or applyPending overwrites the rows. Empty `textures`
/// resets to the never-loaded state.
pub fn setNativeFixtureForTest(textures: []const dvui.Texture) void {
    if (!@import("builtin").is_test) @compileError("Native fixture is test-only");
    const d = &state.app.drama;
    pending_mutex.lock();
    defer pending_mutex.unlock();
    for (d.results[0..d.result_count]) |*r| poster.deinitPoster(&r.poster_pixels, &r.poster_tex);
    pending_ready = false;
    const n = @min(textures.len, d.results.len);
    d.result_count = n;
    d.selected_idx = null;
    d.loaded_once = n > 0;
    d.last_fetch_s = if (n > 0) 9_999_999_999 else 0;
    d.is_loading.store(false, .release);
    catalog_failed.store(false, .release);
    loading_more.store(false, .release);
    more_available.store(n == 0, .release);
    rows_are_search.store(false, .release);
    rows_source.store(@intFromEnum(Source.tvmaze), .release);
    const names = [_][]const u8{ "A long drama title — The Extraordinary Romance Beyond the Palace Walls", "사랑의 불시착 — Crash Landing on You" };
    const put = @import("../core/text.zig").setFixedBuf;
    for (textures[0..n], 0..) |art, i| {
        var r = state.DramaResult{ .vote = 8.4, .origin = @intCast(i % 4), .poster_attempted = true, .poster_tex = art, .poster_w = art.width, .poster_h = art.height };
        var buf: [16]u8 = undefined;
        put(&r.id, &r.id_len, std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch "1");
        put(&r.name, &r.name_len, names[i % names.len]);
        put(&r.poster_path, &r.poster_path_len, "/offline-fixture.jpg");
        put(&r.year, &r.year_len, "2025");
        d.results[i] = r;
    }
}

/// Search box for the keyless TVmaze title search (Enter or the Search button).
/// Returns true when it started a search or went back to the landing grid.
var ui_search_buf: [96]u8 = std.mem.zeroes([96]u8);
fn renderSearchRow() void {
    if (!@import("../ui/browse_layout_pure.zig").showLocalSearch(state.app.page_shell_enabled)) return;
    var row = browse_filters.begin(@src());
    defer row.deinit();

    var te = dvui.textEntry(@src(), .{
        .text = .{ .buffer = &ui_search_buf },
        .placeholder = "Search Asian dramas…",
    }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 200, .h = 20 },
        .color_fill = .{ .color = theme.colors.bg_elevated },
        .color_border = .{ .color = theme.colors.border_subtle },
        .color_text = .{ .color = theme.colors.text_primary },
        .border = dvui.Rect.all(1),
        .corners = dvui.CornerRect.all(theme.radius.md),
    });
    const enter_pressed = te.enter_pressed;
    te.deinit();

    const clicked = dvui.button(@src(), "Search", .{}, .{
        .color_fill = .{ .color = theme.colors.accent },
        .color_text = .{ .color = theme.colors.text_on_accent },
        .corners = dvui.CornerRect.all(theme.radius.md),
        .padding = .{ .x = 10, .y = 4, .w = 10, .h = 4 },
        .margin = .{ .x = 4, .y = 0, .w = 0, .h = 0 },
    });
    if (clicked or enter_pressed) {
        searchTitle(std.mem.sliceTo(&ui_search_buf, 0));
        return;
    }
    if (isSearchResults()) {
        if (dvui.button(@src(), "Clear", .{}, .{
            .color_text = .{ .color = theme.colors.text_secondary },
            .color_fill = .{ .color = theme.transparent },
            .color_fill_hover = .{ .color = theme.colors.bg_hover },
            .color_fill_press = .{ .color = theme.colors.bg_elevated },
            .margin = .{ .x = 4, .y = 0, .w = 0, .h = 0 },
        })) {
            @memset(&ui_search_buf, 0);
            searchTitle("");
        }
    }
}

pub fn renderContent() void {
    applyPending(); // drain worker-staged results (UI thread)

    // Fetch once on first visit, plus SWR refresh when the cache goes stale
    // (the on-air feed only; a search keeps its rows until the user clears it).
    if (!state.app.drama.is_loading.load(.acquire)) {
        const stale = (@import("browse_cache.zig").now() - state.app.drama.last_fetch_s) >= CATALOG_TTL_S;
        if (!state.app.drama.loaded_once or (stale and !isSearchResults())) loadCatalog();
    }

    // Detail view: the title's artwork tint glows down the page root
    // (components.ambientFill). Requesting the texture drives the decode.
    const sel = state.app.drama.selected_idx;
    const detail_open = sel != null and sel.? < state.app.drama.result_count;
    // Tint is sampled from the poster's decoded pixels (before the upload
    // frees them) and cached per selected title.
    if (detail_open) {
        const it = &state.app.drama.results[sel.?];
        if (detail_tint_for != sel.?) {
            detail_tint_for = sel.?;
            detail_tint_cache = null;
        }
        if (detail_tint_cache == null) if (it.poster_pixels) |px| {
            if (px.len == @as(usize, it.poster_w) * it.poster_h * 4) detail_tint_cache = @import("../core/artwork_tint_pure.zig").ambientTint(px, it.poster_w, it.poster_h);
        };
    }
    const detail_tint = if (detail_open) detail_tint_cache else null;
    var page = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .background = detail_open,
        .color_fill = if (detail_open) components.ambientFill(detail_tint) else null,
    });
    defer page.deinit();

    if (state.app.drama.selected_idx) |sidx| {
        renderDetail(sidx);
        return;
    }

    renderSearchRow();

    if (state.app.drama.result_count == 0 and catalog_failed.load(.acquire)) {
        const hint = if (rowsAreTvmaze() or state.app.tmdb.api_key_len == 0) "Check your connection, then retry." else "Check the TMDB key and connection, then retry.";
        if (components.emptyStateCta(icons.tvg.lucide.clapperboard, "Drama catalog unavailable", hint, "Retry")) {
            if (isSearchResults()) searchTitle(std.mem.sliceTo(&ui_search_buf, 0)) else loadCatalog();
        }
        return;
    }
    if (state.app.drama.result_count == 0 and !state.app.drama.is_loading.load(.acquire)) {
        if (isSearchResults()) {
            components.emptyState(icons.tvg.lucide.clapperboard, "No matching dramas", "No Korean, Japanese, Chinese or Thai drama matches that title.");
        } else {
            components.emptyState(icons.tvg.lucide.clapperboard, "Nothing here yet", "Check back later.");
        }
        return;
    }

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = true, .color_fill = .{ .color = theme.colors.bg_surface } });
    defer scroll.deinit();

    if (catalog_failed.load(.acquire)) {
        _ = dvui.label(@src(), "Refresh unavailable — showing saved results", .{}, .{ .color_text = .{ .color = theme.colors.text_secondary } });
        if (components.actionButton(@src(), "Retry", .secondary, 48090)) {
            if (state.app.drama.result_count > 0 and more_available.load(.acquire)) loadMore() else if (isSearchResults()) searchTitle(std.mem.sliceTo(&ui_search_buf, 0)) else loadCatalog();
        }
    }
    const count = @min(state.app.drama.result_count, state.app.drama.results.len);
    const rect_w = scroll.data().rect.w;
    const gutter: f32 = 2 * media_card.pure.MARGIN;
    const avail_w: f32 = @max(CARD_W + gutter, (if (rect_w > 1) rect_w else 900) - 2 * theme.spacing.md);
    const cols: usize = @max(1, @as(usize, @intFromFloat(avail_w / (CARD_W + gutter))));
    if (count == 0) {
        media_card.skeletonGrid(@src(), 48000, cols, CARD_W, .poster, CARD_FOOTER, 3);
        return;
    }
    // Fixed row pitch from the shared card (cover + measured footer + margins).
    const row_h: f32 = media_card.rowPitch(CARD_W, .poster, CARD_FOOTER);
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
        const base = r * cols;
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = base + 50000,
            .expand = .horizontal,
            .padding = .{ .x = theme.spacing.md, .y = 0, .w = theme.spacing.md, .h = 0 },
        });
        defer row.deinit();
        var col: usize = 0;
        while (col < cols and base + col < count) : (col += 1) {
            renderCard(&state.app.drama.results[base + col], base + col);
        }
    }

    if (win.last < total_rows) {
        var sp = dvui.box(@src(), .{}, .{
            .id_extra = 49999,
            .min_size_content = .{ .w = 1, .h = row_h * @as(f32, @floatFromInt(total_rows - win.last)) },
        });
        sp.deinit();
    }

    // Infinite scroll: fetch + append the next TMDB page as the user nears the
    // bottom. Bounded by more_available + loading_more so one scroll can't spawn
    // a burst; `underfilled` keeps paging when the first page is shorter than the
    // viewport. Mirrors services/tmdb.zig.
    if (more_available.load(.acquire)) {
        const loading = loading_more.load(.acquire);
        const max_y = scroll.si.scrollMax(.vertical);
        const near_bottom = max_y > 0 and scroll.si.viewport.y >= max_y - 800;
        const underfilled = max_y <= 0 and state.app.drama.result_count > 0;
        if ((near_bottom or underfilled) and !loading and !catalog_failed.load(.acquire) and !state.app.drama.is_loading.load(.acquire)) {
            loadMore();
        }
        if (loading or underfilled) {
            dvui.spinner(@src(), .{
                .color_text = .{ .color = theme.colors.accent },
                .min_size_content = theme.iconSize(.lg),
                .gravity_x = 0.5,
                .margin = dvui.Rect.all(12),
            });
            state.wakeUi(); // wake until the worker's items land
        }
    }
}

const CARD_W: f32 = 150;
/// Two-line title + one year line; the origin rides the cover as a badge.
/// Measured by media_card so card, skeleton and row pitch share one number.
const CARD_FOOTER: media_card.Footer = .{ .title_lines = 2, .meta_lines = 1 };

fn renderCard(item: *state.DramaResult, idx: usize) void {
    if (item.name_len == 0) return;
    var title_buf: [160]u8 = undefined;
    const title = safeUtf8Buf(item.name[0..item.name_len], &title_buf);

    // min == max height (inside media_card.begin) → uniform row pitch.
    var card = media_card.begin(@src(), .{ .id = idx + 1000, .width = CARD_W, .aspect = .poster, .footer = CARD_FOOTER });
    defer card.end();

    // Poster (clickable → detail) with the origin badge.
    _ = poster.uploadIfReady(&item.poster_pixels, item.poster_w, item.poster_h, &item.poster_tex);
    if (item.poster_tex == null) ensurePoster(item);
    media_card.art(item.poster_tex, .{
        .loading = !item.poster_failed and item.poster_path_len > 0,
        .placeholder = icons.tvg.lucide.clapperboard,
    });
    const o: drama_pure.Origin = @enumFromInt(@min(item.origin, 5));
    media_card.badge(.top_left, drama_pure.originLabel(o), .accent);
    if (card.endCover()) state.app.drama.selected_idx = idx;

    // Title — click opens detail too.
    if (media_card.title(title, CARD_FOOTER.title_lines)) state.app.drama.selected_idx = idx;
    media_card.meta(item.year[0..item.year_len], idx + 602, .tertiary);
}

fn ensurePoster(item: *state.DramaResult) void {
    if (item.poster_fetching) {
        item.poster_attempted = true;
        return;
    }
    if (item.poster_attempted and item.poster_pixels == null and item.poster_tex == null) {
        item.poster_failed = true;
        return;
    }
    if (!item.poster_failed and item.poster_pixels == null and item.poster_path_len > 0) {
        var url_buf: [160]u8 = undefined;
        const url = tvmaze.posterUrl(item.poster_path[0..item.poster_path_len], &url_buf) orelse return;
        poster.fetchAsync(url, &item.poster_pixels, &item.poster_w, &item.poster_h, &item.poster_fetching);
        if (item.poster_fetching) item.poster_attempted = true;
    }
}

/// Artwork URL for a drama row (TVmaze absolute or TMDB path) — the detail
/// hero's image + ambient tint source.
fn renderDetail(idx: usize) void {
    if (idx >= state.app.drama.result_count) {
        state.app.drama.selected_idx = null;
        return;
    }
    const item = &state.app.drama.results[idx];
    const gutter = theme.spacing.xl;

    var col = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .padding = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = theme.spacing.md },
    });
    defer col.deinit();

    // Back.
    {
        var nav = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{ .x = theme.spacing.md, .y = 0, .w = gutter, .h = 0 } });
        defer nav.deinit();
        if (components.iconButton(@src(), icons.tvg.lucide.@"arrow-left", "Back", false)) {
            state.app.drama.selected_idx = null;
            return;
        }
    }

    var title_buf: [160]u8 = undefined;
    const title = safeUtf8Buf(item.name[0..item.name_len], &title_buf);
    const page_w = dvui.parentGet().data().contentRect().w;
    const compact = page_w > 1 and page_w < 640;
    const poster_size: dvui.Size = if (compact) .{ .w = 88, .h = 132 } else .{ .w = 132, .h = 198 };

    // ── Hero: poster + title / meta / synopsis + the one primary action ──
    {
        var head = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = .{ .x = gutter, .y = theme.spacing.sm, .w = gutter, .h = theme.spacing.lg },
        });
        defer head.deinit();
        {
            var pbox = dvui.box(@src(), .{}, .{
                .background = true,
                .color_fill = .{ .color = theme.colors.bg_elevated },
                .corners = dvui.CornerRect.all(theme.radius.lg),
                .box_shadow = theme.elevation.md(),
                .min_size_content = poster_size,
                .max_size_content = .{ .w = poster_size.w, .h = poster_size.h },
            });
            defer pbox.deinit();
            _ = poster.uploadIfReady(&item.poster_pixels, item.poster_w, item.poster_h, &item.poster_tex);
            if (item.poster_tex) |tex| {
                _ = dvui.image(@src(), .{ .source = .{ .texture = tex } }, .{ .expand = .both, .corners = dvui.CornerRect.all(theme.radius.lg) });
            } else if (item.poster_pixels != null) {
                components.coverSkeleton(@src(), 0, theme.radius.lg);
            } else {
                media_card.placeholderTinted(icons.tvg.lucide.clapperboard, detail_tint_cache, theme.radius.lg);
            }
        }

        var info = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .padding = .{ .x = theme.spacing.xl, .y = theme.spacing.xs, .w = 0, .h = 0 },
        });
        defer info.deinit();
        components.heroTitle(@src(), title, compact);
        {
            const o: drama_pure.Origin = @enumFromInt(@min(item.origin, 5));
            var vb: [16]u8 = undefined;
            const vote = if (item.vote > 0) (std.fmt.bufPrint(&vb, "{d:.1}", .{item.vote}) catch "") else "";
            components.metaLine(@src(), &.{ drama_pure.originLabel(o), item.year[0..item.year_len], vote });
        }

        // Overview — three relaxed lines; the episode list carries the rest.
        if (item.overview_len > 0) {
            var ov_buf: [512]u8 = undefined;
            const ov_font = dvui.themeGet().font_body.withLineHeight(theme.line_height.relaxed);
            var overview = dvui.textLayout(@src(), .{}, .{
                .background = false,
                .expand = .horizontal,
                .font = ov_font,
                .color_text = .{ .color = theme.colors.text_secondary },
                .padding = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = 0 },
                .max_size_content = .{ .w = 640, .h = ov_font.lineHeight() * 3 },
            });
            overview.addText(safeUtf8Buf(item.overview[0..item.overview_len], &ov_buf), .{});
            overview.deinit();
        }

        // Play button → universal resolver.
        {
            var actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .padding = .{ .x = 0, .y = theme.spacing.md, .w = 0, .h = 0 } });
            defer actions.deinit();
            const loading = state.app.drama.stream_loading.load(.acquire);
            if (components.heroButton(@src(), if (loading) icons.tvg.lucide.@"loader-circle" else icons.tvg.lucide.play, if (loading) "Finding stream…" else "Play", .primary, 0)) {
                if (!loading) playSelected();
            }
        }
    }

    renderEpisodes(item.id[0..item.id_len]);
}

/// Episode list for the open TVmaze title (S1 E03, title, air date). TMDB rows
/// have no episode source here, so nothing is drawn for them.
fn renderEpisodes(show_id: []const u8) void {
    if (!rowsAreTvmaze()) return;
    requestEpisodes(show_id);
    const st = episodeStatus(show_id);

    var section = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .padding = .{ .x = theme.spacing.xl, .y = theme.spacing.sm, .w = theme.spacing.xl, .h = 0 },
    });
    defer section.deinit();

    var hb: [48]u8 = undefined;
    const heading = if (std.mem.eql(u8, st.state, "ready"))
        (std.fmt.bufPrint(&hb, "Episodes ({d})", .{st.count}) catch "Episodes")
    else
        "Episodes";
    components.sectionHeader(heading);

    if (std.mem.eql(u8, st.state, "loading") or std.mem.eql(u8, st.state, "idle")) {
        _ = dvui.label(@src(), "Loading episodes…", .{}, .{ .color_text = .{ .color = theme.colors.text_secondary } });
        state.wakeUi();
        return;
    }
    if (std.mem.eql(u8, st.state, "failed")) {
        _ = dvui.label(@src(), "Could not load the episode list.", .{}, .{ .color_text = .{ .color = theme.colors.text_secondary } });
        if (components.actionButton(@src(), "Retry", .secondary, 48091)) requestEpisodes(show_id);
        return;
    }
    if (st.count == 0) {
        _ = dvui.label(@src(), "No episodes listed yet.", .{}, .{ .color_text = .{ .color = theme.colors.text_secondary } });
        return;
    }

    // Quiet typographic rows on the page surface — no boxed panel.
    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var i: usize = 0;
    while (i < st.count) : (i += 1) {
        const ep = episodeAt(show_id, i) orelse break;
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = i + 70000,
            .expand = .horizontal,
            .padding = .{ .x = 0, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
        });
        defer row.deinit();
        var lb: [24]u8 = undefined;
        _ = dvui.label(@src(), "{s}", .{tvmaze.episodeLabel(ep, &lb)}, .{ .id_extra = i + 70000, .color_text = .{ .color = theme.colors.text_tertiary }, .min_size_content = .{ .w = 70, .h = 0 }, .gravity_y = 0.5 });
        var nb: [100]u8 = undefined;
        _ = dvui.labelNoFmt(@src(), safeUtf8Buf(ep.name[0..ep.name_len], &nb), .{}, .{ .id_extra = i + 70000, .expand = .horizontal, .color_text = .{ .color = theme.colors.text_primary }, .gravity_y = 0.5 });
        if (ep.airdate_len > 0) _ = dvui.label(@src(), "{s}", .{ep.airdate[0..ep.airdate_len]}, .{ .id_extra = i + 70000, .color_text = .{ .color = theme.colors.text_tertiary }, .font = dvui.themeGet().font_body.withSize(theme.font_size.small), .gravity_y = 0.5 });
    }
}
