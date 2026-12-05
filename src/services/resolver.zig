const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const state = @import("../core/state.zig");
const theme = @import("../ui/theme.zig");
const c = @import("../core/c.zig");
const logs = @import("../core/logs.zig");

const alloc = @import("../core/alloc.zig").allocator;
const io_glob = @import("../core/io_global.zig");
const content_cache = @import("../core/content_cache.zig");
const ccp = @import("../core/content_cache_pure.zig");
const bounded_process = @import("../core/bounded_process.zig");
const lifecycle = @import("resolver_lifecycle_pure.zig");

// ══════════════════════════════════════════════════════════
// Universal Resolver — one query, every source, ranked
//
// Priority: Local Jellyfin > Stremio Addons > Torrents > Anime > YouTube
// Each backend runs in a thread, results merge into a unified list.
// ══════════════════════════════════════════════════════════

pub const search_view = @import("search_view_pure.zig");

pub const SourceType = enum {
    jellyfin, // Local library — fastest, already on disk
    stremio, // Addon streams — HTTP direct
    torrent, // Magnet links — needs download
    anime, // ani-cli streams — HTTP direct
    youtube, // yt-dlp streams — HTTP direct
    local, // user's own downloaded files in save_path — instant playback
    tmdb, // catalog entry (movie/show) — click to find sources
    comics, // readallcomics.com issues — open in the comics reader
    livetv, // an IPTV channel — HTTP direct (HLS)
    music, // a song — HTTP direct / yt-dlp
    radio, // a radio station stream — HTTP direct
    podcast, // a podcast show — opens the Podcasts tab on that feed
    plex, // connected Plex library — credential-free deep-link playback
    plugin, // trusted installed executable plugin
    novels, // work identity opens the built-in reader
    vndb, // visual novel metadata, not downloadable game content
    audiobooks, // connected Audiobookshelf item, opened through expanded audio metadata
    opds, // advertised catalog search, connection-bound reader identity
};

pub const ResolvedItem = struct {
    name: [256]u8 = std.mem.zeroes([256]u8),
    name_len: usize = 0,
    detail: [128]u8 = std.mem.zeroes([128]u8), // size, seeds, source addon, etc.
    detail_len: usize = 0,
    poster_url: [512]u8 = std.mem.zeroes([512]u8),
    poster_url_len: usize = 0,
    summary: [512]u8 = std.mem.zeroes([512]u8),
    summary_len: usize = 0,
    year: u16 = 0,
    backdrop_url: [512]u8 = std.mem.zeroes([512]u8),
    backdrop_url_len: usize = 0,
    rating: f32 = 0, // Provider rating out of ten; zero means unknown.
    catalog_rank: u16 = 0, // Provider relevance order within movie/show results; zero unknown.
    author: [160]u8 = std.mem.zeroes([160]u8),
    author_len: usize = 0,
    url: [8192]u8 = std.mem.zeroes([8192]u8), // magnet/http/jf item id
    transport: @import("stream_source_pure.zig").Source = .{},
    url_len: usize = 0,
    source: SourceType = .torrent,
    provider: search_view.Provider = .{},
    quality: u8 = 0, // 0=unknown, 1=480, 2=720, 3=1080, 4=4K
    seeds: u16 = 0,
    /// Payload size. Every torrent backend already reports this and every one of
    /// them threw it away, so the list could not show a size and
    /// `torrent_risk_pure.assess` was called with 0 — disabling its entire
    /// size-based arm (a "1080p BluRay" that is 4 MB is the classic scam, and
    /// nothing could see it). 0 means genuinely unknown.
    size_bytes: u64 = 0,
    /// Leechers. Seeds alone hide the difference between a dead torrent and a
    /// busy one; seeds/leech is the ratio people actually judge a swarm by.
    leech: u16 = 0,
    uploaded_ts: i64 = 0, // Provider upload time; unknown for unsupported sources.
    match_pct: u8 = 0, // 0-100% keyword match score for UI display
    score: u32 = 9999, // cached composite sort score (lower = better)
    is_nsfw: bool = false, // computed at insert from item name
    // For Jellyfin items
    jf_item_id: [64]u8 = std.mem.zeroes([64]u8),
    jf_item_id_len: usize = 0,
    // Per-request play hints. Some IPTV CDNs 403 without the channel's own
    // User-Agent/Referer, so a live channel reached from universal search has
    // to carry them the way the Live TV tab does — otherwise it plays from the
    // tab and fails from the omnibox. Empty for every other source.
    http_ua: [192]u8 = std.mem.zeroes([192]u8),
    http_ua_len: usize = 0,
    http_referrer: [160]u8 = std.mem.zeroes([160]u8),
    http_referrer_len: usize = 0,
    // Typed catalog identity. Populated only for `.tmdb`; it lets native and
    // web search open the same movie/show details without exposing a provider
    // API key or guessing from display text.
    catalog_id: i32 = 0,
    catalog_kind: [8]u8 = std.mem.zeroes([8]u8),
    catalog_kind_len: usize = 0,
    catalog_imdb: [16]u8 = std.mem.zeroes([16]u8),
    catalog_imdb_len: usize = 0,
    resume_position_secs: f32 = 0,
    duration_secs: f32 = 0,
    fallback_url: [2048]u8 = std.mem.zeroes([2048]u8),
    fallback_url_len: usize = 0,
    fallback_url_2: [2048]u8 = std.mem.zeroes([2048]u8),
    fallback_url_2_len: usize = 0,
    plugin_id: [64]u8 = std.mem.zeroes([64]u8),
    plugin_id_len: usize = 0,
    plugin_item_id: [128]u8 = std.mem.zeroes([128]u8),
    plugin_item_id_len: usize = 0,
    plugin_episodes: u16 = 0,
    preference_query: [256]u8 = @splat(0),
    preference_query_len: usize = 0,
    preferred: bool = false,
    opds_entry: @import("opds_pure.zig").OpdsEntry = .{},
    opds_connection_identity: u64 = 0,
};

// Shared result buffer. The cap is a hard ceiling on a single search wave —
// with the audio/live verticals fanning out alongside video, 64 starved the
// late finishers, so it is sized to give every source room to land.
pub const content = @import("search_content_pure.zig");
pub const MAX_RESULTS: usize = content.MAX_ROWS;
pub var results: [MAX_RESULTS]ResolvedItem = std.mem.zeroes([MAX_RESULTS]ResolvedItem);
pub var result_count: usize = 0;
pub var results_mutex = @import("../core/sync.zig").Mutex{};
var results_revision: u64 = 1;

// Encrypted-content-cache SWR state. When a query's results are seeded from
// the on-disk cache (instant, no empty view), `results_from_cache` is true; the
// first live result of the fresh wave then replaces the placeholder (see
// pushResult). Guarded by results_mutex. Reserve enough for every bounded
// result field, including descriptions, cover URLs and playback fallbacks.
var results_from_cache: bool = false;
const SEARCH_BLOB_CAP: usize = MAX_RESULTS * @sizeOf(ResolvedItem);
const SEARCH_TTL_S: i64 = @import("browse_cache.zig").TTL_S;

// Search state — shared across 7 worker threads + UI; access via atomics.
pub var is_resolving = std.atomic.Value(bool).init(false);
pub var resolver_query: [256]u8 = std.mem.zeroes([256]u8);
pub var resolver_query_len: usize = 0;
pub var resolver_intent: [32]u8 = std.mem.zeroes([32]u8);
pub var resolver_intent_len: usize = 0;

// Per-source status — atomics; load with .acquire, store with .release.
pub var status_jf = std.atomic.Value(SourceStatus).init(.idle);
pub var status_stremio = std.atomic.Value(SourceStatus).init(.idle);
pub var status_torrent = std.atomic.Value(SourceStatus).init(.idle);
pub var status_anime = std.atomic.Value(SourceStatus).init(.idle);
pub var status_yt = std.atomic.Value(SourceStatus).init(.idle);
pub var status_yts = std.atomic.Value(SourceStatus).init(.idle);
pub var status_local = std.atomic.Value(SourceStatus).init(.idle);
pub var status_rss = std.atomic.Value(SourceStatus).init(.idle);
pub var status_comics = std.atomic.Value(SourceStatus).init(.idle);
pub var status_torznab = std.atomic.Value(SourceStatus).init(.idle);
pub var status_eztv = std.atomic.Value(SourceStatus).init(.idle);
pub var status_archive = std.atomic.Value(SourceStatus).init(.idle);
pub var status_nasa = std.atomic.Value(SourceStatus).init(.idle);
pub var status_commons = std.atomic.Value(SourceStatus).init(.idle);
pub var status_livetv = std.atomic.Value(SourceStatus).init(.idle);
pub var status_music = std.atomic.Value(SourceStatus).init(.idle);
pub var status_radio = std.atomic.Value(SourceStatus).init(.idle);
pub var status_podcast = std.atomic.Value(SourceStatus).init(.idle);
pub var status_anime_catalog = std.atomic.Value(SourceStatus).init(.idle);
pub var status_manga_catalog = std.atomic.Value(SourceStatus).init(.idle);
pub var status_public_books = std.atomic.Value(SourceStatus).init(.idle);
pub var status_catalog = std.atomic.Value(SourceStatus).init(.idle);
pub var status_plex = std.atomic.Value(SourceStatus).init(.idle);
pub var status_plugins = std.atomic.Value(SourceStatus).init(.idle);
pub var status_novels = std.atomic.Value(SourceStatus).init(.idle);
pub var status_novel_archive = std.atomic.Value(SourceStatus).init(.idle);
pub var status_vndb = std.atomic.Value(SourceStatus).init(.idle);
pub var status_opds = std.atomic.Value(SourceStatus).init(.idle);
pub var status_audiobooks = std.atomic.Value(SourceStatus).init(.idle);

// Explicit u8 backing so std.atomic.Value(SourceStatus) is byte-atomic. The
// richer terminal values make an empty source distinguishable from a network,
// parse, timeout, configuration, or partial failure.
pub const SourceStatus = lifecycle.SourceStatus;
pub const combineSourceStatuses = lifecycle.combineSources;
pub const combineManySourceStatuses = lifecycle.combineMany;
pub const sourceStatusIsFailure = lifecycle.isFailure;

/// UI source filter — one bit per Search-toolbar pill. Disabled sources are
/// not spawned by resolve() (their status reads .idle) and their result
/// groups are hidden. A mask of 0 is treated as "everything on" so the user
/// can never filter themselves into a permanently empty search.
pub const SourceBit = enum(u4) { local, torrent, jellyfin, youtube, anime, comics, stremio, rss, livetv, music, radio, podcast, novels, vndb, audiobooks, opds };
/// Every declared bit set. Kept in sync with SourceBit at comptime so adding a
/// vertical can't silently leave its pill off (or make `all on` mis-detect).
pub const ALL_SOURCE_BITS: u16 = @intCast((@as(u32, 1) << @typeInfo(SourceBit).@"enum".field_names.len) - 1);
pub var source_mask: std.atomic.Value(u16) = std.atomic.Value(u16).init(ALL_SOURCE_BITS);
const CacheScope = struct { mask: u16 = ALL_SOURCE_BITS, fingerprint: u64 = 0 };
var resolver_cache_scope: CacheScope = .{}; // lifecycle_mutex
fn currentCacheScope() CacheScope {
    const mask = source_mask.load(.acquire);
    return .{ .mask = if (mask == 0) ALL_SOURCE_BITS else mask, .fingerprint = @import("../core/source_config.zig").fingerprint() };
}

pub fn sourceOn(bit: SourceBit) bool {
    const m = source_mask.load(.acquire);
    if (m & ALL_SOURCE_BITS == 0) return true; // empty mask = all on
    return (m >> @backingInt(bit)) & 1 == 1;
}

pub fn toggleSource(bit: SourceBit) void {
    _ = source_mask.fetchXor(@as(u16, 1) << @backingInt(bit), .acq_rel);
}

/// Atomic accessor for is_resolving (UI reads, workers clear via checkAllDone).
pub fn isResolving() bool {
    return is_resolving.load(.acquire);
}

/// Re-sort the current results in place (UI-driven). mode: 0=relevance (score),
/// 1=quality (desc), 2=seeds (desc). Held under the results lock.
pub fn sortResultsBy(mode: usize) void {
    results_mutex.lock();
    defer results_mutex.unlock();
    const Ctx = struct {
        m: usize,
        fn lt(ctx: @This(), a: ResolvedItem, b: ResolvedItem) bool {
            return switch (ctx.m) {
                1 => a.quality > b.quality,
                2 => a.seeds > b.seeds,
                else => a.score < b.score,
            };
        }
    };
    std.sort.insertion(ResolvedItem, results[0..result_count], Ctx{ .m = mode }, Ctx.lt);
    results_revision +%= 1;
}

/// Reset the universal-result list under the results lock so a concurrent
/// worker insert can't race the UI clear-button.
pub fn clearResults() void {
    lifecycle_mutex.lock();
    defer lifecycle_mutex.unlock();
    cancelLocked();
    active_movie = null;
    results_mutex.lock();
    defer results_mutex.unlock();
    result_count = 0;
    results_from_cache = false;
    resolver_query_len = 0;
    resolver_intent_len = 0;
    @memset(&resolver_query, 0);
    @memset(&resolver_intent, 0);
    results_revision +%= 1;
}

/// Snapshot the streamed result count without racing a worker insertion.
/// Callers that need rows as well as the count must still hold `results_mutex`
/// across the complete traversal.
pub fn resultCount() usize {
    results_mutex.lock();
    defer results_mutex.unlock();
    return result_count;
}

/// Normalize a search query for torrent compatibility:
/// - "season 2 episode 5" → "S02E05"
/// - "ep 3" → "E03"
/// - "s2 e5" → "S02E05" (already short form)
fn normalizeQuery(raw: []const u8, buf: *[256]u8) []const u8 {
    // Lowercase copy for pattern matching
    var lower: [256]u8 = undefined;
    const rlen = @min(raw.len, 255);
    for (0..rlen) |i| lower[i] = std.ascii.toLower(raw[i]);
    const src = lower[0..rlen];

    var out: usize = 0;
    var i: usize = 0;

    while (i < rlen) {
        // Check for "season X" pattern
        if (i + 7 <= rlen and std.mem.eql(u8, src[i .. i + 7], "season ")) {
            const num_start = i + 7;
            var num_end = num_start;
            while (num_end < rlen and std.ascii.isDigit(src[num_end])) num_end += 1;
            if (num_end > num_start) {
                buf[out] = 'S';
                out += 1;
                // Zero-pad to 2 digits
                const num = src[num_start..num_end];
                if (num.len == 1) {
                    buf[out] = '0';
                    out += 1;
                }
                for (num) |ch| {
                    if (out < 255) {
                        buf[out] = ch;
                        out += 1;
                    }
                }
                i = num_end;
                // Check for "episode Y" immediately after
                while (i < rlen and src[i] == ' ') i += 1;
                if (i + 8 <= rlen and std.mem.eql(u8, src[i .. i + 8], "episode ")) {
                    const ep_start = i + 8;
                    var ep_end = ep_start;
                    while (ep_end < rlen and std.ascii.isDigit(src[ep_end])) ep_end += 1;
                    if (ep_end > ep_start) {
                        buf[out] = 'E';
                        out += 1;
                        const ep_num = src[ep_start..ep_end];
                        if (ep_num.len == 1) {
                            buf[out] = '0';
                            out += 1;
                        }
                        for (ep_num) |ch| {
                            if (out < 255) {
                                buf[out] = ch;
                                out += 1;
                            }
                        }
                        i = ep_end;
                    }
                } else if (i + 3 <= rlen and std.mem.eql(u8, src[i .. i + 3], "ep ")) {
                    const ep_start = i + 3;
                    var ep_end = ep_start;
                    while (ep_end < rlen and std.ascii.isDigit(src[ep_end])) ep_end += 1;
                    if (ep_end > ep_start) {
                        buf[out] = 'E';
                        out += 1;
                        const ep_num = src[ep_start..ep_end];
                        if (ep_num.len == 1) {
                            buf[out] = '0';
                            out += 1;
                        }
                        for (ep_num) |ch| {
                            if (out < 255) {
                                buf[out] = ch;
                                out += 1;
                            }
                        }
                        i = ep_end;
                    }
                }
                continue;
            }
        }
        // Check for standalone "episode X" or "ep X"
        if (i + 8 <= rlen and std.mem.eql(u8, src[i .. i + 8], "episode ")) {
            const ep_start = i + 8;
            var ep_end = ep_start;
            while (ep_end < rlen and std.ascii.isDigit(src[ep_end])) ep_end += 1;
            if (ep_end > ep_start) {
                buf[out] = 'E';
                out += 1;
                const ep_num = src[ep_start..ep_end];
                if (ep_num.len == 1) {
                    buf[out] = '0';
                    out += 1;
                }
                for (ep_num) |ch| {
                    if (out < 255) {
                        buf[out] = ch;
                        out += 1;
                    }
                }
                i = ep_end;
                continue;
            }
        }
        if (i + 3 <= rlen and std.mem.eql(u8, src[i .. i + 3], "ep ")) {
            const ep_start = i + 3;
            var ep_end = ep_start;
            while (ep_end < rlen and std.ascii.isDigit(src[ep_end])) ep_end += 1;
            if (ep_end > ep_start and ep_end - ep_start <= 3) {
                buf[out] = 'E';
                out += 1;
                const ep_num = src[ep_start..ep_end];
                if (ep_num.len == 1) {
                    buf[out] = '0';
                    out += 1;
                }
                for (ep_num) |ch| {
                    if (out < 255) {
                        buf[out] = ch;
                        out += 1;
                    }
                }
                i = ep_end;
                continue;
            }
        }
        // Default: copy character
        if (out < 255) {
            buf[out] = src[i];
            out += 1;
        }
        i += 1;
    }
    return buf[0..out];
}

/// Main entry: fire all backends in parallel
fn currentIntent() []const u8 {
    if (thread_sink) |sink| return sink.intent;
    return resolver_intent[0..resolver_intent_len];
}

pub fn resolve(query: []const u8, intent: []const u8) void {
    _ = resolveTracked(query, intent);
}

/// Start a live resolve and return the generation that exclusively owns its
/// result stream. Playback auto-pickers must retain this token so a later user
/// search can supersede them without letting them consume unrelated rows.
pub fn resolveTracked(query: []const u8, intent: []const u8) u32 {
    return resolveScoped(query, intent, .all);
}
const SearchScope = @import("search_scope_pure.zig").Scope;
var active_scope: SearchScope = .all; // guarded by lifecycle_mutex
pub fn resolveScoped(query: []const u8, intent: []const u8, scope: SearchScope) u32 {
    return startResolve(query, intent, scope, null);
}

// Owned under lifecycle_mutex. Workers publish only to their own generation.
var active_movie: ?state.TmdbItem = null;
var movie_cancelled = false;

pub fn resolveMovie(movie: *const state.TmdbItem) void {
    _ = startResolve(movie.title[0..movie.title_len], "movie", .movies_tv, movie);
}

fn startResolve(query: []const u8, intent: []const u8, scope: SearchScope, movie: ?*const state.TmdbItem) u32 {
    if (query.len == 0 and !std.mem.eql(u8, intent, "connected")) return run_gen.load(.acquire);
    // A run transition and every live worker publication share this lock. A
    // generation check without the lock has a TOCTOU window: an old worker can
    // validate, the next run can clear/reset, and then the old worker can write
    // into the new run. The lock makes generation + globals one transaction.
    lifecycle_mutex.lock();
    // Supersede, don't drop: the old `is_resolving` early-return silently ate
    // every Enter/search-icon press while ANY slow source was still draining
    // (nova2 fans out to 20+ engines and can run a minute) — fast sources had
    // long since painted results, so the search looked idle but dead. Bumping
    // the generation orphans the in-flight wave: its pushResult calls no-op
    // (worker_gen mismatch) while this wave's workers own the fresh statuses.
    const this_run = run_gen.fetchAdd(1, .acq_rel) +% 1;
    resolver_cache_scope = currentCacheScope();
    active_scope = scope;
    active_movie = if (movie) |m| m.* else null;
    if (active_movie) |*m| {
        m.poster_tex = null;
        m.poster_pixels = null;
    }
    movie_cancelled = false;

    // Save query — normalize "season X episode Y" → "SXXEYY"
    var norm_buf: [256]u8 = undefined;
    const normalized = normalizeQuery(query, &norm_buf);
    const qlen = @min(normalized.len, 255);
    @memcpy(resolver_query[0..qlen], normalized[0..qlen]);
    resolver_query_len = qlen;
    {
        var qlog: [320]u8 = undefined;
        const m = std.fmt.bufPrint(&qlog, "query='{s}' intent='{s}'", .{ normalized, intent }) catch "query";
        logs.pushLog("info", "resolver", m, false);
    }

    // Save intent (e.g. "show", "movie", "auto")
    const ilen = @min(intent.len, 31);
    @memcpy(resolver_intent[0..ilen], intent[0..ilen]);
    resolver_intent_len = ilen;

    // Clear results
    results_mutex.lock();
    result_count = 0;
    results_revision +%= 1;
    results_from_cache = false;
    results_mutex.unlock();

    // SWR: seed from the encrypted on-disk cache so the view paints INSTANTLY
    // (never blank) while the workers below revalidate. The first live result
    // replaces this placeholder (see pushResult).
    if (qlen > 0 and scope == .all) populateFromCache(normalized);

    is_resolving.store(true, .release);
    // IMPORTANT: Set ALL to their final pre-spawn state BEFORE spawning any
    // thread. Otherwise a fast-finishing thread (e.g. no Jellyfin) calls
    // checkAllDone() before others start → premature is_resolving=false.
    // Sources the user filtered out (source_mask) sit at .idle and are never
    // spawned; checkAllDone treats .idle as complete.
    const Pre = struct {
        fn set(st: *std.atomic.Value(SourceStatus), bit: SourceBit) void {
            const connected_source = bit == .jellyfin or bit == .audiobooks or bit == .opds or bit == .music;
            st.store(if (sourceOn(bit) and active_scope.allowsBackend(@tagName(bit)) and (resolver_query_len > 0 or connected_source)) .searching else .idle, .release);
        }
    };
    Pre.set(&status_jf, .jellyfin);
    Pre.set(&status_stremio, .stremio);
    Pre.set(&status_torrent, .torrent);
    Pre.set(&status_anime, .anime);
    Pre.set(&status_yt, .youtube);
    Pre.set(&status_yts, .torrent);
    Pre.set(&status_local, .local);
    Pre.set(&status_rss, .rss);
    Pre.set(&status_comics, .comics);
    Pre.set(&status_torznab, .torrent); // generic Torznab/Prowlarr — a torrent source
    Pre.set(&status_eztv, .torrent); // EZTV JSON API — a torrent source
    Pre.set(&status_archive, .stremio); // Internet Archive — legal HTTP-direct streams (rides the Stremio pill)
    Pre.set(&status_nasa, .stremio); // NASA image/video library — legal HTTP-direct, rides the Stremio pill
    Pre.set(&status_commons, .stremio); // Wikimedia Commons — legal HTTP-direct, rides the Stremio pill
    Pre.set(&status_livetv, .livetv);
    Pre.set(&status_music, .music);
    Pre.set(&status_radio, .radio);
    Pre.set(&status_podcast, .podcast);
    Pre.set(&status_novels, .novels);
    Pre.set(&status_novel_archive, .novels);
    Pre.set(&status_anime_catalog, .anime);
    Pre.set(&status_manga_catalog, .comics);
    Pre.set(&status_public_books, .novels);
    Pre.set(&status_vndb, .vndb);
    Pre.set(&status_audiobooks, .audiobooks);
    Pre.set(&status_opds, .opds);
    status_catalog.store(if (qlen > 0 and scope.allowsBackend("tmdb")) .searching else .idle, .release);
    status_plex.store(if (scope.allowsBackend("plex")) .searching else .idle, .release);
    status_plugins.store(if (qlen > 0 and scope.allowsBackend("plugin")) .searching else .idle, .release);

    if (movie != null) {
        // The poster supplies the catalog identity. Only ask for film sources.
        for ([_]*std.atomic.Value(SourceStatus){ &status_catalog, &status_nasa, &status_commons, &status_eztv }) |status| status.store(.idle, .release);
    }

    // Fire every backend in parallel through the process-owned supervisor.
    // Superseded waves may overlap briefly, so the global admission cap also
    // prevents rapid searches from growing native threads without bound.
    const Spawn = struct {
        // Wrapper stamps the worker thread's generation (threadlocal) before
        // running the backend, so pushResult can drop pushes from a superseded
        // wave. Query still travels BY VALUE through the spawn tuple.
        fn go(comptime f: anytype, st: *std.atomic.Value(SourceStatus)) void {
            if (st.load(.acquire) != .searching) return;
            const run_id = run_gen.load(.acquire);
            const Wrap = struct {
                fn run(wq: [256]u8, wqlen: usize, wg: u32) void {
                    worker_gen = wg;
                    worker_reported = .done;
                    worker_produced = false;
                    f(wq, wqlen);
                }
            };
            @import("../core/workers.zig").spawn(Wrap.run, .{ resolver_query, resolver_query_len, run_id }) catch {
                // resolve() owns lifecycle_mutex here, so this failure belongs
                // to the run being initialized and cannot race a successor.
                st.store(.unavailable, .release);
            };
        }
    };
    if (sourceOn(.local)) Spawn.go(resolveLocalFiles, &status_local); // instant — already on disk
    if (sourceOn(.anime)) Spawn.go(resolveAnimeCatalog, &status_anime_catalog);
    if (sourceOn(.comics)) Spawn.go(resolveMangaCatalog, &status_manga_catalog);
    if (sourceOn(.novels)) Spawn.go(resolvePublicBooks, &status_public_books);
    Spawn.go(resolveCatalog, &status_catalog); // typed movie/show metadata, always available keylessly
    Spawn.go(resolvePlex, &status_plex); // connected personal library; unavailable is immediate
    Spawn.go(resolveInstalledPlugins, &status_plugins); // trusted executable content plugins
    if (sourceOn(.rss)) Spawn.go(resolveRss, &status_rss); // already-fetched magnets matching query
    if (sourceOn(.jellyfin)) Spawn.go(resolveJellyfin, &status_jf);
    // 1337x is covered by nova2's one337x.py engine (spawned above with "all").
    // A second, native 1337x scraper used to be spawned here; it read source id
    // "1337x" while the installed file is one337x.json, so it never once ran.
    // Repointing it would have scraped 1337x twice per search — and it was not
    // even a fast path: one detail-page fetch per result at 1 req/sec.
    if (sourceOn(.torrent)) Spawn.go(resolveTorrentsNova2, &status_torrent);
    if (sourceOn(.torrent)) Spawn.go(resolveYts, &status_yts);
    if (sourceOn(.torrent)) Spawn.go(resolveTorznab, &status_torznab); // self-hosted Prowlarr/Jackett — inert w/o marker
    if (sourceOn(.torrent)) Spawn.go(resolveEztv, &status_eztv); // EZTV JSON API — inert w/o the eztv source installed
    if (sourceOn(.anime)) Spawn.go(resolveAnime, &status_anime);
    if (sourceOn(.youtube)) Spawn.go(resolveYouTube, &status_yt);
    if (sourceOn(.comics)) Spawn.go(resolveComics, &status_comics); // readallcomics.com HTML scrape
    if (sourceOn(.stremio)) Spawn.go(resolveStremio, &status_stremio); // needs IMDB id — TMDB then addons
    if (sourceOn(.stremio)) Spawn.go(resolveArchive, &status_archive); // archive.org public-domain — legal, default-on
    if (sourceOn(.stremio)) Spawn.go(resolveNasa, &status_nasa); // NASA library — legal HTTP-direct, default-on
    if (sourceOn(.stremio)) Spawn.go(resolveCommons, &status_commons); // Wikimedia Commons — legal HTTP-direct, default-on
    // Audio / live verticals — these used to be reachable only from their own
    // tab, so a universal search silently missed every song, station
    // and podcast the app can play.
    if (sourceOn(.livetv)) Spawn.go(resolveLiveTv, &status_livetv);
    if (sourceOn(.music)) Spawn.go(resolveMusic, &status_music);
    if (sourceOn(.radio)) Spawn.go(resolveRadio, &status_radio);
    if (sourceOn(.podcast)) Spawn.go(resolvePodcasts, &status_podcast);
    if (sourceOn(.novels)) Spawn.go(resolveWikiNovels, &status_novels);
    if (sourceOn(.novels)) Spawn.go(resolveArchiveNovels, &status_novel_archive);
    if (sourceOn(.vndb)) Spawn.go(resolveVisualNovels, &status_vndb);
    if (sourceOn(.audiobooks)) Spawn.go(resolveAudiobooks, &status_audiobooks);
    if (sourceOn(.opds)) Spawn.go(resolveOpds, &status_opds);

    // If filtering left nothing to spawn, close the resolve immediately —
    // no worker exists to call checkAllDone().
    checkAllDoneLocked(this_run);
    lifecycle_mutex.unlock();
    return this_run;
}

pub fn generationIsCurrent(generation: u32) bool {
    return run_gen.load(.acquire) == generation;
}

/// Monotonic search generation. Each worker thread carries the generation it
/// was spawned under (threadlocal, set by Spawn's wrapper); a new resolve()
/// bumps it, so superseded workers publish nothing and just wind down.
var run_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
threadlocal var worker_gen: u32 = 0;
/// Public provider requests stop as soon as their owning search wave is superseded.
fn workerCancellation() ?@import("../core/bounded_process.zig").CancelEpoch {
    if (thread_sink) |sink| return sink.cancel;
    return .{ .epoch32 = .{ .value = &run_gen, .expected = worker_gen } };
}
threadlocal var worker_reported: SourceStatus = .done;
threadlocal var worker_produced: bool = false;
var lifecycle_mutex = @import("../core/sync.zig").Mutex{};

/// Lock the result set only while it still belongs to `generation`.
/// The lifecycle lock prevents a successor resolve from replacing the rows
/// while a consumer copies them.
pub fn lockResultsForGeneration(generation: u32) bool {
    lifecycle_mutex.lock();
    if (run_gen.load(.acquire) != generation) {
        lifecycle_mutex.unlock();
        return false;
    }
    results_mutex.lock();
    return true;
}

pub fn unlockResultsForGeneration() void {
    results_mutex.unlock();
    lifecycle_mutex.unlock();
}

