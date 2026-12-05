const browse_filters = @import("../ui/browse_filters.zig");
const std = @import("std");
const components = @import("../ui/components.zig");
const reader_components = @import("../ui/components.zig");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const theme = @import("../ui/theme.zig");
const shared_components = @import("../ui/components.zig");
const media_card = @import("../ui/media_card.zig");
const icons = @import("icons");
const logs = @import("../core/logs.zig");

const alloc = @import("../core/alloc.zig").allocator;
const safeUtf8 = @import("../core/text.zig").safeUtf8;
const workers = @import("../core/workers.zig");
const pure = @import("comics_pure.zig");
const reader_pure = @import("reader_pure.zig");
const cbz_pure = @import("cbz_pure.zig");
const expanded = @import("expanded_reading_pure.zig");
const comicfury = @import("comicfury_pure.zig");
const western = @import("western_comics.zig");
const comic_handoff = @import("comic_handoff_pure.zig");
var browser_lookup: ?struct { target: comic_handoff.Target, generation: u32, attempted: bool = false } = null;
var read_hint_mutex: @import("../core/sync.zig").Mutex = .{};
var read_hint: struct { generation: u32 = 0, issue: ?f64 = null } = .{};

/// Explicit browser intent searches installed sources, never the publisher URL.
pub fn openFromBrowser(target: comic_handoff.Target) void {
    closeComic();
    mihon.close();
    @memset(&state.app.comic.search_buf, 0);
    const query = target.series.text();
    @memcpy(state.app.comic.search_buf[0..query.len], query);
    @memset(&state.app.magnet_buf, 0);
    @memcpy(state.app.magnet_buf[0..query.len], query);
    queueComicSearch(query, .all);
    search_rows_mutex.lock();
    sr_count = 0;
    search_rows_mutex.unlock();
    browser_lookup = .{ .target = target, .generation = search_gen.load(.acquire) };
    state.navigateToTabNow(.Comics);
}
fn drainBrowserLookup() void {
    const lookup = if (browser_lookup) |*value| value else return;
    if (lookup.generation != search_gen.load(.acquire)) {
        browser_lookup = null;
        return;
    }
    if (lookup.attempted or search_pending.load(.acquire) or searching()) return;
    if (state.app.router.current != .browse or state.app.browse_source != .Comics) return;
    lookup.attempted = true;
    var selected: ?OwnedSearchRow = null;
    var score: u8 = 0;
    search_rows_mutex.lock();
    if (lookup.generation != search_gen.load(.acquire)) {
        search_rows_mutex.unlock();
        return;
    }
    for (0..@min(sr_count, MAX_SEARCH_RESULTS)) |i| {
        const row = copySearchRowLocked(i);
        const identity = western.pure.splitRoute(row.url[0..row.url_len]) orelse continue;
        if (identity.issue.len != 0) continue;
        const candidate = comic_handoff.automaticScore(&lookup.target, row.title[0..row.title_len]);
        if (candidate > score) {
            selected = row;
            score = candidate;
        }
    }
    search_rows_mutex.unlock();
    if (lookup.generation != search_gen.load(.acquire)) return;
    if (selected) |row| {
        state.app.comic.title_len = row.title_len;
        @memcpy(state.app.comic.title[0..row.title_len], row.title[0..row.title_len]);
        loadComicIssue(row.url[0..row.url_len], lookup.target.issue);
    }
}
test "Native browser protections comic intent opens Comics and replaces stale discovery" {
    const saved_route = state.app.router;
    const saved_source = state.app.browse_source;
    const saved_drawer = state.app.drawer_tab;
    const saved_query = state.app.magnet_buf;
    const saved_search = state.app.comic.search_buf;
    const saved_lookup = browser_lookup;
    const saved_generation = search_gen.load(.acquire);
    const saved_pending = search_pending.load(.acquire);
    const saved_source_filter = active_source.load(.acquire);
    const saved_count = sr_count;
    defer {
        state.navigateToTabNow(saved_drawer);
        state.app.router = saved_route;
        state.app.browse_source = saved_source;
        state.app.magnet_buf = saved_query;
        state.app.comic.search_buf = saved_search;
        browser_lookup = saved_lookup;
        sr_count = saved_count;
        search_gen.store(saved_generation, .release);
        search_pending.store(saved_pending, .release);
        active_source.store(saved_source_filter, .release);
    }
    var target: comic_handoff.Target = .{ .year = 2026, .issue = 1 };
    target.series.set("Queen in Black");
    target.title.set("Queen in Black (2026) #1");
    active_source.store(.mangadex, .release);
    sr_count = 1;
    openFromBrowser(target);
    try std.testing.expectEqual(@import("../core/router.zig").Route.browse, state.app.router.current);
    try std.testing.expectEqual(state.DrawerTab.Comics, state.app.browse_source);
    try std.testing.expectEqualStrings("Queen in Black", std.mem.sliceTo(&state.app.comic.search_buf, 0));
    try std.testing.expectEqual(Source.all, active_source.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), sr_count);
    try std.testing.expect(search_pending.load(.acquire));
    try std.testing.expectEqual(@as(?f64, 1), browser_lookup.?.target.issue);
}
// MangaThemesia (WPMangaThemesia) engine — pure, base-URL-driven HTML extraction
// for the ~143 sites on that WordPress theme. comics.zig routes all its parsing
// through this so the shipped logic IS the tested logic (see manga_themesia_pure).
const mt = @import("manga_themesia_pure.zig");
// Madara manga engine (~332 WordPress "Madara" sites): all HTML/URL parsing is
// routed through this tested pure module so the shipped logic IS the tested logic.
const madara = @import("manga_madara_pure.zig");
// OPDS-PSE page-URL substitution (tested) — used by loadPseBook so the shipped
// page-URL build is the same code covered by opds_pure's unit tests.
const opds_pure = @import("opds_pure.zig");
// HeanCms/Iken JSON-API source engine (tested) — URL building + series/chapter/
// page parsing routes through this so the shipped parse IS the tested parse.
const heancms = @import("manga_heancms_pure.zig");
// Suwayomi-Server (Tachidesk) source engine (tested) — Opal talks to a user-run
// Suwayomi over its REST API, so it reaches EVERY installed Mihon/Aniyomi
// extension without reimplementing each engine. URL/JSON logic is all in
// manga_suwayomi_pure so the shipped requests are the tested requests.
const suwayomi = @import("manga_suwayomi_pure.zig");
const mihon = @import("mihon.zig"); // extension discovery/install panel
// Anti-block fetch layer — a fast plain GET, transparently re-fetched through
// the anti-detect browser when the response is a Cloudflare/DDoS-Guard/captcha
// interstitial. The HTML-scraper framework fetches (Madara / MangaThemesia base
// sites + the generic readallcomics scraper) route through it; MangaDex/HeanCms
// JSON stay on the per-host-UA `fetchUrl`. See fetchMaybeUnblocked below.
const scrape = @import("scrape_fetch.zig");
const db = @import("../core/db.zig");
const io_global = @import("../core/io_global.zig");

/// Percent-encode a search query (space → `+`). Delegates to the unit-tested
/// pure helper so the shipped encoder IS the tested one.
fn percentEncode(input: []const u8, out: []u8) usize {
    return pure.percentEncodeQuery(input, out);
}

// ══════════════════════════════════════════════════════════
// Comics Reader — readallcomics.com scraper + native viewer
// Uses curl subprocess to bypass Cloudflare
// ══════════════════════════════════════════════════════════

/// Request a comic load from a NON-UI thread (the remote API server). loadComic()
/// frees page textures via dvui.textureDestroyLater, which is UI-thread-only, so
/// the remote thread must not call it directly. Stash the URL and let the UI drain.
var comic_command_mutex: @import("../core/sync.zig").Mutex = .{};

pub fn requestLoad(url: []const u8) void {
    if (url.len == 0 or url.len >= state.app.comic.pending_load_url.len) return;
    comic_command_mutex.lock();
    defer comic_command_mutex.unlock();
    @memcpy(state.app.comic.pending_load_url[0..url.len], url);
    state.app.comic.pending_load_len = url.len;
    state.app.comic.pending_close.store(false, .release);
    state.app.comic.pending_load.store(true, .release);
}

/// Last reader command wins, including a close before the owner loop drains.
pub fn requestClose() void {
    comic_command_mutex.lock();
    defer comic_command_mutex.unlock();
    state.app.comic.pending_load.store(false, .release);
    state.app.comic.pending_close.store(true, .release);
}

/// Drain commands by value; connection threads can queue the next command
/// without overwriting the URL while the UI thread is opening a comic.
pub fn drainPendingLoad() void {
    drainPendingSearch();
    drainBrowserLookup();
    var url: @TypeOf(state.app.comic.pending_load_url) = undefined;
    comic_command_mutex.lock();
    // Retain the last command while metadata is loading. Consuming it here
    // would call loadComic while busy, silently dropping chapter selections.
    if (state.app.comic.is_loading.load(.acquire)) {
        comic_command_mutex.unlock();
        return;
    }
    const close = state.app.comic.pending_close.swap(false, .acq_rel);
    const load = state.app.comic.pending_load.swap(false, .acq_rel);
    const n = @min(state.app.comic.pending_load_len, url.len);
    if (load) @memcpy(url[0..n], state.app.comic.pending_load_url[0..n]);
    comic_command_mutex.unlock();
    if (close) closeComic();
    if (load and n > 0 and n < url.len) loadComic(url[0..n]);
}

// Page textures freed from a NON-UI thread (the plugin manga-reload worker) must
// not call dvui.textureDestroyLater directly. The worker queues them here and
// renderContent drains on the UI thread (mirrors youtube/anime).
var pending_page_tex: [256]dvui.Texture = undefined;
var pending_page_tex_count: usize = 0;
var pending_page_tex_mutex: @import("../core/sync.zig").Mutex = .{};

pub fn queuePageTexFree(tex: dvui.Texture) void {
    pending_page_tex_mutex.lock();
    defer pending_page_tex_mutex.unlock();
    if (pending_page_tex_count < pending_page_tex.len) {
        pending_page_tex[pending_page_tex_count] = tex;
        pending_page_tex_count += 1;
    }
}

/// Destroy queued page textures. UI-THREAD ONLY — call once per frame.
pub fn drainPageTexFrees() void {
    pending_page_tex_mutex.lock();
    defer pending_page_tex_mutex.unlock();
    for (pending_page_tex[0..pending_page_tex_count]) |t| dvui.textureDestroyLater(t);
    pending_page_tex_count = 0;
}

// ══════════════════════════════════════════════════════════
// Reading resume (last-read page, persisted per issue)
// ══════════════════════════════════════════════════════════
//
// Same shape as the novels vertical: `library_status` under `comic_resume` is
// the authoritative store, and `library_items` gets a denormalized row so home's
// "Continue" rail can reopen the issue. All of it runs on the UI thread (the
// reader render path), so no locking is needed.

const RESUME_KIND = "comic_resume";
/// A page turn must not hit sqlite — flipping through an issue would otherwise
/// be one write per page. The tick coalesces: it writes at most this often, and
/// closeComic forces a final flush so the last page always lands.
const RESUME_DEBOUNCE_MS: i64 = 1500;

/// Page index last written to sqlite. maxInt = "nothing written for this issue
/// yet", which loadComic/loadPseBook reset so a new issue can't inherit the
/// previous one's page and skip its first save.
var resume_saved_page: usize = std.math.maxInt(usize);
var resume_last_write_ms: i64 = 0;

/// OPDS-PSE resume key (server identity + book id), set by loadPseBook. A PSE
/// book has no scraper URL, and its display title is not an identity.
var pse_resume_key: [600]u8 = undefined;
var pse_resume_key_len: usize = 0;

/// The current issue's stable identity (reader_pure): server identity + path
/// for a URL, the pseudo route for MangaDex & co, server + book id for
/// OPDS-PSE. Never the display title.
fn resumeKeyNow(out: []u8) []const u8 {
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];
    if (url.len > 0) return reader_pure.urlResumeKey(url, out);
    const n = @min(pse_resume_key_len, out.len);
    @memcpy(out[0..n], pse_resume_key[0..n]);
    return out[0..n];
}

/// Look up the persisted last-read page for `key` and arm it as the jump target
/// for the load that's starting. Applied by applyPendingResume once pages stage.
/// `legacy` is the pre-v2 key (raw URL, or the title for OPDS-PSE): consulted
/// once when the new key has no row, so existing positions survive the change.
fn armPendingResume(key: []const u8, legacy: []const u8) void {
    var val_buf: [24]u8 = undefined;
    var page: usize = 0;
    if (key.len > 0) page = pure.parseResumePage(db.libraryGetStatus(RESUME_KIND, key, &val_buf));
    legacy_resume_key_len = 0;
    if (page == 0 and legacy.len > 0 and !std.mem.eql(u8, key, legacy)) {
        page = pure.parseResumePage(db.libraryGetStatus(RESUME_KIND, legacy, &val_buf));
        // Remember it so the first save under the new key retires the old
        // Continue row instead of leaving a duplicate.
        if (page > 0 and legacy.len <= legacy_resume_key.len) {
            @memcpy(legacy_resume_key[0..legacy.len], legacy);
            legacy_resume_key_len = legacy.len;
        }
    }
    state.app.comic.pending_resume_page = page;
}
var legacy_resume_key: [512]u8 = undefined;
var legacy_resume_key_len: usize = 0;

fn armResumeForCurrent() void {
    var key_buf: [600]u8 = undefined;
    var legacy_buf: [512]u8 = undefined;
    const key = resumeKeyNow(&key_buf);
    const legacy = pure.resumeKey(state.app.comic.url_buf[0..state.app.comic.url_len], state.app.comic.title[0..state.app.comic.title_len], &legacy_buf);
    armPendingResume(key, legacy);
}

/// Persist the last-read page and mirror it into the unified read-model.
fn saveResume(page: usize) void {
    var key_buf: [600]u8 = undefined;
    const key = resumeKeyNow(&key_buf);
    if (key.len == 0) return;
    var val_buf: [24]u8 = undefined;
    db.librarySetStatus(RESUME_KIND, key, pure.formatResumePage(&val_buf, page));
    if (legacy_resume_key_len > 0) {
        @import("library_store.zig").removeItem("comics", legacy_resume_key[0..legacy_resume_key_len]);
        legacy_resume_key_len = 0;
    }

    // Mirror into library_items so home's Continue rail spans comics too.
    // library_status above stays authoritative; this is the denormalized cache.
    // Progress is measured in PAGES (page+1 → secs, page_count → duration) so
    // percentOf yields the read-through fraction. shouldRecordProgress keeps
    // page 1 out of the rail — it is where every issue opens, so there is
    // nothing to resume to, and it would sit at the CONTINUE_MIN_PCT floor.
    const total = state.app.comic.page_count;
    if (!pure.shouldRecordProgress(page, total)) return;
    const title = state.app.comic.title[0..state.app.comic.title_len];
    var link_buf: [800]u8 = undefined;
    const link = pure.formatDeepLink(&link_buf, state.app.comic.url_buf[0..state.app.comic.url_len], title);
    if (link.len == 0) return; // unreopenable (OPDS-PSE) → no dead row
    var label_buf: [48]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "Page {d}", .{page + 1}) catch "";
    @import("library_store.zig").upsertProgress(
        "comics",
        key,
        if (title.len > 0) title else key,
        "",
        @floatFromInt(page + 1),
        @floatFromInt(total),
        label,
        link,
    );
}

/// Debounced resume write. UI-THREAD ONLY — called every frame the reader is
/// visible, which is exactly when the page can change (buttons, keys, and scroll
/// mode all just move `current_page`, so polling it here catches every path).
/// `force` bypasses the debounce for the final flush on close.
pub fn tickResume(force: bool) void {
    const cm = &state.app.comic;
    if (cm.page_count == 0) return;
    const page = cm.current_page;
    if (page >= cm.page_count) return;
    if (page == resume_saved_page) return;
    const now = io_global.milliTimestamp();
    // Not yet due: leave resume_saved_page stale so a later frame retries.
    if (!force and now - resume_last_write_ms < RESUME_DEBOUNCE_MS) return;
    resume_saved_page = page;
    resume_last_write_ms = now;
    saveResume(page);
}

/// Jump the reader to the persisted page once the issue's pages have staged.
/// UI-THREAD ONLY. Consumes the request so it fires exactly once per load.
fn applyPendingResume() void {
    const cm = &state.app.comic;
    if (cm.pending_resume_page == 0 or cm.page_count == 0) return;
    const target = @min(cm.pending_resume_page, cm.page_count - 1);
    cm.pending_resume_page = 0;
    cm.current_page = target;
    cm.scroll_to_page = true;
    // Treat the restored page as already persisted — landing on it is not a read.
    resume_saved_page = target;
}

/// Reopen a comic from a home library deep link (`comic|<url>|<title>`). Ignores
/// links that aren't ours. loadComic arms the persisted page, so this reopens
/// the issue AND lands on the page the reader was left on.
pub fn openDeepLink(link: []const u8) void {
    const parsed = pure.parseDeepLink(link) orelse return;
    loadComic(parsed.url);
    state.app.browse_source = .Comics;
    state.app.router.navigate(.browse);
}

/// Kick off a background thread to fetch and parse a comic issue page.
pub fn loadComic(url: []const u8) void {
    loadComicIssue(url, null);
}
fn loadComicIssue(url: []const u8, issue: ?f64) void {
    if (state.app.comic.is_loading.load(.acquire)) return;
    if (url.len == 0 or url.len >= 512) return;

    // Stop any active narration
    state.app.comic.narrating = false;
    state.app.comic.show_ocr_overlay = false;

    // Store URL
    const buf_ptr: [*]const u8 = @ptrCast(&state.app.comic.url_buf[0]);
    if (url.ptr != buf_ptr) {
        @memcpy(state.app.comic.url_buf[0..url.len], url);
    }
    state.app.comic.url_len = url.len;
    // Scraper / MangaDex sources are unauthenticated — drop any Basic-auth left
    // over from a previous OPDS-PSE book so we never leak it to another host.
    state.app.comic.auth_header_len = 0;
    // Likewise drop any per-chapter Referer left over from a previous
    // MangaThemesia read; loadThemesiaPages re-sets it for its own pages.
    // Drop any per-chapter Referer from a previous load (a Madara load sets its
    // own before staging pages); prevents leaking one site's Referer to another.
    state.app.comic.referer_len = 0;
    state.app.comic.prev_url_len = 0;
    state.app.comic.next_url_len = 0;
    state.app.comic.is_loading.store(true, .release);
    state.app.comic.page_count = 0;
    state.app.comic.dl_progress.store(0, .release);
    state.app.comic.current_page = 0;

    // Restore the last-read page for THIS issue (keyed by the URL just stored,
    // so it works for a fresh open and for a home deep link alike). Reset the
    // debounce bookkeeping first — the previous issue's page must not carry.
    resume_saved_page = std.math.maxInt(usize);
    pse_resume_key_len = 0;
    armResumeForCurrent();

    freeComicPages();

    // freeComicPages() just bumped dl_gen; capture the fresh generation and hand
    // it to the fetch/download pipeline so every worker it spawns is tagged with
    // THIS load. Workers from a superseded comic carry a stale gen and bail
    // before writing page_pixels (UAF guard).
    const my_gen = state.app.comic.dl_gen.load(.acquire);
    read_hint_mutex.lock();
    read_hint = .{ .generation = my_gen, .issue = issue };
    read_hint_mutex.unlock();

    // Comics read inside the Browse › Comics tab now (the player route is for
    // playback only) — no player pane is claimed here.
    workers.spawn(fetchComicThread, .{my_gen}) catch {};
}

/// Drive the reader from a pre-enumerated OPDS-PSE (Page Streaming Extension)
/// page stream: Komga/Kavita serve each page as a separate authenticated image
/// at `template` with `{pageNumber}` substituted (0-indexed). We stage every
/// page URL up front (no per-page enumeration request needed) and attach `auth`
/// (a full "Authorization: Basic …" header line) so the shared download pipeline
/// fetches each page under HTTP Basic auth. UI-THREAD ONLY (frees textures).
///
/// `template` / `count` / `auth` come straight from the tested opds_pure parse;
/// page URLs are built via the tested opds_pure.pageUrl so the shipped substitution
/// IS the tested one. Robustness: count 0 or a template with no `{pageNumber}`
/// placeholder → no-op with a warning toast (never spins/crashes).
pub fn loadPseBook(title: []const u8, template: []const u8, count: u32, auth: []const u8) void {
    if (state.app.comic.is_loading.load(.acquire)) return;
    if (count == 0 or template.len == 0 or template.len >= 512) {
        logs.pushLog("error", "opds", "PSE book has no readable pages", true);
        state.showToastTyped("This book has no readable pages", .warning);
        return;
    }

    state.app.comic.narrating = false;
    state.app.comic.show_ocr_overlay = false;
    state.app.comic.url_len = 0; // not a scraper URL — reader header uses the title
    state.app.comic.next_url_len = 0;
    state.app.comic.prev_url_len = 0;
    state.app.comic.referer_len = 0;
    state.app.comic.is_loading.store(true, .release);
    state.app.comic.page_count = 0;
    state.app.comic.dl_progress.store(0, .release);
    state.app.comic.current_page = 0;

    freeComicPages();
    const my_gen = state.app.comic.dl_gen.load(.acquire);

    // Basic-auth header applied to every page fetch (empty for an anonymous server).
    const al = @min(auth.len, state.app.comic.auth_header.len);
    @memcpy(state.app.comic.auth_header[0..al], auth[0..al]);
    state.app.comic.auth_header_len = al;

    const tl = @min(title.len, state.app.comic.title.len);
    @memcpy(state.app.comic.title[0..tl], title[0..tl]);
    state.app.comic.title_len = tl;

    // A PSE book has no scraper URL: key it on server identity + book id from
    // the page template (reader_pure), with the old title key as a fallback.
    resume_saved_page = std.math.maxInt(usize);
    const pk = reader_pure.pseResumeKey(template, &pse_resume_key);
    pse_resume_key_len = pk.len;
    armResumeForCurrent();

    // Stage page URLs 0-indexed, bounded by the page_urls array (128).
    const max_pages = state.app.comic.page_urls.len;
    var n: usize = 0;
    var i: usize = 0;
    while (i < count and n < max_pages) : (i += 1) {
        var pb: [512]u8 = undefined;
        const pu = opds_pure.pageUrl(template, i, &pb) orelse continue;
        if (pu.len == 0 or pu.len >= state.app.comic.page_urls[n].len) continue;
        @memcpy(state.app.comic.page_urls[n][0..pu.len], pu);
        state.app.comic.page_url_lens[n] = pu.len;
        n += 1;
    }
    if (n == 0) {
        state.app.comic.is_loading.store(false, .release);
        logs.pushLog("error", "opds", "PSE page-URL build produced no pages", true);
        state.showToastTyped("Could not build page URLs for this book", .warning);
        return;
    }
    state.app.comic.page_count = n;
    state.app.comic.is_loading.store(false, .release);
    logs.pushLog("info", "opds", "OPDS-PSE page stream staged", false);

    // downloadPages() joins its worker batches, so run it OFF the UI thread.
    workers.spawn(psePageDownloadThread, .{my_gen}) catch {};
}

/// Worker wrapper: drive the shared page-download pipeline for an OPDS-PSE load,
/// then surface a clear error if every page failed (bad auth / non-image / 404)
/// so the reader doesn't sit blank with no explanation.
fn psePageDownloadThread(gen: u32) void {
    workers.enter();
    defer workers.leave();
    downloadPages(gen);
    // Superseded by a newer load → say nothing (that load owns the UI now).
    if (state.app.comic.dl_gen.load(.acquire) != gen) return;
    if (state.app.comic.dl_progress.load(.acquire) == 0) {
        logs.pushLog("error", "opds", "PSE stream: no pages downloaded (auth failed / not images?)", true);
        state.showToastTyped("Could not load pages — check the server login", .warning);
        state.wakeUi();
    }
}

/// Guards `state.app.comic.page_pixels[]` against readers that are neither the
/// UI thread nor a download worker — today just `copyPage` (the HTTP page route).
var pages_mutex: @import("../core/sync.zig").Mutex = .{};

/// Actual page readiness, independent of completion order of download workers.
pub fn pageReady(i: usize) bool {
    pages_mutex.lock();
    defer pages_mutex.unlock();
    return i < state.app.comic.page_count and i < state.app.comic.page_pixels.len and state.app.comic.page_pixels[i] != null;
}

/// Copy page `i`'s encoded bytes for an off-UI-thread consumer. Caller frees with
/// `a`. Null = out of range or not downloaded yet (the caller answers 404 and the
/// client retries as `dl_progress` climbs).
pub fn copyPage(i: usize, a: std.mem.Allocator) ?[]u8 {
    if (i >= 128) return null;
    pages_mutex.lock();
    defer pages_mutex.unlock();
    const px = state.app.comic.page_pixels[i] orelse return null;
    return a.dupe(u8, px) catch null;
}

/// Free all downloaded page textures/pixels and the OCR cache.
pub fn freeComicPages() void {
    // UAF guard #1 — page-download workers (downloadSinglePage): switching comics
    // mid-download would otherwise free page_pixels while ≤8 detached download
    // threads are still writing into it. Bump dl_gen to CANCEL every in-flight
    // download worker (they compare dl_gen right before writing page_pixels[i],
    // and re-check it inside the read loop, so a cancelled worker bails fast),
    // then wait for the active-writer count (dl_in_flight) to drain to 0. A
    // worker holds dl_in_flight from entry until after its write, so once the
    // count is 0 no worker can touch a buffer we're about to free. Workers never
    // call back into the UI thread, so this can't self-deadlock; the wait is
    // bounded by curl's --max-time (fast in the common case — an actively
    // downloading worker sees the cancel on its next read chunk).
    _ = state.app.comic.dl_gen.fetchAdd(1, .acq_rel);
    resetPageDecodes();
    while (state.app.comic.dl_in_flight.load(.acquire) > 0) {
        @import("../core/io_global.zig").sleep(1 * std.time.ns_per_ms);
    }

    // UAF guard #2: the narration + OCR workers read state.app.comic.page_pixels
    // (and re-decode via stbi). Freeing those buffers here while a worker is
    // mid-read is a use-after-free. Signal stop and JOIN both before freeing.
    // Both callers (closeComic / loadComic) run on the UI thread, and neither
    // worker calls freeComicPages, so this can't self-deadlock. (narrationThread
    // polls `narrating` and exits promptly; ocrPage is a bounded one-shot.)
    state.app.comic.narrating = false;
    if (state.app.comic.narrate_thread) |t| {
        t.join();
        state.app.comic.narrate_thread = null;
    }
    if (state.app.comic.ocr_thread) |t| {
        t.join();
        state.app.comic.ocr_thread = null;
    }

    // UAF guard #3: remote.zig's `/api/comics/page` route copies page_pixels on a
    // connection thread, which the dl_gen/dl_in_flight cancel protocol above does
    // NOT cover (that one only fences the download workers). A plain mutex is
    // enough: readers hold it only for the memcpy, and neither side nests locks.
    pages_mutex.lock();
    defer pages_mutex.unlock();

    for (0..128) |i| {
        if (state.app.comic.page_textures[i]) |tex| {
            // Skip the deferred GPU destroy when no dvui window is live (appDeinit
            // runs after the frame loop ends) — it would panic; the backend
            // reclaims the textures on teardown. See freeCoverSlot.
            if (dvui.current_window != null) dvui.textureDestroyLater(tex);
        }
        state.app.comic.page_textures[i] = null;
        state.app.comic.page_widths[i] = 0;
        state.app.comic.page_heights[i] = 0;
        if (state.app.comic.page_pixels[i]) |px| {
            alloc.free(px);
            state.app.comic.page_pixels[i] = null;
        }
        state.app.comic.ocr_lens[i] = 0;
        state.app.comic.ocr_done[i] = false;
    }
}

/// Release all search-result cover textures + pixel buffers. RENDER-THREAD ONLY
/// (e.g. app shutdown). The per-slot free helper lives further down with the
/// search-result state; declared here as a thin forwarder for call sites near
/// the comic lifecycle.
pub fn freeSearchCovers() void {
    for (0..MAX_SEARCH_RESULTS) |i| {
        freeCoverSlot(i);
        cover_render_hash[i] = 0;
        cover_pixel_hash[i] = 0;
    }
}

/// Close the current comic and return to the browse/search view.
pub fn closeComic() void {
    // Final flush BEFORE the state is torn down — the resume key is derived from
    // url_buf/title, and the page from current_page, all cleared just below.
    tickResume(true);
    state.app.comic.narrating = false;
    state.app.comic.show_ocr_overlay = false;
    freeComicPages();
    state.app.comic.page_count = 0;
    state.app.comic.current_page = 0;
    state.app.comic.title_len = 0;
    state.app.comic.dl_progress.store(0, .release);
}

/// Open a local CBZ archive in the reader (`cbz:<abs path>` route, so resume
/// and the Continue rail reopen it). UI-THREAD ONLY, like loadComic.
pub fn loadCbzFile(path: []const u8) void {
    var route_buf: [512]u8 = undefined;
    const route = std.fmt.bufPrint(&route_buf, "cbz:{s}", .{path}) catch return;
    if (reader_pure.localArchivePath(route) == null) return;
    loadComic(route);
}

/// Stage a local CBZ's pages straight into page_pixels (no download pass).
/// The archive is untrusted: cbz_pure bounds every offset and size, entry
/// names go through reader_pure.sanitizeEntryPath (no `..`, no absolute
/// paths), pages follow natural order, and a corrupt entry becomes a
/// placeholder page instead of an error. Worker thread (fetchComicThread).
fn loadCbzPages(path_in: []const u8, gen: u32) void {
    var path_buf: [512]u8 = undefined;
    const path = path_buf[0..@min(path_in.len, path_buf.len)];
    @memcpy(path, path_in[0..path.len]);
    defer if (state.app.comic.dl_gen.load(.acquire) == gen) state.app.comic.is_loading.store(false, .release);

    const file = io_global.openFileAbsolute(path, .{}) catch {
        logs.pushLog("error", "comics", "Could not open the comic archive", true);
        state.showToastTyped("Could not open this comic archive", .warning);
        return;
    };
    const data = io_global.readToEndAlloc(file, alloc, cbz_pure.MAX_ARCHIVE_BYTES) catch {
        io_global.closeFile(file);
        logs.pushLog("error", "comics", "Comic archive could not be read", true);
        return;
    };
    io_global.closeFile(file);
    defer alloc.free(data);

    const archive = cbz_pure.Archive.open(data) catch |err| {
        var msg_buf: [96]u8 = undefined;
        logs.pushLog("error", "comics", std.fmt.bufPrint(&msg_buf, "Not a readable CBZ ({s})", .{@errorName(err)}) catch "Not a readable CBZ", true);
        state.showToastTyped("This file is not a readable comic archive", .warning);
        return;
    };
    const entries = alloc.alloc(cbz_pure.PageEntry, cbz_pure.MAX_ENTRIES) catch return;
    defer alloc.free(entries);
    const got = cbz_pure.collectPages(&archive, entries);
    if (got.skipped_unsafe > 0) logs.pushLog("warn", "comics", "Skipped unsafe entries in a comic archive", false);
    const n = @min(got.count, state.app.comic.page_urls.len);
    if (n == 0) {
        state.showToastTyped("This archive has no readable pages", .warning);
        return;
    }

    // Title: the file name without its extension.
    const base = std.fs.path.basename(path);
    const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
    const tl = @min(stem.len, state.app.comic.title.len);
    @memcpy(state.app.comic.title[0..tl], stem[0..tl]);
    state.app.comic.title_len = tl;

    // Hold dl_in_flight while publishing so freeComicPages waits for us.
    _ = state.app.comic.dl_in_flight.fetchAdd(1, .acq_rel);
    defer _ = state.app.comic.dl_in_flight.fetchSub(1, .acq_rel);
    if (state.app.comic.dl_gen.load(.acquire) != gen) return;
    state.app.comic.page_count = n;
    state.app.comic.is_loading.store(false, .release);
    state.wakeUi();

    var staged: u64 = 0;
    for (entries[0..n], 0..) |pe, i| {
        if (state.app.comic.dl_gen.load(.acquire) != gen or workers.isQuitting()) return;
        const bytes = archive.extract(alloc, pe.entry, cbz_pure.MAX_ENTRY_BYTES) catch {
            markPageFailed(i, gen);
            continue;
        };
        if (staged + bytes.len > cbz_pure.MAX_TOTAL_BYTES or !pure.acceptsPageBody(bytes)) {
            alloc.free(bytes);
            markPageFailed(i, gen);
            continue;
        }
        staged += bytes.len;
        pages_mutex.lock();
        state.app.comic.page_pixels[i] = bytes;
        pages_mutex.unlock();
        _ = state.app.comic.dl_progress.fetchAdd(1, .acq_rel);
        state.wakeUi();
    }
}

