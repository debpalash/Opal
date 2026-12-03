"""Auto-split from tests/test_features.py — Stability tests.
Byte-for-byte identical test bodies; see tests/features/harness.py for the
shared @test decorator, helpers, and run_all()."""
from .harness import *  # noqa: F401,F403
import os, sys, subprocess, sqlite3, socket, time, json  # noqa: F401


@test("macOS idle desktop pumps pending close signals", "Stability")
def test_native_idle_signal_pump():
    main = _src("src/main.zig")
    frame = _between(main, "fn appFrame()", "fn renderHudOverlay()")
    pure = _src("src/core/event_loop_pure.zig")
    checks = {
        "shipped bounded policy": "nativeSignalPumpMicros(builtin.os.tag)" in frame,
        "frame timer rearms only when due": "dvui.timerDoneOrNone(signal_tick)" in frame
            and "dvui.timer(signal_tick, interval)" in frame,
        "macOS only, one second": "os == .macos" in pure and "1_000_000 else null" in pure,
        "unit gate registration": 'b.path("src/core/event_loop_pure.zig")' in _src("build.zig"),
        "actual isolated signal regression": "os.kill(owned[0], signal.SIGTERM)" in
            _src("tests/test_native_shutdown_live.py"),
    }
    missing = [name for name, good in checks.items() if not good]
    return ("fail", ", ".join(missing)) if missing else ("pass", "idle macOS event wait is bounded; native live shutdown test provided")


@test("Render hot paths are event-fed; dropped paths are backgrounded", "Stability")
def test_render_hot_paths_and_drop_ingest():
    player = _src("src/player/player.zig")
    footer = _src("src/ui/footer.zig")
    grid = _src("src/ui/grid.zig")
    main = _src("src/main.zig")
    state = _src("src/core/state.zig")
    drop = _src("src/player/drop_ingest.zig")
    render_worker = _between(player, "fn renderWorker(self: *MediaPlayer)", "/// Blank both pixel buffers")
    overlay = _between(footer, "pub fn renderLiquidGlassOverlay", "fn activeMediaPlayer")
    now_playing = _between(footer, "fn renderNowPlayingBar", "pub fn renderMediaTray")
    observed = (
        "duration", "volume", "speed", "mute", "paused-for-cache",
        "playlist-count", "playlist-pos", "dwidth", "dheight",
    )
    checks = {
        "all UI properties observed": all(f'"{name}"' in player for name in observed),
        "full controls use snapshot": "playbackSnapshot()" in overlay,
        "now-playing uses snapshot": "playbackSnapshot()" in now_playing,
        "critical footer IPC removed": all(
            f'"{name}"' not in overlay and f'"{name}"' not in now_playing
            for name in ("percent-pos", "time-pos", "duration", "volume")
        ),
        "video sizing uses viewport snapshot": (
            "playbackSnapshot()" in grid
            and "contentRectScale().r" in grid
            and "renderSizeForViewport(" in grid
        ),
        "video sizing IPC removed": 'mpv_get_property(p.mpv_ctx, "dwidth"' not in grid,
        "drop IO runs on worker": "spawnLegacy(" in drop and "scanDirectory" in drop,
        "drop scan is bounded": "max_folder_entries" in drop and "workers.isQuitting()" in drop,
        "old frame scan removed": "scanDirForMedia" not in main and "isDirectory" not in main,
        "frame mailboxes atomic": "std.atomic.Value(bool)" in state
                                  and "dropped_file_ready.load(.acquire)" in main
                                  and "remote_open_ready.load(.acquire)" in _src("src/services/forwarded_open.zig")
                                  and '@import("services/forwarded_open.zig").drain()' in main,
        "first frame wakes UI before telemetry": (
            render_worker.find("wakeDvuiFromMpv();") >= 0
            and render_worker.find("wakeDvuiFromMpv();") < render_worker.find("openFirstFrame();")
        ),
        "timing persistence is backgrounded": "fn timingFlushWorker()" in player
            and "spawn(timingFlushWorker" in player,
    }
    missing = [name for name, ok in checks.items() if not ok]
    if missing:
        return "fail", "hot-path regression(s): " + ", ".join(missing)
    return "pass", "render state is event-fed; first-frame telemetry and drop IO are backgrounded"

@test("Log Severity By Level", "Stability")
def test_log_severity_by_level():
    # Info/debug/warn logs must not render red: pushLog derives the error flag
    # from `level`, not the inconsistently-set call-site is_error bool (dozens
    # of "info" logs passed true, painting the whole Logs view red).
    lg = _src("src/core/logs.zig")
    if ("effective_error" in lg and 'eqlIgnoreCase(level, "info")' in lg
            and ".is_error = effective_error" in lg):
        return "pass", "log severity derived from level (info/warn/debug never error-red)"
    return "fail", "log severity still keyed on inconsistent is_error bool"


@test("Torrent File Safety: skip executables/archives", "Stability")
def test_torrent_file_safety():
    # A mislabeled/malicious torrent shipping a big .exe/.rar as its largest
    # file must NOT be auto-selected (fed mpv garbage) or auto-opened (malware).
    # The player picks the largest PLAYABLE file via the tested classifier and
    # aborts with a warning when the torrent has no media.
    me = _src("src/core/media_ext.zig")
    pl = _src("src/player/player.zig")
    checks = {
        "classifier": "pub fn isPlayable" in me and "pub fn isExecutableOrArchive" in me,
        "risky set": '"exe"' in me and '"rar"' in me and '"zip"' in me and '"iso"' in me,
        "auto-select uses it": "isPlayable" in pl and "isExecutableOrArchive" in pl,
        "aborts on no media": "-2" in pl and "possible malware" in pl,
        "advance skips non-media": pl.count("media_ext.isPlayable") >= 2,
    }
    missing = [k for k, v in checks.items() if not v]
    if not missing:
        return "pass", "non-media torrent files skipped; executables never auto-opened"
    return "fail", f"missing: {missing}"