/// Remote clients receive opaque identities, never local paths, magnets, or
/// expiring signed URLs. The fixed FIFO transfers a validated result copy back
/// to the UI thread, where all player/navigation mutations already belong.
pub const RemoteActionKind = enum { play, queue, prefer, clear_preference };
pub const RemoteActionResult = enum { accepted, stale, not_found, full };
const REMOTE_ACTION_CAP: usize = 8;
const RemoteAction = struct {
    kind: RemoteActionKind = .play,
    item: ResolvedItem = .{},
};
var remote_actions: [REMOTE_ACTION_CAP]RemoteAction = @as([REMOTE_ACTION_CAP]RemoteAction, @splat(.{}));
var remote_action_head: usize = 0;
var remote_action_count: usize = 0;
var remote_action_mutex = @import("../core/sync.zig").Mutex{};

/// Freeze the run identity and its rows as one snapshot. A generation read
/// outside lifecycle_mutex can pair a successor generation with predecessor
/// rows while resolve() is waiting to clear them.
pub fn lockRemoteSnapshot() u32 {
    lifecycle_mutex.lock();
    results_mutex.lock();
    return run_gen.load(.acquire);
}

pub fn unlockRemoteSnapshot() void {
    results_mutex.unlock();
    lifecycle_mutex.unlock();
}

pub fn actionKey(item: *const ResolvedItem) u64 {
    var hash = std.hash.Wyhash.init(0x6f70_616c_7365_6172);
    const source_byte = [_]u8{@intCast(@backingInt(item.source))};
    hash.update(&source_byte);
    if (item.source == .plugin and item.plugin_id_len > 0) {
        hash.update(item.plugin_id[0..item.plugin_id_len]);
        hash.update(item.plugin_item_id[0..item.plugin_item_id_len]);
    } else if (item.source == .tmdb and item.catalog_id != 0) {
        hash.update(std.mem.asBytes(&item.catalog_id));
        hash.update(item.catalog_kind[0..item.catalog_kind_len]);
        hash.update(item.catalog_imdb[0..item.catalog_imdb_len]);
    } else if (item.jf_item_id_len > 0) {
        hash.update(item.jf_item_id[0..item.jf_item_id_len]);
    } else if (item.url_len > 0) {
        hash.update(item.url[0..item.url_len]);
    } else {
        hash.update(item.name[0..item.name_len]);
    }
    hash.update(item.transport.user_agent[0..item.transport.user_agent_len]);
    hash.update(item.transport.header_fields[0..item.transport.header_fields_len]);
    const key = hash.final();
    return if (key == 0) 1 else key;
}

pub const MovieProgress = struct {
    checked: usize = 0,
    total: usize = 0,
    partial: bool = false,
    cancelled: bool = false,
};

pub const SearchSnapshot = struct {
    movie: ?state.TmdbItem = null,
    movie_progress: MovieProgress = .{},
    changed: bool,
    count: usize,
    generation: u32,
    revision: u64,
    query: [256]u8 = @splat(0),
    query_len: usize = 0,
    loading: bool,
};

pub fn copySearchSnapshot(out: []ResolvedItem, known_revision: u64) SearchSnapshot {
    const generation = lockRemoteSnapshot();
    defer unlockRemoteSnapshot();
    var snapshot: SearchSnapshot = .{
        .changed = known_revision != results_revision,
        .count = @min(result_count, out.len),
        .generation = generation,
        .revision = results_revision,
        .loading = is_resolving.load(.acquire),
    };
    snapshot.movie = active_movie;
    snapshot.movie_progress.cancelled = movie_cancelled;
    if (active_movie != null) {
        for ([_]*std.atomic.Value(SourceStatus){ &status_local, &status_jf, &status_plex, &status_stremio, &status_yts, &status_torrent, &status_torznab, &status_plugins, &status_archive }) |status| {
            const outcome = status.load(.acquire);
            if (outcome == .idle) continue;
            snapshot.movie_progress.total += 1;
            if (outcome != .searching) snapshot.movie_progress.checked += 1;
            if (sourceStatusIsFailure(outcome)) snapshot.movie_progress.partial = true;
        }
    }
    snapshot.query_len = @min(resolver_query_len, snapshot.query.len);
    @memcpy(snapshot.query[0..snapshot.query_len], resolver_query[0..snapshot.query_len]);
    if (snapshot.changed) @memcpy(out[0..snapshot.count], results[0..snapshot.count]);
    return snapshot;
}

pub fn searchView(item: *const ResolvedItem) search_view.Item {
    const source: search_view.Source = @fromBackingInt(@intCast(@backingInt(item.source)));
    const url = item.url[0..@min(item.url_len, item.url.len)];
    const torrent = item.source == .torrent or std.mem.startsWith(u8, url, "magnet:?");
    const playable = !torrent and switch (item.source) {
        .tmdb, .anime, .podcast, .vndb, .comics, .novels, .opds => false,
        .local => search_view.localPlayable(url),
        .jellyfin => item.jf_item_id_len > 0 and !std.ascii.eqlIgnoreCase(item.catalog_kind[0..item.catalog_kind_len], "series"),
        .plugin => std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://") or (item.plugin_id_len > 0 and item.plugin_item_id_len > 0),
        else => url.len > 0,
    };
    return .{
        .kind = if (item.source == .local) search_view.localKind(url, item.catalog_kind[0..item.catalog_kind_len]) else search_view.kindFor(source, item.catalog_kind[0..@min(item.catalog_kind_len, item.catalog_kind.len)]),
        .source = source,
        .provider = if (item.provider.len > 0) item.provider else search_view.Provider.init(@tagName(item.source)),
        .playable = playable,
        .torrent = torrent,
        .library = switch (item.source) {
            .local, .jellyfin, .plex, .audiobooks, .opds => true,
            .music => std.mem.startsWith(u8, url, "opal://music/"),
            else => false,
        },
        .quality = item.quality,
        .seeds = item.seeds,
        .leech = item.leech,
        .size_bytes = item.size_bytes,
        .score = @import("source_preference_pure.zig").rankedScore(item.score, item.preferred),
        .key = actionKey(item),
    };
}

/// Queue playback currently carries only a URL, so header-gated live streams,
/// catalog/navigation rows, and torrent detail pages are deliberately excluded.
/// Safe magnets retain the torrent queue workflow.
/// This keeps the web Queue button honest until those identities become typed.
/// The shared media/action identity for one row (media_identity_pure). Native
/// search and the remote JSON API both render actions from this card, so the
/// two can never offer different verbs or targets for the same result.
pub fn identityCard(item: *const ResolvedItem) @import("media_identity_pure.zig").Card {
    const mi = @import("media_identity_pure.zig");
    var identity = content.mediaIdentity(item);
    if (!identity.ids.any()) identity.local = actionKey(item);
    const primary = mi.primaryFor(@tagName(item.source));
    return .{
        .identity = identity,
        .primary = primary,
        // Search transport is private: the browser never receives a direct URL
        // for a search row, so `here` stays `none` and the host is the target.
        .targets = .{ .opal = primary == .play_on_opal, .queue = isRemoteQueueable(item) },
        .progress = mi.progressFrom(item.resume_position_secs, item.duration_secs, false),
    };
}

pub fn isRemoteQueueable(item: *const ResolvedItem) bool {
    const url = item.url[0..item.url_len];
    if (item.transport.header_fields_len > 0 or item.transport.user_agent_len > 0 or url.len > 2047) return false;
    return switch (item.source) {
        .torrent => search_view.torrentQueueable(url, item.name[0..@min(item.name_len, item.name.len)], item.size_bytes),
        .youtube, .local, .music, .radio => url.len > 0,
        .stremio => std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://"),
        else => false,
    };
}

/// `pick` selects a folded source (see sourceCount/withSource); the others stay
/// as fallbacks. 0 is the row's own primary and always valid.
pub fn requestRemoteAction(generation: u32, key: u64, kind: RemoteActionKind, pick: usize) RemoteActionResult {
    var found: ?ResolvedItem = null;
    lifecycle_mutex.lock();
    if (generation != run_gen.load(.acquire)) {
        lifecycle_mutex.unlock();
        return .stale;
    }
    results_mutex.lock();
    for (results[0..result_count]) |item| {
        if (actionKey(&item) != key) continue;
        if ((kind == .queue and !isRemoteQueueable(&item)) or (pick > 0 and pick >= sourceCount(&item))) {
            results_mutex.unlock();
            lifecycle_mutex.unlock();
            return .not_found;
        }
        found = if (pick > 0) withSource(&item, pick) else item;
        break;
    }
    results_mutex.unlock();
    lifecycle_mutex.unlock();

    const item = found orelse return .not_found;
    if (kind == .queue) {
        if (!isRemoteQueueable(&item)) return .not_found;
        const title = @import("../core/text.zig").safeUtf8(item.name[0..@min(item.name_len, 255)]);
        return if (@import("queue.zig").enqueueRemote(item.url[0..item.url_len], title, @tagName(item.source))) .accepted else .full;
    }
    remote_action_mutex.lock();
    defer remote_action_mutex.unlock();
    if (remote_action_count >= REMOTE_ACTION_CAP) return .full;
    remote_actions[(remote_action_head + remote_action_count) % REMOTE_ACTION_CAP] = .{
        .kind = kind,
        .item = item,
    };
    remote_action_count += 1;
    state.wakeUi();
    return .accepted;
}

/// Drain at most one command per frame so a burst of remote clicks cannot turn
/// one UI frame into an unbounded chain of player/navigation work.
pub fn drainRemoteAction() void {
    var action: RemoteAction = undefined;
    remote_action_mutex.lock();
    if (remote_action_count == 0) {
        remote_action_mutex.unlock();
        return;
    }
    action = remote_actions[remote_action_head];
    remote_action_head = (remote_action_head + 1) % REMOTE_ACTION_CAP;
    remote_action_count -= 1;
    remote_action_mutex.unlock();

    switch (action.kind) {
        .play => {
            @import("../player/player.zig").openTriggerNow();
            playResolvedItem(&action.item);
        },
        .prefer => rememberProvider(&action.item, true),
        .clear_preference => rememberProvider(&action.item, false),
        .queue => unreachable, // Queued before the HTTP response.
    }
}

/// Supersede every live resolver wave. Bounded subprocess guards observe the
/// generation change and terminate their process trees; native HTTP workers
/// observe the global workers.isQuitting() token during app shutdown.
pub fn cancel() void {
    lifecycle_mutex.lock();
    defer lifecycle_mutex.unlock();
    cancelLocked();
}

/// Admission and invalidation share the lifecycle mutex with worker publish.
/// Remote cancellation binds to the visible wave and cannot stop a successor.
pub fn cancelExpected(expected: u32) bool {
    lifecycle_mutex.lock();
    defer lifecycle_mutex.unlock();
    if (run_gen.load(.acquire) != expected) return false;
    cancelLocked();
    return true;
}

fn cancelLocked() void {
    movie_cancelled = active_movie != null;
    _ = run_gen.fetchAdd(1, .acq_rel);
    is_resolving.store(false, .release);
    resetSearchingStatuses();
    state.wakeUi();
}

fn resetSearchingStatuses() void {
    const statuses = [_]*std.atomic.Value(SourceStatus){
        &status_jf,
        &status_stremio,
        &status_torrent,
        &status_anime,
        &status_yt,
        &status_yts,
        &status_local,
        &status_rss,
        &status_comics,
        &status_torznab,
        &status_eztv,
        &status_archive,
        &status_nasa,
        &status_commons,
        &status_livetv,
        &status_music,
        &status_radio,
        &status_podcast,
        &status_anime_catalog,
        &status_manga_catalog,
        &status_public_books,
        &status_catalog,
        &status_plex,
        &status_plugins,
        &status_novels,
        &status_novel_archive,
        &status_vndb,
        &status_opds,
        &status_audiobooks,
    };
    for (statuses) |status| {
        if (status.load(.acquire) == .searching) status.store(.idle, .release);
    }
}

/// Backends call this before returning from a known failure/configuration path.
/// Multiple events keep the most informative reason; successful publication is
/// observed separately by pushResult and turns a later failure into `.partial`.
fn noteWorkerOutcome(outcome: SourceStatus) void {
    worker_reported = lifecycle.mergeReported(worker_reported, outcome);
}

/// Where a backend's results land.
///
/// Every backend calls `pushResult`, which wrote straight into the global
/// `results` array. That is what made a background warm impossible: filling the
/// cache for a title the user is likely to watch next would have overwritten the
/// list they were looking at. A sink makes the destination a property of the
/// WORKER rather than of the module.
///
/// The live sink is still the globals the UI renders — `results`,
/// `result_count`, `results_from_cache` — so the search path is unchanged. Only
/// a worker that opts in writes somewhere else.
pub const Sink = struct {
    items: []ResolvedItem,
    count: usize = 0,
    /// Mirrors `results_from_cache`: the first live row of a wave clears a
    /// cache-seeded placeholder so stale rows never mix with revalidated ones.
    from_cache: bool = false,
    /// The query these results are scored against. The live sink leaves this
    /// empty and falls back to the module-level query; a warm carries its own,
    /// because it is resolving something other than what the user just typed.
    query: []const u8 = "",
    cancel: ?bounded_process.CancelEpoch = null,
    intent: []const u8 = "auto",
};

/// Sink for THIS thread. null = the live results the UI renders.
///
/// Thread-local rather than a parameter because backends are spawned as bare
/// `fn(query_buf, qlen)` thread entry points and call `pushResult` from deep
/// inside their own parsing code; threading a sink through every one of them
/// would touch far more code than it protects.
threadlocal var thread_sink: ?*Sink = null;

/// Warm the search cache for `query` WITHOUT touching the live results.
///
/// This is the whole point of the sink. Opal already caches search results
/// (SWR: `populateFromCache` / `storeToCache`), but only as a side effect of the
/// user searching — so the first search for the next episode of a show they are
/// mid-way through is always cold. Warming it in the background makes that one
/// instant.
///
/// Deliberately narrow: it runs the two backends that answer a title in a single
/// HTTP request (EZTV's JSON API and Torznab/Prowlarr), not the whole 17-backend
/// fan-out. A warm is speculative work for something the user has NOT asked for,
/// so it must not cost a full search's worth of network — and those two are the
/// ones that carry seeds/size for an episode.
///
/// Runs on the CALLER's thread; call it from a worker, never the UI thread.
pub fn warmQuery(query: []const u8) void {
    warmQueryForEpoch(query, null, 0);
}

pub fn warmQueryForEpoch(query: []const u8, epoch: ?*const std.atomic.Value(u64), expected: u64) void {
    if (epoch) |e| if (e.load(.acquire) != expected) return;
    if (!state.app.content_cache_enabled) return;
    if (query.len == 0 or query.len > 255) return;
    const cache_scope = currentCacheScope();

    const rows = alloc.alloc(ResolvedItem, MAX_RESULTS) catch return;
    defer alloc.free(rows);
    var sink = Sink{ .items = rows, .query = query };

    var qbuf: [256]u8 = undefined;
    @memcpy(qbuf[0..query.len], query);

    // A warm may be called from any worker thread in the future. Preserve the
    // complete thread-local publication context, not only the destination:
    // failures and rows observed by speculative adapters must never turn the
    // caller's live outcome into `.partial` (or make it look productive).
    const prev_sink = thread_sink;
    const prev_gen = worker_gen;
    const prev_reported = worker_reported;
    const prev_produced = worker_produced;
    defer {
        thread_sink = prev_sink;
        worker_gen = prev_gen;
        worker_reported = prev_reported;
        worker_produced = prev_produced;
    }
    thread_sink = &sink;
    worker_gen = 0;
    worker_reported = .done;
    worker_produced = false;
    resolveEztv(qbuf, query.len);
    if (epoch) |e| if (e.load(.acquire) != expected) return;
    if (@import("../core/workers.zig").isQuitting()) return;
    resolveTorznab(qbuf, query.len);

    if (sink.count == 0) return;

    const buf = alloc.alloc(u8, SEARCH_BLOB_CAP) catch return;
    defer alloc.free(buf);
    const blob = serializeRows(sink.items[0..sink.count], buf) orelse return;
    var key_buf: [288]u8 = undefined;
    const current_scope = currentCacheScope();
    if (current_scope.mask != cache_scope.mask or current_scope.fingerprint != cache_scope.fingerprint) return;
    if (epoch) |e| if (e.load(.acquire) != expected) return;
    if (@import("../core/workers.zig").isQuitting()) return;
    content_cache.put(cacheKey(&key_buf, query, cache_scope), blob, SEARCH_TTL_S);

    var lb: [96]u8 = undefined;
    logs.pushLog("info", "resolver", std.fmt.bufPrint(
        &lb,
        "warmed {d} results for \"{s}\"",
        .{ sink.count, query[0..@min(query.len, 40)] },
    ) catch "warmed search cache", false);
}

/// Torrent-only search for automation (the Wanted list). Like `warmQuery` it
/// writes into a private sink, so a background check never replaces the results
/// the user (or an agent) is looking at and never invalidates their search
/// generation. Unlike a warm it returns the rows, and it runs every torrent
/// backend: YTS (movies), EZTV and Torznab (episodes), then the nova2 engines.
///
/// Runs the backends one after another on the CALLER's thread, so call it from
/// a worker, never the UI thread. Returns how many rows were written to `out`.
pub fn searchTorrentsPrivate(query: []const u8, out: []ResolvedItem) usize {
    if (query.len == 0 or query.len > 255 or out.len == 0) return 0;
    if (!sourceOn(.torrent)) return 0;

    var sink = Sink{ .items = out, .query = query };
    var qbuf: [256]u8 = std.mem.zeroes([256]u8);
    @memcpy(qbuf[0..query.len], query);

    const prev_sink = thread_sink;
    const prev_gen = worker_gen;
    const prev_reported = worker_reported;
    const prev_produced = worker_produced;
    defer {
        thread_sink = prev_sink;
        worker_gen = prev_gen;
        worker_reported = prev_reported;
        worker_produced = prev_produced;
    }
    thread_sink = &sink;
    worker_gen = 0;
    worker_reported = .done;
    worker_produced = false;
    const workers_mod = @import("../core/workers.zig");
    const backends = [_]*const fn ([256]u8, usize) void{ resolveYts, resolveEztv, resolveTorznab, resolveTorrentsNova2 };
    for (backends) |backend| {
        if (workers_mod.isQuitting()) break;
        backend(qbuf, query.len);
    }
    return sink.count;
}

pub fn openSearchItem(row: *const ResolvedItem) void {
    if (row.source != .tmdb or !std.mem.eql(u8, row.catalog_kind[0..row.catalog_kind_len], "movie")) return playResolvedItem(row);
    const movie = searchMovie(row);
    @import("tmdb.zig").sendToSearch(&movie);
}

pub fn searchMovie(row: *const ResolvedItem) state.TmdbItem {
    var movie: state.TmdbItem = .{ .id = row.catalog_id, .rating = row.rating };
    copyField(&movie.title, &movie.title_len, row.name[0..row.name_len]);
    copyField(&movie.imdb_id, &movie.imdb_id_len, row.catalog_imdb[0..row.catalog_imdb_len]);
    copyField(&movie.overview, &movie.overview_len, row.summary[0..row.summary_len]);
    copyField(&movie.poster_path, &movie.poster_path_len, row.poster_url[0..row.poster_url_len]);
    copyField(&movie.media_type, &movie.media_type_len, "movie");
    if (row.year > 0) {
        const year = std.fmt.bufPrint(&movie.year, "{d}", .{row.year}) catch "";
        movie.year_len = year.len;
    }
    return movie;
}

pub fn filmMatches(film: *const state.TmdbItem, row: *const ResolvedItem) bool {
    const view = searchView(row);
    if ((!view.playable and !view.torrent) or view.kind == .shows or view.kind == .music or view.kind == .books) return false;
    if (row.source == .jellyfin or row.source == .plex) {
        if (!std.ascii.eqlIgnoreCase(row.catalog_kind[0..row.catalog_kind_len], "movie")) return false;
    }
    const identity = @import("media_identity_pure.zig");
    if (identity.parseImdb(film.imdb_id[0..film.imdb_id_len])) |film_id| {
        if (identity.parseImdb(row.catalog_imdb[0..row.catalog_imdb_len])) |result_id| return result_id == film_id;
    }
    const title = film.title[0..film.title_len];
    const name = row.name[0..row.name_len];
    const year = std.fmt.parseInt(u16, film.year[0..film.year_len], 10) catch 0;
    if (row.year > 0 and year > 0 and row.year != year) return false;
    if (year > 0 and row.year == year and @import("resolver_rank.zig").sameTitleIgnoringSpacing(title, name)) return true;
    if (row.source == .local) {
        const parsed = @import("release_name_pure.zig").parseBest(name, row.url[0..row.url_len]);
        if (parsed.is_tv) return false;
        return year > 0 and year == parsed.year and @import("resolver_rank.zig").sameTitleIgnoringSpacing(title, parsed.titleText());
    }
    if (@import("subtitles_pure.zig").findSxxEyy(name) != null) return false;
    return @import("search_content_pure.zig").releaseMatches(title, year, name);
}

/// Malware-shaped torrent rows (an executable or archive posing as media, a
/// payload-sized "1080p", a blocklisted info-hash) never enter any result list,
/// so nothing can show, rank, auto-play or queue them.
pub fn rowRejected(item: *const ResolvedItem) bool {
    const url = item.url[0..@min(item.url_len, item.url.len)];
    const magnet = std.mem.startsWith(u8, url, "magnet:?");
    const transport = item.source == .torrent or item.source == .stremio or magnet;
    if (@import("torrent_risk_pure.zig").rowRejected(transport, item.name[0..@min(item.name_len, item.name.len)], url, @floatFromInt(item.size_bytes))) return true;
    return magnet and @import("torrent_guard.zig").isBlockedMagnet(url);
}

/// Drop rows whose torrent was blocklisted after they were listed: the guard
/// found an executable in its file list. Watchdog thread; takes results_mutex.
pub fn dropRejectedRows() void {
    results_mutex.lock();
    defer results_mutex.unlock();
    var kept: usize = 0;
    for (0..result_count) |i| {
        if (rowRejected(&results[i])) continue;
        if (kept != i) results[kept] = results[i];
        kept += 1;
    }
    if (kept == result_count) return;
    result_count = kept;
    results_revision +%= 1;
    state.wakeUi();
}

fn pushResult(item: ResolvedItem) bool {
    if (thread_sink) |s| {
        // Private buffer, single owner: no lock, and no contention with the UI
        // thread reading `results` every frame.
        const accepted = pushInto(s.items, &s.count, &s.from_cache, item, s.query);
        if (accepted) worker_produced = true;
        return accepted;
    }

    // Serialize the freshness decision with run initialization. Checking the
    // generation before taking only results_mutex allowed a stale worker to
    // validate, pause, and insert after a successor had cleared the list.
    lifecycle_mutex.lock();
    defer lifecycle_mutex.unlock();
    if (thread_sink == null and worker_gen != run_gen.load(.acquire)) return false;
    if (active_movie) |*movie| {
        if (!filmMatches(movie, &item)) return false;
    } else if (!active_scope.matches(searchView(&item))) return false;
    results_mutex.lock();
    defer results_mutex.unlock();
    const accepted = pushInto(&results, &result_count, &results_from_cache, item, "");
    if (accepted) {
        worker_produced = true;
        results_revision +%= 1;
        if (active_movie != null) state.wakeUi();
    }
    return accepted;
}

/// The insert itself: filter, dedup, score, insert sorted. Shared by both sinks
/// so ranking can never differ between what a warm caches and what a live
/// search shows — a cache that ranked differently from the search would be worse
/// than no cache.
///
/// Caller owns the locking. `query` empty means "use the module-level query"
/// (the live path), so the live behaviour is byte-for-byte what it was.
fn relevanceBefore(_: void, a: ResolvedItem, b: ResolvedItem) bool {
    return search_view.lessThan(.relevance, .{ .score = @import("source_preference_pure.zig").rankedScore(a.score, a.preferred), .key = actionKey(&a) }, .{ .score = @import("source_preference_pure.zig").rankedScore(b.score, b.preferred), .key = actionKey(&b) });
}

fn pushInto(
    items: []ResolvedItem,
    count: *usize,
    from_cache: *bool,
    item: ResolvedItem,
    query: []const u8,
) bool {
    // Filter out error/garbage results at the source
    const name = item.name[0..@min(item.name_len, 256)];
    if (isErrorResult(name)) return false;
    if (rowRejected(&item)) return false;

    var scored_item = item;
    const match_info = computeMatchAgainst(scored_item, query);
    // An IMDb-identified stream may be labelled only "1080p". It already
    // passed the selected film's identity check before entering this sink.
    if (match_info.match_pct == 0 and !(thread_sink == null and active_movie != null)) return false;

    const search_query = if (query.len > 0) query else resolver_query[0..resolver_query_len];
    copyField(&scored_item.preference_query, &scored_item.preference_query_len, search_query);
    scored_item.preferred = isPreferred(&scored_item);
    scored_item.match_pct = match_info.match_pct;
    const health = @import("link_health.zig");
    const candidate_url = item.url[0..item.url_len];
    const health_kind = health.pure.playbackKind("", candidate_url);
    const health_status = if (health_kind.len > 0) health.statusOf(health_kind, candidate_url) else .unknown;
    const score = match_info.score +| (health.pure.scorePenalty(health_status) *| 64);
    scored_item.score = score; // cache so re-inserts don't recompute (S45)
    scored_item.is_nsfw = @import("search.zig").isNsfwName(name); // S16

    // SWR: the first live result of a fresh wave replaces the cache-seeded
    // placeholder, so stale cached rows never mix with the revalidated set.
    search_view.replaceCachedRows(count, from_cache);

    // Transport identity and exact typed catalog IDs identify a work. Similar
    // display titles alone cannot establish alternate renditions of one work.
    {
        const dedup = @import("resolver_dedup_pure.zig");
        const url = scored_item.url[0..@min(scored_item.url_len, scored_item.url.len)];
        var d: usize = 0;
        while (d < count.*) : (d += 1) {
            const current_url = items[d].url[0..@min(items[d].url_len, items[d].url.len)];
            const transport_url = std.mem.indexOf(u8, url, "://") != null or std.mem.startsWith(u8, url, "magnet:?") or std.mem.startsWith(u8, url, "/");
            const same_namespace = items[d].source == scored_item.source and
                (scored_item.source != .plugin or std.mem.eql(u8, items[d].plugin_id[0..items[d].plugin_id_len], scored_item.plugin_id[0..scored_item.plugin_id_len]));
            if ((transport_url or same_namespace) and @import("stream_source_pure.zig").sameIdentity(&items[d].transport, &scored_item.transport) and dedup.sameItem(current_url, url)) {
                // A later backend may supply real size/artwork/seed metadata
                // for the same transport. Publish that enrichment even when
                // the visible result count is unchanged.
                if (scored_item.score < items[d].score or
                    (items[d].size_bytes == 0 and scored_item.size_bytes > 0) or
                    (items[d].poster_url_len == 0 and scored_item.poster_url_len > 0))
                {
                    if (scored_item.fallback_url_len == 0 and items[d].fallback_url_len > 0)
                        copyField(&scored_item.fallback_url, &scored_item.fallback_url_len, items[d].fallback_url[0..items[d].fallback_url_len]);
                    if (scored_item.fallback_url_2_len == 0 and items[d].fallback_url_2_len > 0)
                        copyField(&scored_item.fallback_url_2, &scored_item.fallback_url_2_len, items[d].fallback_url_2[0..items[d].fallback_url_2_len]);
                    items[d] = scored_item;
                    std.sort.insertion(ResolvedItem, items[0..count.*], {}, relevanceBefore);
                }
                return true;
            }
            if (items[d].transport.url_len > 0 or scored_item.transport.url_len > 0 or
                !fallbackCompatible(items[d].source, scored_item.source) or
                !search_view.sameTypedWork(items[d].catalog_kind[0..items[d].catalog_kind_len], items[d].catalog_id, scored_item.catalog_kind[0..scored_item.catalog_kind_len], scored_item.catalog_id) or
                !dedup.sameSemantic(items[d].name[0..items[d].name_len], name)) continue;
            if (scored_item.score < items[d].score) {
                copyField(&scored_item.fallback_url, &scored_item.fallback_url_len, current_url);
                if (items[d].fallback_url_len > 0)
                    copyField(&scored_item.fallback_url_2, &scored_item.fallback_url_2_len, items[d].fallback_url[0..items[d].fallback_url_len]);
                items[d] = scored_item;
                std.sort.insertion(ResolvedItem, items[0..count.*], {}, relevanceBefore);
            } else if (items[d].fallback_url_len == 0) {
                copyField(&items[d].fallback_url, &items[d].fallback_url_len, url);
            } else if (items[d].fallback_url_2_len == 0) {
                copyField(&items[d].fallback_url_2, &items[d].fallback_url_2_len, url);
            }
            return true;
        }
    }

    // Legacy callers can reorder the live list; restore its relevance invariant
    // before selecting the worst bounded candidate or inserting a streamed row.
    std.sort.insertion(ResolvedItem, items[0..count.*], {}, relevanceBefore);
    if (count.* >= items.len) {
        const victim = content.evictionIndex(items[0..count.*], scored_item) orelse return false;
        var shift = victim;
        while (shift + 1 < count.*) : (shift += 1) items[shift] = items[shift + 1];
        count.* -= 1;
    }

    // Insert sorted by relevance with the same stable identity tie policy.
    var insert_at: usize = count.*;
    var i: usize = 0;
    while (i < count.*) : (i += 1) {
        if (relevanceBefore({}, scored_item, items[i])) {
            insert_at = i;
            break;
        }
    }
    // Shift items down
    if (insert_at < count.*) {
        var j: usize = count.*;
        while (j > insert_at) : (j -= 1) {
            items[j] = items[j - 1];
        }
    }
    items[insert_at] = scored_item;
    count.* += 1;
    return true;
}

fn fallbackCompatible(a: SourceType, b: SourceType) bool {
    if (a == b) return switch (a) {
        .youtube, .stremio, .local, .music, .radio => true,
        else => false,
    };
    const video_a = a == .youtube or a == .stremio or a == .local;
    const video_b = b == .youtube or b == .stremio or b == .local;
    const audio_a = a == .youtube or a == .music;
    const audio_b = b == .youtube or b == .music;
    return (video_a and video_b) or (audio_a and audio_b);
}

