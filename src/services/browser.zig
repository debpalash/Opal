const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const theme = @import("../ui/theme.zig");
const logs = @import("../core/logs.zig");
const alloc = @import("../core/alloc.zig").allocator;
const safeUtf8Buf = @import("../core/text.zig").safeUtf8Buf;
const pure = @import("browser_pure.zig");
const io_g = @import("../core/io_global.zig");
const player = @import("../player/player.zig");
pub const native = @import("native_browser.zig");
pub const tab_model = @import("embedded_tabs_pure.zig");
var browser_tabs: tab_model.Model = .{};
var tabs_private: bool = false;
var tabs_revision: ?u64 = null;
var test_visit_count: usize = 0;
pub fn visitCountForTest() usize {
    return test_visit_count;
}
pub fn zoomForTest() f32 {
    return zoom_level;
}
pub fn resetTabsForTest() void {
    if (!builtin.is_test) return;
    browser_tabs = .{};
    tabs_revision = null;
    native.deinit();
}

pub fn tabsView() *const tab_model.Model {
    ensureTabs();
    return &browser_tabs;
}
fn ensureTabs() void {
    if (browser_tabs.count > 0 and tabs_private != state.app.incognito_mode) {
        browser_tabs = .{};
        native.deinit();
        state.app.browser.url_len = 0;
        state.app.browser.url_buf[0] = 0;
        state.app.browser.title_len = 0;
    }
    tabs_private = state.app.incognito_mode;
    if (browser_tabs.count == 0) {
        _ = browser_tabs.create();
        const b = &state.app.browser;
        if (b.url_len > 0) browser_tabs.current().url.set(b.url_buf[0..b.url_len]);
    }
}
fn showSelectedTab() void {
    const tab = browser_tabs.current();
    _ = native.selectTab(tab.id);
    zoom_level = native.zoomFactor();
    // A background navigation may have changed the current URL. Keep its
    // previous host until the staged navigation applies the new site's zoom.
    const host = pure.urlHost(tab.last_visit.text());
    zoom_host_len = @min(host.len, zoom_host.len);
    @memcpy(zoom_host[0..zoom_host_len], host[0..zoom_host_len]);
    const b = &state.app.browser;
    const url = tab.url.text();
    b.url_len = @min(url.len, b.url_buf.len - 1);
    @memcpy(b.url_buf[0..b.url_len], url[0..b.url_len]);
    b.url_buf[b.url_len] = 0;
    b.title_len = @min(tab.title.len, b.title.len);
    @memcpy(b.title[0..b.title_len], tab.title.text()[0..b.title_len]);
    b.is_loading.store(tab.loading, .release);
    nav_stage_lock.lock();
    nav_stage_dirty = false;
    nav_stage_url_len = 0;
    nav_stage_title_len = 0;
    nav_stage_lock.unlock();
    url_bar_focused = false;
    find_open = false;
    reader_open = false;
    reader_len = 0;
    state.wakeUi();
}
pub fn selectTab(id: u32) void {
    if (comptime !native.supported) return;
    ensureTabs();
    if (browser_tabs.current().id == id or !browser_tabs.select(id)) return;
    showSelectedTab();
}
pub fn newTab(url: []const u8) void {
    if (comptime !native.supported) return;
    const had_tabs = browser_tabs.count > 0 and tabs_private == state.app.incognito_mode;
    ensureTabs();
    if (had_tabs and browser_tabs.create() == null) {
        state.showToast("Close a tab before opening another (32 tab limit)");
        return;
    }
    showSelectedTab();
    if (url.len > 0 and @import("native_browser_pure.zig").allowedUrl(url)) navigate(url) else native.focus_address = true;
    requestBridgeView();
}
pub fn closeTab(id: u32) void {
    if (comptime !native.supported) return;
    ensureTabs();
    const previous = browser_tabs.current().id;
    if (!browser_tabs.close(id)) return;
    if (browser_tabs.current().id != previous) showSelectedTab();
    native.closeTab(id);
    state.wakeUi();
}
pub fn pinTab(id: u32, pinned: bool) void {
    if (comptime !native.supported) return;
    ensureTabs();
    _ = browser_tabs.pin(id, pinned);
    state.wakeUi();
}
pub fn bookmarksForStart() []const state.BrowserLink {
    loadBookmarks();
    return bookmarks[0..bookmark_count];
}
var recent_rows: [8]state.BrowserLink = @splat(.{});
var recent_count: usize = 0;
var recents_loaded = false;
pub fn recentsForStart() []const state.BrowserLink {
    if (state.app.incognito_mode) return &.{};
    if (!recents_loaded) {
        recents_loaded = true;
        recent_count = 0;
        if (db.prepare("SELECT url, title FROM browser_history WHERE length(CAST(url AS BLOB)) < 512 ORDER BY last_visit DESC, rowid DESC LIMIT 8")) |stmt| {
            defer db.finalize(stmt);
            while (db.step(stmt) == db.c.SQLITE_ROW and recent_count < recent_rows.len) {
                const row = &recent_rows[recent_count];
                row.* = .{};
                db.copyColumn(stmt, 0, &row.url, &row.url_len);
                db.copyColumn(stmt, 1, &row.text, &row.text_len);
                if (@import("native_browser_pure.zig").allowedUrl(row.url[0..row.url_len])) recent_count += 1;
            }
        }
    }
    return recent_rows[0..recent_count];
}
pub fn isStartPage() bool {
    const b = &state.app.browser;
    const url = b.url_buf[0..b.url_len];
    const blank = url.len == 0 or std.mem.eql(u8, url, "about:blank");
    if (comptime native.supported) return blank and native.api.opal_browser_is_start_page() != 0;
    return blank;
}
pub fn cycleTab(backwards: bool) void {
    if (comptime !native.supported) return;
    ensureTabs();
    browser_tabs.cycle(backwards);
    showSelectedTab();
}
pub fn refreshTabs() void {
    if (comptime !native.supported) return;
    ensureTabs();
    const revision = native.api.opal_browser_tabs_revision();
    if (tabs_revision == revision) return;
    tabs_revision = revision;
    for (browser_tabs.items[0..browser_tabs.count]) |*tab| {
        var url: [2048]u8 = @splat(0);
        var title: [256]u8 = @splat(0);
        var loading: c_int = 0;
        if (native.api.opal_browser_tab_info(tab.id, &url, url.len, &title, title.len, &loading) == 0) continue;
        tab.url.set(std.mem.sliceTo(&url, 0));
        tab.title.set(std.mem.sliceTo(&title, 0));
        tab.loading = loading != 0;
    }
}

// Keep the anti-block scrape-fetch layer (services/scrape_fetch.zig) in the
// build graph and compile-checked even before any scraper is wired through it
// (that wiring is a deliberate follow-up). It calls fetchHtmlBlocking() below.
comptime {
    _ = @import("scrape_fetch.zig").scrapeFetch;
}

// ══════════════════════════════════════════════════════════
// Browser Engine — Playwright bridge + JPEG frame streaming
// Two engines, one protocol (scripts/camoufox_bridge.py):
//   camoufox     — Firefox-based anti-detect (default)
//   cloakbrowser — Chromium-based anti-detect (free tier)
// ══════════════════════════════════════════════════════════

const BRIDGE_SCRIPT = "camoufox_bridge.py";
// A requested URL should open the built-in browser view, but the service must
// not mutate presentation state directly. The UI consumes this one-shot flag.
var bridge_view_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn takeBridgeViewRequest() bool {
    return bridge_view_requested.swap(false, .acq_rel);
}

pub fn requestBridgeView() void {
    bridge_view_requested.store(true, .release);
}

test "Browser regression bridge view request is consumed once" {
    bridge_view_requested.store(false, .release);
    try std.testing.expect(!takeBridgeViewRequest());
    bridge_view_requested.store(true, .release);
    try std.testing.expect(takeBridgeViewRequest());
    try std.testing.expect(!takeBridgeViewRequest());
}

// Selected engine — persisted as config key "browser_engine" (config.zig).
// UI thread writes it (settings picker); the bridge-start thread reads it.
// A switch takes effect on the next bridge start (settings kills any running
// bridge). Enum load/store is a single byte — benign to read cross-thread.
pub const Engine = pure.Engine;
pub var active_engine: Engine = .camoufox;

pub fn engineDisplayName(e: Engine) []const u8 {
    return switch (e) {
        .camoufox => "Camoufox",
        .cloakbrowser => "CloakBrowser",
    };
}

// Resolve the venv python under the platform-native Opal config dir.
// Windows venvs use Scripts/python.exe; POSIX venvs use bin/python3.
fn getVenvPython() ?[]const u8 {
    var __cfg_buf_0: [512]u8 = undefined;
    const home = @import("../core/paths.zig").configDir(&__cfg_buf_0);
    const S = struct {
        var buf: [512]u8 = undefined;
    };
    return std.fmt.bufPrint(&S.buf, if (builtin.os.tag == .windows)
        "{s}/venv/Scripts/python.exe"
    else
        "{s}/venv/bin/python3", .{home}) catch null;
}

// Windows releases bundle uv beside opal.exe. uv supplies its own managed
// Python, so browser setup works on a clean machine without a system Python.
fn getBundledUv() ?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    const S = struct {
        var buf: [1024]u8 = undefined;
    };
    if (state.resourceRoot()) |root| {
        const path = std.fmt.bufPrint(&S.buf, "{s}uv.exe", .{root}) catch return null;
        if (io_g.cwdAccess(path, .{})) |_| return path else |_| {}
    }
    if (io_g.cwdAccess("uv.exe", .{})) |_| return "uv.exe" else |_| {}
    return null;
}

// Bridge process state (singleton — one browser instance shared across all panes)
var bridge_process: ?@import("../core/io_global.zig").Child = null;
var bridge_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var bridge_starting: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var bridge_reader_thread: ?std.Thread = null;

// Frame buffer — latest screenshot from Camoufox, already decoded to RGBA on
// the reader thread (a 12fps JPEG decode on the UI thread stalled the whole
// app; the reader owns the bytes anyway). frame_lock scopes the pointer swap.
// RGBA buffers use the C allocator to match the stbi/poster-daemon pattern.
const frame_alloc = std.heap.c_allocator;
var frame_pixels: ?[]u8 = null; // RGBA, len == frame_pix_w * frame_pix_h * 4
var frame_pix_w: u32 = 0;
var frame_pix_h: u32 = 0;
var frame_texture: ?dvui.Texture = null;
var frame_w: u32 = 0; // dims of the CURRENT texture (UI thread only)
var frame_h: u32 = 0;
var frame_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var frame_lock: @import("../core/sync.zig").Mutex = .{};

// Nav updates (url/title) are STAGED by the reader thread and applied on the
// UI thread at frame start — the URL bar's textEntry edits state.app.browser
// .url_buf live, so a worker-side write would race it (and clobber typing).
var nav_stage_lock: @import("../core/sync.zig").Mutex = .{};
var nav_stage_url: [2048]u8 = undefined;
var nav_stage_url_len: usize = 0;
var nav_stage_title: [256]u8 = undefined;
var nav_stage_title_len: usize = 0;
var nav_stage_dirty: bool = false; // guarded by nav_stage_lock
var url_bar_focused: bool = false; // UI thread only

// Loading watchdog: navigate() stamps this; renderContent clears is_loading
// if no response arrives within the deadline (bridge missing/crashed).
var loading_since_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0);
const LOADING_TIMEOUT_MS: i64 = 25_000; // just beyond the bridge's 20s goto timeout

// Pending navigate URL (queued before bridge is ready). Written by the UI
// thread (navigate) and consumed by the bridge-start thread — lock both sides.
var pending_url: [2048]u8 = undefined;
var pending_url_len: usize = 0;
var pending_lock: @import("../core/sync.zig").Mutex = .{};

// ── Anti-block scrape fetch (fetchhtml / fetchapi) ──
// scrape_fetch.zig calls fetchHtmlBlocking() from a scraper WORKER thread when
// a plain HTTP fetch came back blocked (Cloudflare / DDoS-Guard interstitial).
// The bridge loads the URL on a DEDICATED page in a separate context, waits
// out the challenge, and returns the unblocked bytes as an 'H' binary frame.
// The reader thread parks them in scrape_buf and flips scrape_ready; the worker
// polls scrape_ready (bounded) — the same publish/poll style as bridge startup.
// scrape_req_mutex serializes requests (one scrape page). 2MB matches the
// bridge's MAX_SCRAPE_BYTES cap.
const SCRAPE_BUF_CAP = 2 * 1024 * 1024;
var scrape_buf: [SCRAPE_BUF_CAP]u8 = undefined; // reader writes, worker copies out
var scrape_len: usize = 0; // guarded by scrape_lock
var scrape_err: bool = false; // guarded by scrape_lock — fetchhtml failed
var scrape_lock: @import("../core/sync.zig").Mutex = .{};
var scrape_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var scrape_req_mutex: @import("../core/sync.zig").Mutex = .{}; // one request at a time

// ── Engine installer (venv + pip package [+ browser download]) ──
// One idempotent worker: creates ~/.config/opal/venv if missing, pip-installs
// the selected engine into it. Camoufox additionally runs `python -m camoufox
// fetch` (~200 MB now); CloakBrowser downloads its ~200 MB binary on FIRST
// LAUNCH instead (cached). Progress streams line-by-line into install_msg.
pub const InstallState = enum(u8) { idle, running, failed, done };
var install_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);
var install_msg: [256]u8 = undefined;
var install_msg_len: usize = 0;
var install_lock: @import("../core/sync.zig").Mutex = .{};
// Engine the running/last install targets — copied from active_engine BEFORE
// the worker spawns (struct{var}-style input snapshot).
var install_engine_target: Engine = .camoufox;

fn setInstallMsg(msg: []const u8) void {
    install_lock.lock();
    const n = @min(msg.len, install_msg.len);
    @memcpy(install_msg[0..n], msg[0..n]);
    install_msg_len = n;
    install_lock.unlock();
    state.wakeUi();
}
pub fn installStatus() InstallState {
    return @fromBackingInt(@intCast(install_state.load(.acquire)));
}

pub fn installEngine() void {
    if (install_state.load(.acquire) == @backingInt(InstallState.running)) return;
    install_engine_target = active_engine; // snapshot input before spawn
    install_state.store(@backingInt(InstallState.running), .release);
    setInstallMsg("Preparing…");
    if (@import("../core/workers.zig").spawnLegacy(installWorker, .{})) |t| @import("../core/workers.zig").release(t) else |_| {
        install_state.store(@backingInt(InstallState.failed), .release);
        setInstallMsg("Could not start the installer thread");
        logs.pushLog("error", "browser", "Could not start browser installer thread", true);
    }
}

/// Show complete progress lines from either of an installer's output pipes.
fn streamInstallPipe(pipe: *std.Io.File) void {
    var line_buf: [240]u8 = undefined;
    var pos: usize = 0;
    var ch: [1]u8 = undefined;
    while (true) {
        const n = io_g.read(pipe, &ch) catch break;
        if (n == 0) break;
        if (ch[0] == '\n' or ch[0] == '\r') {
            if (pos > 0) setInstallMsg(line_buf[0..pos]);
            pos = 0;
        } else if (pos < line_buf.len) {
            line_buf[pos] = ch[0];
            pos += 1;
        }
    }
    if (pos > 0) setInstallMsg(line_buf[0..pos]);
}