@test("Player Init Applies Field Defaults", "Stability")
def test_player_init_defaults():
    # Regression: MediaPlayer.init does `allocator.create` (undefined memory) +
    # field-by-field assignment, so struct-declaration DEFAULTS are NOT applied.
    # Forgotten fields read 0xaa garbage — a garbage dialogue_head/count drove an
    # out-of-bounds crash in updateDialogueRing on the first subtitle. Guard the
    # whole class: every default-valued field MUST be assigned in init.
    import re
    p = _src("src/player/player.zig")
    decl = p.split("pub const MediaPlayer = struct", 1)[-1].split("pub fn init", 1)[0]
    init_body = p.split("pub fn init", 1)[-1].split("return self;", 1)[0]
    default_fields = re.findall(r"^    ([a-zA-Z_]\w*)\s*:\s*[^,]*=\s", decl, re.M)
    missed = [f for f in default_fields
              if not re.search(r"self\." + re.escape(f) + r"\b", init_body)]
    if missed:
        return "fail", "init never assigns default field(s): " + ", ".join(missed[:8])
    return "pass", f"all {len(default_fields)} default-valued fields assigned in init"


@test("Stream Resources Resolvable When Bundled", "Stability")
def test_stream_resource_root():
    # Regression: `python3 engines/nova2.py` (torrent search) is spawned with a
    # RELATIVE path, so a /Applications launch (CWD "/") found nothing → "loading
    # stream not working". Fix: a resource root (SDL_GetBasePath bundle Resources)
    # used as the child cwd, plus engines/ copied into the .app bundle.
    st = _src("src/core/state.zig")
    rv = _src("src/services/resolver.zig")
    sr = _src("src/services/search.zig")
    mn = _src("src/main.zig")
    sh = os.path.join(PROJECT_DIR, "scripts/build-app.sh")
    sh_txt = open(sh).read() if os.path.exists(sh) else ""
    checks = {
        "state.resourceRoot helper": "pub fn resourceRoot()" in st,
        "startup detection": "detectResourceRoot" in mn and "SDL_GetBasePath" in mn,
        "resolver uses contained cwd": ".cwd = state.resourceRoot()" in rv
            and "bounded_process.StreamProcess.init" in rv,
        "search uses contained cwd": ".cwd = state.resourceRoot()" in sr
            and "bounded_process.StreamProcess.init" in sr,
        "bundle copies engines/": "Contents/Resources/engines" in sh_txt,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "stream resource wiring missing: " + ", ".join(missing)
    return "pass", "resource-root cwd wired for nova2 + engines/ bundled"


@test("Source Endpoints Externalized To Plugins", "Stability")
def test_sources_externalized():
    # Neutral-player: connector CODE stays in the app, but source URLs/creds are
    # migrated to opal-plugins and read via core/source_config. No installed
    # endpoint → the source is inert. Guard that the migrated sources route
    # through source_config.get and no longer hardcode their URL builder.
    sc = _src("src/core/source_config.zig")
    rv = _src("src/services/resolver.zig")
    sr = _src("src/services/search.zig")
    cm = _src("src/services/comics.zig")
    eng = _src("engines/opal_sources.py")
    checks = {
        "source_config.get exists": "pub fn get(" in sc and "plugins/sources" in sc,
        # 1337x is served by the nova2 `one337x` engine, not by a Zig resolver:
        # the native resolver read source id "1337x" while the installed file is
        # one337x.json, so it never once ran and has been deleted. The engine
        # reads the same installed source file through engines/opal_sources.py.
        "1337x via config": "sources_dir" in eng and "def candidates_for" in eng
                            and "opal_sources" in _src("engines/nova2.py"),
        "yts via config": 'get("yts"' in rv,
        "eztv via config": 'copyValue("eztv", "api", &api_buf)' in sr,
        "readallcomics via config": 'get("readallcomics"' in rv and 'get("readallcomics"' in cm,
        # The old hardcoded URL builders must be gone (validators may remain).
        "no hardcoded 1337x search": '"https://1337x.to/search' not in rv,
        "no hardcoded yts api": "yts.mx/api/v2/list_movies" not in rv,
        "no hardcoded eztv api": "eztvx.to/api/get-torrents" not in sr,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "source externalization gaps: " + ", ".join(missing)
    return "pass", "1337x/yts/eztv/readallcomics endpoints read from installed plugins"


@test("Legal Direct-Play Sources (NASA / Commons / IA-Audio)", "Stability")
def test_legal_directplay_sources():
    # Three legal, DEFAULT-ON direct-play search sources mirror the Internet
    # Archive worker: NASA library, Wikimedia Commons, and an intent-aware IA
    # AUDIO path. Each rides the .stremio source variant (HTTP-direct mpv), runs
    # with NO source_config marker (default-on), and routes JSON parsing through
    # a tested *_pure sibling.
    rv = _src("src/services/resolver.zig")
    npu = _src("src/services/nasa_pure.zig")
    cpu = _src("src/services/commons_pure.zig")
    apu = _src("src/services/archive_pure.zig")
    bz = open(os.path.join(PROJECT_DIR, "build.zig")).read()
    checks = {
        # NASA worker + endpoint + two-stage best-mp4 pick
        "resolveNasa worker": "fn resolveNasa(" in rv,
        "nasa status atomic": "status_nasa" in rv,
        "nasa spawned under stremio": "Spawn.go(resolveNasa, &status_nasa)" in rv,
        "nasa in checkAllDone": "status_nasa.load(.acquire) != .searching" in rv,
        "nasa endpoint": "images-api.nasa.gov/search" in rv,
        "nasa_pure pickBestMp4": "pub fn pickBestMp4(" in npu and "pub fn iterateItems(" in npu,
        "nasa_pure registered": "nasa_pure.zig" in bz,
        # Wikimedia Commons worker + single-fetch endpoint + pages{} parse
        "resolveCommons worker": "fn resolveCommons(" in rv,
        "commons status atomic": "status_commons" in rv,
        "commons spawned under stremio": "Spawn.go(resolveCommons, &status_commons)" in rv,
        "commons in checkAllDone": "status_commons.load(.acquire) != .searching" in rv,
        "commons endpoint": "commons.wikimedia.org/w/api.php" in rv,
        "commons UA policy": "user_agent_with_url" in rv,
        "commons_pure iteratePages": "pub fn iteratePages(" in cpu and "stripFilePrefix" in cpu,
        "commons_pure registered": "commons_pure.zig" in bz,
        # IA audio: intent-aware, no new worker, librivox/etree, VBR>ogg>flac
        "IA audio intent gate": "isAudioIntent" in rv and "pub fn isAudioIntent(" in apu,
        "IA audio best file": "pub fn pickBestAudioFile(" in apu and "pickBestAudioFile(meta)" in rv,
        "IA audio collections": "librivoxaudio" in rv and "etree" in rv,
        "IA default path intact": "mediatype:(movies)" in rv,
        "no bare audio in default": "mediatype:(audio)" not in rv,
        # Default-on: none of the three gate on a source_config marker.
        "nasa not marker-gated": 'get("nasa"' not in rv,
        "commons not marker-gated": 'get("commons"' not in rv,
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "legal direct-play wiring gaps: " + ", ".join(missing)
    return "pass", "NASA + Commons + IA-audio wired, default-on, *_pure-routed"


@test("Content Plugin Sandbox Hardened", "Stability")
def test_plugin_sandbox_hardened():
    # Lua content-plugin sandbox: allow_unsafe must require a USER trust marker
    # (plugin can't self-declare its way out), the prelude nils escape vectors
    # (debug library, os.getenv, package paths), and native plugins warn when
    # untrusted. Decision logic lives in plugins_pure.runMode (unit-tested).
    pg = _src("src/services/plugins.zig")
    pgp = _src("src/services/plugins_pure.zig")
    # Prelude closes the debug-library escape + env/package surface.
    # The prelude lives with the require allow-list in plugin_permissions_pure;
    # package.path is pinned to the plugin directory, native loaders removed.
    perms = _src("src/services/plugin_permissions_pure.zig")
    prelude_hardened = all(
        s in perms for s in ("debug=nil", "os.getenv=nil", 'package.path=__dir.."/?.lua"', 'package.cpath=""')
    ) and "perms.buildPrelude(" in pg
    # allow_unsafe is gated by an app-owned, content-hash approval marker, and
    # untrusted native code is denied rather than merely warned.
    gated = (
        "user_trusted" in pg
        and '"{s}/plugin-trust/{s}.trusted"' in pg
        and "pluginDigest(" in pg
        and "runMode(" in pg
        and ".deny =>" in pg
        and "if (!user_trusted or !permissions_ok) return .deny" in pgp
    )
    # Pure decision + regression tests present.
    pure_ok = (
        "pub fn runMode(" in pgp
        and "deny" in pgp
        and 'test "runMode requires explicit approval' in pgp
    )
    if not prelude_hardened:
        return "fail", "Lua prelude missing debug/getenv/package hardening"
    if not gated:
        return "fail", "allow_unsafe not gated behind user trust marker via runMode"
    if not pure_ok:
        return "fail", "plugins_pure runMode/tests missing"
    os_sandbox = (
        "runPluginCommand(" in pg
        and "seatbeltProfile(" in pgp
        and "wrapBubblewrap(" in pgp
    )
    if not os_sandbox:
        return "fail", "plugin spawns are not wrapped in an OS sandbox"
    return "pass", "content-hash trust gate + hardened prelude + native deny + OS sandbox, pure-tested"


@test("Playback Repaint Gated + Async UI Wakes", "Stability")
def test_smoothness_repaint():
    # Phase 1 smoothness (GUI/thread-only wiring — verified by presence):
    #  1. playback is callback-driven and coalesces the client-event wake with
    #     the matching published video frame instead of running a second timer.
    #  2. poster decode workers wake the UI (dvui.refresh) so posters don't pop in
    #     only on incidental repaints.
    #  3. AI chat streaming wakes the UI per token chunk so live text renders.
    mn = _src("src/main.zig")
    pl = _src("src/player/player.zig")
    ps = _src("src/core/poster.zig")
    ac = _src("src/services/ai_context.zig")
    settings = _src("src/ui/settings.zig")
    fileassoc = _src("src/ui/settings_fileassoc.zig")
    if "last_frame_publish_ms" not in pl or "client_wakes_suppressed" not in pl:
        return "fail", "mpv client/render wakeups are not coalesced"
    if "dvui.timer(tick_id, 16_667)" in mn:
        return "fail", "display-rate playback timer still duplicates frame callbacks"
    if "dvui.refresh(null" in settings or "dvui.refresh(null" in fileassoc:
        return "fail", "settings worker status still drives an unbounded repaint loop"
    # Eleven Settings status paths still poll. Update download progress moved
    # to its own corner card; its worker wakes the UI on completion even hidden.
    if settings.count("components.pollRefresh(") < 11 or "components.pollRefresh(" not in fileassoc:
        return "fail", "settings worker status is not covered by bounded polling"
    update_prompt = _src("src/ui/update_prompt.zig")
    updater = _src("src/services/updater.zig")
    if "c.pollRefresh(100_000)" not in update_prompt or "state.wakeUi();" not in updater:
        return "fail", "update card progress or background completion wake is missing"
    if "dvui_win" not in ps or "dvui.refresh(win" not in ps:
        return "fail", "poster worker does not wake the UI after decode"
    if "dvui_win" not in ac or "refresh(win" not in ac:
        return "fail", "AI streaming does not wake the UI"
    return "pass", "playback wakes coalesced; worker status polling bounded; async wakes wired"


@test("Frame Loop: Seq Ids Reset + Deferred Nav", "Stability")
def test_frame_loop_integrity():
    # Phase 4 (GUI/thread wiring — verified by presence):
    #  1. components.beginFrame() resets the sectionHeader/divider/statusPill
    #     id sequence every frame — without it every one of those widgets is a
    #     "first frame" id and dvui force-refreshes, pinning the app at full
    #     repaint rate whenever Settings or a status pill is visible.
    #  2. navigateToTab from worker threads is deferred through an atomic and
    #     applied on the UI thread (router history writes raced the render read).
    #  3. The native file-open dialog is polled unconditionally in appFrame —
    #     it used to be polled only by the legacy header, so Ctrl+O results were
    #     silently dropped in the default page shell.
    mn = _src("src/main.zig")
    cp = _src("src/ui/components.zig")
    st = _src("src/core/state.zig")
    if "pub fn beginFrame" not in cp or 'components.zig").beginFrame()' not in mn:
        return "fail", "per-frame id sequence reset not wired (components.beginFrame)"
    if "pending_nav" not in st or "applyPendingNav" not in mn:
        return "fail", "worker navigation not deferred to the UI thread"
    if "ui.pollFileOpen()" not in mn:
        return "fail", "file-open dialog not polled from appFrame"
    return "pass", "seq-id reset + deferred nav + file-open poll wired"


@test("Threads Detached (project-wide)", "Stability")
def test_threads_detached():
    # Discarded `_ = std.Thread.spawn(...)` leaks the pthread handle (CLAUDE.md);
    # every spawn must store + detach (or join). Repo-wide sweep is complete, so
    # this guard now walks ALL of src/ and fails if the pattern ever returns.
    offenders = []
    src = os.path.join(PROJECT_DIR, "src")
    for root, _, files in os.walk(src):
        for fn in files:
            if not fn.endswith(".zig"):
                continue
            p = os.path.join(root, fn)
            for i, line in enumerate(open(p).read().splitlines(), 1):
                if "_ = std.Thread.spawn(" in line:
                    offenders.append(f"{os.path.relpath(p, PROJECT_DIR)}:{i}")
    if offenders:
        return "fail", "leaked thread handle(s): " + ", ".join(offenders[:6])
    return "pass", "no discarded std.Thread.spawn handles in src/"


@test("TMDB Fetch Stages Results Off-Thread", "Stability")
def test_tmdb_fetch_stages_results():
    # Regression guard for the renderCatalogRail out-of-bounds crash
    # (2026-07-03): the detached fetch worker cleared/appended the LIVE
    # state.app.tmdb.results list while the UI thread iterated it mid-frame.
    # The fix: workers parse into a local list and stage it (pending_results,
    # under results_mutex); ONLY the UI thread mutates `results`, via
    # applyPendingResults() at frame start.
    api = open(os.path.join(PROJECT_DIR, "src/services/tmdb_api.zig")).read()
    parse_src = open(os.path.join(PROJECT_DIR, "src/services/tmdb_parse.zig")).read()
    main_src = _src("src/main.zig")  # includes app_services.zig frame ticks
    for needle in ("pending_results", "results_mutex", "fn applyPendingResults"):
        if needle not in api:
            return "fail", f"tmdb_api.zig lost the staged-results swap ({needle})"
    # The live-list clear may exist ONLY inside applyPendingResults (UI thread).
    clear = "results.clearRetainingCapacity()"
    before_apply = api.split("fn applyPendingResults")[0]
    if clear in before_apply.replace("pending_" + clear, ""):
        return "fail", "fetch worker clears the live results list again (UI-render race)"
    if "state.app.tmdb.results.append" in parse_src:
        return "fail", "tmdb_parse.zig appends to the live results list (must parse into `out`)"
    if "applyPendingResults()" not in main_src:
        return "fail", "appFrame no longer applies staged TMDB pages (applyPendingResults)"
    return "pass", "fetch worker stages into pending_results; UI thread owns live list"


@test("SQLite Opened Serialized (Thread-Safe)", "Stability")
def test_sqlite_serialized():
    # The one shared connection is used by the UI thread and background
    # workers; it MUST be opened SQLITE_OPEN_FULLMUTEX (serialized) or
    # concurrent access segfaults inside sqlite3Prepare — the file-open
    # launch crash (DiagnosticReports 2026-07-03 22:06).
    db = open(os.path.join(PROJECT_DIR, "src/core/db.zig")).read()
    if "sqlite3_open_v2" not in db or "SQLITE_OPEN_FULLMUTEX" not in db:
        return "fail", "db.zig no longer opens the connection serialized (FULLMUTEX)"
    return "pass", "shared sqlite connection opened SQLITE_OPEN_FULLMUTEX"


@test("Poster Pixels Freed With C Allocator", "Stability")
def test_poster_pixel_allocator():
    # core/poster.zig fetchAsync allocates pixel buffers with the C allocator;
    # freeing them with the global DebugAllocator aborts the app (freeLarge
    # assert — the 2026-07-03 shutdown crash in freeImageBuffers).
    tmdb = open(os.path.join(PROJECT_DIR, "src/services/tmdb.zig")).read()
    fib = tmdb.split("pub fn freeImageBuffers")[1].split("\n}")[0]
    if "std.heap.c_allocator.free" not in fib:
        return "fail", "freeImageBuffers no longer frees poster pixels via the C allocator"
    if "alloc.free(px)" in fib:
        return "fail", "freeImageBuffers frees c_alloc pixels with the debug allocator again"
    return "pass", "fetchAsync-owned poster pixels freed with the matching C allocator"


@test("Shared artwork is bounded before RGBA decode", "Memory")
def test_poster_decode_budget():
    poster = _src("src/core/poster.zig")
    decoder = _src("src/core/image_decode.zig")
    queue = _src("src/services/queue.zig")
    cover_providers = [
        _src("src/services/anime.zig"),
        _src("src/services/jellyfin.zig"),
        _src("src/services/plugins.zig"),
        _src("src/services/youtube.zig"),
    ]
    browser = _src("src/services/browser.zig")
    comics = _src("src/services/comics.zig")
    policy = _src("src/core/image_limits_pure.zig")
    build = _src("build.zig")
    checks = {
        "header probe precedes decode": (
            "stbi_info_from_memory" in decoder
            and decoder.index("stbi_info_from_memory") < decoder.index("stbi_load_from_memory")
        ),
        "shared allocation budget enforced": "limits.rgbaBytes(info_w, info_h, max_edge, max_bytes)" in decoder,
        "global fetch cap is race-free": "in_flight.cmpxchgWeak(" in poster
            and "if (!tryClaimSlot()) return false;" in poster,
        "queue thumbnails share safe decoder": "decodeCover(body)" in queue
            and "stbi_load_from_memory" not in _between(queue, "fn decodeThumb", "fn thumbWorker"),
        "providers avoid raw stb decode": all("stbi_load_from_memory" not in source
            for source in [*cover_providers, browser, comics]),
        "cover providers share safe decoder": all("decodeCover(" in source
            and "stbi_load_from_memory" not in source for source in cover_providers),
        "plugin artwork uses bounded transport": "fetchImage(url, img_buf.?)" in cover_providers[2]
            and "Child.init" not in _between(cover_providers[2], "pub fn fetchPoster(item: *PluginResult)", "// UI Rendering"),
        "browser and comics use distinct budgets": "browserFrame(jpeg_buf)" in browser
            and comics.count("comicPage(raw)") == 2
            and "COMIC_PAGE_MAX_RGBA_BYTES: u64 = 128 * 1024 * 1024" in policy,
        "24 MiB cap": "COVER_MAX_RGBA_BYTES: u64 = 24 * 1024 * 1024" in policy,
        "overflow-safe multiplication": "std.math.mul" in policy,
        "pure policy in build gate": "test_image_limits_pure" in build,
    }
    missing = [name for name, ok in checks.items() if not ok]
    if missing:
        return "fail", "unbounded shared artwork decode: " + ", ".join(missing)
    return "pass", "all cover providers are probed before a maximum 24 MiB RGBA allocation"


@test("Windows Port: Source Invariants", "Stability")
def test_windows_port_invariants():
    # The x86_64-windows-gnu port is comptime-gated (windows arms never run
    # natively), so guard its load-bearing invariants at source level. The
    # real gate is `zig build -Dtarget=x86_64-windows-gnu` reaching the link
    # stage with zero sema errors; these checks catch accidental regressions
    # of the arms that made that possible.
    build = _src("build.zig")
    if "MINGW_PREFIX" not in build:
        return "fail", "build.zig lost the MINGW_PREFIX env handling for Windows"
    if "torrent_wrapper.dll" not in build:
        return "fail", "build.zig no longer produces torrent_wrapper.dll on Windows"
    if "libmpv.dll.a" not in build or "libsqlite3.dll.a" not in build or "libonnxruntime.dll.a" not in build:
        return "fail", "build.zig lost the MinGW .dll.a import-lib objects (zig -l search never finds lib{name}.dll.a)"
    iog = _src("src/core/io_global.zig")
    if 'extern "kernel32" fn Sleep' not in iog:
        return "fail", "io_global.sleep lost its kernel32 Sleep arm (nanosleep does not exist on Windows)"
    if "terminateProcess" not in iog or "TerminateProcess" not in iog:
        return "fail", "io_global lost the portable terminateProcess helper"
    sync = _src("src/core/sync.zig")
    if "SRWLockExclusive" not in sync:
        return "fail", "sync.Mutex lost its SRWLOCK arm (std.c.pthread_mutex_t is void on Windows)"
    paths = _src("src/core/paths.zig")
    if "APPDATA" not in paths or "LOCALAPPDATA" not in paths:
        return "fail", "paths.zig lost the %APPDATA%/%LOCALAPPDATA% Windows arms"
    # posix kill/raw nanosleep outside io_global are Windows compile blockers.
    sl = _src("src/services/streamlink.zig")
    if "std.posix.kill" in sl:
        return "fail", "streamlink regressed to std.posix.kill (breaks Windows compile); use io_global.terminateProcess"
    if "bounded.StreamProcess.init" not in sl or "cancel_epoch" not in sl or "pub fn drainResolved()" not in sl:
        return "fail", "streamlink resolver lost bounded/cancellable process ownership or UI-thread publication"
    if "spawn(resolveWorker" not in sl or "spawnLegacy(S.worker" in sl:
        return "fail", "streamlink resolver must use an owned worker and never mutate a player from that worker"
    main = _src("src/main.zig")
    if 'application/playback_update.zig").tick();' not in main or 'services/streamlink.zig").drainResolved();' not in _src('src/application/playback_update.zig'):
        return "fail", "streamlink resolver publications are not drained on the UI thread"
    return "pass", "MINGW_PREFIX + dll.a link + win arms in io_global/sync/paths intact"


@test("Torrent streaming: readiness gate + per-container index", "Stability")
def test_stream_readiness_gate():
    # A 1080p MKV at 11% with 69 seeds sat black at 00:00 forever. Two bugs:
    #
    #  1. mpv was launched as soon as ONE piece existed. But mpv's Matroska
    #     demuxer SEEKS TO EOF during open to read the Cues + Tags, so it blocked
    #     inside demux_mkv_open() before creating a single track, waiting on bytes
    #     nothing had prioritized. Head progress was irrelevant.
    #  2. The proxy TRUNCATED the body on a read timeout after promising a
    #     Content-Length. ffmpeg cannot tell a read error from EOF, so mpv decided
    #     the file had ended and gave up -- which is why downloading more never
    #     helped.
    cp = _src("src/player/container_pure.zig")
    gate = _src("src/player/stream_gate.zig")
    pl = _src("src/player/player.zig")
    load_pure = _src("src/player/playback_load_pure.zig")
    timing = _src("src/player/playback_timing_pure.zig")
    px = _src("src/player/stream_proxy.zig")
    cpp = _src("src/torrent_wrapper.cpp")
    hdr = _src("src/torrent_wrapper.h")
    gr = _src("src/ui/grid.zig")
    bz = _src("build.zig")

    checks = {
        # Different containers demand different bytes -- that IS the feature.
        "per-container plan": ("pub fn initialPlan(" in cp and "pub fn refine(" in cp
                               and "pub fn needsTail(" in cp),
        "mkv reads its own SeekHead": "fn mkvIndexOffset(" in cp,
        "mp4 finds moov (faststart => no tail)": "fn mp4MoovOffset(" in cp,
        "avi finds idx1": "fn aviIndexOffset(" in cp,
        # Linear formats must NOT be made to wait for a tail that doesn't exist.
        "ts/flv need no tail": ".ts, .flv => false" in cp,
        # Byte-sized, never piece-sized: "last 5 pieces" is 5MB at 1MB pieces and
        # 80MB at 16MB pieces.
        "tail measured in bytes": "TAIL_FALLBACK_BYTES" in cp,
        "pure registered": "container_pure.zig" in bz,

        # The gate itself.
        "gate exists": "pub fn isReady(" in gate and "container_pure.zig" in gate,
        # It must wait on as LITTLE as possible. Waiting for the whole head + the
        # index was correct but needlessly slow: an 8 MB/s torrent still showed
        # "Buffering 87%". Playback now waits only for a duration-derived start
        # window (file size ÷ duration × two seconds, clamped); the rest of the
        # head and the index at EOF keep racing at top priority behind it, which is
        # safe only because the tail is now prioritized and the proxy no longer
        # truncates (the two things that caused the original black screen).
        "starts on a small, duration-derived head": ("START_BYTES" in cp
                                                     and "startBytesFor" in cp
                                                     and "plan.start_bytes" in gate),
        "index keeps racing after start": "index still racing" in gate,
        "player waits on the gate": "stream_gate.zig" in pl and "gate.isReady(" in pl,
        "no more instant start": "START PLAYBACK IMMEDIATELY" not in pl,

        # C++ byte-range primitives the gate needs.
        "range primitives": all(f in hdr and f in cpp for f in (
            "torrent_range_ready", "torrent_prioritize_range", "torrent_range_progress")),
        # The UI thread must not synchronously ask libtorrent about every piece
        # on every render frame. One status snapshot serves a whole range and
        # the player maintenance pass runs on a bounded wall-clock cadence.
        "range checks use status snapshots": (
            "handle.have_piece" not in _between(cpp, 'extern "C" int torrent_range_ready', 'extern "C" int torrent_range_progress')
            and "handle.have_piece" not in _between(cpp, 'extern "C" int torrent_range_progress', 'extern "C" void torrent_prioritize_range')
            and "st.pieces.get_bit" in cpp),
        "torrent maintenance is cadenced": (
            "TORRENT_MAINTENANCE_MS" in timing
            and "torrentMaintenanceDue(now_ms, p.last_torrent_maintenance_ms)" in pl),
        # Priorities BEFORE deadlines: prioritize_pieces() calls
        # remove_time_critical_pieces(), so the reverse order silently drops them.
        "priorities before deadlines": (cpp.index("prioritize_pieces(prios)")
                                        < cpp.index("set_piece_deadline(lt::piece_index_t(p), dl + (p - first_piece) * step)")),

        # An incomplete body closes the connection and invokes ffmpeg recovery;
        # it is never misreported as a successful EOF.
        "proxy reconnects incomplete bodies": "aborting so the player reconnects" in px,
        # Both proxy and player reads are bounded; the proxy closes the short
        # body at 15 seconds and mpv retains a 20-second safety backstop.
        "torrent proxy reads are bounded and cancellable": (
            "loopback_stream = true" in pl
            and "networkTimeout(request.loopback_stream)" in load_pure
            and 'return if (loopback_stream) "20" else "15"' in load_pure
            and "MAX_WAIT_MS = 15 * 1000" in cpp
            and "torrent_cancel_reads" in cpp
            and "torrent_cancel_reads" in px
        ),

        # The bar must report readiness, not whole-torrent progress.
        "buffer bar shows readiness": "gate.bufferPercent(" in gr,

        # CRASH REGRESSION: load_file blanks the video texture, but `pixels` is
        # allocated at video_w*video_h while the texture is created at the
        # current RENDER size. dvui's Texture.update hard-@panicked on a length
        # mismatch ("Texture size and supplied Content did not match"), so
        # reloading a file while a texture was alive aborted the process. The
        # render worker now publishes frames with their own w/h, the blank is
        # published AT THE TEXTURE'S size, and the UI upload recreates the
        # texture whenever the frame size differs instead of updating in place.
        "texture update sliced to texture size": ("self.frame_w = tex.width;" in pl
                                                  and "self.frame_h = tex.height;" in pl
                                                  and "tex.width != w or tex.height != h" in gr
                                                  and "dvui.Texture.update(" not in gr),
        # A read of 0 is a legitimate EOF; only a NEGATIVE read is a failure that
        # must abort the connection. Treating 0 as failure aborted every clean end.
        "eof is not an error": "if (read == 0) break;" in px and "if (read < 0) {" in px,
        # A mid-stream buffering reload must resume where it was, not fall back to
        # the coarse watch-history percent (which visibly jumps playback backwards).
        "buffering reload keeps position": '"percent-pos", c.mpv.MPV_FORMAT_DOUBLE, &cur_pct' in pl,
        # REGRESSION: loadfile used to implicitly end the previous file. Now that we
        # wait for a readable head before calling it, nothing stopped the old media
        # -- picking a new episode left the PREVIOUS one playing, audio and all,
        # behind the buffering overlay with its timeline still ticking.
        "new torrent stops the old playback": ('mpv_command_string(p.mpv_ctx, "stop")'
                                               in _src("src/services/search.zig")),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "missing: " + ", ".join(missing)
    return "pass", "head+index gate, per-container tail (mkv/mp4/avi/ts), no truncation"


@test("Stable semantic window title", "Stability")
def test_sysmeter():
    # Native titles are desktop identity, not a live telemetry dashboard. Keep
    # them stable for task switchers/tiling rules and stop the sampler that used
    # to exist solely to append CPU/MEM/THR once a second.
    mn = _src("src/main.zig")
    titlebar = _src("src/ui/titlebar.zig")
    checks = {
        "stable initial title": '.title = "Opal"' in mn,
        "semantic media title": 'ui/titlebar.zig").windowTitle(' in mn
            and 'p.playbackDisplayTitle(' in titlebar and '"{s} - Opal"' in titlebar,
        "no telemetry in native title": "titleMeters" not in mn and "sysmon.get" not in mn,
        "sampler not started": 'core/sysmon.zig").start()' not in mn,
        "property update deduplicated": "SDL_SetWindowTitle" in mn and "std.mem.eql" in mn,
        "wall-clock cadence": "monotonicMilliTimestamp" in mn and "last_check_ms" in mn,
        "no frame-count cadence": "title_ctr" not in mn,
        "Wayland desktop identity": all(s in mn for s in
                                         ("SDL_APP_NAME", "SDL_APP_ID", "SDL_VIDEO_WAYLAND_WMCLASS")),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "missing: " + ", ".join(missing)
    return "pass", "stable Opal/media title; no telemetry churn or sampler"


@test("Search subprocesses reaped on shutdown", "Stability")
def test_search_workers_reaped():
    # A superseded/detached nova2.py torrent search can outlive a clean exit and
    # orphan its Python multiprocessing pool. appDeinit sweeps them; dev.sh too.
    sr = _src("src/services/search.zig")
    mn = _src("src/main.zig")
    dev = _src("dev.sh")
    checks = {
        "reapWorkers exists": "pub fn reapWorkers(" in sr and "engines/nova2.py" in sr,
        # Was "os-gated pkill": reapWorkers early-returned on anything that
        # wasn't linux/macos, so Windows orphaned a python process per search.
        # It now routes through the portable io_global helper with no OS gate.
        "portable kill, no OS gate": "killByCommandLine(" in sr,
        "appDeinit cancels search": "search.shutdown()" in mn,
        "shutdown reaps workers": "pub fn shutdown()" in sr and "reapWorkers();" in sr,
        "dev.sh reaps too": "pkill -f engines/nova2.py" in dev,
    }
    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "reap wiring incomplete: " + ", ".join(missing)
    return "pass", "nova2.py search workers reaped on clean shutdown (appDeinit + dev.sh)"




@test("Keyboard close uses normal teardown and unmaps first", "Stability")
def test_keyboard_close_uses_normal_teardown_and_unmaps_first():
    inputs = _src("src/ui/input.zig")
    mn = _src("src/main.zig")
    player = _src("src/player/player.zig")
    checks = {
        "ctrl-w closes final window": "fn closePlayerOrApp()" in inputs
        and "requestAppClose();" in inputs,
        "ctrl-w bypasses text focus": inputs.index("if (key == .w)")
        < inputs.index("If a text entry is focused"),
        "ctrl-q avoids process exit": "std.process.exit" not in inputs,
        "normal close latch used": '@import("titlebar.zig").close_requested = true;' in inputs,
        "surface hidden before teardown": "SDL_HideWindow" in mn
        and mn.index("SDL_HideWindow") < mn.index("workers.armShutdownDeadline"),
        "surface access desktop-only": 'if (comptime !@import("build_options").headless)' in mn
        and mn.index('if (comptime !@import("build_options").headless)')
        < mn.index("SDL_HideWindow"),
        "playback stopped asynchronously": "pub fn stopForShutdown" in player
        and "mpv_command_async" in player,
        # Snapshotting mpv and joining render threads can block. The surface
        # must disappear before those operations; playback still stops through
        # the asynchronous command on the normal teardown path.
        "surface hidden before synchronous snapshots": "p.stopForShutdown()" in mn
        and mn.index("SDL_HideWindow") < mn.index("captureCloseSession()")
        and mn.index("SDL_HideWindow") < mn.index("p.stopRenderWorker()"),
        "raw SDL close is latched": "SDL_WINDOWEVENT_CLOSE" in mn
        and "sdl_close_requested.store(true" in mn
        and "sdl_close_requested.load(.acquire)" in mn,
    }
    missing = [k for k, ok in checks.items() if not ok]
    if missing:
        return "fail", "keyboard close regression: " + ", ".join(missing)
    return "pass", "Ctrl+W/Ctrl+Q use normal teardown; native surface unmaps first"


@test("Native capture targets isolate every fixture profile", "Stability")
def test_native_capture_profile_isolation():
    build = _src("build.zig")
    start = build.find("const native_capture_runs =")
    end = build.find('\n    }', build.find("for (native_capture_runs)", start))
    scope = build[start:end] if start >= 0 and end > start else ""
    runs = ("run_gallery_tests", "run_media_tests", "run_shell_tests",
            "run_modal_tests", "run_activity_tests")
    fields = ("HOME", "USERPROFILE", "XDG_CONFIG_HOME", "XDG_CACHE_HOME",
              "XDG_DATA_HOME", "APPDATA", "LOCALAPPDATA")
    checks = {
        "all native fixture runners covered": all(f".run = {run}" in scope for run in runs),
        "private cache profiles": "native-fixture-profiles" in build and
        "std.fs.path.resolve" in scope and "fixture.name" in scope,
        "profile environment assigned": all(
            f'fixture.run.setEnvironmentVariable("{field}"' in scope for field in fields),
        "network worker admission disabled": all(
            "beginShutdownAndDrain" in _src(path) for path in (
                "src/ui/shell_native_test.zig", "src/ui/modals_native_test.zig",
                "src/ui/activity_native_test.zig")),
    }
    missing = [label for label, okay in checks.items() if not okay]
    if missing:
        return "fail", "native fixture isolation: " + ", ".join(missing)
    return "pass", "all five native capture runners use private cache HOME/XDG profiles"


@test("Lua restriction runs in a real interpreter", "Stability")
def test_lua_prelude_runtime():
    import shutil
    from pathlib import Path
    if not (shutil.which("lua") or shutil.which("luajit")):
        return "skip", "Lua runtime unavailable; execution approval policy runs in Zig unit gate"
    result = subprocess.run([sys.executable, str(Path(__file__).resolve().parents[1] / "test_lua_execution_policy.py")],
                            capture_output=True, text=True, timeout=10)
    if result.returncode != 0:
        return "fail", result.stderr[-1200:]
    return "pass", "shipped prelude denies package/debug/native loader recovery in real Lua runtime"


@test("Battery/thermal power policy drives pacing, previews and redraw floors", "Stability")
def test_power_policy_wiring():
    # REGRESSION: iOS heated during use — 60/120 Hz display link with no cap,
    # grid loading overlays paired animatedRefresh with an unconditional
    # dvui.refresh (unbounded), blank YouTube cards polled at 10 Hz forever.
    pure = _src("src/core/power_policy_pure.zig")
    power = _src("src/core/power.zig")
    comp = _src("src/ui/components.zig")
    grid = _src("src/ui/grid.zig")
    yt = _src("src/services/youtube.zig")
    frame = _src("src/ui/ios_frame.zig")
    bridge = _src("mobile/ios/bridge.m")
    checks = {
        "pure policy + regression tests": "pub fn evaluate(" in pure
            and 'test "regression: ProMotion devices never request a 120 Hz UI"' in pure,
        "evaluated each frame": 'core/power.zig").update()' in _src("src/app_services.zig")
            and "pure.evaluate(" in power,
        "redraw floor routes through policy": "minAnimIntervalUs()" in comp,
        "grid overlays bounded": 'animatedRefresh(33_000);\n        dvui.refresh(null' not in grid
            and 'animatedRefresh(33_000);\n                    dvui.refresh(null' not in grid,
        "yt blank cards poll only while waiting for a slot": "!item.thumb_fetching and item.thumbnail_url_len > 0" in yt,
        "previews gated": "previewsAllowed()" in _src("src/ui/live_tv_previews.zig"),
        "iOS display link paced": "host.setFrameRate(power.update().frames)" in frame
            and "preferredFrameRateRange" in bridge and "SDLIosMainCallbacksDisplayLink" in bridge,
        "iOS LPM/thermal observed": "NSProcessInfoThermalStateDidChangeNotification" in bridge
            and "isLowPowerModeEnabled" in bridge,
        "iOS background video suspended": "suspendBackgroundVideo()" in _src("src/ios.zig")
            and "UIApplicationWillEnterForegroundNotification" in bridge,
        "iOS VideoToolbox decode": '"videotoolbox-copy"' in _src("src/player/hwdec_feedback_pure.zig"),
    }
    missing = [k for k, v in checks.items() if not v]
    if missing:
        return "fail", "power policy wiring missing: " + ", ".join(missing)
    return "pass", "policy evaluated per frame; iOS link capped; previews/redraws bounded"