const local_media_exts = [_][]const u8{
    ".mp4", ".mkv", ".avi",  ".mov", ".webm", ".m4v",  ".flv", ".wmv", ".mpg", ".mpeg",
    ".ts",  ".mp3", ".flac", ".m4a", ".wav",  ".opus", ".aac", ".ogg",
};

fn isLocalMedia(name: []const u8) bool {
    var lower: [512]u8 = undefined;
    if (name.len == 0 or name.len > lower.len) return false;
    for (0..name.len) |i| lower[i] = std.ascii.toLower(name[i]);
    const l = lower[0..name.len];
    for (local_media_exts) |ext| {
        if (std.mem.endsWith(u8, l, ext)) return true;
    }
    return false;
}

/// Search the user's save/download folder for already-downloaded media whose
/// filename matches the query — instant, zero-network results so a movie you
/// already have is findable straight from the omnibox.
fn resolveLocalFiles(q: [256]u8, qlen: usize) void {
    defer finishWorker(&status_local, .done);
    if (qlen == 0) return;
    const library = @import("local_library.zig");
    var local: [20]library.Item = undefined;
    const found = library.search(q[0..qlen], false, &local);
    for (local[0..found]) |*entry| {
        var item = ResolvedItem{ .source = .local };
        copyField(&item.catalog_kind, &item.catalog_kind_len, entry.kind[0..entry.kind_len]);
        item.size_bytes = entry.size;
        const nlen = @min(entry.title_len, item.name.len);
        @memcpy(item.name[0..nlen], entry.title[0..nlen]);
        item.name_len = nlen;
        const ulen = @min(entry.path_len, item.url.len);
        @memcpy(item.url[0..ulen], entry.path[0..ulen]);
        item.url_len = ulen;
        var detail_buf: [128]u8 = undefined;
        const detail = if (entry.duplicate_count > 1)
            std.fmt.bufPrint(&detail_buf, "On disk · {d} likely duplicates", .{entry.duplicate_count}) catch "On disk"
        else
            "On disk";
        @memcpy(item.detail[0..detail.len], detail);
        item.detail_len = detail.len;
        _ = pushResult(item);
    }
}

/// Catalog metadata belongs in the same resolver as playable sources so every
/// search surface can open a real movie/show detail page. It is intentionally
/// ranked last: an exact playable result remains the quickest action.
fn resolveCatalog(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_catalog, .done);
    if (qlen == 0) return;

    var catalog: [24]state.TmdbItem = @as([24]state.TmdbItem, @splat(.{}));
    const count = @import("tmdb_api.zig").searchCatalogInto(query_buf[0..qlen], &catalog);
    if (count == 0) {
        noteWorkerOutcome(.no_results);
        return;
    }

    var movie_rank: u16 = 0;
    var show_rank: u16 = 0;
    for (catalog[0..count]) |entry| {
        var item = ResolvedItem{ .source = .tmdb, .catalog_id = entry.id };
        const title_len = @min(entry.title_len, item.name.len);
        @memcpy(item.name[0..title_len], entry.title[0..title_len]);
        item.name_len = title_len;

        const kind = entry.media_type[0..@min(entry.media_type_len, entry.media_type.len)];
        const rank = if (std.mem.eql(u8, kind, "tv")) &show_rank else &movie_rank;
        rank.* += 1;
        item.catalog_rank = rank.*;
        const kind_len = @min(kind.len, item.catalog_kind.len);
        @memcpy(item.catalog_kind[0..kind_len], kind[0..kind_len]);
        item.catalog_kind_len = kind_len;
        // Catalog entries have no playback URL yet, but need distinct transport
        // identities: otherwise every empty URL deduplicates to the first card.
        const identity = std.fmt.bufPrint(&item.url, "opal://catalog/{s}/{d}", .{ kind, entry.id }) catch "";
        item.url_len = identity.len;
        const imdb_len = @min(entry.imdb_id_len, item.catalog_imdb.len);
        @memcpy(item.catalog_imdb[0..imdb_len], entry.imdb_id[0..imdb_len]);
        item.catalog_imdb_len = imdb_len;

        copyField(&item.summary, &item.summary_len, entry.overview[0..@min(entry.overview_len, entry.overview.len)]);
        item.rating = entry.rating;
        const poster = entry.poster_path[0..@min(entry.poster_path_len, entry.poster_path.len)];
        @import("cinemeta_pure.zig").copyCatalogPoster(&item, poster);
        const year = entry.year[0..@min(entry.year_len, entry.year.len)];
        item.year = std.fmt.parseInt(u16, year, 10) catch 0;
        const label = if (std.mem.eql(u8, kind, "tv")) "TV details" else "Movie details";
        const detail = if (year.len > 0)
            std.fmt.bufPrint(&item.detail, "{s} · {s}", .{ year, label }) catch label
        else
            label;
        item.detail_len = detail.len;
        if (entry.rating > 0) {
            const rating = std.fmt.bufPrint(item.detail[item.detail_len..], " · {d:.1}/10", .{entry.rating}) catch "";
            item.detail_len += rating.len;
        }
        const genres = entry.genre_text[0..@min(entry.genre_text_len, entry.genre_text.len)];
        if (genres.len > 0) {
            const suffix = std.fmt.bufPrint(item.detail[item.detail_len..], " · {s}", .{genres}) catch "";
            item.detail_len += suffix.len;
        }
        _ = pushResult(item);
    }
}

/// Match already-fetched RSS feed items against the query and surface them as
/// torrent-source results (they carry magnet URIs → play via loadTorrentToPlayer).
fn resolveRss(q: [256]u8, qlen: usize) void {
    const rss = @import("rss.zig");
    defer finishWorker(&status_rss, .done);
    if (qlen == 0) return;

    var ql: [256]u8 = undefined;
    for (0..qlen) |i| ql[i] = std.ascii.toLower(q[i]);
    const query = ql[0..qlen];

    var found: usize = 0;
    var i: usize = 0;
    while (i < rss.item_count and found < 20) : (i += 1) {
        const it = &rss.items[i];
        if (it.magnet_len == 0 or it.title_len == 0) continue;
        const title = it.title[0..it.title_len];
        if (title.len > 256) continue;

        var tl: [256]u8 = undefined;
        for (0..title.len) |k| tl[k] = std.ascii.toLower(title[k]);
        if (std.mem.indexOf(u8, tl[0..title.len], query) == null) continue;

        var item = ResolvedItem{ .source = .torrent };
        const nlen = @min(it.title_len, 255);
        @memcpy(item.name[0..nlen], title[0..nlen]);
        item.name_len = nlen;
        const ulen = @min(it.magnet_len, item.url.len);
        @memcpy(item.url[0..ulen], it.magnet[0..ulen]);
        item.url_len = ulen;
        item.seeds = it.seeds;
        item.provider = search_view.Provider.init("rss");
        const d = "RSS feed";
        @memcpy(item.detail[0..d.len], d);
        item.detail_len = d.len;
        _ = pushResult(item);
        found += 1;
    }
}

/// Search readallcomics.com for comic issues matching the query and surface
/// them as .comics-source results (click → comics.loadComic → reader view).
/// Reuses the exact search URL + book-link/title/latest-chapter href parse that
/// comics.zig's buildSearchUrl/parseSearchResults use.
fn resolveComics(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_comics, .done);
    if (qlen == 0) return;

    const query = query_buf[0..qlen];

    // URL-encode the query (percent-encode space/&/=/#/?/% per CLAUDE.md; space→+).
    var enc: [512]u8 = undefined;
    var el: usize = 0;
    const hex = "0123456789ABCDEF";
    for (query) |ch| {
        if (el + 3 >= enc.len) break;
        if (ch == ' ') {
            enc[el] = '+';
            el += 1;
        } else if (ch == '&' or ch == '=' or ch == '#' or ch == '?' or ch == '%' or ch == '+') {
            enc[el] = '%';
            enc[el + 1] = hex[ch >> 4];
            enc[el + 2] = hex[ch & 0x0F];
            el += 3;
        } else {
            enc[el] = ch;
            el += 1;
        }
    }

    // Endpoint migrated to opal-plugins — inert until the user installs "readallcomics".
    _ = @import("../core/source_config.zig").get("readallcomics", "base") orelse {
        noteWorkerOutcome(.unavailable);
        return;
    };

    // readallcomics pages can be large — heap the fetch buffer (never on the
    // worker stack, per the >64KB rule).
    const page = alloc.alloc(u8, 512 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(page);

    @import("../core/rate_limit.zig").acquire("readallcomics", 1.0);
    // Mirror failover — this is a scrape-class site that gets blocked and moves
    // domain; `mirrors` in its source file lists the alternates to fall back to.
    const build = struct {
        fn f(q: []const u8, host: []const u8, url_buf: []u8) ?[]const u8 {
            // Same URL comics.zig builds for page 1.
            return std.fmt.bufPrint(url_buf, "{s}/?story={s}&s=&type=comic", .{ host, q }) catch null;
        }
    }.f;
    const body = @import("../core/mirrors.zig").fetch("readallcomics", page, .{
        .timeout_secs = 6,
        .user_agent = "Mozilla/5.0",
    }, enc[0..el], build) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    const html = body;
    if (html.len < 100) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    // Parse: each result is a `class="book-link"` block carrying a title="…"
    // attribute and a following `class="latest-chapter"` anchor href (the
    // loadable issue URL). Mirror comics.zig parseSearchResults.
    var pos: usize = 0;
    var found: usize = 0;
    const block_needle = "class=\"book-link\"";
    while (pos < html.len and found < 12) {
        const b = std.mem.indexOfPos(u8, html, pos, block_needle) orelse break;
        const block_at = b;
        const a_open = std.mem.lastIndexOf(u8, html[0..block_at], "<a ") orelse {
            pos = block_at + block_needle.len;
            continue;
        };
        const next_rel = std.mem.indexOfPos(u8, html, block_at + block_needle.len, block_needle);
        const block_end = next_rel orelse html.len;
        pos = block_end;
        const block = html[a_open..block_end];

        // Title — the title="…" attribute on the book-link anchor.
        var title: []const u8 = "";
        if (attrValue(block, "title=", 600)) |t| title = t;

        // Loadable URL — the latest-chapter anchor's href (non-category).
        var link: []const u8 = "";
        if (std.mem.indexOf(u8, block, "class=\"latest-chapter\"")) |lc| {
            const a2 = std.mem.lastIndexOf(u8, block[0..lc], "<a ") orelse lc;
            if (attrValue(block[a2..], "href=", 256)) |h| {
                if (std.mem.startsWith(u8, h, "https://readallcomics.com/") and
                    std.mem.indexOf(u8, h, "/category/") == null)
                    link = h;
            }
        }
        // Fallback: the book-link's own href (category page still loads).
        if (link.len == 0) {
            if (attrValue(block, "href=", 256)) |h| {
                if (std.mem.startsWith(u8, h, "https://readallcomics.com/")) link = h;
            }
        }
        if (link.len == 0 or link.len > 2047) continue;

        // Title fallback: derive from the link slug.
        if (title.len == 0) {
            const prefix = "https://readallcomics.com/";
            const tail = if (link.len > prefix.len) std.mem.trimEnd(u8, link[prefix.len..], "/") else link;
            title = tail;
        }
        title = std.mem.trim(u8, title, " \t\r\n");
        if (title.len == 0) continue;

        var item = std.mem.zeroes(ResolvedItem);
        item.source = .comics;

        const nlen = @min(title.len, 255);
        @memcpy(item.name[0..nlen], title[0..nlen]);
        item.name_len = nlen;

        const ulen = @min(link.len, 2047);
        @memcpy(item.url[0..ulen], link[0..ulen]);
        item.url_len = ulen;

        const d = "Comic · ReadAllComics";
        @memcpy(item.detail[0..d.len], d);
        item.detail_len = d.len;

        if (pushResult(item)) found += 1;
    }
}

/// Read an HTML attribute value (`name="value"`) within the first `limit` bytes
/// of `html`. Returns the slice between the quotes. (Local copy of the comics.zig
/// helper so the resolver stays self-contained.)
fn attrValue(html: []const u8, name: []const u8, limit: usize) ?[]const u8 {
    const window = html[0..@min(limit, html.len)];
    const at = std.mem.indexOf(u8, window, name) orelse return null;
    var p = at + name.len;
    while (p < window.len and (window[p] == ' ' or window[p] == '=')) p += 1;
    if (p >= window.len or window[p] != '"') return null;
    p += 1;
    const end = std.mem.indexOfScalar(u8, html[p..], '"') orelse return null;
    return html[p .. p + end];
}

// ══════════════════════════════════════════════════════════
// Encrypted on-disk content cache — stale-while-revalidate wiring.
// Serialization routes through content_cache_pure.Writer/Reader (tested).
// ══════════════════════════════════════════════════════════

fn cacheKey(buf: []u8, query: []const u8, scope: CacheScope) []const u8 {
    // Upload metadata changes the row wire format; invalidate older cache entries.
    return content.cacheIdentity(buf, query, scope.mask, scope.fingerprint ^ 0x72616e6b76320002) orelse "";
}

/// Serialize the current `results` (under caller's lock) into `out`.
fn serializeResults(out: []u8) ?[]u8 {
    return serializeRows(results[0..@min(result_count, MAX_RESULTS)], out);
}

/// Serialize an explicit row set. Takes the rows rather than reading the
/// globals so a sink's private buffer can be persisted with the SAME encoder —
/// a warm that wrote a different blob shape than the live path would poison the
/// cache the live path reads back.
fn serializeRows(rows: []const ResolvedItem, out: []u8) ?[]u8 {
    var w = ccp.Writer.init(out);
    var n: u16 = 0;
    for (rows[0..@min(rows.len, MAX_RESULTS)]) |*row| {
        if (row.transport.url_len == 0 and content.cacheEligible(.{ .source = @tagName(row.source), .provider = row.provider.name(), .url = row.url[0..row.url_len] })) n += 1;
    }
    w.u16v(n);
    var i: usize = 0;
    while (i < @min(rows.len, MAX_RESULTS)) : (i += 1) {
        const it = rows[i];
        if (it.transport.url_len > 0 or !content.cacheEligible(.{ .source = @tagName(it.source), .provider = it.provider.name(), .url = it.url[0..it.url_len] })) continue;
        w.blob(it.name[0..@min(it.name_len, it.name.len)]);
        w.blob(it.detail[0..@min(it.detail_len, it.detail.len)]);
        w.blob(it.provider.name());
        w.blob(it.url[0..@min(it.url_len, it.url.len)]);
        w.u8v(@backingInt(it.source));
        w.u8v(it.quality);
        w.u16v(it.seeds);
        w.u32v(@truncate(it.size_bytes));
        w.u32v(@truncate(it.size_bytes >> 32));
        w.u16v(it.leech);
        w.u32v(@intCast(std.math.clamp(it.uploaded_ts, 0, std.math.maxInt(u32))));
        w.u8v(it.match_pct);
        w.u32v(it.score);
        w.boolv(it.is_nsfw);
        w.blob(it.jf_item_id[0..@min(it.jf_item_id_len, it.jf_item_id.len)]);
        w.blob(it.http_ua[0..@min(it.http_ua_len, it.http_ua.len)]);
        w.blob(it.http_referrer[0..@min(it.http_referrer_len, it.http_referrer.len)]);
        w.i32v(it.catalog_id);
        w.blob(it.catalog_kind[0..@min(it.catalog_kind_len, it.catalog_kind.len)]);
        w.blob(it.catalog_imdb[0..@min(it.catalog_imdb_len, it.catalog_imdb.len)]);
        w.f32v(it.resume_position_secs);
        w.f32v(it.duration_secs);
        w.blob(it.fallback_url[0..@min(it.fallback_url_len, it.fallback_url.len)]);
        w.blob(it.fallback_url_2[0..@min(it.fallback_url_2_len, it.fallback_url_2.len)]);
        w.blob(it.plugin_id[0..@min(it.plugin_id_len, it.plugin_id.len)]);
        w.blob(it.plugin_item_id[0..@min(it.plugin_item_id_len, it.plugin_item_id.len)]);
        w.u16v(it.plugin_episodes);
        w.blob(it.poster_url[0..@min(it.poster_url_len, it.poster_url.len)]);
        w.blob(it.summary[0..@min(it.summary_len, it.summary.len)]);
        w.f32v(it.rating);
        w.u16v(it.year);
        w.blob(it.backdrop_url[0..@min(it.backdrop_url_len, it.backdrop_url.len)]);
        w.blob(it.author[0..@min(it.author_len, it.author.len)]);
        if (it.source == .opds) {
            w.blob(it.opds_entry.title[0..@min(it.opds_entry.title_len, it.opds_entry.title.len)]);
            w.blob(it.opds_entry.author[0..@min(it.opds_entry.author_len, it.opds_entry.author.len)]);
            w.blob(it.opds_entry.summary[0..@min(it.opds_entry.summary_len, it.opds_entry.summary.len)]);
            w.blob(it.opds_entry.href[0..@min(it.opds_entry.href_len, it.opds_entry.href.len)]);
            w.blob(it.opds_entry.content_type[0..@min(it.opds_entry.content_type_len, it.opds_entry.content_type.len)]);
            w.blob(it.opds_entry.cover[0..@min(it.opds_entry.cover_len, it.opds_entry.cover.len)]);
            w.blob(it.opds_entry.pse_url[0..@min(it.opds_entry.pse_url_len, it.opds_entry.pse_url.len)]);
            w.boolv(it.opds_entry.is_navigation);
            w.u32v(it.opds_entry.pse_count);
            w.u32v(@truncate(it.opds_connection_identity));
            w.u32v(@truncate(it.opds_connection_identity >> 32));
        }
    }
    return w.done();
}

fn copyField(dst: []u8, len: *usize, src: []const u8) void {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
    len.* = n;
}

/// Reconstruct rows from a cached blob straight into `results` (under lock).
/// Returns how many rows were populated.
fn deserializeInto(bytes: []const u8) usize {
    var r = ccp.Reader.init(bytes);
    const n = r.u16v() orelse return 0;
    var count: usize = 0;
    var i: usize = 0;
    while (i < n and count < MAX_RESULTS) : (i += 1) {
        var it = ResolvedItem{};
        const name = r.blob() orelse break;
        copyField(&it.name, &it.name_len, name);
        const detail = r.blob() orelse break;
        copyField(&it.detail, &it.detail_len, detail);
        it.provider = search_view.Provider.init(r.blob() orelse break);
        const url = r.blob() orelse break;
        copyField(&it.url, &it.url_len, url);
        const src_tag = r.u8v() orelse break;
        const src_fields = @typeInfo(SourceType).@"enum".field_names.len;
        it.source = if (src_tag < src_fields) @fromBackingInt(@intCast(src_tag)) else .torrent;
        it.quality = r.u8v() orelse break;
        it.seeds = r.u16v() orelse break;
        const size_lo = r.u32v() orelse break;
        const size_hi = r.u32v() orelse break;
        it.size_bytes = @as(u64, size_lo) | (@as(u64, size_hi) << 32);
        it.leech = r.u16v() orelse break;
        it.uploaded_ts = r.u32v() orelse break;
        it.match_pct = r.u8v() orelse break;
        it.score = r.u32v() orelse break;
        it.is_nsfw = r.boolv() orelse break;
        const jf = r.blob() orelse break;
        copyField(&it.jf_item_id, &it.jf_item_id_len, jf);
        const ua = r.blob() orelse break;
        copyField(&it.http_ua, &it.http_ua_len, ua);
        const ref = r.blob() orelse break;
        copyField(&it.http_referrer, &it.http_referrer_len, ref);
        it.catalog_id = r.i32v() orelse break;
        copyField(&it.catalog_kind, &it.catalog_kind_len, r.blob() orelse break);
        copyField(&it.catalog_imdb, &it.catalog_imdb_len, r.blob() orelse break);
        it.resume_position_secs = r.f32v() orelse break;
        it.duration_secs = r.f32v() orelse break;
        copyField(&it.fallback_url, &it.fallback_url_len, r.blob() orelse break);
        copyField(&it.fallback_url_2, &it.fallback_url_2_len, r.blob() orelse break);
        copyField(&it.plugin_id, &it.plugin_id_len, r.blob() orelse break);
        copyField(&it.plugin_item_id, &it.plugin_item_id_len, r.blob() orelse break);
        it.plugin_episodes = r.u16v() orelse break;
        copyField(&it.poster_url, &it.poster_url_len, r.blob() orelse break);
        copyField(&it.summary, &it.summary_len, r.blob() orelse break);
        it.rating = r.f32v() orelse break;
        it.year = r.u16v() orelse break;
        copyField(&it.backdrop_url, &it.backdrop_url_len, r.blob() orelse break);
        copyField(&it.author, &it.author_len, r.blob() orelse break);
        if (it.source == .opds) {
            copyField(&it.opds_entry.title, &it.opds_entry.title_len, r.blob() orelse break);
            copyField(&it.opds_entry.author, &it.opds_entry.author_len, r.blob() orelse break);
            copyField(&it.opds_entry.summary, &it.opds_entry.summary_len, r.blob() orelse break);
            copyField(&it.opds_entry.href, &it.opds_entry.href_len, r.blob() orelse break);
            copyField(&it.opds_entry.content_type, &it.opds_entry.content_type_len, r.blob() orelse break);
            copyField(&it.opds_entry.cover, &it.opds_entry.cover_len, r.blob() orelse break);
            copyField(&it.opds_entry.pse_url, &it.opds_entry.pse_url_len, r.blob() orelse break);
            it.opds_entry.is_navigation = r.boolv() orelse break;
            it.opds_entry.pse_count = r.u32v() orelse break;
            const lo = r.u32v() orelse break;
            const hi = r.u32v() orelse break;
            it.opds_connection_identity = @as(u64, lo) | (@as(u64, hi) << 32);
        }
        // A cache written before a fake was caught must not bring it back.
        if (rowRejected(&it)) continue;
        results[count] = it;
        count += 1;
    }
    return count;
}

/// SWR read: seed `results` from the on-disk cache so the search view paints
/// instantly instead of showing an empty list while the workers fan out.
fn populateFromCache(query: []const u8) void {
    if (!state.app.content_cache_enabled) return;
    const buf = alloc.alloc(u8, SEARCH_BLOB_CAP) catch return;
    defer alloc.free(buf);
    var key_buf: [288]u8 = undefined;
    const key = cacheKey(&key_buf, query, resolver_cache_scope);
    const hit = content_cache.get(key, buf) orelse return;
    results_mutex.lock();
    defer results_mutex.unlock();
    const n = deserializeInto(hit.bytes);
    if (n > 0) {
        result_count = n;
        results_revision +%= 1;
        results_from_cache = true;
    }
}

/// SWR write: persist the freshly-fetched results so the next cold start (or a
/// repeat query) is instant. Only stores real live results — never re-stores a
/// cache-seeded placeholder (that would reset the TTL without a network fetch).
fn storeToCache() void {
    if (!state.app.content_cache_enabled or resolver_query_len == 0 or active_scope != .all) return;
    const current_scope = currentCacheScope();
    if (current_scope.mask != resolver_cache_scope.mask or current_scope.fingerprint != resolver_cache_scope.fingerprint) return;
    results_mutex.lock();
    if (result_count == 0 or results_from_cache) {
        results_mutex.unlock();
        return;
    }
    const buf = alloc.alloc(u8, SEARCH_BLOB_CAP) catch {
        results_mutex.unlock();
        return;
    };
    defer alloc.free(buf);
    var qbuf: [256]u8 = undefined;
    const qn = @min(resolver_query_len, resolver_query.len);
    @memcpy(qbuf[0..qn], resolver_query[0..qn]);
    const blob = serializeResults(buf);
    results_mutex.unlock();
    if (blob) |b| {
        var key_buf: [288]u8 = undefined;
        // The wave retains its initial configuration scope. A reload while
        // workers drain must not write old results under the new credentials.
        const key = cacheKey(&key_buf, qbuf[0..qn], resolver_cache_scope);
        content_cache.put(key, b, SEARCH_TTL_S);
    }
}

/// Publish one terminal source outcome. Warm workers deliberately bypass the
/// live lifecycle, and stale live workers are rejected while holding the same
/// mutex used to begin a new run. A prior failure is terminal and cannot be
/// accidentally erased by a later `.done` completion.
fn finishWorker(st: *std.atomic.Value(SourceStatus), outcome: SourceStatus) void {
    if (thread_sink != null) {
        noteWorkerOutcome(outcome);
        return;
    }

    lifecycle_mutex.lock();
    defer lifecycle_mutex.unlock();
    const active_run = run_gen.load(.acquire);
    if (!lifecycle.mayMutateLive(.live, worker_gen, active_run)) return;

    const current = st.load(.acquire);
    if (current == .searching or lifecycle.isFailure(current)) {
        const reported = lifecycle.mergeReported(worker_reported, outcome);
        var terminal = lifecycle.finalize(reported, worker_produced);
        // A direct failure written before generic cleanup remains terminal.
        if (lifecycle.isFailure(current)) terminal = lifecycle.mergeReported(terminal, current);
        st.store(terminal, .release);
    }
    checkAllDoneLocked(worker_gen);
}

/// Caller holds lifecycle_mutex. `run` is explicit so only the run whose
/// statuses were inspected may close `is_resolving` and persist its cache.
fn checkAllDoneLocked(run: u32) void {
    if (run != run_gen.load(.acquire)) return;
    if (status_jf.load(.acquire) != .searching and status_stremio.load(.acquire) != .searching and
        status_torrent.load(.acquire) != .searching and status_anime.load(.acquire) != .searching and
        status_yt.load(.acquire) != .searching and
        status_yts.load(.acquire) != .searching and status_local.load(.acquire) != .searching and
        status_rss.load(.acquire) != .searching and status_comics.load(.acquire) != .searching and
        status_torznab.load(.acquire) != .searching and status_eztv.load(.acquire) != .searching and
        status_archive.load(.acquire) != .searching and
        status_nasa.load(.acquire) != .searching and status_commons.load(.acquire) != .searching and
        status_music.load(.acquire) != .searching and status_radio.load(.acquire) != .searching and
        status_podcast.load(.acquire) != .searching and status_livetv.load(.acquire) != .searching and
        status_anime_catalog.load(.acquire) != .searching and status_manga_catalog.load(.acquire) != .searching and status_public_books.load(.acquire) != .searching and
        status_catalog.load(.acquire) != .searching and status_plex.load(.acquire) != .searching and
        status_plugins.load(.acquire) != .searching and
        status_novels.load(.acquire) != .searching and status_novel_archive.load(.acquire) != .searching and
        status_vndb.load(.acquire) != .searching and status_audiobooks.load(.acquire) != .searching and status_opds.load(.acquire) != .searching)
    {
        // Swap so the resolving→done transition fires exactly once even if two
        // finishing workers observe "all done" concurrently — only the winner
        // persists the revalidated results for the next cold start (SWR write).
        if (is_resolving.swap(false, .acq_rel)) storeToCache();
    }
}

// The stop-word list moved to resolver_rank (it is part of matchCounts, which
// this file now calls) — a second copy here is how the two scorers drifted.

/// Detect error/garbage results from broken indexers (Jackett API errors, etc.)
fn isErrorResult(name: []const u8) bool {
    const error_markers = [_][]const u8{
        "api key error",    "Jackett:",         "jackett:",      "API key",
        "error!",           "Error!",           "ERROR",         "configuration",
        "Right-click this", "right-click this", "indexer error", "Indexer Error",
    };
    for (error_markers) |marker| {
        if (std.mem.indexOf(u8, name, marker) != null) return true;
    }
    return false;
}

const MatchInfo = struct { match_pct: u8, score: u32 };

/// Compute match percentage + composite sorting score.
/// Lower score = better result. match_pct=0 means zero keyword hits (filtered).
/// Score `item` against `query_override`, or the module-level query when it is
/// empty. A warm resolves a title the user has not typed, so it cannot score
/// against `resolver_query` — every row would match 0% and be dropped.
fn computeMatchAgainst(item: ResolvedItem, query_override: []const u8) MatchInfo {
    const query = if (query_override.len > 0) query_override else resolver_query[0..resolver_query_len];
    const name = item.name[0..item.name_len];
    // Browsing connected libraries has no terms to match. Keep valid items.
    if (query.len == 0 and std.mem.eql(u8, currentIntent(), "connected"))
        return .{ .match_pct = 100, .score = 0 };

    var lower_name: [256]u8 = undefined;
    const nlen = @min(name.len, 255);
    for (0..nlen) |i| lower_name[i] = std.ascii.toLower(name[i]);

    var lower_query: [256]u8 = undefined;
    const ql = @min(query.len, 255);
    for (0..ql) |i| lower_query[i] = std.ascii.toLower(query[i]);

    // Token counting lives in resolver_rank.matchCounts — pure and tested,
    // including the scene rule that stops an episode NAME ("… S01E04 Strike it
    // Lucky …") from matching a series query ("lucky s01e04"). This file used
    // to carry a copy of that loop; the copy is what shipped the bug.
    const counts = @import("resolver_rank.zig").matchCounts(name, query);
    const match_words = counts.match_words;
    const pct: u8 = counts.pct();

    if (match_words == 0) return .{ .match_pct = 0, .score = 9999 };

    const intent = currentIntent();
    const is_movie_or_show = std.mem.eql(u8, intent, "movie") or std.mem.eql(u8, intent, "show");

    var source_w: u32 = switch (item.source) {
        .local => 0, // already on disk — instant, rank first
        .jellyfin => 1,
        .plex => 2,
        .plugin => 4,
        .stremio => 5,
        .torrent => 8,
        .anime => 12,
        .comics => 14, // readable issues — rank near anime
        .youtube => 20,
        // Audio verticals: a song/station/show is rarely what someone typing a
        // title wants first, so they sit below every video source but above the
        // non-playable catalog stub.
        .livetv => 21,
        .music => 22,
        .podcast => 24,
        .radio => 26,
        .novels => 23,
        .audiobooks => 23,
        .opds => 23,
        .vndb => 29,
        .tmdb => 30, // catalog stub — not directly playable, rank last
    };

    // Heavily penalize YouTube if intent is movie or show to prevent playing random trailers
    if (is_movie_or_show and item.source == .youtube) {
        source_w += 1000;
    }
    // Same reasoning for the audio verticals — "the boys s01e01" should never
    // surface a same-named song ahead of the episode.
    if (is_movie_or_show and (item.source == .music or item.source == .radio or item.source == .podcast or item.source == .livetv)) {
        source_w += 1000;
    }

    // 1080p is ideal sweet spot
    const quality_bonus: u32 = switch (item.quality) {
        4 => 2,
        3 => 0,
        2 => 5,
        1 => 10,
        else => 15,
    };

    // Seed bonus capped at 7 so a well-seeded torrent can't leapfrog an
    // equal-match jellyfin item (torrent source_w=8 gap must survive).
    // Inter-torrent ordering is still preserved via the remaining spread.
    const seed_bonus: u32 = if (item.seeds > 100) 7 else if (item.seeds > 50) 6 else if (item.seeds > 20) 5 else if (item.seeds > 10) 4 else if (item.seeds > 5) 3 else if (item.seeds > 0) 1 else 0;

    // Derivative-content demotion (lyric videos, compilations, clips…) — the
    // "play iron man → Black Sabbath (lyrics)" regression. Pure + tested in
    // resolver_rank; only fires when the query didn't ask for that class.
    const junk = @import("resolver_rank.zig").junkTitlePenalty(lower_name[0..nlen], lower_query[0..ql]);

    // A known movie/show (top-ranked by its catalog, well rated, with art)
    // beats a same-named niche row; still never a playable local file.
    const prominence: u32 = if (item.source == .tmdb)
        @import("resolver_rank.zig").catalogProminence(item.catalog_rank, item.rating, item.poster_url_len > 0)
    else
        0;
    const raw = (source_w + quality_bonus + junk) -| prominence;
    const score = @import("resolver_rank.zig").relevanceScore(name, query, pct, raw -| seed_bonus, item.catalog_rank);

    return .{ .match_pct = pct, .score = score };
}