/// Run a command, streaming stdout and stderr progress into install_msg.
/// Returns true only on exit code 0.
fn runInstallStep(argv: []const []const u8) bool {
    var child = io_g.Child.init(argv, alloc);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    _ = child.spawn() catch return false;
    // pip and browser fetchers can emit progress on stderr while stdout is
    // quiet. Drain both pipes concurrently: serial reads can deadlock once
    // the unread pipe fills, leaving the install stuck forever.
    const stderr = if (child.stderr) |*pipe| pipe else {
        _ = child.kill() catch {};
        return false;
    };
    const stderr_thread = std.Thread.spawn(.{}, streamInstallPipe, .{stderr}) catch {
        _ = child.kill() catch {};
        return false;
    };
    if (child.stdout) |*stdout| streamInstallPipe(stdout);
    stderr_thread.join();
    const term = child.wait() catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn installWorker() void {
    const fail = struct {
        fn f(msg: []const u8) void {
            install_state.store(@backingInt(InstallState.failed), .release);
            setInstallMsg(msg);
            logs.pushLog("error", "browser", msg, true);
        }
    }.f;

    const engine = install_engine_target;
    const pkg = pure.enginePipPackage(engine);

    var __cfg_buf_1: [512]u8 = undefined;
    const home = @import("../core/paths.zig").configDir(&__cfg_buf_1);
    var venv_buf: [512]u8 = undefined;
    const venv = std.fmt.bufPrint(&venv_buf, "{s}/venv", .{home}) catch return fail("path too long");
    var py_buf: [512]u8 = undefined;
    const py = std.fmt.bufPrint(&py_buf, if (builtin.os.tag == .windows)
        "{s}/Scripts/python.exe"
    else
        "{s}/bin/python3", .{venv}) catch return fail("path too long");

    // 1) venv (idempotent — skip when its python already exists)
    if (io_g.cwdAccess(py, .{})) |_| {} else |_| {
        setInstallMsg("Creating Python environment…");
        if (builtin.os.tag == .windows) {
            const uv = getBundledUv() orelse return fail("uv.exe missing — reinstall Opal");
            logs.pushLog("info", "browser", "Command: uv venv <Opal venv> --python 3.12", false);
            if (!runInstallStep(&.{ uv, "venv", venv, "--python", "3.12", "--seed" }))
                return fail("Failed to download the managed Python environment");
        } else {
            logs.pushLog("info", "browser", "Command: python3 -m venv <Opal venv>", false);
            if (!runInstallStep(&.{ "python3", "-m", "venv", venv }))
                return fail("Failed to create the Python venv (is python3 installed?)");
        }
    }

    // 2) the engine package
    {
        var msg_buf: [96]u8 = undefined;
        setInstallMsg(std.fmt.bufPrint(&msg_buf, "Installing {s} (pip)…", .{pkg}) catch pkg);
    }
    var cmd_buf: [128]u8 = undefined;
    if (builtin.os.tag == .windows) {
        const uv = getBundledUv() orelse return fail("uv.exe missing — reinstall Opal");
        logs.pushLog("info", "browser", std.fmt.bufPrint(&cmd_buf, "Command: uv pip install --python <Opal venv> --upgrade {s}", .{pkg}) catch "Installing browser engine via uv", false);
        if (!runInstallStep(&.{ uv, "pip", "install", "--python", py, "--upgrade", pkg }))
            return fail("Browser package install failed — see Logs");
    } else {
        logs.pushLog("info", "browser", std.fmt.bufPrint(&cmd_buf, "Command: <venv>/bin/python3 -m pip install --upgrade {s}", .{pkg}) catch "Installing browser engine via pip", false);
        if (!runInstallStep(&.{ py, "-m", "pip", "install", "--upgrade", pkg }))
            return fail("pip install failed — see Logs");
    }

    // 3) the browser binary
    switch (engine) {
        .camoufox => {
            setInstallMsg("Downloading the Camoufox browser (~200 MB)…");
            logs.pushLog("info", "browser", "Command: <venv>/bin/python3 -m camoufox fetch", false);
            if (!runInstallStep(&.{ py, "-m", "camoufox", "fetch" }))
                return fail("Browser download failed — check network and retry");
            setInstallMsg("Engine installed — starting…");
        },
        // CloakBrowser has no fetch step — its ~200 MB Chromium binary
        // auto-downloads on the first launch and is cached after that.
        .cloakbrowser => setInstallMsg("Installed — first launch downloads ~200 MB (cached)"),
    }

    engine_ready_state[@backingInt(engine)].store(2, .release);
    install_state.store(@backingInt(InstallState.done), .release);
    logs.pushLog("info", "browser", "Browser engine installed", true);
    ensureBridge();
}

/// Per-engine readiness: venv python present AND the engine's package dir
/// exists in the venv's site-packages. 0 = unchecked, 1 = missing, 2 = ready;
/// checked lazily once per session (a finished install stamps 2 directly).
var engine_ready_state = [_]std.atomic.Value(u8){
    std.atomic.Value(u8).init(0),
    std.atomic.Value(u8).init(0),
};

pub fn engineReady(e: Engine) bool {
    const idx = @backingInt(e);
    const v = engine_ready_state[idx].load(.acquire);
    if (v != 0) return v == 2;
    const ok = checkVenvPackage(pure.enginePipPackage(e));
    engine_ready_state[idx].store(if (ok) 2 else 1, .release);
    return ok;
}

/// Does the Opal venv contain `pkg` in site-packages? Scans venv/lib for the
/// python3.x dir (version varies across machines) — cheap, cached by caller.
fn checkVenvPackage(pkg: []const u8) bool {
    var __cfg_buf_2: [512]u8 = undefined;
    const home = @import("../core/paths.zig").configDir(&__cfg_buf_2);
    var py_buf: [512]u8 = undefined;
    const py = std.fmt.bufPrint(&py_buf, if (builtin.os.tag == .windows)
        "{s}/venv/Scripts/python.exe"
    else
        "{s}/venv/bin/python3", .{home}) catch return false;
    io_g.cwdAccess(py, .{}) catch return false;
    if (builtin.os.tag == .windows) {
        var pkg_buf: [768]u8 = undefined;
        const path = std.fmt.bufPrint(&pkg_buf, "{s}/venv/Lib/site-packages/{s}", .{ home, pkg }) catch return false;
        if (io_g.cwdAccess(path, .{})) |_| return true else |_| return false;
    }
    var lib_buf: [512]u8 = undefined;
    const lib = std.fmt.bufPrint(&lib_buf, "{s}/venv/lib", .{home}) catch return false;
    var dir = io_g.cwdOpenDir(lib, .{ .iterate = true }) catch return false;
    defer dir.close(io_g.io());
    var iter = dir.iterate();
    while (iter.next(io_g.io()) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "python")) continue;
        var pkg_buf: [768]u8 = undefined;
        const p = std.fmt.bufPrint(&pkg_buf, "{s}/{s}/site-packages/{s}", .{ lib, entry.name, pkg }) catch continue;
        if (io_g.cwdAccess(p, .{})) |_| return true else |_| {}
    }
    return false;
}

fn engineInstalled() bool {
    if (install_state.load(.acquire) == @backingInt(InstallState.done)) return true;
    return engineReady(active_engine);
}

// ── Find-in-page / zoom / bookmarks (UI thread only unless noted) ──
var find_open: bool = false;
var find_buf: [256]u8 = std.mem.zeroes([256]u8);
// Last find match count from the bridge — written by the reader thread.
// -1 means "no result yet" (nothing searched / response pending).
var find_count: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1);

var zoom_level: f32 = 1.0;
// Host the current zoom_level belongs to (per-site zoom, browser_zoom table).
var zoom_host: [256]u8 = undefined;
var zoom_host_len: usize = 0;

// ── Reader overlay (readtext event) ──
// Stage written by the reader thread under reader_lock; the UI thread copies
// it into reader_buf at frame start (same staging pattern as nav updates).
var reader_open: bool = false; // UI thread only
var reader_buf: [8192]u8 = undefined; // UI thread only
var reader_len: usize = 0;
var reader_stage: [8192]u8 = undefined;
var reader_stage_len: usize = 0;
var reader_stage_dirty: bool = false; // guarded by reader_lock
var reader_lock: @import("../core/sync.zig").Mutex = .{};

// ── Intercepted downloads (bridge "download" events) ──
// Staged by the reader thread; the UI thread hands them to the downloader.
var dl_stage_url: [2048]u8 = undefined;
var dl_stage_url_len: usize = 0;
var dl_stage_name: [256]u8 = undefined;
var dl_stage_name_len: usize = 0;
var dl_stage_dirty: bool = false; // guarded by dl_stage_lock
var dl_stage_lock: @import("../core/sync.zig").Mutex = .{};

const db = @import("../core/db.zig");
var bookmarks: [64]state.BrowserLink = std.mem.zeroes([64]state.BrowserLink);
var bookmark_count: usize = 0;
var bookmarks_loaded: bool = false;

// ── Visit history cache (browser_history table; URL-bar autocomplete) ──
// UI thread only, like bookmarks. Reloaded lazily after each recorded visit.
const HIST_MAX = 64;
var hist_urls: [HIST_MAX][512]u8 = undefined;
var hist_url_lens: [HIST_MAX]usize = std.mem.zeroes([HIST_MAX]usize);
var hist_titles: [HIST_MAX][128]u8 = undefined;
var hist_title_lens: [HIST_MAX]usize = std.mem.zeroes([HIST_MAX]usize);
var hist_count: usize = 0;
var hist_loaded: bool = false;
// Last URL written to browser_history — dedups the staged-nav replay.
var last_visit_url: [2048]u8 = undefined;
var last_visit_url_len: usize = 0;

// ── Bridge lifecycle ──

fn getBridgePath() ?[]const u8 {
    const io = @import("../core/io_global.zig");
    const S = struct {
        var buf: [1024]u8 = undefined;
    };

    // 1) Relative to the working dir (dev / launched-from-project).
    const rel = "scripts/" ++ BRIDGE_SCRIPT;
    if (io.cwdAccess(rel, .{})) |_| {
        return rel;
    } else |_| {}

    // 2) Under the bundled resource root — a .app launched from /Applications
    //    (or the Windows install dir) has a CWD that reaches neither the repo
    //    nor the config dir.
    if (@import("../core/state.zig").resourceRoot()) |root| {
        if (std.fmt.bufPrint(&S.buf, "{s}scripts/{s}", .{ root, BRIDGE_SCRIPT })) |p| {
            if (io.cwdAccess(p, .{})) |_| return p else |_| {}
        } else |_| {}
    }

    // 3) Under the Opal config dir. This used to hand-build "$HOME/.config/opal"
    //    from getenv("HOME") — but Windows sets neither HOME nor .config, so the
    //    probe could never hit there (issue #21: "camoufox_bridge.py not found").
    //    paths.configDir maps to %APPDATA%\opal on Windows.
    var dir_buf: [512]u8 = undefined;
    const dir = @import("../core/paths.zig").configDir(&dir_buf);
    if (std.fmt.bufPrint(&S.buf, "{s}/scripts/{s}", .{ dir, BRIDGE_SCRIPT })) |p| {
        if (io.cwdAccess(p, .{})) |_| return p else |_| {}
    } else |_| {}

    return null;
}

pub fn ensureBridge() void {
    if (bridge_ready.load(.acquire) or bridge_starting.load(.acquire)) return;
    bridge_starting.store(true, .release);

    if (@import("../core/workers.zig").spawnLegacy(startBridgeThread, .{})) |t| {
        @import("../core/workers.zig").release(t);
    } else |_| {
        bridge_starting.store(false, .release);
        logs.pushLog("error", "browser", "Failed to spawn bridge thread", false);
    }
}

fn startBridgeThread() void {
    defer bridge_starting.store(false, .release);

    const script_path = getBridgePath() orelse {
        logs.pushLog("error", "browser", "camoufox_bridge.py not found", false);
        return;
    };

    // Resolve and check the venv python under the Opal config dir.
    const venv_python = getVenvPython() orelse {
        logs.pushLog("error", "browser", "$HOME not set — cannot locate Python venv", false);
        return;
    };
    @import("../core/io_global.zig").cwdAccess(venv_python, .{}) catch {
        logs.pushLog("error", "browser", "Python venv not found — run install", false);
        return;
    };

    const engine = active_engine;
    {
        var lb: [96]u8 = undefined;
        const lmsg = std.fmt.bufPrint(&lb, "Starting {s} browser...", .{engineDisplayName(engine)}) catch "Starting browser...";
        logs.pushLog("info", "browser", lmsg, true);
    }

    const argv = [_][]const u8{ venv_python, script_path, "--engine", @tagName(engine) };
    var child = @import("../core/io_global.zig").Child.init(&argv, alloc);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;

    _ = child.spawn() catch {
        logs.pushLog("error", "browser", "Failed to spawn browser bridge", false);
        return;
    };

    bridge_process = child;

    // Start reader thread to process stdout
    bridge_reader_thread = @import("../core/workers.zig").spawnLegacy(bridgeReaderThread, .{}) catch null;

    // Wait for ready signal (up to 15 seconds)
    var waited: usize = 0;
    while (waited < 150) : (waited += 1) {
        if (bridge_ready.load(.acquire)) {
            logs.pushLog("info", "browser", "Browser engine ready", true);

            // Send any pending navigate command (snapshot under lock — the UI
            // thread may be queueing a newer URL concurrently).
            var pend_buf: [2048]u8 = undefined;
            var pend_len: usize = 0;
            pending_lock.lock();
            if (pending_url_len > 0) {
                pend_len = pending_url_len;
                @memcpy(pend_buf[0..pend_len], pending_url[0..pend_len]);
                pending_url_len = 0;
            }
            pending_lock.unlock();
            if (pend_len > 0) {
                sendNavigate(pend_buf[0..pend_len]);
            }
            return;
        }
        @import("../core/io_global.zig").sleep(100 * std.time.ns_per_ms);
    }

    logs.pushLog("error", "browser", "Browser engine startup timeout", false);
}