fn fetchComicThread(gen: u32) void {
    workers.enter();
    defer workers.leave();
    defer if (!workers.isQuitting() and state.app.comic.dl_gen.load(.acquire) == gen) state.wakeUi();
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];

    if (reader_pure.localArchivePath(url)) |path| {
        loadCbzPages(path, gen);
        return;
    }

    inline for (.{ @import("webcomic_sources.zig").Provider.xkcd, @import("webcomic_sources.zig").Provider.smbc, @import("webcomic_sources.zig").Provider.poorlydrawnlines }) |provider| {
        const scheme = @tagName(provider) ++ ":";
        if (std.mem.startsWith(u8, url, scheme)) {
            const ok = loadPublicWebcomic(provider, url[scheme.len..], gen);
            if (state.app.comic.dl_gen.load(.acquire) != gen) return;
            state.app.comic.is_loading.store(false, .release);
            if (ok) downloadPages(gen) else logs.pushLog("error", "comics", "Publisher comic could not be loaded", true);
            return;
        }
    }
    if (std.mem.startsWith(u8, url, "comicfury:")) {
        const ok = loadComicFury(url["comicfury:".len..], gen);
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        state.app.comic.is_loading.store(false, .release);
        if (ok) downloadPages(gen) else logs.pushLog("error", "comics", "ComicFury returned no readable pages", true);
        return;
    }
    if (western.pure.splitRoute(url) != null) {
        const ok = loadWesternComic(url, gen);
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        state.app.comic.is_loading.store(false, .release);
        if (ok) downloadPages(gen);
        return;
    }
    inline for (.{ "weebcentral", "comicbookplus" }) |id| {
        const scheme = id ++ ":";
        if (std.mem.startsWith(u8, url, scheme)) {
            const ok = loadExpandedComic(id, url[scheme.len..], gen);
            if (state.app.comic.dl_gen.load(.acquire) != gen) return;
            state.app.comic.is_loading.store(false, .release);
            if (ok) downloadPages(gen) else logs.pushLog("error", "comics", "Reading source returned no pages", true);
            return;
        }
    }

    // ── MangaDex cards carry a `mangadex:<uuid>` pseudo-URL ──
    // Its pages come from a 3-call JSON chain (feed → at-home → image list), not
    // from an HTML page, so it must be routed BEFORE the generic scraper — which
    // would otherwise curl a non-URL and find no images. Once page_urls are
    // staged the shared downloadPages() pipeline takes over unchanged.
    if (pure.mangaIdFromRoute(url)) |manga_id| {
        const ok = loadMangadexPages(manga_id, pure.chapterOffsetFromRoute(url) orelse 0, gen);
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        state.app.comic.is_loading.store(false, .release);
        if (!ok) {
            logs.pushLog("error", "comics", "MangaDex chapter failed to load", true);
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (MangaDex)", false);
        downloadPages(gen);
        return;
    }

    // ── HeanCms/Iken cards carry a `heancms:<series_slug>` pseudo-URL ──
    // Pages come from a 3-call JSON chain (series detail → chapter list → page
    // images), so route BEFORE the generic scraper, exactly like MangaDex. Once
    // page_urls are staged, downloadPages() takes over unchanged.
    if (heancms.slugFromRoute(url)) |slug| {
        const ok = loadHeancmsPages(slug, heancms.chapterIdFromRoute(url));
        state.app.comic.is_loading.store(false, .release);
        if (!ok) {
            logs.pushLog("error", "comics", "HeanCms chapter failed to load", true);
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (HeanCms)", false);
        downloadPages(gen);
        return;
    }
    // ── MangaThemesia cards carry a `themesia:<manga-detail-url>` pseudo-URL ──
    // Its pages come from a details→chapters→pages chain, not one HTML issue page,
    // so it is routed BEFORE the generic scraper (which would parse the details
    // page's cover thumbnails as "pages"). Once page_urls are staged the shared
    // downloadPages() pipeline takes over unchanged.
    if (std.mem.startsWith(u8, url, mt.SCHEME)) {
        const detail_url = url[mt.SCHEME.len..];
        const ok = loadThemesiaPages(detail_url);
        state.app.comic.is_loading.store(false, .release);
        if (!ok) {
            logs.pushLog("error", "comics", "MangaThemesia chapter failed to load", true);
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (MangaThemesia)", false);
        downloadPages(gen);
        return;
    }
    // ── Madara cards carry a `madara:<mangaUrl>` pseudo-URL ──
    // Their pages come from a details → chapter-list → chapter-page chain (HTML,
    // not a single image page), so route BEFORE the generic scraper. Once
    // page_urls are staged the shared downloadPages() pipeline takes over.
    if (madara.mangaUrlFromRoute(url)) |manga_url| {
        const ok = loadMadaraPages(manga_url);
        state.app.comic.is_loading.store(false, .release);
        if (!ok) {
            logs.pushLog("error", "comics", "Madara chapter failed to load", true);
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (Madara)", false);
        downloadPages(gen);
        return;
    }

    // ── Suwayomi cards carry a `suwayomi:<mangaId>` pseudo-URL ──
    // Pages come from a chapters→chapter-meta→page-URL chain against the user's
    // Suwayomi-Server (which proxies the real Mihon extension), so route BEFORE
    // the generic scraper. Once page_urls are staged, downloadPages() takes over.
    if (suwayomi.mangaIdFromRoute(url)) |manga_id| {
        const ok = loadSuwayomiPages(manga_id);
        state.app.comic.is_loading.store(false, .release);
        if (!ok) {
            logs.pushLog("error", "comics", "Suwayomi chapter failed to load", true);
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (Suwayomi)", false);
        downloadPages(gen);
        return;
    }

    // Try external plugins first
    if (tryPlugins(url)) {
        logs.pushLog("info", "comics", "Comic loaded via plugin", false);
        state.app.comic.is_loading.store(false, .release);
        downloadPages(gen);
        return;
    }

    // Fallback: native HTML scrape (readallcomics et al.), routed through the
    // anti-block fetch layer so a Cloudflare/DDoS-Guard-fronted source resolves
    // via the anti-detect browser instead of handing back a challenge page.
    const html_buf = alloc.alloc(u8, 512 * 1024) catch {
        state.app.comic.is_loading.store(false, .release);
        return;
    };
    defer alloc.free(html_buf);
    const html_bytes = fetchMaybeUnblocked(url, html_buf);

    if (workers.isQuitting()) {
        state.app.comic.is_loading.store(false, .release);
        return;
    }

    if (html_bytes == 0) {
        logs.pushLog("error", "comics", "Empty response from scrape fetch", true);
        state.app.comic.is_loading.store(false, .release);
        return;
    }

    const html = html_buf[0..html_bytes];

    parseTitle(html);
    parseImageUrls(html);
    parseNavLinks(html);

    logs.pushLog("info", "comics", "Comic loaded (native)", false);
    state.app.comic.is_loading.store(false, .release);
    downloadPages(gen);
}

/// curl a URL into `dst`; returns bytes read (0 on failure). Plain-slice URL
/// (no sentinel needed) — shared by the MangaDex JSON chain and the search
/// fetchers. std.http is deliberately avoided project-wide: it SEGVs on some
/// ISP TLS resets (see tmdb_api.zig).
threadlocal var browse_generation: ?u32 = null;
fn browseEpoch() ?@import("../core/bounded_process.zig").CancelEpoch {
    const gen = browse_generation orelse return null;
    return .{ .epoch32 = .{ .value = &search_gen, .expected = gen } };
}
fn fetchUrl(url: []const u8, dst: []u8) usize {
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const body = @import("reliable_fetch.zig").fetch(url, dst, .{
        .keep_head_on_overflow = true, // pre-seam behaviour: parse the head of an oversized body
        .user_agent = pure.userAgentFor(url, @import("../core/app_meta.zig").user_agent_with_url),
        .timeout_secs = 15,
        .cancel_epoch = browseEpoch(),
    }) orelse return 0;
    return body.len;
}

/// HTML-scraper framework fetch that transparently defeats Cloudflare / DDoS-Guard
/// / captcha blocks: a fast plain GET, and on a detected challenge a re-fetch
/// through Opal's anti-detect browser. Gated internally by the `extraction_browser_opt_in`
/// config toggle (scrapeFetch checks it) — OFF ⇒ plain HTTP, i.e. the prior
/// behavior. Drop-in for the plain-GET `fetchUrl`, used by the Madara /
/// MangaThemesia base-site page fetches and the generic readallcomics scraper.
/// Returns bytes written into `dst` (0 on total failure).
///
/// NOT used for the MangaDex / HeanCms JSON APIs — those need a per-host UA
/// (pure.userAgentFor) and their own JSON contract and aren't Cloudflare-
/// challenged, so they stay on `fetchUrl`. POST endpoints (Madara admin-ajax)
/// stay on `fetchPost` — scrapeFetch is GET-only.
fn fetchMaybeUnblocked(url: []const u8, dst: []u8) usize {
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const body = scrape.scrapeFetchWithCancellation(url, dst, browseEpoch()) orelse return 0;
    return body.len;
}

/// Resolve a MangaDex manga id into a readable page list, staging the image URLs
/// into `state.app.comic.page_urls` for the shared downloadPages() pipeline.
/// Returns false if the manga has no English chapter or the API errored.
///
/// Runs ON the fetchComicThread worker (never the UI thread). All JSON buffers
/// are heap-allocated — a spawned thread's stack is only ~512KB (see CLAUDE.md).
///
/// Chain (all keyless):
///   1. /manga/{id}/feed?…&order[chapter]=asc&limit=1   → the earliest chapter
///   2. /at-home/server/{chapterId}                     → baseUrl + hash + files
///   3. {baseUrl}/data/{hash}/{file}                    → one URL per page
const MANGADEX_CHAPTER_WINDOW: u32 = 100;
pub const MangaDexChapterRow = struct {
    route_buf: [64]u8 = std.mem.zeroes([64]u8),
    route_len: usize = 0,
    title_buf: [160]u8 = std.mem.zeroes([160]u8),
    title_len: usize = 0,
    selected: bool = false,
    pub fn route(self: *const MangaDexChapterRow) []const u8 {
        return self.route_buf[0..self.route_len];
    }
    pub fn title(self: *const MangaDexChapterRow) []const u8 {
        return self.title_buf[0..self.title_len];
    }
};
var md_chapters: [MANGADEX_CHAPTER_WINDOW]MangaDexChapterRow = @as([MANGADEX_CHAPTER_WINDOW]MangaDexChapterRow, @splat(.{}));
var md_chapter_count: usize = 0;
var md_chapter_mutex: @import("../core/sync.zig").Mutex = .{};
var md_chapter_picker: bool = false; // owner-thread UI state

pub fn mangaDexChapterCount() usize {
    md_chapter_mutex.lock();
    defer md_chapter_mutex.unlock();
    return md_chapter_count;
}
pub fn mangaDexChapterRow(i: usize) ?MangaDexChapterRow {
    md_chapter_mutex.lock();
    defer md_chapter_mutex.unlock();
    return if (i < md_chapter_count) md_chapters[i] else null;
}

// The alternative URLs belong to the chapter generation that staged them.
var manga_dex_saver_urls: [128][512]u8 = undefined;
var manga_dex_saver_lens: [128]usize = @splat(0);
var manga_dex_saver_gen: std.atomic.Value(u32) = .init(0);

fn loadMangadexPages(manga_id: []const u8, chapter_offset: u32, gen: u32) bool {
    // Fetch a bounded chapter window, enabling direct chapter selection without
    // loading thousands of metadata records or assuming integer chapter labels.
    const window_offset = (chapter_offset / MANGADEX_CHAPTER_WINDOW) * MANGADEX_CHAPTER_WINDOW;
    var feed_url_buf: [320]u8 = undefined;
    const feed_url = pure.buildFeedUrl(&feed_url_buf, manga_id, MANGADEX_CHAPTER_WINDOW, window_offset) orelse return false;
    const feed_buf = alloc.alloc(u8, 1024 * 1024) catch return false;
    defer alloc.free(feed_buf);
    const feed_n = fetchUrl(feed_url, feed_buf);
    if (feed_n == 0 or workers.isQuitting()) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, feed_buf[0..feed_n], .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const data = parsed.value.object.get("data") orelse return false;
    if (data != .array) return false;
    const selected_index = chapter_offset - window_offset;
    if (selected_index >= data.array.items.len) return false;
    const selected = data.array.items[selected_index];
    if (selected != .object) return false;
    const id_value = selected.object.get("id") orelse return false;
    if (id_value != .string or !pure.isValidId(id_value.string)) return false;
    var chap_id_buf: [64]u8 = undefined;
    @memcpy(chap_id_buf[0..id_value.string.len], id_value.string);
    const chap_id = chap_id_buf[0..id_value.string.len];
    var chap_no_buf: [24]u8 = undefined;
    var chap_no_len: usize = 0;
    const attrs = selected.object.get("attributes") orelse return false;
    if (attrs == .object) if (attrs.object.get("chapter")) |value| {
        if (value == .string) {
            chap_no_len = @min(value.string.len, chap_no_buf.len);
            @memcpy(chap_no_buf[0..chap_no_len], value.string[0..chap_no_len]);
        }
    };
    var chapter_rows: [MANGADEX_CHAPTER_WINDOW]MangaDexChapterRow = @as([MANGADEX_CHAPTER_WINDOW]MangaDexChapterRow, @splat(.{}));
    var chapter_count: usize = 0;
    for (data.array.items, 0..) |entry, idx| {
        if (entry != .object or chapter_count >= chapter_rows.len) continue;
        const attributes = entry.object.get("attributes") orelse continue;
        if (attributes != .object) continue;
        const no = attributes.object.get("chapter");
        const title_value = attributes.object.get("title");
        const no_text = if (no != null and no.? == .string) no.?.string else "Special";
        const title_text = if (title_value != null and title_value.? == .string) title_value.?.string else "";
        const row = &chapter_rows[chapter_count];
        const route = pure.buildChapterRoute(&row.route_buf, manga_id, window_offset + @as(u32, @intCast(idx))) orelse continue;
        row.route_len = route.len;
        const label = std.fmt.bufPrint(&row.title_buf, "Ch. {s}{s}{s}", .{ no_text, if (title_text.len > 0) " · " else "", title_text[0..@min(title_text.len, 100)] }) catch no_text;
        if (label.ptr != row.title_buf[0..].ptr) @memcpy(row.title_buf[0..@min(label.len, row.title_buf.len)], label[0..@min(label.len, row.title_buf.len)]);
        row.title_len = @min(label.len, row.title_buf.len);
        row.selected = idx == selected_index;
        chapter_count += 1;
    }
    const total_value = parsed.value.object.get("total");
    const total: u32 = if (total_value != null and total_value.? == .integer and total_value.?.integer > 0)
        @intCast(@min(total_value.?.integer, 10000))
    else
        window_offset + @as(u32, @intCast(data.array.items.len));

    // ── 2. The @Home node serving that chapter's images ──
    var ah_url_buf: [160]u8 = undefined;
    const ah_url = pure.buildAtHomeUrl(&ah_url_buf, chap_id) orelse return false;

    const ah_buf = alloc.alloc(u8, 128 * 1024) catch return false;
    defer alloc.free(ah_buf);
    const ah_n = fetchUrl(ah_url, ah_buf);
    if (ah_n == 0 or workers.isQuitting()) return false;

    var base_buf: [256]u8 = undefined;
    const at_home = pure.parseAtHome(ah_buf[0..ah_n], &base_buf) orelse return false;
    if (state.app.comic.dl_gen.load(.acquire) != gen) return false;

    // ── 3. Stage one page URL per image ──
    const max_pages = state.app.comic.page_urls.len; // 128
    var count: usize = 0;
    var it = pure.StrIter{ .buf = at_home.files };
    var saver = pure.StrIter{ .buf = at_home.data_saver_files };
    while (it.next()) |file| {
        if (count >= max_pages) break;
        const saver_file = saver.next();
        var page_buf: [512]u8 = undefined;
        const page_url = pure.buildPageUrl(&page_buf, at_home.base_url, at_home.hash, file) orelse continue;
        if (page_url.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
        state.app.comic.page_url_lens[count] = page_url.len;
        manga_dex_saver_lens[count] = if (saver_file) |name|
            if (pure.buildDataSaverPageUrl(&manga_dex_saver_urls[count], at_home.base_url, at_home.hash, name)) |url| url.len else 0
        else
            0;
        count += 1;
    }
    if (count == 0) return false;
    manga_dex_saver_gen.store(gen, .release);
    state.app.comic.page_count = count;
    state.app.comic.prev_url_len = 0;
    state.app.comic.next_url_len = 0;
    if (chapter_offset > 0) {
        const route = pure.buildChapterRoute(&state.app.comic.prev_url, manga_id, chapter_offset - 1) orelse "";
        state.app.comic.prev_url_len = route.len;
    }
    if (chapter_offset + 1 < total) {
        const route = pure.buildChapterRoute(&state.app.comic.next_url, manga_id, chapter_offset + 1) orelse "";
        state.app.comic.next_url_len = route.len;
    }
    md_chapter_mutex.lock();
    md_chapters = chapter_rows;
    md_chapter_count = chapter_count;
    md_chapter_mutex.unlock();

    // Title: the card click already staged the series title; append the chapter
    // number so the reader header reads "Berserk · Ch. 1". A load that didn't
    // come from a card (URL paste / remote API) has no title — fall back.
    if (chap_no_len > 0) {
        var t_buf: [256]u8 = undefined;
        const existing = state.app.comic.title[0..state.app.comic.title_len];
        const title_end = std.mem.indexOf(u8, existing, " · Ch. ") orelse existing.len;
        const base_title: []const u8 = if (title_end > 0) existing[0..title_end] else "MangaDex";
        const t = std.fmt.bufPrint(&t_buf, "{s} · Ch. {s}", .{ base_title, chap_no_buf[0..chap_no_len] }) catch base_title;
        const tl = @min(t.len, state.app.comic.title.len);
        @memcpy(state.app.comic.title[0..tl], t[0..tl]);
        state.app.comic.title_len = tl;
    } else if (state.app.comic.title_len == 0) {
        const t = "MangaDex";
        @memcpy(state.app.comic.title[0..t.len], t);
        state.app.comic.title_len = t.len;
    }

    // MangaDex's CDN serves images without a Referer requirement, so leave
    // state.app.comic.referer empty — downloadSinglePage derives it per-origin.
    return true;
}

// ── HeanCms/Iken source config → derived hosts ──

/// The HeanCms API host derived from the installed site base (`https://x.com` →
/// `https://api.x.com`). Null when the "heancms" source is not installed → the
/// engine stays INERT. Routes through the tested heancms.apiHostFromBase.
fn heancmsApiHost(out: []u8) ?[]const u8 {
    const base = @import("../core/source_config.zig").get("heancms", "base") orelse return null;
    return heancms.apiHostFromBase(base, out);
}

/// Optional cover/page CDN base for relative thumbnail/image paths. Returns "" when
/// unconfigured — absolutizeCover then leaves absolute URLs alone (the common case
/// for HeanCms, which usually stores absolute image URLs) and drops relatives.
fn heancmsCdn(out: []u8) []const u8 {
    if (@import("../core/source_config.zig").get("heancms", "cdn")) |c| {
        if (c.len > 0 and c.len < out.len) {
            @memcpy(out[0..c.len], c);
            return out[0..c.len];
        }
    }
    return "";
}

/// Resolve a HeanCms series slug into a readable page list, staging image URLs
/// into `state.app.comic.page_urls` for the shared downloadPages() pipeline.
/// Returns false if the series has no free chapter or the API errored.
///
/// Runs ON the fetchComicThread worker (never the UI thread). All JSON buffers
/// are heap-allocated — a spawned thread's stack is only ~512KB (see CLAUDE.md).
///
/// Chain (all against the configured HeanCms API host):
///   1. /series/{slug}                              → the numeric series id + title
///   2. /chapter/query?series_id={id}&perPage=1000  → the first FREE chapter slug
///   3. /series/{slug}/{chapterSlug}                → one image URL per page
fn loadHeancmsPages(slug: []const u8, chapter_id: ?[]const u8) bool {
    var api_buf: [256]u8 = undefined;
    const api = heancmsApiHost(&api_buf) orelse {
        logs.pushLog("warn", "comics", "HeanCms: source not installed (inert)", false);
        return false;
    };
    var cdn_buf: [512]u8 = undefined;
    const cdn = heancmsCdn(&cdn_buf);

    // Iken first — every catalog site that still answers moved to it (Nov 2026).
    // null ⇒ the host did not answer in the Iken shape → legacy HeanCms chain.
    if (loadIkenPages(api, cdn, slug, chapter_id)) |ok| return ok;

    // Chapter-specific routes must never fall back to the legacy first chapter.
    if (chapter_id != null) return false;

    // ── 1. Series detail → numeric id (+ title) ──
    var detail_url_buf: [512]u8 = undefined;
    const detail_url = heancms.buildDetailUrl(&detail_url_buf, api, slug) orelse return false;

    const detail_buf = alloc.alloc(u8, 256 * 1024) catch return false;
    defer alloc.free(detail_buf);
    const detail_n = fetchUrl(detail_url, detail_buf);
    if (detail_n == 0 or workers.isQuitting()) return false;

    const series = heancms.parseSeriesDetail(detail_buf[0..detail_n]) orelse {
        logs.pushLog("warn", "comics", "HeanCms: series detail unparseable", false);
        return false;
    };
    if (series.id.len == 0) return false;
    // Copy id + title out of detail_buf before it is reused/freed.
    var id_buf: [24]u8 = undefined;
    if (series.id.len > id_buf.len) return false;
    @memcpy(id_buf[0..series.id.len], series.id);
    const series_id = id_buf[0..series.id.len];

    var series_title_buf: [256]u8 = undefined;
    var series_title_len: usize = 0;
    {
        var raw: [256]u8 = undefined;
        const rn = heancms.jsonUnescape(series.title, &raw);
        series_title_len = @min(rn, series_title_buf.len);
        @memcpy(series_title_buf[0..series_title_len], raw[0..series_title_len]);
    }

    // ── 2. Chapter list → first FREE chapter (paywalled ones skipped) ──
    var chap_url_buf: [512]u8 = undefined;
    const chap_url = heancms.buildChapterListUrl(&chap_url_buf, api, series_id, 1) orelse return false;

    const chap_buf = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(chap_buf);
    const chap_n = fetchUrl(chap_url, chap_buf);
    if (chap_n == 0 or workers.isQuitting()) return false;

    const chapter = heancms.firstFreeChapter(chap_buf[0..chap_n]) orelse {
        logs.pushLog("warn", "comics", "HeanCms: no free chapter (all paywalled?)", false);
        return false;
    };
    var chap_slug_buf: [160]u8 = undefined;
    if (chapter.slug.len > chap_slug_buf.len) return false;
    @memcpy(chap_slug_buf[0..chapter.slug.len], chapter.slug);
    const chap_slug = chap_slug_buf[0..chapter.slug.len];

    var chap_name_buf: [64]u8 = undefined;
    var chap_name_len: usize = 0;
    if (chapter.name.len > 0) {
        var raw: [64]u8 = undefined;
        const rn = heancms.jsonUnescape(chapter.name, &raw);
        chap_name_len = @min(rn, chap_name_buf.len);
        @memcpy(chap_name_buf[0..chap_name_len], raw[0..chap_name_len]);
    }

    // ── 3. Page images (new chapter_data.images OR old data[] shape) ──
    var pages_url_buf: [512]u8 = undefined;
    const pages_url = heancms.buildPagesUrl(&pages_url_buf, api, slug, chap_slug) orelse return false;

    const pages_buf = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(pages_buf);
    const pages_n = fetchUrl(pages_url, pages_buf);
    if (pages_n == 0 or workers.isQuitting()) return false;

    const images = heancms.pagesNode(pages_buf[0..pages_n]) orelse {
        logs.pushLog("warn", "comics", "HeanCms: chapter has no readable pages", false);
        return false;
    };

    const max_pages = state.app.comic.page_urls.len; // 128
    var count: usize = 0;
    var it = heancms.StrIter{ .buf = images };
    while (it.next()) |raw_img| {
        if (count >= max_pages) break;
        // Images arrive JSON-escaped (\/ in URLs) — unescape, then absolutize.
        var un_buf: [640]u8 = undefined;
        const un = heancms.jsonUnescape(raw_img, &un_buf);
        var page_buf: [640]u8 = undefined;
        const page_url = heancms.absolutizeCover(cdn, un_buf[0..un], &page_buf) orelse continue;
        if (page_url.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
        state.app.comic.page_url_lens[count] = page_url.len;
        count += 1;
    }
    if (count == 0) return false;
    state.app.comic.page_count = count;
    setHeancmsTitle(series_title_buf[0..series_title_len], chap_name_buf[0..chap_name_len]);
    return true;
}

/// Reader header: "Series · Chapter N". The card click already staged the
/// series title; prefer the fresh detail title so chapter changes do not append
/// their label to the previous chapter header.
fn setHeancmsTitle(series_title: []const u8, chapter_label: []const u8) void {
    var t_buf: [320]u8 = undefined;
    const existing = state.app.comic.title[0..state.app.comic.title_len];
    const base_title: []const u8 = if (series_title.len > 0)
        series_title
    else if (existing.len > 0)
        existing
    else
        "HeanCms";
    const t = heancms.readerTitle(&t_buf, base_title, chapter_label);
    const tl = @min(t.len, state.app.comic.title.len);
    // `t` may alias comic.title (base_title == existing) — copy is overlap-safe.
    std.mem.copyForwards(u8, state.app.comic.title[0..tl], t[0..tl]);
    state.app.comic.title_len = tl;
}

/// Iken reader chain (the API the HeanCms sites migrated to), same contract as
/// loadHeancmsPages. Returns null when the host does not speak Iken (caller
/// falls back to the legacy chain), else whether pages were staged.
///   1. /api/post?postSlug={slug}                       → numeric post id + title
///   2. /api/chapters?postId={id}&skip=S&take=100&order=asc (paged) → the
///      requested (or first) FREE chapter + its free neighbours → prev/next routes
///   3. /api/chapter?postId={id}&chapterId={cid}        → images[].url
fn loadIkenPages(api: []const u8, cdn: []const u8, slug: []const u8, chapter_id: ?[]const u8) ?bool {
    var url_buf: [512]u8 = undefined;
    const buf = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(buf);

    // ── 1. Post detail → numeric id (+ title) ──
    const post_url = heancms.buildIkenPostUrl(&url_buf, api, slug) orelse return null;
    var n = fetchUrl(post_url, buf);
    if (workers.isQuitting()) return false;
    if (n == 0 or !heancms.isIkenPost(buf[0..n])) return null;
    const series = heancms.parseIkenDetail(buf[0..n]) orelse {
        logs.pushLog("warn", "comics", "Iken: series is a novel or unparseable", false);
        return false;
    };
    // Copy id + title out before `buf` is reused.
    var id_buf: [24]u8 = undefined;
    if (series.id.len > id_buf.len) return false;
    @memcpy(id_buf[0..series.id.len], series.id);
    const post_id = id_buf[0..series.id.len];
    var title_buf: [256]u8 = undefined;
    const title_len = heancms.jsonUnescape(series.title, &title_buf);

    // Walk ascending pages until the requested chapter and its free successor
    // are known. Metadata is owned across fetch-buffer reuse.
    var nav: heancms.IkenNavigation = .{};
    // Paging stops via the tested heancms.ikenNextSkip (series total, short
    // page without a total, IKEN_CHAPTER_CAP, or successor found).
    var skip: usize = 0;
    while (true) {
        const chap_url = heancms.buildIkenChapterListPageUrl(&url_buf, api, post_id, skip) orelse return false;
        n = fetchUrl(chap_url, buf);
        if (n == 0 or workers.isQuitting()) return false;
        const count = nav.append(buf[0..n], chapter_id) orelse return false;
        skip = heancms.ikenNextSkip(skip, count, heancms.ikenTotalChapterCount(buf[0..n]), nav.next != null) orelse break;
    }
    const chapter = nav.current orelse {
        logs.pushLog("warn", "comics", "Iken: requested chapter unavailable or locked", false);
        return false;
    };
    const chap_id = chapter.idSlice();
    var label_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "Ch. {s}", .{chapter.numberSlice()}) catch "";

    // ── 3. Page images ──
    const pages_url = heancms.buildIkenPagesUrl(&url_buf, api, post_id, chap_id) orelse return false;
    n = fetchUrl(pages_url, buf);
    if (n == 0 or workers.isQuitting()) return false;

    const max_pages = state.app.comic.page_urls.len; // 128
    var count: usize = 0;
    var it = heancms.IkenImageIter.init(buf[0..n]);
    while (it.next()) |raw_img| {
        if (count >= max_pages) break;
        var un_buf: [640]u8 = undefined;
        const un = heancms.jsonUnescape(raw_img, &un_buf);
        var page_buf: [640]u8 = undefined;
        const page_url = heancms.absolutizeCover(cdn, un_buf[0..un], &page_buf) orelse continue;
        if (page_url.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
        state.app.comic.page_url_lens[count] = page_url.len;
        count += 1;
    }
    if (count == 0) {
        logs.pushLog("warn", "comics", "Iken: chapter has no readable pages", false);
        return false;
    }
    state.app.comic.page_count = count;
    if (nav.previous) |previous| {
        const route = heancms.buildIkenChapterRoute(&state.app.comic.prev_url, slug, previous.idSlice()) orelse "";
        state.app.comic.prev_url_len = route.len;
    }
    if (nav.next) |next| {
        const route = heancms.buildIkenChapterRoute(&state.app.comic.next_url, slug, next.idSlice()) orelse "";
        state.app.comic.next_url_len = route.len;
    }
    setHeancmsTitle(title_buf[0..title_len], label);
    return true;
}
/// The MangaThemesia base URL for a site, or null when the source is not
/// installed (→ inert). Read fresh each call; the slice points into the
/// source_config static table so it must be copied before the next reload().
fn themesiaBase() ?[]const u8 {
    return @import("../core/source_config.zig").get("mangathemesia", "base");
}

/// The site's `mangaUrlDirectory` (default "/manga" when the plugin omits it).
fn themesiaDir() []const u8 {
    return @import("../core/source_config.zig").get("mangathemesia", "dir") orelse mt.DEFAULT_DIR;
}

/// Resolve a MangaThemesia manga-detail URL into a readable page list, staging
/// the image URLs into `state.app.comic.page_urls` for the shared downloadPages()
/// pipeline. Returns false when the manga has no chapters or the fetch errored.
///
/// Runs ON the fetchComicThread worker (never the UI thread). All HTML buffers
/// are heap-allocated — a spawned thread's stack is only ~512KB (see CLAUDE.md).
///
/// Chain:
///   1. GET {detail_url}                → parse chapter list (earliest = last)
///   2. GET {earliest chapter url}      → parse page images
///   3. stage page URLs + set Referer   → downloadPages() fetches each page
fn loadThemesiaPages(detail_url: []const u8) bool {
    if (detail_url.len == 0 or detail_url.len > 1024) return false;
    if (!std.mem.startsWith(u8, detail_url, "http")) return false;

    // Base for resolving relative page/chapter URLs. Prefer the installed base;
    // fall back to the detail URL's own origin so a paste still resolves.
    var base_buf: [256]u8 = undefined;
    const base = blk: {
        if (themesiaBase()) |b| {
            const n = @min(b.len, base_buf.len);
            @memcpy(base_buf[0..n], b[0..n]);
            break :blk base_buf[0..n];
        }
        break :blk detail_url;
    };

    // ── 1. Details HTML → chapter list ──
    const detail_html = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(detail_html);
    const dn = fetchMaybeUnblocked(detail_url, detail_html);
    if (dn == 0 or workers.isQuitting()) return false;

    // Walk the chapter list; it is newest-first, so the LAST entry is chapter 1.
    // Keep that one (mirrors the MangaDex path, which opens the earliest chapter).
    var chap_url_buf: [512]u8 = undefined;
    var chap_url_len: usize = 0;
    var chap_name_buf: [128]u8 = undefined;
    var chap_name_len: usize = 0;
    {
        var it = mt.chapterIter(detail_html[0..dn]);
        while (it.next()) |ch| {
            var abs_buf: [512]u8 = undefined;
            const abs = mt.resolveUrl(base, ch.url, &abs_buf);
            if (abs.len == 0 or abs.len > chap_url_buf.len) continue;
            @memcpy(chap_url_buf[0..abs.len], abs);
            chap_url_len = abs.len;
            const nl = @min(ch.name.len, chap_name_buf.len);
            @memcpy(chap_name_buf[0..nl], ch.name[0..nl]);
            chap_name_len = nl;
        }
    }
    if (chap_url_len == 0) {
        logs.pushLog("warn", "comics", "MangaThemesia: no chapters found for this title", false);
        return false;
    }
    const chap_url = chap_url_buf[0..chap_url_len];

    // ── 2. Chapter HTML → page images ──
    const chap_html = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(chap_html);
    const cn = fetchMaybeUnblocked(chap_url, chap_html);
    if (cn == 0 or workers.isQuitting()) return false;

    const count = mt.parsePages(
        chap_html[0..cn],
        base,
        &state.app.comic.page_urls,
        &state.app.comic.page_url_lens,
    );
    if (count == 0) return false;
    state.app.comic.page_count = count;

    // Title: the card click staged the series title; append the chapter name so
    // the reader header reads "One Piece · Chapter 1". A load with no prior title
    // (URL paste / remote API) falls back to the chapter name alone.
    if (chap_name_len > 0) {
        var t_buf: [256]u8 = undefined;
        const existing = state.app.comic.title[0..state.app.comic.title_len];
        const t = if (existing.len > 0)
            (std.fmt.bufPrint(&t_buf, "{s} · {s}", .{ existing, chap_name_buf[0..chap_name_len] }) catch existing)
        else
            chap_name_buf[0..chap_name_len];
        const tl = @min(t.len, state.app.comic.title.len);
        @memcpy(state.app.comic.title[0..tl], t[0..tl]);
        state.app.comic.title_len = tl;
    }

    // MangaThemesia image CDNs 403 without the chapter URL as Referer — stash it
    // so downloadSinglePage adds `Referer:` + a browser-style `Accept:` header.
    const rl = @min(chap_url.len, state.app.comic.referer.len);
    @memcpy(state.app.comic.referer[0..rl], chap_url[0..rl]);
    state.app.comic.referer_len = rl;
    return true;
}

/// POST `body` to `url` with the AJAX marker header, reading the response into
/// `dst`; returns bytes read (0 on failure). Used by the Madara chapter-list
/// fallbacks (admin-ajax.php + the newer `{mangaUrl}ajax/chapters`), both of
/// which WordPress only answers to an `X-Requested-With: XMLHttpRequest` POST.
fn fetchPost(url: []const u8, body: []const u8, dst: []u8) usize {
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const resp = @import("reliable_fetch.zig").fetch(url, dst, .{
        .keep_head_on_overflow = true, // pre-seam behaviour: parse the head of an oversized body
        .user_agent = pure.userAgentFor(url, @import("../core/app_meta.zig").user_agent_with_url),
        .headers = &.{.{ .name = "X-Requested-With", .value = "XMLHttpRequest" }},
        .post_body = body,
        .timeout_secs = 15,
    }) orelse return 0;
    return resp.len;
}

/// Resolve a Madara `madara:<mangaUrl>` route into a readable page list, staging
/// the image URLs into `state.app.comic.page_urls` for the shared downloadPages()
/// pipeline. Returns false when the source isn't installed, the manga has no
/// chapter, or the chapter is AES-protected (v1 skips those).
///
/// Runs ON the fetchComicThread worker (never the UI thread). All HTML buffers
/// are heap-allocated — a spawned thread's stack is only ~512KB (see CLAUDE.md).
/// ALL parsing goes through the tested `manga_madara_pure` module.
///
/// Chain:
///   1. GET  {mangaUrl}                         → details (title + chapter list)
///   2. (if no inline chapters) POST admin-ajax → chapter list; else POST
///      {mangaUrl}ajax/chapters                 → chapter list
///   3. GET  {chapterUrl}                        → page images (Referer required)
fn loadMadaraPages(manga_url: []const u8) bool {
    const base = madaraBase() orelse return false;
    // Copy the base out of the source_config static table (it can be reloaded).
    var base_buf: [256]u8 = undefined;
    if (base.len > base_buf.len) return false;
    @memcpy(base_buf[0..base.len], base);
    const b = base_buf[0..base.len];

    // ── 1. Details page ── (a long-running series lists 1000+ inline chapters:
    // ~750 KB observed, which overflowed 512 KB into a failed fetch)
    const details_buf = alloc.alloc(u8, 2 * 1024 * 1024) catch return false;
    defer alloc.free(details_buf);
    const dn = fetchMaybeUnblocked(manga_url, details_buf);
    if (dn == 0 or workers.isQuitting()) return false;
    const details_html = details_buf[0..dn];

    const details = madara.parseDetails(details_html);

    // Title (copy out before the buffer is reused/freed).
    if (details.title.len > 0) {
        const tl = @min(details.title.len, state.app.comic.title.len);
        @memcpy(state.app.comic.title[0..tl], details.title[0..tl]);
        state.app.comic.title_len = tl;
    } else if (state.app.comic.title_len == 0) {
        const t = "Manga";
        @memcpy(state.app.comic.title[0..t.len], t);
        state.app.comic.title_len = t.len;
    }

    // ── 2. Chapter list — pick the OLDEST chapter (document order is
    //       newest→oldest, so the last entry is chapter 1: "read from start"). ──
    var chosen_buf: [512]u8 = undefined;
    var chosen_len: usize = 0;
    const pickOldest = struct {
        fn run(html: []const u8, out: []u8) usize {
            var it = madara.ChapterIter{ .html = html };
            var len: usize = 0;
            while (it.next()) |ch| {
                if (ch.url.len == 0 or ch.url.len > out.len) continue;
                @memcpy(out[0..ch.url.len], ch.url);
                len = ch.url.len; // keep overwriting → ends on the last (oldest)
            }
            return len;
        }
    }.run;

    chosen_len = pickOldest(details_html, &chosen_buf);

    // Fallback A: the WordPress admin-ajax.php chapter endpoint (data-id form).
    var ajax_buf: ?[]u8 = null;
    defer if (ajax_buf) |ab| alloc.free(ab);
    if (chosen_len == 0) {
        if (madara.dataIdFromHolder(details_html)) |data_id| {
            var url_buf: [320]u8 = undefined;
            var body_buf: [128]u8 = undefined;
            if (madara.buildAjaxUrl(&url_buf, b)) |ajax_url| {
                if (madara.buildAjaxBody(&body_buf, data_id)) |body| {
                    const ab = alloc.alloc(u8, 256 * 1024) catch return false;
                    ajax_buf = ab;
                    const an = fetchPost(ajax_url, body, ab);
                    if (an > 0 and !workers.isQuitting()) chosen_len = pickOldest(ab[0..an], &chosen_buf);
                }
            }
        }
    }
    // Fallback B: the newer `{mangaUrl}ajax/chapters` endpoint (empty body).
    if (chosen_len == 0) {
        var url_buf: [320]u8 = undefined;
        const dir = std.mem.trimEnd(u8, manga_url, "/");
        if (std.fmt.bufPrint(&url_buf, "{s}/ajax/chapters", .{dir})) |ajax2_url| {
            if (ajax_buf == null) ajax_buf = alloc.alloc(u8, 256 * 1024) catch return false;
            const ab = ajax_buf.?;
            const an = fetchPost(ajax2_url, "", ab);
            if (an > 0 and !workers.isQuitting()) chosen_len = pickOldest(ab[0..an], &chosen_buf);
        } else |_| {}
    }
    if (chosen_len == 0) {
        logs.pushLog("warn", "comics", "Madara: no chapters found for this title", false);
        return false;
    }

    // Resolve the chosen chapter URL to absolute, and stash it as the Referer the
    // page-image fetches will send (many Madara CDNs 403 without it).
    var chap_abs_buf: [640]u8 = undefined;
    const chapter_url = madara.resolveUrl(b, chosen_buf[0..chosen_len], &chap_abs_buf);
    if (chapter_url.len == 0 or !std.mem.startsWith(u8, chapter_url, "http")) return false;
    const rl = @min(chapter_url.len, state.app.comic.referer.len);
    @memcpy(state.app.comic.referer[0..rl], chapter_url[0..rl]);
    state.app.comic.referer_len = rl;

    // ── 3. Chapter page images ──
    const chap_buf = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(chap_buf);
    const cn = fetchMaybeUnblocked(chapter_url, chap_buf);
    if (cn == 0 or workers.isQuitting()) return false;
    const chapter_html = chap_buf[0..cn];

    // v1 skip: AES "chapter-protector" encrypted images (rare) — surface a toast
    // instead of implementing OpenSSL AES now.
    if (madara.isProtected(chapter_html)) {
        logs.pushLog("warn", "comics", "Madara: chapter is AES-protected (skipped)", false);
        state.showToastTyped("This chapter is protected and can't be read yet", .warning);
        return false;
    }

    const max_pages = state.app.comic.page_urls.len; // 128
    var count: usize = 0;
    var pit = madara.PageIter.init(chapter_html);
    while (pit.next()) |raw| {
        if (count >= max_pages) break;
        var pbuf: [700]u8 = undefined;
        const abs = madara.resolveUrl(b, raw, &pbuf);
        if (abs.len == 0 or abs.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..abs.len], abs);
        state.app.comic.page_url_lens[count] = abs.len;
        count += 1;
    }
    if (count == 0) {
        logs.pushLog("warn", "comics", "Madara: chapter had no readable pages", false);
        return false;
    }
    state.app.comic.page_count = count;
    return true;
}

/// Scan ~/.config/opal/plugins/comics/ for .lua/.py/.sh scripts,
/// execute each with url as arg1, parse JSON stdout.
fn tryPlugins(url: []const u8) bool {
    // 1) Try bundled plugins/ directory (shipped with app)
    if (tryPluginsInDir("plugins", url)) return true;

    // 2) Try user plugins directory
    var __cfg_buf_0: [512]u8 = undefined;
    const home = @import("../core/paths.zig").configDir(&__cfg_buf_0);
    var dir_buf: [256]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/plugins/comics", .{home}) catch return false;
    return tryPluginsInDir(dir_path, url);
}

fn tryPluginsInDir(dir_path: []const u8, url: []const u8) bool {
    var dir = @import("../core/io_global.zig").cwdOpenDir(dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(@import("../core/io_global.zig").io());

    var iter = dir.iterate();
    while (iter.next(@import("../core/io_global.zig").io()) catch null) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.name;

        // Determine interpreter based on extension
        const interpreter: []const u8 = if (std.mem.endsWith(u8, name, ".lua"))
            "lua"
        else if (std.mem.endsWith(u8, name, ".py"))
            "python3"
        else if (std.mem.endsWith(u8, name, ".sh"))
            "bash"
        else
            continue;

        // Build full path
        var path_buf: [512]u8 = undefined;
        const full_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir_path, name }) catch continue;

        // Execute: <interpreter> <plugin_path> <url>
        const argv = [_][]const u8{ interpreter, full_path, url };
        var child = @import("../core/io_global.zig").Child.init(&argv, alloc);
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Ignore;
        _ = child.spawn() catch continue;

        const json_buf = alloc.alloc(u8, 256 * 1024) catch continue;
        defer alloc.free(json_buf);
        const json_len = if (child.stdout) |*stdout| @import("../core/io_global.zig").readAll(stdout, json_buf) catch 0 else 0;
        const term = child.wait() catch continue;

        // Plugin exited non-zero = "not my domain", try next
        if (term != .exited or term.exited != 0 or json_len < 10) continue;

        // Parse JSON response
        if (parsePluginJson(json_buf[0..json_len])) {
            var msg_buf: [320]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "Plugin matched: {s}", .{name}) catch "Plugin matched";
            logs.pushLog("info", "comics", msg, false);
            return true;
        }
    }
    return false;
}

/// Parse the JSON output from a comic plugin and populate state.
fn parsePluginJson(json: []const u8) bool {
    // Simple manual JSON parsing — extract "title", "pages", "next_url", "prev_url"

    // Title
    if (findJsonString(json, "\"title\":\"")) |title| {
        const len = @min(title.len, 255);
        @memcpy(state.app.comic.title[0..len], title[0..len]);
        state.app.comic.title_len = len;
    }

    // Next URL
    // Plugin output is untrusted: next/prev/page links must be plain http(s)
    // (reader_pure.isSafeLink), never cbz:/file:/javascript: routes.
    if (findJsonString(json, "\"next_url\":\"")) |nxt| {
        if (!reader_pure.isSafeLink(nxt)) {
            state.app.comic.next_url_len = 0;
        } else {
            const len = @min(nxt.len, 511);
            @memcpy(state.app.comic.next_url[0..len], nxt[0..len]);
            state.app.comic.next_url_len = len;
        }
    } else {
        state.app.comic.next_url_len = 0;
    }

    // Prev URL
    if (findJsonString(json, "\"prev_url\":\"")) |prv| {
        if (!reader_pure.isSafeLink(prv)) {
            state.app.comic.prev_url_len = 0;
        } else {
            const len = @min(prv.len, 511);
            @memcpy(state.app.comic.prev_url[0..len], prv[0..len]);
            state.app.comic.prev_url_len = len;
        }
    } else {
        state.app.comic.prev_url_len = 0;
    }

    // Pages array
    var count: usize = 0;
    const pages_start = std.mem.indexOf(u8, json, "\"pages\":[") orelse return false;
    var pos = pages_start + 9; // skip "pages":[

    while (pos < json.len and count < 128) {
        // Find next quoted string
        const q1 = std.mem.indexOfScalar(u8, json[pos..], '"') orelse break;
        const abs_q1 = pos + q1 + 1;
        if (abs_q1 >= json.len) break;
        const q2 = std.mem.indexOfScalar(u8, json[abs_q1..], '"') orelse break;
        const page_url = json[abs_q1 .. abs_q1 + q2];

        if (page_url.len > 10 and page_url.len < 512 and reader_pure.isSafeLink(page_url)) {
            @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
            state.app.comic.page_url_lens[count] = page_url.len;
            count += 1;
        }

        pos = abs_q1 + q2 + 1;
        // Skip comma or closing bracket
        if (pos < json.len and json[pos] == ']') break;
    }

    state.app.comic.page_count = count;
    return count > 0;
}

/// Extract a simple JSON string value after a key prefix like "key":"
fn findJsonString(json: []const u8, key: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, json, key) orelse return null;
    const val_start = start + key.len;
    if (val_start >= json.len) return null;
    // Find closing unescaped quote
    var i: usize = val_start;
    while (i < json.len) : (i += 1) {
        if (json[i] == '"' and (i == val_start or json[i - 1] != '\\')) {
            const val = json[val_start..i];
            if (val.len == 0) return null;
            return val;
        }
    }
    return null;
}

fn parseTitle(html: []const u8) void {
    // Look for: <title>...<title> or series name in <h1>
    if (findBetween(html, "<title>", "</title>")) |title| {
        const clean = std.mem.trimEnd(u8, title, " \t\r\n");
        const len = @min(clean.len, 255);
        @memcpy(state.app.comic.title[0..len], clean[0..len]);
        state.app.comic.title_len = len;
    }
}

fn parseImageUrls(html: []const u8) void {
    // readallcomics.com uses images hosted on bp.blogspot.com
    // Pattern: src="https://X.bp.blogspot.com/..."
    var count: usize = 0;
    var pos: usize = 0;

    while (pos < html.len and count < 128) {
        // Find img src
        const src_start = findSubstring(html[pos..], "src=\"https://") orelse break;
        const abs_start = pos + src_start + 5; // skip 'src="'
        const src_end = std.mem.indexOfScalar(u8, html[abs_start..], '"') orelse break;
        const img_url = html[abs_start .. abs_start + src_end];
        pos = abs_start + src_end;

        // Filter: only blogspot CDN images (actual comic pages)
        if (std.mem.indexOf(u8, img_url, "bp.blogspot.com") == null and
            std.mem.indexOf(u8, img_url, "blogger.googleusercontent") == null) continue;

        // Skip tiny icons/thumbnails
        if (src_end < 30) continue;

        if (img_url.len < 512 and reader_pure.isSafeLink(img_url)) {
            @memcpy(state.app.comic.page_urls[count][0..img_url.len], img_url);
            state.app.comic.page_url_lens[count] = img_url.len;
            count += 1;
        }
    }

    state.app.comic.page_count = count;
}

fn parseNavLinks(html: []const u8) void {
    state.app.comic.next_url_len = 0;
    state.app.comic.prev_url_len = 0;

    // Look for: href="...">...Next...
    // Scraped hrefs are untrusted: only plain http(s) links become nav targets.
    if (findLinkWithText(html, "Next")) |next_url| {
        if (reader_pure.isSafeLink(next_url)) {
            const len = @min(next_url.len, 511);
            @memcpy(state.app.comic.next_url[0..len], next_url[0..len]);
            state.app.comic.next_url_len = len;
        }
    }

    if (findLinkWithText(html, "Prev")) |prev_url| {
        if (reader_pure.isSafeLink(prev_url)) {
            const len = @min(prev_url.len, 511);
            @memcpy(state.app.comic.prev_url[0..len], prev_url[0..len]);
            state.app.comic.prev_url_len = len;
        }
    }
}

fn downloadPages(gen: u32) void {
    // Download comic page images in PARALLEL — 8 concurrent threads
    const BATCH = 8;
    var threads: [BATCH]?std.Thread = @as([BATCH]?std.Thread, @splat(null));
    var page_idx: usize = 0;

    while (page_idx < state.app.comic.page_count) {
        // Superseded by a newer comic load → stop spawning work for this one.
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        var active: usize = 0;

        // Spawn batch of download threads
        while (active < BATCH and page_idx < state.app.comic.page_count) {
            if (state.app.comic.page_pixels[page_idx] != null or
                state.app.comic.page_url_lens[page_idx] == 0)
            {
                page_idx += 1;
                continue;
            }
            threads[active] = @import("../core/workers.zig").spawnLegacy(downloadSinglePage, .{ page_idx, gen }) catch null;
            active += 1;
            page_idx += 1;
        }

        // Wait for all threads in this batch
        for (0..active) |t| {
            if (threads[t]) |th| th.join();
            threads[t] = null;
        }
    }
    markMissingPages(gen);
}

fn downloadSinglePage(i: usize, gen: u32) void {
    workers.enter();
    defer workers.leave();
    // Register as an active download writer for the whole of this function so
    // freeComicPages (which waits for dl_in_flight to hit 0 after cancelling)
    // cannot free page_pixels while we might still write into it. See the UAF
    // guard in freeComicPages().
    _ = state.app.comic.dl_in_flight.fetchAdd(1, .acq_rel);
    defer _ = state.app.comic.dl_in_flight.fetchSub(1, .acq_rel);

    // Cancelled before we even started (comic switched) → bail.
    if (state.app.comic.dl_gen.load(.acquire) != gen) return;

    const url = state.app.comic.page_urls[i][0..state.app.comic.page_url_lens[i]];
    if (url.len == 0) return;

    // Per-host UA (pure.userAgentFor). The MangaDex page CDN accepts either UA,
    // but routing through the one selector keeps every comics fetch consistent
    // and means a future MangaDex host can't silently regress to a 400.
    const ua = pure.userAgentFor(url, @import("../core/app_meta.zig").user_agent_with_url);

    // OPDS-PSE page streams (Komga/Kavita) require HTTP Basic auth on EVERY page
    // fetch. loadPseBook stashes the full "Authorization: Basic …" line here; it
    // is set once before the download workers spawn and never mutated mid-load,
    // and is empty for scraper/MangaDex sources (which append no extra header).
    const auth = state.app.comic.auth_header[0..state.app.comic.auth_header_len];

    // MangaThemesia image CDNs 403 without a matching Referer (the chapter URL)
    // and expect a browser-style Accept. loadThemesiaPages stashes the chapter URL
    // in `referer`; it is empty for scraper / MangaDex / OPDS sources (which need
    // no Referer), so this whole block is inert for them.
    const referer = state.app.comic.referer[0..state.app.comic.referer_len];

    // Reliable-fetch seam: the Basic auth line travels over curl's stdin
    // config (secret_headers), never argv. A comic switch bumps dl_gen, which
    // the cancel epoch turns into an immediate curl stop.
    var secret: [1]@import("reliable_fetch.zig").Header = undefined;
    var secret_n: usize = 0;
    if (auth.len > 0) {
        const colon = std.mem.indexOfScalar(u8, auth, ':') orelse return;
        secret[0] = .{ .name = auth[0..colon], .value = std.mem.trim(u8, auth[colon + 1 ..], " ") };
        secret_n = 1;
    }
    const accept_hdr = [_]@import("reliable_fetch.zig").Header{.{ .name = "Accept", .value = "image/avif,image/webp,image/png,image/jpeg,*/*" }};

    const max_img = 5 * 1024 * 1024;
    const tmp_buf = alloc.alloc(u8, max_img) catch return;
    defer alloc.free(tmp_buf);
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const fetch = @import("reliable_fetch.zig");
    const opts: fetch.Opts = .{
        .user_agent = ua,
        .referer = if (referer.len > 0) referer else null,
        .headers = if (referer.len > 0) &accept_hdr else &.{},
        .secret_headers = secret[0..secret_n],
        .timeout_secs = 15,
        .cancel_epoch = .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } },
    };
    var body = fetch.fetch(url, tmp_buf, opts) orelse tmp_buf[0..0];
    if (!pure.acceptsPageBody(body) and state.app.comic.dl_gen.load(.acquire) == gen and
        manga_dex_saver_gen.load(.acquire) == gen and manga_dex_saver_lens[i] > 0)
    {
        const saver_url = manga_dex_saver_urls[i][0..manga_dex_saver_lens[i]];
        @import("../core/rate_limit.zig").acquireUrl(saver_url, 2.0);
        body = fetch.fetch(saver_url, tmp_buf, opts) orelse return;
    }

    // Quitting → freeComicPages may already have run; don't publish a buffer
    // nothing will free.
    if (workers.isQuitting()) return;

    if (pure.acceptsPageBody(body)) {
        const pixels = alloc.dupe(u8, body) catch return;
        // Re-check the generation IMMEDIATELY before publishing. If the comic was
        // switched, this buffer belongs to no one — free it and bail rather than
        // write into a page_pixels slot the new comic owns. We still hold
        // dl_in_flight here, so freeComicPages cannot have freed the array yet.
        if (state.app.comic.dl_gen.load(.acquire) != gen) {
            alloc.free(pixels);
            return;
        }
        state.app.comic.page_pixels[i] = pixels;
        _ = state.app.comic.dl_progress.fetchAdd(1, .acq_rel);
        // The idle owner loop must render to schedule this page's decode.
        state.wakeUi();
    }
}