// ══════════════════════════════════════════════════════════
// Backend: Jellyfin (local library search)
// ══════════════════════════════════════════════════════════

// Catalog lookups use caller-owned buffers and never replace the Browse tabs.
fn resolveOpds(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_opds, .done);
    const pure = @import("opds_pure.zig");
    const rows = alloc.alloc(pure.OpdsEntry, 12) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(rows);
    const reply = @import("opds.zig").searchInto(query_buf[0..qlen], rows);
    noteWorkerOutcome(reply.status);
    for (rows[0..reply.count]) |row| {
        var item: ResolvedItem = .{ .source = .opds, .opds_entry = row, .opds_connection_identity = reply.connection_identity };
        copyField(&item.name, &item.name_len, row.titleSlice());
        copyField(&item.author, &item.author_len, row.author[0..row.author_len]);
        copyField(&item.summary, &item.summary_len, row.summary[0..row.summary_len]);
        copyField(&item.detail, &item.detail_len, if (row.isPseStreamable()) "OPDS · Page reader" else if (row.is_navigation) "OPDS · Catalog" else "OPDS · Acquisition");
        // The public identity must not depend on credential-derived material.
        // Connection binding remains private in opds_connection_identity.
        var identity_hash = std.hash.Wyhash.init(0x4f5044534944);
        identity_hash.update(row.hrefSlice());
        identity_hash.update(row.pseUrlSlice());
        identity_hash.update(row.titleSlice());
        const identity: []const u8 = std.fmt.bufPrint(&item.url, "opal://opds/{x}", .{identity_hash.final()}) catch continue;
        item.url_len = identity.len;
        // Private catalog covers may require authentication or embed URL credentials.
        // Retain them in the typed entry; do not publish them as a public poster URL.
        _ = pushResult(item);
    }
}

fn resolveAudiobooks(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_audiobooks, .done);
    const abs = @import("audiobookshelf.zig");
    const pure = @import("audiobookshelf_pure.zig");
    var connection = abs.connectionSnapshot();
    if (!connection.connected or connection.server_len == 0 or connection.token_len == 0) {
        noteWorkerOutcome(.unavailable);
        return;
    }
    const server = std.mem.trimEnd(u8, connection.server[0..connection.server_len], "/");
    // A restored connection may not have loaded its library list yet. Fetch
    // permitted libraries independently, without replacing the Browse state.
    if (connection.library_count == 0) {
        var url_buf: [512]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "{s}/api/libraries", .{server}) catch {
            noteWorkerOutcome(.failed);
            return;
        };
        const buf = alloc.alloc(u8, 256 * 1024) catch {
            noteWorkerOutcome(.failed);
            return;
        };
        defer alloc.free(buf);
        var code: ?std.http.Status = null;
        const headers = [_]std.http.Header{.{ .name = "Authorization", .value = blk: {
            break :blk std.fmt.allocPrint(alloc, "Bearer {s}", .{connection.token[0..connection.token_len]}) catch {
                noteWorkerOutcome(.failed);
                return;
            };
        } }};
        defer alloc.free(headers[0].value);
        @import("../core/rate_limit.zig").acquireUrl(url, 5.0);
        const body = @import("../core/http.zig").fetch(url, buf, .{ .timeout_secs = 8, .extra_headers = &headers, .status_out = &code }) orelse {
            noteWorkerOutcome(if (code == .unauthorized or code == .forbidden) .unavailable else .transport_failed);
            return;
        };
        connection.library_count = pure.parseLibraryPage(alloc, body, &connection.libraries) orelse {
            noteWorkerOutcome(.parse_failed);
            return;
        };
    }
    if (connection.library_count == 0) return;
    const Page = struct {
        rows: [6]ResolvedItem = @as([6]ResolvedItem, @splat(.{})),
        count: usize = 0,
        status: SourceStatus = .no_results,
    };
    const pages = alloc.alloc(Page, connection.library_count) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(pages);
    for (pages) |*page| page.* = .{};
    var threads: [16]?std.Thread = @splat(null);
    const Fetch = struct {
        fn run(snapshot: *const abs.ConnectionSnapshot, query: *const [256]u8, query_len: usize, library: pure.Library, page: *Page, generation: u32) void {
            if (run_gen.load(.acquire) != generation) return;
            if (!pure.validItemId(library.id[0..library.id_len])) {
                page.status = .parse_failed;
                return;
            }
            var encoded_buf: [768]u8 = undefined;
            const encoded = @import("../core/http.zig").urlEncode(query[0..query_len], &encoded_buf);
            var url_buf: [1300]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buf, "{s}/api/libraries/{s}/{s}{s}&limit=6", .{
                std.mem.trimEnd(u8, snapshot.server[0..snapshot.server_len], "/"), library.id[0..library.id_len], if (query_len == 0) "items?sort=addedAt&desc=1" else "search?q=", encoded,
            }) catch {
                page.status = .failed;
                return;
            };
            var auth_buf: [300]u8 = undefined;
            const auth = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{snapshot.token[0..snapshot.token_len]}) catch {
                page.status = .failed;
                return;
            };
            const headers = [_]std.http.Header{.{ .name = "Authorization", .value = auth }};
            const buf = alloc.alloc(u8, 512 * 1024) catch {
                page.status = .failed;
                return;
            };
            defer alloc.free(buf);
            var code: ?std.http.Status = null;
            const body = @import("../core/http.zig").fetch(url, buf, .{ .timeout_secs = 8, .extra_headers = &headers, .status_out = &code }) orelse {
                page.status = if (code == .unauthorized or code == .forbidden) .unavailable else .transport_failed;
                return;
            };
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
                page.status = .parse_failed;
                return;
            };
            defer parsed.deinit();
            if (parsed.value != .object) {
                page.status = .parse_failed;
                return;
            }
            const key = if (std.mem.eql(u8, library.media_type[0..library.media_type_len], "podcast")) "podcast" else "book";
            const records = parsed.value.object.get(if (query_len == 0) "results" else key) orelse {
                page.status = .parse_failed;
                return;
            };
            if (records != .array) {
                page.status = .parse_failed;
                return;
            }
            for (records.array.items) |match| {
                if (page.count >= page.rows.len) break;
                if (match != .object) continue;
                const record = if (query_len == 0) match else match.object.get("libraryItem") orelse continue;
                if (record != .object) continue;
                const id = catalogString(record, "id");
                if (!pure.validItemId(id)) continue;
                const media = record.object.get("media") orelse continue;
                if (media != .object) continue;
                const metadata = media.object.get("metadata") orelse continue;
                const title = catalogString(metadata, "title");
                if (title.len == 0) continue;
                var item: ResolvedItem = .{ .source = .audiobooks };
                copyField(&item.name, &item.name_len, title);
                copyField(&item.summary, &item.summary_len, catalogString(metadata, "description"));
                copyField(&item.author, &item.author_len, catalogString(metadata, "authorName"));
                if (item.author_len == 0 and metadata == .object) {
                    if (metadata.object.get("authors")) |authors| {
                        if (authors == .array and authors.array.items.len > 0)
                            copyField(&item.author, &item.author_len, catalogString(authors.array.items[0], "name"));
                    }
                }
                const identity: []const u8 = std.fmt.bufPrint(&item.url, "abs://item/{s}", .{id}) catch continue;
                item.url_len = identity.len;
                var detail_buf: [128]u8 = undefined;
                const detail: []const u8 = std.fmt.bufPrint(&detail_buf, "Audiobookshelf · {s}", .{library.name[0..library.name_len]}) catch "Audiobookshelf";
                copyField(&item.detail, &item.detail_len, detail);
                if (media.object.get("duration")) |duration| item.duration_secs = switch (duration) {
                    .float => @floatCast(@max(0, duration.float)),
                    .integer => @floatFromInt(@max(0, duration.integer)),
                    else => 0,
                };
                page.rows[page.count] = item;
                page.count += 1;
            }
            page.status = if (page.count > 0) .done else .no_results;
        }
    };
    for (pages, 0..) |*page, i| {
        threads[i] = @import("../core/workers.zig").spawnLegacy(Fetch.run, .{ &connection, &query_buf, qlen, connection.libraries[i], page, worker_gen }) catch {
            page.status = .unavailable;
            continue;
        };
    }
    // Every launched task is joined before its snapshot/result storage dies.
    for (threads) |thread| if (thread) |running| running.join();
    var published: usize = 0;
    for (pages) |page| {
        noteWorkerOutcome(page.status);
        for (page.rows[0..page.count]) |item| {
            if (published >= 12) break;
            if (pushResult(item)) published += 1;
        }
    }
}

/// One keyless reading-catalog request (Wikisource, Internet Archive texts,
/// VNDB) through the same bounded curl seam their own tabs and the other
/// catalog workers use. These three were the only reading workers still on the
/// in-process client with an 8 s cap; under the search fan-out they reported
/// transport failures for endpoints that answer 200. A null return has already
/// recorded the worker outcome. `post_json` switches to a JSON POST.
fn fetchReadingCatalog(url: []const u8, buf: []u8, post_json: ?[]const u8) ?[]const u8 {
    const policy = @import("search_reading_pure.zig");
    const fetch = @import("reliable_fetch.zig");
    var headers: [8 * 1024]u8 = undefined;
    const json_header = [_]fetch.Header{.{ .name = "Content-Type", .value = "application/json" }};
    const result = fetch.request(url, buf, &headers, .{
        .timeout_secs = policy.CATALOG_TIMEOUT_SECS,
        .user_agent = @import("../core/app_meta.zig").user_agent_with_url,
        .impersonate = false,
        .post_body = post_json,
        .headers = if (post_json != null) &json_header else &.{},
        .cancel_epoch = workerCancellation(),
    });
    if (result.ok()) return result.body;
    if (result.failure != .cancelled) noteWorkerOutcome(policy.catalogFailure(result.failure == .timed_out, result.status));
    return null;
}

fn resolveVisualNovels(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_vndb, .done);
    const pure = @import("vndb_pure.zig");
    var request_buf: [1024]u8 = undefined;
    const request = pure.buildSearchBody(query_buf[0..qlen], 1, &request_buf);
    if (request.len == 0) {
        noteWorkerOutcome(.failed);
        return;
    }
    const buf = alloc.alloc(u8, 512 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buf);
    @import("../core/rate_limit.zig").acquire("vndb", 1.0);
    const body = fetchReadingCatalog("https://api.vndb.org/kana/vn", buf, request) orelse return;
    var schema = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    defer schema.deinit();
    if (schema.value != .object) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const provider_records = schema.value.object.get("results") orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    if (provider_records != .array) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const records = alloc.alloc(pure.Vn, 12) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(records);
    const count = pure.parseVns(body, records);
    for (records[0..count]) |record| {
        var item: ResolvedItem = .{ .source = .vndb };
        copyField(&item.name, &item.name_len, record.title[0..record.title_len]);
        copyField(&item.summary, &item.summary_len, record.description[0..record.description_len]);
        copyField(&item.poster_url, &item.poster_url_len, record.image_url[0..record.image_url_len]);
        if (record.rating > 0 and record.rating <= 100) item.rating = record.rating / 10;
        const url = std.fmt.bufPrint(&item.url, "https://vndb.org/{s}", .{record.id[0..record.id_len]}) catch continue;
        item.url_len = url.len;
        const detail = std.fmt.bufPrint(&item.detail, "VNDB · {s} · Visual novel details", .{record.released[0..record.released_len]}) catch "VNDB";
        item.detail_len = detail.len;
        _ = pushResult(item);
    }
}

fn catalogString(value: std.json.Value, key: []const u8) []const u8 {
    if (value != .object) return "";
    const field = value.object.get(key) orelse return "";
    if (field == .string) return field.string;
    if (field == .array and field.array.items.len > 0 and field.array.items[0] == .string)
        return field.array.items[0].string;
    return "";
}

fn resolveWikiNovels(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_novels, .done);
    const pure = @import("novels_pure.zig");
    var url_buf: [1400]u8 = undefined;
    const url = pure.buildSearchUrl(&url_buf, query_buf[0..qlen], 12, 0) orelse {
        noteWorkerOutcome(.failed);
        return;
    };
    const buf = alloc.alloc(u8, 256 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buf);
    @import("../core/rate_limit.zig").acquire("wikisource", 2.0);
    const body = fetchReadingCatalog(url, buf, null) orelse return;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const query = parsed.value.object.get("query") orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    if (query != .object) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const records = query.object.get("search") orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    if (records != .array) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    for (records.array.items) |record| {
        const title = catalogString(record, "title");
        if (title.len == 0 or title.len > 256) continue;
        var item: ResolvedItem = .{ .source = .novels };
        copyField(&item.name, &item.name_len, title);
        item.summary_len = pure.htmlToText(catalogString(record, "snippet"), &item.summary);
        item.url_len = pure.formatDeepLink(&item.url, "wikisource", "", title).len;
        copyField(&item.detail, &item.detail_len, "Wikisource · Read work");
        if (item.url_len > 0) _ = pushResult(item);
    }
}

fn resolveArchiveNovels(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_novel_archive, .done);
    const pure = @import("novels_pure.zig");
    var raw_buf: [640]u8 = undefined;
    const query = std.fmt.bufPrint(&raw_buf, "title:({s}) AND mediatype:(texts) AND language:(eng) AND format:(DjVuTXT)", .{query_buf[0..qlen]}) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    var enc_buf: [2000]u8 = undefined;
    const encoded = @import("../core/http.zig").urlEncode(query, &enc_buf);
    var url_buf: [2400]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "https://archive.org/advancedsearch.php?q={s}&fl[]=identifier&fl[]=title&fl[]=creator&fl[]=description&rows=12&page=1&output=json", .{encoded}) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    const buf = alloc.alloc(u8, 512 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buf);
    @import("../core/rate_limit.zig").acquire("archive", 1.0);
    const body = fetchReadingCatalog(url, buf, null) orelse return;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const response = parsed.value.object.get("response") orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    if (response != .object) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const records = response.object.get("docs") orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    if (records != .array) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    for (records.array.items) |record| {
        const id = catalogString(record, "identifier");
        const title = catalogString(record, "title");
        if (id.len == 0 or id.len > 512 or title.len == 0 or title.len > 256) continue;
        var item: ResolvedItem = .{ .source = .novels };
        copyField(&item.name, &item.name_len, title);
        item.summary_len = pure.htmlToText(catalogString(record, "description"), &item.summary);
        item.url_len = pure.formatDeepLink(&item.url, "internet_archive", id, title).len;
        var id_buf: [1536]u8 = undefined;
        const encoded_id = @import("../core/http.zig").urlEncode(id, &id_buf);
        const cover = std.fmt.bufPrint(&item.poster_url, "https://archive.org/services/img/{s}", .{encoded_id}) catch "";
        item.poster_url_len = cover.len;
        const author = catalogString(record, "creator");
        var detail_buf: [128]u8 = undefined;
        const detail = if (author.len > 0) std.fmt.bufPrint(&detail_buf, "Internet Archive · {s}", .{author}) catch "Internet Archive" else "Internet Archive · Read work";
        copyField(&item.detail, &item.detail_len, detail);
        if (item.url_len > 0) _ = pushResult(item);
    }
}

fn resolveJellyfin(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_jf, .done);
    const connection = @import("jellyfin.zig").connectionSnapshot();
    if (!connection.connected or connection.server_len == 0 or connection.user_id_len == 0) {
        noteWorkerOutcome(.unavailable);
        return;
    }
    var enc_buf: [768]u8 = undefined;
    const encoded = @import("../core/http.zig").urlEncode(query_buf[0..qlen], &enc_buf);
    var url_buf: [1200]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}/Users/{s}/Items?searchTerm={s}&Limit=10&Recursive=true&IncludeItemTypes=Movie,Series,Episode,Audio&Fields=Overview,UserData,ProviderIds", .{
        std.mem.trimEnd(u8, connection.server[0..connection.server_len], "/"),
        connection.user_id[0..connection.user_id_len],
        encoded,
    }) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    var auth_buffer: [512]u8 = undefined;
    const authorization = @import("jellyfin_pure.zig").authorizationValue(&auth_buffer, connection.token[0..connection.token_len]) orelse return;
    const headers = [_]std.http.Header{.{ .name = "Authorization", .value = authorization }};
    const buf = alloc.alloc(u8, 256 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buf);
    @import("../core/rate_limit.zig").acquire("jellyfin", 5.0);
    const body = @import("../core/http.zig").fetch(url, buf, .{ .timeout_secs = 5, .extra_headers = &headers }) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const entries = parsed.value.object.get("Items") orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    if (entries != .array) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const Field = struct {
        fn string(value: std.json.Value, key: []const u8) []const u8 {
            if (value != .object) return "";
            const field = value.object.get(key) orelse return "";
            return if (field == .string) field.string else "";
        }
        fn number(value: std.json.Value, key: []const u8) f32 {
            if (value != .object) return 0;
            const field = value.object.get(key) orelse return 0;
            return switch (field) {
                .float => @floatCast(field.float),
                .integer => @floatFromInt(field.integer),
                else => 0,
            };
        }
    };
    for (entries.array.items) |entry| {
        const id = Field.string(entry, "Id");
        const name = Field.string(entry, "Name");
        const kind = Field.string(entry, "Type");
        if (id.len == 0 or name.len == 0) continue;
        var item: ResolvedItem = .{ .source = .jellyfin };
        copyField(&item.jf_item_id, &item.jf_item_id_len, id);
        copyField(&item.catalog_kind, &item.catalog_kind_len, kind);
        copyField(&item.url, &item.url_len, id);
        copyField(&item.name, &item.name_len, name);
        copyField(&item.summary, &item.summary_len, Field.string(entry, "Overview"));
        const year = Field.number(entry, "ProductionYear");
        if (year > 0 and year <= 9999) item.year = @intFromFloat(year);
        const rating = Field.number(entry, "CommunityRating");
        if (rating > 0 and rating <= 10) item.rating = rating;
        item.duration_secs = Field.number(entry, "RunTimeTicks") / 10_000_000;
        if (entry == .object) {
            if (entry.object.get("ProviderIds")) |ids| copyField(&item.catalog_imdb, &item.catalog_imdb_len, Field.string(ids, "Imdb"));
            if (entry.object.get("UserData")) |user_data|
                item.resume_position_secs = Field.number(user_data, "PlaybackPositionTicks") / 10_000_000;
        }
        const detail = std.fmt.bufPrint(&item.detail, "Jellyfin · {s}", .{kind}) catch "Jellyfin";
        item.detail_len = detail.len;
        _ = pushResult(item);
    }
}

fn resolvePlex(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_plex, .done);
    const plex = @import("plex.zig");
    if (!plex.isConnected()) {
        noteWorkerOutcome(.unavailable);
        return;
    }

    var found: [20]plex.SearchItem = @as([20]plex.SearchItem, @splat(.{}));
    const response = plex.searchIntoResult(query_buf[0..qlen], &found);
    const count = response.count;
    if (count == 0) {
        noteWorkerOutcome(response.status);
        return;
    }
    for (found[0..count]) |entry| {
        var item = ResolvedItem{ .source = .plex, .year = entry.year };
        if (entry.movie) copyField(&item.catalog_kind, &item.catalog_kind_len, "movie");
        copyField(&item.name, &item.name_len, entry.title[0..entry.title_len]);
        copyField(&item.detail, &item.detail_len, entry.detail[0..entry.detail_len]);
        copyField(&item.url, &item.url_len, entry.identity[0..entry.identity_len]);
        item.resume_position_secs = entry.resume_secs;
        item.duration_secs = entry.duration_secs;
        copyField(&item.fallback_url, &item.fallback_url_len, entry.fallback_part[0..entry.fallback_part_len]);
        _ = pushResult(item);
    }
}

fn resolveInstalledPlugins(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_plugins, .done);
    const plugins = @import("plugins.zig");
    const found = alloc.alloc(plugins.UniversalResult, 24) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(found);
    const count = plugins.searchInstalledInto(query_buf[0..qlen], found);
    if (count == 0) {
        noteWorkerOutcome(.no_results);
        return;
    }
    for (found[0..count]) |entry| {
        var item = ResolvedItem{ .source = .plugin, .plugin_episodes = entry.row.episodes };
        copyField(&item.name, &item.name_len, entry.row.title[0..entry.row.title_len]);
        copyField(&item.poster_url, &item.poster_url_len, entry.row.poster_url[0..entry.row.poster_url_len]);
        copyField(&item.summary, &item.summary_len, entry.row.overview[0..entry.row.overview_len]);
        // Plugin scores are adapter-defined; do not pretend they share /10 units.
        const media_type = entry.row.media_type[0..entry.row.media_type_len];
        const year = entry.row.year[0..entry.row.year_len];
        item.year = std.fmt.parseInt(u16, year, 10) catch 0;
        copyField(&item.catalog_kind, &item.catalog_kind_len, media_type);
        const detail = if (year.len > 0)
            std.fmt.bufPrint(&item.detail, "{s} · {s} · {s}", .{ entry.plugin_name[0..entry.plugin_name_len], media_type, year }) catch entry.plugin_name[0..entry.plugin_name_len]
        else if (media_type.len > 0)
            std.fmt.bufPrint(&item.detail, "{s} · {s}", .{ entry.plugin_name[0..entry.plugin_name_len], media_type }) catch entry.plugin_name[0..entry.plugin_name_len]
        else
            entry.plugin_name[0..entry.plugin_name_len];
        item.detail_len = detail.len;
        item.transport = entry.row.transport;
        if (entry.row.stream_url_len > 0) {
            const source = &entry.row.transport;
            const kind: []const u8 = if (std.mem.startsWith(u8, entry.row.stream_url[0..entry.row.stream_url_len], "magnet:?")) "Torrent" else "Direct stream";
            const direct_detail = std.fmt.bufPrint(&item.detail, "{s} · {s}{s}{s}{s}{s}", .{
                kind,                                    entry.plugin_name[0..entry.plugin_name_len],
                if (source.quality_len > 0) " · " else "",
                source.quality[0..source.quality_len],
                if (source.language_len > 0) " · " else "",
                source.language[0..source.language_len],
            }) catch "Direct stream";
            item.detail_len = direct_detail.len;
            item.quality = detectQuality(source.quality[0..source.quality_len]);
        }
        copyField(&item.url, &item.url_len, entry.row.stream_url[0..entry.row.stream_url_len]);
        copyField(&item.plugin_id, &item.plugin_id_len, entry.plugin_id[0..entry.plugin_id_len]);
        item.provider = search_view.Provider.init(item.plugin_id[0..item.plugin_id_len]);
        copyField(&item.plugin_item_id, &item.plugin_item_id_len, entry.row.id[0..entry.row.id_len]);
        _ = pushResult(item);
    }
}

// ══════════════════════════════════════════════════════════
// Backend: Torrents — nova2.py multi-engine + YTS API
// ══════════════════════════════════════════════════════════

// Main torrent thread: uses nova2.py (same proven engine as Torrent Only tab)
/// Native APIBay search (apibay_pure.zig) for builds without the nova2 engines.
fn resolveApibayNative(query: []const u8) SourceStatus {
    const ab = @import("apibay_pure.zig");
    const base = @import("../core/source_config.zig").get("apibay", "base") orelse return .unavailable;
    var url_buf: [1024]u8 = undefined;
    const url = ab.queryUrl(base, query, 0, &url_buf) orelse return .failed;
    const body_buf = alloc.alloc(u8, 512 * 1024) catch return .failed;
    defer alloc.free(body_buf);
    @import("../core/rate_limit.zig").acquire("apibay", 1.0);
    const body = @import("../core/http.zig").fetch(url, body_buf, .{
        .timeout_secs = ab.FETCH_TIMEOUT_SECS,
        .user_agent = @import("../core/app_meta.zig").user_agent,
    }) orelse return .transport_failed;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return .parse_failed;
    defer parsed.deinit();
    if (parsed.value != .array) return .parse_failed;
    const field = struct {
        fn get(obj: std.json.ObjectMap, key: []const u8) []const u8 {
            const v = obj.get(key) orelse return "";
            return if (v == .string) v.string else "";
        }
    }.get;
    var pushed: usize = 0;
    for (parsed.value.array.items) |entry| {
        if (entry != .object) continue;
        const o = entry.object;
        const r = ab.row(field(o, "name"), field(o, "info_hash"), field(o, "seeders"), field(o, "leechers"), field(o, "size")) orelse continue;
        var item = std.mem.zeroes(ResolvedItem);
        item.source = .torrent;
        item.provider = search_view.Provider.init("apibay");
        const nlen = @min(r.name.len, 255);
        @memcpy(item.name[0..nlen], r.name[0..nlen]);
        item.name_len = nlen;
        var mag_buf: [2048]u8 = undefined;
        const mag = ab.magnet(r, &mag_buf) orelse continue;
        @memcpy(item.url[0..mag.len], mag);
        item.url_len = mag.len;
        item.quality = detectQuality(r.name);
        item.uploaded_ts = std.fmt.parseInt(i64, field(o, "added"), 10) catch 0;
        item.seeds = r.seeds;
        item.leech = r.leech;
        item.size_bytes = r.size;
        const det = std.fmt.bufPrint(&item.detail, "Torrent · APIBay · {d} seeds", .{r.seeds}) catch "Torrent · APIBay";
        item.detail_len = det.len;
        if (pushResult(item)) pushed += 1;
    }
    return if (pushed > 0) .done else .no_results;
}