fn bridgeReaderThread() void {
    const proc = bridge_process orelse return;
    const stdout_pipe = proc.stdout orelse return;
    const stdout = stdout_pipe;

    while (true) {
        // Read tag byte: 'J' for JSON, 'F' for frame
        var tag: [1]u8 = undefined;
        const n = @import("../core/io_global.zig").read(stdout, &tag) catch break;
        if (n == 0) break;

        if (tag[0] == 'J') {
            // JSON response — read until newline. Oversized lines (scrape/eval
            // payloads) are drained to the newline so the framing never
            // desyncs into interpreting mid-JSON bytes as the next tag.
            // 24K: the readtext event carries up to 3500 chars of page text,
            // ~21K worst-case once JSON-escaped.
            var buf: [24576]u8 = undefined;
            var pos: usize = 0;
            while (true) {
                var ch: [1]u8 = undefined;
                const cn = @import("../core/io_global.zig").read(stdout, &ch) catch break;
                if (cn == 0) break;
                if (ch[0] == '\n') break;
                // Past capacity: keep DRAINING to the newline without storing —
                // stopping mid-line would desync the tag framing.
                if (pos < buf.len) {
                    buf[pos] = ch[0];
                    pos += 1;
                }
            }

            if (pos > 0) {
                // Stable-prefix classification (contract with the bridge; see
                // browser_pure.classifyBridgeMsg) — substring matching used to
                // mistake scrape/eval payloads containing "title" for navs.
                switch (pure.classifyBridgeMsg(buf[0..pos])) {
                    .ready => bridge_ready.store(true, .release),
                    .nav => {
                        if (native.supported) continue;
                        // Stage url/title for the UI thread to apply at frame
                        // start — direct writes raced the URL bar's textEntry.
                        nav_stage_lock.lock();
                        if (extractJsonField(buf[0..pos], "title")) |title| {
                            const tlen = @min(title.len, nav_stage_title.len);
                            @memcpy(nav_stage_title[0..tlen], title[0..tlen]);
                            nav_stage_title_len = tlen;
                        }
                        if (extractJsonField(buf[0..pos], "url")) |url| {
                            const ulen = @min(url.len, nav_stage_url.len);
                            @memcpy(nav_stage_url[0..ulen], url[0..ulen]);
                            nav_stage_url_len = ulen;
                        }
                        nav_stage_dirty = true;
                        nav_stage_lock.unlock();
                        state.app.browser.is_loading.store(false, .release);
                    },
                    .err => {
                        // Failed navigation (or command error): stop the
                        // loading indicator and surface the reason — the old
                        // path reported success with the previous page's URL.
                        if (!native.supported) state.app.browser.is_loading.store(false, .release);
                        var msg_buf: [256]u8 = undefined;
                        const detail = extractJsonField(buf[0..pos], "error") orelse "unknown error";
                        if (!bridge_ready.load(.acquire)) {
                            // Startup failure (engine import failed — e.g.
                            // "cloakbrowser not installed — install it in
                            // Settings"): surface it on the landing page via
                            // the installer's failed state, not a silent hang.
                            install_state.store(@backingInt(InstallState.failed), .release);
                            setInstallMsg(detail[0..@min(detail.len, 200)]);
                            // Force a fresh package presence check next frame.
                            engine_ready_state[@backingInt(active_engine)].store(0, .release);
                            logs.pushLog("error", "browser", detail[0..@min(detail.len, 200)], false);
                        } else {
                            const msg = std.fmt.bufPrint(&msg_buf, "Navigation failed: {s}", .{detail[0..@min(detail.len, 180)]}) catch "Navigation failed";
                            logs.pushLog("error", "browser", msg, false);
                        }
                    },
                    .find => {
                        // {"ok": true, "found": bool, "count": N} — shown in
                        // the find bar ("N matches" / "No matches").
                        const cnt = pure.extractJsonUint(buf[0..pos], "count") orelse 0;
                        find_count.store(@intCast(@min(cnt, 999_999)), .release);
                    },
                    .download => {
                        // Intercepted page download → stage for the UI thread,
                        // which hands it to Opal's downloader.
                        var url_tmp: [2048]u8 = undefined;
                        var name_tmp: [256]u8 = undefined;
                        const url_raw = pure.extractJsonStringRaw(buf[0..pos], "url") orelse "";
                        const name_raw = pure.extractJsonStringRaw(buf[0..pos], "filename") orelse "";
                        const url_dec = pure.jsonUnescape(url_raw, &url_tmp);
                        const name_dec = pure.jsonUnescape(name_raw, &name_tmp);
                        if (url_dec.len > 0) {
                            dl_stage_lock.lock();
                            @memcpy(dl_stage_url[0..url_dec.len], url_dec);
                            dl_stage_url_len = url_dec.len;
                            const nn = @min(name_dec.len, dl_stage_name.len);
                            @memcpy(dl_stage_name[0..nn], name_dec[0..nn]);
                            dl_stage_name_len = nn;
                            dl_stage_dirty = true;
                            dl_stage_lock.unlock();
                        }
                    },
                    .readtext => {
                        // Reader overlay text — stage for the UI thread.
                        const raw = pure.extractJsonStringRaw(buf[0..pos], "text") orelse "";
                        reader_lock.lock();
                        const dec = pure.jsonUnescape(raw, &reader_stage);
                        reader_stage_len = dec.len;
                        reader_stage_dirty = true;
                        reader_lock.unlock();
                    },
                    .fetchhtml_err => {
                        // Anti-block fetch failed (goto error / no scrape page).
                        // Publish an empty, error-flagged result so the waiting
                        // worker stops polling and falls back to the plain body.
                        const detail = extractJsonField(buf[0..pos], "error") orelse "unknown error";
                        scrape_lock.lock();
                        scrape_len = 0;
                        scrape_err = true;
                        scrape_lock.unlock();
                        scrape_ready.store(true, .release);
                        var mb: [256]u8 = undefined;
                        const msg = std.fmt.bufPrint(&mb, "Anti-block fetch failed: {s}", .{detail[0..@min(detail.len, 180)]}) catch "Anti-block fetch failed";
                        logs.pushLog("warn", "scrape", msg, false);
                    },
                    .other => {},
                }
                state.wakeUi();
            }
        } else if (tag[0] == 'H') {
            // Anti-block scrape payload: 4-byte big-endian length + raw UTF-8.
            // Bulk-read into scrape_buf (capped at SCRAPE_BUF_CAP; any overflow
            // is drained so the tag framing never desyncs), then flip
            // scrape_ready for the waiting scrapeFetch worker.
            var len_buf: [4]u8 = undefined;
            var len_read: usize = 0;
            while (len_read < 4) {
                const lr = @import("../core/io_global.zig").read(stdout, len_buf[len_read..4]) catch break;
                if (lr == 0) break;
                len_read += lr;
            }
            if (len_read < 4) break;
            const payload_size = @as(usize, len_buf[0]) << 24 |
                @as(usize, len_buf[1]) << 16 |
                @as(usize, len_buf[2]) << 8 |
                @as(usize, len_buf[3]);

            scrape_lock.lock();
            var got: usize = 0;
            const want = @min(payload_size, scrape_buf.len);
            while (got < want) {
                const r = @import("../core/io_global.zig").read(stdout, scrape_buf[got..want]) catch break;
                if (r == 0) break;
                got += r;
            }
            scrape_len = got;
            scrape_err = false;
            scrape_lock.unlock();

            // Drain any bytes past our cap so framing stays aligned.
            var drained = got;
            var junk: [4096]u8 = undefined;
            while (drained < payload_size) {
                const chunk = @min(payload_size - drained, junk.len);
                const r = @import("../core/io_global.zig").read(stdout, junk[0..chunk]) catch break;
                if (r == 0) break;
                drained += r;
            }
            scrape_ready.store(true, .release);
            state.wakeUi();
        } else if (tag[0] == 'F') {
            // Frame: 4-byte big-endian length + JPEG data
            var len_buf: [4]u8 = undefined;
            var len_read: usize = 0;
            while (len_read < 4) {
                const lr = @import("../core/io_global.zig").read(stdout, len_buf[len_read..4]) catch break;
                if (lr == 0) break;
                len_read += lr;
            }
            if (len_read < 4) continue;

            const frame_size = @as(usize, len_buf[0]) << 24 |
                @as(usize, len_buf[1]) << 16 |
                @as(usize, len_buf[2]) << 8 |
                @as(usize, len_buf[3]);

            if (frame_size == 0 or frame_size > 5 * 1024 * 1024) continue;

            // Read JPEG data
            const jpeg_buf = alloc.alloc(u8, frame_size) catch continue;
            defer alloc.free(jpeg_buf);
            var total_read: usize = 0;
            while (total_read < frame_size) {
                const fr = @import("../core/io_global.zig").read(stdout, jpeg_buf[total_read..frame_size]) catch break;
                if (fr == 0) break;
                total_read += fr;
            }

            if (total_read == frame_size) {
                // Decode HERE (reader thread) — a 12fps JPEG decode on the UI
                // thread stuttered the whole app. The UI only uploads RGBA.
                // NOTE: frames deliberately do NOT clear is_loading — the pump
                // streams continuously, so a pre-goto frame arriving 80ms
                // after Enter used to dismiss the loading bar mid-navigation.
                // is_loading clears on the navigate response / error instead.
                if (@import("../core/image_decode.zig").browserFrame(jpeg_buf)) |decoded| {
                    defer decoded.deinit();
                    if (frame_alloc.alloc(u8, decoded.rgba_len)) |p_slice| {
                        @memcpy(p_slice, decoded.pixels[0..decoded.rgba_len]);
                        frame_lock.lock();
                        if (frame_pixels) |old| frame_alloc.free(old);
                        frame_pixels = p_slice;
                        frame_pix_w = @intCast(decoded.width);
                        frame_pix_h = @intCast(decoded.height);
                        frame_dirty.store(true, .release);
                        frame_lock.unlock();
                        // Wake the UI so streamed frames paint at the pump's
                        // rate instead of on the next incidental mouse move.
                        state.wakeUi();
                    } else |_| {}
                }
            }
        }
    }

    bridge_ready.store(false, .release);
    logs.pushLog("info", "browser", "Browser bridge disconnected", false);
}

fn sendCommand(cmd: []const u8) void {
    var proc = bridge_process orelse return;
    if (proc.stdin) |*stdin| {
        @import("../core/io_global.zig").writeAll(stdin, cmd) catch return;
        @import("../core/io_global.zig").writeAll(stdin, "\n") catch return;
    }
}

fn sendCommandFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const cmd = std.fmt.bufPrint(&buf, fmt, args) catch return;
    sendCommand(cmd);
}

fn extractJsonField(json: []const u8, field: []const u8) ?[]const u8 {
    // Simple JSON field extractor — finds "field":"value"
    var search_buf: [64]u8 = undefined;
    const search = std.fmt.bufPrint(&search_buf, "\"{s}\"", .{field}) catch return null;

    const field_pos = std.mem.indexOf(u8, json, search) orelse return null;
    var pos = field_pos + search.len;

    // Skip colon and whitespace
    while (pos < json.len and (json[pos] == ':' or json[pos] == ' ')) pos += 1;
    if (pos >= json.len or json[pos] != '"') return null;
    pos += 1; // skip opening quote

    const end = std.mem.indexOfScalar(u8, json[pos..], '"') orelse return null;
    return json[pos .. pos + end];
}

/// Escape a string for safe JSON interpolation — escapes \\ and \"
fn escapeJsonString(input: []const u8, buf: *[4096]u8) []const u8 {
    var out: usize = 0;
    for (input) |ch| {
        if (out + 2 > buf.len) break;
        if (ch == '\\') {
            buf[out] = '\\';
            out += 1;
            buf[out] = '\\';
            out += 1;
        } else if (ch == '"') {
            buf[out] = '\\';
            out += 1;
            buf[out] = '"';
            out += 1;
        } else if (ch == '\n') {
            buf[out] = '\\';
            out += 1;
            buf[out] = 'n';
            out += 1;
        } else if (ch == '\r') {
            buf[out] = '\\';
            out += 1;
            buf[out] = 'r';
            out += 1;
        } else if (ch == '\t') {
            buf[out] = '\\';
            out += 1;
            buf[out] = 't';
            out += 1;
        } else if (ch < 0x20) {
            // Other control characters → \u00XX. Needs 6 bytes.
            if (out + 6 > buf.len) break;
            const hex = "0123456789abcdef";
            buf[out] = '\\';
            buf[out + 1] = 'u';
            buf[out + 2] = '0';
            buf[out + 3] = '0';
            buf[out + 4] = hex[(ch >> 4) & 0xF];
            buf[out + 5] = hex[ch & 0xF];
            out += 6;
        } else {
            buf[out] = ch;
            out += 1;
        }
    }
    return buf[0..out];
}

// ── Public API ──

pub fn navigate(url: []const u8) void {
    const b = &state.app.browser;
    if (url.len == 0 or url.len >= 2048) return;

    // Store URL. `url` may be a slice INTO url_buf at a nonzero offset — the
    // smart address bar trims whitespace, so scheme'd input with a leading
    // space aliases the buffer. @memcpy forbids overlap; copyForwards is safe
    // here because src is always at or after dst (buffer start).
    const buf_start = @intFromPtr(&b.url_buf[0]);
    const url_addr = @intFromPtr(url.ptr);
    if (url_addr != buf_start) {
        if (url_addr > buf_start and url_addr < buf_start + b.url_buf.len) {
            std.mem.copyForwards(u8, b.url_buf[0..url.len], url);
        } else {
            @memcpy(b.url_buf[0..url.len], url);
        }
    }
    // NUL-terminate so the URL bar's sliceTo(0) never shows a stale tail from
    // a previously longer URL.
    if (url.len < b.url_buf.len) b.url_buf[url.len] = 0;
    b.url_len = url.len;
    b.is_loading.store(true, .release);
    loading_since_ms.store(io_g.milliTimestamp(), .release);
    b.title_len = 0;

    // Push to history — a ring: when full, the oldest entry falls off instead
    // of navigation silently stopping being recorded. Consecutive duplicates
    // (refresh, redirect echo) are suppressed.
    if (!state.app.incognito_mode) {
        const is_dup = b.history_count > 0 and blk: {
            const li = b.history_count - 1;
            break :blk std.mem.eql(u8, b.history[li][0..b.history_lens[li]], b.url_buf[0..url.len]);
        };
        if (!is_dup) {
            if (b.history_count == b.history.len) {
                var hi: usize = 0;
                while (hi + 1 < b.history.len) : (hi += 1) {
                    b.history[hi] = b.history[hi + 1];
                    b.history_lens[hi] = b.history_lens[hi + 1];
                }
                b.history_count -= 1;
            }
            const hi = b.history_count;
            @memcpy(b.history[hi][0..url.len], b.url_buf[0..url.len]);
            b.history_lens[hi] = url.len;
            b.history_count += 1;
            b.history_pos = b.history_count;
        }
    }

    // Do this after publishing the URL but before starting the bridge: the
    // user's first frame should acknowledge the destination immediately.
    requestBridgeView();
    state.wakeUi();

    if (native.supported) {
        native.navigate(b.url_buf[0..url.len]);
        return;
    }

    if (bridge_ready.load(.acquire)) {
        sendNavigate(b.url_buf[0..url.len]);
    } else {
        // Bridge not ready yet — queue URL for when it starts
        const ulen = @min(url.len, 2047);
        pending_lock.lock();
        @memcpy(pending_url[0..ulen], b.url_buf[0..ulen]);
        pending_url_len = ulen;
        pending_lock.unlock();
        ensureBridge();
    }
}

pub fn sendFind(text: []const u8, backwards: bool) void {
    if (native.supported) {
        native.find(text, backwards);
        return;
    }
    if (!bridge_ready.load(.acquire)) return;
    var esc_buf: [4096]u8 = undefined;
    const esc = escapeJsonString(text, &esc_buf);
    sendCommandFmt("{{\"cmd\":\"find\",\"text\":\"{s}\",\"dir\":\"{s}\"}}", .{ esc, if (backwards) "prev" else "next" });
}

pub fn sendZoom(factor: f32) void {
    if (native.supported) {
        native.zoom(factor);
        return;
    }
    if (!bridge_ready.load(.acquire)) return;
    sendCommandFmt("{{\"cmd\":\"zoom\",\"factor\":{d:.2}}}", .{factor});
}

/// Request the page's visible text for the reader overlay.
pub fn requestReadText() void {
    if (native.supported) {
        native.read();
        return;
    }
    if (!bridge_ready.load(.acquire)) return;
    sendCommand("{\"cmd\":\"readtext\"}");
}

/// Clamp + apply + announce a zoom change (Cmd/Ctrl +/-/0 or the toolbar),
/// and persist it for the current site (browser_zoom table).
fn setZoom(z: f32) void {
    zoom_level = std.math.clamp(z, 0.25, 4.0);
    sendZoom(zoom_level);
    if (zoom_host_len > 0) saveZoomFor(zoom_host[0..zoom_host_len], zoom_level);
    var tb: [32]u8 = undefined;
    if (std.fmt.bufPrint(&tb, "Zoom {d}%", .{@as(i32, @intFromFloat(zoom_level * 100))})) |msg| {
        state.showToast(msg);
    } else |_| {}
}

// ── Per-site zoom persistence (browser_zoom table; UI thread only) ──

fn loadZoomFor(host: []const u8) ?f32 {
    if (host.len == 0) return null;
    const stmt = db.prepare("SELECT factor FROM browser_zoom WHERE host = ?1") orelse return null;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, host);
    if (db.step(stmt) != db.c.SQLITE_ROW) return null;
    const f: f32 = @floatCast(db.columnDouble(stmt, 0));
    if (!(f >= 0.25 and f <= 4.0)) return null; // NaN/garbage guard
    return f;
}

fn saveZoomFor(host: []const u8, factor: f32) void {
    if (host.len == 0) return;
    if (factor == 1.0) {
        // Default zoom — drop the row instead of storing a no-op.
        const stmt = db.prepare("DELETE FROM browser_zoom WHERE host = ?1") orelse return;
        defer db.finalize(stmt);
        db.bindText(stmt, 1, host);
        _ = db.step(stmt);
        return;
    }
    const stmt = db.prepare("INSERT OR REPLACE INTO browser_zoom (host, factor) VALUES (?1, ?2)") orelse return;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, host);
    db.bindDouble(stmt, 2, factor);
    _ = db.step(stmt);
}

// ── Bookmarks (browser_bookmarks table; newest first, capped at 64) ──

fn loadBookmarks() void {
    if (bookmarks_loaded) return;
    bookmarks_loaded = true;
    const stmt = db.prepare("SELECT url, title FROM browser_bookmarks ORDER BY added_at DESC LIMIT 64") orelse return;
    defer db.finalize(stmt);
    while (db.step(stmt) == db.c.SQLITE_ROW and bookmark_count < bookmarks.len) {
        const bm = &bookmarks[bookmark_count];
        db.copyColumn(stmt, 0, &bm.url, &bm.url_len);
        db.copyColumn(stmt, 1, &bm.text, &bm.text_len);
        if (bm.url_len > 0) bookmark_count += 1;
    }
}

fn findBookmark(url: []const u8) ?usize {
    loadBookmarks();
    for (bookmarks[0..bookmark_count], 0..) |*bm, bi| {
        if (std.mem.eql(u8, bm.url[0..bm.url_len], url)) return bi;
    }
    return null;
}