// ══════════════════════════════════════════════════════════
// Search readallcomics.com
// ══════════════════════════════════════════════════════════

// ── Comic search results (parsed from the readallcomics search page) ──
// readallcomics serves 20 results per page (WordPress `&paged=N`). 120 holds
// six pages so infinite-scroll can grow the listing well past one screen.
pub const MAX_SEARCH_RESULTS = 120;
const RESULTS_PER_PAGE = 20; // readallcomics page size (confirmed from live HTML)
var sr_urls: [MAX_SEARCH_RESULTS][256]u8 = undefined;
var sr_url_lens: [MAX_SEARCH_RESULTS]usize = std.mem.zeroes([MAX_SEARCH_RESULTS]usize);
var sr_titles: [MAX_SEARCH_RESULTS][160]u8 = undefined;
var search_rows_mutex: @import("../core/sync.zig").Mutex = .{};
var sr_title_lens: [MAX_SEARCH_RESULTS]usize = std.mem.zeroes([MAX_SEARCH_RESULTS]usize);

// ── Per-result cover art (lazy curl → stbi decode → GPU texture) ──
// The readallcomics search page wraps every result in
//   <a … title="TITLE" class="book-link"> <img src="COVER" class="book-cover">
//   … <a … class="latest-chapter">CHAPTER</a>
// so a cover URL is available for essentially every hit. We still degrade to a
// gradient placeholder card if one happens to be missing.
var sr_cover_urls: [MAX_SEARCH_RESULTS][512]u8 = undefined;
var sr_cover_url_lens: [MAX_SEARCH_RESULTS]usize = std.mem.zeroes([MAX_SEARCH_RESULTS]usize);
var sr_cover_pixels: [MAX_SEARCH_RESULTS]?[]u8 = @as([MAX_SEARCH_RESULTS]?[]u8, @splat(null));
var sr_cover_w: [MAX_SEARCH_RESULTS]u32 = std.mem.zeroes([MAX_SEARCH_RESULTS]u32);
var sr_cover_h: [MAX_SEARCH_RESULTS]u32 = std.mem.zeroes([MAX_SEARCH_RESULTS]u32);
var sr_cover_tex: [MAX_SEARCH_RESULTS]?dvui.Texture = @as([MAX_SEARCH_RESULTS]?dvui.Texture, @splat(null));
/// Uploaded search/browse covers (UI-thread state; used by the iOS UI walk).
pub fn coversReady() usize {
    var n: usize = 0;
    for (sr_cover_tex) |tex| n += @intFromBool(tex != null);
    return n;
}
var sr_cover_fetching: [MAX_SEARCH_RESULTS]std.atomic.Value(bool) = @as([MAX_SEARCH_RESULTS]std.atomic.Value(bool), @splat(std.atomic.Value(bool).init(false)));
// Per-slot failure latch: set TRUE by coverWorker when a fetch yields no pixels
// (404 / undecodable / truncated download). Gates fetchCover so a dead cover
// stops re-spawning a curl worker every frame. Plain bool — mirrors the sibling
// pixel/w/h fields (and TmdbItem.poster_failed): the single writer is the slot's
// own coverWorker (serialized by the sr_cover_fetching claim), the render thread
// reads it. Reset when a slot is reclaimed (freeCoverSlot) or refilled with a
// fresh URL (parseSearchResults), so a new search always retries covers.
var sr_cover_failed: [MAX_SEARCH_RESULTS]bool = @as([MAX_SEARCH_RESULTS]bool, @splat(false));
// Global cap on simultaneous cover fetches: a full search grid (up to
// MAX_SEARCH_RESULTS=120 cards) would otherwise spawn 120 curl+decode workers at
// once (each up to ~4 MB), a process/memory storm. Mirrors core/poster.zig.
var cover_in_flight: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
const MAX_COVER_CONCURRENT: u32 = 8;
// Per-slot generation: the search generation that last wrote this slot's cover
// URL. The RENDER THREAD compares against `covers_render_gen` to reclaim stale
// textures/pixels — so only the render thread ever destroys textures or frees
// cover pixels (the worker only writes URLs). This sidesteps a worker↔render
// double-free on the pixel buffers entirely.
var sr_cover_gen: [MAX_SEARCH_RESULTS]u32 = std.mem.zeroes([MAX_SEARCH_RESULTS]u32);
var covers_render_gen: u32 = 0;
var cover_render_hash: [MAX_SEARCH_RESULTS]u64 = @splat(0);
var cover_pixel_hash: [MAX_SEARCH_RESULTS]u64 = @splat(0);

var sr_count: usize = 0;
/// True while a search worker is in flight. Atomic: the worker clears it, and
/// both the render thread and remote.zig's connection threads poll it.
var sr_searching_v: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var loaded_default: bool = false;
var default_requested = std.atomic.Value(bool).init(false);
var last_fetch_s: i64 = 0; // SWR cache timestamp

pub fn setLoadingFixtureForTest(enabled: bool) void {
    if (!@import("builtin").is_test) @compileError("Native fixture is test-only");
    sr_count = 0;
    loaded_default = true;
    default_requested.store(true, .release);
    search_pending.store(false, .release);
    sr_searching_v.store(enabled, .release);
    loading_more.store(false, .release);
    state.app.comic.is_loading.store(false, .release);
    state.app.comic.page_count = 0;
}

pub fn setNativeFixtureForTest(textures: []const dvui.Texture) void {
    if (!@import("builtin").is_test) @compileError("Native fixture is test-only");
    freeSearchCovers();
    sr_count = @min(textures.len, MAX_SEARCH_RESULTS);
    loaded_default = true;
    last_fetch_s = 9_999_999_999;
    sr_searching_v.store(false, .release);
    const title = "A long illustrated story — Adventures Beyond the Distant Horizon";
    const url = "https://example.invalid/offline-comic";
    const gen = search_gen.load(.acquire);
    covers_render_gen = gen;
    for (textures[0..sr_count], 0..) |art, i| {
        @memcpy(sr_titles[i][0..title.len], title);
        sr_title_lens[i] = title.len;
        @memcpy(sr_urls[i][0..url.len], url);
        sr_url_lens[i] = url.len;
        sr_cover_url_lens[i] = 0;
        sr_cover_tex[i] = art;
        sr_cover_w[i] = art.width;
        sr_cover_h[i] = art.height;
        sr_cover_gen[i] = gen;
    }
}
var sr_query_buf: [256]u8 = undefined;
var sr_query_len: usize = 0;