fn resolveTorrentsNova2(query_buf: [256]u8, qlen: usize) void {
    var outcome: SourceStatus = .done;
    defer {
        finishWorker(&status_torrent, outcome);
        state.wakeUi();
    }

    const query = query_buf[0..qlen];

    // nova2.py requires running from the engines/ parent directory
    const py = @import("../core/pybin.zig").python() orelse {
        // No Python (iOS): the installed apibay endpoint is queried natively so
        // the phone still has a general torrent index for movies and episodes.
        if (comptime @import("../core/platform_pure.zig").mobile) {
            outcome = resolveApibayNative(query);
            return;
        }
        outcome = .unavailable;
        logs.pushLog("error", "resolver", @import("../core/pybin.zig").missingHint(), true);
        return;
    };
    // Same DPI-bypass routing as search.zig: universal search spawns its own
    // nova2, so fixing only the Torrent tab would leave this one going direct.
    var engine_env = @import("dpi_bypass.zig").engineEnv(alloc);
    defer if (engine_env) |*m| m.deinit();
    const argv = [_][]const u8{
        py,    "engines/nova2.py", @import("dpi_bypass_pure.zig").engineTimeoutArg(engine_env != null),
        "all", "all",              query,
    };
    const cancellation = workerCancellation();

    // Keep nova2's incremental rows, but delegate its complete process-tree
    // lifecycle to the shared streaming guard. The epoch is the generation
    // this worker was spawned for: resolve() advances run_gen synchronously,
    // so a replacement search interrupts even a worker blocked on stdout.
    var process = bounded_process.StreamProcess.init(&argv, .{
        .timeout_ms = 180 * 1000,
        .terminate_grace_ms = 500,
        .max_output_bytes = 64 * 1024 * 1024,
        // Use the bundled resource root when installed (GUI launches can have
        // "/" as CWD); null in development preserves the project directory.
        .cwd = state.resourceRoot(),
        .env_map = if (engine_env) |*m| m else null,
        .stderr_behavior = .Ignore,
        .cancel_epoch = cancellation,
        .cancel_flag = @import("../core/workers.zig").quittingSignal(),
    });
    process.start() catch {
        outcome = .unavailable;
        logs.pushLog("error", "resolver", "nova2.py spawn failed", true);
        return;
    };

    // Use the same reader.interface.takeDelimiter pattern that search.zig
    // uses — it's 0.16-native and known to work (drawer search pulls 200+
    // rows reliably). Byte-by-byte reads via our shim were dropping data
    // on pipe WouldBlock + reader-buffer resets.
    var child_reader_buf: [8192]u8 = undefined;
    var reader = process.stdout().?.reader(io_glob.io(), &child_reader_buf);

    var found: usize = 0;
    var scanned: usize = 0;
    var stream_failed = false;
    while (true) {
        const line = reader.interface.takeDelimiter('\n') catch {
            outcome = .parse_failed;
            stream_failed = true;
            process.requestStop();
            break;
        } orelse break;
        scanned += 1;
        if (!process.noteOutput(line.len + 1) or scanned > 100_000) {
            outcome = .parse_failed;
            stream_failed = true;
            logs.pushLog("warn", "resolver", "nova2 exceeded its output budget", true);
            process.requestStop();
            break;
        }
        // The watchdog is what wakes a blocked reader. This in-loop check
        // avoids parsing or publishing one more buffered row after supersession.
        if (cancellation != null and cancellation.?.fired()) {
            process.requestStop();
            break;
        }
        // Per-source health reports share the pipe with the result rows.
        if (@import("source_request.zig").noteHealthLine(line)) continue;
        // Keep consuming the pipe to EOF after the UI has enough rows; this
        // lets nova2 wind down cleanly while process.finish owns final reaping.
        if (found >= 25 or line.len < 10) continue;

        // Parse pipe-delimited: link|name|size|seeds|leech|engine
        var it = std.mem.splitScalar(u8, line, '|');
        const link = it.next() orelse continue;
        const name = it.next() orelse continue;
        const size_str = it.next() orelse continue; // bytes, or "-1" when unknown
        const seeds_str = it.next() orelse continue;
        const leech_str = it.next() orelse continue;
        const engine = it.next() orelse continue;

        if (name.len < 3 or link.len < 5) continue;

        var item = std.mem.zeroes(ResolvedItem);
        item.source = .torrent;

        const nlen = @min(name.len, 255);
        @memcpy(item.name[0..nlen], name[0..nlen]);
        item.name_len = nlen;

        const ulen = @min(link.len, 2047);
        @memcpy(item.url[0..ulen], link[0..ulen]);
        item.url_len = ulen;

        item.quality = detectQuality(name);
        item.seeds = std.fmt.parseInt(u16, seeds_str, 10) catch 0;
        item.leech = std.fmt.parseInt(u16, leech_str, 10) catch 0;
        // nova2's contract is bytes, with -1 for "unknown" — which parses as a
        // huge u64 if read unsigned, so it goes through i64 first.
        item.size_bytes = blk: {
            const v = std.fmt.parseInt(i64, std.mem.trim(u8, size_str, " \t"), 10) catch break :blk 0;
            break :blk if (v > 0) @intCast(v) else 0;
        };

        // Clean engine name from URL
        var eng_buf: [32]u8 = undefined;
        const eng_name = @import("search_meta_pure.zig").novaProviderLabel(engine, &eng_buf);

        item.provider = search_view.Provider.init(eng_name);
        var det: [128]u8 = undefined;
        const dstr = std.fmt.bufPrint(&det, "Torrent · {s} · {s} seeds", .{ eng_name, seeds_str }) catch "Torrent";
        const dlen = @min(dstr.len, 127);
        @memcpy(item.detail[0..dlen], dstr[0..dlen]);
        item.detail_len = dlen;

        if (pushResult(item)) {
            found += 1;
            // The UI is event-driven. Wake it as soon as the first useful row
            // lands (and occasionally after that) so streamed torrent results
            // do not sit invisible until the user moves the mouse.
            if (found == 1 or found % 8 == 0) state.wakeUi();
        }
    }

    // finish() drains whatever remains, reaps the leader, fences descendants,
    // joins the watchdog, and closes the Job/process-group handle exactly once.
    const run = process.finish();

    // A successor owns all live status and result state. finishWorker's locked
    // generation gate is the final defense; returning here also avoids turning
    // an expected cancellation into a noisy source error.
    if (run.cancelled or (cancellation != null and cancellation.?.fired())) return;

    if (run.timed_out) {
        outcome = .timed_out;
        logs.pushLog("warn", "resolver", "nova2 passed its deadline — ending the search with what it returned", true);
    } else if (run.output_limited) {
        outcome = .parse_failed;
    } else if (run.wait_failed) {
        if (!stream_failed) outcome = .failed;
    } else if (run.term) |t| {
        switch (t) {
            .exited => |code| if (code != 0 and !stream_failed) {
                outcome = .failed;
            },
            else => if (!stream_failed) {
                outcome = .failed;
            },
        }
    } else if (!stream_failed) {
        outcome = .failed;
    }
    {
        var slog: [64]u8 = undefined;
        const m = std.fmt.bufPrint(&slog, "nova2 scanned={d} pushed={d}", .{ scanned, found }) catch "nova2";
        logs.pushLog("info", "resolver", m, false);
    }
}

// YTS API — fast movie search (runs in parallel)
fn resolveYts(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_yts, .done);

    const query = query_buf[0..qlen];

    // URL-encode query — percent-encode all non-unreserved bytes ('+' for space)
    var enc: [512]u8 = undefined;
    const enc_q = @import("../core/http.zig").urlEncode(query, &enc);

    // Endpoint migrated to opal-plugins — inert until the user installs "yts".
    const api = @import("../core/source_config.zig").get("yts", "api") orelse {
        noteWorkerOutcome(.unavailable);
        return;
    };

    var url_buf: [512]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}?query_term={s}&limit=8&sort_by=seeds", .{
        api, enc_q,
    }) catch {
        noteWorkerOutcome(.failed);
        return;
    };

    var buf: [64 * 1024]u8 = undefined;
    @import("../core/rate_limit.zig").acquire("yts", 1.0);
    var yts_status: ?std.http.Status = null;
    const yts_started = io_glob.monotonicMilliTimestamp();
    const body = @import("../core/http.zig").fetch(url, &buf, .{
        .timeout_secs = 6,
        .user_agent = @import("../core/app_meta.zig").user_agent,
        .status_out = &yts_status,
    }) orelse {
        // Counts toward the same failure streak the operator watches (only when
        // the installed source has a `base` to repair).
        const failed = @import("source_request.zig").fetchedOutcome(false, yts_status, yts_started, 6, null);
        @import("source_request.zig").noteIndex("yts", failed.failure, failed.status);
        noteWorkerOutcome(.transport_failed);
        return;
    };
    @import("source_request.zig").noteIndex("yts", .none, 200);
    const n = body.len;

    if (n < 50) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    // Parse YTS JSON: find "title_long" and "url" entries
    var pos: usize = 0;
    var found: usize = 0;
    while (pos < n and found < 8) {
        const title_key = "\"title_long\":\"";
        const next = std.mem.indexOf(u8, buf[pos..], title_key) orelse break;
        const abs = pos + next + title_key.len;
        const te = std.mem.indexOfScalarPos(u8, buf[0..n], abs, '"') orelse break;
        const title = buf[abs..te];

        // Find torrent URL in this movie block
        const hash_key = "\"hash\":\"";
        const hash_pos = std.mem.indexOfPos(u8, buf[0..n], te, hash_key) orelse {
            pos = te + 1;
            continue;
        };
        const hs = hash_pos + hash_key.len;
        const he = std.mem.indexOfScalarPos(u8, buf[0..n], hs, '"') orelse {
            pos = te + 1;
            continue;
        };
        const hash = buf[hs..he];

        // Find quality
        var quality_str: []const u8 = "";
        const qkey = "\"quality\":\"";
        if (std.mem.indexOfPos(u8, buf[0..n], te, qkey)) |qp| {
            const qs = qp + qkey.len;
            if (std.mem.indexOfScalarPos(u8, buf[0..n], qs, '"')) |qe| {
                quality_str = buf[qs..qe];
            }
        }

        if (title.len > 2 and hash.len > 5) {
            var item = std.mem.zeroes(ResolvedItem);
            item.source = .torrent;
            item.provider = search_view.Provider.init("yts");
            copyField(&item.catalog_kind, &item.catalog_kind_len, "movie");

            const nlen = @min(title.len, 255);
            @memcpy(item.name[0..nlen], title[0..nlen]);
            item.name_len = nlen;

            // Build magnet link from hash
            var magnet_buf: [512]u8 = undefined;
            const magnet = std.fmt.bufPrint(&magnet_buf, "magnet:?xt=urn:btih:{s}", .{hash}) catch "";
            const ulen = @min(magnet.len, 2047);
            @memcpy(item.url[0..ulen], magnet[0..ulen]);
            item.url_len = ulen;

            item.quality = detectQuality(title);

            var det: [128]u8 = undefined;
            const dstr = std.fmt.bufPrint(&det, "Torrent · YTS · {s}", .{quality_str}) catch "Torrent · YTS";
            const dlen = @min(dstr.len, 127);
            @memcpy(item.detail[0..dlen], dstr[0..dlen]);
            item.detail_len = dlen;

            _ = pushResult(item);
            found += 1;
        }
        pos = he + 1;
    }
}

// ══════════════════════════════════════════════════════════
// Backend: Torznab (self-hosted Jackett / Prowlarr / bitmagnet)
//
// One adapter for the user's OWN self-hosted indexer: it aggregates every
// indexer configured there via the standard Torznab feed, instead of hardcoding
// each tracker. Ships INERT — no endpoint is baked into the binary. The source
// stays silent until the user installs a marker at
// ~/.config/opal/plugins/sources/torznab.json supplying {base, path, apikey,
// indexer}. With no marker, get("torznab","base") is null → this returns
// immediately → zero network activity (neutral-ship).
//
// `path` is a TEMPLATE ("{indexer}" substituted), because "Torznab" names a
// response format, not a URL — each server puts the endpoint somewhere else:
//
//   Jackett    /api/v2.0/indexers/{indexer}/results/torznab/api   (the default)
//   Prowlarr   /{indexer}/api        on :9696, {indexer} = the numeric indexer id
//   bitmagnet  /torznab/api          no indexer segment, no api key
//
// This used to be hardcoded to Jackett's shape, so the source shipped as
// "Torznab / Prowlarr" could not in fact reach Prowlarr (or bitmagnet). URL
// building is routed through torznab_pure.buildSearchUrl and XML item parsing
// through the other torznab_pure helpers.
// ══════════════════════════════════════════════════════════

/// Source ids that speak the Torznab/Newznab protocol. Each is a separate
/// installable entry so the Plugins page can name the thing the user actually
/// runs, instead of making them guess that "Torznab" means their Prowlarr.
///
/// They differ ONLY in the `path` template shipped in the manifest:
///   Jackett    /api/v2.0/indexers/{indexer}/results/torznab/api   (the default)
///   Prowlarr   /api/v1/search for all torrent indexers, or /api/v1/indexer/{indexer}/newznab
///   bitmagnet  /torznab/api
///
/// Every installed one is queried; a user may well run both a generic Torznab
/// endpoint and a Prowlarr. Uninstalled ids cost nothing -- `get(id,"base")`
/// returns null and resolveTorznabId returns immediately.
///
/// `jackett` is deliberately NOT here: the nova2 engine engines/engines/jackett.py
/// already queries it, and listing it would hit the user's Jackett twice on every
/// search. That is the same double-scrape that made the native 1337x resolver
/// worth deleting rather than repairing.
const TORZNAB_IDS = [_][]const u8{ "torznab", "prowlarr", "bitmagnet" };

// ══════════════════════════════════════════════════════════
// Backend: EZTV (JSON API)
//
// EZTV's HTML search is unusable from here and no amount of scraping fixes it:
// `eztvx.to` resets ~90% of connections, and its live mirror is
// Cloudflare-walled AND lists rows that link to `/ep/<id>/` detail pages rather
// than embedding magnets — 50 detail fetches per search, through a browser.
//
// The JSON API answers the same question in one request, with the magnet, seeds,
// peers and byte size inline, and (measured 2026-08-01) is served without a
// wall. It is IMDb-keyed rather than text-searchable, which is why this waited
// on `resolveImdbId` being extracted: the query→IMDb step is the Stremio
// backend's, reused rather than duplicated.
//
// Inert until the user installs the `eztv` source — the endpoint lives in the
// plugin config, never in the binary.
// ══════════════════════════════════════════════════════════

fn resolveEztv(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_eztv, .done);

    const sc = @import("../core/source_config.zig");
    const ez = @import("eztv_api_pure.zig");

    // Presence check only; mirrors.fetch re-reads base + mirrors itself.
    const base_probe = sc.get("eztv", "base") orelse {
        noteWorkerOutcome(.unavailable);
        return;
    };
    if (base_probe.len == 0) {
        noteWorkerOutcome(.unavailable);
        return;
    }

    // No TMDB key is fine: resolveImdbId then asks Cinemeta for the IMDb id.
    const api_key = state.app.tmdb.api_key[0..state.app.tmdb.api_key_len];

    var imdb_buf: [16]u8 = undefined;
    var is_series = false;
    var imdb_outcome: SourceStatus = .no_results;
    const imdb_len = resolveImdbId(query_buf[0..qlen], api_key, &imdb_buf, &is_series, &imdb_outcome);
    if (imdb_len == 0) {
        noteWorkerOutcome(imdb_outcome);
        return;
    }

    // EZTV wants the bare number: `imdb_id=tt6048596` returns an empty list,
    // which reads exactly like "no releases" (see eztv_api_pure.stripTtPrefix).
    const numeric = ez.stripTtPrefix(imdb_buf[0..imdb_len]);
    if (!ez.isNumericId(numeric)) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    // Heap: a full season's feed runs to hundreds of KB, well past what belongs
    // on a spawned worker's stack (CLAUDE.md thread rules).
    const page = alloc.alloc(u8, 512 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(page);

    @import("../core/rate_limit.zig").acquire("eztv", 1.0);

    const Ctx = struct { numeric: []const u8 };
    const ctx = Ctx{ .numeric = numeric };
    const build = struct {
        fn f(cx: Ctx, host: []const u8, url_buf: []u8) ?[]const u8 {
            return ez.buildUrl(host, cx.numeric, 100, url_buf);
        }
    }.f;

    const body = @import("../core/mirrors.zig").fetch("eztv", page, .{
        .timeout_secs = 12,
        .user_agent = @import("../core/app_meta.zig").user_agent,
    }, ctx, build) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    if (body.len < 20) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    var items: [40]ez.Item = undefined;
    const n = ez.parseItems(body, &items);

    for (items[0..n]) |it| {
        var item = std.mem.zeroes(ResolvedItem);
        item.source = .torrent;
        item.provider = search_view.Provider.init("eztv");
        copyField(&item.catalog_kind, &item.catalog_kind_len, "tv");

        const nlen = @min(it.title.len, 255);
        @memcpy(item.name[0..nlen], it.title[0..nlen]);
        item.name_len = nlen;

        const ulen = @min(it.magnet.len, 2047);
        @memcpy(item.url[0..ulen], it.magnet[0..ulen]);
        item.url_len = ulen;

        item.quality = detectQuality(it.title);
        item.uploaded_ts = it.date_released_unix;
        item.seeds = it.seeds;
        item.leech = it.peers;
        item.size_bytes = it.size_bytes;

        var det: [128]u8 = undefined;
        const dstr = std.fmt.bufPrint(&det, "Torrent · EZTV · {d} seeds", .{it.seeds}) catch "Torrent · EZTV";
        const dlen = @min(dstr.len, 127);
        @memcpy(item.detail[0..dlen], dstr[0..dlen]);
        item.detail_len = dlen;

        _ = pushResult(item);
    }
}

fn resolveTorznab(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_torznab, .done);
    const sc = @import("../core/source_config.zig");
    var configured = false;
    for (TORZNAB_IDS) |id| {
        if (sc.get(id, "base")) |base| {
            if (base.len > 0) configured = true;
        }
    }
    if (!configured) {
        noteWorkerOutcome(.unavailable);
        return;
    }
    for (TORZNAB_IDS) |id| resolveTorznabId(id, query_buf, qlen);
}