fn toggleBookmark() void {
    const b = &state.app.browser;
    if (b.url_len == 0) return;
    const raw_url = b.url_buf[0..b.url_len];
    var safe_buf: [2048]u8 = undefined;
    const url = @import("../player/watch_history_pure.zig").credentialSafeIdentity(raw_url, &safe_buf);
    if (url.len == 0) return;
    if (findBookmark(url)) |bi| {
        const stmt = db.prepare("DELETE FROM browser_bookmarks WHERE url = ?1") orelse return;
        defer db.finalize(stmt);
        db.bindText(stmt, 1, url);
        _ = db.step(stmt);
        var i = bi;
        while (i + 1 < bookmark_count) : (i += 1) bookmarks[i] = bookmarks[i + 1];
        bookmark_count -= 1;
        state.showToast("Bookmark removed");
    } else {
        const stmt = db.prepare("INSERT OR REPLACE INTO browser_bookmarks (url, title) VALUES (?1, ?2)") orelse return;
        defer db.finalize(stmt);
        db.bindText(stmt, 1, url);
        db.bindText(stmt, 2, b.title[0..b.title_len]);
        _ = db.step(stmt);
        if (bookmark_count < bookmarks.len) {
            var i = bookmark_count;
            while (i > 0) : (i -= 1) bookmarks[i] = bookmarks[i - 1];
            const bm = &bookmarks[0];
            const ulen = @min(url.len, bm.url.len);
            @memcpy(bm.url[0..ulen], url[0..ulen]);
            bm.url_len = ulen;
            const tlen = @min(b.title_len, bm.text.len);
            @memcpy(bm.text[0..tlen], b.title[0..tlen]);
            bm.text_len = tlen;
            bookmark_count += 1;
        }
        state.showToast("Bookmarked");
    }
}

// ── Visit history (browser_history table; URL-bar autocomplete) ──

/// Upsert one visit. Only http(s) pages count; incognito never records.
fn recordVisit(url: []const u8, title: []const u8) void {
    if (builtin.is_test) test_visit_count += 1;
    if (state.app.incognito_mode) return;
    if (!std.mem.startsWith(u8, url, "http")) return;
    var safe_buf: [2048]u8 = undefined;
    const safe_url = @import("../player/watch_history_pure.zig").credentialSafeIdentity(url, &safe_buf);
    if (safe_url.len == 0) return;
    const stmt = db.prepare(
        \\INSERT INTO browser_history (url, title) VALUES (?1, ?2)
        \\ON CONFLICT(url) DO UPDATE SET
        \\  visits = visits + 1,
        \\  last_visit = strftime('%s','now'),
        \\  title = CASE WHEN excluded.title != '' THEN excluded.title ELSE title END
    ) orelse return;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, safe_url);
    db.bindText(stmt, 2, title);
    _ = db.step(stmt);
    hist_loaded = false; // autocomplete cache refreshes lazily
    recents_loaded = false;
}

/// (Re)load the top history rows for autocomplete — most-visited first, so
/// the pure ranking only has to break ties within this working set.
fn loadHistoryRows() void {
    if (hist_loaded) return;
    hist_loaded = true;
    hist_count = 0;
    const stmt = db.prepare("SELECT url, title FROM browser_history ORDER BY visits DESC, last_visit DESC LIMIT 64") orelse return;
    defer db.finalize(stmt);
    while (db.step(stmt) == db.c.SQLITE_ROW and hist_count < HIST_MAX) {
        db.copyColumn(stmt, 0, &hist_urls[hist_count], &hist_url_lens[hist_count]);
        db.copyColumn(stmt, 1, &hist_titles[hist_count], &hist_title_lens[hist_count]);
        if (hist_url_lens[hist_count] > 0) hist_count += 1;
    }
}

// ── Download handoff ──

/// Single, minimal handoff point from an intercepted page download into
/// Opal's downloads: record it in download_history (the Transfers › History
/// list) and fetch the file into the save dir on a worker thread. Kept as
/// ONE function so a future transfers-service enqueue API can slot in
/// without touching the bridge/reader plumbing.
fn enqueueBrowserDownload(url: []const u8, filename: []const u8) void {
    const S = struct {
        var busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
        var url_buf: [2048]u8 = undefined;
        var url_len: usize = 0;
        var path_buf: [1024]u8 = undefined;
        var path_len: usize = 0;
        var name_buf: [256]u8 = undefined;
        var name_len: usize = 0;

        fn worker() void {
            const Z = @This();
            defer Z.busy.store(false, .release);
            // Reliable-fetch seam: status-checked, atomic temp+rename, so a
            // failed/partial transfer never leaves a corrupt file behind.
            const res = @import("reliable_fetch.zig").download(Z.url_buf[0..Z.url_len], Z.path_buf[0..Z.path_len], .{ .timeout_secs = 600 });
            if (res.failure == .spawn) {
                logs.pushLog("error", "browser", "Download failed to start (curl missing?)", false);
                return;
            }
            const ok = res.ok();
            var mb: [320]u8 = undefined;
            const msg = std.fmt.bufPrint(&mb, "{s}: {s}", .{
                if (ok) "Download finished" else "Download failed",
                Z.name_buf[0..Z.name_len],
            }) catch "Download finished";
            logs.pushLog(if (ok) "info" else "error", "browser", msg, ok);
            state.wakeUi();
        }
    };

    if (url.len == 0 or url.len > S.url_buf.len) return;
    if (S.busy.load(.acquire)) {
        state.showToast("A browser download is already running");
        return;
    }

    var name_tmp: [256]u8 = undefined;
    const safe_name = pure.sanitizeFilename(filename, &name_tmp);

    const paths = @import("../core/paths.zig");
    var dir_buf: [512]u8 = undefined;
    const save_dir = if (state.app.save_path_len > 0)
        state.app.save_path_buf[0..state.app.save_path_len]
    else
        paths.defaultSavePath(&dir_buf);

    // Copy ALL inputs into the struct statics BEFORE spawning (CLAUDE.md).
    @memcpy(S.url_buf[0..url.len], url);
    S.url_len = url.len;
    const nn = @min(safe_name.len, S.name_buf.len);
    @memcpy(S.name_buf[0..nn], safe_name[0..nn]);
    S.name_len = nn;
    const full = std.fmt.bufPrint(&S.path_buf, "{s}/{s}", .{ save_dir, safe_name }) catch return;
    S.path_len = full.len;

    S.busy.store(true, .release);
    if (@import("../core/workers.zig").spawnLegacy(S.worker, .{})) |t| @import("../core/workers.zig").release(t) else |_| {
        S.busy.store(false, .release);
        logs.pushLog("error", "browser", "Could not start the download thread", false);
        return;
    }

    @import("history.zig").addDownloadHistory(safe_name, url);
    var tb: [300]u8 = undefined;
    if (std.fmt.bufPrint(&tb, "Downloading {s}", .{safe_name})) |msg| {
        state.showToast(msg);
    } else |_| {}
}

/// Apply a staged download event (reader thread → UI thread).
fn applyStagedDownload() void {
    var url_tmp: [2048]u8 = undefined;
    var name_tmp: [256]u8 = undefined;
    var url_len: usize = 0;
    var name_len: usize = 0;
    dl_stage_lock.lock();
    if (dl_stage_dirty) {
        dl_stage_dirty = false;
        url_len = dl_stage_url_len;
        @memcpy(url_tmp[0..url_len], dl_stage_url[0..url_len]);
        name_len = dl_stage_name_len;
        @memcpy(name_tmp[0..name_len], dl_stage_name[0..name_len]);
    }
    dl_stage_lock.unlock();
    if (url_len > 0) {
        // The aborted download also aborted the page's loading state.
        state.app.browser.is_loading.store(false, .release);
        enqueueBrowserDownload(url_tmp[0..url_len], name_tmp[0..name_len]);
    }
}

/// Escape + frame + send a navigate command (shared by navigate() and the
/// pending-URL flush in startBridgeThread — keeping the two paths identical).
fn sendNavigate(url: []const u8) void {
    var esc_buf: [4096]u8 = undefined;
    const esc_url = escapeJsonString(url, &esc_buf);
    var cmd_buf: [4200]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "{{\"cmd\":\"navigate\",\"url\":\"{s}\"}}", .{esc_url}) catch return;
    sendCommand(cmd);
}

/// Anti-block fetch: load `url` through the anti-detect browser on a dedicated
/// scrape page, wait out any Cloudflare / DDoS-Guard challenge, and copy the
/// unblocked HTML (or fetchapi text) into `out_buf`. Returns the slice, or null
/// on failure / timeout. SYNCHRONOUS — call ONLY from a scraper worker thread
/// (like curl today), never the UI thread; it blocks up to ~45s. One scrape
/// runs at a time (scrape_req_mutex). Starts the bridge if it isn't running.
/// POST variant of `fetchHtmlBlocking`. Same contract, same 45s ceiling: the
/// bridge navigates to `url` first so the origin's challenge clears and its
/// cookies are held, then POSTs `body` from inside that page context.
///
/// Exists because a GET-only unblock path is not enough for every site: EZTV
/// only emits magnet links in response to `layout=def_wlinks`, so an unblocked
/// GET returns the rows with none of the links.
pub fn fetchHtmlPostBlocking(url: []const u8, body: []const u8, out_buf: []u8) ?[]const u8 {
    return scrapeCommand(url, body, out_buf, null);
}

pub fn fetchHtmlBlocking(url: []const u8, out_buf: []u8) ?[]const u8 {
    return scrapeCommand(url, null, out_buf, null);
}

/// Cancellable admission/startup; issued scrapes drain their untagged response
/// before releasing the dedicated page so it cannot satisfy a newer request.
pub fn fetchHtmlWithCancellation(url: []const u8, body: ?[]const u8, out_buf: []u8, epoch: ?@import("../core/bounded_process.zig").CancelEpoch) ?[]const u8 {
    return scrapeCommand(url, body, out_buf, epoch);
}
fn scrapeCancelled(epoch: ?@import("../core/bounded_process.zig").CancelEpoch) bool {
    if (@import("../core/workers.zig").isQuitting()) return true;
    const token = epoch orelse return false;
    return switch (token) {
        .epoch32 => |e| e.value.load(.acquire) != e.expected,
        .epoch64 => |e| e.value.load(.acquire) != e.expected,
    };
}
fn scrapeCommand(url: []const u8, post_body: ?[]const u8, out_buf: []u8, cancel_epoch: ?@import("../core/bounded_process.zig").CancelEpoch) ?[]const u8 {
    if (url.len == 0 or url.len >= 2048 or scrapeCancelled(cancel_epoch)) return null;

    // Bring the bridge up if needed and wait (bounded ~20s) for it to be ready.
    if (!bridge_ready.load(.acquire)) {
        ensureBridge();
        var w: usize = 0;
        while (w < 200 and !bridge_ready.load(.acquire)) : (w += 1) {
            if (scrapeCancelled(cancel_epoch)) return null;
            io_g.sleep(100 * std.time.ns_per_ms);
        }
        if (!bridge_ready.load(.acquire)) return null;
    }

    // Serialize scrape requests — a single dedicated scrape page on the bridge.
    if (cancel_epoch != null) {
        var admission_polls: usize = 0;
        while (!scrape_req_mutex.tryLock()) : (admission_polls += 1) {
            if (scrapeCancelled(cancel_epoch) or admission_polls >= 450) return null;
            io_g.sleep(100 * std.time.ns_per_ms);
        }
    } else scrape_req_mutex.lock();
    defer scrape_req_mutex.unlock();
    if (scrapeCancelled(cancel_epoch)) return null;

    scrape_ready.store(false, .release);
    scrape_lock.lock();
    scrape_len = 0;
    scrape_err = false;
    scrape_lock.unlock();

    var esc_buf: [4096]u8 = undefined;
    const esc_url = escapeJsonString(url, &esc_buf);
    var cmd_buf: [8400]u8 = undefined;
    const cmd = if (post_body) |b| blk: {
        var body_esc: [4096]u8 = undefined;
        if (b.len >= body_esc.len / 2) return null; // escaping could overflow
        const esc_body = escapeJsonString(b, &body_esc);
        break :blk std.fmt.bufPrint(&cmd_buf, "{{\"cmd\":\"fetchpost\",\"url\":\"{s}\",\"body\":\"{s}\",\"wait\":15000}}", .{ esc_url, esc_body }) catch return null;
    } else std.fmt.bufPrint(&cmd_buf, "{{\"cmd\":\"fetchhtml\",\"url\":\"{s}\",\"wait\":15000}}", .{esc_url}) catch return null;
    sendCommand(cmd);

    // Poll for the 'H' frame / fetchhtml error (bounded: goto 25s + challenge
    // wait 15s + slack). Same publish/poll style as the bridge-startup wait.
    var waited: usize = 0;
    while (waited < 450) : (waited += 1) { // 450 * 100ms = 45s ceiling
        if (scrape_ready.load(.acquire)) break;
        io_g.sleep(100 * std.time.ns_per_ms);
    }
    if (!scrape_ready.load(.acquire) or scrapeCancelled(cancel_epoch)) return null;

    scrape_lock.lock();
    defer scrape_lock.unlock();
    if (scrape_err or scrape_len == 0) return null;
    const n = @min(scrape_len, out_buf.len);
    @memcpy(out_buf[0..n], scrape_buf[0..n]);
    return out_buf[0..n];
}

pub fn sendClickButton(x: f32, y: f32, button: []const u8) void {
    if (!bridge_ready.load(.acquire)) return;
    sendCommandFmt("{{\"cmd\":\"click\",\"x\":{d},\"y\":{d},\"button\":\"{s}\"}}", .{ @as(i32, @intFromFloat(x)), @as(i32, @intFromFloat(y)), button });
}

pub fn sendMouseMove(x: f32, y: f32) void {
    if (!bridge_ready.load(.acquire)) return;
    sendCommandFmt("{{\"cmd\":\"mousemove\",\"x\":{d},\"y\":{d}}}", .{ @as(i32, @intFromFloat(x)), @as(i32, @intFromFloat(y)) });
}

pub fn sendResize(w: u32, h: u32) void {
    if (!bridge_ready.load(.acquire)) return;
    sendCommandFmt("{{\"cmd\":\"resize\",\"w\":{d},\"h\":{d}}}", .{ w, h });
}

pub fn sendScroll(dy: f32) void {
    if (!bridge_ready.load(.acquire)) return;
    sendCommandFmt("{{\"cmd\":\"scroll\",\"dx\":0,\"dy\":{d}}}", .{@as(i32, @intFromFloat(dy * 100))});
}

pub fn sendKeypress(key: []const u8) void {
    if (!bridge_ready.load(.acquire)) return;
    var esc_buf: [4096]u8 = undefined;
    const esc_key = escapeJsonString(key, &esc_buf);
    sendCommandFmt("{{\"cmd\":\"keypress\",\"key\":\"{s}\"}}", .{esc_key});
}

pub fn sendType(text: []const u8) void {
    if (!bridge_ready.load(.acquire)) return;
    var esc_buf: [4096]u8 = undefined;
    const esc_text = escapeJsonString(text, &esc_buf);
    sendCommandFmt("{{\"cmd\":\"type\",\"text\":\"{s}\"}}", .{esc_text});
}

pub fn requestScreenshot() void {
    if (native.supported) {
        native.command(2);
        return;
    }
    if (!bridge_ready.load(.acquire)) return;
    sendCommand("{\"cmd\":\"screenshot\"}");
}

pub fn goBack() void {
    if (native.supported) {
        native.command(0);
        return;
    }
    if (!bridge_ready.load(.acquire)) return;
    sendCommand("{\"cmd\":\"back\"}");
}

pub fn goForward() void {
    if (native.supported) {
        native.command(1);
        return;
    }
    if (!bridge_ready.load(.acquire)) return;
    sendCommand("{\"cmd\":\"forward\"}");
}

pub fn killBridge() void {
    if (bridge_process) |*proc| {
        // Send quit command gracefully
        if (proc.stdin) |*stdin| {
            @import("../core/io_global.zig").writeAll(stdin, "{\"cmd\":\"quit\"}\n") catch {};
        }
        @import("../core/io_global.zig").sleep(500 * std.time.ns_per_ms);
        _ = proc.kill() catch {};
        bridge_process = null;
    }
    bridge_ready.store(false, .release);
    bridge_starting.store(false, .release);
}

const enums = @import("dvui").enums;