// ══════════════════════════════════════════════════════════
// Encrypted on-disk content cache — default-feed stale-while-revalidate.
//
// The tab opens on a default popular feed (DEFAULT_FEED_QUERY on the `all`
// source). We serialize that fresh listing's TEXT rows (title + novel URL)
// through the tested content_cache_pure Writer/Reader and persist them, so the
// next cold start paints the grid INSTANTLY instead of a blank box + spinner.
//
// Covers are deliberately NOT seeded: they ride the generation-gated,
// render-thread-owned reclaim (sr_cover_gen / reclaimStaleCovers), and driving a
// coverWorker for a soon-to-be-replaced seeded row would race the fetch worker's
// URL rewrite. Seeded rows carry cover_url_len==0 (→ fetchCover no-ops); the
// revalidating fetch — kicked the SAME frame via the existing SWR branch — fills
// covers from live data. sr_* are FIXED module-static arrays (never realloc'd).
// Gated on content_cache_enabled; TTL is the shared SWR window.
// ══════════════════════════════════════════════════════════
const content_cache = @import("../core/content_cache.zig");
const ccp = @import("../core/content_cache_pure.zig");
const COMICS_CACHE_TTL_S: i64 = @import("browse_cache.zig").TTL_S;
const COMICS_CACHE_KEY = "comics:browse:popular:v2"; // default feed = DEFAULT_FEED_QUERY on `all`
const COMICS_BLOB_CAP: usize = 96 * 1024;
const DEFAULT_FEED_QUERY = "";

/// SWR write — persist the default feed's text rows. Called from searchWorker
/// (same thread that wrote sr_*, so they're stable) only for the default feed.
fn putDefaultCache() void {
    if (!state.app.content_cache_enabled) return;
    const buf = alloc.alloc(u8, COMICS_BLOB_CAP) catch return;
    defer alloc.free(buf);
    var w = ccp.Writer.init(buf);
    {
        search_rows_mutex.lock();
        defer search_rows_mutex.unlock();
        if (sr_count == 0) return;
        const n: u16 = @intCast(@min(sr_count, MAX_SEARCH_RESULTS));
        w.u16v(n);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            w.blob(sr_titles[i][0..@min(sr_title_lens[i], sr_titles[i].len)]);
            w.blob(sr_urls[i][0..@min(sr_url_lens[i], sr_urls[i].len)]);
        }
    }
    const blob = w.done() orelse return;
    content_cache.put(COMICS_CACHE_KEY, blob, COMICS_CACHE_TTL_S);
}

/// Worker-only cache seed, outside the row lock. Current-wave providers replace
/// these retained text cards on their first useful publication.
fn seedDefaultFromCache(gen: u32) void {
    if (!state.app.content_cache_enabled) return;

    const buf = alloc.alloc(u8, COMICS_BLOB_CAP) catch return;
    defer alloc.free(buf);
    const hit = content_cache.get(COMICS_CACHE_KEY, buf) orelse return;
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen or sr_count != 0) return;
    var r = ccp.Reader.init(hit.bytes);
    const n = r.u16v() orelse return;
    var i: usize = 0;
    while (i < n and i < MAX_SEARCH_RESULTS) : (i += 1) {
        const title = r.blob() orelse break;
        const url = r.blob() orelse break;
        const tl = @min(title.len, sr_titles[i].len);
        @memcpy(sr_titles[i][0..tl], title[0..tl]);
        sr_title_lens[i] = tl;
        const ul = @min(url.len, sr_urls[i].len);
        @memcpy(sr_urls[i][0..ul], url[0..ul]);
        sr_url_lens[i] = ul;
        sr_cover_url_lens[i] = 0; // covers ride the fresh revalidation, not the seed
    }
    if (i == 0) return;
    sr_count = i;
    state.wakeUi();
}

// ── Live / incremental (debounced) search ──
// generation guards against stale workers overwriting fresher results.
var search_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
var last_edit_ms: i64 = 0;
var last_fired_query: [256]u8 = undefined;
var last_fired_len: usize = 0;

// ── Infinite scroll / pagination ──
// `sr_page` is the highest readallcomics page already merged into sr_*. When the
// grid scrolls near the bottom we fetch sr_page+1 and APPEND (deduped by URL).
// `loading_more` guards against double-spawning the appender; `more_available`
// goes false once a fetched page yields no new rows (we hit the end / cap).
var sr_page: u32 = 1;
var loading_more: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var more_available: bool = true;

// ── Read-only view of the search listing, for remote.zig's /api/comics ──
// The sr_* arrays stay private: the render path also owns cover pixels and GPU
// textures per slot, which nothing outside this file may touch. These three
// expose only what a JSON client needs.

/// One search hit, copied out by value. `url` is what /api/comics/load takes.
pub const SearchRow = struct {
    url: []const u8,
    title: []const u8,
    cover_url: []const u8,
};

pub fn searching() bool {
    return search_pending.load(.acquire) or sr_searching_v.load(.acquire) or loading_more.load(.acquire);
}

pub fn searchCount() usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    return @min(sr_count, MAX_SEARCH_RESULTS);
}

/// Row `i`, or null when out of range. The slices point into the sr_* statics,
/// which a *later* search rewrites in place — so JSON-encode the result before
/// yielding, and never hold it across a call that could re-enter comics.zig.
/// (Same contract the render path already lives with; a copy per row would cost
/// 120 × 928 bytes for no benefit.)
pub fn searchRow(i: usize) ?SearchRow {
    if (i >= searchCount()) return null;
    return .{
        .url = sr_urls[i][0..@min(sr_url_lens[i], sr_urls[i].len)],
        .title = sr_titles[i][0..@min(sr_title_lens[i], sr_titles[i].len)],
        .cover_url = sr_cover_urls[i][0..@min(sr_cover_url_lens[i], sr_cover_urls[i].len)],
    };
}

/// Copied identities remain valid when a worker publishes into the same index.
pub const OwnedSearchRow = struct {
    url: [256]u8 = undefined,
    url_len: usize = 0,
    title: [160]u8 = undefined,
    title_len: usize = 0,
    cover: [512]u8 = undefined,
    cover_len: usize = 0,
};
fn copySearchRowLocked(i: usize) OwnedSearchRow {
    var row = OwnedSearchRow{};
    row.url_len = @min(sr_url_lens[i], row.url.len);
    row.title_len = @min(sr_title_lens[i], row.title.len);
    row.cover_len = @min(sr_cover_url_lens[i], row.cover.len);
    @memcpy(row.url[0..row.url_len], sr_urls[i][0..row.url_len]);
    @memcpy(row.title[0..row.title_len], sr_titles[i][0..row.title_len]);
    @memcpy(row.cover[0..row.cover_len], sr_cover_urls[i][0..row.cover_len]);
    return row;
}
pub fn ownedSearchRow(i: usize) ?OwnedSearchRow {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (i >= @min(sr_count, MAX_SEARCH_RESULTS)) return null;
    return copySearchRowLocked(i);
}
pub fn copySearchSnapshot(out: []OwnedSearchRow) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    const count = @min(@min(sr_count, MAX_SEARCH_RESULTS), out.len);
    for (out[0..count], 0..) |*row, i| row.* = copySearchRowLocked(i);
    return count;
}

// ── Source selector ──
// Two native sources today; plugin sources are surfaced dynamically as badges.
//
//   • readallcomics — HTML scrape. Its endpoint is NOT in the binary: it comes
//     from source_config ("readallcomics"/"base"), written by the plugin manager
//     when the user installs the source. Not installed → buildSearchUrl returns
//     null → the source is INERT and contributes no rows.
//   • mangadex     — keyless, documented public JSON API (api.mangadex.org), so
//     it needs no source_config entry and works out of the box. This is what
//     makes the tab non-empty on a fresh install.
//
// `all` queries every source that is actually live and concatenates the rows.
//   • heancms      — the HeanCms/Iken JSON-API family (modern Next.js manhwa
//     sites). Its site base + optional cover CDN come from source_config
//     ("heancms"/"base", "heancms"/"cdn"), written by the plugin manager. Not
//     installed → buildQueryUrl gets no api host → the source is INERT.
//   • madara       — the generic WordPress "Madara" theme engine (~332 sites).
//     Base-URL-driven like readallcomics: its endpoint comes from source_config
//     ("madara"/"base"), so it is INERT until the user installs a Madara source.
//     Cards carry a `madara:<mangaUrl>` pseudo-URL routed by fetchComicThread.
//   • suwayomi     — a user-run Suwayomi-Server (Tachidesk) that runs actual
//     Mihon/Aniyomi extension APKs. Its base URL + the id of the installed
//     source to search come from source_config ("suwayomi"/"base",
//     "suwayomi"/"source"), so it is INERT until the user configures it. Cards
//     carry a `suwayomi:<mangaId>` pseudo-URL routed by fetchComicThread.
const Source = enum(u8) { all, readallcomics, mangadex, heancms, mangathemesia, madara, suwayomi, weebcentral, comicbookplus, comicfury, xkcd, smbc, poorlydrawnlines, latestcomics, ysk, xoxo, imagecomics, globalcomix };
var active_source = std.atomic.Value(Source).init(.all);

fn sourceAvailable(source: Source) bool {
    const source_config = @import("../core/source_config.zig");
    return switch (source) {
        .all, .mangadex => true,
        .suwayomi => suwayomiBase() != null and suwayomiSourceId() != null,
        else => source_config.has(@tagName(source)),
    };
}

fn sourceFilter(source: Source, label: []const u8, glyph: []const u8) browse_filters.Item {
    return .{
        .id = @backingInt(source),
        .label = label,
        .icon = glyph,
        .presentation = .icon_label,
        .visible = sourceAvailable(source),
    };
}

/// The Suwayomi server base URL + the installed-source id to search, or null
/// when either is unconfigured (→ the engine stays inert). Both read fresh from
/// source_config, whose static table can be reloaded, so callers must copy the
/// bytes before the next reload().
fn suwayomiBase() ?[]const u8 {
    return @import("../core/source_config.zig").get("suwayomi", "base");
}
fn suwayomiSourceId() ?[]const u8 {
    return @import("../core/source_config.zig").get("suwayomi", "source");
}

/// Point the Comics grid at a specific installed Suwayomi source (a numeric
/// source id from an extension the user just installed via the Mihon panel):
/// persist it as suwayomi/source, select the Suwayomi source filter, close the
/// extension panel, and load that source's default listing. This is the bridge
/// from "installed an extension" to "browse its manga". Called by mihon.zig.
pub fn browseSuwayomiSource(source_id: []const u8) void {
    if (source_id.len == 0) return;
    const sc = @import("../core/source_config.zig");
    // Merge into the existing suwayomi config (keep base), set/replace source.
    var body: [256]u8 = undefined;
    const base = suwayomiBase() orelse "";
    if (std.fmt.bufPrint(&body, "{{\"base\":\"{s}\",\"source\":\"{s}\"}}", .{ base, source_id })) |b| {
        _ = sc.install("suwayomi", b);
    } else |_| return;
    mihon.close();
    // Kick a default listing for the newly selected source.
    queueComicSearch(DEFAULT_FEED_QUERY, .suwayomi);
}

/// Does this source participate in the current selection?
fn sourceActive(src: Source) bool {
    return active_source.load(.acquire) == .all or active_source.load(.acquire) == src;
}

/// The configured Madara base URL, or null when no Madara source is installed
/// (→ the engine stays inert, exactly like readallcomics). Optional
/// `mangaSubString` defaults to "manga".
fn madaraBase() ?[]const u8 {
    return @import("../core/source_config.zig").get("madara", "base");
}
fn madaraSub() []const u8 {
    return @import("../core/source_config.zig").get("madara", "mangaSubString") orelse "manga";
}

// ── Discovery grid sizing (user-cyclable card width) ──
var card_w: f32 = 150;

/// Card footer below the cover (title caption). Referenced by BOTH the uniform
/// card (media_card.begin pins min==max height) AND the grid's virtualization
/// row pitch (media_card.rowPitch) — single-sourced so the spacer math and the
/// card can never drift.
const CARD_FOOTER: media_card.Footer = .{ .title_lines = 1 };

/// Release one cover slot's GPU texture + heap pixels. RENDER-THREAD ONLY — it
/// is the sole owner of textures/pixels, so this never races a worker free.
fn freeCoverSlot(i: usize) void {
    if (sr_cover_tex[i]) |tex| {
        // textureDestroyLater needs a live dvui window. During appDeinit the
        // frame loop has already ended (current_window == null), so calling it
        // panics; the GPU textures are reclaimed on backend teardown anyway, so
        // skip the deferred destroy at shutdown and just drop our handle.
        if (dvui.current_window != null) dvui.textureDestroyLater(tex);
        sr_cover_tex[i] = null;
    }
    if (sr_cover_pixels[i]) |px| {
        alloc.free(px);
        sr_cover_pixels[i] = null;
    }
    sr_cover_w[i] = 0;
    sr_cover_h[i] = 0;
    sr_cover_failed[i] = false; // reclaimed slot → clear the failure latch so it can retry
}

/// RENDER-THREAD reclaim: once a new search has stamped slots with a fresh
/// generation, drop the textures/pixels left over from the previous search.
/// Runs at the top of the grid render each frame; cheap when nothing changed.
fn reclaimStaleCovers() void {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    for (0..MAX_SEARCH_RESULTS) |i| {
        const hash = if (i < sr_count) coverUrlHash(sr_cover_urls[i][0..sr_cover_url_lens[i]]) else 0;
        if (hash != cover_render_hash[i]) {
            if (sr_cover_tex[i]) |tex| {
                dvui.textureDestroyLater(tex);
                sr_cover_tex[i] = null;
            }
            sr_cover_failed[i] = false;
        }
        if (hash != cover_pixel_hash[i]) {
            if (sr_cover_pixels[i]) |pixels| alloc.free(pixels);
            sr_cover_pixels[i] = null;
            cover_pixel_hash[i] = 0;
        }
        cover_render_hash[i] = hash;
    }
    covers_render_gen = search_gen.load(.acquire);
}
fn coverUrlHash(url: []const u8) u64 {
    return if (url.len == 0) 0 else std.hash.Wyhash.hash(0, url);
}
const CoverJob = struct { index: usize, generation: u32, url: [512]u8 = undefined, url_len: usize };
fn coverJobCurrent(job: CoverJob) bool {
    if (job.index >= sr_count) return false;
    return @import("browse_fanout.zig").coverIdentityMatches(search_gen.load(.acquire), job.generation, sr_cover_urls[job.index][0..sr_cover_url_lens[job.index]], job.url[0..job.url_len]);
}

/// Schedule initial browsing from either desktop or the companion API.
pub fn loadPopularOnce() void {
    if (!state.app.config_loaded.load(.acquire) or sr_count > 0 or searching()) return;
    if (default_requested.swap(true, .acq_rel)) return;
    searchComics(DEFAULT_FEED_QUERY);
}

pub fn hasMoreResults() bool {
    return more_available and searchCount() < MAX_SEARCH_RESULTS;
}
pub fn loadingMoreResults() bool {
    return loading_more.load(.acquire);
}

var search_command_mutex: @import("../core/sync.zig").Mutex = .{};
var pending_query: [256]u8 = undefined;
var pending_query_len: usize = 0;
var search_pending = std.atomic.Value(bool).init(false);

/// Coalesce rapid searches; only the owner loop starts a result writer.
pub fn searchComics(query: []const u8) void {
    queueComicSearch(query, null);
}
pub fn selectedSourceName() []const u8 {
    return @tagName(active_source.load(.acquire));
}
/// Remote public providers share the same generation-owned Browse command queue.
pub fn searchComicsFrom(query: []const u8, source: []const u8) bool {
    if (query.len >= pending_query.len) return false;
    const src = std.meta.stringToEnum(Source, source) orelse return false;
    if (!sourceAvailable(src)) return false;
    queueComicSearch(query, src);
    return true;
}
fn queueComicSearch(query: []const u8, source: ?Source) void {
    if (query.len >= pending_query.len) return;
    default_requested.store(true, .release);
    search_command_mutex.lock();
    defer search_command_mutex.unlock();
    @memcpy(pending_query[0..query.len], query);
    pending_query_len = query.len;
    search_rows_mutex.lock();
    _ = search_gen.fetchAdd(1, .acq_rel);
    search_rows_mutex.unlock();
    if (source) |src| active_source.store(src, .release);
    search_pending.store(true, .release);
    state.wakeUi();
}

fn drainPendingSearch() void {
    if (!search_pending.load(.acquire) or sr_searching_v.load(.acquire) or loading_more.load(.acquire)) return;
    search_command_mutex.lock();
    defer search_command_mutex.unlock();
    if (!search_pending.swap(false, .acq_rel)) return;
    sr_searching_v.store(true, .release);
    loaded_default = true;
    sr_page = 1;
    more_available = true;
    // The old worker has finished before its query buffer is reused.
    @memcpy(sr_query_buf[0..pending_query_len], pending_query[0..pending_query_len]);
    sr_query_len = pending_query_len;
    @memcpy(last_fired_query[0..pending_query_len], pending_query[0..pending_query_len]);
    last_fired_len = pending_query_len;
    last_fetch_s = @import("browse_cache.zig").now();
    workers.spawn(searchWorker, .{search_gen.load(.acquire)}) catch {
        sr_searching_v.store(false, .release);
    };
}

/// Build the readallcomics search URL for `query` at WordPress page `paged`
/// (1-based). `paged=1` omits the param (the bare URL is page 1). This is the
/// single source-specific URL seam — adding a source means adding one builder.
fn buildSearchUrl(out: []u8, base: []const u8, query: []const u8, paged: u32) ?[:0]const u8 {
    var encoded_query: [512]u8 = undefined;
    const enc_len = percentEncode(query, &encoded_query);
    const eq = encoded_query[0..enc_len];
    if (paged <= 1) {
        return @import("opal-fmt").bufPrintZ(out, "{s}/?story={s}&s=&type=comic", .{ base, eq }) catch null;
    }
    return @import("opal-fmt").bufPrintZ(out, "{s}/?story={s}&s=&type=comic&paged={d}", .{ base, eq, paged }) catch null;
}

/// curl a search-results page into `dst`; returns bytes read (0 on failure).
/// Shared by the initial search and the infinite-scroll appender.
fn fetchSearchHtml(url: [:0]const u8, dst: []u8) usize {
    return fetchMaybeUnblocked(url, dst);
}

/// Fetch + merge ONE readallcomics page, writing rows from slot `start`.
/// Returns the number of new rows (0 if the source is not installed / errored).
/// Worker-thread only.
const WesternChapterRow = struct {
    route_buf: [512]u8 = @splat(0),
    route_len: usize = 0,
    title_buf: [160]u8 = @splat(0),
    title_len: usize = 0,
    selected: bool = false,
    fn route(self: *const @This()) []const u8 {
        return self.route_buf[0..self.route_len];
    }
    fn title(self: *const @This()) []const u8 {
        return self.title_buf[0..self.title_len];
    }
};
var western_chapters: [512]WesternChapterRow = @splat(.{});
var western_chapter_count: usize = 0;
var western_chapter_mutex: @import("../core/sync.zig").Mutex = .{};
fn readerChapterRow(index: usize, is_western: bool) ?WesternChapterRow {
    if (is_western) {
        western_chapter_mutex.lock();
        defer western_chapter_mutex.unlock();
        return if (index < western_chapter_count) western_chapters[index] else null;
    }
    const md = mangaDexChapterRow(index) orelse return null;
    var row: WesternChapterRow = .{ .route_len = md.route_len, .title_len = md.title_len, .selected = md.selected };
    @memcpy(row.route_buf[0..md.route_len], md.route());
    @memcpy(row.title_buf[0..md.title_len], md.title());
    return row;
}
fn loadWesternComic(value: []const u8, gen: u32) bool {
    read_hint_mutex.lock();
    const issue = if (read_hint.generation == gen) read_hint.issue else null;
    read_hint_mutex.unlock();
    const book = western.loadIssue(value, .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } }, issue) catch |err| {
        if (state.app.comic.dl_gen.load(.acquire) == gen) {
            logs.pushLog("error", "comics", @errorName(err), true);
            state.showToastTyped(if (err == error.MissingIssue) "This source does not have the requested issue. Choose another source." else if (err == error.ConfirmationRequired) "This publisher requires age confirmation on its website" else if (err == error.TooLarge) "This issue exceeds the reader limit; choose another issue" else "Could not load this issue. Try another source or retry.", .warning);
        }
        return false;
    };
    defer book.deinit();
    if (state.app.comic.dl_gen.load(.acquire) != gen) return false;
    const identity = western.pure.splitRoute(value) orelse return false;
    var base_buf: [512]u8 = undefined;
    const base = @import("../core/source_config.zig").copyValue(@tagName(identity.provider), "base", &base_buf) orelse return false;
    for (book.pages[0..book.page_count], 0..) |*page, index| {
        @memcpy(state.app.comic.page_urls[index][0..page.len], page.get());
        state.app.comic.page_url_lens[index] = page.len;
    }
    state.app.comic.page_count = book.page_count;
    @memcpy(state.app.comic.referer[0..book.referer.len], book.referer.get());
    state.app.comic.referer_len = book.referer.len;
    // Use the exact selected issue for resume and Continue, even when the
    // reader was opened from a series card.
    var selected_route: [512]u8 = undefined;
    if (western.pure.route(&selected_route, identity.provider, base, identity.work, book.chapters[book.selected].url.get())) |route| {
        @memcpy(state.app.comic.url_buf[0..route.len], route);
        state.app.comic.url_len = route.len;
        armResumeForCurrent();
    }
    const title = book.chapters[book.selected].title.get();
    @memcpy(state.app.comic.title[0..title.len], title);
    state.app.comic.title_len = title.len;
    if (book.selected > 0) if (western.pure.route(&state.app.comic.prev_url, identity.provider, base, identity.work, book.chapters[book.selected - 1].url.get())) |route| {
        state.app.comic.prev_url_len = route.len;
    };
    if (book.selected + 1 < book.count) if (western.pure.route(&state.app.comic.next_url, identity.provider, base, identity.work, book.chapters[book.selected + 1].url.get())) |route| {
        state.app.comic.next_url_len = route.len;
    };
    western_chapter_mutex.lock();
    defer western_chapter_mutex.unlock();
    western_chapter_count = 0;
    for (book.chapters[0..book.count], 0..) |*chapter, index| {
        var row: WesternChapterRow = .{ .selected = index == book.selected };
        const route = western.pure.route(&row.route_buf, identity.provider, base, identity.work, chapter.url.get()) orelse continue;
        row.route_len = route.len;
        @memcpy(row.title_buf[0..chapter.title.len], chapter.title.get());
        row.title_len = chapter.title.len;
        western_chapters[western_chapter_count] = row;
        western_chapter_count += 1;
    }
    return true;
}
fn fetchWesternComicPage(provider: western.Provider, query: []const u8, page: u32, gen: u32) usize {
    const rows = alloc.alloc(western.pure.Item, RESULTS_PER_PAGE) catch return 0;
    defer alloc.free(rows);
    const count = western.search(provider, query, page, .{ .epoch32 = .{ .value = &search_gen, .expected = gen } }, rows);
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, 0);
    var end = start;
    for (rows[0..count]) |*row| {
        if (end >= MAX_SEARCH_RESULTS) break;
        if (row.route.len >= sr_urls[end].len) continue;
        var duplicate = false;
        for (0..end) |i| if (std.mem.eql(u8, sr_urls[i][0..sr_url_lens[i]], row.route.get())) {
            duplicate = true;
        };
        if (duplicate) continue;
        @memcpy(sr_urls[end][0..row.route.len], row.route.get());
        sr_url_lens[end] = row.route.len;
        const title_len = @min(row.title.len, sr_titles[end].len);
        @memcpy(sr_titles[end][0..title_len], row.title.get()[0..title_len]);
        sr_title_lens[end] = title_len;
        @memcpy(sr_cover_urls[end][0..row.cover.len], row.cover.get());
        sr_cover_url_lens[end] = row.cover.len;
        sr_cover_gen[end] = gen;
        sr_cover_failed[end] = false;
        end += 1;
    }
    commitComicRows(gen, start, end);
    return end - start;
}

fn fetchExpandedComicPage(query: []const u8, page: u32, gen: u32, start_hint: usize, id: []const u8) usize {
    const cfg = @import("../core/source_config.zig");
    var base_buf: [512]u8 = undefined;
    const raw_base = cfg.copyValue(id, "base", &base_buf) orelse return 0;
    const base = base_buf[0..raw_base.len];
    var url_buf: [1600]u8 = undefined;
    const url = (if (std.mem.eql(u8, id, "comicfury")) comicfury.searchUrl(&url_buf, base, query, page) else expanded.comicSearchUrl(&url_buf, base, id, query, page)) orelse return 0;
    const body = alloc.alloc(u8, 2 * 1024 * 1024) catch return 0;
    defer alloc.free(body);
    const n = if (std.mem.eql(u8, id, "comicfury")) blk: {
        var headers: [2048]u8 = undefined;
        const result = @import("source_request.zig").request(id, url, body, &headers, .{
            .base = base,
            .ttl_ms = 30_000,
            .validate = validComicFuryListing,
            .transport = .{ .timeout_secs = 12, .cancel_epoch = .{ .epoch32 = .{ .value = &search_gen, .expected = gen } } },
        });
        break :blk if (result.ok()) result.body.len else 0;
    } else fetchExpandedReadingHtml(id, url, body);
    if (n == 0 or search_gen.load(.acquire) != gen) return 0;
    if (std.mem.eql(u8, id, "comicfury")) {
        const rows = alloc.alloc(comicfury.Item, MAX_SEARCH_RESULTS) catch return 0;
        defer alloc.free(rows);
        const result = comicfury.parseInto(body[0..n], base, rows);
        if (!result.valid) return 0;
        search_rows_mutex.lock();
        defer search_rows_mutex.unlock();
        if (search_gen.load(.acquire) != gen) return 0;
        const start = comicAppendStart(gen, start_hint);
        if (search_gen.load(.acquire) != gen) return 0;
        var count = start;
        for (rows[0..result.count]) |row| {
            if (count >= @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE)) break;
            if (row.route_len > sr_urls[count].len) continue;
            var duplicate = false;
            for (0..count) |i| if (std.mem.eql(u8, sr_urls[i][0..sr_url_lens[i]], row.route[0..row.route_len])) {
                duplicate = true;
            };
            if (duplicate) continue;
            @memcpy(sr_urls[count][0..row.route_len], row.route[0..row.route_len]);
            sr_url_lens[count] = row.route_len;
            const title_len = @min(row.title_len, sr_titles[count].len);
            @memcpy(sr_titles[count][0..title_len], row.title[0..title_len]);
            sr_title_lens[count] = title_len;
            @memcpy(sr_cover_urls[count][0..row.cover_len], row.cover[0..row.cover_len]);
            sr_cover_url_lens[count] = row.cover_len;
            sr_cover_gen[count] = gen;
            sr_cover_failed[count] = false;
            count += 1;
        }
        commitComicRows(gen, start, count);
        return count - start;
    }
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, start_hint);
    if (search_gen.load(.acquire) != gen) return 0;
    const cbp = std.mem.eql(u8, id, "comicbookplus");
    var it = expanded.html.AnchorIter{ .html = body[0..n], .path = if (cbp) "?dlid=" else if (std.mem.eql(u8, id, "comicfury")) "/comicprofile.php?url=" else "/series/" };
    var count = start;
    while (it.next()) |item| {
        if (count >= @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE) or search_gen.load(.acquire) != gen) break;
        if (std.mem.startsWith(u8, item.title, "tiny ")) continue;
        var abs_buf: [1024]u8 = undefined;
        const abs = expanded.html.sourceUrl(&abs_buf, base, item.url) orelse continue;
        var route_buf: [1200]u8 = undefined;
        const route = std.fmt.bufPrint(&route_buf, "{s}:{s}", .{ id, abs }) catch continue;
        if (route.len > sr_urls[count].len) continue;
        var duplicate = false;
        for (0..count) |i| {
            if (std.mem.eql(u8, sr_urls[i][0..sr_url_lens[i]], route)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        var title_buf: [512]u8 = undefined;
        const tn = @import("novels_pure.zig").htmlToText(item.title, &title_buf);
        var title = std.mem.trim(u8, title_buf[0..tn], " \r\n\t");
        if (std.mem.endsWith(u8, title, " cover")) title = title[0 .. title.len - 6];
        if (title.len == 0) continue;
        if (cbp and query.len > 0 and !containsIgnoreCase(title, query)) continue;
        @memcpy(sr_urls[count][0..route.len], route);
        sr_url_lens[count] = route.len;
        const tlen = @min(title.len, sr_titles[count].len);
        @memcpy(sr_titles[count][0..tlen], title[0..tlen]);
        sr_title_lens[count] = tlen;
        sr_cover_url_lens[count] = 0;
        if (item.cover.len > 0) {
            var cov_buf: [640]u8 = undefined;
            const cov = madara.resolveUrl(base, item.cover, &cov_buf);
            if (cov.len <= sr_cover_urls[count].len) {
                @memcpy(sr_cover_urls[count][0..cov.len], cov);
                sr_cover_url_lens[count] = cov.len;
            }
        }
        sr_cover_gen[count] = gen;
        sr_cover_failed[count] = false;
        count += 1;
    }
    if (search_gen.load(.acquire) != gen) return 0;
    commitComicRows(gen, start, count);
    return count - start;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn fetchExpandedReadingHtml(id: []const u8, url: []const u8, out: []u8) usize {
    if (!std.mem.eql(u8, id, "comicbookplus")) return fetchMaybeUnblocked(url, out);
    // This publisher rejects the generic browser UA but serves the named app
    // client. Keep its status handling on the common fetch seam.
    var headers: [2048]u8 = undefined;
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const result = @import("reliable_fetch.zig").request(url, out, &headers, .{
        .user_agent = @import("../core/app_meta.zig").user_agent_with_url,
        .timeout_secs = 15,
        .cancel_epoch = browseEpoch(),
    });
    return if (result.ok()) result.body.len else 0;
}

fn loadExpandedComic(id: []const u8, raw_detail: []const u8, gen: u32) bool {
    const raw_base = @import("../core/source_config.zig").get(id, "base") orelse return false;
    var base_buf: [512]u8 = undefined;
    if (raw_base.len > base_buf.len) return false;
    @memcpy(base_buf[0..raw_base.len], raw_base);
    const base = base_buf[0..raw_base.len];
    var detail_buf: [1024]u8 = undefined;
    const detail = expanded.html.sourceUrl(&detail_buf, base, raw_detail) orelse return false;
    const body = alloc.alloc(u8, 4 * 1024 * 1024) catch return false;
    defer alloc.free(body);
    var count: usize = 0;
    if (std.mem.eql(u8, id, "comicbookplus")) {
        const n = fetchExpandedReadingHtml(id, detail, body);
        const viewer = expanded.comicBookViewer(body[0..n]) orelse return false;
        const image_origin = viewer.image_origin orelse std.mem.trimEnd(u8, base, "/");
        const official_host = std.ascii.eqlIgnoreCase(image_origin, "https://box01.comicbookplus.com") or
            std.ascii.eqlIgnoreCase(image_origin, "https://comicbookplus.com");
        // The public viewer obtains a per-issue token for pages after the cover.
        // Unsigned requests can return a publisher placeholder with HTTP 200.
        const token = if (official_host and viewer.pages > 1) blk: {
            var endpoint_buf: [128]u8 = undefined;
            const endpoint = expanded.comicBookTokenUrl(&endpoint_buf, viewer.directory) orelse return false;
            @import("../core/rate_limit.zig").acquireUrl(endpoint, 2.0);
            var response: [1024]u8 = undefined;
            const json = @import("reliable_fetch.zig").fetch(endpoint, &response, .{
                .referer = detail,
                .user_agent = @import("../core/app_meta.zig").user_agent_with_url,
                .timeout_secs = 15,
                .cancel_epoch = .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } },
                .https_only = true,
            }) orelse return false;
            break :blk expanded.comicBookToken(alloc, json) orelse return false;
        } else null;
        if (state.app.comic.dl_gen.load(.acquire) != gen) return false;
        for (0..@min(viewer.pages, state.app.comic.page_urls.len)) |i| {
            const image = expanded.comicBookPageUrl(&state.app.comic.page_urls[i], image_origin, viewer, i, token) orelse return false;
            state.app.comic.page_url_lens[i] = image.len;
            count += 1;
        }
        if (detail.len <= state.app.comic.referer.len) {
            @memcpy(state.app.comic.referer[0..detail.len], detail);
            state.app.comic.referer_len = detail.len;
        }
        if (viewer.pages > count) {
            logs.pushLog("warn", "comics", "Comic exceeds the reader's 128-page limit", false);
            state.showToastTyped("This issue exceeds the 128-page reader limit", .warning);
        }
    } else {
        var url_buf: [1200]u8 = undefined;
        const chapters_url = expanded.weebChapterList(&url_buf, base, detail) orelse return false;
        const n = fetchMaybeUnblocked(chapters_url, body);
        var it = expanded.html.AnchorIter{ .html = body[0..n], .path = "/chapters/" };
        // Site order is newest first; start reading at its oldest chapter.
        var chapter_buf: [1024]u8 = undefined;
        var chapter_len: usize = 0;
        while (it.next()) |chapter| {
            if (chapter.url.len > chapter_buf.len) continue;
            @memcpy(chapter_buf[0..chapter.url.len], chapter.url);
            chapter_len = chapter.url.len;
        }
        if (chapter_len == 0 or workers.isQuitting()) return false;
        const images_url = expanded.weebImages(&url_buf, base, chapter_buf[0..chapter_len]) orelse return false;
        const pn = fetchMaybeUnblocked(images_url, body);
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, body[0..pn], pos, "<img")) |im| {
            if (count >= state.app.comic.page_urls.len) break;
            const gt = std.mem.indexOfScalarPos(u8, body[0..pn], im, '>') orelse break;
            pos = gt + 1;
            const src = expanded.html.attr(body[im..pos], "src") orelse continue;
            if (!std.mem.startsWith(u8, src, "https://") or src.len >= state.app.comic.page_urls[count].len) continue;
            @memcpy(state.app.comic.page_urls[count][0..src.len], src);
            state.app.comic.page_url_lens[count] = src.len;
            count += 1;
        }
    }
    state.app.comic.page_count = count;
    return count > 0;
}