fn resolveTorznabId(src_id: []const u8, query_buf: [256]u8, qlen: usize) void {
    const query = query_buf[0..qlen];
    const sc = @import("../core/source_config.zig");
    const tz = @import("torznab_pure.zig");

    // Origin and mirror selection are handled by mirrors.fetch().
    var base_buf: [512]u8 = undefined;
    const base = sc.copyValue(src_id, "base", &base_buf) orelse return;
    if (base.len == 0) return;
    var key_buf: [256]u8 = undefined;
    const key = sc.copyValue(src_id, "apikey", &key_buf) orelse "";

    var idx_buf: [64]u8 = undefined;
    const indexer = sc.copyValue(src_id, "indexer", &idx_buf) orelse "";

    // Path template — absent means Jackett's shape, which is what the hardcoded
    // URL used to be, so existing installs are unaffected.
    var path_buf: [512]u8 = undefined;
    const path = sc.copyValue(src_id, "path", &path_buf) orelse "";

    // Percent-encode the query + apikey (both go in the query string) per CLAUDE.md.
    var q_enc: [512]u8 = undefined;
    const enc_q = @import("../core/http.zig").urlEncode(query, &q_enc);
    if (std.mem.eql(u8, src_id, "prowlarr") and (indexer.len == 0 or std.mem.eql(u8, indexer, "all"))) {
        resolveProwlarr(enc_q, key);
        return;
    }
    var k_enc: [512]u8 = undefined;
    const enc_k = @import("../core/http.zig").urlEncode(key, &k_enc);

    // Heap, not stack: a Torznab response with many indexers can be large; keep
    // it off this spawned worker's 512 KB stack.
    const page_buf = alloc.alloc(u8, 256 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(page_buf);

    @import("../core/rate_limit.zig").acquire("torznab", 1.0);

    // Mirror failover: a self-hosted indexer usually has one host, but a user
    // running Jackett on both a LAN box and a VPS can list the second in
    // `mirrors` and searches keep working when the first is down.
    const Ctx = struct {
        path: []const u8,
        indexer: []const u8,
        enc_k: []const u8,
        enc_q: []const u8,
    };
    const ctx = Ctx{ .path = path, .indexer = if (indexer.len == 0) "all" else indexer, .enc_k = enc_k, .enc_q = enc_q };
    const build = struct {
        fn f(cx: Ctx, host: []const u8, url_buf: []u8) ?[]const u8 {
            return tz.buildSearchUrl(host, cx.path, cx.indexer, cx.enc_k, cx.enc_q, url_buf);
        }
    }.f;

    const body = @import("../core/mirrors.zig").fetch(src_id, page_buf, .{
        .timeout_secs = 12,
        .user_agent = @import("../core/app_meta.zig").user_agent,
        .cancel_epoch = workerCancellation(),
    }, ctx, build) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    const n = body.len;
    if (n < 50) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    var pos: usize = 0;
    var found: usize = 0;
    while (found < 20 and pos < n) {
        const item_start = std.mem.indexOfPos(u8, body, pos, "<item>") orelse break;
        const item_end = std.mem.indexOfPos(u8, body, item_start, "</item>") orelse break;
        const block = body[item_start..item_end];
        pos = item_end + 7; // skip "</item>"

        const title = tz.extractTag(block, "<title>", "</title>") orelse continue;
        if (title.len < 2) continue;

        const link = tz.pickLink(block) orelse continue; // magnet or .torrent url
        if (link.len < 8) continue;

        var item = std.mem.zeroes(ResolvedItem);
        item.source = .torrent;
        item.provider = search_view.Provider.init(src_id);

        const nlen = @min(title.len, 255);
        @memcpy(item.name[0..nlen], title[0..nlen]);
        item.name_len = nlen;

        const ulen = @min(link.len, 2047);
        @memcpy(item.url[0..ulen], link[0..ulen]);
        item.url_len = ulen;

        item.quality = detectQuality(title);
        item.seeds = tz.seeders(block);
        // torznab_pure already parses this (<size>, the torznab attr, then the
        // enclosure length) and it was being dropped on the floor.
        item.size_bytes = tz.sizeBytes(block);

        var det: [128]u8 = undefined;
        const dstr = std.fmt.bufPrint(&det, "Torrent · Torznab · {d} seeds", .{item.seeds}) catch "Torrent · Torznab";
        const dlen = @min(dstr.len, 127);
        @memcpy(item.detail[0..dlen], dstr[0..dlen]);
        item.detail_len = dlen;

        _ = pushResult(item);
        found += 1;
    }

    if (found > 0) {
        logs.pushLog("info", "resolver", "torznab results found", false);
    }
}

fn resolveProwlarr(encoded_query: []const u8, key: []const u8) void {
    const tz = @import("torznab_pure.zig");
    const buffer = alloc.alloc(u8, 2 * 1024 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buffer);
    const build = struct {
        fn url(q: []const u8, base: []const u8, out: []u8) ?[]const u8 {
            return tz.prowlarrSearchUrl(base, q, out);
        }
    }.url;
    const headers = [_]std.http.Header{.{ .name = "X-Api-Key", .value = key }};
    const body = @import("../core/mirrors.zig").fetch("prowlarr", buffer, .{
        .timeout_secs = 20,
        .max_response = buffer.len,
        .accept = "application/json",
        .extra_headers = if (key.len == 0) &.{} else &headers,
        .cancel_epoch = workerCancellation(),
    }, encoded_query, build) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    const parsed = std.json.parseFromSlice([]tz.ProwlarrRelease, alloc, body, .{ .ignore_unknown_fields = true }) catch {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    defer parsed.deinit();
    for (parsed.value) |release| {
        const title = release.title orelse continue;
        const link = release.link() orelse continue;
        var item: ResolvedItem = std.mem.zeroes(ResolvedItem);
        if (title.len == 0 or link.len > item.url.len) continue;
        item.source = .torrent;
        item.provider = search_view.Provider.init("prowlarr");
        copyField(&item.name, &item.name_len, title);
        copyField(&item.url, &item.url_len, link);
        item.quality = detectQuality(title);
        item.seeds = @intCast(std.math.clamp(release.seeders orelse 0, 0, std.math.maxInt(u16)));
        item.leech = @intCast(std.math.clamp(release.leechers orelse 0, 0, std.math.maxInt(u16)));
        item.size_bytes = @intCast(@max(0, release.size orelse 0));
        var detail: [128]u8 = undefined;
        const indexer = release.indexer orelse "Prowlarr";
        const description = std.fmt.bufPrint(&detail, "Torrent · {s} · {d} seeds", .{ indexer, item.seeds }) catch "Torrent · Prowlarr";
        copyField(&item.detail, &item.detail_len, description);
        _ = pushResult(item);
    }
}

// ══════════════════════════════════════════════════════════
// Backend: Internet Archive (archive.org public-domain / CC video)
//
// LEGAL, default-on direct-play source — no torrent, no source_config marker.
// advancedsearch.php gives us matching movie items; for each we hit
// metadata/{id} and pick the largest playable video file (archive_pure) so the
// emitted URL is a real https stream mpv can open — NOT the guessed
// "{id}.mp4" form (which 404s on most items). Results ride the .stremio source
// variant (HTTP-direct, plays via mpv load_file in playItem) and the Stremio
// filter pill. All JSON parsing is routed through the tested archive_pure.zig.
// ══════════════════════════════════════════════════════════

fn resolveArchive(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_archive, .done);
    if (qlen == 0) return;

    const ap = @import("archive_pure.zig");
    const http = @import("../core/http.zig");
    const query = query_buf[0..qlen];

    // Intent-aware: a music/audiobook query searches IA's legal audio collections
    // (LibriVox public-domain audiobooks + etree trade-friendly live concerts)
    // and picks an audio file; every other intent keeps the default movies path
    // exactly as-is. The intent is the same global computeMatch reads (set before
    // any worker spawns); worker_gen still guards pushResult against stale waves.
    const audio_mode = ap.isAudioIntent(currentIntent());

    // q value — percent-encode the whole thing (urlEncode handles the spaces,
    // parens and colons IA's Lucene query syntax needs). A broad audio-mediatype
    // filter is deliberately kept OUT of the default query — the audio path is
    // scoped to the two legal collections below.
    var q_raw: [512]u8 = undefined;
    const q_val = if (audio_mode)
        std.fmt.bufPrint(&q_raw, "{s} AND (collection:(librivoxaudio) OR collection:(etree))", .{query}) catch {
            noteWorkerOutcome(.failed);
            return;
        }
    else
        std.fmt.bufPrint(&q_raw, "{s} AND mediatype:(movies)", .{query}) catch {
            noteWorkerOutcome(.failed);
            return;
        };
    var q_enc: [1024]u8 = undefined;
    const enc_q = http.urlEncode(q_val, &q_enc);

    // fl[] param names carry literal brackets (IA expects them); only the q
    // value is user data and is encoded above.
    var url_buf: [1024]u8 = undefined;
    const url = std.fmt.bufPrint(
        &url_buf,
        "https://archive.org/advancedsearch.php?q={s}&fl[]=identifier&fl[]=title&fl[]=year&rows=20&output=json",
        .{enc_q},
    ) catch {
        noteWorkerOutcome(.failed);
        return;
    };

    // Heap the response — keep it off this spawned worker's 512 KB stack.
    const page = alloc.alloc(u8, 256 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(page);

    @import("../core/rate_limit.zig").acquire("archive", 1.0);
    const body = http.fetch(url, page, .{
        .timeout_secs = 8,
        .user_agent = @import("../core/app_meta.zig").user_agent,
    }) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    if (body.len < 30) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    // Reused heap buffer for the per-item metadata fetch (bounded work: we only
    // resolve up to `max_hits` playable items, one extra fetch each).
    const meta_buf = alloc.alloc(u8, 256 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(meta_buf);

    const max_hits = 8;
    var found: usize = 0;
    var it = ap.iterateDocs(body);
    while (it.next()) |doc| {
        if (found >= max_hits) break;
        if (doc.identifier.len == 0 or doc.identifier.len > 512) continue;

        // Resolve the actual playable file via metadata/{id}.
        var meta_url: [640]u8 = undefined;
        var id_enc: [1024]u8 = undefined;
        const enc_id = http.urlEncode(doc.identifier, &id_enc);
        const murl = std.fmt.bufPrint(&meta_url, "https://archive.org/metadata/{s}", .{enc_id}) catch continue;

        @import("../core/rate_limit.zig").acquire("archive", 1.0);
        const meta = http.fetch(murl, meta_buf, .{
            .timeout_secs = 8,
            .user_agent = @import("../core/app_meta.zig").user_agent,
        }) orelse {
            noteWorkerOutcome(.transport_failed);
            continue;
        };
        if (meta.len < 20) {
            noteWorkerOutcome(.parse_failed);
            continue;
        }

        const file_name = if (audio_mode)
            ap.pickBestAudioFile(meta) orelse continue
        else
            ap.pickBestVideoFile(meta) orelse continue;

        // Build the direct-play URL: download/{id}/{file}. Percent-encode each
        // path segment (space→%20, NOT '+', which is literal in a path).
        var url_out: [2048]u8 = undefined;
        var w: usize = 0;
        const prefix = "https://archive.org/download/";
        @memcpy(url_out[0..prefix.len], prefix);
        w = prefix.len;
        w += ap.encodePathSegment(doc.identifier, url_out[w..]);
        if (w < url_out.len) {
            url_out[w] = '/';
            w += 1;
        }
        w += ap.encodePathSegment(file_name, url_out[w..]);
        if (w < 8) continue;

        // Title (fall back to identifier). JSON escapes are rare here; use raw.
        const raw_title = if (doc.title.len > 0) doc.title else doc.identifier;

        var item = std.mem.zeroes(ResolvedItem);
        item.source = .stremio; // HTTP-direct stream — plays via mpv load_file
        const nlen = @min(raw_title.len, 255);
        item.provider = search_view.Provider.init("archive");
        @memcpy(item.name[0..nlen], raw_title[0..nlen]);
        item.name_len = nlen;

        const ulen = @min(w, 2047);
        @memcpy(item.url[0..ulen], url_out[0..ulen]);
        item.url_len = ulen;

        if (ap.itemArtwork(doc.identifier, &item.poster_url)) |cover| item.poster_url_len = cover.len;

        item.quality = detectQuality(raw_title);

        var det: [128]u8 = undefined;
        const label = if (audio_mode) "Internet Archive · Audio" else "Internet Archive";
        const dstr = if (doc.year.len > 0)
            std.fmt.bufPrint(&det, "{s} · {s}", .{ label, doc.year }) catch label
        else
            std.fmt.bufPrint(&det, "{s}", .{label}) catch label;
        const dlen = @min(dstr.len, 127);
        @memcpy(item.detail[0..dlen], dstr[0..dlen]);
        item.detail_len = dlen;

        if (pushResult(item)) found += 1;
    }

    if (found > 0) {
        logs.pushLog("info", "resolver", "archive.org results found", false);
    }
}

/// JSON provider strings need slash unescaping before publishing bounded URLs.
fn copyProviderArtwork(item: *ResolvedItem, raw: []const u8) void {
    if (raw.len > item.poster_url.len) return;
    var decoded: [512]u8 = undefined;
    const n = writeSafeUrl(raw, &decoded);
    @import("cinemeta_pure.zig").copyPublicPoster(item, decoded[0..n]);
}

/// Copy a JSON-string URL into `out`, undoing `\/` and `\\` escapes (MediaWiki's
/// default format=json escapes forward slashes) and rewriting an `http://`
/// prefix to `https://`. Returns bytes written (0 if it wouldn't fit).
fn writeSafeUrl(src: []const u8, out: []u8) usize {
    var tmp: [2048]u8 = undefined;
    var t: usize = 0;
    var i: usize = 0;
    while (i < src.len and t < tmp.len) : (i += 1) {
        if (src[i] == '\\' and i + 1 < src.len and (src[i + 1] == '/' or src[i + 1] == '\\')) {
            tmp[t] = src[i + 1];
            t += 1;
            i += 1;
            continue;
        }
        tmp[t] = src[i];
        t += 1;
    }
    const cleaned = tmp[0..t];
    // Upgrade http:// → https:// (NASA asset URLs, some Commons mirrors).
    var w: usize = 0;
    if (std.mem.startsWith(u8, cleaned, "http://")) {
        const https = "https://";
        if (https.len + (cleaned.len - "http://".len) > out.len) return 0;
        @memcpy(out[0..https.len], https);
        w = https.len;
        const rest = cleaned["http://".len..];
        @memcpy(out[w .. w + rest.len], rest);
        w += rest.len;
    } else {
        if (cleaned.len > out.len) return 0;
        @memcpy(out[0..cleaned.len], cleaned);
        w = cleaned.len;
    }
    return w;
}

// ══════════════════════════════════════════════════════════
// Backend: NASA image/video library (images-api.nasa.gov)
//
// LEGAL, default-on direct-play source — NASA media is public domain. Two-stage
// like Archive: a search returns collection.items[], each pointing at a
// per-asset collection.json we fetch to pick the best playable .mp4. The emitted
// URL is a real https stream mpv opens directly; results ride the .stremio
// source variant + Stremio filter pill. All JSON parsing is routed through the
// tested nasa_pure.zig.
// ══════════════════════════════════════════════════════════

fn resolveNasa(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_nasa, .done);
    if (qlen == 0) return;

    const np = @import("nasa_pure.zig");
    const http = @import("../core/http.zig");
    const query = query_buf[0..qlen];

    var enc: [512]u8 = undefined;
    const enc_q = http.urlEncode(query, &enc);

    var url_buf: [640]u8 = undefined;
    const url = std.fmt.bufPrint(
        &url_buf,
        "https://images-api.nasa.gov/search?q={s}&media_type=video&page_size=10",
        .{enc_q},
    ) catch {
        noteWorkerOutcome(.failed);
        return;
    };

    // Heap the response — keep it off this spawned worker's 512 KB stack.
    const page = alloc.alloc(u8, 256 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(page);

    @import("../core/rate_limit.zig").acquire("nasa", 1.0);
    const body = http.fetch(url, page, .{
        .timeout_secs = 8,
        .user_agent = @import("../core/app_meta.zig").user_agent_with_url,
    }) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    if (body.len < 30) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    // Reused heap buffer for the per-asset collection.json fetch (bounded work).
    const coll_buf = alloc.alloc(u8, 128 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(coll_buf);

    const max_hits = 8;
    var found: usize = 0;
    var it = np.iterateItems(body);
    while (it.next()) |hit| {
        if (found >= max_hits) break;
        if (hit.href.len < 8 or hit.href.len > 1024) continue;
        if (hit.title.len == 0) continue; // no title → can't match query; skip

        // Fetch the asset's collection.json and pick the best .mp4.
        @import("../core/rate_limit.zig").acquire("nasa", 1.0);
        const coll = http.fetch(hit.href, coll_buf, .{
            .timeout_secs = 8,
            .user_agent = @import("../core/app_meta.zig").user_agent_with_url,
        }) orelse {
            noteWorkerOutcome(.transport_failed);
            continue;
        };
        if (coll.len < 5) {
            noteWorkerOutcome(.parse_failed);
            continue;
        }

        const mp4 = np.pickBestMp4(coll) orelse continue;

        var url_out: [2048]u8 = undefined;
        const w = writeSafeUrl(mp4, &url_out);
        if (w < 12) continue;

        var item = std.mem.zeroes(ResolvedItem);
        item.source = .stremio; // HTTP-direct stream — plays via mpv load_file
        const nlen = @min(hit.title.len, 255);
        item.provider = search_view.Provider.init("nasa");
        @memcpy(item.name[0..nlen], hit.title[0..nlen]);
        item.name_len = nlen;

        const ulen = @min(w, 2047);
        @memcpy(item.url[0..ulen], url_out[0..ulen]);
        item.url_len = ulen;

        copyProviderArtwork(&item, hit.thumbnail);
        item.quality = detectQuality(hit.title);

        var det: [128]u8 = undefined;
        const dstr = if (hit.year.len > 0)
            std.fmt.bufPrint(&det, "NASA · {s}", .{hit.year}) catch "NASA"
        else
            std.fmt.bufPrint(&det, "NASA", .{}) catch "NASA";
        const dlen = @min(dstr.len, 127);
        @memcpy(item.detail[0..dlen], dstr[0..dlen]);
        item.detail_len = dlen;

        if (pushResult(item)) found += 1;
    }

    if (found > 0) {
        logs.pushLog("info", "resolver", "NASA library results found", false);
    }
}

// ══════════════════════════════════════════════════════════
// Backend: Wikimedia Commons (commons.wikimedia.org MediaWiki API)
//
// LEGAL, default-on direct-play source — Commons hosts freely-licensed media. A
// SINGLE generator=search query returns query.pages{} where each page's
// imageinfo[0].url is the direct upload.wikimedia.org file (.webm/.ogv, mpv
// native). Results ride the .stremio source variant + Stremio filter pill. A
// descriptive User-Agent is sent per Wikimedia's UA policy. All JSON parsing is
// routed through the tested commons_pure.zig.
// ══════════════════════════════════════════════════════════

fn resolveCommons(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_commons, .done);
    if (qlen == 0) return;

    const cp = @import("commons_pure.zig");
    const http = @import("../core/http.zig");
    const query = query_buf[0..qlen];

    var enc: [512]u8 = undefined;
    const enc_q = http.urlEncode(query, &enc);

    // gsrsearch = "filetype:video <query>"; iiprop separators (|) are %7C.
    var url_buf: [768]u8 = undefined;
    const url = std.fmt.bufPrint(
        &url_buf,
        "https://commons.wikimedia.org/w/api.php?action=query&generator=search" ++
            "&gsrsearch=filetype:video%20{s}&gsrnamespace=6&gsrlimit=10" ++
            "&prop=imageinfo&iiprop=url%7Csize%7Cmime&iiurlwidth=480&format=json",
        .{enc_q},
    ) catch {
        noteWorkerOutcome(.failed);
        return;
    };

    // Heap the response — off this spawned worker's 512 KB stack.
    const page = alloc.alloc(u8, 256 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(page);

    @import("../core/rate_limit.zig").acquire("commons", 1.0);
    const body = http.fetch(url, page, .{
        .timeout_secs = 8,
        // Wikimedia UA policy requires a descriptive, contactable agent.
        .user_agent = @import("../core/app_meta.zig").user_agent_with_url,
    }) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    if (body.len < 30) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    const max_hits = 10;
    var found: usize = 0;
    var it = cp.iteratePages(body);
    while (it.next()) |pg| {
        if (found >= max_hits) break;
        if (pg.url.len < 12 or pg.url.len > 2000) continue;
        if (pg.title.len == 0) continue;

        var url_out: [2048]u8 = undefined;
        const w = writeSafeUrl(pg.url, &url_out);
        if (w < 12) continue;

        var item = std.mem.zeroes(ResolvedItem);
        item.source = .stremio; // HTTP-direct stream — plays via mpv load_file
        const nlen = @min(pg.title.len, 255);
        item.provider = search_view.Provider.init("commons");
        @memcpy(item.name[0..nlen], pg.title[0..nlen]);
        item.name_len = nlen;

        const ulen = @min(w, 2047);
        @memcpy(item.url[0..ulen], url_out[0..ulen]);
        item.url_len = ulen;

        copyProviderArtwork(&item, pg.thumbnail);
        item.quality = detectQuality(pg.title);

        const d = "Wikimedia Commons";
        @memcpy(item.detail[0..d.len], d);
        item.detail_len = d.len;

        if (pushResult(item)) found += 1;
    }

    if (found > 0) {
        logs.pushLog("info", "resolver", "Wikimedia Commons results found", false);
    }
}

// ══════════════════════════════════════════════════════════
// Backend: Anime (ani-cli search)
// ══════════════════════════════════════════════════════════

/// Universal-search title rows from the installed HiAnime source. AllAnime's
/// API sits behind a Cloudflare challenge on many networks; without this the
/// anime source contributed nothing even though HiAnime could play the show.
fn resolveHiAnimeTitles(query: []const u8) void {
    const sc = @import("../core/source_config.zig");
    var base_buf: [256]u8 = undefined;
    const base = std.mem.trimEnd(u8, sc.copyValue("hianime", "base", &base_buf) orelse return, "/");
    if (base.len == 0 or query.len == 0) return;
    var enc: [1024]u8 = undefined;
    var url_buf: [1400]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}/search?keyword={s}", .{ base, @import("../core/http.zig").urlEncode(query, &enc) }) catch return;
    const buf = alloc.alloc(u8, 1024 * 1024) catch return;
    defer alloc.free(buf);
    @import("../core/rate_limit.zig").acquire("hianime", 1.0);
    const body = @import("reliable_fetch.zig").fetch(url, buf, .{ .timeout_secs = 8, .referer = base, .cancel_epoch = workerCancellation() }) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    var titles: [6][256]u8 = undefined;
    var lens: [6]usize = undefined;
    const count = @import("anime_hianime_pure.zig").searchTitles(body, &titles, &lens);
    for (0..count) |i| {
        var item = std.mem.zeroes(ResolvedItem);
        item.source = .anime;
        copyField(&item.name, &item.name_len, titles[i][0..lens[i]]);
        // anime.playEpisode resolves by show name, as for AllAnime rows.
        copyField(&item.url, &item.url_len, titles[i][0..lens[i]]);
        copyField(&item.detail, &item.detail_len, "Anime - hianime");
        _ = pushResult(item);
    }
}

fn resolveAnime(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_anime, .done);
    defer if (!worker_produced and generationIsCurrent(worker_gen)) resolveHiAnimeTitles(query_buf[0..qlen]);

    const query = query_buf[0..qlen];

    // Endpoint migrated to opal-plugins — inert until the user installs "allanime".
    // AllAnime is a scrape-class streaming source, the same class as AnimePahe and
    // the torrent engines, so it ships gated rather than hardcoded in the binary
    // (unlike the Jikan/AniList metadata APIs). No install → no allanime results.
    const sc = @import("../core/source_config.zig");
    const aa_base = sc.get("allanime", "base") orelse {
        if (sc.get("hianime", "base") == null) noteWorkerOutcome(.unavailable);
        return;
    };
    const aa_referer = sc.get("allanime", "referer") orelse aa_base;

    // Escape quotes and backslashes for JSON safety
    var safe_q: [256]u8 = undefined;
    var si: usize = 0;
    for (query) |ch| {
        if (si + 2 > safe_q.len) break;
        if (ch == '"') {
            safe_q[si] = '\\';
            si += 1;
            safe_q[si] = '"';
            si += 1;
        } else if (ch == '\\') {
            safe_q[si] = '\\';
            si += 1;
            safe_q[si] = '\\';
            si += 1;
        } else {
            safe_q[si] = ch;
            si += 1;
        }
    }

    // Use allanime GraphQL API directly (same as anime.zig) — never call ani-cli
    // which would auto-play
    const search_gql = "query( $search: SearchInput $limit: Int $page: Int $translationType: VaildTranslationTypeEnumType $countryOrigin: VaildCountryOriginEnumType ) { shows( search: $search limit: $limit page: $page translationType: $translationType countryOrigin: $countryOrigin ) { edges { _id name availableEpisodes __typename } }}";

    var vars_buf: [512]u8 = undefined;
    const vars = std.fmt.bufPrint(
        &vars_buf,
        "{{\"search\":{{\"allowAdult\":false,\"allowUnknown\":false,\"query\":\"{s}\"}},\"limit\":6,\"page\":1,\"translationType\":\"sub\",\"countryOrigin\":\"ALL\"}}",
        .{safe_q[0..si]},
    ) catch {
        noteWorkerOutcome(.failed);
        return;
    };

    var vars_enc_buf: [1024]u8 = undefined;
    const vars_enc = @import("../core/http.zig").urlEncode(vars, &vars_enc_buf);

    var query_enc_buf: [1024]u8 = undefined;
    const query_enc = @import("../core/http.zig").urlEncode(search_gql, &query_enc_buf);

    var final_url_buf: [2048]u8 = undefined;
    const url = std.fmt.bufPrint(&final_url_buf, "{s}/api?variables={s}&query={s}", .{ std.mem.trimEnd(u8, aa_base, "/"), vars_enc, query_enc }) catch {
        noteWorkerOutcome(.failed);
        return;
    };

    var buf: [64 * 1024]u8 = undefined;
    @import("../core/rate_limit.zig").acquire("allanime", 1.0); // scrape-class — be gentle
    const body = @import("../core/http.zig").fetch(url, &buf, .{
        .timeout_secs = 8,
        .referer = aa_referer,
        .user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:109.0) Gecko/20100101 Firefox/121.0",
    }) orelse {
        noteWorkerOutcome(.transport_failed);
        return;
    };
    const n = body.len;

    if (n < 10) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    // Parse JSON: find "name":"..." entries
    var pos: usize = 0;
    var found: usize = 0;
    while (pos < n and found < 6) {
        const name_key = "\"name\":\"";
        const next = std.mem.indexOf(u8, buf[pos..], name_key) orelse break;
        const abs = pos + next + name_key.len;

        // Find end of name
        var name_end: usize = 0;
        var ni: usize = 0;
        while (abs + ni < n) : (ni += 1) {
            if (buf[abs + ni] == '"' and (ni == 0 or buf[abs + ni - 1] != '\\')) {
                name_end = ni;
                break;
            }
        }
        if (name_end == 0) {
            pos = abs + 1;
            continue;
        }

        const name = buf[abs .. abs + name_end];
        if (name.len > 2 and name.len < 256) {
            var item = std.mem.zeroes(ResolvedItem);
            item.source = .anime;

            const nlen = @min(name.len, 255);
            @memcpy(item.name[0..nlen], name[0..nlen]);
            item.name_len = nlen;
            // Store name as URL (anime.playEpisode needs the anime name)
            @memcpy(item.url[0..nlen], name[0..nlen]);
            item.url_len = nlen;

            const detail = "Anime - allanime";
            @memcpy(item.detail[0..detail.len], detail);
            item.detail_len = detail.len;

            _ = pushResult(item);
            found += 1;
        }
        pos = abs + name_end;
    }
}

// ══════════════════════════════════════════════════════════
// Backend: YouTube (yt-dlp search)
// ══════════════════════════════════════════════════════════

fn resolveYouTube(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_yt, .done);

    const query = query_buf[0..qlen];
    var search_arg: [300]u8 = undefined;
    const sa = std.fmt.bufPrint(&search_arg, "ytsearch10:{s}", .{query}) catch {
        noteWorkerOutcome(.failed);
        return;
    };

    const ytdlp_bin = @import("ytdlp.zig").binary();
    const argv_policy = @import("ytdlp_argv_pure.zig");
    var argv_storage: argv_policy.Argv = undefined;
    const argv = argv_policy.build(ytdlp_bin, sa, .search_json, "", &argv_storage);
    const buf = alloc.alloc(u8, 256 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buf);
    const execution = @import("../core/bounded_process.zig").run(argv, buf, .{ .timeout_ms = 20_000 });
    if (!execution.ok()) {
        noteWorkerOutcome(switch (execution.failure) {
            .spawn => .unavailable,
            .timeout => .timed_out,
            .output_limit, .read => .parse_failed,
            else => .failed,
        });
        return;
    }
    const n = execution.output.len;

    if (n < 10) {
        noteWorkerOutcome(.parse_failed);
        return;
    }

    // Structural parsing accepts compact JSON and reordered yt-dlp fields.
    var lines = std.mem.splitScalar(u8, execution.output, '\n');
    var found: usize = 0;
    while (lines.next()) |line| {
        if (found >= 10) break;
        if (std.mem.trim(u8, line, " \r\t").len == 0) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch {
            noteWorkerOutcome(.parse_failed);
            continue;
        };
        defer parsed.deinit();
        const entry = parsed.value;
        if (entry != .object) continue;
        var item: ResolvedItem = .{ .source = .youtube };
        copyField(&item.name, &item.name_len, catalogString(entry, "title"));
        copyField(&item.summary, &item.summary_len, catalogString(entry, "description"));
        const id = catalogString(entry, "id");
        // A flat extractor may return an ID as `url`; canonical watch URLs
        // remain stable, while expiring media URLs do not belong in search.
        if (id.len > 0 and id.len <= 64) {
            const address: []const u8 = std.fmt.bufPrint(&item.url, "https://www.youtube.com/watch?v={s}", .{id}) catch "";
            item.url_len = address.len;
        } else {
            const address = catalogString(entry, "webpage_url");
            if (address.len <= item.url.len) copyField(&item.url, &item.url_len, address);
        }
        var thumbnail = catalogString(entry, "thumbnail");
        if (thumbnail.len == 0) {
            if (entry.object.get("thumbnails")) |images| {
                if (images == .array) for (images.array.items) |image| {
                    const address = catalogString(image, "url");
                    if (address.len > 0 and address.len <= item.poster_url.len) thumbnail = address;
                };
            }
        }
        var decoded_thumb: [512]u8 = undefined;
        const decoded_len = if (thumbnail.len <= decoded_thumb.len) writeSafeUrl(thumbnail, &decoded_thumb) else 0;
        if (@import("youtube_innertube_pure.zig").searchThumbUrl(id, decoded_thumb[0..decoded_len], &item.poster_url)) |cover| item.poster_url_len = cover.len;
        if (entry.object.get("duration")) |duration| {
            item.duration_secs = switch (duration) {
                .float => @floatCast(@max(0, duration.float)),
                .integer => @floatFromInt(@max(0, duration.integer)),
                else => 0,
            };
        }
        const channel = catalogString(entry, "channel");
        const uploader = catalogString(entry, "uploader");
        const author = if (channel.len > 0) channel else uploader;
        var detail_buf: [128]u8 = undefined;
        const detail = if (author.len > 0)
            std.fmt.bufPrint(&detail_buf, "YouTube · {s}", .{author}) catch "YouTube"
        else
            "YouTube";
        copyField(&item.detail, &item.detail_len, detail);
        if (item.name_len > 0 and item.url_len > 0) {
            _ = pushResult(item);
            found += 1;
        }
    }
}

// ══════════════════════════════════════════════════════════
// Backends: audio verticals (music / radio / podcasts)
//
// These three used to be reachable ONLY from their own tab, so a universal
// search for a song, a station or a show returned nothing. Each worker does
// its own fetch + parse through the vertical's tested *_pure module — it must
// NOT call the tab's search entry point (searchMusic/searchRadio/
// searchPodcasts), which mutates that tab's visible state and would hijack the
// user's browsing while they search for something else.
// ══════════════════════════════════════════════════════════

/// Cap per audio source — the fan-out already competes for MAX_RESULTS slots,
/// and a music query returning 30 rows would bury every video result.
const AUDIO_MAX: usize = 16;

fn resolveLiveTv(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_livetv, .done);
    const query = query_buf[0..qlen];
    if (query.len < 2) return;

    const iptv = @import("iptv.zig");
    const ipure = @import("iptv_pure.zig");
    // IptvChannel is a large fixed-buffer record — heap, not the worker stack.
    const chans = alloc.alloc(ipure.IptvChannel, AUDIO_MAX) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(chans);
    // searchUniversal is tab-INDEPENDENT: it fills `chans` from the ingested
    // catalog (every installed playlist), or from iptv-org's directory before
    // the first ingest, and never touches the Live TV tab's visible rows.
    const found = iptv.searchUniversal(query, chans);
    if (found.route == .unavailable or found.route == .pending) noteWorkerOutcome(.unavailable);
    const n = found.count;

    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ch = chans[i];
        const url = ch.url[0..ch.url_len];
        if (url.len == 0) continue;

        var item = std.mem.zeroes(ResolvedItem);
        item.source = .livetv;
        copyField(&item.name, &item.name_len, ch.name[0..ch.name_len]);
        copyField(&item.url, &item.url_len, url);
        // Carry the channel's play hints — some CDNs 403 without them.
        copyField(&item.http_ua, &item.http_ua_len, ch.user_agent[0..ch.user_agent_len]);
        copyField(&item.http_referrer, &item.http_referrer_len, ch.referrer[0..ch.referrer_len]);
        copyField(&item.poster_url, &item.poster_url_len, ch.logo[0..ch.logo_len]);
        var d: [128]u8 = undefined;
        const detail = if (ch.country_len > 0)
            std.fmt.bufPrint(&d, "Live TV - {s}", .{ch.country[0..ch.country_len]}) catch "Live TV"
        else
            "Live TV";
        copyField(&item.detail, &item.detail_len, detail);
        _ = pushResult(item);
    }
}

fn resolveMusic(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_music, .done);
    const query = query_buf[0..qlen];
    if (query.len == 1) return;
    defer if (query.len > 0 and generationIsCurrent(worker_gen)) {
        resolveInstalledAudio(.openverse, query);
        resolveInstalledAudio(.netlabels, query);
        resolveInstalledAudio(.livemusic, query);
    };
    const music = @import("music_subsonic.zig");
    const mp = @import("music_subsonic_pure.zig");
    var enabled: [5]bool = @splat(false);
    var providers: usize = 0;
    for (&enabled, 0..) |*on, index| {
        on.* = (query.len > 0 or index == music.SRC_SUBSONIC) and music.universalConfigured(@intCast(index));
        if (on.*) providers += 1;
    }
    if (providers == 0) {
        noteWorkerOutcome(.unavailable);
        return;
    }
    const songs = alloc.alloc(mp.MusicSong, AUDIO_MAX) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(songs);
    var visited: usize = 0;
    for (enabled, 0..) |on, index| {
        if (!on) continue;
        if (thread_sink == null and run_gen.load(.acquire) != worker_gen) return;
        const quota = mp.providerQuota(AUDIO_MAX, providers, visited);
        visited += 1;
        const source: u8 = @intCast(index);
        const reply = music.searchIntoWithCancellation(source, query, songs[0..quota], workerCancellation());
        if (reply.status != .done and reply.status != .no_results) noteWorkerOutcome(reply.status);
        for (songs[0..reply.count]) |song| {
            var item: ResolvedItem = .{ .source = .music };
            item.provider = search_view.Provider.init(music.universalProviderName(source));
            copyField(&item.name, &item.name_len, song.title[0..song.title_len]);
            copyField(&item.author, &item.author_len, song.artist[0..song.artist_len]);
            copyField(&item.poster_url, &item.poster_url_len, song.cover[0..song.cover_len]);
            if (source == music.SRC_SUBSONIC or source == music.SRC_JELLYFIN or source == music.SRC_PLEX) {
                const route = mp.universalRoute(&item.url, source, reply.connection, song.id[0..song.id_len], if (source == music.SRC_PLEX) song.play_url[0..song.play_url_len] else "") orelse continue;
                item.url_len = route.len;
            } else copyField(&item.url, &item.url_len, song.play_url[0..song.play_url_len]);
            var detail_buf: [128]u8 = undefined;
            const detail = std.fmt.bufPrint(&detail_buf, "{s} · {s}", .{ music.universalProviderName(source), song.artist[0..song.artist_len] }) catch music.universalProviderName(source);
            copyField(&item.detail, &item.detail_len, detail);
            _ = pushResult(item);
        }
    }
}

fn resolveRadio(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_radio, .done);
    const query = query_buf[0..qlen];
    if (query.len < 2) return;
    defer if (generationIsCurrent(worker_gen)) resolveInstalledAudio(.somafm, query);

    const rp = @import("radio_pure.zig");
    var enc_buf: [512]u8 = undefined;
    const enc = @import("../core/http.zig").urlEncode(query, &enc_buf);
    var url_buf: [640]u8 = undefined;
    const url = rp.buildSearchUrl(enc, 20, 0, &url_buf);
    if (url.len == 0) {
        noteWorkerOutcome(.failed);
        return;
    }

    const buf = alloc.alloc(u8, 512 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buf);
    var captured_headers: [4096]u8 = undefined;
    @import("../core/rate_limit.zig").acquireUrl(url, 1.0);
    const response = @import("reliable_fetch.zig").request(url, buf, &captured_headers, .{
        .timeout_secs = 8,
        .impersonate = false,
        .cancel_epoch = workerCancellation(),
    });
    if (!response.ok()) {
        noteWorkerOutcome(.transport_failed);
        return;
    }
    const body = response.body;

    const stations = alloc.alloc(rp.Station, AUDIO_MAX) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(stations);
    const page = rp.parsePage(alloc, body, stations) orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    const n = page.count;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const s = stations[i];
        // url_resolved is the CDN-resolved stream; `url` is the advertised
        // playlist/redirect fallback.
        const stream = if (s.url_resolved_len > 0)
            s.url_resolved[0..s.url_resolved_len]
        else
            s.url[0..s.url_len];
        if (stream.len == 0) continue;

        var item = std.mem.zeroes(ResolvedItem);
        item.source = .radio;
        item.provider = search_view.Provider.init("Radio Browser");
        copyField(&item.name, &item.name_len, s.name[0..s.name_len]);
        copyField(&item.url, &item.url_len, stream);
        copyField(&item.poster_url, &item.poster_url_len, s.favicon[0..s.favicon_len]);
        copyField(&item.summary, &item.summary_len, s.tags[0..s.tags_len]);
        var d: [128]u8 = undefined;
        const detail = if (s.country_len > 0)
            std.fmt.bufPrint(&d, "Radio - {s}", .{s.country[0..s.country_len]}) catch "Radio"
        else
            "Radio";
        copyField(&item.detail, &item.detail_len, detail);
        _ = pushResult(item);
    }
}

/// Public audio adapters publish owned rows without changing Browse selection.
/// Installed endpoints are copied before I/O so source refresh cannot invalidate
/// the worker's request. Existing catalog failures cannot skip these providers.
fn resolveInstalledAudio(provider: @import("audio_sources_pure.zig").Provider, query: []const u8) void {
    if (!generationIsCurrent(worker_gen)) return;
    var base_buf: [512]u8 = undefined;
    const base = @import("../core/source_config.zig").copyValue(@tagName(provider), "base", &base_buf) orelse return;
    const pure = @import("audio_sources_pure.zig");
    const rows = alloc.alloc(pure.Item, AUDIO_MAX) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(rows);
    const reply = @import("audio_sources.zig").searchIntoWithCancellation(provider, query, rows, base, workerCancellation());
    if (!generationIsCurrent(worker_gen)) return;
    if (reply.status != .done and reply.status != .no_results) noteWorkerOutcome(reply.status);
    for (rows[0..reply.count]) |*row| {
        var item: ResolvedItem = .{
            .source = if (row.kind == .radio) .radio else .music,
            .provider = search_view.Provider.init(@tagName(provider)),
        };
        copyField(&item.name, &item.name_len, row.title[0..row.title_len]);
        copyField(&item.author, &item.author_len, row.artist[0..row.artist_len]);
        copyField(&item.poster_url, &item.poster_url_len, row.cover[0..row.cover_len]);
        copyField(&item.url, &item.url_len, row.play_url[0..row.play_url_len]);
        copyField(&item.summary, &item.summary_len, row.summary[0..row.summary_len]);
        copyField(&item.detail, &item.detail_len, switch (provider) {
            .openverse => "Openverse · Licensed full audio",
            .netlabels => "Archive Netlabels · Full track",
            .somafm => "SomaFM · Live radio",
            .livemusic => "Live Music Archive · Concert recording",
        });
        if (item.url_len > 0) _ = pushResult(item);
    }
}

fn publishPodcastRows(rows: []const @import("podcasts_pure.zig").Podcast, provider: []const u8) void {
    for (rows) |show| {
        if (show.feed_url_len == 0 or show.name_len == 0) continue;
        var item: ResolvedItem = .{ .source = .podcast };
        item.provider = search_view.Provider.init(provider);
        copyField(&item.name, &item.name_len, show.name[0..show.name_len]);
        copyField(&item.author, &item.author_len, show.artist[0..show.artist_len]);
        copyField(&item.poster_url, &item.poster_url_len, show.artwork[0..show.artwork_len]);
        copyField(&item.url, &item.url_len, show.feed_url[0..show.feed_url_len]);
        var detail_buf: [128]u8 = undefined;
        const detail = std.fmt.bufPrint(&detail_buf, "{s} · {s}", .{ provider, show.artist[0..show.artist_len] }) catch provider;
        copyField(&item.detail, &item.detail_len, detail);
        _ = pushResult(item);
    }
}

fn resolvePodcasts(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_podcast, .done);
    const query = query_buf[0..qlen];
    if (query.len < 2) return;
    const pp = @import("podcasts_pure.zig");
    const cfg = @import("../core/source_config.zig");
    const http = @import("../core/http.zig");
    const buffer = alloc.alloc(u8, 512 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buffer);
    const shows = alloc.alloc(pp.Podcast, AUDIO_MAX) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(shows);
    const feeds = alloc.alloc(cfg.FieldSnapshot, 256) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(feeds);
    const feed_count = cfg.copyFields("feed", feeds);
    const rf = @import("reliable_fetch.zig");
    var tally: pp.ProviderTally = .{};
    // A lone unreachable provider is not a source failure; see ProviderTally.
    defer if (tally.transportFailed()) noteWorkerOutcome(.transport_failed);

    // Public directories first: they answer in one request each, so rows paint
    // while the installed feeds are still being probed. curl transport, as the
    // Podcasts tab uses — Apple's hosts do not answer the std.http client.
    var enc_buf: [768]u8 = undefined;
    const encoded = http.urlEncode(query, &enc_buf);
    var url_buf: [1200]u8 = undefined;
    const directories = std.enums.values(pp.Directory);
    // Divide the audio quota fairly across independent public catalogs.
    const directory_quota = AUDIO_MAX / directories.len;
    for (directories) |directory| {
        if (thread_sink == null and run_gen.load(.acquire) != worker_gen) return;
        const url = directory.searchUrl(encoded, directory_quota, &url_buf);
        if (url.len == 0) continue;
        const body = rf.fetch(url, buffer, .{ .timeout_secs = 5, .impersonate = false, .cancel_epoch = workerCancellation() }) orelse {
            tally.failed += 1;
            continue;
        };
        tally.answered += 1;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
            noteWorkerOutcome(.parse_failed);
            continue;
        };
        defer parsed.deinit();
        const count = directory.parse(parsed.value, shows[0..directory_quota]) orelse {
            noteWorkerOutcome(.parse_failed);
            continue;
        };
        publishPodcastRows(shows[0..count], directory.label());
    }

    // Installed feeds: only the show header is needed, so ask for the first
    // 128 KB and keep the head when a server ignores Range. Whole publisher
    // feeds (1-5 MB) overflowed the buffer and every one counted as a transport
    // failure. An explicit partial state exposes feeds skipped by the bound.
    // Feeds whose id or URL names a query word go first, so a show installed
    // beyond the bound is still found; see pp.feedProbeOrder.
    if (feed_count > pp.FEED_PROBE_LIMIT) noteWorkerOutcome(.partial);
    var likely: [256]bool = undefined;
    for (feeds[0..feed_count], 0..) |feed, index| likely[index] = pp.feedLikelyMatches(feed.id[0..feed.id_len], feed.value[0..feed.value_len], query);
    var probe_order: [pp.FEED_PROBE_LIMIT]usize = undefined;
    const probe_count = pp.feedProbeOrder(likely[0..feed_count], &probe_order);
    var installed_count: usize = 0;
    for (probe_order[0..probe_count]) |feed_index| {
        const feed = feeds[feed_index];
        if (thread_sink == null and run_gen.load(.acquire) != worker_gen) return;
        if (installed_count == shows.len) break;
        const url = feed.value[0..feed.value_len];
        if (!pp.isFeedUrl(url)) continue;
        var feed_headers: [16 * 1024]u8 = undefined;
        const reply = rf.request(url, buffer, &feed_headers, .{
            .timeout_secs = 4,
            .impersonate = false,
            .range = pp.FEED_PROBE_RANGE,
            .keep_head_on_overflow = true,
            .cancel_epoch = workerCancellation(),
        });
        if (!reply.ok()) {
            tally.failed += 1;
            continue;
        }
        tally.answered += 1;
        const body = reply.body;
        // General RSS/torrent feeds are not podcast directories.
        if (!pp.isPodcastFeedBody(body, url)) continue;
        const show = pp.parseFeedShow(body, url) orelse {
            noteWorkerOutcome(.parse_failed);
            continue;
        };
        if (std.ascii.findIgnoreCase(show.name[0..show.name_len], query) == null and std.ascii.findIgnoreCase(show.artist[0..show.artist_len], query) == null) continue;
        shows[installed_count] = show;
        installed_count += 1;
    }
    publishPodcastRows(shows[0..installed_count], "Installed RSS");
}