/// Map dvui Key enum to Playwright key name string
fn mapKeyToPlaywright(key: enums.Key) ?[]const u8 {
    return switch (key) {
        .enter => "Enter",
        .backspace => "Backspace",
        .tab => "Tab",
        .escape => "Escape",
        .space => "Space",
        .delete => "Delete",
        .home => "Home",
        .end => "End",
        .page_up => "PageUp",
        .page_down => "PageDown",
        .left => "ArrowLeft",
        .right => "ArrowRight",
        .up => "ArrowUp",
        .down => "ArrowDown",
        .a => "a",
        .b => "b",
        .c => "c",
        .d => "d",
        .e => "e",
        .f => "f",
        .g => "g",
        .h => "h",
        .i => "i",
        .j => "j",
        .k => "k",
        .l => "l",
        .m => "m",
        .n => "n",
        .o => "o",
        .p => "p",
        .q => "q",
        .r => "r",
        .s => "s",
        .t => "t",
        .u => "u",
        .v => "v",
        .w => "w",
        .x => "x",
        .y => "y",
        .z => "z",
        .zero => "0",
        .one => "1",
        .two => "2",
        .three => "3",
        .four => "4",
        .five => "5",
        .six => "6",
        .seven => "7",
        .eight => "8",
        .nine => "9",
        .minus => "-",
        .equal => "=",
        .left_bracket => "[",
        .right_bracket => "]",
        .backslash => "\\",
        .semicolon => ";",
        .apostrophe => "'",
        .comma => ",",
        .period => ".",
        .slash => "/",
        .grave => "`",
        .f1 => "F1",
        .f2 => "F2",
        .f3 => "F3",
        .f4 => "F4",
        .f5 => "F5",
        .f6 => "F6",
        .f7 => "F7",
        .f8 => "F8",
        .f9 => "F9",
        .f10 => "F10",
        .f11 => "F11",
        .f12 => "F12",
        else => null,
    };
}

// ── Texture management ──

fn updateFrameTexture() void {
    frame_lock.lock();
    defer frame_lock.unlock();

    if (!frame_dirty.load(.acquire)) return;
    frame_dirty.store(false, .release);

    // RGBA was decoded on the reader thread — this is only a GPU upload.
    const pixels = frame_pixels orelse return;
    const uw = frame_pix_w;
    const uh = frame_pix_h;
    const count = @as(usize, uw) * @as(usize, uh);
    if (count == 0 or pixels.len != count * 4) return;

    const pma: []const dvui.Color.PMA = @as([*]const dvui.Color.PMA, @ptrCast(@alignCast(pixels.ptr)))[0..count];

    if (frame_texture != null and frame_w == uw and frame_h == uh) {
        // Same dims — in-place update, no texture churn.
        dvui.Texture.update(&frame_texture.?, pma) catch {
            frame_texture.?.destroyLater();
            frame_texture = dvui.textureCreate(pma, .{ .width = uw, .height = uh, .format = .rgba_32, .interpolation = .linear, .wrap_u = .clamp, .wrap_v = .clamp }) catch null;
        };
    } else {
        if (frame_texture) |old| old.destroyLater();
        frame_texture = dvui.textureCreate(pma, .{ .width = uw, .height = uh, .format = .rgba_32, .interpolation = .linear, .wrap_u = .clamp, .wrap_v = .clamp }) catch null;
    }
    frame_w = uw;
    frame_h = uh;
}

/// Apply reader-thread nav updates on the UI thread. The URL is skipped while
/// the address bar has focus — an SPA pushState firing mid-edit must not
/// clobber what the user is typing (the title still updates).
fn applyStagedNav(b: *@TypeOf(state.app.browser)) void {
    nav_stage_lock.lock();
    defer nav_stage_lock.unlock();
    if (!nav_stage_dirty) return;

    if (nav_stage_title_len > 0) {
        @memcpy(b.title[0..nav_stage_title_len], nav_stage_title[0..nav_stage_title_len]);
        b.title_len = nav_stage_title_len;
    }
    if (nav_stage_url_len > 0 and !url_bar_focused) {
        const ulen = @min(nav_stage_url_len, b.url_buf.len - 1);
        @memcpy(b.url_buf[0..ulen], nav_stage_url[0..ulen]);
        b.url_buf[ulen] = 0; // sliceTo(0) must not see a stale tail
        b.url_len = ulen;
    }
    // URL held back while focused stays staged (dirty) so it applies once the
    // user leaves the field without submitting.
    nav_stage_dirty = url_bar_focused and nav_stage_url_len > 0;

    if (nav_stage_url_len > 0) {
        const staged = nav_stage_url[0..nav_stage_url_len];

        // Record the visit ONCE per navigation (the stage can stay dirty for
        // many frames while the URL bar is focused — dedup per live document).
        const new_visit = if (native.supported) browser_tabs.current().recordVisit(staged) else !std.mem.eql(u8, staged, last_visit_url[0..last_visit_url_len]);
        if (new_visit) {
            const vn = @min(staged.len, last_visit_url.len);
            @memcpy(last_visit_url[0..vn], staged[0..vn]);
            last_visit_url_len = vn;
            recordVisit(staged, nav_stage_title[0..nav_stage_title_len]);

            // Per-site zoom: entering a different site swaps in its persisted
            // factor (default 1.0).
            const host = pure.urlHost(staged);
            if (!std.mem.eql(u8, host, zoom_host[0..zoom_host_len])) {
                const hn = @min(host.len, zoom_host.len);
                @memcpy(zoom_host[0..hn], host[0..hn]);
                zoom_host_len = hn;
                zoom_level = loadZoomFor(zoom_host[0..zoom_host_len]) orelse 1.0;
                // The page just loaded at zoom 1.0 — a site stored at 1.0
                // needs no command; a zoomed site gets it re-applied below.
            }
        }
    }

    // CSS zoom is per-document — re-apply after every navigation.
    if (native.supported or zoom_level != 1.0) sendZoom(zoom_level);
}

// ══════════════════════════════════════════════════════════
// Pane Rendering
// ══════════════════════════════════════════════════════════

pub fn renderContent() void {
    var root = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
    defer root.deinit();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    renderToolbar();
    row.deinit();
    renderPageContent();
}

/// The shell can place browser navigation in its existing top bar.
var address_rect_for_test: dvui.Rect.Physical = .{};
pub fn addressBoundsForTest() dvui.Rect.Physical {
    return address_rect_for_test;
}
pub fn renderToolbar() void {
    if (comptime native.supported) ensureTabs();
    const b = &state.app.browser;
    const icons = @import("icons");
    const toolbar_width = dvui.windowRect().w / state.app.ui_scale;
    const tiny_toolbar = toolbar_width < 500;

    if (comptime native.supported) {
        if (native.api.opal_browser_has_focus() != 0) {
            url_bar_focused = false;
            // Yield SDL's field editor as well as our URL-editing flag.
            dvui.focusWidget(null, null, null);
        }
        var error_text: [256]u8 = @splat(0);
        var loading: c_int = 0;
        var found: c_int = -1;
        nav_stage_lock.lock();
        const flags = native.api.opal_browser_poll(&nav_stage_url, nav_stage_url.len, &nav_stage_title, nav_stage_title.len, &error_text, error_text.len, &loading, &found);
        if (flags & 1 != 0) {
            nav_stage_url_len = std.mem.sliceTo(&nav_stage_url, 0).len;
            nav_stage_title_len = std.mem.sliceTo(&nav_stage_title, 0).len;
            nav_stage_dirty = true;
            b.is_loading.store(loading != 0, .release);
        }
        nav_stage_lock.unlock();
        if (flags & 2 != 0) native.focus_address = true;
        if (flags & 4 != 0) {
            find_open = true;
            native.focus_find = true;
        }
        if (flags & 8 != 0) state.app.command_palette_open = true;
        if (flags & 64 != 0) {
            var target: [2048]u8 = @splat(0);
            if (native.api.opal_browser_tab_requested(&target, target.len) != 0) newTab(std.mem.sliceTo(&target, 0));
        }
        if (flags & 256 != 0) newTab("");
        if (flags & 512 != 0) closeTab(browser_tabs.current().id);
        if (flags & 1024 != 0) cycleTab(false);
        if (flags & 2048 != 0) cycleTab(true);
        if (flags & 16 != 0) find_count.store(found, .release);
        if (flags & 32 != 0) reader_len = native.api.opal_browser_reader(&reader_buf, reader_buf.len);
        if (flags & 1 != 0 and error_text[0] != 0) state.showToast(std.mem.sliceTo(&error_text, 0));
    }

    // Apply reader-thread nav updates (URL bar text + title) on the UI thread.
    applyStagedNav(b);

    // Intercepted downloads → Opal's downloader (staged by the reader thread).
    applyStagedDownload();

    // Reader-overlay text staged by the reader thread → UI copy.
    {
        reader_lock.lock();
        if (reader_stage_dirty) {
            reader_stage_dirty = false;
            reader_len = @min(reader_stage_len, reader_buf.len);
            @memcpy(reader_buf[0..reader_len], reader_stage[0..reader_len]);
        }
        reader_lock.unlock();
    }

    // Loading watchdog: if the bridge never answers (missing camoufox, crashed
    // worker), stop the loading indicator instead of animating it — and its
    // dvui.refresh loop — forever.
    if (b.is_loading.load(.acquire)) {
        const since = loading_since_ms.load(.acquire);
        if (since > 0 and io_g.milliTimestamp() - since > LOADING_TIMEOUT_MS) {
            b.is_loading.store(false, .release);
            logs.pushLog("error", "browser", "Navigation timed out — browser engine not responding", false);
        }
    }

    // Returning to this tab after it was hidden → poke the bridge for a fresh
    // frame (the pump idles out after 2 min of silence; a stale page may have
    // updated underneath). Cheap: the bridge dedups unchanged frames by hash.
    {
        const S = struct {
            var last_seen_ms: i64 = 0;
        };
        const now_ms = io_g.milliTimestamp();
        if (!native.supported and now_ms - S.last_seen_ms > 2000 and bridge_ready.load(.acquire)) requestScreenshot();
        S.last_seen_ms = now_ms;
    }

    // URL bar with icon buttons
    {
        var url_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .gravity_y = 0.5,
            .padding = .{ .x = 6, .w = 6 },
            .background = false,
            .color_fill = .{ .color = theme.transparent },
        });
        defer url_row.deinit();

        const icon_btn_style = dvui.Options{
            .gravity_y = 0.5,
            .color_fill = .{ .color = theme.transparent },
            .color_text = .{ .color = theme.colors.text_secondary },
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 3, .y = 2, .w = 3, .h = 2 },
            .margin = .{ .x = 1, .y = 0, .w = 1, .h = 0 },
        };

        // Back
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"chevron-left", .{}, .{}, icon_btn_style)) {
            goBack();
        }

        // Forward
        if (!tiny_toolbar and dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"chevron-right", .{}, .{}, icon_btn_style)) {
            goForward();
        }

        // Refresh
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"rotate-cw", .{}, .{}, icon_btn_style)) {
            requestScreenshot();
        }

        // Status indicator: spinner while navigating/starting, check when ready
        if (!tiny_toolbar) {
            if (b.is_loading.load(.acquire) or bridge_starting.load(.acquire)) {
                dvui.spinner(@src(), .{
                    .id_extra = 99,
                    .color_text = .{ .color = theme.colors.accent },
                    .min_size_content = .{ .w = 14, .h = 14 },
                    .padding = .{ .x = 2, .y = 2, .w = 2, .h = 2 },
                    .gravity_y = 0.5,
                });
            } else if (native.supported or bridge_ready.load(.acquire)) {
                dvui.icon(@src(), "browser-ready", icons.tvg.lucide.@"circle-check", .{}, .{
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.colors.accent },
                    .min_size_content = .{ .w = 14, .h = 14 },
                    .padding = .{ .x = 2, .y = 2, .w = 2, .h = 2 },
                });
            }
        }

        // URL input — manual TextEntryWidget so dvui.suggestion can own the
        // event pass (↑/↓ move the dropdown highlight, Enter commits, Esc
        // closes); te.processEvents must NOT run (see youtube.zig's search).
        var te = dvui.widgetAlloc(dvui.TextEntryWidget);
        te.init(@src(), .{ .text = .{ .buffer = &b.url_buf } }, .{
            .expand = .horizontal,
            .gravity_y = 0.5,
            .min_size_content = .{ .w = if (tiny_toolbar) 32 else 72, .h = 18 },
            .color_fill = .{ .color = theme.colors.bg_elevated },
            .color_border = .{ .color = theme.colors.border_strong },
            .color_text = .{ .color = theme.colors.text_primary },
            .border = dvui.Rect.all(1),
            .corners = theme.dims.rad_xl,
            .margin = .{ .x = 3, .y = 0, .w = 3, .h = 0 },
            .padding = .{ .x = 10, .y = 4, .w = 10, .h = 4 },
        });
        if (native.focus_address) {
            dvui.focusWidget(te.data().id, null, null);
            native.focus_address = false;
        }
        var sug = dvui.suggestion(te, .{ .open_on_focus = false, .open_on_text_change = true });
        te.draw();
        if (@import("builtin").is_test) address_rect_for_test = te.data().borderRectScale().r;

        // History autocomplete: rank the cached top-visited rows against the
        // typed text (browser_pure.historyMatchScore) and offer the best 5.
        var nav_pick: ?usize = null;
        {
            const q = std.mem.sliceTo(&b.url_buf, 0);
            var picks: [5]usize = undefined;
            var scores: [5]u32 = .{ 0, 0, 0, 0, 0 };
            var npicks: usize = 0;
            if (q.len >= 2 and url_bar_focused) {
                loadHistoryRows();
                for (0..hist_count) |hi| {
                    const hurl = hist_urls[hi][0..hist_url_lens[hi]];
                    // The page the user is already on is not a suggestion.
                    if (std.mem.eql(u8, hurl, q)) continue;
                    const sc = pure.historyMatchScore(q, hurl, hist_titles[hi][0..hist_title_lens[hi]]);
                    if (sc == 0) continue;
                    // Insertion sort into the top-5 (rows arrive most-visited
                    // first, so equal scores keep the more-visited row).
                    var ins: usize = npicks;
                    while (ins > 0 and scores[ins - 1] < sc) : (ins -= 1) {}
                    if (ins >= picks.len) continue;
                    var mv: usize = @min(npicks, picks.len - 1);
                    while (mv > ins) : (mv -= 1) {
                        picks[mv] = picks[mv - 1];
                        scores[mv] = scores[mv - 1];
                    }
                    picks[ins] = hi;
                    scores[ins] = sc;
                    if (npicks < picks.len) npicks += 1;
                }
            }
            if (npicks == 0) sug.close();
            if (npicks > 0 and sug.dropped()) {
                for (picks[0..npicks]) |hi| {
                    var disp_buf: [96]u8 = undefined;
                    var disp: []const u8 = hist_urls[hi][0..hist_url_lens[hi]];
                    if (std.mem.indexOf(u8, disp, "://")) |sp| disp = disp[sp + 3 ..];
                    const safe_disp = safeUtf8Buf(disp[0..@min(disp.len, 88)], &disp_buf);
                    if (sug.addChoiceLabel(safe_disp)) nav_pick = hi;
                }
            }
        }
        sug.deinit();
        const enter_pressed = te.enter_pressed;
        // While the user is editing the address, staged nav updates must not
        // overwrite their typing (applyStagedNav checks this each frame).
        url_bar_focused = dvui.focusedWidgetId() == te.data().id;
        if (comptime native.supported) {
            if (native.api.opal_browser_has_focus() != 0) url_bar_focused = false;
        }
        if (b.title_len > 0) {
            var title: [256]u8 = undefined;
            @import("../ui/components.zig").tip(@src(), te.data().*, safeUtf8Buf(b.title[0..b.title_len], &title));
        }
        te.deinit();
        if (nav_pick) |hi| {
            var nav_buf: [512]u8 = undefined;
            const n = hist_url_lens[hi];
            @memcpy(nav_buf[0..n], hist_urls[hi][0..n]);
            navigate(nav_buf[0..n]);
        }

        // Go (play icon)
        const clicked_go = !tiny_toolbar and dvui.buttonIcon(@src(), "", icons.tvg.lucide.play, .{}, .{}, .{
            .gravity_y = 0.5,
            .color_fill = .{ .color = theme.colors.accent },
            .color_text = .{ .color = dvui.Color.white },
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 4, .y = 3, .w = 4, .h = 3 },
            .margin = .{ .x = 1, .y = 0, .w = 1, .h = 0 },
        });
        if (clicked_go or enter_pressed) {
            const input_text = std.mem.sliceTo(&b.url_buf, 0);
            if (input_text.len > 0) {
                // Smart address bar: URLs pass through, bare hosts get https://,
                // anything else becomes a web search (browser_pure logic).
                var addr_buf: [2048]u8 = undefined;
                const resolved = pure.resolveAddress(input_text, &addr_buf);
                if (resolved.len > 0) navigate(resolved);
            }
        }

        if (native.supported) if (native.render_chrome) |render| render(.toolbar);

        if (toolbar_width < 1100) {
            var menu = dvui.menu(@src(), .horizontal, .{ .gravity_y = 0.5 });
            defer menu.deinit();
            if (dvui.menuItemIcon(@src(), "Page tools", icons.tvg.lucide.ellipsis, .{ .submenu = true }, icon_btn_style)) |r| {
                var popup = dvui.floatingMenu(@src(), .{ .from = r }, .{ .color_fill = .{ .color = theme.colors.bg_surface }, .color_border = .{ .color = theme.colors.border_subtle } });
                defer popup.deinit();
                var tools = dvui.box(@src(), .{ .dir = .horizontal }, .{ .padding = dvui.Rect.all(4), .background = true, .color_fill = .{ .color = theme.colors.bg_surface } });
                defer tools.deinit();
                renderPageTools(icon_btn_style);
            }
        } else renderPageTools(icon_btn_style);
    }
}