fn fetchReadAllComicsPage(query: []const u8, paged: u32, gen: u32, start: usize) usize {
    var base_buf: [512]u8 = undefined;
    const configured = @import("../core/source_config.zig").copyValue("readallcomics", "base", &base_buf) orelse return 0;
    const base = std.mem.trimEnd(u8, configured, "/");
    var url_buf: [640]u8 = undefined;
    const url = buildSearchUrl(&url_buf, base, query, paged) orelse return 0;

    const html_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(html_buf);
    const n = fetchSearchHtml(url, html_buf);
    if (n == 0) return 0;

    // A newer search superseded us while curl was running — drop these results.
    if (search_gen.load(.acquire) != gen) return 0;
    return parseSearchResults(html_buf[0..n], base, gen, start);
}

/// Fetch + merge ONE MangaDex page (`offset` rows in), writing from slot `start`.
/// Returns the number of new rows. Worker-thread only; the JSON buffer is heap
/// allocated (a spawned thread's stack is ~512KB — see CLAUDE.md).
fn fetchMangadexPage(query: []const u8, offset: u32, gen: u32, start: usize) usize {
    var url_buf: [768]u8 = undefined;
    const url = pure.buildSearchUrl(&url_buf, query, RESULTS_PER_PAGE, offset) orelse return 0;

    const json_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(json_buf);
    const n = fetchUrl(url, json_buf);
    if (n == 0) return 0;

    if (search_gen.load(.acquire) != gen) return 0;
    return parseMangadexResults(json_buf[0..n], gen, start);
}

/// Fetch + merge ONE HeanCms `/query` page (1-based `page`), writing from slot
/// `start`. Returns the number of new rows (0 when "heancms" is not installed /
/// errored). Worker-thread only; the JSON buffer is heap-allocated (a spawned
/// thread's stack is ~512KB — see CLAUDE.md).
fn fetchHeancmsPage(query: []const u8, page: u32, gen: u32, start: usize) usize {
    var api_buf: [256]u8 = undefined;
    const api = heancmsApiHost(&api_buf) orelse return 0; // inert (not installed)

    const json_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(json_buf);
    var url_buf: [1024]u8 = undefined;

    // Iken first — the catalog's sites moved to it and 404 the HeanCms /query.
    // An Iken-shaped body (even with zero hits) is final; anything else falls
    // through to the legacy endpoint.
    if (heancms.buildIkenQueryUrl(&url_buf, api, query, page)) |iken_url| {
        const in = fetchUrl(iken_url, json_buf);
        if (search_gen.load(.acquire) != gen) return 0;
        if (in > 0 and heancms.isIkenQuery(json_buf[0..in])) return parseHeancmsResults(json_buf[0..in], gen, start);
    }

    const url = heancms.buildQueryUrl(&url_buf, api, query, page, heancms.ORDER_POPULAR) orelse return 0;
    const n = fetchUrl(url, json_buf);
    if (n == 0) return 0;

    if (search_gen.load(.acquire) != gen) return 0;
    return parseHeancmsResults(json_buf[0..n], gen, start);
}

/// Parse a HeanCms `/query` or Iken `/api/query` response into sr_* from slot `start`. Returns the
/// number of NEW rows appended. Mirrors parseMangadexResults exactly: worker-
/// thread only, it NEVER frees textures/pixels — it stamps each slot with `gen`
/// and writes the cover URL, leaving reclaimStaleCovers() the sole texture owner.
///
/// Cards store a `heancms:<series_slug>` pseudo-URL; fetchComicThread routes on
/// that prefix into the JSON reader chain (loadHeancmsPages) not the scraper.
fn parseHeancmsResults(json: []const u8, gen: u32, start_hint: usize) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, start_hint);
    // Iken `posts[]` or HeanCms `data[]` — same card pipeline either way.
    const iken_posts = heancms.ikenPostsNode(json);
    const data = iken_posts orelse (heancms.findJsonNode(json, "\"data\"") orelse return 0);
    if (data.len == 0 or data[0] != '[') return 0;

    // Cover CDN resolved once for the whole page (absolute thumbnails ignore it).
    var cdn_buf: [512]u8 = undefined;
    const cdn = heancmsCdn(&cdn_buf);

    var count: usize = start;
    var it = heancms.ObjIter{ .buf = data };
    while (it.next()) |obj| {
        if (count >= @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE)) break;
        const entry = (if (iken_posts != null) heancms.parseIkenPost(obj) else heancms.parseSeriesEntry(obj)) orelse continue;

        var url_buf: [160]u8 = undefined;
        const route = heancms.buildRouteUrl(&url_buf, entry.slug) orelse continue;
        if (route.len > sr_urls[count].len) continue;

        // Titles arrive JSON-escaped (\uXXXX for non-ASCII) — decode, then clamp
        // to a UTF-8 boundary so a truncated multi-byte char can't reach dvui.
        var t_raw: [512]u8 = undefined;
        const t_len = heancms.jsonUnescape(entry.title, &t_raw);
        var t_safe: [256]u8 = undefined;
        const title = @import("../core/text.zig").safeUtf8Buf(t_raw[0..@min(t_len, 255)], &t_safe);
        if (title.len == 0) continue;

        // De-dupe against every row already collected (`all` concatenates sources,
        // and a paginated page can resurface a title).
        {
            var dup = false;
            var d: usize = 0;
            while (d < count) : (d += 1) {
                if (std.mem.eql(u8, sr_urls[d][0..sr_url_lens[d]], route)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
        }

        @memcpy(sr_urls[count][0..route.len], route);
        sr_url_lens[count] = route.len;
        const tlen = @min(title.len, sr_titles[count].len);
        @memcpy(sr_titles[count][0..tlen], title[0..tlen]);
        sr_title_lens[count] = tlen;

        // Cover (thumbnail may be absolute or a CDN-relative path; may be absent).
        sr_cover_url_lens[count] = 0;
        if (entry.thumbnail.len > 0) {
            var raw_thumb: [640]u8 = undefined;
            const rn = heancms.jsonUnescape(entry.thumbnail, &raw_thumb);
            var cov_buf: [640]u8 = undefined;
            if (heancms.absolutizeCover(cdn, raw_thumb[0..rn], &cov_buf)) |cov| {
                if (cov.len < sr_cover_urls[count].len) {
                    @memcpy(sr_cover_urls[count][0..cov.len], cov);
                    sr_cover_url_lens[count] = cov.len;
                }
            }
        }
        sr_cover_gen[count] = gen;
        sr_cover_failed[count] = false; // fresh URL → let the cover retry

        count += 1;
    }

    if (search_gen.load(.acquire) != gen) return 0;
    commitComicRows(gen, start, count);
    return count - start;
}
/// Fetch + merge ONE MangaThemesia browse page, writing rows from slot `start`.
/// Returns the number of new rows (0 if the source is not installed / errored).
/// Worker-thread only; the HTML buffer is heap allocated (a spawned thread's
/// stack is ~512KB — see CLAUDE.md).
fn fetchThemesiaPage(query: []const u8, page: u32, gen: u32, start: usize) usize {
    // INERT until a plugin supplies the base — mirrors readallcomics.
    var base_buf: [256]u8 = undefined;
    const base_raw = themesiaBase() orelse return 0;
    const bn = @min(base_raw.len, base_buf.len);
    @memcpy(base_buf[0..bn], base_raw[0..bn]);
    const base = base_buf[0..bn];

    // Popular/latest/A-Z all share this endpoint; text search uses the default
    // order so the `title` filter applies.
    var url_buf: [768]u8 = undefined;
    const url = mt.buildBrowseUrl(base, themesiaDir(), query, page, "", &url_buf) orelse return 0;

    const html_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(html_buf);
    const n = fetchUrl(url, html_buf);
    if (n == 0) return 0;
    if (search_gen.load(.acquire) != gen) return 0;
    return parseThemesiaResults(html_buf[0..n], base, gen, start);
}

/// Fetch + merge ONE Madara search page, writing rows from slot `start`. Returns
/// the number of new rows (0 if no Madara source is installed / errored). The
/// HTML buffer is heap allocated (worker-thread only — see CLAUDE.md). Routes all
/// parsing through the tested `manga_madara_pure` module.
fn fetchMadaraPage(query: []const u8, page: u32, gen: u32, start: usize) usize {
    const base = madaraBase() orelse return 0; // inert (not installed)
    var url_buf: [768]u8 = undefined;
    // Search with a query; the most-viewed listing fills the default feed.
    const url = madara.buildListingUrl(&url_buf, base, madaraSub(), query, page) orelse return 0;

    const html_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(html_buf);
    // buildListingUrl returns a plain slice; fetchUrl takes one too.
    const n = fetchUrl(url, html_buf);
    if (n == 0) return 0;

    if (search_gen.load(.acquire) != gen) return 0;
    return parseMadaraResults(html_buf[0..n], gen, start);
}

/// Initial search: query every ACTIVE source and concatenate their rows.
/// readallcomics goes first (when installed) so an existing user's listing is
/// unchanged; MangaDex fills the rest — and is the whole listing on a fresh
/// install, where readallcomics is inert.
// These fields are protected by search_rows_mutex. Old cards remain visible
// until a provider contributes useful rows to the new wave.
var comic_wave_generation: u32 = 0;
var comic_published_generation: u32 = 0;
fn comicAppendStart(gen: u32, hint: usize) usize {
    return @import("browse_fanout.zig").appendPosition(comic_wave_generation, comic_published_generation, gen, sr_count, hint);
}
fn commitComicRows(gen: u32, start: usize, count: usize) void {
    if (!@import("browse_fanout.zig").usefulPublication(search_gen.load(.acquire), gen, start, count)) return;
    sr_count = count;
    comic_published_generation = gen;
    state.wakeUi();
}
const ComicWave = struct {
    generation: u32,
    query: [256]u8 = undefined,
    query_len: usize = 0,
    page: u32,
    added: std.atomic.Value(usize) = .init(0),
};
fn comicProvider(wave: *ComicWave, src: Source) void {
    browse_generation = wave.generation;
    defer browse_generation = null;
    const q = wave.query[0..wave.query_len];
    const gen = wave.generation;
    if (search_gen.load(.acquire) != gen) return;
    const n = switch (src) {
        .all => 0,
        .latestcomics => fetchWesternComicPage(.latestcomics, q, wave.page, gen),
        .ysk => fetchWesternComicPage(.ysk, q, wave.page, gen),
        .xoxo => fetchWesternComicPage(.xoxo, q, wave.page, gen),
        .imagecomics => fetchWesternComicPage(.imagecomics, q, wave.page, gen),
        .globalcomix => fetchWesternComicPage(.globalcomix, q, wave.page, gen),
        .mangadex => fetchMangadexPage(q, (wave.page - 1) * RESULTS_PER_PAGE, gen, 0),
        .readallcomics => fetchReadAllComicsPage(q, wave.page, gen, 0),
        .heancms => fetchHeancmsPage(q, wave.page, gen, 0),
        .mangathemesia => fetchThemesiaPage(q, wave.page, gen, 0),
        .madara => fetchMadaraPage(q, wave.page, gen, 0),
        .suwayomi => fetchSuwayomiPage(q, wave.page, gen, 0),
        .weebcentral => fetchExpandedComicPage(q, wave.page, gen, 0, "weebcentral"),
        .comicbookplus => fetchExpandedComicPage(q, wave.page, gen, 0, "comicbookplus"),
        .comicfury => fetchExpandedComicPage(q, wave.page, gen, 0, "comicfury"),
        .xkcd => fetchPublicWebcomicSearch(q, gen, 0, .xkcd),
        .smbc => fetchPublicWebcomicSearch(q, gen, 0, .smbc),
        .poorlydrawnlines => fetchPublicWebcomicSearch(q, gen, 0, .poorlydrawnlines),
    };
    _ = wave.added.fetchAdd(n, .acq_rel);
}
fn runComicWave(gen: u32, page: u32) usize {
    var wave: ComicWave = .{ .generation = gen, .page = page };
    wave.query_len = @min(sr_query_len, wave.query.len);
    @memcpy(wave.query[0..wave.query_len], sr_query_buf[0..wave.query_len]);
    var jobs: [17]Source = undefined;
    var count: usize = 0;
    // Give installed sources the first lanes, so slow public catalogs cannot
    // hold up a fast local/user-configured provider's first visible cards.
    inline for (.{ Source.latestcomics, Source.ysk, Source.xoxo, Source.imagecomics, Source.globalcomix, Source.weebcentral, Source.comicfury, Source.readallcomics, Source.heancms, Source.mangathemesia, Source.madara, Source.suwayomi, Source.comicbookplus, Source.xkcd, Source.smbc, Source.poorlydrawnlines, Source.mangadex }) |src| {
        const installed = switch (src) {
            .mangadex => true,
            .madara => madaraBase() != null,
            else => @import("../core/source_config.zig").has(@tagName(src)),
        };
        if (installed and sourceActive(src) and (src != .xoxo or active_source.load(.acquire) == .xoxo) and (page == 1 or (src != .xkcd and src != .smbc and src != .poorlydrawnlines and src != .ysk))) {
            jobs[count] = src;
            count += 1;
        }
    }
    @import("browse_fanout.zig").run(Source, jobs[0..count], &wave, comicProvider, .{
        .cancel_epoch = .{ .epoch32 = .{ .value = &search_gen, .expected = gen } },
    });
    return wave.added.load(.acquire);
}
fn searchWorker(gen: u32) void {
    defer sr_searching_v.store(false, .release);
    search_rows_mutex.lock();
    comic_wave_generation = gen;
    search_rows_mutex.unlock();
    if (active_source.load(.acquire) == .all and std.mem.eql(u8, sr_query_buf[0..sr_query_len], DEFAULT_FEED_QUERY)) seedDefaultFromCache(gen);
    const added = runComicWave(gen, 1);
    if (search_gen.load(.acquire) != gen) return;
    search_rows_mutex.lock();
    const full = sr_count >= MAX_SEARCH_RESULTS;
    search_rows_mutex.unlock();
    if (added == 0 or full or active_source.load(.acquire) == .xkcd or active_source.load(.acquire) == .smbc or active_source.load(.acquire) == .poorlydrawnlines or active_source.load(.acquire) == .ysk) more_available = false;
    if (added > 0 and active_source.load(.acquire) == .all and
        std.mem.eql(u8, sr_query_buf[0..sr_query_len], DEFAULT_FEED_QUERY)) putDefaultCache();
}

/// Infinite-scroll appender: fetch the next readallcomics page and merge new
/// rows onto the existing listing (dedup by URL, bounded by MAX_SEARCH_RESULTS).
/// Runs on a detached thread; guarded by `loading_more`.
pub fn loadMoreResults() void {
    // Admission shares the query command lock; pending queries cannot pair a
    // new epoch with the old query buffer.
    search_command_mutex.lock();
    defer search_command_mutex.unlock();
    if (!more_available or searching()) return;
    const count = searchCount();
    if (count == 0 or count >= MAX_SEARCH_RESULTS) return;
    if (loading_more.swap(true, .acq_rel)) return;
    workers.spawn(loadMoreWorker, .{search_gen.load(.acquire)}) catch {
        loading_more.store(false, .release);
        return;
    };
}

fn loadMoreWorker(gen: u32) void {
    defer loading_more.store(false, .release);
    if (search_gen.load(.acquire) != gen) return;
    search_rows_mutex.lock();
    if (!@import("browse_fanout.zig").beginAppendWave(search_gen.load(.acquire), gen, &comic_wave_generation, &comic_published_generation)) {
        search_rows_mutex.unlock();
        return;
    }
    const next_page = std.math.add(u32, sr_page, 1) catch {
        search_rows_mutex.unlock();
        return;
    };
    search_rows_mutex.unlock();
    const added = runComicWave(gen, next_page);
    if (search_gen.load(.acquire) != gen) return;
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return;
    const full = sr_count >= MAX_SEARCH_RESULTS;
    if (added == 0 or full) more_available = false;
    if (added > 0) sr_page = next_page;
}

/// Decode the handful of HTML entities readallcomics emits inside `title="…"`
/// attributes (apostrophes, ampersands, quotes) into a clean display string.
/// Writes into `out`, returns the byte length used.
fn decodeEntities(in: []const u8, out: []u8) usize {
    var o: usize = 0;
    var i: usize = 0;
    while (i < in.len and o < out.len) {
        if (in[i] == '&') {
            const rest = in[i..];
            if (std.mem.startsWith(u8, rest, "&#039;") or std.mem.startsWith(u8, rest, "&#39;") or std.mem.startsWith(u8, rest, "&apos;")) {
                out[o] = '\'';
                o += 1;
                i += if (rest[2] == '0') @as(usize, 6) else if (rest[1] == '#') @as(usize, 5) else @as(usize, 6);
                continue;
            } else if (std.mem.startsWith(u8, rest, "&amp;")) {
                out[o] = '&';
                o += 1;
                i += 5;
                continue;
            } else if (std.mem.startsWith(u8, rest, "&quot;")) {
                out[o] = '"';
                o += 1;
                i += 6;
                continue;
            } else if (std.mem.startsWith(u8, rest, "&#034;") or std.mem.startsWith(u8, rest, "&#34;")) {
                out[o] = '"';
                o += 1;
                i += if (rest[2] == '0') @as(usize, 6) else @as(usize, 5);
                continue;
            }
        }
        out[o] = in[i];
        o += 1;
        i += 1;
    }
    return o;
}

/// Read the value of an HTML attribute (`name="value"`) located within `html`,
/// searching only up to `limit` bytes ahead. Returns the slice between quotes.
fn attrValue(html: []const u8, name: []const u8, limit: usize) ?[]const u8 {
    const window = html[0..@min(limit, html.len)];
    const at = findSubstring(window, name) orelse return null;
    var p = at + name.len;
    // skip optional whitespace + '=' + opening quote
    while (p < window.len and (window[p] == ' ' or window[p] == '=')) p += 1;
    if (p >= window.len or window[p] != '"') return null;
    p += 1;
    const end = std.mem.indexOfScalar(u8, html[p..], '"') orelse return null;
    return html[p .. p + end];
}

/// Parse the readallcomics search page. Each result is a `class="book-link"`
/// block carrying:
///   • a `title="…"` attribute        → display title
///   • a `<img … class="book-cover">`  → cover art URL
///   • a following `class="latest-chapter"` anchor → the loadable issue URL
/// We anchor on `book-link`, then grab the cover + the latest-chapter href that
/// follow it (bounded by the next book-link so blocks never bleed together).
/// Parse a search page, writing results into sr_* starting at slot `start`.
/// Returns the number of NEW rows appended. With start==0 it (re)populates the
/// listing; with start==sr_count it appends a paginated page (deduped by URL).
fn parseSearchResults(html: []const u8, base: []const u8, gen: u32, start_hint: usize) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, start_hint);
    // NOTE: we do NOT free textures/pixels here (worker thread). We only stamp
    // each result slot with `gen` and write its cover URL; the render thread's
    // reclaimStaleCovers() drops the previous search's art. This keeps the
    // render thread the sole owner of GPU textures + cover pixel buffers.
    var count: usize = start;
    var pos: usize = 0;
    const block_needle = "class=\"book-link\"";

    while (pos < html.len and count < @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE)) {
        const b = findSubstring(html[pos..], block_needle) orelse break;
        const block_at = pos + b;
        // The book-link anchor opens before the class attr — back up to find the
        // enclosing <a … title="…"> for this block.
        const a_open = std.mem.lastIndexOf(u8, html[0..block_at], "<a ") orelse {
            pos = block_at + block_needle.len;
            continue;
        };

        // Where the next result begins — bounds this block's cover/issue search.
        const next_rel = findSubstring(html[block_at + block_needle.len ..], block_needle);
        const block_end = if (next_rel) |nr| block_at + block_needle.len + nr else html.len;
        pos = block_end;

        const block = html[a_open..block_end];

        // ── Title: prefer the title="…" attribute on the book-link anchor. ──
        // (`title=` follows the href in the opening tag, so the window must clear
        // a long category URL — keep it generous but still tag-local.)
        var title_raw: []const u8 = "";
        if (attrValue(block, "title=", 600)) |t| title_raw = t;

        // ── Loadable URL: the latest-chapter anchor's href. ──
        var link_buf: [255]u8 = undefined;
        var link: []const u8 = "";
        if (findSubstring(block, "class=\"latest-chapter\"")) |lc| {
            // href appears just before the class on the same anchor — scan back
            // to the anchor open, then read its href forward.
            const lc_abs = lc;
            const a2 = std.mem.lastIndexOf(u8, block[0..lc_abs], "<a ") orelse lc_abs;
            if (attrValue(block[a2..], "href=", 256)) |h| {
                if (std.mem.indexOf(u8, h, "/category/") == null) {
                    link = @import("content_html_pure.zig").sourceUrl(&link_buf, base, h) orelse "";
                }
            }
        }
        // Fallback: if no clean issue link, use the category page (still loads —
        // loadComic will parse its first issue's images, and at worst the user
        // sees the series landing). Better than dropping the result entirely.
        if (link.len == 0) {
            const href = attrValue(block, "href=", 256) orelse continue;
            link = @import("content_html_pure.zig").sourceUrl(&link_buf, base, href) orelse continue;
        }

        // Title fallback: derive from the link slug.
        var title_buf: [320]u8 = undefined;
        var title: []const u8 = undefined;
        if (title_raw.len > 0) {
            title = title_buf[0..decodeEntities(title_raw, &title_buf)];
        } else {
            title = std.mem.trim(u8, link[base.len..], "/");
        }
        title = std.mem.trim(u8, title, " \t\r\n");
        if (title.len == 0) continue;

        // De-dupe against EVERY row already collected (paginated pages can
        // resurface a series, and the same series may appear twice on a page).
        {
            var dup = false;
            var d: usize = 0;
            while (d < count) : (d += 1) {
                if (std.mem.eql(u8, sr_urls[d][0..sr_url_lens[d]], link)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
        }

        const ulen = @min(link.len, 255);
        @memcpy(sr_urls[count][0..ulen], link[0..ulen]);
        sr_url_lens[count] = ulen;
        const tlen = @min(title.len, 159);
        @memcpy(sr_titles[count][0..tlen], title[0..tlen]);
        sr_title_lens[count] = tlen;

        // ── Cover URL: the book-cover img src within this block. ──
        sr_cover_url_lens[count] = 0;
        if (findSubstring(block, "class=\"book-cover\"")) |bc| {
            // <img src="…" … class="book-cover"> — src is before the class.
            const img_at = std.mem.lastIndexOf(u8, block[0..bc], "<img") orelse bc;
            if (attrValue(block[img_at..], "src=", 1024)) |src| {
                if (std.mem.startsWith(u8, src, "http") and src.len < 512 and src.len > 16) {
                    const clen = @min(src.len, 511);
                    @memcpy(sr_cover_urls[count][0..clen], src[0..clen]);
                    sr_cover_url_lens[count] = clen;
                }
            }
        }
        // Stamp this slot with the live generation so the render thread reclaims
        // the previous occupant's texture/pixels (it owns those) on next frame.
        sr_cover_gen[count] = gen;
        // Fresh URL in this slot → clear any stale failure latch so the new cover
        // gets a fetch attempt (a re-stamped slot keeps its gen, so
        // reclaimStaleCovers won't reset it for us).
        sr_cover_failed[count] = false;

        count += 1;
    }

    // Re-check generation before committing — a fresher search may have started
    // while we were parsing. (If so, our slot stamps are already < the live gen,
    // so the render thread reclaims whatever we wrote; nothing leaks.)
    if (search_gen.load(.acquire) != gen) return 0;

    commitComicRows(gen, start, count);
    return count - start;
}

/// Parse a MangaDex `/manga` search response into sr_* from slot `start`.
/// Returns the number of NEW rows appended. Mirrors parseSearchResults exactly:
/// worker-thread only, it NEVER frees textures/pixels — it just stamps each slot
/// with `gen` and writes the cover URL, leaving the render thread's
/// reclaimStaleCovers() as the sole owner of GPU textures + pixel buffers.
///
/// Cards store a `mangadex:<uuid>` pseudo-URL; fetchComicThread routes on that
/// prefix into the JSON reader chain (loadMangadexPages) instead of the scraper.
fn parseMangadexResults(json: []const u8, gen: u32, start_hint: usize) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, start_hint);
    const data = pure.findJsonNode(json, "\"data\"") orelse return 0;

    var count: usize = start;
    var it = pure.ObjIter{ .buf = data };
    while (it.next()) |obj| {
        if (count >= @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE)) break;
        const entry = pure.parseMangaEntry(obj) orelse continue;

        var url_buf: [64]u8 = undefined;
        const route = pure.buildRouteUrl(&url_buf, entry.id) orelse continue;
        if (route.len > sr_urls[count].len) continue;

        // Titles arrive JSON-escaped (\uXXXX for non-ASCII) — decode, then clamp
        // to a UTF-8 boundary so a truncated multi-byte char can't reach dvui.
        var t_raw: [512]u8 = undefined;
        const t_len = pure.jsonUnescape(entry.title, &t_raw);
        var t_safe: [256]u8 = undefined;
        const title = @import("../core/text.zig").safeUtf8Buf(t_raw[0..@min(t_len, 255)], &t_safe);
        if (title.len == 0) continue;

        // De-dupe against every row already collected (a paginated page can
        // resurface a title, and `all` concatenates two sources).
        {
            var dup = false;
            var d: usize = 0;
            while (d < count) : (d += 1) {
                if (std.mem.eql(u8, sr_urls[d][0..sr_url_lens[d]], route)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
        }

        @memcpy(sr_urls[count][0..route.len], route);
        sr_url_lens[count] = route.len;
        const tlen = @min(title.len, sr_titles[count].len);
        @memcpy(sr_titles[count][0..tlen], title[0..tlen]);
        sr_title_lens[count] = tlen;

        // Cover (may be absent — the card falls back to a gradient placeholder).
        sr_cover_url_lens[count] = 0;
        if (entry.cover_file.len > 0) {
            var cov_buf: [320]u8 = undefined;
            if (pure.buildCoverUrl(&cov_buf, entry.id, entry.cover_file)) |cov| {
                if (cov.len < sr_cover_urls[count].len) {
                    @memcpy(sr_cover_urls[count][0..cov.len], cov);
                    sr_cover_url_lens[count] = cov.len;
                }
            }
        }
        sr_cover_gen[count] = gen;
        sr_cover_failed[count] = false; // fresh URL → let the cover retry

        count += 1;
    }

    if (search_gen.load(.acquire) != gen) return 0;
    commitComicRows(gen, start, count);
    return count - start;
}

/// Fetch + merge ONE Suwayomi source-search page (1-based `page`), writing rows
/// from slot `start`. Returns the number of new rows (0 when "suwayomi" isn't
/// configured / errored). Worker-thread only; JSON buffer is heap-allocated.
fn fetchSuwayomiPage(query: []const u8, page: u32, gen: u32, start: usize) usize {
    // Copy base + source id out of the reloadable source_config table.
    var base_buf: [256]u8 = undefined;
    const base_raw = suwayomiBase() orelse return 0; // inert (not configured)
    const bn = @min(base_raw.len, base_buf.len);
    @memcpy(base_buf[0..bn], base_raw[0..bn]);
    const base = base_buf[0..bn];

    var sid_buf: [24]u8 = undefined;
    const sid_raw = suwayomiSourceId() orelse return 0; // inert until a source is picked
    const sn = @min(sid_raw.len, sid_buf.len);
    @memcpy(sid_buf[0..sn], sid_raw[0..sn]);
    const source_id = sid_buf[0..sn];

    var url_buf: [1024]u8 = undefined;
    const url = suwayomi.buildSearchUrl(&url_buf, base, source_id, query, page) orelse return 0;

    const json_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(json_buf);
    const n = fetchUrl(url, json_buf);
    if (n == 0) return 0;

    if (search_gen.load(.acquire) != gen) return 0;
    return parseSuwayomiResults(json_buf[0..n], base, gen, start);
}

/// Parse a Suwayomi search response into sr_* from slot `start`. Returns the
/// number of NEW rows appended. Mirrors parseMangadexResults: worker-thread
/// only, never frees textures/pixels (stamps `gen` + writes the cover URL,
/// leaving reclaimStaleCovers the sole owner). Cards store `suwayomi:<mangaId>`.
fn parseSuwayomiResults(json: []const u8, base: []const u8, gen: u32, start_hint: usize) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, start_hint);
    var count: usize = start;
    var it = suwayomi.MangaIter{ .json = json };
    while (it.next()) |obj| {
        if (count >= @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE)) break;
        var id_buf: [24]u8 = undefined;
        var title_buf: [256]u8 = undefined;
        var thumb_buf: [512]u8 = undefined;
        const m = suwayomi.parseManga(obj, &id_buf, &title_buf, &thumb_buf) orelse continue;

        var url_buf: [40]u8 = undefined;
        const route = suwayomi.buildRouteUrl(&url_buf, m.id) orelse continue;
        if (route.len > sr_urls[count].len) continue;

        var t_safe: [256]u8 = undefined;
        const title = @import("../core/text.zig").safeUtf8Buf(m.title[0..@min(m.title.len, 255)], &t_safe);
        if (title.len == 0) continue;

        // De-dupe against every row already collected.
        {
            var dup = false;
            var d: usize = 0;
            while (d < count) : (d += 1) {
                if (std.mem.eql(u8, sr_urls[d][0..sr_url_lens[d]], route)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
        }

        @memcpy(sr_urls[count][0..route.len], route);
        sr_url_lens[count] = route.len;
        const tlen = @min(title.len, sr_titles[count].len);
        @memcpy(sr_titles[count][0..tlen], title[0..tlen]);
        sr_title_lens[count] = tlen;

        // Cover (thumbnailUrl absolutized against the server base; may be absent).
        sr_cover_url_lens[count] = 0;
        if (m.thumb.len > 0) {
            var cov_buf: [640]u8 = undefined;
            if (suwayomi.absolutizeThumb(&cov_buf, base, m.thumb)) |cov| {
                if (cov.len < sr_cover_urls[count].len) {
                    @memcpy(sr_cover_urls[count][0..cov.len], cov);
                    sr_cover_url_lens[count] = cov.len;
                }
            }
        }
        sr_cover_gen[count] = gen;
        sr_cover_failed[count] = false;

        count += 1;
    }
    if (search_gen.load(.acquire) != gen) return 0;
    commitComicRows(gen, start, count);
    return count - start;
}