// ══════════════════════════════════════════════════════════
// Backend: Stremio (query installed addons via TMDB IMDB ID)
// ══════════════════════════════════════════════════════════

/// Parse S(\d+)E(\d+) from a query like "from s01e05" (case-insensitive).
/// Sets *season and *episode to 0 if not found.
fn parseSxxEyy(query: []const u8, out_season: *i32, out_episode: *i32) void {
    out_season.* = 0;
    out_episode.* = 0;
    var i: usize = 0;
    while (i < query.len) : (i += 1) {
        if (std.ascii.toLower(query[i]) != 's') continue;
        // Collect digits after 's'
        var se = i + 1;
        while (se < query.len and std.ascii.isDigit(query[se])) se += 1;
        if (se == i + 1) continue; // no digits
        if (se >= query.len or std.ascii.toLower(query[se]) != 'e') continue;
        var ee = se + 1;
        while (ee < query.len and std.ascii.isDigit(query[ee])) ee += 1;
        if (ee == se + 1) continue; // no episode digits
        out_season.* = std.fmt.parseInt(i32, query[i + 1 .. se], 10) catch continue;
        out_episode.* = std.fmt.parseInt(i32, query[se + 1 .. ee], 10) catch continue;
        return;
    }
}

/// The keyless twin of resolveImdbId: Cinemeta's catalog search, accepting only
/// an exact title (and year, when the query has one). An episode token is not
/// part of the title. Never "the first result": a wrong IMDb id would query
/// stream addons for another title.
fn resolveImdbKeyless(
    query: []const u8,
    out_imdb: []u8,
    out_is_series: *bool,
    out_outcome: *SourceStatus,
) usize {
    const kl = @import("keyless_tv_pure.zig");
    const intent = currentIntent();
    out_outcome.* = .no_results;

    // The keyless TV detail page already knows the show's IMDb id.
    const t = &state.app.tmdb;
    if (std.mem.eql(u8, intent, "tv") and t.tv_id > 0 and t.tv_imdb_id_len > 0 and t.tv_imdb_id_len <= out_imdb.len) {
        @memcpy(out_imdb[0..t.tv_imdb_id_len], t.tv_imdb_id[0..t.tv_imdb_id_len]);
        out_is_series.* = true;
        out_outcome.* = .done;
        return t.tv_imdb_id_len;
    }

    var season: i32 = 0;
    var episode: i32 = 0;
    parseSxxEyy(query, &season, &episode);
    const split = kl.splitTitleYear(kl.queryTitle(query));
    if (split.title.len == 0) return 0;

    const only_series = episode > 0 or std.mem.eql(u8, intent, "tv");
    const only_movie = !only_series and std.mem.eql(u8, intent, "movie");
    const kinds = [_][]const u8{ "movie", "series" };
    var enc: [512]u8 = undefined;
    const q = @import("../core/http.zig").urlEncode(split.title, &enc);
    var any_response = false;
    for (kinds) |kind| {
        const is_series = std.mem.eql(u8, kind, "series");
        if (is_series and only_movie) continue;
        if (!is_series and only_series) continue;
        var path_buf: [640]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/catalog/{s}/top/search={s}.json", .{ kind, q }) catch continue;
        const body = @import("tmdb_api.zig").cinemetaApiOwned(path, 1024 * 1024) orelse continue;
        defer alloc.free(body);
        any_response = true;
        const found = kl.pickImdb(alloc, body, split.title, split.year, out_imdb) catch "";
        if (found.len > 0) {
            out_is_series.* = is_series;
            out_outcome.* = .done;
            return found.len;
        }
    }
    if (!any_response) out_outcome.* = .transport_failed;
    return 0;
}

/// Resolve a free-text query to an IMDb id via TMDB, writing it into `out_imdb`
/// and returning its length (0 = could not resolve). `out_is_series` reports
/// whether TMDB classified the match as a TV show.
///
/// Extracted verbatim from resolveStremio so the EZTV backend can reuse it
/// rather than carry a second copy — an IMDb lookup that drifted between two
/// backends would send them after different titles for the same query.
fn resolveImdbId(
    query: []const u8,
    api_key: []const u8,
    out_imdb: []u8,
    out_is_series: *bool,
    out_outcome: *SourceStatus,
) usize {
    if (api_key.len == 0) return resolveImdbKeyless(query, out_imdb, out_is_series, out_outcome);
    var imdb_len: usize = 0;
    out_outcome.* = .no_results;
    const intent = currentIntent();
    const tv_id = state.app.tmdb.tv_id;

    // ── Resolve TMDB ID → IMDB ID ──
    // Fast path when intent="tv": we already know the TMDB TV ID from the detail
    // view — skip the text search, use the stored ID directly for external_ids.

    if (std.mem.eql(u8, intent, "tv") and tv_id > 0) {
        // Direct external_ids lookup — one fewer TMDB API call
        out_is_series.* = true;
        var ext_url: [256]u8 = undefined;
        const eurl = std.fmt.bufPrint(&ext_url, "/3/tv/{d}/external_ids", .{tv_id}) catch {
            out_outcome.* = .failed;
            return 0;
        };
        var buf2: [4096]u8 = undefined;
        @import("../core/rate_limit.zig").acquire("tmdb", 3.0);
        const n2 = @import("tmdb_api.zig").tmdbApiInto(eurl, api_key, &buf2);
        if (n2 == 0) {
            out_outcome.* = .transport_failed;
            return 0;
        }
        if (n2 < 10) {
            out_outcome.* = .parse_failed;
            return 0;
        }
        if (extractStr(buf2[0..n2], "\"imdb_id\":\"")) |imdb| {
            imdb_len = @min(imdb.len, 15);
            @memcpy(out_imdb[0..imdb_len], imdb[0..imdb_len]);
        }
    } else {
        // General path: text search to find TMDB ID, then external_ids
        var enc: [512]u8 = undefined;
        var el: usize = 0;
        for (query) |ch| {
            if (el + 3 >= enc.len) break;
            if (ch == ' ') {
                enc[el] = '+';
                el += 1;
            } else if (ch == '%') {
                enc[el] = '%';
                enc[el + 1] = '2';
                enc[el + 2] = '5';
                el += 3;
            } else if (ch == '&') {
                enc[el] = '%';
                enc[el + 1] = '2';
                enc[el + 2] = '6';
                el += 3;
            } else if (ch == '=') {
                enc[el] = '%';
                enc[el + 1] = '3';
                enc[el + 2] = 'D';
                el += 3;
            } else if (ch == '#') {
                enc[el] = '%';
                enc[el + 1] = '2';
                enc[el + 2] = '3';
                el += 3;
            } else if (ch == '?') {
                enc[el] = '%';
                enc[el + 1] = '3';
                enc[el + 2] = 'F';
                el += 3;
            } else {
                enc[el] = ch;
                el += 1;
            }
        }

        var tmdb_url: [512]u8 = undefined;
        const turl = std.fmt.bufPrint(&tmdb_url, "/3/search/multi?query={s}&page=1", .{enc[0..el]}) catch {
            out_outcome.* = .failed;
            return 0;
        };

        var buf: [32 * 1024]u8 = undefined;
        @import("../core/rate_limit.zig").acquire("tmdb", 3.0);
        const n = @import("tmdb_api.zig").tmdbApiInto(turl, api_key, &buf);
        if (n == 0) {
            out_outcome.* = .transport_failed;
            return 0;
        }
        if (n < 20) {
            out_outcome.* = .parse_failed;
            return 0;
        }

        var tmdb_id: [16]u8 = undefined;
        var tmdb_id_len: usize = 0;
        var media_type: [16]u8 = undefined;
        var media_type_len: usize = 0;

        if (extractNumStr(buf[0..n], "\"id\":")) |id_str| {
            const clen = @min(id_str.len, 15);
            @memcpy(tmdb_id[0..clen], id_str[0..clen]);
            tmdb_id_len = clen;
        }
        if (extractStr(buf[0..n], "\"media_type\":\"")) |mt| {
            const mtl = @min(mt.len, 15);
            @memcpy(media_type[0..mtl], mt[0..mtl]);
            media_type_len = mtl;
        }
        if (tmdb_id_len == 0) {
            const clean_empty = std.mem.indexOf(u8, buf[0..n], "\"results\":[]") != null or
                std.mem.indexOf(u8, buf[0..n], "\"results\": []") != null;
            out_outcome.* = if (clean_empty) .no_results else .parse_failed;
            return 0;
        }

        const mt_str = if (media_type_len > 0) media_type[0..media_type_len] else "movie";
        out_is_series.* = std.mem.eql(u8, mt_str, "tv");

        var ext_url: [256]u8 = undefined;
        const eurl = std.fmt.bufPrint(&ext_url, "/3/{s}/{s}/external_ids", .{ mt_str, tmdb_id[0..tmdb_id_len] }) catch {
            out_outcome.* = .failed;
            return 0;
        };

        var buf2: [4096]u8 = undefined;
        @import("../core/rate_limit.zig").acquire("tmdb", 3.0);
        const n2 = @import("tmdb_api.zig").tmdbApiInto(eurl, api_key, &buf2);
        if (n2 == 0) {
            out_outcome.* = .transport_failed;
            return 0;
        }
        if (n2 < 10) {
            out_outcome.* = .parse_failed;
            return 0;
        }

        if (extractStr(buf2[0..n2], "\"imdb_id\":\"")) |imdb| {
            imdb_len = @min(imdb.len, 15);
            @memcpy(out_imdb[0..imdb_len], imdb[0..imdb_len]);
        }
    }

    if (imdb_len > 0) out_outcome.* = .done;
    return imdb_len;
}

fn selectedMovieImdb(movie: *const state.TmdbItem, buf: *[16]u8) []const u8 {
    if (movie.imdb_id_len > 0) return movie.imdb_id[0..movie.imdb_id_len];
    const api = @import("tmdb_api.zig");
    const known = @import("../core/db.zig").movieImdbId(movie.id, buf);
    if (known.len > 0) return known;
    const key = state.app.tmdb.api_key[0..state.app.tmdb.api_key_len];
    if (key.len == 0) return api.resolveImdb(.movie, movie.id, movie.title[0..movie.title_len], buf);
    const listed = api.knownImdb(.movie, movie.id, buf);
    if (listed.len > 0) return listed;
    var path_buf: [96]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/3/movie/{d}/external_ids", .{movie.id}) catch return "";
    @import("../core/rate_limit.zig").acquire("tmdb", 3.0);
    const body = api.tmdbApiOwned(path, key, 16 * 1024) orelse {
        noteWorkerOutcome(.transport_failed);
        return "";
    };
    defer alloc.free(body);
    const id = @import("omdb_pure.zig").extractImdbId(body) orelse return "";
    return @import("omdb_pure.zig").normalizeImdbId(id, buf) orelse "";
}

fn resolveStremio(query_buf: [256]u8, qlen: usize) void {
    defer finishWorker(&status_stremio, .done);

    const stremio = @import("stremio.zig");
    const stremio_pure = @import("stremio_pure.zig");
    // Neutral: query only the Stremio addons the user has installed via the
    // plugin manager (re-read each search so installs/uninstalls take effect).
    var buffer: [stremio.installed_addons.len]stremio.Addon = undefined;
    const addons = stremio.readInstalledAddons(&buffer);
    if (addons.len == 0) {
        noteWorkerOutcome(.unavailable);
        return;
    }

    if (thread_sink == null) {
        lifecycle_mutex.lock();
        const film = if (worker_gen == run_gen.load(.acquire)) active_movie else null;
        lifecycle_mutex.unlock();
        if (film) |movie| {
            var imdb_buf: [16]u8 = undefined;
            const imdb = selectedMovieImdb(&movie, &imdb_buf);
            if (imdb.len == 0) return;
            // Enrich only this wave, before its addon rows are checked. A stream
            // named just "1080p" is a match when its request used this film's ID.
            lifecycle_mutex.lock();
            if (worker_gen != run_gen.load(.acquire)) {
                lifecycle_mutex.unlock();
                return;
            }
            copyField(&active_movie.?.imdb_id, &active_movie.?.imdb_id_len, imdb);
            lifecycle_mutex.unlock();
            _ = queryStremioAddons(addons, &.{"movie"}, imdb);
            return;
        }
    }

    const query = query_buf[0..qlen];
    // No TMDB key is fine: resolveImdbId then asks Cinemeta for the IMDb id.
    const api_key = state.app.tmdb.api_key[0..state.app.tmdb.api_key_len];

    // Parse season/episode from query (e.g. "from s01e05" → season=1, episode=5)
    var ep_season: i32 = 0;
    var ep_episode: i32 = 0;
    parseSxxEyy(query, &ep_season, &ep_episode);

    // ── Resolve TMDB ID → IMDB ID (shared with the EZTV backend) ──
    var imdb_id: [16]u8 = undefined;
    var is_series = false;
    var imdb_outcome: SourceStatus = .no_results;
    const imdb_len = resolveImdbId(query, api_key, &imdb_id, &is_series, &imdb_outcome);

    // Anime with no IMDb id (or an explicit anime intent) is addressed by Kitsu
    // id instead. A query that did resolve to tt… never pays for this lookup.
    var kitsu_tried = false;
    if (stremio_pure.wantsKitsu(imdb_len > 0, currentIntent())) {
        kitsu_tried = true;
        if (resolveStremioKitsu(addons, query, ep_season, ep_episode)) return;
    }

    if (imdb_len == 0) {
        noteWorkerOutcome(imdb_outcome);
        return;
    }

    // Stremio series streams need {imdb_id}:{season}:{episode} per the protocol
    var id_buf: [48]u8 = undefined;
    const stream_id = stremio_pure.imdbStreamId(&id_buf, imdb_id[0..imdb_len], is_series, ep_season, ep_episode) orelse return;
    const types = [_][]const u8{if (is_series) "series" else "movie"};
    const rows = queryStremioAddons(addons, &types, stream_id);
    // An anime the IMDb route found but no addon had streams for is retried by
    // Kitsu id; see stremio_pure.wantsKitsuFallback.
    if (stremio_pure.wantsKitsuFallback(rows, kitsu_tried)) _ = resolveStremioKitsu(addons, query, ep_season, ep_episode);
}

/// Kitsu route: one catalog lookup turns the title into `kitsu:<id>[:<episode>]`,
/// then the addons that declare the kitsu prefix are queried. Returns true when
/// the Kitsu id was resolved and the addons were asked (or the search was
/// superseded) — the caller then skips the IMDb route.
fn resolveStremioKitsu(addons: []const @import("stremio.zig").Addon, query: []const u8, season: i32, episode: i32) bool {
    const stremio = @import("stremio.zig");
    const sp = @import("stremio_pure.zig");
    const kl = @import("keyless_tv_pure.zig");

    // No installed addon speaks kitsu ids → no lookup request at all.
    // (Manifest answers are cached per process by stremio.servesStream.)
    var any_kitsu = false;
    probe: for (addons) |*addon| {
        for ([_][]const u8{ "anime", "series", "movie" }) |media_type| {
            const serves = stremio.servesStream(addon.url[0..addon.url_len], media_type, sp.kitsu_probe_id) orelse break;
            if (serves) {
                any_kitsu = true;
                break :probe;
            }
        }
    }
    if (!any_kitsu) return false;
    if (thread_sink == null and run_gen.load(.acquire) != worker_gen) return true;

    // "Title s02e05" → "Title Season 2"; a trailing year is tried both ways
    // against the one response ("Akira 1988" vs a title that ends in a number).
    const full = kl.queryTitle(query);
    const split = kl.splitTitleYear(full);
    var lookup_buf: [300]u8 = undefined;
    const lookup = sp.kitsuLookupTitle(&lookup_buf, split.title, season) orelse return false;
    var url_buf: [1024]u8 = undefined;
    const url = sp.kitsuSearchUrl(&url_buf, lookup) orelse return false;

    const buf = alloc.alloc(u8, sp.max_kitsu_response) catch return false;
    defer alloc.free(buf);
    @import("../core/rate_limit.zig").acquire("kitsu", 2.0);
    const body = @import("../core/http.zig").fetch(url, buf, .{ .timeout_secs = sp.kitsu_timeout_secs, .max_response = buf.len }) orelse return false;
    if (thread_sink == null and run_gen.load(.acquire) != worker_gen) return true;

    var full_buf: [300]u8 = undefined;
    const full_title = sp.kitsuLookupTitle(&full_buf, full, season) orelse return false;
    var match_found = sp.pickKitsu(alloc, body, full_title) orelse sp.pickKitsu(alloc, body, lookup);
    var variant: usize = 1; // variant 0 is the lookup title itself
    while (match_found == null) : (variant += 1) {
        var variant_buf: [300]u8 = undefined;
        const name = sp.kitsuSeasonVariant(&variant_buf, split.title, season, variant) orelse break;
        match_found = sp.pickKitsu(alloc, body, name);
    }
    const match = match_found orelse return false;

    var id_buf: [32]u8 = undefined;
    const stream_id = sp.kitsuStreamId(&id_buf, match, episode) orelse return false;
    const types = sp.kitsuTypes(match.is_movie);
    _ = queryStremioAddons(addons, &types, stream_id);
    return true;
}

/// Ask every installed addon that declares a stream resource for `stream_id`
/// (under the first of `types` it serves) and publish its rows.
fn queryStremioAddons(addons: []const @import("stremio.zig").Addon, types: []const []const u8, stream_id: []const u8) usize {
    var published: usize = 0;
    const stremio = @import("stremio.zig");
    const stremio_pure = @import("stremio_pure.zig");
    for (addons) |*addon| {
        if (workerCancellation()) |token| if (token.fired()) return published;
        const base = addon.url[0..addon.url_len];

        // Catalog/meta/subtitle addons have no stream endpoint; asking them
        // returned 404 and branded the whole source a transport failure.
        var media_type: ?[]const u8 = null;
        var manifest_down = false;
        for (types) |candidate| {
            const serves = stremio.servesStream(base, candidate, stream_id) orelse {
                manifest_down = true;
                break;
            };
            if (serves) {
                media_type = candidate;
                break;
            }
        }
        if (manifest_down) {
            noteWorkerOutcome(.transport_failed); // manifest unreachable: addon is down
            continue;
        }

        var stream_url: [512]u8 = undefined;
        const surl = stremio_pure.streamUrl(&stream_url, base, media_type orelse continue, stream_id) orelse continue;

        // Heap + 1 MB: Torrentio's list for a popular title is ~300 KB, which
        // overflowed the old 64 KB stack buffer into a null (failed) fetch.
        const sbuf = alloc.alloc(u8, stremio_pure.max_stream_response) catch continue;
        defer alloc.free(sbuf);
        @import("../core/rate_limit.zig").acquire("stremio", 2.0); // third-party addons (distinct hosts) — be gentle
        var http_status: ?std.http.Status = null;
        const s_body = @import("../core/http.zig").fetch(surl, sbuf, .{ .timeout_secs = 8, .max_response = sbuf.len, .status_out = &http_status }) orelse {
            const code: ?u16 = if (http_status) |st| @as(u16, @backingInt(st)) else null;
            noteWorkerOutcome(stremio_pure.streamHttpOutcome(code));
            continue;
        };
        const sn = s_body.len;

        if (sn < 20) {
            noteWorkerOutcome(.parse_failed);
            continue;
        }

        const parsed = alloc.alloc(@import("stream_source_pure.zig").Source, 32) catch continue;
        defer alloc.free(parsed);
        const count = @import("stream_source_pure.zig").parseStreams(alloc, sbuf[0..sn], parsed) orelse {
            noteWorkerOutcome(.parse_failed);
            continue;
        };
        for (parsed[0..count]) |source| {
            var item = ResolvedItem{ .source = .stremio, .transport = source, .seeds = source.seeds };
            if (std.mem.eql(u8, media_type.?, "movie") and @import("media_identity_pure.zig").parseImdb(stream_id) != null) {
                copyField(&item.catalog_imdb, &item.catalog_imdb_len, stream_id);
                copyField(&item.catalog_kind, &item.catalog_kind_len, "movie");
            }
            copyField(&item.url, &item.url_len, source.url[0..source.url_len]);
            const name = if (source.title_len > 0) source.title[0..source.title_len] else addon.name[0..addon.name_len];
            copyField(&item.name, &item.name_len, name);
            item.provider = search_view.Provider.init(addon.name[0..addon.name_len]);
            const kind: []const u8 = if (std.mem.startsWith(u8, item.url[0..item.url_len], "magnet:?")) "Torrent" else "Direct stream";
            const detail = std.fmt.bufPrint(&item.detail, "{s} · {s}{s}{s}{s}{s}", .{
                kind,                                    addon.name[0..addon.name_len],
                if (source.quality_len > 0) " · " else "",
                source.quality[0..source.quality_len],
                if (source.language_len > 0) " · " else "",
                source.language[0..source.language_len],
            }) catch kind;
            item.detail_len = detail.len;
            item.quality = detectQuality(item.name[0..item.name_len]);
            if (item.quality == 0) item.quality = detectQuality(source.quality[0..source.quality_len]);
            _ = pushResult(item);
            published += 1;
        }
    }
    return published;
}

// ══════════════════════════════════════════════════════════
// Play a resolved item
// ══════════════════════════════════════════════════════════

pub fn playItem(idx: usize) void {
    results_mutex.lock();
    if (idx >= result_count) {
        results_mutex.unlock();
        return;
    }
    const item = results[idx];
    results_mutex.unlock();
    playResolvedItem(&item);
}

/// Copy of `item` with its `pick`-th folded source (see pushInto) promoted to
/// primary and the others kept as fallbacks, in order. Pure reorder lives in
/// resolver_dedup_pure.promoteSource.
pub fn withSource(item: *const ResolvedItem, pick: usize) ResolvedItem {
    var out = item.*;
    const order = @import("resolver_dedup_pure.zig").promoteSource(
        item.url[0..item.url_len],
        item.fallback_url[0..item.fallback_url_len],
        item.fallback_url_2[0..item.fallback_url_2_len],
        pick,
    );
    copyField(&out.url, &out.url_len, order[0]);
    copyField(&out.fallback_url, &out.fallback_url_len, order[1]);
    copyField(&out.fallback_url_2, &out.fallback_url_2_len, order[2]);
    return out;
}

/// URL of the row's `i`-th folded source (i < sourceCount), in the same order
/// withSource/promoteSource index them. Slice into `item`.
pub fn sourceUrl(item: *const ResolvedItem, i: usize) []const u8 {
    const order = @import("resolver_dedup_pure.zig").promoteSource(
        item.url[0..item.url_len],
        item.fallback_url[0..item.fallback_url_len],
        item.fallback_url_2[0..item.fallback_url_2_len],
        0,
    );
    return if (i < order.len) order[i] else "";
}

/// Folded source count for a result row (primary + fallbacks). Only sources
/// pushInto folds (fallbackCompatible) count; Plex's fallback_url is its own
/// direct-part transport for the same row, not an alternate source.
pub fn sourceCount(item: *const ResolvedItem) usize {
    switch (item.source) {
        .youtube, .stremio, .local, .music, .radio => {},
        else => return @intFromBool(item.url_len > 0),
    }
    return @import("resolver_dedup_pure.zig").sourceCount(
        item.url[0..item.url_len],
        item.fallback_url[0..item.fallback_url_len],
        item.fallback_url_2[0..item.fallback_url_2_len],
    );
}

fn providerIdentity(item: *const ResolvedItem) []const u8 {
    return if (item.plugin_id_len > 0) item.plugin_id[0..item.plugin_id_len] else if (item.provider.len > 0) item.provider.name() else @tagName(item.source);
}

pub fn isPreferred(item: *const ResolvedItem) bool {
    const db = @import("../core/db.zig");
    var key_buf: [64]u8 = undefined;
    const key = @import("source_preference_pure.zig").key(item.preference_query[0..item.preference_query_len], &key_buf) orelse return false;
    const stmt = db.prepare("SELECT value FROM config WHERE key = ?") orelse return false;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, key);
    if (db.step(stmt) != 100) return false;
    const value = db.columnText(stmt, 0) orelse return false;
    return std.mem.eql(u8, value, providerIdentity(item));
}

pub fn rememberProvider(item: *const ResolvedItem, remember: bool) void {
    if (state.app.incognito_mode) {
        state.showToast("Source preferences are not saved in private mode");
        return;
    }
    const db = @import("../core/db.zig");
    var key_buf: [64]u8 = undefined;
    const key = @import("source_preference_pure.zig").key(item.preference_query[0..item.preference_query_len], &key_buf) orelse return;
    const stmt = db.prepare(if (remember) "INSERT OR REPLACE INTO config(key,value) VALUES(?,?)" else "DELETE FROM config WHERE key = ?") orelse return;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, key);
    if (remember) db.bindText(stmt, 2, providerIdentity(item));
    if (db.step(stmt) != 101) {
        state.showToast("Could not save source preference");
        return;
    }
    results_mutex.lock();
    for (results[0..result_count]) |*row| row.preferred = isPreferred(row);
    std.sort.insertion(ResolvedItem, results[0..result_count], {}, relevanceBefore);
    results_revision +%= 1;
    results_mutex.unlock();
    state.showToast(if (remember) "Preferred provider saved for this title" else "Provider preference cleared");
}

const Recovery = struct { address: usize, lifetime: u64, serial: u64, position: f64, query: [256]u8, query_len: usize };
var recovery: ?Recovery = null;
var recovery_mutex: @import("../core/sync.zig").Mutex = .{};

pub fn chooseAnotherSource(pl: *@import("../player/player.zig").MediaPlayer) bool {
    if (pl.source_search_query_len == 0) return false;
    recovery_mutex.lock();
    recovery = .{ .address = @intFromPtr(pl), .lifetime = pl.lifetime_id, .serial = pl.load_serial, .position = if (pl.last_seen_pos > 0) pl.last_seen_pos else pl.last_good_pos_secs, .query = pl.source_search_query, .query_len = pl.source_search_query_len };
    recovery_mutex.unlock();
    @import("search.zig").recoverSourceQuery(pl.source_search_query[0..pl.source_search_query_len]);
    state.navigateToTab(.Search);
    state.showToast("Choose another source. Your playback position is kept.");
    return true;
}