fn renderPageTools(icon_btn_style: dvui.Options) void {
    const b = &state.app.browser;
    const icons = @import("icons");
    if (dvui.windowRect().w / state.app.ui_scale < 500) {
        if (dvui.buttonIcon(@src(), "Forward", icons.tvg.lucide.@"chevron-right", .{}, .{}, icon_btn_style)) goForward();
    }
    // Bookmark star — gold when the current page is bookmarked.
    if (b.url_len > 0) {
        const bookmarked = findBookmark(b.url_buf[0..b.url_len]) != null;
        var star_wd: dvui.WidgetData = undefined;
        var star_style = icon_btn_style;
        star_style.id_extra = 119;
        star_style.data_out = &star_wd;
        if (bookmarked) star_style.color_text = .{ .color = theme.colors.warning };
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.star, .{}, .{}, star_style)) {
            toggleBookmark();
        }
        @import("../ui/components.zig").tipId(@src(), star_wd, if (bookmarked) "Remove bookmark" else "Bookmark this page", 119);
    }

    // Copy current URL
    if (b.url_len > 0) {
        var copy_wd: dvui.WidgetData = undefined;
        var copy_style = icon_btn_style;
        copy_style.id_extra = 120;
        copy_style.data_out = &copy_wd;
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.copy, .{}, .{}, copy_style)) {
            dvui.clipboardTextSet(b.url_buf[0..b.url_len]);
            state.showToast("URL copied");
        }
        @import("../ui/components.zig").tipId(@src(), copy_wd, "Copy URL", 120);
    }

    // Open the current page in the media player (yt-dlp handles most
    // video pages) — the browse-to-watch handoff in one click.
    if (b.url_len > 0) {
        var mpv_wd: dvui.WidgetData = undefined;
        var mpv_style = icon_btn_style;
        mpv_style.id_extra = 121;
        mpv_style.data_out = &mpv_wd;
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"monitor-play", .{}, .{}, mpv_style)) {
            var url_copy: [2048]u8 = undefined;
            @memcpy(url_copy[0..b.url_len], b.url_buf[0..b.url_len]);
            state.showToast("Opening in player...");
            loadContentDirect(url_copy[0..b.url_len]);
        }
        @import("../ui/components.zig").tipId(@src(), mpv_wd, "Play this page in the media player", 121);
    }

    // Zoom out / in (Cmd/Ctrl - and + work too; Cmd/Ctrl 0 resets)
    {
        var zo_style = icon_btn_style;
        zo_style.id_extra = 123;
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"zoom-out", .{}, .{}, zo_style)) {
            setZoom(zoom_level - 0.1);
        }
        var zi_style = icon_btn_style;
        zi_style.id_extra = 124;
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"zoom-in", .{}, .{}, zi_style)) {
            setZoom(zoom_level + 0.1);
        }
    }

    // Reader — extract the page's text into a scrollable overlay.
    if (b.url_len > 0) {
        var rd_wd: dvui.WidgetData = undefined;
        var rd_style = icon_btn_style;
        rd_style.id_extra = 125;
        rd_style.data_out = &rd_wd;
        if (reader_open) rd_style.color_text = .{ .color = theme.colors.accent };
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"book-open", .{}, .{}, rd_style)) {
            if (reader_open) {
                reader_open = false;
            } else {
                reader_open = true;
                reader_len = 0; // stale text from the previous page hides
                requestReadText();
            }
        }
        @import("../ui/components.zig").tipId(@src(), rd_wd, "Reader: extract page text", 125);
    }
}

pub fn renderPageContent() void {
    const b = &state.app.browser;
    const icons = @import("icons");
    var root = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
    defer root.deinit();

    // ── Find-in-page bar (Cmd/Ctrl+F; Enter = next match; Esc closes) ──
    if (find_open) {
        var frow = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = .{ .x = 6, .y = 3, .w = 6, .h = 3 },
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_surface },
        });
        defer frow.deinit();

        dvui.icon(@src(), "find", icons.tvg.lucide.search, .{}, .{
            .color_text = .{ .color = theme.colors.text_secondary },
            .min_size_content = .{ .w = 13, .h = 13 },
            .gravity_y = 0.5,
            .margin = .{ .x = 2, .y = 0, .w = 6, .h = 0 },
        });

        var fte = dvui.textEntry(@src(), .{ .text = .{ .buffer = &find_buf }, .placeholder = "Find in page…" }, .{
            .min_size_content = .{ .w = 260, .h = 16 },
            .color_fill = .{ .color = theme.colors.bg_elevated },
            .color_text = .{ .color = theme.colors.text_primary },
            .border = dvui.Rect.all(1),
            .color_border = .{ .color = theme.colors.border_strong },
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 8, .y = 3, .w = 8, .h = 3 },
            .gravity_y = 0.5,
        });
        const find_enter = fte.enter_pressed;
        // New text → the old result is stale; hide the count until the bridge
        // answers the next search.
        if (native.focus_find) {
            dvui.focusWidget(fte.data().id, null, null);
            native.focus_find = false;
        }
        if (fte.text_changed) find_count.store(-1, .release);
        fte.deinit();

        const nav_btn_style = dvui.Options{
            .color_fill = .{ .color = theme.transparent },
            .color_text = .{ .color = theme.colors.text_secondary },
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 3, .y = 2, .w = 3, .h = 2 },
            .gravity_y = 0.5,
        };
        var prev_style = nav_btn_style;
        prev_style.id_extra = 129;
        const prev_clicked = dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"chevron-left", .{}, .{}, prev_style);
        var next_style = nav_btn_style;
        next_style.id_extra = 130;
        const next_clicked = dvui.buttonIcon(@src(), "", icons.tvg.lucide.@"chevron-right", .{}, .{}, next_style);
        if (next_clicked or prev_clicked or find_enter) {
            const t = std.mem.sliceTo(&find_buf, 0);
            if (t.len > 0) sendFind(t, prev_clicked);
        }

        // Match count from the last bridge response ("N matches" / "No matches").
        {
            const cnt = find_count.load(.acquire);
            if (cnt == 0) {
                _ = dvui.label(@src(), "No matches", .{}, .{
                    .id_extra = 132,
                    .color_text = .{ .color = theme.colors.text_tertiary },
                    .gravity_y = 0.5,
                    .padding = .{ .x = 6, .y = 0, .w = 6, .h = 0 },
                });
            } else if (cnt > 0) {
                _ = dvui.label(@src(), if (native.supported) "Match found" else "{d} match{s}", if (native.supported) .{} else .{ cnt, if (cnt == 1) "" else "es" }, .{
                    .id_extra = 133,
                    .color_text = .{ .color = theme.colors.text_secondary },
                    .gravity_y = 0.5,
                    .padding = .{ .x = 6, .y = 0, .w = 6, .h = 0 },
                });
            }
        }

        var close_style = nav_btn_style;
        close_style.id_extra = 131;
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.x, .{}, .{}, close_style)) {
            find_open = false;
        }
    }

    if (native.supported) if (native.render_chrome) |render| render(.panel);

    // Loading state — a slim indeterminate sweep under the URL bar. The
    // previous page stays visible underneath (browser-style), instead of the
    // whole pane blanking to a "Loading..." label. Only while the engine can
    // actually make progress — a sweep animating over "engine not started"
    // read as a stuck red line.
    if (b.is_loading.load(.acquire) and (native.supported or bridge_ready.load(.acquire) or bridge_starting.load(.acquire))) {
        renderLoadingBar();
        state.wakeUi();
    }

    // ── Frame rendering or landing page ──

    if (comptime native.supported) {
        if (reader_open) renderReaderOverlay() else {
            var pane = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true, .color_fill = .{ .color = theme.colors.bg_deep } });
            defer pane.deinit();
            const r = pane.data().contentRectScale().r;
            const wr = dvui.windowRectPixels();
            native.present(@ptrCast(dvui.currentWindow().backend.impl.window), .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, wr.w, wr.h);
            if (isStartPage()) {
                native.presented = false;
                if (native.render_chrome) |render| render(.start);
            }
        }
        return;
    }

    // Update texture from latest frame
    updateFrameTexture();

    if (reader_open) {
        renderReaderOverlay();
    } else if (frame_texture) |tex| {
        // Render the browser frame as a full-pane image
        var img_box = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_deep },
        });
        defer img_box.deinit();

        _ = dvui.image(@src(), .{ .source = .{ .texture = tex } }, .{
            .expand = .both,
            .gravity_x = 0.5,
            .gravity_y = 0.0,
        });

        // ── Input forwarding ──
        // Guards: skip events other widgets already handled (typing in the
        // URL bar must not leak into the page — it used to double-fire), and
        // skip mouse events belonging to floating windows (pickers, modals).
        const rs = img_box.data().contentRectScale();
        const rect = rs.r;
        const fw: f32 = @floatFromInt(frame_w);
        const fh: f32 = @floatFromInt(frame_h);
        var wheel_accum: f32 = 0;

        for (dvui.events()) |*e| {
            if (e.handled) continue;
            switch (e.evt) {
                .mouse => |mouse| {
                    if (mouse.floating_win != dvui.subwindowCurrentId()) continue;
                    const mx = mouse.p.x - rect.x;
                    const my = mouse.p.y - rect.y;
                    const inside = mx >= 0 and my >= 0 and mx < rect.w and my < rect.h;
                    if (!inside) continue;
                    const sx = mx * fw / rect.w;
                    const sy = my * fh / rect.h;
                    switch (mouse.action) {
                        .press => {
                            switch (mouse.button) {
                                .left => sendClickButton(sx, sy, "left"),
                                .right => sendClickButton(sx, sy, "right"),
                                .middle => sendClickButton(sx, sy, "middle"),
                                else => continue,
                            }
                            e.handled = true;
                        },
                        .wheel_y => |wy| {
                            // Coalesce: a trackpad emits many wheel events per
                            // frame — one combined scroll command per frame.
                            wheel_accum += wy;
                            e.handled = true;
                        },
                        .position => {
                            // Hover pass-through (throttled) — page dropdowns,
                            // hover previews and cursor feedback come alive.
                            const HS = struct {
                                var last_ms: i64 = 0;
                                var last_x: f32 = -1e9;
                                var last_y: f32 = -1e9;
                            };
                            const now_ms = io_g.milliTimestamp();
                            const moved = @abs(mouse.p.x - HS.last_x) > 3 or @abs(mouse.p.y - HS.last_y) > 3;
                            if (moved and now_ms - HS.last_ms >= 50) {
                                HS.last_ms = now_ms;
                                HS.last_x = mouse.p.x;
                                HS.last_y = mouse.p.y;
                                sendMouseMove(sx, sy);
                            }
                        },
                        else => {},
                    }
                },
                .key => |key| {
                    if (key.action != .down and key.action != .repeat) continue;
                    const mod = key.mod;
                    const chord = mod.command() or mod.control();
                    // Local browser shortcuts — handled here, never forwarded.
                    if (chord and key.code == .f) {
                        find_open = true;
                        find_count.store(-1, .release);
                        e.handled = true;
                        continue;
                    }
                    if (chord and (key.code == .equal or key.code == .minus or key.code == .zero)) {
                        setZoom(switch (key.code) {
                            .equal => zoom_level + 0.1,
                            .minus => zoom_level - 0.1,
                            else => 1.0,
                        });
                        e.handled = true;
                        continue;
                    }
                    if (key.code == .escape and find_open) {
                        find_open = false;
                        e.handled = true;
                        continue;
                    }
                    if (mapKeyToPlaywright(key.code)) |base| {
                        // Plain printable keys arrive again as text events —
                        // forwarding both double-typed every character. Only
                        // navigation keys and chords go through keypress.
                        if (pure.shouldForwardKeypress(base, mod.control(), mod.command(), mod.alt())) {
                            var combo_buf: [64]u8 = undefined;
                            const combo = pure.composeKeyCombo(base, mod.control(), mod.command(), mod.alt(), mod.shift(), &combo_buf);
                            sendKeypress(combo);
                            e.handled = true;
                        }
                    }
                },
                .text => |text| {
                    switch (text.action) {
                        .value => |val| {
                            if (val.txt.len > 0) {
                                sendType(val.txt);
                                e.handled = true;
                            }
                        },
                        else => {},
                    }
                },
                else => {},
            }
        }
        if (wheel_accum != 0) sendScroll(wheel_accum);

        // Keep the remote viewport matched to the pane (LOGICAL pixels — CSS
        // px map 1:1 to dvui points, so page text renders at normal size and
        // the frame fills the pane without stretching).
        if (rs.s > 0) maybeSyncViewport(rect.w / rs.s, rect.h / rs.s);
    } else {
        // Landing page — no frame yet. expand=.both fills the space BELOW the
        // URL bar; do NOT add gravity_y here — gravity on an expanded box makes
        // it claim the full parent height and draw its fill over the URL bar.
        var empty = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_deep },
            .padding = .{ .x = 0, .y = 12, .w = 0, .h = 0 },
        });
        defer empty.deinit();

        _ = dvui.label(@src(), "Opal Browser", .{}, .{
            .color_text = .{ .color = theme.colors.text_primary },
            .gravity_x = 0.5,
            .padding = .{ .x = 0, .y = 0, .w = 0, .h = 6 },
        });

        if (bridge_ready.load(.acquire)) {
            _ = dvui.label(@src(), "Powered by {s} — {s}", .{ engineDisplayName(active_engine), switch (active_engine) {
                .camoufox => "Anti-detect Firefox",
                .cloakbrowser => "Anti-detect Chromium",
            } }, .{
                .id_extra = 3,
                .color_text = .{ .color = theme.colors.accent },
                .gravity_x = 0.5,
                .padding = .{ .x = 0, .y = 0, .w = 0, .h = 2 },
            });
            _ = dvui.label(@src(), "Real browser rendering · Cloudflare bypass · Full JS support", .{}, .{
                .id_extra = 6,
                .color_text = .{ .color = theme.colors.text_secondary },
                .gravity_x = 0.5,
                .padding = .{ .x = 0, .y = 0, .w = 0, .h = 8 },
            });
        } else if (bridge_starting.load(.acquire)) {
            _ = dvui.label(@src(), "Starting the {s} browser engine...", .{engineDisplayName(active_engine)}, .{
                .id_extra = 3,
                .color_text = .{ .color = theme.colors.text_secondary },
                .gravity_x = 0.5,
                .padding = .{ .x = 0, .y = 0, .w = 0, .h = 2 },
            });
        } else {
            renderEngineStatus();
        }

        _ = dvui.label(@src(), "Enter a URL above to browse — or type a search", .{}, .{
            .id_extra = 5,
            .color_text = .{ .color = theme.colors.text_secondary },
            .gravity_x = 0.5,
            .padding = .{ .x = 0, .y = 4, .w = 0, .h = 4 },
        });
        _ = dvui.label(@src(), "Videos auto-route to MPV · Comics to viewer · Web to browser", .{}, .{
            .id_extra = 7,
            .color_text = .{ .color = theme.colors.text_tertiary },
            .gravity_x = 0.5,
        });

        renderBookmarksSection();
        renderQuickLaunch(b);

        // Auto-start bridge on first render if not started
        ensureBridge();
    }
}