/// Resolve a Suwayomi manga id into a readable page list: chapters → earliest
/// chapter index → chapter meta (pageCount) → one page URL per page. Runs on the
/// fetchComicThread worker; all parsing via manga_suwayomi_pure.
fn loadSuwayomiPages(manga_id: []const u8) bool {
    var base_buf: [256]u8 = undefined;
    const base_raw = suwayomiBase() orelse return false;
    const bn = @min(base_raw.len, base_buf.len);
    @memcpy(base_buf[0..bn], base_raw[0..bn]);
    const base = base_buf[0..bn];

    // 1. Chapter list (onlineFetch forces a fresh pull from the source).
    var ch_url_buf: [320]u8 = undefined;
    const ch_url = suwayomi.buildChaptersUrl(&ch_url_buf, base, manga_id) orelse return false;
    const ch_buf = alloc.alloc(u8, 256 * 1024) catch return false;
    defer alloc.free(ch_buf);
    const ch_n = fetchUrl(ch_url, ch_buf);
    if (ch_n == 0 or workers.isQuitting()) return false;

    var idx_buf: [16]u8 = undefined;
    const ci_raw = suwayomi.firstChapterIndex(ch_buf[0..ch_n], &idx_buf) orelse {
        logs.pushLog("warn", "comics", "Suwayomi: no chapters for this title", false);
        return false;
    };
    var ci_store: [16]u8 = undefined;
    @memcpy(ci_store[0..ci_raw.len], ci_raw);
    const chapter_index = ci_store[0..ci_raw.len];

    // 2. Chapter metadata → pageCount.
    var cm_url_buf: [320]u8 = undefined;
    const cm_url = suwayomi.buildChapterUrl(&cm_url_buf, base, manga_id, chapter_index) orelse return false;
    const cm_buf = alloc.alloc(u8, 64 * 1024) catch return false;
    defer alloc.free(cm_buf);
    const cm_n = fetchUrl(cm_url, cm_buf);
    if (cm_n == 0 or workers.isQuitting()) return false;
    const pages = suwayomi.pageCount(cm_buf[0..cm_n]);
    if (pages == 0) return false;

    // 3. Stage one page URL per page (Suwayomi proxies + caches each page image).
    const max_pages = state.app.comic.page_urls.len; // 128
    var count: usize = 0;
    var p: u32 = 0;
    while (p < pages and count < max_pages) : (p += 1) {
        var page_buf: [512]u8 = undefined;
        const page_url = suwayomi.buildPageUrl(&page_buf, base, manga_id, chapter_index, p) orelse continue;
        if (page_url.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
        state.app.comic.page_url_lens[count] = page_url.len;
        count += 1;
    }
    if (count == 0) return false;
    state.app.comic.page_count = count;
    if (state.app.comic.title_len == 0) {
        const t = "Suwayomi";
        @memcpy(state.app.comic.title[0..t.len], t);
        state.app.comic.title_len = t.len;
    }
    return true;
}

/// Parse a MangaThemesia browse/search page into sr_* from slot `start`.
/// Returns the number of NEW rows appended. Mirrors parseMangadexResults exactly:
/// worker-thread only, it NEVER frees textures/pixels — it just stamps each slot
/// with `gen` and writes the cover URL, leaving the render thread's
/// reclaimStaleCovers() as the sole owner of GPU textures + pixel buffers.
///
/// Cards store a `themesia:<manga-detail-url>` pseudo-URL; fetchComicThread routes
/// on that prefix into loadThemesiaPages (details→chapters→pages) instead of the
/// generic scraper. All parsing goes through the tested manga_themesia_pure.
fn parseThemesiaResults(html: []const u8, base: []const u8, gen: u32, start_hint: usize) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, start_hint);
    var count: usize = start;
    var it = mt.SearchIter{ .html = html };
    while (it.next()) |item| {
        if (count >= @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE)) break;

        // Absolute manga-detail URL, wrapped in the `themesia:` scheme so the card
        // routes to loadThemesiaPages rather than the generic HTML scraper.
        var abs_buf: [512]u8 = undefined;
        const abs = mt.resolveUrl(base, item.url, &abs_buf);
        if (abs.len == 0) continue;
        var route_buf: [560]u8 = undefined;
        const route = std.fmt.bufPrint(&route_buf, "{s}{s}", .{ mt.SCHEME, abs }) catch continue;
        if (route.len > sr_urls[count].len) continue;

        // Title: the `title="…"` attr, else derive from the URL slug.
        var title_buf: [256]u8 = undefined;
        var title: []const u8 = "";
        if (item.title.len > 0) {
            const raw = decodeEntities(item.title, title_buf[0..]);
            title = std.mem.trim(u8, title_buf[0..raw], " \t\r\n");
        }
        if (title.len == 0) {
            // Slug fallback: the last non-empty path segment of the detail URL.
            const trimmed = std.mem.trimEnd(u8, abs, "/");
            const slug = if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |s| trimmed[s + 1 ..] else trimmed;
            title = slug;
        }
        var t_safe: [256]u8 = undefined;
        title = @import("../core/text.zig").safeUtf8Buf(title[0..@min(title.len, 255)], &t_safe);
        if (title.len == 0) continue;

        // De-dupe against every row already collected (paginated pages can
        // resurface a title, and `all` concatenates the sources).
        {
            var dup = false;
            var d: usize = 0;
            while (d < count) : (d += 1) {
                if (std.mem.eql(u8, sr_urls[d][0..sr_url_lens[d]], route)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
        }

        @memcpy(sr_urls[count][0..route.len], route);
        sr_url_lens[count] = route.len;
        const tlen = @min(title.len, sr_titles[count].len);
        @memcpy(sr_titles[count][0..tlen], title[0..tlen]);
        sr_title_lens[count] = tlen;

        // Cover (may be absent — the card falls back to a gradient placeholder).
        sr_cover_url_lens[count] = 0;
        if (item.img_tag.len > 0) {
            var cov_buf: [512]u8 = undefined;
            if (mt.pickImageAttr(item.img_tag, base, &cov_buf)) |cov| {
                if (cov.len < sr_cover_urls[count].len) {
                    @memcpy(sr_cover_urls[count][0..cov.len], cov);
                    sr_cover_url_lens[count] = cov.len;
                }
            }
        }
        sr_cover_gen[count] = gen;
        sr_cover_failed[count] = false; // fresh URL → let the cover retry

        count += 1;
    }

    if (search_gen.load(.acquire) != gen) return 0;
    commitComicRows(gen, start, count);
    return count - start;
}

/// Parse a Madara search-grid HTML page into sr_* from slot `start`. Returns the
/// number of NEW rows appended. Mirrors the other parsers exactly: worker-thread
/// only, it NEVER frees textures/pixels — it stamps each slot with `gen` and
/// writes the cover URL, leaving the render thread's reclaimStaleCovers() the sole
/// owner of GPU textures + pixel buffers.
///
/// Cards store a `madara:<absolute mangaUrl>` pseudo-URL; fetchComicThread routes
/// on that prefix into the Madara reader chain (loadMadaraPages) instead of the
/// generic scraper. ALL parsing goes through the tested `manga_madara_pure`.
fn parseMadaraResults(html: []const u8, gen: u32, start_hint: usize) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, start_hint);
    const base = madaraBase() orelse return 0;
    var base_buf: [256]u8 = undefined;
    if (base.len > base_buf.len) return 0;
    @memcpy(base_buf[0..base.len], base);
    const b = base_buf[0..base.len];

    var count: usize = start;
    var it = madara.SearchIter{ .html = html };
    while (it.next()) |item| {
        if (count >= @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE)) break;

        // Resolve the manga URL to absolute, then wrap it in the madara: route.
        var murl_buf: [512]u8 = undefined;
        const manga_url = madara.resolveUrl(b, item.url, &murl_buf);
        if (manga_url.len == 0) continue;
        var route_buf: [520]u8 = undefined;
        const route = madara.buildRouteUrl(&route_buf, manga_url) orelse continue;
        if (route.len > sr_urls[count].len) continue;

        // Title: decode the handful of HTML entities Madara emits, then clamp to a
        // UTF-8 boundary so a truncated multi-byte char can't reach dvui.
        var t_dec: [320]u8 = undefined;
        const t_len = decodeEntities(item.title, &t_dec);
        var t_safe: [256]u8 = undefined;
        const title = @import("../core/text.zig").safeUtf8Buf(t_dec[0..@min(t_len, 255)], &t_safe);
        if (title.len == 0) continue;

        // De-dupe against every row already collected (paginated pages / `all`).
        {
            var dup = false;
            var d: usize = 0;
            while (d < count) : (d += 1) {
                if (std.mem.eql(u8, sr_urls[d][0..sr_url_lens[d]], route)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
        }

        @memcpy(sr_urls[count][0..route.len], route);
        sr_url_lens[count] = route.len;
        const tlen = @min(title.len, sr_titles[count].len);
        @memcpy(sr_titles[count][0..tlen], title[0..tlen]);
        sr_title_lens[count] = tlen;

        // Cover: resolve the raw image-attr url to absolute (may be absent).
        sr_cover_url_lens[count] = 0;
        if (item.cover.len > 0) {
            var cov_buf: [512]u8 = undefined;
            const cov = madara.resolveUrl(b, item.cover, &cov_buf);
            if (cov.len > 16 and cov.len < sr_cover_urls[count].len and std.mem.startsWith(u8, cov, "http")) {
                @memcpy(sr_cover_urls[count][0..cov.len], cov);
                sr_cover_url_lens[count] = cov.len;
            }
        }
        sr_cover_gen[count] = gen;
        sr_cover_failed[count] = false; // fresh URL → let the cover retry

        count += 1;
    }

    if (search_gen.load(.acquire) != gen) return 0;
    commitComicRows(gen, start, count);
    return count - start;
}

/// Lazily fetch one result's cover art on a detached thread:
///   curl -sL (512KB cap) → stbi decode → heap RGBA pixels (uploaded to a GPU
/// texture on the render thread, which then frees the pixels).
/// Guarded by sr_cover_fetching[idx] so a card render can't double-spawn.
fn fetchCover(idx: usize) void {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (idx >= sr_count or sr_cover_url_lens[idx] == 0) return;
    if (sr_cover_pixels[idx] != null or sr_cover_tex[idx] != null) return;
    if (sr_cover_fetching[idx].swap(true, .acq_rel)) return;
    if (cover_in_flight.load(.acquire) >= MAX_COVER_CONCURRENT) {
        sr_cover_fetching[idx].store(false, .release);
        return;
    }
    var job: CoverJob = .{ .index = idx, .generation = search_gen.load(.acquire), .url_len = sr_cover_url_lens[idx] };
    @memcpy(job.url[0..job.url_len], sr_cover_urls[idx][0..job.url_len]);
    _ = cover_in_flight.fetchAdd(1, .acq_rel);
    workers.spawn(coverWorker, .{job}) catch {
        _ = cover_in_flight.fetchSub(1, .acq_rel);
        sr_cover_fetching[idx].store(false, .release);
    };
}

/// Rewrite a cover URL to a thumbnail-sized variant where the host supports it.
/// blogspot / googleusercontent serve full-res by default (a single page can be
/// multiple MB); they accept a size token (`=s400` query-style or `/s400/`
/// path-style). Downscaling to ~400px keeps covers crisp at grid sizes while
/// cutting bandwidth + decode cost ~25×. Writes into `out`, returns the slice.
fn thumbnailize(url: []const u8, out: []u8) []const u8 {
    if (std.mem.indexOf(u8, url, "blogspot.com") == null and
        std.mem.indexOf(u8, url, "googleusercontent.com") == null)
        return url;

    // Query-style: trailing "=sN" (or "=s0", "=s1600"). Replace from '=s'.
    if (std.mem.lastIndexOf(u8, url, "=s")) |eq| {
        // Confirm what's after "=s" is digits to end (a genuine size token).
        var ok = eq + 2 < url.len;
        var k = eq + 2;
        while (k < url.len) : (k += 1) {
            if (!std.ascii.isDigit(url[k])) {
                ok = false;
                break;
            }
        }
        if (ok) {
            const head = url[0..eq];
            const r = std.fmt.bufPrint(out, "{s}=s400", .{head}) catch return url;
            return r;
        }
    }
    // Path-style: ".../sN/filename". Replace the "/sN/" segment with "/s400/".
    if (std.mem.indexOf(u8, url, "/s0/")) |p| {
        const r = std.fmt.bufPrint(out, "{s}/s400/{s}", .{ url[0..p], url[p + 4 ..] }) catch return url;
        return r;
    }
    return url;
}

fn coverWorker(job: CoverJob) void {
    const idx = job.index;
    var produced = false;
    defer {
        search_rows_mutex.lock();
        if (!produced and coverJobCurrent(job) and !workers.isQuitting()) sr_cover_failed[idx] = true;
        sr_cover_fetching[idx].store(false, .release);
        search_rows_mutex.unlock();
        _ = cover_in_flight.fetchSub(1, .acq_rel);
    }
    var url_buf: [560]u8 = undefined;
    const url = thumbnailize(job.url[0..job.url_len], &url_buf);
    const tmp = alloc.alloc(u8, 4 * 1024 * 1024) catch return;
    defer alloc.free(tmp);
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const bytes = @import("reliable_fetch.zig").fetch(url, tmp, .{
        .timeout_secs = 10,
        .user_agent = pure.userAgentFor(url, @import("../core/app_meta.zig").user_agent_with_url),
        .cancel_epoch = .{ .epoch32 = .{ .value = &search_gen, .expected = job.generation } },
    }) orelse return;
    const decoded = @import("../core/image_decode.zig").cover(bytes) orelse return;
    defer decoded.deinit();
    const pixels = alloc.dupe(u8, decoded.pixels[0..decoded.rgba_len]) catch return;
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (!coverJobCurrent(job) or workers.isQuitting() or sr_cover_pixels[idx] != null) {
        alloc.free(pixels);
        return;
    }
    sr_cover_w[idx] = @intCast(decoded.width);
    sr_cover_h[idx] = @intCast(decoded.height);
    sr_cover_pixels[idx] = pixels;
    cover_pixel_hash[idx] = coverUrlHash(job.url[0..job.url_len]);
    produced = true;
    state.wakeUi();
}

// ══════════════════════════════════════════════════════════
// UI Rendering
// ══════════════════════════════════════════════════════════

pub fn renderContent() void {
    drainPageTexFrees(); // free textures queued by the plugin manga-reload worker (UI thread)
    // Mihon extension browser takes over the whole tab when open (its own repo
    // picker + install list); the button below opens it.
    if (mihon.isOpen()) {
        mihon.renderPanel();
        return;
    }
    // A comic is open → the reader fills the whole tab (images + tools live in
    // renderPaneContent). Reading happens here in Browse, not the player route.
    if (state.app.comic.is_loading.load(.acquire) or state.app.comic.page_count > 0) {
        // Restore the persisted page once the issue's pages exist, then keep the
        // last-read page persisted (debounced) for as long as the reader is up.
        applyPendingResume();
        tickResume(false);
        var reader = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
        defer reader.deinit();
        renderPaneContent(0);
        return;
    }

    const visible_count = searchCount();

    // Cache seeding is owned by the search worker; the first frame stays fast.

    // First open shows a default popular feed so the tab isn't blank (the
    // search box stays free for anything else).
    if (!loaded_default and visible_count == 0 and !searching() and state.app.comic.search_buf[0] == 0 and state.app.comic.title_len == 0) {
        loaded_default = true;
        searchComics(DEFAULT_FEED_QUERY);
    } else if (visible_count > 0 and !searching() and state.app.comic.title_len == 0 and
        @import("browse_cache.zig").isStale(last_fetch_s))
    {
        // SWR: refresh the current listing in the background once it's stale.
        var q: [256]u8 = undefined;
        @memcpy(q[0..sr_query_len], sr_query_buf[0..sr_query_len]);
        searchComics(q[0..sr_query_len]);
    }

    // Full-page root so loading/empty branches fill width/height.
    var page = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
    defer page.deinit();

    // Source selection and card controls share one compact browse row.
    {
        var bar = browse_filters.begin(@src());
        defer bar.deinit();

        if (@import("../ui/browse_layout_pure.zig").showLocalSearch(state.app.page_shell_enabled)) {
            const input = std.mem.sliceTo(&state.app.comic.search_buf, 0);
            const is_url = std.mem.startsWith(u8, input, "http");

            // Canonical compact toolbar input — fixed width instead of the old
            // full-width bar; pasted URLs still load directly.
            const enter_pressed = components.toolbarSearch(@src(), &state.app.comic.search_buf, "Search comics… (or URL)", 260);

            // Clear button (×) — visible only when there's text.
            if (input.len > 0) {
                if (dvui.buttonIcon(@src(), "comic-search-clear", icons.tvg.lucide.x, .{}, .{}, .{
                    .id_extra = 9100,
                    .color_fill = .{ .color = theme.colors.bg_elevated },
                    .color_text = .{ .color = theme.colors.text_secondary },
                    .corners = theme.dims.rad_sm,
                    .padding = .{ .x = 5, .y = 3, .w = 5, .h = 3 },
                    .margin = .{ .x = 3, .y = 0, .w = 0, .h = 0 },
                    .gravity_y = 0.5,
                })) {
                    state.app.comic.search_buf[0] = 0;
                    last_fired_len = 0;
                }
            }

            const clicked = components.toolbarGo(@src(), "Search");

            // Explicit submit (Enter / Search) — URLs load directly, text searches.
            if (clicked or enter_pressed) {
                if (input.len > 0) {
                    if (is_url) loadComic(input) else searchComics(input);
                }
            } else {
                // Live / incremental debounced search: buffer differs from the
                // last fired query, ≥2 chars, not a URL, 400ms since last edit.
                const now_ms = @import("../core/io_global.zig").milliTimestamp();
                const changed = !(input.len == last_fired_len and std.mem.eql(u8, input, last_fired_query[0..last_fired_len]));
                if (changed) last_edit_ms = now_ms;
                if (changed and input.len >= 2 and !is_url and !sr_searching_v.load(.acquire) and
                    (now_ms - last_edit_ms) >= 400)
                {
                    searchComics(input);
                }
            }

            _ = dvui.label(@src(), "  •  ", .{}, .{
                .color_text = .{ .color = theme.colors.border_subtle },
                .gravity_y = 0.5,
            });
        }

        const glyphs = icons.tvg.lucide;
        const sources = [_]browse_filters.Item{
            sourceFilter(.all, "All", glyphs.@"layout-grid"),
            sourceFilter(.readallcomics, "ReadAllComics", glyphs.@"book-open"),
            sourceFilter(.mangadex, "MangaDex", glyphs.@"book-copy"),
            sourceFilter(.weebcentral, "Weeb Central", glyphs.compass),
            sourceFilter(.latestcomics, "LatestComics", glyphs.@"clock-3"),
            sourceFilter(.ysk, "YSK Comics", glyphs.zap),
            sourceFilter(.xoxo, "XOXO (experimental)", glyphs.@"flask-conical"),
            sourceFilter(.imagecomics, "Image Comics · free #1s", glyphs.images),
            sourceFilter(.globalcomix, "GlobalComix · free issues", glyphs.globe),
            sourceFilter(.comicbookplus, "ComicBookPlus", glyphs.@"library-big"),
            sourceFilter(.comicfury, "ComicFury", glyphs.@"pen-tool"),
            sourceFilter(.xkcd, "xkcd archive", glyphs.@"pen-line"),
            sourceFilter(.smbc, "SMBC recent", glyphs.newspaper),
            sourceFilter(.poorlydrawnlines, "Poorly Drawn Lines", glyphs.brush),
            sourceFilter(.mangathemesia, "MangaThemesia", glyphs.@"panels-top-left"),
            sourceFilter(.madara, "Madara", glyphs.@"book-text"),
            sourceFilter(.heancms, "HeanCms", glyphs.layers),
            sourceFilter(.suwayomi, "Suwayomi", glyphs.server),
        };
        if (bar.menu(@src(), .{ .items = &sources, .selected = @backingInt(active_source.load(.acquire)) })) |id| {
            const source: Source = @fromBackingInt(@intCast(id));
            if (source != active_source.load(.acquire)) {
                var query: [256]u8 = undefined;
                @memcpy(query[0..sr_query_len], sr_query_buf[0..sr_query_len]);
                queueComicSearch(query[0..sr_query_len], source);
            }
        }

        if (browse_filters.item(@src(), .{ .id = 73501, .label = "Add sources", .icon = icons.tvg.lucide.plus, .presentation = .icon_label })) @import("plugins.zig").openSources(.comics);

        // Extensions — opens the Mihon extension browser (fetch a repo's
        // index.min.json, install/remove onto the Suwayomi server).
        if (browse_filters.item(@src(), .{ .id = 73500, .label = "Extensions", .icon = icons.tvg.lucide.puzzle })) mihon.open();

        browse_filters.divider(@src(), 9000);

        if (browse_filters.item(@src(), .{ .id = 9001, .label = "Smaller cards", .icon = icons.tvg.lucide.minus })) {
            card_w = std.math.clamp(card_w - 20, 110, 300);
        }
        if (browse_filters.item(@src(), .{ .id = 9002, .label = "Larger cards", .icon = icons.tvg.lucide.plus })) {
            card_w = std.math.clamp(card_w + 20, 110, 300);
        }
    }

    if (active_source.load(.acquire) == .xkcd or active_source.load(.acquire) == .smbc or active_source.load(.acquire) == .poorlydrawnlines) {
        _ = dvui.label(@src(), "{s}", .{if (active_source.load(.acquire) == .xkcd) "Title archive or exact number; up to 6 matches. Refine the query for more." else if (active_source.load(.acquire) == .poorlydrawnlines) "Publisher search; up to 6 full comics. Refine the query for more." else "Recent publisher RSS; up to 6 matching main panels."}, .{
            .color_text = .{ .color = theme.colors.text_secondary },
            .font = dvui.themeGet().font_body.withSize(11),
            .margin = .{ .x = 8, .y = 4, .w = 8, .h = 4 },
        });
    }

    // ── Cover-grid discovery ──
    if (browser_lookup) |lookup| if (lookup.generation == search_gen.load(.acquire)) {
        var hint = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        _ = dvui.label(@src(), "{s}{s}", .{ if (searching()) "Finding in your sources: " else "Choose a source to browse issues: ", lookup.target.title.text() }, .{ .expand = .horizontal, .max_size_content = dvui.Options.MaxSize.width(@max(40, hint.data().contentRect().w - 130)), .color_text = .{ .color = theme.colors.text_secondary }, .padding = dvui.Rect.all(8) });
        if (lookup.target.issue != null and components.actionButton(@src(), "Browse series", .secondary, 97801)) browser_lookup.?.target.issue = null;
        hint.deinit();
    };
    if (visible_count == 0 and searching()) {
        const width = @import("../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale);
        const grid = media_card.gridColumns(.poster, width, card_w, 1, 24);
        media_card.skeletonGrid(@src(), 97000, grid.count, @min(card_w, grid.card_w), .poster, CARD_FOOTER, 2);
        return;
    }
    if (visible_count == 0) {
        _ = dvui.label(@src(), "No comics found. Try another title.", .{}, .{
            .color_text = .{ .color = theme.colors.text_secondary },
            .gravity_x = 0.5,
            .margin = dvui.Rect.all(24),
        });
        return;
    }

    // Render-thread reclaim of the previous search's cover art (textures+pixels)
    // before drawing the current grid — keeps the render thread the sole owner.
    reclaimStaleCovers();

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = true, .color_fill = .{ .color = theme.colors.bg_surface } });
    defer scroll.deinit();

    // Responsive columns from the live page width (one-frame lag on first paint).
    const rect_w = scroll.data().rect.w;
    const avail_w: f32 = @max(240, (if (rect_w > 1) rect_w else 900) - 8);
    const grid = media_card.gridColumns(.poster, avail_w, card_w, 1, 24);
    const cols = grid.count;
    const cw = grid.card_w;

    // ── Virtualization (same shape as tmdb.zig/anime.zig/jellyfin_ui.zig) ──
    // Cards are uniform (media_card.begin pins min==max height), so rows have
    // a fixed pitch from media_card.rowPitch: 2:3 cover + measured footer +
    // margins. Rows outside the viewport (±2 overscan) collapse into two
    // spacer boxes, so the grid lays out a handful of rows per frame instead
    // of all ~120 card widget trees.
    const row_h: f32 = media_card.rowPitch(cw, .poster, CARD_FOOTER);
    const total_rows = (visible_count + cols - 1) / cols;
    const win = @import("tmdb_pure.zig").visibleRows(total_rows, row_h, scroll.si.viewport.y, scroll.si.viewport.h, 2);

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
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = base + 50000, .expand = .horizontal });
        defer row.deinit();
        var col: usize = 0;
        while (col < cols and base + col < visible_count) : (col += 1) {
            renderCoverCard(base + col, cw);
        }
    }

    if (win.last < total_rows) {
        var sp = dvui.box(@src(), .{}, .{
            .id_extra = 49999,
            .min_size_content = .{ .w = 1, .h = row_h * @as(f32, @floatFromInt(total_rows - win.last)) },
        });
        sp.deinit();
    }

    // ── Infinite scroll: a status row at the grid's tail. When it scrolls into
    // view (viewport bottom within one viewport-height of content end) we kick
    // the next-page appender. The row also doubles as a tap-to-load affordance.
    if (more_available and visible_count > 0 and visible_count < MAX_SEARCH_RESULTS) {
        const busy = loading_more.load(.acquire);
        const lbl = if (busy) "Loading more…" else "Load more";
        if (dvui.button(@src(), lbl, .{}, .{
            .id_extra = 60001,
            .expand = .horizontal,
            .color_fill = .{ .color = theme.colors.bg_elevated },
            .color_text = .{ .color = theme.colors.accent },
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 8, .y = 12, .w = 8, .h = 12 },
            .margin = .{ .x = 3, .y = 8, .w = 3, .h = 12 },
            .gravity_x = 0.5,
        })) {
            loadMoreResults();
        }

        // Auto-trigger when the user scrolls near the bottom (within 1.5 view-
        // ports of the content end), so it feels infinite without a click.
        const si = scroll.si;
        const max_scroll = si.scrollMax(.vertical);
        if (max_scroll > 0 and si.viewport.y >= max_scroll - si.viewport.h * 1.5) {
            loadMoreResults();
        }
    } else if (!more_available and visible_count > RESULTS_PER_PAGE) {
        _ = dvui.label(@src(), "— end of results —", .{}, .{
            .id_extra = 60002,
            .expand = .horizontal,
            .color_text = .{ .color = theme.colors.text_secondary },
            .gravity_x = 0.5,
            .margin = .{ .x = 0, .y = 8, .w = 0, .h = 12 },
        });
    }
}

/// Surface comic plugins (bundled + user) as non-interactive badge chips so the
/// user can SEE which extra sources are installed. Plugins resolve issue URLs at
/// load time (tryPlugins), so they extend every source transparently — there's
/// no per-plugin search index to query, hence read-only badges.
fn renderPluginSourceBadges() void {
    var shown: usize = 0;
    showPluginBadgesInDir("plugins", &shown);
    var __cfg_buf_1: [512]u8 = undefined;
    const home = @import("../core/paths.zig").configDir(&__cfg_buf_1);
    var dir_buf: [256]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/plugins/comics", .{home}) catch return;
    showPluginBadgesInDir(dir_path, &shown);
}

fn showPluginBadgesInDir(dir_path: []const u8, shown: *usize) void {
    var dir = @import("../core/io_global.zig").cwdOpenDir(dir_path, .{ .iterate = true }) catch return;
    defer dir.close(@import("../core/io_global.zig").io());
    var iter = dir.iterate();
    while (iter.next(@import("../core/io_global.zig").io()) catch null) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.name;
        const stem: []const u8 = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| blk: {
            const ext = name[dot..];
            if (!std.mem.eql(u8, ext, ".lua") and !std.mem.eql(u8, ext, ".py") and !std.mem.eql(u8, ext, ".sh")) continue;
            break :blk name[0..dot];
        } else continue;
        if (shown.* >= 6 or stem.len == 0) return; // bound the chip row
        var lbl_buf: [80]u8 = undefined;
        const lbl = std.fmt.bufPrint(&lbl_buf, "{s}", .{safeUtf8(stem)}) catch continue;
        _ = dvui.label(@src(), "{s}", .{lbl}, .{
            .id_extra = shown.* + 73000,
            .color_text = .{ .color = theme.colors.text_secondary },
            .color_fill = .{ .color = theme.colors.bg_elevated },
            .background = true,
            .corners = theme.dims.rad_md,
            .padding = .{ .x = 8, .y = 3, .w = 8, .h = 3 },
            .margin = .{ .x = 2, .y = 0, .w = 2, .h = 0 },
            .gravity_y = 0.5,
        });
        shown.* += 1;
    }
}

/// A toolbar quick-link chip that loads a known issue directly.
// `path` is a source-relative slug (e.g. "/invincible-001/"); the host comes from
// the installed "readallcomics" plugin. No plugin → no popular chips.
fn renderChip(label: []const u8, id: usize, path: []const u8) void {
    const base = @import("../core/source_config.zig").get("readallcomics", "base") orelse return;
    if (browse_filters.item(@src(), .{ .id = id + 70000, .label = label, .presentation = .label })) {
        var url_buf: [320]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "{s}{s}", .{ base, path }) catch return;
        loadComic(url);
    }
}