pub fn playResolvedItem(item: *const ResolvedItem) void {
    var resume_at: ?f64 = null;
    recovery_mutex.lock();
    const saved_recovery = recovery;
    recovery = null;
    recovery_mutex.unlock();
    if (saved_recovery) |pending| {
        if (std.mem.eql(u8, pending.query[0..pending.query_len], item.preference_query[0..item.preference_query_len])) {
            for (state.app.players.items, 0..) |pl, idx| {
                if (@intFromPtr(pl) == pending.address and pl.lifetime_id == pending.lifetime and pl.load_serial == pending.serial) {
                    state.app.active_player_idx = idx;
                    resume_at = @import("../player/playback_load_pure.zig").saneResumePosition(pending.position);
                    break;
                }
            }
        }
    }
    defer {
        if (state.app.active_player_idx < state.app.players.items.len) {
            const pl = state.app.players.items[state.app.active_player_idx];
            if (item.preference_query_len > 0) {
                pl.source_search_query = item.preference_query;
                pl.source_search_query_len = item.preference_query_len;
            }
            if (pl.plugin_retry_pending) {
                pl.plugin_resume_secs = resume_at;
                pl.setNowPlaying(item.poster_url[0..item.poster_url_len], item.name[0..item.name_len], item.detail[0..item.detail_len]);
            }
        }
    }
    switch (item.source) {
        .jellyfin => {
            const jf = @import("jellyfin.zig");
            const position = item.resume_position_secs;
            const resume_secs: ?f64 = if (@import("../player/watch_history_pure.zig").resumeEligible(position, item.duration_secs)) position else null;
            jf.playItemWithMetadata(item.jf_item_id[0..item.jf_item_id_len], item.name[0..item.name_len], resume_secs);
            state.gotoPlayer();
        },
        .plex => @import("plex.zig").playSearchItem(
            item.url[0..item.url_len],
            item.fallback_url[0..item.fallback_url_len],
            item.name[0..item.name_len],
            item.resume_position_secs,
            item.duration_secs,
        ),
        .plugin => {
            const url = item.url[0..item.url_len];
            if (std.mem.startsWith(u8, url, "magnet:?")) {
                @import("search.zig").loadTorrentToPlayer(url);
            } else if (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://")) {
                @import("browser.zig").playDirect(.{ .url = url, .title = item.name[0..item.name_len], .user_agent = item.transport.user_agent[0..item.transport.user_agent_len], .prepared_header_fields = item.transport.header_fields[0..item.transport.header_fields_len], .resume_position_secs = resume_at, .source_search_query = item.preference_query[0..item.preference_query_len] });
            } else {
                @import("plugins.zig").runPluginResolveById(
                    item.plugin_id[0..item.plugin_id_len],
                    item.plugin_item_id[0..item.plugin_item_id_len],
                    "1",
                );
            }
        },
        .torrent => {
            // Central chokepoint for torrent playback from universal results —
            // row clicks and play buttons all land here, so a scam-flagged
            // name (exe/scr "movie", archive bait, …) is refused in one place.
            const risk = @import("torrent_risk_pure.zig").assess(
                item.name[0..item.name_len],
                @floatFromInt(item.size_bytes),
            );
            if (risk.risk == .block) {
                var tb: [160]u8 = undefined;
                const msg = std.fmt.bufPrint(&tb, "Blocked scam torrent: {s}", .{risk.reason}) catch "Blocked scam torrent";
                state.showToastTyped(msg, .err);
                @import("../core/logs.zig").pushLog("warn", "search", msg, false);
                return;
            }
            // URL is a 1337x detail page — need to resolve magnet
            // For now, load directly (the search.zig loadTorrentToPlayer handles magnets)
            const url = item.url[0..item.url_len];
            if (std.mem.startsWith(u8, url, "magnet:") or
                std.mem.startsWith(u8, url, "http://") or
                std.mem.startsWith(u8, url, "https://"))
            {
                // loadTorrentToPlayer handles magnets directly and resolves
                // http(s) detail-page URLs to a magnet in the background.
                const search = @import("search.zig");
                search.loadTorrentToPlayer(url);
            } else {
                state.showToast("Open in browser to get magnet link");
            }
        },
        .anime => {
            const anime = @import("anime.zig");
            anime.searchAnime(item.name[0..item.name_len]);
            state.navigateToTab(.Anime);
        },
        .comics => {
            // Load the issue and reveal the Browse › Comics reader (comics read
            // inside the Comics tab now, not the player route).
            const comics = @import("comics.zig");
            if (std.mem.eql(u8, item.provider.name(), "mangadex"))
                comics.searchComics(item.name[0..item.name_len])
            else
                comics.loadComic(item.url[0..item.url_len]);
            state.navigateToTab(.Comics);
        },
        .tmdb => {
            const kind = item.catalog_kind[0..item.catalog_kind_len];
            if (std.mem.eql(u8, kind, "tv") and item.catalog_id != 0) {
                @import("tmdb.zig").openTvDetailByIdentity(
                    item.catalog_id,
                    item.catalog_imdb[0..item.catalog_imdb_len],
                    item.name[0..item.name_len],
                    "",
                );
            } else {
                // Movie metadata opens its real catalog page; never re-submit
                // the same universal query in a navigation loop.
                var address: [256]u8 = undefined;
                const imdb_id = item.catalog_imdb[0..item.catalog_imdb_len];
                const url: []const u8 = if (imdb_id.len > 2 and std.mem.startsWith(u8, imdb_id, "tt"))
                    std.fmt.bufPrint(&address, "https://www.imdb.com/title/{s}/", .{imdb_id}) catch ""
                else if (item.catalog_id > 0)
                    std.fmt.bufPrint(&address, "https://www.themoviedb.org/movie/{d}", .{item.catalog_id}) catch ""
                else
                    "";
                if (url.len > 0) @import("../ui/settings.zig").openExternal(url) else state.showToast("Catalog details unavailable");
            }
        },
        .opds => @import("opds.zig").openCatalogEntry(item.opds_entry, item.opds_connection_identity),
        .novels => @import("novels.zig").openDeepLink(item.url[0..item.url_len]),
        .audiobooks => {
            const prefix = "abs://item/";
            const url = item.url[0..item.url_len];
            if (std.mem.startsWith(u8, url, prefix))
                @import("audiobookshelf.zig").playBookById(url[prefix.len..], item.name[0..item.name_len], item.author[0..item.author_len]);
        },
        .vndb => {
            const prefix = "https://vndb.org/";
            const url = item.url[0..item.url_len];
            if (std.mem.startsWith(u8, url, prefix))
                @import("vndb.zig").openCatalogIdentity(url[prefix.len..]);
        },
        .podcast => {
            // Resolve this exact feed in Podcasts rather than searching the
            // display title, which can select a different show.
            const podcasts = @import("podcasts.zig");
            podcasts.searchPodcasts(item.url[0..item.url_len]);
            state.navigateToTab(.Podcasts);
        },
        .livetv => {
            // Must replay the channel's own User-Agent/Referer (+ derived
            // Origin) — the same header set playChannel sends. Without it a
            // header-gated CDN 403s, so the channel would play from the Live TV
            // tab and fail from universal search.
            const http_headers = @import("../player/http_headers_pure.zig");
            const ref = item.http_referrer[0..item.http_referrer_len];
            var origin_buf: [160]u8 = undefined;
            const origin = if (ref.len > 0)
                (http_headers.originFromReferer(ref, &origin_buf) orelse "")
            else
                "";
            const hdrs = [_]http_headers.HttpHeader{
                .{ .name = "Referer", .value = ref },
                .{ .name = "Origin", .value = origin },
            };
            @import("browser.zig").loadContentDirectMetaHeaders(
                item.url[0..item.url_len],
                "",
                item.name[0..item.name_len],
                "",
                item.http_ua[0..item.http_ua_len],
                &hdrs,
            );
        },
        .music => {
            const url = item.url[0..item.url_len];
            if (std.mem.startsWith(u8, url, "opal://music/")) {
                if (!@import("music_subsonic.zig").playUniversalRoute(url, item.name[0..item.name_len], item.author[0..item.author_len]))
                    state.showToast("Music connection changed or track is unavailable; search again");
            } else @import("browser.zig").playDirect(.{ .url = url, .audio_only = true, .title = item.name[0..item.name_len], .subtitle = item.author[0..item.author_len], .art_url = item.poster_url[0..item.poster_url_len] });
        },
        .youtube, .stremio, .local, .radio => {
            const url = item.url[0..item.url_len];
            if (@import("resolver_dedup_pure.zig").playRoute(url) == .torrent) {
                @import("search.zig").loadTorrentToPlayer(url);
                return;
            }
            @import("browser.zig").playDirect(.{
                .url = item.url[0..item.url_len],
                .fallback_url = item.fallback_url[0..item.fallback_url_len],
                .fallback_url_2 = item.fallback_url_2[0..item.fallback_url_2_len],
                .title = item.name[0..item.name_len],
                .subtitle = item.detail[0..item.detail_len],
                .user_agent = item.transport.user_agent[0..item.transport.user_agent_len],
                .prepared_header_fields = item.transport.header_fields[0..item.transport.header_fields_len],
                .resume_position_secs = resume_at,
                .source_search_query = item.preference_query[0..item.preference_query_len],
            });
        },
    }
}

// ══════════════════════════════════════════════════════════
// Helpers
// ══════════════════════════════════════════════════════════

fn detectQuality(name: []const u8) u8 {
    var lower: [256]u8 = undefined;
    const clen = @min(name.len, 255);
    for (0..clen) |i| lower[i] = std.ascii.toLower(name[i]);
    const l = lower[0..clen];

    if (std.mem.indexOf(u8, l, "2160p") != null or std.mem.indexOf(u8, l, "4k") != null) return 4;
    if (std.mem.indexOf(u8, l, "1080p") != null) return 3;
    if (std.mem.indexOf(u8, l, "720p") != null) return 2;
    if (std.mem.indexOf(u8, l, "480p") != null) return 1;
    return 0;
}

fn extractStr(data: []const u8, key: []const u8) ?[]const u8 {
    const start = (std.mem.indexOf(u8, data, key) orelse return null) + key.len;
    if (start >= data.len) return null;
    const end = std.mem.indexOfScalar(u8, data[start..], '"') orelse return null;
    return data[start .. start + end];
}

fn extractNumStr(data: []const u8, key: []const u8) ?[]const u8 {
    const ki = std.mem.indexOf(u8, data, key) orelse return null;
    const start = ki + key.len;
    if (start >= data.len) return null;
    // Find end: next comma, brace, bracket, or whitespace
    var end = start;
    while (end < data.len) : (end += 1) {
        switch (data[end]) {
            ',', '}', ']', ' ', '\n' => break,
            else => {},
        }
    }
    if (end == start) return null;
    return data[start..end];
}

fn findObjEnd(data: []const u8, start: usize) usize {
    var depth: i32 = 0;
    var i = start;
    while (i < data.len) : (i += 1) {
        if (data[i] == '{') depth += 1;
        if (data[i] == '}') {
            depth -= 1;
            if (depth <= 0) return i + 1;
        }
    }
    return data.len;
}

// Independent metadata searches never mutate the visible Browse page state.
fn fetchCatalogJson(url: []const u8, provider: []const u8) ?[]u8 {
    @import("../core/rate_limit.zig").acquire(provider, 1.0);
    const buf = alloc.alloc(u8, 1024 * 1024) catch {
        noteWorkerOutcome(.failed);
        return null;
    };
    const body = @import("reliable_fetch.zig").fetch(url, buf, .{ .timeout_secs = @import("anime_pure.zig").catalogTimeoutSecs(provider), .user_agent = @import("../core/app_meta.zig").user_agent, .impersonate = false, .cancel_epoch = workerCancellation() }) orelse {
        alloc.free(buf);
        noteWorkerOutcome(.transport_failed);
        return null;
    };
    // Preserve the actual allocation for cleanup while returning a body-sized copy.
    const owned = alloc.dupe(u8, body) catch {
        alloc.free(buf);
        noteWorkerOutcome(.failed);
        return null;
    };
    alloc.free(buf);
    return owned;
}
fn resolveAnimeCatalog(q: [256]u8, qlen: usize) void {
    defer {
        if (!worker_produced and generationIsCurrent(worker_gen)) resolveAniListCatalog(q[0..qlen]);
        finishWorker(&status_anime_catalog, .done);
    }
    var enc: [1024]u8 = undefined;
    const query = @import("../core/http.zig").urlEncode(q[0..qlen], &enc);
    var address: [1400]u8 = undefined;
    const url = std.fmt.bufPrint(&address, "https://api.jikan.moe/v4/anime?q={s}&limit=12{s}", .{ query, @import("anime_pure.zig").sfwSuffix(state.app.nsfw_filter_enabled) }) catch return;
    const body = fetchCatalogJson(url, "jikan") orelse return;
    defer alloc.free(body);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    const records = parsed.value.object.get("data") orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    if (records != .array) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    for (records.array.items) |record| {
        if (record != .object) continue;
        const id = record.object.get("mal_id") orelse continue;
        if (id != .integer or id.integer <= 0 or id.integer > std.math.maxInt(i32)) continue;
        var item: ResolvedItem = .{ .source = .anime, .catalog_id = @intCast(id.integer), .provider = search_view.Provider.init("jikan") };
        var name = catalogString(record, "title_english");
        if (name.len == 0) name = catalogString(record, "title");
        if (name.len == 0) continue;
        copyField(&item.name, &item.name_len, name);
        copyField(&item.catalog_kind, &item.catalog_kind_len, "anime");
        copyField(&item.summary, &item.summary_len, catalogString(record, "synopsis"));
        copyField(&item.detail, &item.detail_len, "Anime details · MyAnimeList");
        if (record.object.get("year")) |year| if (year == .integer and year.integer > 0 and year.integer <= 9999) {
            item.year = @intCast(year.integer);
        };
        if (record.object.get("score")) |score| {
            if (score == .float) item.rating = @floatCast(score.float) else if (score == .integer) item.rating = @floatFromInt(score.integer);
        }
        if (record.object.get("images")) |images| if (images == .object) {
            if (images.object.get("jpg")) |jpg| copyField(&item.poster_url, &item.poster_url_len, catalogString(jpg, "image_url"));
        };
        const identity_url: []const u8 = std.fmt.bufPrint(&item.url, "opal://anime/{d}", .{item.catalog_id}) catch "";
        item.url_len = identity_url.len;
        _ = pushResult(item);
    }
}
fn resolveMangaCatalog(q: [256]u8, qlen: usize) void {
    defer {
        if (generationIsCurrent(worker_gen)) {
            resolveWesternComics(q[0..qlen]);
            if (generationIsCurrent(worker_gen)) resolveComicFury(q[0..qlen]);
            if (generationIsCurrent(worker_gen)) resolveInstalledWebcomics(q[0..qlen]);
        }
        finishWorker(&status_manga_catalog, .done);
    }
    const pure = @import("comics_pure.zig");
    var address: [1400]u8 = undefined;
    const url = pure.buildSearchUrl(&address, q[0..qlen], 12, 0) orelse return;
    const body = fetchCatalogJson(url, "mangadex") orelse return;
    defer alloc.free(body);
    const data = pure.findJsonNode(body, "\"data\"") orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    var iter = pure.ObjIter{ .buf = data };
    var n: usize = 0;
    while (iter.next()) |obj| {
        if (n >= 12) break;
        const manga = pure.parseMangaEntry(obj) orelse continue;
        var item: ResolvedItem = .{ .source = .comics, .provider = search_view.Provider.init("mangadex") };
        item.name_len = pure.jsonUnescape(manga.title, &item.name);
        const identity_url: []const u8 = std.fmt.bufPrint(&item.url, "mangadex:{s}", .{manga.id}) catch "";
        item.url_len = identity_url.len;
        if (pure.buildCoverUrl(&item.poster_url, manga.id, manga.cover_file)) |cover| item.poster_url_len = cover.len;
        copyField(&item.detail, &item.detail_len, "MangaDex · Read manga");
        if (item.name_len > 0 and item.url_len > 0) {
            _ = pushResult(item);
            n += 1;
        }
    }
}
fn resolveInstalledWebcomics(query: []const u8) void {
    const comics = @import("webcomic_sources.zig");
    const rows = alloc.alloc(comics.Item, 6) catch return;
    defer alloc.free(rows);
    for ([_]comics.Provider{ .xkcd, .smbc, .poorlydrawnlines }) |provider| {
        if (!generationIsCurrent(worker_gen)) return;
        var base_buf: [512]u8 = undefined;
        const base = @import("../core/source_config.zig").copyValue(@tagName(provider), "base", &base_buf) orelse continue;
        const reply = comics.searchInto(provider, base, query, rows, workerCancellation());
        if (!generationIsCurrent(worker_gen)) return;
        noteWorkerOutcome(reply.status);
        for (rows[0..reply.count]) |row| {
            var item: ResolvedItem = .{ .source = .comics, .provider = search_view.Provider.init(@tagName(provider)) };
            var display: [256]u8 = undefined;
            copyField(&item.name, &item.name_len, if (provider == .xkcd) comics.pure.numberedTitle(&display, row.title[0..row.title_len], row.number) else row.title[0..row.title_len]);
            copyField(&item.url, &item.url_len, row.route[0..row.route_len]);
            copyField(&item.poster_url, &item.poster_url_len, row.image[0..row.image_len]);
            copyField(&item.summary, &item.summary_len, row.summary[0..row.summary_len]);
            copyField(&item.author, &item.author_len, provider.author());
            copyField(&item.detail, &item.detail_len, provider.label());
            _ = pushResult(item);
        }
    }
}
fn resolveWesternComics(query: []const u8) void {
    const western = @import("western_comics.zig");
    const rows = alloc.alloc(western.pure.Item, 12) catch return;
    defer alloc.free(rows);
    for (std.enums.values(western.Provider)) |provider| {
        // Experimental XOXO remains available through its explicit Browse
        // filter; its currently broken image origin must not pollute Search.
        if (provider == .xoxo) continue;
        if (!generationIsCurrent(worker_gen)) return;
        const count = western.search(provider, query, 1, workerCancellation(), rows);
        for (rows[0..count]) |*row| {
            var item: ResolvedItem = .{ .source = .comics, .provider = search_view.Provider.init(@tagName(provider)) };
            copyField(&item.name, &item.name_len, row.title.get());
            copyField(&item.url, &item.url_len, row.route.get());
            copyField(&item.poster_url, &item.poster_url_len, row.cover.get());
            copyField(&item.detail, &item.detail_len, provider.label());
            _ = pushResult(item);
        }
    }
}
fn resolveComicFury(query: []const u8) void {
    const cf = @import("comicfury_pure.zig");
    var base_buf: [512]u8 = undefined;
    const base = @import("../core/source_config.zig").copyValue("comicfury", "base", &base_buf) orelse return;
    var address: [2048]u8 = undefined;
    const url = cf.searchUrl(&address, base, query, 1) orelse return;
    const buf = alloc.alloc(u8, 2 * 1024 * 1024) catch return;
    defer alloc.free(buf);
    var headers: [4096]u8 = undefined;
    const response = @import("source_request.zig").request("comicfury", url, buf, &headers, .{ .base = base, .ttl_ms = 30_000, .transport = .{ .timeout_secs = 8, .user_agent = "Mozilla/5.0", .cancel_epoch = workerCancellation() } });
    if (!generationIsCurrent(worker_gen)) return;
    if (!response.ok()) {
        noteWorkerOutcome(.transport_failed);
        return;
    }
    const rows = alloc.alloc(cf.Item, 12) catch return;
    defer alloc.free(rows);
    const listing = cf.parseInto(response.body, base, rows);
    if (!listing.valid) {
        noteWorkerOutcome(.parse_failed);
        return;
    }
    for (rows[0..listing.count]) |*row| {
        var item: ResolvedItem = .{ .source = .comics, .provider = search_view.Provider.init("comicfury") };
        copyField(&item.name, &item.name_len, row.title[0..row.title_len]);
        copyField(&item.url, &item.url_len, row.route[0..row.route_len]);
        copyField(&item.poster_url, &item.poster_url_len, row.cover[0..row.cover_len]);
        copyField(&item.detail, &item.detail_len, "ComicFury · Read comic");
        if (item.name_len > 0 and item.url_len > 0) _ = pushResult(item);
    }
}
fn resolvePublicBooks(q: [256]u8, qlen: usize) void {
    defer finishWorker(&status_public_books, .done);
    defer {
        if (generationIsCurrent(worker_gen)) resolveInstalledReading(q[0..qlen]);
    }
    const books = @import("public_books_pure.zig");
    const novels = @import("novels_pure.zig");
    var address: [2048]u8 = undefined;
    if (books.openLibrarySearch(&address, q[0..qlen], 1)) |url| {
        if (fetchCatalogJson(url, "openlibrary")) |body| {
            defer alloc.free(body);
            if (std.json.parseFromSlice(std.json.Value, alloc, body, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("docs")) |docs| if (docs == .array) {
                        for (docs.array.items[0..@min(docs.array.items.len, 12)]) |doc| {
                            const book = books.openLibraryItem(doc) orelse continue;
                            var item: ResolvedItem = .{ .source = .novels, .year = book.year, .provider = search_view.Provider.init("openlibrary") };
                            copyField(&item.name, &item.name_len, book.title);
                            copyField(&item.author, &item.author_len, book.author);
                            item.url_len = novels.formatDeepLink(&item.url, "openlibrary", book.id, book.title).len;
                            if (books.openLibraryCover(&item.poster_url, book.cover_id)) |cover| item.poster_url_len = cover.len;
                            copyField(&item.detail, &item.detail_len, "Open Library · Public text");
                            if (item.url_len > 0) _ = pushResult(item);
                        }
                    };
                }
            } else |_| noteWorkerOutcome(.parse_failed);
        }
    }
    if (books.gutenbergSearch(&address, q[0..qlen], 1)) |url| {
        if (fetchCatalogJson(url, "gutenberg")) |body| {
            defer alloc.free(body);
            var iter = books.GutenbergIter{ .body = body };
            var n: usize = 0;
            while (iter.next()) |book| {
                if (n >= 12) break;
                var item: ResolvedItem = .{ .source = .novels, .provider = search_view.Provider.init("gutenberg") };
                item.name_len = novels.htmlToText(book.title, &item.name);
                item.author_len = novels.htmlToText(book.author, &item.author);
                item.url_len = novels.formatDeepLink(&item.url, "gutenberg", book.id, book.title).len;
                if (std.mem.startsWith(u8, book.cover, "/")) {
                    const cover_url: []const u8 = std.fmt.bufPrint(&item.poster_url, "https://www.gutenberg.org{s}", .{book.cover}) catch "";
                    item.poster_url_len = cover_url.len;
                } else copyField(&item.poster_url, &item.poster_url_len, book.cover);
                copyField(&item.detail, &item.detail_len, "Project Gutenberg · Read work");
                if (item.url_len > 0 and item.name_len > 0) {
                    _ = pushResult(item);
                    n += 1;
                }
            }
        }
    }
}

/// Installed reading adapters use owned endpoint/query values and Browse's
/// pure parsing seam, without publishing to its mutable query/list state.
fn readingListingValid(comptime source: @import("search_reading_pure.zig").Source, body: []const u8) bool {
    var rows: [0]@import("search_reading_pure.zig").Item = .{};
    return @import("search_reading_pure.zig").parseInto(body, "https://configured.invalid", source, &rows).valid_listing;
}
fn validRoyalRoad(body: []const u8) bool {
    return readingListingValid(.royalroad, body);
}
fn validNovelFire(body: []const u8) bool {
    return readingListingValid(.novelfire, body);
}
fn validReadNovelFull(body: []const u8) bool {
    return @import("expanded_reading_pure.zig").novelListingHtml(body, "readnovelfull") != null;
}
fn validStandardEbooks(body: []const u8) bool {
    return readingListingValid(.standardebooks, body);
}
fn validWuxiaClick(body: []const u8) bool {
    return readingListingValid(.wuxiaclick, body);
}
fn resolveInstalledReading(query: []const u8) void {
    const reading = @import("search_reading_pure.zig");
    const sc = @import("../core/source_config.zig");
    for (std.enums.values(reading.Source)) |source| {
        if (!generationIsCurrent(worker_gen)) return;
        var base_buf: [512]u8 = undefined;
        const base = sc.copyValue(@tagName(source), "base", &base_buf) orelse continue;
        var address: [1600]u8 = undefined;
        const url = reading.searchUrl(&address, base, source, query, 1) orelse continue;
        @import("../core/rate_limit.zig").acquire(@tagName(source), 1.0);
        const buf = alloc.alloc(u8, 2 * 1024 * 1024) catch {
            noteWorkerOutcome(.failed);
            continue;
        };
        defer alloc.free(buf);
        var headers: [4096]u8 = undefined;
        const response = @import("source_request.zig").request(@tagName(source), url, buf, &headers, .{ .base = base, .ttl_ms = 30_000, .validate = switch (source) {
            .royalroad => validRoyalRoad,
            .novelfire => validNovelFire,
            .readnovelfull => validReadNovelFull,
            .standardebooks => validStandardEbooks,
            .wuxiaclick => validWuxiaClick,
        }, .transport = .{ .timeout_secs = 10, .user_agent = "Mozilla/5.0", .impersonate = reading.wantsBrowserTransport(source), .cancel_epoch = workerCancellation() } });
        if (!response.ok()) {
            noteWorkerOutcome(.transport_failed);
            continue;
        }
        const body = response.body;
        if (!generationIsCurrent(worker_gen)) return;
        // Twelve owned records total ~22 KiB; heap avoids adding their storage
        // to the already substantial resolver worker stack.
        const rows = alloc.alloc(reading.Item, reading.MAX_ITEMS) catch {
            noteWorkerOutcome(.failed);
            continue;
        };
        defer alloc.free(rows);
        const page = reading.parseInto(body, base, source, rows);
        if (!page.valid_listing) {
            noteWorkerOutcome(.parse_failed);
            continue;
        }
        for (rows[0..page.count]) |*row| {
            var item: ResolvedItem = .{ .source = .novels, .provider = search_view.Provider.init(@tagName(source)) };
            copyField(&item.name, &item.name_len, row.title[0..row.title_len]);
            copyField(&item.poster_url, &item.poster_url_len, row.cover[0..row.cover_len]);
            copyField(&item.author, &item.author_len, row.author[0..row.author_len]);
            copyField(&item.summary, &item.summary_len, row.synopsis[0..row.synopsis_len]);
            item.url_len = @import("novels_pure.zig").formatDeepLink(&item.url, @tagName(source), row.url[0..row.url_len], row.title[0..row.title_len]).len;
            copyField(&item.detail, &item.detail_len, switch (source) {
                .royalroad => "Royal Road · Read work",
                .novelfire => "NovelFire · Read work",
                .readnovelfull => "ReadNovelFull · Read work",
                .standardebooks => "Standard Ebooks · Read work",
                .wuxiaclick => "WuxiaClick · Read work",
            });
            if (item.url_len > 0) _ = pushResult(item);
        }
    }
}

fn resolveAniListCatalog(query: []const u8) void {
    const buf = alloc.alloc(u8, 512 * 1024) catch {
        noteWorkerOutcome(.failed);
        return;
    };
    defer alloc.free(buf);
    const n = @import("anilist.zig").fetchSearch(query, state.app.nsfw_filter_enabled, buf);
    if (n == 0) {
        noteWorkerOutcome(.transport_failed);
        return;
    }
    const pure = @import("anilist_pure.zig");
    const body = @import("anime_pure.zig").anilistCatalogBody(alloc, buf[0..n]) orelse {
        noteWorkerOutcome(.parse_failed);
        return;
    };
    var iter = pure.Iter{ .json = body };
    var count: usize = 0;
    while (iter.next()) |media| {
        if (count >= 12) break;
        if (media.id <= 0 or media.id > std.math.maxInt(i32)) continue;
        var item: ResolvedItem = .{ .source = .anime, .catalog_id = @intCast(media.id), .year = media.year, .rating = media.score10, .provider = search_view.Provider.init("anilist") };
        const name = if (media.title_english.len > 0) media.title_english else media.title_romaji;
        item.name_len = @import("comics_pure.zig").jsonUnescape(name, &item.name);
        item.summary_len = @import("comics_pure.zig").jsonUnescape(media.description, &item.summary);
        item.poster_url_len = @import("comics_pure.zig").jsonUnescape(media.cover, &item.poster_url);
        copyField(&item.catalog_kind, &item.catalog_kind_len, "anilist");
        copyField(&item.detail, &item.detail_len, "Anime details · AniList");
        const identity_url: []const u8 = std.fmt.bufPrint(&item.url, "opal://anilist/{d}", .{media.id}) catch "";
        item.url_len = identity_url.len;
        if (item.name_len > 0) {
            _ = pushResult(item);
            count += 1;
        }
    }
}

/// Regression: connected browsing must retain rows despite having no search terms.
pub fn verifyConnectedFeedForTest() !void {
    const saved_query_len = resolver_query_len;
    const saved_intent = resolver_intent;
    const saved_intent_len = resolver_intent_len;
    defer {
        resolver_query_len = saved_query_len;
        resolver_intent = saved_intent;
        resolver_intent_len = saved_intent_len;
    }
    resolver_query_len = 0;
    @memcpy(resolver_intent[0..9], "connected");
    resolver_intent_len = 9;
    var item: ResolvedItem = .{ .source = .jellyfin };
    copyField(&item.name, &item.name_len, "My library movie");
    try std.testing.expectEqual(@as(u8, 100), computeMatchAgainst(item, "").match_pct);
    try std.testing.expectEqual(@as(u8, 0), computeMatchAgainst(item, "unrelated").match_pct);
    resolver_intent_len = 0;
    try std.testing.expectEqual(@as(u8, 0), computeMatchAgainst(item, "").match_pct);
}

pub fn requestScopeForTest() SearchScope {
    lifecycle_mutex.lock();
    defer lifecycle_mutex.unlock();
    return active_scope;
}

pub fn rankForTest(item: ResolvedItem, query: []const u8) u32 {
    return computeMatchAgainst(item, query).score;
}

test "Native Search gallery offline SDL pixel capture: movie matches reject remakes and series" {
    const testing = std.testing;
    var movie: state.TmdbItem = .{};
    @memcpy(movie.title[0..4], "Dune");
    movie.title_len = 4;
    @memcpy(movie.year[0..4], "2021");
    movie.year_len = 4;

    var row: ResolvedItem = .{ .source = .jellyfin, .year = 1984, .jf_item_id_len = 1 };
    @memcpy(row.name[0..4], "Dune");
    row.name_len = 4;
    @memcpy(row.catalog_kind[0..5], "Movie");
    row.catalog_kind_len = 5;
    try testing.expect(!filmMatches(&movie, &row));
    row.year = 2021;
    try testing.expect(filmMatches(&movie, &row));
    @memcpy(row.catalog_kind[0..6], "Series");
    row.catalog_kind_len = 6;
    try testing.expect(!filmMatches(&movie, &row));
}

test "Native Search gallery offline SDL pixel capture: a poster opens Search and streams only its releases" {
    const workers = @import("../core/workers.zig");
    const search = @import("search.zig");
    const visual = @import("search_gallery_native_test.zig");
    const T = std.testing;
    workers.init();
    workers.beginShutdownAndDrain(0);
    defer workers.finishShutdown();
    logs.logs_allocator = alloc;
    defer logs.deinit();
    const previous_scope = search.currentScope();
    defer search.setSearchScope(previous_scope);
    const previous_shell = state.app.page_shell_enabled;
    state.app.page_shell_enabled = true;
    defer state.app.page_shell_enabled = previous_shell;
    defer clearResults();
    defer search.shutdown();
    var film: state.TmdbItem = .{ .id = 300, .rating = 6.4 };
    copyField(&film.title, &film.title_len, "Street Fighter");
    copyField(&film.year, &film.year_len, "2026");
    copyField(&film.media_type, &film.media_type_len, "movie");
    copyField(&film.genre_text, &film.genre_text_len, "Action, Adventure");
    copyField(&film.overview, &film.overview_len, "Ryu and Ken return to the World Warrior Tournament.");
    // Discovery must start even if the release metadata is absent or future.
    copyField(&film.release_date, &film.release_date_len, "2099-01-01");
    @import("tmdb.zig").openOrSearch(&film);
    state.applyPendingNav();
    try T.expectEqual(.search, state.app.router.current);
    try T.expectEqualStrings("Street Fighter", std.mem.sliceTo(&search.search_buf, 0));
    try T.expectEqual(@as(i32, 300), active_movie.?.id);
    try T.expectEqual(SourceStatus.idle, status_catalog.load(.acquire));

    worker_gen = run_gen.load(.acquire);
    status_torznab.store(.searching, .release);
    is_resolving.store(true, .release);
    try visual.captureMovie(900, 500, "movie-search-pending");

    var row: ResolvedItem = .{ .source = .torrent, .seeds = 21, .size_bytes = 3_000_000_000 };
    row.provider = search_view.Provider.init("Cinema index");
    copyField(&row.name, &row.name_len, "Street.Fighter.1994.1080p");
    copyField(&row.url, &row.url_len, "https://index.example/release/1");
    try T.expect(!pushResult(row));
    copyField(&row.name, &row.name_len, "Street.Fighter.2026.1080p.WEB");
    try T.expect(pushResult(row));
    copyField(&row.name, &row.name_len, "Street.Fighter.2026.2160p.HDR");
    copyField(&row.url, &row.url_len, "https://index.example/release/2");
    try T.expect(pushResult(row));
    try T.expectEqual(@as(usize, 2), result_count);
    try visual.captureMovie(390, 640, "movie-search-streaming");
    finishWorker(&status_torznab, .done);
    try T.expect(!is_resolving.load(.acquire));
    try visual.captureMovie(900, 500, "movie-search-sources");
    clearResults();
    try T.expect(active_movie == null);
    try T.expect(!pushResult(row));
}