/// Landing-page engine status: install CTA with LIVE progress when the
/// Camoufox venv is missing, plain status otherwise. The installer streams
/// pip/download output line-by-line into the label.
fn renderEngineStatus() void {
    const inst: InstallState = @fromBackingInt(@intCast(install_state.load(.acquire)));

    if (inst == .running) {
        var prow = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = 10, .gravity_x = 0.5 });
        defer prow.deinit();
        dvui.spinner(@src(), .{
            .color_text = .{ .color = theme.colors.accent },
            .min_size_content = .{ .w = 13, .h = 13 },
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = 8, .h = 0 },
        });
        install_lock.lock();
        var mbuf: [280]u8 = undefined;
        const msg = safeUtf8Buf(install_msg[0..install_msg_len], &mbuf);
        install_lock.unlock();
        _ = dvui.label(@src(), "{s}", .{msg}, .{
            .id_extra = 11,
            .color_text = .{ .color = theme.colors.text_secondary },
            .gravity_y = 0.5,
        });
        return;
    }

    if (!engineInstalled()) {
        _ = dvui.label(@src(), "Browser engine not installed", .{}, .{
            .id_extra = 3,
            .color_text = .{ .color = theme.colors.text_secondary },
            .gravity_x = 0.5,
            .padding = .{ .x = 0, .y = 0, .w = 0, .h = 2 },
        });
        if (inst == .failed) {
            install_lock.lock();
            var mbuf: [280]u8 = undefined;
            const msg = safeUtf8Buf(install_msg[0..install_msg_len], &mbuf);
            install_lock.unlock();
            _ = dvui.label(@src(), "{s}", .{msg}, .{
                .id_extra = 12,
                .color_text = .{ .color = theme.colors.danger },
                .gravity_x = 0.5,
                .padding = .{ .x = 0, .y = 2, .w = 0, .h = 2 },
            });
        }
        if (dvui.button(@src(), if (inst == .failed) "Retry install" else "Install browser engine (~200 MB)", .{}, .{
            .id_extra = 13,
            .gravity_x = 0.5,
            .margin = .{ .x = 0, .y = 8, .w = 0, .h = 8 },
            .color_fill = .{ .color = theme.colors.accent },
            .color_text = .{ .color = theme.colors.text_on_accent },
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 14, .y = 6, .w = 14, .h = 6 },
        })) {
            installEngine();
        }
        _ = dvui.label(@src(), "{s}", .{switch (active_engine) {
            .camoufox => "Headless Firefox (Camoufox) rendered inside this pane — anti-bot, full JS",
            .cloakbrowser => "Headless Chromium (CloakBrowser) rendered inside this pane — anti-bot, full JS",
        }}, .{
            .id_extra = 14,
            .color_text = .{ .color = theme.colors.text_tertiary },
            .gravity_x = 0.5,
            .padding = .{ .x = 0, .y = 0, .w = 0, .h = 8 },
        });
        return;
    }

    _ = dvui.label(@src(), "Browser engine not started", .{}, .{
        .id_extra = 3,
        .color_text = .{ .color = theme.colors.text_secondary },
        .gravity_x = 0.5,
        .padding = .{ .x = 0, .y = 0, .w = 0, .h = 2 },
    });
    _ = dvui.label(@src(), "Enter a URL above to launch {s}", .{engineDisplayName(active_engine)}, .{
        .id_extra = 6,
        .color_text = .{ .color = theme.colors.text_tertiary },
        .gravity_x = 0.5,
        .padding = .{ .x = 0, .y = 0, .w = 0, .h = 8 },
    });
}

/// Landing-page "Bookmarks" list — one-click relaunch, newest first.
fn renderBookmarksSection() void {
    loadBookmarks();
    if (bookmark_count == 0) return;

    _ = dvui.label(@src(), "Bookmarks", .{}, .{
        .id_extra = 30,
        .color_text = .{ .color = theme.colors.text_secondary },
        .gravity_x = 0.5,
        .padding = .{ .x = 0, .y = 16, .w = 0, .h = 4 },
    });

    var clicked: ?usize = null;
    const show = @min(bookmark_count, 6);
    for (bookmarks[0..show], 0..) |*bm, bi| {
        // Prefer the page title; fall back to the scheme-stripped URL.
        var disp: []const u8 = if (bm.text_len > 0) bm.text[0..bm.text_len] else bm.url[0..bm.url_len];
        if (bm.text_len == 0) {
            if (std.mem.indexOf(u8, disp, "://")) |p| disp = disp[p + 3 ..];
        }
        var dbuf: [64]u8 = undefined;
        const safe_disp = safeUtf8Buf(disp[0..@min(disp.len, 56)], &dbuf);

        if (dvui.button(@src(), safe_disp, .{}, .{
            .id_extra = bi + 31,
            .gravity_x = 0.5,
            .color_fill = .{ .color = theme.transparent },
            .color_fill_hover = .{ .color = theme.colors.bg_hover },
            .color_text = .{ .color = theme.colors.warning },
            .border = dvui.Rect.all(0),
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 12, .y = 4, .w = 12, .h = 4 },
        })) {
            clicked = bi;
        }
    }

    if (clicked) |ci| {
        navigate(bookmarks[ci].url[0..bookmarks[ci].url_len]);
    }
}

/// Landing-page "Recent" list — up to 6 deduped session-history entries as
/// one-click relaunch buttons. Session-only (respects incognito, which never
/// records history in the first place).
fn renderQuickLaunch(b: *@TypeOf(state.app.browser)) void {
    if (b.history_count == 0) return;

    _ = dvui.label(@src(), "Recent", .{}, .{
        .id_extra = 40,
        .color_text = .{ .color = theme.colors.text_secondary },
        .gravity_x = 0.5,
        .padding = .{ .x = 0, .y = 16, .w = 0, .h = 4 },
    });

    const MAX_SHOW: usize = 6;
    var shown_idx: [MAX_SHOW]usize = undefined;
    var shown: usize = 0;
    var clicked: ?usize = null;

    var hi: usize = b.history_count;
    outer: while (hi > 0 and shown < MAX_SHOW) {
        hi -= 1;
        const url = b.history[hi][0..b.history_lens[hi]];
        if (url.len == 0) continue;
        for (shown_idx[0..shown]) |si| {
            if (std.mem.eql(u8, b.history[si][0..b.history_lens[si]], url)) continue :outer;
        }
        shown_idx[shown] = hi;
        shown += 1;

        // Display without scheme, truncated.
        var disp: []const u8 = url;
        if (std.mem.indexOf(u8, disp, "://")) |p| disp = disp[p + 3 ..];
        var dbuf: [64]u8 = undefined;
        const safe_disp = safeUtf8Buf(disp[0..@min(disp.len, 56)], &dbuf);

        if (dvui.button(@src(), safe_disp, .{}, .{
            .id_extra = shown + 41,
            .gravity_x = 0.5,
            .color_fill = .{ .color = theme.transparent },
            .color_fill_hover = .{ .color = theme.colors.bg_hover },
            .color_text = .{ .color = theme.colors.text_secondary },
            .border = dvui.Rect.all(0),
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 12, .y = 4, .w = 12, .h = 4 },
        })) {
            clicked = hi;
        }
    }

    // Navigate after the loop — navigate() mutates the history arrays the
    // loop above is slicing into.
    if (clicked) |ci| {
        var nav_buf: [2048]u8 = undefined;
        const n = b.history_lens[ci];
        @memcpy(nav_buf[0..n], b.history[ci][0..n]);
        navigate(nav_buf[0..n]);
    }
}

/// Reader overlay — the page's extracted text (bridge "readtext" event) in a
/// scrollable pane, in place of the streamed frame. Esc or the X closes it.
fn renderReaderOverlay() void {
    const icons = @import("icons");

    for (dvui.events()) |*e| {
        if (e.handled) continue;
        switch (e.evt) {
            .key => |key| {
                if (key.action == .down and key.code == .escape) {
                    reader_open = false;
                    e.handled = true;
                }
            },
            else => {},
        }
    }

    var box = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .background = true,
        .color_fill = .{ .color = theme.colors.bg_app },
    });
    defer box.deinit();

    {
        var hrow = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .horizontal,
            .padding = .{ .x = 10, .y = 4, .w = 10, .h = 4 },
        });
        defer hrow.deinit();
        _ = dvui.label(@src(), "Reader", .{}, .{
            .color_text = .{ .color = theme.colors.text_primary },
            .gravity_y = 0.5,
        });
        var spacer = dvui.box(@src(), .{}, .{ .expand = .horizontal });
        spacer.deinit();
        if (dvui.buttonIcon(@src(), "", icons.tvg.lucide.x, .{}, .{}, .{
            .id_extra = 140,
            .color_fill = .{ .color = theme.transparent },
            .color_fill_hover = .{ .color = theme.colors.bg_hover },
            .color_fill_press = .{ .color = theme.colors.bg_elevated },
            .color_text = .{ .color = theme.colors.text_secondary },
            .corners = theme.dims.rad_sm,
            .padding = .{ .x = 3, .y = 2, .w = 3, .h = 2 },
            .gravity_y = 0.5,
        })) {
            reader_open = false;
        }
    }

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();

    if (reader_len == 0) {
        _ = dvui.label(@src(), "Extracting page text…", .{}, .{
            .id_extra = 141,
            .color_text = .{ .color = theme.colors.text_secondary },
            .gravity_x = 0.5,
            .padding = .{ .x = 0, .y = 20, .w = 0, .h = 0 },
        });
        state.wakeUi();
        return;
    }

    const S = struct {
        var safe_buf: [8192]u8 = undefined;
    };
    var tl = dvui.textLayout(@src(), .{}, .{
        .expand = .horizontal,
        .background = false,
        .padding = .{ .x = 16, .y = 10, .w = 16, .h = 16 },
    });
    tl.addText(safeUtf8Buf(reader_buf[0..reader_len], &S.safe_buf), .{
        .color_text = .{ .color = theme.colors.text_primary },
    });
    tl.deinit();
}

/// Indeterminate 3px sweep — rendered under the URL bar while navigating.
fn renderLoadingBar() void {
    var track = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.colors.bg_elevated },
        .min_size_content = .{ .w = 0, .h = 3 },
        .max_size_content = .{ .w = std.math.floatMax(f32), .h = 3 },
    });
    defer track.deinit();
    const track_w = track.data().contentRectScale().r.w;
    if (track_w <= 0) return;
    const now_ms = io_g.milliTimestamp();
    const frac: f32 = @as(f32, @floatFromInt(@mod(now_ms, 1100))) / 1100.0;
    const seg_w = track_w * 0.28;
    var fill = dvui.box(@src(), .{}, .{
        .background = true,
        .color_fill = .{ .color = theme.colors.accent },
        .corners = dvui.CornerRect.all(2),
        .margin = .{ .x = frac * (track_w - seg_w), .y = 0, .w = 0, .h = 0 },
        .min_size_content = .{ .w = seg_w, .h = 3 },
        .max_size_content = .{ .w = seg_w, .h = 3 },
    });
    fill.deinit();
}

/// Debounced pane→viewport sync. When the pane's on-screen size settles
/// (300 ms without further change), resize the remote viewport to match.
/// Sizes are LOGICAL px, clamped to the same bounds the bridge enforces —
/// recording an unclamped size would desync and never re-converge.
fn maybeSyncViewport(w_in: f32, h_in: f32) void {
    if (!bridge_ready.load(.acquire)) return;
    if (w_in < 200 or h_in < 150) return;
    // Mirror MIN/MAX_VIEW_* in camoufox_bridge.py.
    const w = std.math.clamp(w_in, 320, 2560);
    const h = std.math.clamp(h_in, 240, 1600);
    const S = struct {
        var sent_w: f32 = 0;
        var sent_h: f32 = 0;
        var pend_w: f32 = 0;
        var pend_h: f32 = 0;
        var pend_since: i64 = 0;
    };
    if (@abs(w - S.sent_w) < 16 and @abs(h - S.sent_h) < 16) return;
    const now_ms = io_g.milliTimestamp();
    if (@abs(w - S.pend_w) > 8 or @abs(h - S.pend_h) > 8) {
        // New candidate size — restart the debounce window.
        S.pend_w = w;
        S.pend_h = h;
        S.pend_since = now_ms;
        state.wakeUi();
        return;
    }
    if (now_ms - S.pend_since < 300) {
        state.wakeUi();
        return;
    }
    S.sent_w = w;
    S.sent_h = h;
    sendResize(@intFromFloat(w), @intFromFloat(h));
}

// ══════════════════════════════════════════════════════════
// Content Router — auto-detect provider from URL
// ══════════════════════════════════════════════════════════

fn copySearch(dst: []u8, query: []const u8) void {
    @memset(dst, 0);
    const n = @min(query.len, dst.len -| 1);
    @memcpy(dst[0..n], query[0..n]);
}

/// Route a plain omnibox query to the source currently visible on Browse.
/// Both shell and embedded/legacy omniboxes call this service-owned seam, so
/// the same text in the same view can never trigger two different products.
/// Sources without a native query endpoint return false for universal fallback.
pub fn searchCurrentBrowse(query: []const u8) bool {
    if (query.len == 0 or state.app.router.current != .browse) return false;
    switch (state.app.browse_source) {
        .TMDB => {
            copySearch(&state.app.tmdb.search_buf, query);
            state.app.tmdb.view = .Search;
            state.app.tmdb.page = 1;
            @import("tmdb_api.zig").fetchCurrentView(false);
        },
        .YouTube => {
            copySearch(&state.app.yt.search_buf, query);
            @import("youtube.zig").fetchYoutube(query);
        },
        .Anime => {
            copySearch(&state.app.anime.search_buf, query);
            state.app.anime.mode = .search;
            state.app.anime.sched_view = false;
            @import("anime.zig").searchAnime(query);
        },
        .Podcasts => {
            copySearch(&state.app.podcasts.search_buf, query);
            @import("podcasts.zig").searchPodcasts(query);
        },
        .Radio => {
            copySearch(&state.app.radio.search_buf, query);
            @import("radio.zig").searchRadio(query);
        },
        .Iptv => {
            copySearch(&state.app.iptv.search_buf, query);
            @import("iptv.zig").searchIptv(query);
        },
        .Music => {
            copySearch(&state.app.music.search_buf, query);
            @import("music_subsonic.zig").searchMusic(query);
        },
        .Comics => {
            copySearch(&state.app.comic.search_buf, query);
            @import("comics.zig").searchComics(query);
        },
        .Novels => {
            copySearch(&state.app.novels.search_buf, query);
            state.app.novels.view = .search;
            @import("novels.zig").searchNovels(query);
        },
        .Vndb => {
            copySearch(&state.app.vndb.search_buf, query);
            state.app.vndb.selected_idx = null;
            @import("vndb.zig").searchVndb(query);
        },
        .Jellyfin => @import("jellyfin.zig").searchFor(query),
        .Web => {
            var url_buf: [2048]u8 = undefined;
            navigate(pure.resolveAddress(query, &url_buf));
        },
        else => return false,
    }
    state.app.router.navigate(.browse);
    state.showToast("Searching current source…");
    return true;
}

// Routing logic lives in browser_pure.zig (unit-tested); re-exported here so
// callers keep importing browser.routeContent / browser.ContentRoute.
pub const ContentRoute = pure.ContentRoute;
pub const routeContent = pure.routeContent;

/// One direct-play interface. It owns player creation, metadata ordering,
/// network option set-or-clear, provider selection, and navigation so callers
/// cannot accidentally implement only part of a playback transition.
pub const PlaybackRequest = struct {
    browser_handoff: bool = false,
    audio_only: bool = false,
    url: []const u8,
    fallback_url: []const u8 = "",
    fallback_url_2: []const u8 = "",
    mode: player.LoadMode = .replace,
    origin: player.PlaybackOrigin = .direct,
    queue_item_id: i64 = -1,
    history_identity: []const u8 = "",
    restore_target: []const u8 = "",
    resume_position_secs: ?f64 = null,
    art_url: []const u8 = "",
    title: []const u8 = "",
    subtitle: []const u8 = "",
    user_agent: []const u8 = "",
    headers: []const player.HttpHeader = &.{},
    /// Internal deferred/retry seam. Normal callers should pass `headers`.
    prepared_header_fields: []const u8 = "",
    /// Optional cache namespace for a best-effort remote health probe. Keeping
    /// this on the request makes candidate health a property of the playback
    /// seam instead of forcing each card/view to invent its own hook.
    health_kind: []const u8 = "",
    source_search_query: []const u8 = "",
};