/// One discovery card through the shared media card: cover art (or a book
/// placeholder) + title, clickable to load the issue. Hover reveals the full
/// title over a dimmed scrim.
fn renderCoverCard(idx: usize, cw: f32) void {
    const identity = ownedSearchRow(idx) orelse return;
    search_rows_mutex.lock();
    const cover_failed = sr_cover_failed[idx];
    search_rows_mutex.unlock();
    var title_buf: [256]u8 = undefined;
    const title = @import("../core/text.zig").safeUtf8Buf(identity.title[0..identity.title_len], &title_buf);

    // min == max height → uniform row pitch, which the grid's virtualization
    // spacer math depends on (row_h = media_card.rowPitch(cw, .poster, CARD_FOOTER)).
    var card = media_card.begin(@src(), .{ .id = idx, .width = cw, .aspect = .poster, .footer = CARD_FOOTER });
    defer card.end();

    // Transfer the worker-owned pixels under the mutex. GPU work is UI-only
    // and outside the publication lock.
    if (sr_cover_tex[idx] == null) {
        search_rows_mutex.lock();
        const pixels = sr_cover_pixels[idx];
        const width = sr_cover_w[idx];
        const height = sr_cover_h[idx];
        sr_cover_pixels[idx] = null;
        cover_pixel_hash[idx] = 0;
        search_rows_mutex.unlock();
        if (pixels) |px| {
            const np: usize = @as(usize, width) * @as(usize, height);
            const pma: []dvui.Color.PMA = @as([*]dvui.Color.PMA, @ptrCast(@alignCast(px.ptr)))[0..np];
            sr_cover_tex[idx] = dvui.textureCreate(pma, .{ .width = width, .height = height, .format = .rgba_32, .interpolation = .linear, .wrap_u = .clamp, .wrap_v = .clamp }) catch null;
            alloc.free(px);
        }
    }

    // Lazy-trigger fetch; meanwhile show a skeleton. Skip a slot whose cover
    // already failed (404/undecodable) so it can't re-spawn a curl worker
    // every frame.
    if (sr_cover_tex[idx] == null and identity.cover_len > 0 and !cover_failed) fetchCover(idx);
    media_card.art(sr_cover_tex[idx], .{
        .loading = identity.cover_len > 0 and !cover_failed,
        .placeholder = icons.tvg.lucide.@"book-open",
    });
    // Placeholder cards still show the title inside the cover area.
    if (sr_cover_tex[idx] == null and sr_cover_url_lens[idx] == 0) {
        _ = dvui.label(@src(), "{s}", .{title}, .{
            .id_extra = idx + 151,
            .expand = .horizontal,
            .gravity_y = 0.85,
            .color_text = .{ .color = theme.colors.text_secondary },
            .padding = dvui.Rect.all(6),
        });
    }

    // Hover scrim with the full (wrapping) title.
    if (card.cover.hovered()) {
        var ov = dvui.box(@src(), .{ .dir = .vertical }, .{
            .id_extra = idx + 160,
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.playerGlass(224) },
            .corners = dvui.CornerRect.all(theme.radius.lg),
            .padding = dvui.Rect.all(8),
        });
        defer ov.deinit();
        _ = dvui.label(@src(), "{s}", .{title}, .{
            .id_extra = idx + 161,
            .expand = .horizontal,
            .gravity_y = 0.5,
            .color_text = .{ .color = theme.colors.text_primary },
            .font = dvui.themeGet().font_heading,
        });
    }

    const open_cover = card.endCover();
    // Title caption below the cover (single line, ellipsized; same target).
    const open_title = media_card.title(title, CARD_FOOTER.title_lines);
    if (open_cover or open_title) {
        // Stage the card's title so the reader header has a name immediately.
        // The readallcomics path overwrites it from the issue page's <title>;
        // the MangaDex path keeps it and appends the chapter number (its JSON
        // reader chain never sees an HTML <title> to parse).
        const t = identity.title[0..identity.title_len];
        const tl = @min(t.len, state.app.comic.title.len);
        @memcpy(state.app.comic.title[0..tl], t[0..tl]);
        state.app.comic.title_len = tl;

        const issue = if (browser_lookup) |lookup| (if (lookup.generation == search_gen.load(.acquire) and comic_handoff.matches(&lookup.target, t)) lookup.target.issue else null) else null;
        loadComicIssue(identity.url[0..identity.url_len], issue);
    }
}

// ══════════════════════════════════════════════════════════
// Main Pane Content Rendering (full-area comic viewer)
// Called from ui.zig grid cell when provider == .comic_viewer
// ══════════════════════════════════════════════════════════

pub const ReaderToolbarLayout = struct {
    row: dvui.Rect.Physical = .{},
    chapter: dvui.Rect.Physical = .{},
    title: dvui.Rect.Physical = .{},
    info: dvui.Rect.Physical = .{},
    mode: dvui.Rect.Physical = .{},
    rtl: dvui.Rect.Physical = .{},
    zoom_out: dvui.Rect.Physical = .{},
    zoom_in: dvui.Rect.Physical = .{},
    previous: dvui.Rect.Physical = .{},
    next: dvui.Rect.Physical = .{},
    ocr: dvui.Rect.Physical = .{},
    narration: dvui.Rect.Physical = .{},
    more: dvui.Rect.Physical = .{},
    close: dvui.Rect.Physical = .{},
};
pub var reader_toolbar_for_test: ReaderToolbarLayout = .{};
test "Native Browse comic reader toolbar stays on one row and keeps navigation reachable" {
    const comic = &state.app.comic;
    const saved = .{ .title = comic.title, .title_len = comic.title_len, .url = comic.url_buf, .url_len = comic.url_len, .prev_len = comic.prev_url_len, .next_len = comic.next_url_len, .page = comic.current_page, .count = comic.page_count, .progress = comic.dl_progress.load(.acquire), .mode = comic.view_mode, .jump = comic.scroll_to_page, .picker = md_chapter_picker };
    defer {
        comic.title = saved.title;
        comic.title_len = saved.title_len;
        comic.url_buf = saved.url;
        comic.url_len = saved.url_len;
        comic.prev_url_len = saved.prev_len;
        comic.next_url_len = saved.next_len;
        comic.current_page = saved.page;
        comic.page_count = saved.count;
        comic.dl_progress.store(saved.progress, .release);
        comic.view_mode = saved.mode;
        comic.scroll_to_page = saved.jump;
        md_chapter_picker = saved.picker;
    }
    const Fixture = struct {
        fn frame(window: *dvui.Window, index: usize, click: ?dvui.Rect.Physical) !void {
            try window.begin(@as(i128, @intCast(index + 1)) * 16_666_667);
            errdefer _ = window.end(.{}) catch null;
            components.beginFrame();
            theme.setTheme();
            if (click) |bounds| {
                _ = try window.addEventMouseMotion(.{ .pt = bounds.center() });
                _ = try window.addEventMouseButton(.left, .press);
                _ = try window.addEventMouseButton(.left, .release);
            }
            var root = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
            renderReaderToolbar();
            root.deinit();
            _ = try window.end(.{});
        }
        fn readerFrame(window: *dvui.Window, index: usize) !void {
            try window.begin(@as(i128, @intCast(index + 1)) * 16_666_667);
            errdefer _ = window.end(.{}) catch null;
            components.beginFrame();
            theme.setTheme();
            var root = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
            renderPaneContent(0);
            root.deinit();
            _ = try window.end(.{});
        }
    };
    theme.markUiThread();
    const title = "The Mighty Thor (2015) #1 — A very long chapter title with 日本語 and extra words that must never force the controls into another row";
    @memcpy(comic.title[0..title.len], title);
    comic.title_len = title.len;
    const route = "mangadex:801513ba-a712-498c-8f57-cae55b38cc92";
    @memcpy(comic.url_buf[0..route.len], route);
    comic.url_len = route.len;
    comic.prev_url_len = 1;
    comic.next_url_len = 1;
    comic.page_count = 34;
    comic.dl_progress.store(34, .release);
    for ([_]f32{ 1280, 800, 480, 375, 320, 240 }) |width| {
        comic.current_page = 3;
        comic.view_mode = .scroll;
        comic.scroll_to_page = false;
        md_chapter_picker = false;
        var backend = try dvui.backend.initWindow(.{ .io = io_global.io(), .org = "debpalash", .app = "Opal-comic-toolbar", .persist_window_geometry = false, .size = .{ .w = width, .h = 600 }, .vsync = false, .title = "Opal comic toolbar regression", .hidden = true });
        defer backend.deinit();
        var window = try dvui.Window.init(@src(), alloc, backend.backend(), .{});
        defer window.deinit();
        for (0..8) |i| try Fixture.frame(&window, i, null);
        const layout = reader_toolbar_for_test;
        const scale = backend.pixelSize().w / width;
        if (layout.chapter.w == 0 or layout.close.w == 0 or (width < 480 and layout.more.w == 0)) std.debug.print("Comic toolbar width={d}: {any}\n", .{ width, layout });
        try std.testing.expect(layout.row.h <= 36 * scale);
        for ([_]dvui.Rect.Physical{ layout.chapter, layout.info, layout.mode, layout.previous, layout.next, layout.close, if (width < 480) layout.more else layout.ocr, if (width < 480) layout.more else layout.narration }) |r| {
            try std.testing.expect(r.w > 0 and r.h > 0);
            try std.testing.expectApproxEqAbs(layout.mode.center().y, r.center().y, 1);
            try std.testing.expect(r.x >= layout.row.x);
            try std.testing.expect(r.x + r.w <= layout.row.x + layout.row.w + 1);
        }
        try std.testing.expect(layout.title.x + layout.title.w <= layout.info.x + 1);
        try Fixture.frame(&window, 8, layout.next);
        try std.testing.expectEqual(@as(usize, 4), comic.current_page);
        try Fixture.frame(&window, 9, reader_toolbar_for_test.mode);
        try std.testing.expect(comic.view_mode == .single_page);
        try Fixture.frame(&window, 10, reader_toolbar_for_test.chapter);
        try std.testing.expect(md_chapter_picker);
        md_chapter_picker = false;
        comic.view_mode = .scroll;
        comic.current_page = 20;
        comic.scroll_to_page = true;
        for (11..19) |i| try Fixture.readerFrame(&window, i);
        try std.testing.expectEqual(.scroll, comic.view_mode);
        try std.testing.expectEqual(@as(usize, 20), comic.current_page);
    }
}
fn readerButton(src: std.builtin.SourceLocation, icon: []const u8, label: []const u8, enabled: bool, active: bool, danger: bool, bounds: *dvui.Rect.Physical) bool {
    var data: dvui.WidgetData = undefined;
    const style: dvui.Options = .{ .data_out = &data, .min_size_content = .{ .w = 16, .h = 16 }, .padding = dvui.Rect.all(4), .margin = dvui.Rect.all(1), .gravity_y = 0.5, .corners = theme.dims.rad_sm, .color_fill = .{ .color = if (active) theme.colors.accent else theme.transparent }, .color_fill_hover = .{ .color = theme.colors.bg_hover }, .color_text = .{ .color = if (!enabled) theme.colors.text_tertiary else if (danger) theme.colors.danger else if (active) theme.colors.text_on_accent else theme.colors.text_primary } };
    const clicked = if (enabled) dvui.buttonIcon(src, label, icon, .{}, .{}, style) else disabled: {
        dvui.icon(src, label, icon, .{}, style);
        break :disabled false;
    };
    bounds.* = data.borderRectScale().r;
    reader_components.tip(src, data, label);
    return clicked;
}
fn readerMenuItem(src: std.builtin.SourceLocation, label: []const u8) bool {
    return dvui.menuItemLabel(src, label, .{}, .{ .expand = .horizontal, .color_fill = .{ .color = theme.colors.bg_surface }, .color_fill_hover = .{ .color = theme.colors.bg_hover }, .color_text = .{ .color = theme.colors.text_primary } }) != null;
}
/// One stable-height strip. Long titles scroll within the remaining width;
/// narrow panes keep secondary actions in a menu instead of adding rows.
pub fn renderReaderToolbar() void {
    const comic = &state.app.comic;
    var layout: ReaderToolbarLayout = .{};
    const available = dvui.parentGet().data().contentRect().w;
    const compact = available < 480;
    const chapters = western.pure.splitRoute(comic.url_buf[0..comic.url_len]) != null or pure.mangaIdFromRoute(comic.url_buf[0..comic.url_len]) != null;
    var info_buffer: [64]u8 = undefined;
    const paged = comic.view_mode != .scroll;
    const first = if (paged) comic.current_page + 1 else comic.dl_progress.load(.acquire);
    const info = std.fmt.bufPrint(&info_buffer, "{d}/{d}{s}", .{ first, comic.page_count, if (compact or paged) "" else " loaded" }) catch "";
    const info_font = dvui.themeGet().font_body.withSize(theme.font_size.small);
    const button_count: usize = 4 + @as(usize, @intFromBool(chapters)) + (if (compact) @as(usize, 1) else 5 + @as(usize, @intFromBool(comic.prev_url_len > 0)) + @as(usize, @intFromBool(comic.next_url_len > 0)));
    const title_width = @max(0, available - @as(f32, @floatFromInt(button_count)) * 26 - info_font.textSize(info).w - 16);
    var spare: dvui.Rect.Physical = .{};
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .background = true, .color_fill = .{ .color = theme.colors.bg_surface }, .padding = .{ .x = 4, .y = 2, .w = 4, .h = 2 } });
    if (chapters and readerButton(@src(), icons.tvg.lucide.list, if (md_chapter_picker) "Hide chapters" else "Choose chapter", true, md_chapter_picker, false, &layout.chapter)) md_chapter_picker = !md_chapter_picker;
    if (!compact and comic.prev_url_len > 0 and readerButton(@src(), icons.tvg.lucide.@"chevrons-left", "Previous issue", true, false, false, &spare)) loadComic(comic.prev_url[0..comic.prev_url_len]);
    var title = dvui.scrollArea(@src(), .{ .horizontal = .auto, .horizontal_bar = .hide, .vertical = .none }, .{ .min_size_content = .{ .w = title_width, .h = 24 }, .max_size_content = .{ .w = title_width, .h = 24 }, .gravity_y = 0.5 });
    const text = safeUtf8(comic.title[0..comic.title_len]);
    _ = dvui.label(@src(), "{s}", .{text}, .{ .color_text = .{ .color = theme.colors.text_primary }, .padding = .{ .x = 6, .y = 2, .w = 6, .h = 2 } });
    layout.title = title.data().borderRectScale().r;
    reader_components.tip(@src(), title.data().*, text);
    title.deinit();
    var info_data: dvui.WidgetData = undefined;
    _ = dvui.label(@src(), "{s}", .{info}, .{ .data_out = &info_data, .font = dvui.themeGet().font_body.withSize(theme.font_size.small), .color_text = .{ .color = theme.colors.text_secondary }, .gravity_y = 0.5, .padding = .{ .x = 4, .w = 4 } });
    layout.info = info_data.borderRectScale().r;
    const mode_icon = switch (comic.view_mode) {
        .scroll => icons.tvg.lucide.@"scroll-text",
        .single_page => icons.tvg.lucide.@"rectangle-vertical",
        .spread => icons.tvg.lucide.@"columns-2",
    };
    const mode_label = switch (comic.view_mode) {
        .scroll => "Reading mode: scroll (switch to single page)",
        .single_page => "Reading mode: single page (switch to two-page spread)",
        .spread => "Reading mode: two-page spread (switch to scroll)",
    };
    if (readerButton(@src(), mode_icon, mode_label, true, false, false, &layout.mode)) {
        comic.view_mode = reader_pure.nextMode(comic.view_mode);
        comic.scroll_to_page = true;
    }
    if (!compact) {
        if (readerButton(@src(), icons.tvg.lucide.@"arrow-right-left", if (comic.rtl) "Right-to-left reading (switch to left-to-right)" else "Left-to-right reading (switch to right-to-left)", true, comic.rtl, false, &layout.rtl)) comic.rtl = !comic.rtl;
        if (readerButton(@src(), icons.tvg.lucide.@"zoom-out", "Zoom out", comic.zoom > reader_pure.ZOOM_MIN, false, false, &layout.zoom_out)) comic.zoom = reader_pure.zoomOut(comic.zoom);
        if (readerButton(@src(), icons.tvg.lucide.@"zoom-in", "Zoom in", comic.zoom < reader_pure.ZOOM_MAX, false, false, &layout.zoom_in)) comic.zoom = reader_pure.zoomIn(comic.zoom);
    }
    // The left / right chevrons follow the page layout, like the arrow keys.
    const left_dir = reader_pure.keyDirection(.left, comic.rtl);
    const right_dir = reader_pure.keyDirection(.right, comic.rtl);
    const left_target = reader_pure.stepPage(comic.view_mode, comic.current_page, comic.page_count, left_dir);
    const right_target = reader_pure.stepPage(comic.view_mode, comic.current_page, comic.page_count, right_dir);
    if (readerButton(@src(), icons.tvg.lucide.@"chevron-left", if (left_dir == .previous) "Previous page" else "Next page", left_target != null, false, false, &layout.previous)) _ = turnPage(left_dir);
    if (readerButton(@src(), icons.tvg.lucide.@"chevron-right", if (right_dir == .next) "Next page" else "Previous page", right_target != null, false, false, &layout.next)) _ = turnPage(right_dir);
    if (!compact) {
        if (comic.next_url_len > 0 and readerButton(@src(), icons.tvg.lucide.@"chevrons-right", "Next issue", true, false, false, &spare)) loadComic(comic.next_url[0..comic.next_url_len]);
        if (readerButton(@src(), icons.tvg.lucide.@"scan-text", "Read text from page", true, comic.show_ocr_overlay, false, &layout.ocr)) ocrCurrentPage();
        if (readerButton(@src(), if (comic.narrating) icons.tvg.lucide.@"circle-stop" else icons.tvg.lucide.@"volume-2", "Toggle narration", true, comic.narrating, false, &layout.narration)) toggleNarration();
    } else {
        var more = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
        var menu = dvui.menu(@src(), .horizontal, .{ .background = false, .color_fill = .{ .color = theme.transparent }, .padding = dvui.Rect.all(0), .margin = dvui.Rect.all(1) });
        if (dvui.menuItemIcon(@src(), "More reader controls", icons.tvg.lucide.@"ellipsis-vertical", .{ .submenu = true }, .{ .min_size_content = .{ .w = 16, .h = 16 }, .padding = dvui.Rect.all(4), .color_fill = .{ .color = theme.transparent }, .color_text = .{ .color = theme.colors.text_primary } })) |anchor| {
            var popup = dvui.floatingMenu(@src(), .{ .from = anchor }, .{});
            defer popup.deinit();
            var items = dvui.menu(@src(), .vertical, .{ .background = true, .color_fill = .{ .color = theme.colors.bg_surface }, .border = dvui.Rect.all(1), .color_border = .{ .color = theme.colors.border_subtle } });
            defer items.deinit();
            if (comic.prev_url_len > 0 and readerMenuItem(@src(), "Previous issue")) loadComic(comic.prev_url[0..comic.prev_url_len]);
            if (comic.next_url_len > 0 and readerMenuItem(@src(), "Next issue")) loadComic(comic.next_url[0..comic.next_url_len]);
            if (readerMenuItem(@src(), if (comic.rtl) "Read left to right" else "Read right to left")) comic.rtl = !comic.rtl;
            if (readerMenuItem(@src(), "Zoom in")) comic.zoom = reader_pure.zoomIn(comic.zoom);
            if (readerMenuItem(@src(), "Zoom out")) comic.zoom = reader_pure.zoomOut(comic.zoom);
            if (readerMenuItem(@src(), "Reset zoom")) comic.zoom = 1.0;
            if (readerMenuItem(@src(), "Read text from page")) ocrCurrentPage();
            if (readerMenuItem(@src(), if (comic.narrating) "Stop narration" else "Start narration")) toggleNarration();
        }
        menu.deinit();
        layout.more = more.data().borderRectScale().r;
        more.deinit();
    }
    if (readerButton(@src(), icons.tvg.lucide.x, "Close reader", true, false, true, &layout.close)) closeComic();
    layout.row = row.data().borderRectScale().r;
    row.deinit();
    if (@import("builtin").is_test) reader_toolbar_for_test = layout;
}

pub fn renderPaneContent(pane_idx: usize) void {
    _ = pane_idx;
    drainDecodedPages();

    if (state.app.comic.is_loading.load(.acquire)) {
        // Show download progress
        var prog_buf: [64]u8 = undefined;
        const prog_str = @import("opal-fmt").bufPrintZ(&prog_buf, "Loading comic... {d}/{d} pages", .{
            state.app.comic.dl_progress.load(.acquire), state.app.comic.page_count,
        }) catch "Loading...";
        _ = dvui.label(@src(), "{s}", .{prog_str}, .{
            .color_text = .{ .color = theme.colors.accent },
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .expand = .both,
        });
        return;
    }

    renderReaderToolbar();
    const western_reader = western.pure.splitRoute(state.app.comic.url_buf[0..state.app.comic.url_len]) != null;
    if (western_reader or pure.mangaIdFromRoute(state.app.comic.url_buf[0..state.app.comic.url_len]) != null) {
        if (md_chapter_picker) {
            var chapter_scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .h = 100 }, .max_size_content = .{ .w = std.math.floatMax(f32), .h = 180 } });
            defer chapter_scroll.deinit();
            var chapter_buttons = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal });
            defer chapter_buttons.deinit();
            var i: usize = 0;
            while (readerChapterRow(i, western_reader)) |row| : (i += 1) {
                var label_buf: [161]u8 = undefined;
                const label = @import("opal-fmt").bufPrintZ(&label_buf, "{s}", .{safeUtf8(row.title())}) catch continue;
                if (reader_components.actionButton(@src(), label, if (row.selected) .primary else .secondary, 72100 + i)) {
                    md_chapter_picker = false;
                    loadComic(row.route());
                    break;
                }
            }
        }
    }
    // ── Reader keyboard navigation (handled in-scope; input.zig untouched) ──
    // Arrows follow the page layout (reader_pure.keyDirection: in a
    // right-to-left book the left arrow turns forward); J / K are always
    // previous / next. Spread mode steps a whole spread (reader_pure.stepPage).
    for (dvui.events()) |*e| {
        if (e.handled or e.evt != .key) continue;
        const ke = e.evt.key;
        if (ke.action != .down and ke.action != .repeat) continue;
        if (ke.mod.control() or ke.mod.command() or ke.mod.alt()) continue;
        const key: reader_pure.NavKey = switch (ke.code) {
            .left => .left,
            .right => .right,
            .j => .j,
            .k => .k,
            else => continue,
        };
        if (turnPage(reader_pure.keyDirection(key, state.app.comic.rtl))) e.handled = true;
    }

    const jump_to_page = state.app.comic.scroll_to_page;
    state.app.comic.scroll_to_page = false;
    const zoom = reader_pure.clampZoom(state.app.comic.zoom);

    if (state.app.comic.view_mode != .scroll) {
        // Single page / two-page spread. Zoomed pages scroll both ways.
        var sp_scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_surface },
        });
        defer sp_scroll.deinit();

        if (jump_to_page) sp_scroll.si.scrollToOffset(.vertical, 0);

        const view = sp_scroll.data().contentRect();
        const count = state.app.comic.page_count;
        const spread_mode = state.app.comic.view_mode == .spread;
        const s: reader_pure.Spread = if (spread_mode) reader_pure.spreadAt(state.app.comic.current_page, count) else .{ .first = state.app.comic.current_page };
        if (count > 0 and s.first < count) {
            const order = reader_pure.displayOrder(s, state.app.comic.rtl);
            const slot_w = if (s.second != null) @max((view.w - 8) / 2, 10) else @max(view.w - 4, 10);
            const fit: reader_pure.Fit = if (spread_mode) .page else .width;
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5 });
            for (order) |maybe| {
                const pg = maybe orelse continue;
                renderPageImage(pg, slot_w, view.h - 4, fit, zoom);
            }
            row.deinit();
            const lo = s.first;
            const hi = s.second orelse s.first;
            enforcePageCache(lo, hi, reader_pure.NEIGHBOUR_RADIUS);
            prefetchNeighbours(lo, hi);
        }
    } else {
        // Scroll mode — all pages stacked vertically
        var scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_surface },
        });
        var jump_offset: ?f32 = null;

        // Get available width from scroll area
        const avail_w = scroll.data().contentRect().w;

        // Use actual scroll geometry, not current_page, to admit decode work.
        // Keep offscreen pages at their full aspect ratio so the entire issue
        // remains reachable and the scrollbar does not collapse behind us.
        var page_top: f32 = 0;
        const selected_page = state.app.comic.current_page;
        var on_screen_lo: usize = std.math.maxInt(usize);
        var on_screen_hi: usize = 0;
        for (0..state.app.comic.page_count) |pg| {
            const width = @max(avail_w - 4, 10) * zoom;
            const source_width = state.app.comic.page_widths[pg];
            const source_height = state.app.comic.page_heights[pg];
            const height = if (source_width > 0 and source_height > 0) width * @as(f32, @floatFromInt(source_height)) / @as(f32, @floatFromInt(source_width)) else width * 1.5;
            const top = page_top;
            page_top += height + 2;
            if (jump_to_page and pg == selected_page) jump_offset = top;
            if (!jump_to_page and scroll.si.viewport.y >= top and scroll.si.viewport.y < page_top) state.app.comic.current_page = pg;
            if (top + height >= scroll.si.viewport.y and top <= scroll.si.viewport.y + scroll.si.viewport.h) {
                on_screen_lo = @min(on_screen_lo, pg);
                on_screen_hi = @max(on_screen_hi, pg);
            }
            var page_box = dvui.box(@src(), .{ .dir = .vertical }, .{
                .id_extra = pg,
                .gravity_x = 0.5,
                .padding = .{ .x = 0, .y = 1, .w = 0, .h = 1 },
            });
            defer page_box.deinit();

            if (!pure.readerPageVisible(top, height, scroll.si.viewport.y, scroll.si.viewport.h)) {
                if (state.app.comic.page_textures[pg]) |texture| {
                    dvui.textureDestroyLater(texture);
                    state.app.comic.page_textures[pg] = null;
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = width, .h = height } });
                continue;
            }

            renderPageImage(pg, width, 0, .width, 1.0);
        }
        // Scroll bounds are only final after layout is committed.
        const scroll_info = scroll.si;
        scroll.deinit();
        if (jump_offset) |offset| scroll_info.scrollToOffset(.vertical, offset);
        // Offscreen pages already freed above; the byte budget still caps a
        // tall viewport full of huge strips (never evicting what is on screen).
        if (on_screen_lo <= on_screen_hi) enforcePageCache(on_screen_lo, on_screen_hi, state.app.comic.page_count);
    }

    // ═══════════════════════════════════════════════════════
    // OCR Text Overlay (shows extracted text at bottom)
    // ═══════════════════════════════════════════════════════
    if (state.app.comic.show_ocr_overlay) {
        const pg = state.app.comic.current_page;
        if (pg < 128 and state.app.comic.ocr_done[pg]) {
            const text_len = state.app.comic.ocr_lens[pg];
            var ocr_panel = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .background = true,
                .color_fill = .{ .color = theme.playerGlass(230) },
                .color_border = .{ .color = theme.colors.accent },
                .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 },
                .padding = .{ .x = 10, .y = 6, .w = 10, .h = 6 },
                .max_size_content = .{ .w = 0, .h = 120 },
            });
            defer ocr_panel.deinit();

            var ocr_scroll = dvui.scrollArea(@src(), .{}, .{
                .expand = .both,
                // background=false: don't paint the scrollArea's default (light)
                // fill over the dark OCR panel above (color_fill 10,10,14). Same
                // theme-respect fix as the dev-log scroll area.
                .background = false,
            });
            defer ocr_scroll.deinit();

            if (text_len > 0) {
                // OCR output is raw PP-OCR bytes (and @min-truncated to 4095,
                // which can cut a codepoint) — invalid UTF-8 drawn to dvui panics
                // the whole app. Snapshot+validate a copy (worker rewrites this
                // buffer mid-frame, so safeUtf8Buf, not plain safeUtf8).
                var ocr_safe_buf: [4096]u8 = undefined;
                const ocr_safe = @import("../core/text.zig").safeUtf8Buf(state.app.comic.ocr_texts[pg][0..text_len], &ocr_safe_buf);
                _ = dvui.label(@src(), "{s}", .{ocr_safe}, .{
                    .id_extra = 30000,
                    .color_text = .{ .color = theme.colors.text_primary },
                });
            } else {
                _ = dvui.label(@src(), "No text detected on this page", .{}, .{
                    .id_extra = 30001,
                    .color_text = .{ .color = theme.colors.text_secondary },
                });
            }
        } else if (pg < 128 and !state.app.comic.ocr_done[pg]) {
            _ = dvui.label(@src(), "Running OCR…", .{}, .{
                .id_extra = 30002,
                .color_text = .{ .color = theme.colors.accent },
                .padding = .{ .x = 10, .y = 4, .w = 0, .h = 4 },
            });
        }
    }

    // Narration indicator
    if (state.app.comic.narrating) {
        _ = dvui.label(@src(), "Narrating…", .{}, .{
            .id_extra = 30010,
            .color_text = .{ .color = theme.colors.accent },
            .padding = .{ .x = 10, .y = 3, .w = 0, .h = 3 },
            .background = true,
            .color_fill = .{ .color = theme.playerGlass(200) },
        });
    }
}

/// Decode a single page from JPEG bytes → dvui.Texture (if not already done)
// Compressed bytes remain in state for HTTP/OCR. Decode jobs own independent
// copies, so issue replacement can free the original without waiting for stb.
// Reservations include both running workers and ready RGBA buffers: at most
// two page decodes/results (2 x the existing 128MiB image budget) can coexist.
const page_image_decode = @import("../core/image_decode.zig");
const DecodedPage = struct { generation: u32, image: page_image_decode.DecodedRgba };
var page_decode_mutex: @import("../core/sync.zig").Mutex = .{};
var page_decode_ready: [128]?DecodedPage = @as([128]?DecodedPage, @splat(null));
var page_decode_busy: [128]bool = @as([128]bool, @splat(false));
var page_decode_failed: [128]bool = @as([128]bool, @splat(false));
/// Pages whose download finished without bytes (404, non-image, timeout).
var page_missing: [128]bool = @as([128]bool, @splat(false));
var page_decode_outstanding: usize = 0;

fn releaseDecodeReservation(pg: usize, generation: u32) void {
    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    if (generation == state.app.comic.dl_gen.load(.acquire)) page_decode_busy[pg] = false;
    std.debug.assert(page_decode_outstanding > 0);
    page_decode_outstanding -= 1;
}

fn decodePageWorker(pg: usize, generation: u32, raw: []u8) void {
    defer alloc.free(raw);
    var published = false;
    // Event-driven windows may otherwise sleep after drawing a static loading
    // placeholder. refresh(window) is the thread-safe wake path used by posters.
    defer {
        if (published and !workers.isQuitting()) {
            if (state.app.dvui_win) |window| dvui.refresh(window, @src(), null);
        }
    }
    var decoded: ?page_image_decode.DecodedRgba = null;
    defer if (decoded) |image| image.deinit();
    if (generation == state.app.comic.dl_gen.load(.acquire) and !workers.isQuitting()) decoded = page_image_decode.comicPage(raw);
    if (decoded) |*image| downscaleHugePage(image);

    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    if (pure.pageDecodeCanPublish(generation, state.app.comic.dl_gen.load(.acquire), page_decode_busy[pg], workers.isQuitting())) {
        page_decode_busy[pg] = false;
        published = true;
        if (decoded) |image| {
            page_decode_ready[pg] = .{ .generation = generation, .image = image };
            decoded = null; // ownership transferred to the owner-loop drain
            return;
        }
        page_decode_failed[pg] = true;
    }
    // Running reservations survive a reset until their worker actually exits.
    // This bounds memory even when repeatedly switching issues during decoding.
    std.debug.assert(page_decode_outstanding > 0);
    page_decode_outstanding -= 1;
}