fn FixedPlaybackField(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        fn set(self: *@This(), value: []const u8) bool {
            if (value.len > self.bytes.len) return false;
            @memcpy(self.bytes[0..value.len], value);
            self.len = value.len;
            return true;
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

/// Owned request kept only for the short interval where the first libmpv core
/// is still being prepared. Slices from provider workers and UI stack frames
/// must never outlive the call that supplied them, hence the fixed copies.
const DeferredPlayback = struct {
    browser_handoff: bool = false,
    audio_only: bool = false,
    url: FixedPlaybackField(8192) = .{},
    fallback_url: FixedPlaybackField(8192) = .{},
    fallback_url_2: FixedPlaybackField(8192) = .{},
    history_identity: FixedPlaybackField(8192) = .{},
    restore_target: FixedPlaybackField(8192) = .{},
    art_url: FixedPlaybackField(1024) = .{},
    title: FixedPlaybackField(512) = .{},
    subtitle: FixedPlaybackField(512) = .{},
    user_agent: FixedPlaybackField(512) = .{},
    header_fields: FixedPlaybackField(2048) = .{},
    health_kind: FixedPlaybackField(64) = .{},
    source_search_query: FixedPlaybackField(256) = .{},
    metadata: ?state.PendingPlay = null,
    mode: player.LoadMode = .replace,
    origin: player.PlaybackOrigin = .direct,
    queue_item_id: i64 = -1,
    resume_position_secs: ?f64 = null,

    fn init(request: PlaybackRequest) ?DeferredPlayback {
        var out: DeferredPlayback = .{};
        if (!out.url.set(request.url) or
            !out.fallback_url.set(request.fallback_url) or
            !out.fallback_url_2.set(request.fallback_url_2) or
            !out.history_identity.set(request.history_identity) or
            !out.restore_target.set(request.restore_target) or
            !out.art_url.set(request.art_url) or
            !out.title.set(request.title) or
            !out.subtitle.set(request.subtitle) or
            !out.user_agent.set(request.user_agent) or
            !out.health_kind.set(request.health_kind)) return null;

        var fields_buf: [2048]u8 = undefined;
        const fields = if (request.prepared_header_fields.len > 0)
            request.prepared_header_fields
        else
            @import("../player/http_headers_pure.zig").buildHeaderFields(request.headers, &fields_buf);
        if (!out.header_fields.set(fields) or !out.source_search_query.set(request.source_search_query)) return null;
        out.audio_only = request.audio_only;
        out.browser_handoff = request.browser_handoff;
        out.mode = request.mode;
        out.origin = request.origin;
        out.queue_item_id = request.queue_item_id;
        out.resume_position_secs = request.resume_position_secs;
        return out;
    }

    fn playbackRequest(self: *const DeferredPlayback) PlaybackRequest {
        return .{
            .browser_handoff = self.browser_handoff,
            .url = self.url.slice(),
            .audio_only = self.audio_only,
            .fallback_url = self.fallback_url.slice(),
            .fallback_url_2 = self.fallback_url_2.slice(),
            .mode = self.mode,
            .origin = self.origin,
            .queue_item_id = self.queue_item_id,
            .history_identity = self.history_identity.slice(),
            .restore_target = self.restore_target.slice(),
            .resume_position_secs = self.resume_position_secs,
            .art_url = self.art_url.slice(),
            .title = self.title.slice(),
            .subtitle = self.subtitle.slice(),
            .user_agent = self.user_agent.slice(),
            .prepared_header_fields = self.header_fields.slice(),
            .health_kind = self.health_kind.slice(),
            .source_search_query = self.source_search_query.slice(),
        };
    }
};

threadlocal var owned_direct_metadata: ?state.PendingPlay = null;
var deferred_playback: DeferredPlayback = .{};
var deferred_playback_pending: bool = false;
var deferred_playback_mutex: @import("../core/sync.zig").Mutex = .{};

fn deferPlayback(request: PlaybackRequest) bool {
    const metadata = if (request.mode == .replace) owned_direct_metadata orelse state.takePendingPlay() else null;
    if (request.mode == .replace) owned_direct_metadata = null;
    var owned = DeferredPlayback.init(request) orelse return false;
    owned.metadata = metadata;
    deferred_playback_mutex.lock();
    if (@import("../core/workers.zig").isQuitting()) {
        deferred_playback_mutex.unlock();
        return false;
    }
    deferred_playback = owned;
    deferred_playback_pending = true;
    deferred_playback_mutex.unlock();
    state.wakeUi();
    return true;
}

pub fn clearDeferredPlayback() void {
    deferred_playback_mutex.lock();
    defer deferred_playback_mutex.unlock();
    deferred_playback = .{};
    deferred_playback_pending = false;
}
fn popDeferredPlayback() ?DeferredPlayback {
    deferred_playback_mutex.lock();
    defer deferred_playback_mutex.unlock();
    if (!deferred_playback_pending) return null;
    const owned = deferred_playback;
    deferred_playback = .{};
    deferred_playback_pending = false;
    return owned;
}
pub fn popDeferredPlaybackForTest() ?DeferredPlayback {
    if (!@import("builtin").is_test) @compileError("Offline fixture only");
    return popDeferredPlayback();
}
/// Owner-loop pump: copied provider context survives worker return and prewarm.
pub fn drainDeferredPlayback() void {
    state.drainPendingPlay();
    if (!state.app.player_prewarm_ready.load(.acquire) or player.warmPlayerPreparing()) return;
    const owned = popDeferredPlayback() orelse return;
    owned_direct_metadata = owned.metadata;
    defer owned_direct_metadata = null;
    playDirect(owned.playbackRequest());
}

pub fn playDirect(request: PlaybackRequest) void {
    if (request.url.len == 0) return;
    if (!state.onPlayOwnerThread()) {
        if (!deferPlayback(request)) state.showToast("Could not queue playback request");
        return;
    }
    // Start the end-to-end clock at the shared in-app Play seam. Previously
    // MediaPlayer.load armed it only after player acquisition, so a cold click
    // deferred behind configuration/libmpv preparation looked artificially
    // fast in timing.log even though that wait was visible to the viewer.
    // Preserve an existing trigger from CLI, single-instance forwarding, or a
    // superseded rapid click so one user intent still owns the whole pipeline.
    if (request.mode == .replace and !player.openTriggerArmed()) player.openTriggerNow();
    if (state.app.players.items.len == 0) {
        // Never freeze the click/render thread behind an in-progress prewarm.
        // Its completion wakes appFrame, which drains this owned request.
        const first_player_not_ready = !state.app.player_prewarm_ready.load(.acquire) or player.warmPlayerPreparing();
        if (request.mode == .replace and first_player_not_ready and deferPlayback(request)) {
            state.showToast("Opening media…");
            return;
        }
        if (player.acquire(alloc)) |np| {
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

    const loading_metadata = if (request.mode == .replace) blk: {
        var metadata = owned_direct_metadata orelse state.takePendingPlay();
        owned_direct_metadata = null;
        if (metadata.title_len == 0 and metadata.art_len == 0) {
            metadata.title_len = @min(request.title.len, metadata.title.len);
            @memcpy(metadata.title[0..metadata.title_len], request.title[0..metadata.title_len]);
            metadata.art_len = @min(request.art_url.len, metadata.art.len);
            @memcpy(metadata.art[0..metadata.art_len], request.art_url[0..metadata.art_len]);
            metadata.extra_len = @min(request.subtitle.len, metadata.extra.len);
            @memcpy(metadata.extra[0..metadata.extra_len], request.subtitle[0..metadata.extra_len]);
            metadata.kind = @import("../core/loading_pure.zig").MediaKind.other.toInt();
        }
        break :blk metadata;
    } else null;

    const link_health = @import("link_health.zig");
    const candidates = [_][]const u8{ request.url, request.fallback_url, request.fallback_url_2 };
    var statuses = @as([3]link_health.Status, @splat(.unknown));
    var present = @as([3]bool, @splat(false));
    // Header-dependent streams cannot use an anonymous probe's verdict.
    const anonymous = request.headers.len == 0 and request.prepared_header_fields.len == 0 and request.user_agent.len == 0;
    for (candidates, 0..) |url, i| {
        present[i] = url.len > 0;
        if (!present[i] or !anonymous) continue;
        const kind = link_health.pure.playbackKind(request.health_kind, url);
        if (kind.len == 0) continue;
        statuses[i] = link_health.statusOf(kind, url);
        link_health.probe(kind, url);
    }
    const order = link_health.pure.orderedCandidates(statuses, present);

    const previous_serial = p.load_serial;
    p.load(.{
        .browser_handoff = request.browser_handoff,
        .audio_only = request.audio_only,
        .url = candidates[order[0]],
        .fallback_url = candidates[order[1]],
        .fallback_url_2 = candidates[order[2]],
        .mode = request.mode,
        .origin = request.origin,
        .queue_item_id = request.queue_item_id,
        .history_identity = request.history_identity,
        .restore_target = request.restore_target,
        .resume_position_secs = request.resume_position_secs,
        .user_agent = request.user_agent,
        .headers = request.headers,
        .prepared_header_fields = request.prepared_header_fields,
    });
    if (loading_metadata) |metadata| {
        if (p.load_serial != previous_serial) state.applyPendingPlay(p, metadata);
    }

    if (request.mode == .replace) {
        p.source_search_query_len = @min(request.source_search_query.len, p.source_search_query.len);
        @memcpy(p.source_search_query[0..p.source_search_query_len], request.source_search_query[0..p.source_search_query_len]);
        p.setNowPlaying(request.art_url, request.title, request.subtitle);
        if (request.origin == .podcast) {
            const enclosure = if (request.history_identity.len > 0) request.history_identity else request.url;
            @import("podcasts.zig").armNowPlaying(enclosure, request.art_url, request.subtitle, request.title);
        }
        state.gotoPlayer();
    }
}

/// Load a URL directly into mpv without content-type routing.
/// Use for URLs already known to be video streams (e.g. Stremio debrid links,
/// direct CDN streams) where routeContent() would misidentify them as web pages.
pub fn loadContentDirect(url: []const u8) void {
    playDirect(.{ .url = url });
}

/// Like `loadContentDirect`, but attaches now-playing metadata (cover art URL,
/// title, subtitle) to the player so an audio stream — a podcast episode or a
/// radio station, which have no video and would otherwise show a black pane +
/// bare URL — renders its artwork + rich text on the player pane and in the
/// bottom bar. load_file clears any prior metadata first; setNowPlaying re-sets
/// it after, so the order is clear-then-populate.
pub fn loadContentDirectMeta(url: []const u8, art_url: []const u8, title: []const u8, subtitle: []const u8) void {
    playDirect(.{ .url = url, .art_url = art_url, .title = title, .subtitle = subtitle });
}

/// Fall back to the now-playing card's own art/title for the loading screen
/// when the caller did not stash richer context itself.
///
/// Every direct-play entry point already hands this function an art URL, a
/// title and a subtitle — podcasts, radio, IPTV, Audiobookshelf, the browser
/// extension, Continue Watching. Deriving the loading-screen context from them
/// here means all of those get cover art while they buffer without touching
/// two dozen call sites. A caller that DID stash (music, TMDB) wins: its stash
/// carries a kind, a year and a score this cannot know.
fn stashFromNowPlaying(art_url: []const u8, title: []const u8, subtitle: []const u8) void {
    if (state.hasPendingPlay()) return;
    if (art_url.len == 0 and title.len == 0) return;
    state.stashPendingPlayFull(title, art_url, "", .other, "", 0, subtitle);
}

/// Like loadContentDirectMeta, but sends an arbitrary per-request header set
/// (Referer + Origin + Cookie …) instead of just a Referer. Callers build the
/// slice; sanitizing/joining happens in `http_headers_pure`.
pub fn loadContentDirectMetaHeaders(
    url: []const u8,
    art_url: []const u8,
    title: []const u8,
    subtitle: []const u8,
    user_agent: []const u8,
    headers: []const player.HttpHeader,
) void {
    playDirect(.{ .url = url, .art_url = art_url, .title = title, .subtitle = subtitle, .user_agent = user_agent, .headers = headers });
}

/// Load content with automatic provider routing
pub fn loadContent(url: []const u8) void {
    // A local .cbz (CLI / file association / second-instance forward) opens in
    // the comic reader; mpv can't play it.
    if (@import("reader_pure.zig").isLocalComicArchive(url)) {
        @import("comics.zig").loadCbzFile(url);
        state.navigateToTab(.Comics);
        return;
    }
    if (@import("browser_pure.zig").isPublicWebcomicRoute(url)) {
        @import("comics.zig").loadComic(url);
        state.navigateToTab(.Comics);
        return;
    }
    if (std.mem.startsWith(u8, url, "opal://music/")) {
        _ = @import("music_subsonic.zig").playUniversalRoute(url, "Music", "");
        return;
    }
    const extractors = @import("extractors.zig");

    // Normalize URL
    var norm_buf: [2048]u8 = undefined;
    const norm_url = extractors.normalizeUrl(url, &norm_buf);

    const route = routeContent(norm_url);

    // Check if this is a playlist URL
    if (route == .mpv and extractors.isPlaylistUrl(norm_url)) {
        state.showToast("Extracting playlist...");
        extractors.extractPlaylist(norm_url);
        return;
    }

    // Torrents → the torrent engine, which streams into the player pane. Both a
    // magnet and a .torrent file used to fall through to the catch-all `.web`
    // route below and get handed to the in-app WEB BROWSER — a silent dead end.
    if (route == .torrent) {
        const search = @import("search.zig");
        if (std.mem.startsWith(u8, norm_url, "magnet:")) {
            search.loadTorrentToPlayer(norm_url); // handles player reveal
            return;
        }
        // A remote .torrent URL has to be fetched before libtorrent can parse it.
        // loadTorrentToPlayer is the existing HTTP entry point (it resolves the
        // link in the background), so remote torrents reuse it rather than growing
        // a second download path here.
        if (std.mem.startsWith(u8, norm_url, "http://") or std.mem.startsWith(u8, norm_url, "https://")) {
            search.loadTorrentToPlayer(norm_url);
            return;
        }
        // Local .torrent file → straight into the engine.
        search.addTorrentFileToEngine(norm_url);
        return;
    }

    // Comics open inside the Browse › Comics tab (the player route is for
    // playback only) — load + reveal that tab, no player pane involved.
    if (route == .comic_viewer) {
        @import("comics.zig").loadComic(norm_url);
        state.app.browse_source = .Comics;
        state.app.router.navigate(.browse);
        return;
    }

    // Web pages open inside the Browse › Web tab — the in-app browser is
    // fully independent of any player now. Load + reveal that tab.
    if (route == .web) {
        navigate(norm_url);
        state.app.browse_source = .Web;
        state.app.router.navigate(.browse);
        return;
    }

    // Video/audio → the typed direct-play seam. It creates the player on a
    // cold start, clears persistent HTTP state, and reveals the player page.
    playDirect(.{ .url = norm_url });
}

/// Resume a previously-played item in the PLAYER. Unlike `loadContent` — which
/// auto-routes by URL shape and sends magnets + extensionless stream URLs to the
/// in-app browser (route == .web) — watch-history, Continue-Watching and the
/// launch Resume prompt are *known playback*, so this forces the player: magnets
/// go through the torrent engine, comics to the reader, everything else into mpv.
pub fn resumePlayback(url: []const u8) void {
    if (std.mem.startsWith(u8, url, @import("podcasts_pure.zig").feed_route_prefix))
        return @import("podcasts.zig").resumeFeedRoute(url);
    if (std.mem.startsWith(u8, url, "opal://music/")) {
        _ = @import("music_subsonic.zig").playUniversalRoute(url, "Music", "");
        return;
    }
    if (std.mem.startsWith(u8, url, "opal://search/")) {
        const query = url["opal://search/".len..];
        if (query.len > 0) {
            @import("search.zig").submitQuery(query);
            state.app.router.navigate(.search);
        }
        return;
    }
    if (std.mem.startsWith(u8, url, "opal://jellyfin/video/")) {
        @import("jellyfin.zig").playItem(url["opal://jellyfin/video/".len..]);
        return;
    }
    if (std.mem.startsWith(u8, url, "opal://jellyfin/audio/")) {
        @import("jellyfin.zig").playAudioItem(url["opal://jellyfin/audio/".len..]);
        return;
    }
    if (std.mem.startsWith(u8, url, "opal://plex/")) {
        @import("plex.zig").resumePlayback(url);
        return;
    }
    if (std.mem.startsWith(u8, url, "opal://audiobookshelf/")) {
        @import("audiobookshelf.zig").playBookById(url["opal://audiobookshelf/".len..], "Audiobook", "");
        return;
    }
    if (std.mem.startsWith(u8, url, "magnet:")) {
        @import("search.zig").loadTorrentToPlayer(url); // handles player reveal
        return;
    }
    if (routeContent(url) == .comic_viewer) {
        @import("comics.zig").loadComic(url);
        state.app.browse_source = .Comics;
        state.app.router.navigate(.browse);
        return;
    }
    // Streams / files / video hosts → straight into mpv (never the browser).
    loadContentDirect(url);
}