/// GPU creation and destruction stay on the owner thread. Drain all completed
/// slots, including pages scrolled off-screen, so they cannot starve admission.
fn drainDecodedPages() void {
    for (0..page_decode_ready.len) |pg| {
        page_decode_mutex.lock();
        const ready = page_decode_ready[pg];
        if (ready != null) {
            page_decode_ready[pg] = null;
            std.debug.assert(page_decode_outstanding > 0);
            page_decode_outstanding -= 1;
        }
        page_decode_mutex.unlock();
        const page = ready orelse continue;
        defer page.image.deinit();
        if (page.generation != state.app.comic.dl_gen.load(.acquire) or workers.isQuitting()) continue;
        if (state.app.comic.page_textures[pg] != null) continue;
        const width: u32 = @intCast(page.image.width);
        const height: u32 = @intCast(page.image.height);
        const pixels: [*]const dvui.Color.PMA = @ptrCast(@alignCast(page.image.pixels));
        if (dvui.textureCreate(pixels[0 .. @as(usize, width) * height], .{ .width = width, .height = height, .format = .rgba_32, .interpolation = .linear, .wrap_u = .clamp, .wrap_v = .clamp })) |texture| {
            state.app.comic.page_textures[pg] = texture;
            state.app.comic.page_widths[pg] = width;
            state.app.comic.page_heights[pg] = height;
        } else |_| {
            page_decode_mutex.lock();
            page_decode_failed[pg] = true;
            page_decode_mutex.unlock();
        }
    }
}

fn resetPageDecodes() void {
    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    for (&page_decode_ready) |*ready| {
        if (ready.*) |page| {
            page.image.deinit();
            std.debug.assert(page_decode_outstanding > 0);
            page_decode_outstanding -= 1;
        }
        ready.* = null;
    }
    @memset(&page_decode_busy, false);
    @memset(&page_decode_failed, false);
    @memset(&page_missing, false);
}

/// Shrink a page past the texture edge / byte caps in place (integer box
/// filter, reader_pure) before it is published for upload. Runs on the decode
/// worker, so a 30000 px webtoon strip never reaches the GPU at full size.
fn downscaleHugePage(image: *page_image_decode.DecodedRgba) void {
    if (image.width <= 0 or image.height <= 0) return;
    const w: u32 = @intCast(image.width);
    const h: u32 = @intCast(image.height);
    const factor = reader_pure.downscaleFactor(w, h, reader_pure.MAX_TEXTURE_EDGE, reader_pure.MAX_TEXTURE_BYTES);
    if (factor <= 1) return;
    const d = reader_pure.boxDownscaleInPlace(image.pixels[0..image.rgba_len], w, h, factor);
    image.width = @intCast(d.w);
    image.height = @intCast(d.h);
    image.rgba_len = @as(usize, d.w) * d.h * 4;
}

/// A page that can never decode (corrupt archive entry): placeholder, no retry.
fn markPageFailed(pg: usize, generation: u32) void {
    if (pg >= page_decode_failed.len) return;
    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    if (generation == state.app.comic.dl_gen.load(.acquire)) page_decode_failed[pg] = true;
}

/// After a download pass, flag staged pages that never arrived so the reader
/// says "missing" instead of "downloading..." forever.
fn markMissingPages(generation: u32) void {
    const n = @min(state.app.comic.page_count, page_missing.len);
    for (0..n) |pg| {
        if (state.app.comic.page_url_lens[pg] == 0 or pageReady(pg)) continue;
        page_decode_mutex.lock();
        if (generation == state.app.comic.dl_gen.load(.acquire)) page_missing[pg] = true;
        page_decode_mutex.unlock();
    }
}

/// Step one page (or spread) in reading order. True when the page changed.
pub fn turnPage(dir: reader_pure.Direction) bool {
    const cm = &state.app.comic;
    const target = reader_pure.stepPage(cm.view_mode, cm.current_page, cm.page_count, dir) orelse return false;
    cm.current_page = target;
    cm.scroll_to_page = true;
    return true;
}

/// Draw one page (decoded texture or a placeholder) sized by reader_pure.
fn renderPageImage(pg: usize, box_w: f32, box_h: f32, fit: reader_pure.Fit, zoom: f32) void {
    decodePageTexture(pg);
    if (state.app.comic.page_textures[pg]) |tex| {
        const size = reader_pure.displaySize(state.app.comic.page_widths[pg], state.app.comic.page_heights[pg], box_w, box_h, fit, zoom);
        _ = dvui.image(@src(), .{ .source = .{ .texture = tex } }, .{
            .id_extra = pg + 10000,
            .min_size_content = .{ .w = size.w, .h = size.h },
            .gravity_x = 0.5,
            .gravity_y = 0.0,
        });
    } else {
        renderPagePlaceholder(pg, box_w);
    }
}

fn residentBytes(out: *[128]u64) u64 {
    var total: u64 = 0;
    for (out, 0..) |*b, i| {
        b.* = if (state.app.comic.page_textures[i] != null) reader_pure.textureBytes(state.app.comic.page_widths[i], state.app.comic.page_heights[i]) else 0;
        total +|= b.*;
    }
    return total;
}

/// Free decoded pages outside the neighbour window / over the byte budget
/// (reader_pure.pickEviction). On-screen pages are never evicted. Sizes stay
/// in page_widths/heights so layout does not jump; bytes stay for re-decode.
fn enforcePageCache(visible_lo: usize, visible_hi: usize, radius: usize) void {
    var resident: [128]u64 = undefined;
    _ = residentBytes(&resident);
    while (reader_pure.pickEviction(&resident, visible_lo, visible_hi, radius, reader_pure.TEXTURE_BUDGET_BYTES)) |victim| {
        if (state.app.comic.page_textures[victim]) |texture| dvui.textureDestroyLater(texture);
        state.app.comic.page_textures[victim] = null;
        resident[victim] = 0;
    }
}

/// Decode the next / previous pages ahead of a page turn while the budget
/// has room. The decode worker limit still bounds concurrent work.
fn prefetchNeighbours(lo: usize, hi: usize) void {
    var resident: [128]u64 = undefined;
    const total = residentBytes(&resident);
    const count = @min(state.app.comic.page_count, resident.len);
    var d: usize = 1;
    while (d <= reader_pure.NEIGHBOUR_RADIUS) : (d += 1) {
        if (hi + d < count and reader_pure.prefetchAllowed(hi + d, lo, hi, reader_pure.NEIGHBOUR_RADIUS, total, reader_pure.TEXTURE_BUDGET_BYTES)) decodePageTexture(hi + d);
        if (lo >= d and reader_pure.prefetchAllowed(lo - d, lo, hi, reader_pure.NEIGHBOUR_RADIUS, total, reader_pure.TEXTURE_BUDGET_BYTES)) decodePageTexture(lo - d);
    }
}

fn renderPagePlaceholder(pg: usize, available_width: f32) void {
    page_decode_mutex.lock();
    const failed = page_decode_failed[pg];
    const missing = page_missing[pg];
    page_decode_mutex.unlock();
    const status = reader_pure.pageStatusLabel(reader_pure.pageStatus(pageReady(pg), failed, missing));
    var label_buf: [80]u8 = undefined;
    const label = @import("opal-fmt").bufPrintZ(&label_buf, "Page {d} {s}", .{ pg + 1, status }) catch "Preparing page…";
    const width = @max(available_width - 4, 10);
    var placeholder = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = pg + 12000,
        .min_size_content = .{ .w = width, .h = width * 1.5 },
        .background = true,
        .color_fill = .{ .color = theme.colors.bg_surface },
    });
    defer placeholder.deinit();
    _ = dvui.label(@src(), "{s}", .{label}, .{
        .id_extra = pg + 11000,
        .color_text = .{ .color = theme.colors.text_secondary },
        .gravity_x = 0.5,
        .gravity_y = 0.5,
    });
}

fn decodePageTexture(pg: usize) void {
    if (pg >= page_decode_ready.len) return;
    // This path only schedules CPU work. No stb image parsing/decoding occurs
    // during a frame; the owner loop uploads at most two completed buffers.
    const available = pageReady(pg);
    const generation = state.app.comic.dl_gen.load(.acquire);
    page_decode_mutex.lock();
    const action = pure.pageDecodeAction(available, state.app.comic.page_textures[pg] != null, page_decode_failed[pg], page_decode_busy[pg], page_decode_ready[pg] != null, page_decode_outstanding);
    if (action == .worker_decode) {
        page_decode_busy[pg] = true;
        page_decode_outstanding += 1;
    }
    page_decode_mutex.unlock();
    if (action != .worker_decode) return;
    const raw = copyPage(pg, alloc) orelse {
        releaseDecodeReservation(pg, generation);
        return;
    };
    workers.spawn(decodePageWorker, .{ pg, generation, raw }) catch {
        alloc.free(raw);
        releaseDecodeReservation(pg, generation);
    };
}
// ══════════════════════════════════════════════════════════
// OCR + TTS Narration
// ══════════════════════════════════════════════════════════

// Native ONNX Runtime OCR via C wrapper. Gated by `-Docr=true`; empty
// namespace otherwise so the @cImport never runs and onnxruntime isn't required.
const ocr_build_options = @import("ocr_build_options");
const has_ocr = ocr_build_options.has_ocr;
const ocr_c = if (has_ocr) @import("opal-native-c") else struct {};

var ocr_initialized: bool = false;

fn ensureOcrInit() bool {
    if (!has_ocr) return false;
    if (ocr_initialized) return true;

    // Model paths: prefer PP-OCRv5 (much better accuracy), fall back to v4
    const det_path = "models/ppocr_det_v5.onnx";
    const rec_path = "models/ppocr_rec_v5.onnx";
    const dict_path = "models/en_dict_v5.txt";

    const ret = ocr_c.ocr_init(det_path, rec_path, dict_path);
    if (ret != 0) {
        logs.pushLog("error", "comics", "OCR init failed — check models/ directory", true);
        return false;
    }
    ocr_initialized = true;
    logs.pushLog("info", "comics", "OCR initialized (PP-OCRv5 ONNX)", false);
    return true;
}

/// Run OCR on a comic page using native ONNX Runtime.
/// Decodes JPEG→RGBA, passes pixels to C wrapper, caches result.
pub fn ocrPage(pg: usize) void {
    if (pg >= state.app.comic.page_count) return;
    if (state.app.comic.ocr_done[pg]) return;

    const raw = state.app.comic.page_pixels[pg] orelse return;

    if (!ensureOcrInit()) {
        state.app.comic.ocr_done[pg] = true;
        return;
    }

    // Decode JPEG to RGBA
    const decoded = @import("../core/image_decode.zig").comicPage(raw) orelse {
        state.app.comic.ocr_done[pg] = true;
        return;
    };
    defer decoded.deinit();

    // Run OCR via C wrapper (gated so the empty-struct stub built when
    // -Docr=false is never type-checked; Zig skips analysis of branches
    // under a comptime-known condition).
    if (has_ocr) {
        const result = ocr_c.ocr_recognize_rgba(
            @ptrCast(decoded.pixels),
            decoded.width,
            decoded.height,
        );

        if (result != null) {
            const text: [*:0]const u8 = result.?;
            const text_slice = std.mem.span(text);
            const trimmed = std.mem.trim(u8, text_slice, " \t\r\n");
            const len = @min(trimmed.len, 4095);
            @memcpy(state.app.comic.ocr_texts[pg][0..len], trimmed[0..len]);
            state.app.comic.ocr_lens[pg] = len;
            ocr_c.ocr_free_text(result);
        }
    }
    state.app.comic.ocr_done[pg] = true;
}

/// Toggle auto-narration mode
pub fn toggleNarration() void {
    if (state.app.comic.narrating) {
        // Stop narration
        state.app.comic.narrating = false;
        logs.pushLog("info", "comics", "Narration stopped", false);
    } else {
        // Start narration from current page
        state.app.comic.narrating = true;
        state.app.comic.narrate_page = state.app.comic.current_page;

        if (state.app.comic.narrate_thread) |t| t.join();
        state.app.comic.narrate_thread = @import("../core/workers.zig").spawnLegacy(narrationThread, .{}) catch {
            state.app.comic.narrating = false;
            logs.pushLog("error", "comics", "Failed to start narration thread", true);
            return;
        };
        logs.pushLog("info", "comics", "Narration started", false);
    }
}

/// Filter OCR text to extract only speech bubble dialogue.
/// Strips sound effects (BOOM, CRASH), page numbers, credits, watermarks.
fn filterDialogue(raw: []const u8, out: *[4096]u8) usize {
    var pos: usize = 0;

    // Process line by line
    var line_start: usize = 0;
    for (raw, 0..) |ch, i| {
        if (ch == '\n' or i == raw.len - 1) {
            const end = if (ch == '\n') i else i + 1;
            if (end > line_start) {
                const line = std.mem.trim(u8, raw[line_start..end], " \t\r\n");
                if (isDialogueLine(line)) {
                    // Append to output
                    const space_needed = line.len + 1; // +1 for space separator
                    if (pos + space_needed < 4096) {
                        if (pos > 0) {
                            out[pos] = ' ';
                            pos += 1;
                        }
                        @memcpy(out[pos .. pos + line.len], line);
                        pos += line.len;
                    }
                }
            }
            line_start = i + 1;
        }
    }

    return pos;
}

/// Determine if an OCR text line is likely speech bubble dialogue (not SFX/credits/noise).
fn isDialogueLine(line: []const u8) bool {
    if (line.len < 2) return false;

    // Skip bare numbers (page numbers)
    var all_digits = true;
    for (line) |c| {
        if (!std.ascii.isDigit(c) and c != ' ' and c != '-' and c != '.') {
            all_digits = false;
            break;
        }
    }
    if (all_digits) return false;

    // Skip website/credit markers
    const noise_markers = [_][]const u8{
        "http",      ".com",          ".net",             ".org",             "www.",
        "©",
        "copyright", "readallcomics", "readcomicsonline", "chapter",          "vol.",
        "volume",    "issue",         "next chapter",     "previous chapter", "bookmark",
        "comment",   "loading",
    };
    var lower_buf: [256]u8 = undefined;
    const lower_len = @min(line.len, 255);
    for (0..lower_len) |i| lower_buf[i] = std.ascii.toLower(line[i]);
    const lower = lower_buf[0..lower_len];

    for (noise_markers) |marker| {
        if (std.mem.indexOf(u8, lower, marker) != null) return false;
    }

    // Count properties
    var upper_count: usize = 0;
    var lower_count: usize = 0;
    var alpha_count: usize = 0;
    var word_count: usize = 1;
    var prev_space = false;

    for (line) |c| {
        if (std.ascii.isUpper(c)) {
            upper_count += 1;
            alpha_count += 1;
        } else if (std.ascii.isLower(c)) {
            lower_count += 1;
            alpha_count += 1;
        }

        if (c == ' ') {
            if (!prev_space) word_count += 1;
            prev_space = true;
        } else {
            prev_space = false;
        }
    }

    if (alpha_count == 0) return false;

    // Single-word ALL-CAPS with 2-8 chars = SFX (BOOM, CRASH, WHAM, THUD, etc.)
    if (word_count == 1 and upper_count == alpha_count and alpha_count >= 2 and alpha_count <= 10) {
        // Common SFX patterns — reject them
        const sfx_patterns = [_][]const u8{
            "BOOM",    "CRASH",  "WHAM",   "THUD",   "BANG",    "CRACK",
            "SPLASH",  "WHOOSH", "SLAM",   "SMASH",  "POW",     "ZAP",
            "THWACK",  "CLANG",  "SNAP",   "CLICK",  "THUMP",   "ROAR",
            "SCREECH", "SWOOSH", "RUMBLE", "CRUNCH", "SHATTER", "KABOOM",
            "BLAM",    "FWOOSH", "KRACK",  "SKREEE",
        };
        for (sfx_patterns) |sfx| {
            if (std.mem.eql(u8, line, sfx)) return false;
        }
        // Other all-caps single words under 5 chars are also likely SFX
        if (alpha_count <= 5) return false;
    }

    // Two-word ALL-CAPS with total < 12 chars: likely SFX too (HA HA, NO NO)
    if (word_count == 2 and upper_count == alpha_count and alpha_count < 12) {
        return false;
    }

    // Multi-word text with mixed case or longer sentences = dialogue
    // ALL-CAPS multi-word is OK if it's 3+ words (dialogue often in caps in comics)
    if (word_count >= 2 and alpha_count >= 4) return true;

    // Single word with lowercase = likely dialogue fragment
    if (lower_count > 0 and alpha_count >= 3) return true;

    return false;
}

/// Background narration: OCR current page → TTS → wait → advance → repeat
fn narrationThread() void {
    // NOTE: `narrating` is read without synchronization — the worst case is
    // one extra loop iteration before we notice cancellation.  Acceptable
    // because the thread performs no destructive writes once cancelled.
    const ai_voice = @import("ai_voice.zig");

    // Ensure TTS server is warmed up (with timeout so we don't block forever)
    ai_voice.ensureTtsServer();

    while (state.app.comic.narrating) {
        const pg = state.app.comic.narrate_page;
        if (pg >= state.app.comic.page_count) {
            // Reached end of comic
            state.app.comic.narrating = false;
            logs.pushLog("info", "comics", "Narration complete (end of issue)", false);
            break;
        }

        // Wait for page image to be downloaded
        var wait: usize = 0;
        while (state.app.comic.page_pixels[pg] == null and wait < 100 and state.app.comic.narrating) : (wait += 1) {
            @import("../core/io_global.zig").sleep(100 * std.time.ns_per_ms);
        }
        if (!state.app.comic.narrating) break;
        if (state.app.comic.page_pixels[pg] == null) {
            // Skip page if still not downloaded
            state.app.comic.narrate_page += 1;
            continue;
        }

        // Update visible page to match narration + trigger scroll
        state.app.comic.current_page = pg;
        state.app.comic.scroll_to_page = true; // Signal render loop to scroll

        // OCR the page
        ocrPage(pg);

        // Get the text and filter to dialogue only
        const text_len = state.app.comic.ocr_lens[pg];
        var had_dialogue = false;

        if (text_len > 0) {
            const text = state.app.comic.ocr_texts[pg][0..text_len];

            // Filter: extract only speech bubble dialogue, skip SFX/credits/noise
            var dialogue_buf: [4096]u8 = undefined;
            const dialogue_len = filterDialogue(text, &dialogue_buf);

            if (dialogue_len > 0) {
                had_dialogue = true;

                // Wait for any existing speech to finish
                while (ai_voice.is_speaking.load(.acquire) and state.app.comic.narrating) {
                    @import("../core/io_global.zig").sleep(50 * std.time.ns_per_ms);
                }
                if (!state.app.comic.narrating) break;

                // Speak the filtered dialogue
                ai_voice.speakResponse(dialogue_buf[0..dialogue_len]);

                // Wait for TTS to finish
                while (ai_voice.is_speaking.load(.acquire) and state.app.comic.narrating) {
                    @import("../core/io_global.zig").sleep(50 * std.time.ns_per_ms);
                }
                if (!state.app.comic.narrating) break;
            }
        }

        // Pause between pages:
        //   - Pages with dialogue: 1 second (TTS already provided viewing time)
        //   - Pages without dialogue: 3 seconds (give user time to read/view)
        const pause_iters: usize = if (had_dialogue) 10 else 30;
        var pause: usize = 0;
        while (pause < pause_iters and state.app.comic.narrating) : (pause += 1) {
            @import("../core/io_global.zig").sleep(100 * std.time.ns_per_ms);
        }

        // Advance to next page
        if (state.app.comic.narrating) {
            state.app.comic.narrate_page += 1;
        }
    }

    state.app.comic.narrating = false;
}

/// True while an ocrCurrentPage worker is running. Lets the re-trigger skip
/// without blocking the UI thread on Thread.join (OCR ML inference is ~seconds).
var ocr_busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Run OCR on current page in background (for "show text" button)
pub fn ocrCurrentPage() void {
    const pg = state.app.comic.current_page;
    if (pg >= state.app.comic.page_count) return;
    if (state.app.comic.ocr_done[pg]) {
        state.app.comic.show_ocr_overlay = !state.app.comic.show_ocr_overlay;
        return;
    }

    // Don't block the UI thread joining a still-running OCR — just skip the
    // re-trigger. (freeComicPages still joins ocr_thread for the UAF guard.)
    if (ocr_busy.load(.acquire)) return;
    // Not busy ⇒ any previous OCR thread has finished; join the handle (instant)
    // to reclaim it before overwriting.
    if (state.app.comic.ocr_thread) |t| t.join();
    state.app.comic.ocr_thread = null;
    ocr_busy.store(true, .release);
    state.app.comic.ocr_thread = @import("../core/workers.zig").spawnLegacy(struct {
        fn run(page: usize) void {
            defer ocr_busy.store(false, .release);
            ocrPage(page);
            state.app.comic.show_ocr_overlay = true;
        }
    }.run, .{pg}) catch blk: {
        ocr_busy.store(false, .release);
        break :blk null;
    };
}

// ══════════════════════════════════════════════════════════
// String search helpers
// ══════════════════════════════════════════════════════════

fn findSubstring(haystack: []const u8, needle: []const u8) ?usize {
    return std.mem.indexOf(u8, haystack, needle);
}

fn findBetween(html: []const u8, start_tag: []const u8, end_tag: []const u8) ?[]const u8 {
    const s = std.mem.indexOf(u8, html, start_tag) orelse return null;
    const content_start = s + start_tag.len;
    const e = std.mem.indexOf(u8, html[content_start..], end_tag) orelse return null;
    return html[content_start .. content_start + e];
}

fn findLinkWithText(html: []const u8, text: []const u8) ?[]const u8 {
    // Find: href="URL"...>...text...
    var pos: usize = 0;
    while (pos < html.len) {
        const text_pos = std.mem.indexOf(u8, html[pos..], text) orelse return null;
        const abs_text = pos + text_pos;

        // Look backwards for href="
        const search_start = if (abs_text > 500) abs_text - 500 else 0;
        const before = html[search_start..abs_text];

        // Find last href=" before this text
        var last_href: ?usize = null;
        var scan: usize = 0;
        while (scan < before.len) {
            if (std.mem.indexOf(u8, before[scan..], "href=\"")) |h| {
                last_href = search_start + scan + h + 6;
                scan += h + 1;
            } else break;
        }

        if (last_href) |href_start| {
            if (std.mem.indexOfScalar(u8, html[href_start..], '"')) |href_end| {
                return html[href_start .. href_start + href_end];
            }
        }

        pos = abs_text + text.len;
    }
    return null;
}

test "Browse regression comic searches retain the newest request while a worker is busy" {
    const previous_generation = search_gen.load(.acquire);
    defer {
        search_gen.store(previous_generation, .release);
        search_pending.store(false, .release);
        sr_searching_v.store(false, .release);
        pending_query_len = 0;
    }
    sr_searching_v.store(true, .release);
    searchComics("old title");
    const first = search_gen.load(.acquire);
    searchComics("new title");
    try std.testing.expect(searching());
    try std.testing.expect(search_gen.load(.acquire) != first);
    drainPendingSearch(); // busy worker must keep the queued command intact
    try std.testing.expect(search_pending.load(.acquire));
    try std.testing.expectEqualStrings("new title", pending_query[0..pending_query_len]);
}

test "Browse regression closing a comic cancels a queued open" {
    defer {
        state.app.comic.pending_load.store(false, .release);
        state.app.comic.pending_close.store(false, .release);
    }
    requestLoad("https://comic.test/old");
    requestClose();
    try std.testing.expect(!state.app.comic.pending_load.load(.acquire));
    try std.testing.expect(state.app.comic.pending_close.load(.acquire));
    requestLoad("https://comic.test/new");
    try std.testing.expect(state.app.comic.pending_load.load(.acquire));
    try std.testing.expect(!state.app.comic.pending_close.load(.acquire));
    try std.testing.expectEqualStrings("https://comic.test/new", state.app.comic.pending_load_url[0..state.app.comic.pending_load_len]);
}

test "Browse regression MangaDex receives one identifying User-Agent" {
    const io = @import("../core/io_global.zig");
    const native_http = @import("../core/http_std.zig");
    const agent = @import("../core/app_meta.zig").user_agent_with_url;
    workers.init();
    defer workers.finishShutdown();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io.io(), .{ .reuse_address = true });
    defer listener.deinit(io.io());
    const Fixture = struct {
        fn serve(server: *std.Io.net.Server) void {
            const socket = server.accept(io.io()) catch return;
            defer socket.close(io.io());
            var input: [4096]u8 = undefined;
            var reader = socket.reader(io.io(), &input);
            const line = reader.interface.takeDelimiterInclusive('\n') catch return;
            if (!std.mem.startsWith(u8, line, "GET /manga ")) return;
            var agents: usize = 0;
            var identified = false;
            while (true) {
                const header = reader.interface.takeDelimiterInclusive('\n') catch return;
                if (std.mem.eql(u8, header, "\r\n")) break;
                const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
                if (!std.ascii.eqlIgnoreCase(header[0..colon], "user-agent")) continue;
                agents += 1;
                identified = std.mem.eql(u8, std.mem.trim(u8, header[colon + 1 ..], " \t\r\n"), agent);
            }
            var output: [1024]u8 = undefined;
            var writer = socket.writer(io.io(), &output);
            writer.interface.writeAll(if (agents == 1 and identified)
                "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
            else
                "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
            writer.interface.flush() catch {};
        }
    };
    var fixture = try io.io().concurrent(Fixture.serve, .{&listener});
    defer _ = fixture.cancel(io.io());
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/manga", .{listener.socket.address.getPort()});
    var body: [32]u8 = undefined;
    var headers: [1024]u8 = undefined;
    const result = native_http.request(url, &body, &headers, .{
        .user_agent = pure.userAgentFor("https://api.mangadex.org/manga", agent),
        .timeout_secs = 2,
    });
    try std.testing.expectEqual(@as(u16, 200), result.status);
    try std.testing.expectEqualStrings("ok", result.body);
}

test "Comic catalog action copies rendered identity before result replacement" {
    const saved_count = sr_count;
    const saved_url = sr_urls[0];
    const saved_url_len = sr_url_lens[0];
    const saved_title = sr_titles[0];
    const saved_title_len = sr_title_lens[0];
    const saved_cover_len = sr_cover_url_lens[0];
    defer {
        sr_count = saved_count;
        sr_urls[0] = saved_url;
        sr_url_lens[0] = saved_url_len;
        sr_titles[0] = saved_title;
        sr_title_lens[0] = saved_title_len;
        sr_cover_url_lens[0] = saved_cover_len;
    }
    sr_count = 1;
    sr_cover_url_lens[0] = 0;
    @memcpy(sr_urls[0][0..6], "oldurl");
    sr_url_lens[0] = 6;
    @memcpy(sr_titles[0][0..8], "Old book");
    sr_title_lens[0] = 8;
    const rendered = ownedSearchRow(0).?;
    var snapshot: [1]OwnedSearchRow = undefined;
    try std.testing.expectEqual(@as(usize, 1), copySearchSnapshot(&snapshot));
    @memcpy(sr_urls[0][0..6], "newurl");
    @memcpy(sr_titles[0][0..8], "New book");
    try std.testing.expectEqualStrings("oldurl", rendered.url[0..rendered.url_len]);
    try std.testing.expectEqualStrings("Old book", rendered.title[0..rendered.title_len]);
    try std.testing.expectEqualStrings("oldurl", snapshot[0].url[0..snapshot[0].url_len]);
    try std.testing.expectEqualStrings("newurl", ownedSearchRow(0).?.url[0..6]);
}

fn loadComicFury(profile: []const u8, gen: u32) bool {
    var base_buf: [512]u8 = undefined;
    const configured = @import("../core/source_config.zig").copyValue("comicfury", "base", &base_buf) orelse return false;
    const base = base_buf[0..configured.len];
    var url_buf: [1024]u8 = undefined;
    const page_url = comicfury.firstPageUrl(&url_buf, base, profile) orelse return false;
    const body = alloc.alloc(u8, 2 * 1024 * 1024) catch return false;
    defer alloc.free(body);
    var headers: [2048]u8 = undefined;
    @import("../core/rate_limit.zig").acquireUrl(page_url, 2.0);
    const response = @import("reliable_fetch.zig").request(page_url, body, &headers, .{ .timeout_secs = 12, .cancel_epoch = .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } } });
    const n = if (response.ok()) response.body.len else 0;
    if (n == 0 or workers.isQuitting() or state.app.comic.dl_gen.load(.acquire) != gen) return false;
    var it = comicfury.ImageIter{ .body = body[0..n] };
    var count: usize = 0;
    while (it.next()) |image| {
        if (count >= state.app.comic.page_urls.len) break;
        if (image.len > state.app.comic.page_urls[count].len) continue;
        if (state.app.comic.dl_gen.load(.acquire) != gen) return false;
        @memcpy(state.app.comic.page_urls[count][0..image.len], image);
        state.app.comic.page_url_lens[count] = image.len;
        count += 1;
    }
    if (state.app.comic.dl_gen.load(.acquire) != gen) return false;
    if (comicfury.adjacentRoute(&state.app.comic.next_url, base, page_url, body[0..n], true)) |next| state.app.comic.next_url_len = next.len;
    if (comicfury.adjacentRoute(&state.app.comic.prev_url, base, page_url, body[0..n], false)) |previous| state.app.comic.prev_url_len = previous.len;
    state.app.comic.page_count = count;
    return count > 0;
}

fn validComicFuryListing(body: []const u8) bool {
    return std.mem.indexOf(u8, body, "webcomic-results") != null;
}

fn loadPublicWebcomic(provider: @import("webcomic_sources.zig").Provider, route: []const u8, gen: u32) bool {
    var base_buf: [512]u8 = undefined;
    const base = @import("../core/source_config.zig").copyValue(@tagName(provider), "base", &base_buf) orelse return false;
    const row = @import("webcomic_sources.zig").load(provider, base, route, .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } }) orelse return false;
    if (workers.isQuitting() or state.app.comic.dl_gen.load(.acquire) != gen) return false;
    @memcpy(state.app.comic.page_urls[0][0..row.image_len], row.image[0..row.image_len]);
    state.app.comic.page_url_lens[0] = row.image_len;
    state.app.comic.page_count = 1;
    const title_len = @min(row.title_len, state.app.comic.title.len);
    @memcpy(state.app.comic.title[0..title_len], row.title[0..title_len]);
    state.app.comic.title_len = title_len;
    return true;
}

fn fetchPublicWebcomicSearch(query: []const u8, gen: u32, start_hint: usize, provider: @import("webcomic_sources.zig").Provider) usize {
    const module = @import("webcomic_sources.zig");
    var base_buf: [512]u8 = undefined;
    const base = @import("../core/source_config.zig").copyValue(@tagName(provider), "base", &base_buf) orelse return 0;
    const rows = alloc.alloc(module.Item, 6) catch return 0;
    defer alloc.free(rows);
    const result = module.searchInto(provider, base, query, rows, .{ .epoch32 = .{ .value = &search_gen, .expected = gen } });
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return 0;
    const start = comicAppendStart(gen, start_hint);
    if (search_gen.load(.acquire) != gen) return 0;
    var count = start;
    for (rows[0..result.count]) |row| {
        if (count >= @min(MAX_SEARCH_RESULTS, start + RESULTS_PER_PAGE)) break;
        if (row.route_len > sr_urls[count].len or row.image_len > sr_cover_urls[count].len) continue;
        var duplicate = false;
        for (0..count) |i| if (std.mem.eql(u8, sr_urls[i][0..sr_url_lens[i]], row.route[0..row.route_len])) {
            duplicate = true;
        };
        if (duplicate) continue;
        @memcpy(sr_urls[count][0..row.route_len], row.route[0..row.route_len]);
        sr_url_lens[count] = row.route_len;
        const title_len = @min(row.title_len, sr_titles[count].len);
        @memcpy(sr_titles[count][0..title_len], row.title[0..title_len]);
        sr_title_lens[count] = title_len;
        @memcpy(sr_cover_urls[count][0..row.image_len], row.image[0..row.image_len]);
        sr_cover_url_lens[count] = row.image_len;
        sr_cover_gen[count] = gen;
        sr_cover_failed[count] = false;
        count += 1;
    }
    commitComicRows(gen, start, count);
    return count - start;
}
