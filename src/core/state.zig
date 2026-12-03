const std = @import("std");
const dvui = @import("dvui");
const c = @import("c.zig");
const player = @import("../player/player.zig");
const paths = @import("paths.zig");
const MediaPlayer = player.MediaPlayer;
const thumbnail = @import("../player/thumbnail.zig");
const subtitles_mod = @import("../player/subtitles.zig");
const podcasts_pure = @import("../services/podcasts_pure.zig");
const radio_pure = @import("../services/radio_pure.zig");
const iptv_pure = @import("../services/iptv_pure.zig");
const reader_pure = @import("../services/reader_pure.zig");
const music_pure = @import("../services/music_subsonic_pure.zig");
const audiobookshelf_pure = @import("../services/audiobookshelf_pure.zig");
const opds_pure = @import("../services/opds_pure.zig");
const lsync_pure = @import("../services/library_sync_pure.zig");
const anime_schedule_pure = @import("../services/anime_schedule_pure.zig");

// ══════════════════════════════════════════════════════════
// Type Definitions
// ══════════════════════════════════════════════════════════

pub const GridMode = enum { auto, cols_1, cols_2, cols_3, cols_4 };
pub const ContentProvider = enum { mpv, comic_viewer };
pub const VideoFillMode = enum { fit, balanced, cover };
pub const DrawerTab = enum { Search, Downloads, TMDB, YouTube, Queue, Comics, Anime, Podcasts, Radio, History, RSS, Jellyfin, Plex, Plugins, Logs, Settings, AI, Web, Audiobooks, Opds, Novels, Vndb, Drama, Iptv, Music, Wallpapers };
pub const SettingsTab = enum { General, Playback, Network, Subtitles, Storage, WebUi, Scripts, AI, LangLearn, FileAssoc, LiveTv, Profiles, About };
pub const TmdbView = enum { Trending, Search, Favorites, Watchlist, Watching };
pub const TmdbCategory = enum { trending, now_playing, top_rated, upcoming, popular };
pub const TmdbMediaFilter = enum { all, movie, tv };
pub const TmdbTimeWindow = enum { day, week };

pub const MAX_SEARCH_HISTORY: usize = 50;
pub const MAX_QUERY_LEN: usize = 256;
pub const MAX_DL_HISTORY: usize = 100;
pub const MAX_DL_NAME_LEN: usize = 256;
pub const MAX_DL_LINK_LEN: usize = 4096;

/// Capacity of the forwarded-open FIFO (remote /api/open). Must be declared
/// at container level: struct fields cannot be interleaved with declarations.
pub const REMOTE_OPEN_QUEUE_CAP: usize = 8;
pub const RemoteOpenEntry = struct {
    /// 4096, not 2048: a paired browser hands over signed CDN playlist URLs
    /// whose query alone can pass 2 KB (`browser_link_pure.MAX_URL`).
    path: [4096]u8 = std.mem.zeroes([4096]u8),
    path_len: usize = 0,
    /// HTTP identity for a stream a paired browser found (kind "browser").
    /// Empty for every other producer.
    referer: [2048]u8 = std.mem.zeroes([2048]u8),
    referer_len: usize = 0,
    origin: [256]u8 = std.mem.zeroes([256]u8),
    origin_len: usize = 0,
    user_agent: [512]u8 = std.mem.zeroes([512]u8),
    user_agent_len: usize = 0,
    kind: [16]u8 = std.mem.zeroes([16]u8),
    kind_len: usize = 0,
    art: [1024]u8 = std.mem.zeroes([1024]u8),
    art_len: usize = 0,
    title: [512]u8 = std.mem.zeroes([512]u8),
    title_len: usize = 0,
    subtitle: [256]u8 = std.mem.zeroes([256]u8),
    subtitle_len: usize = 0,
};

pub const MAX_ANIME_EPISODES = @import("../services/anime_catalog_pure.zig").capacity;

pub const AnimeResult = struct {
    id: [64]u8 = std.mem.zeroes([64]u8),
    id_len: usize = 0,
    anilist_id: i64 = 0,
    name: [128]u8 = std.mem.zeroes([128]u8),
    name_len: usize = 0,
    name_english: [128]u8 = std.mem.zeroes([128]u8),
    name_english_len: usize = 0,
    episodes: u16 = 0,

    score: f32 = 0.0,
    overview: [512]u8 = std.mem.zeroes([512]u8),
    overview_len: usize = 0,
    // Widened to [256] so scraper sources (dooplay/animestream) with long cover
    // URLs aren't truncated → broken cover. Jikan's ~57-char CDN URLs are
    // unaffected. All copy sites bound with @min against .len, so this is safe.
    poster_url: [256]u8 = std.mem.zeroes([256]u8),
    poster_url_len: usize = 0,

    // Jikan metadata for the detail header (parsed via anime_pure.parseJikanMeta).
    atype: [16]u8 = std.mem.zeroes([16]u8), // "TV"/"Movie"/"OVA"/"ONA"/"Special"/"Music"
    atype_len: usize = 0,
    year: u16 = 0, // release year (aired.prop.from.year / top-level "year")
    airing: bool = false, // currently airing

    // UI state
    expanded: bool = false,
    poster_fetching: bool = false,
    // Failure latch (mirrors TmdbItem): a completed fetch that produced no
    // pixels marks poster_failed so the grid stops re-spawning a worker every
    // frame. poster_attempted distinguishes "never tried" from "tried & failed".
    poster_attempted: bool = false,
    poster_failed: bool = false,
    poster_pixels: ?[]u8 = null,
    poster_w: u32 = 0,
    poster_h: u32 = 0,
    poster_tex: ?dvui.Texture = null,
};

/// One live-action Asian drama catalog card (TMDB discover/search).
/// Mirrors AnimeResult's lazy-poster shape so the grid reuses poster.uploadIfReady.
pub const DramaResult = struct {
    id: [12]u8 = std.mem.zeroes([12]u8), // TMDB tv id
    id_len: usize = 0,
    name: [160]u8 = std.mem.zeroes([160]u8),
    name_len: usize = 0,
    overview: [512]u8 = std.mem.zeroes([512]u8),
    overview_len: usize = 0,
    poster_path: [80]u8 = std.mem.zeroes([80]u8), // TMDB path ("/abc.jpg")
    poster_path_len: usize = 0,
    year: [8]u8 = std.mem.zeroes([8]u8),
    year_len: usize = 0,
    vote: f32 = 0,
    origin: u8 = 0, // @intFromEnum(drama_pure.Origin)

    // Lazy poster (same pattern as AnimeResult).
    poster_fetching: bool = false,
    poster_attempted: bool = false,
    poster_failed: bool = false,
    poster_pixels: ?[]u8 = null,
    poster_w: u32 = 0,
    poster_h: u32 = 0,
    poster_tex: ?dvui.Texture = null,
};

/// Anime browse modes (Netflix-style mode toolbar).
pub const AnimeMode = enum { trending, seasonal, calendar, search, mylist };

/// Seasonal-mode selector: this season, a specific cour, or upcoming.
pub const AnimeSeasonSel = enum { now, winter, spring, summer, fall, upcoming };

/// One franchise relation (Sequel/Prequel/Side Story/…) for the detail rail.
pub const AnimeRelation = struct {
    mal_id: [16]u8 = std.mem.zeroes([16]u8),
    mal_id_len: usize = 0,
    name: [128]u8 = std.mem.zeroes([128]u8),
    name_len: usize = 0,
    rel_type: [24]u8 = std.mem.zeroes([24]u8), // "Sequel","Prequel","Side Story"…
    rel_type_len: usize = 0,
};

/// One Continue-Watching entry (resume the next episode of a series).
pub const ContinueItem = struct {
    mal_id: [16]u8 = std.mem.zeroes([16]u8),
    mal_id_len: usize = 0,
    title: [128]u8 = std.mem.zeroes([128]u8),
    title_len: usize = 0,
    // [256] mirrors AnimeResult.poster_url so long scraper cover URLs survive.
    poster_url: [256]u8 = std.mem.zeroes([256]u8),
    poster_url_len: usize = 0,
    last_episode: u16 = 0,
    total_episodes: u16 = 0,
    // Lazy poster (same pattern as AnimeResult).
    poster_fetching: bool = false,
    // Failure-latch: a worker that ran but produced no pixels marks poster_failed
    // so the renderer stops re-spawning a fetch every frame (thread/alloc storm).
    // poster_attempted distinguishes "never tried" from "tried & failed".
    poster_attempted: bool = false,
    poster_failed: bool = false,
    poster_pixels: ?[]u8 = null,
    poster_w: u32 = 0,
    poster_h: u32 = 0,
    poster_tex: ?dvui.Texture = null,
};

pub const BrowserLink = struct {
    url: [512]u8 = std.mem.zeroes([512]u8),
    url_len: usize = 0,
    text: [128]u8 = std.mem.zeroes([128]u8),
    text_len: usize = 0,
};

/// One TV season (from TMDB /tv/{id} → seasons[]).
pub const TvSeason = struct {
    season_number: i32 = 0,
    name: [64]u8 = std.mem.zeroes([64]u8),
    name_len: usize = 0,
    episode_count: u16 = 0,
    air_date: [12]u8 = std.mem.zeroes([12]u8),
    air_date_len: usize = 0,
    poster_path: [64]u8 = std.mem.zeroes([64]u8),
    poster_path_len: usize = 0,
};

/// One TV episode (from TMDB /tv/{id}/season/{n} → episodes[]).
pub const TvEpisode = struct {
    episode_number: i32 = 0,
    name: [128]u8 = std.mem.zeroes([128]u8),
    name_len: usize = 0,
    overview: [512]u8 = std.mem.zeroes([512]u8),
    overview_len: usize = 0,
    air_date: [12]u8 = std.mem.zeroes([12]u8),
    air_date_len: usize = 0,
    still_path: [80]u8 = std.mem.zeroes([80]u8),
    still_path_len: usize = 0,
    vote_average: f32 = 0,
    runtime: u16 = 0,
    // Episode still image (lazy-loaded from TMDB image CDN on demand)
    still_fetching: bool = false,
    still_attempted: bool = false,
    still_pixels: ?[]u8 = null,
    still_w: u32 = 0,
    still_h: u32 = 0,
    still_tex: ?dvui.Texture = null,
};

/// One TV Continue-Watching entry (resume the next episode of a series).
pub const TvContinueItem = struct {
    tmdb_id: i32 = 0,
    name: [128]u8 = std.mem.zeroes([128]u8),
    name_len: usize = 0,
    poster_path: [64]u8 = std.mem.zeroes([64]u8),
    poster_path_len: usize = 0,
    season: u16 = 0,
    episode: u16 = 0,
};

pub const TmdbItem = struct {
    id: i32 = 0,
    imdb_id: [16]u8 = std.mem.zeroes([16]u8),
    imdb_id_len: usize = 0,
    title: [128]u8 = std.mem.zeroes([128]u8),
    title_len: usize = 0,
    year: [8]u8 = std.mem.zeroes([8]u8),
    year_len: usize = 0,
    release_date: [16]u8 = std.mem.zeroes([16]u8),
    release_date_len: usize = 0,
    rating: f32 = 0,
    overview: [512]u8 = std.mem.zeroes([512]u8),
    overview_len: usize = 0,
    media_type: [8]u8 = std.mem.zeroes([8]u8),
    media_type_len: usize = 0,
    genre_text: [64]u8 = std.mem.zeroes([64]u8),
    genre_text_len: usize = 0,
    // Cinemeta supplies absolute IMDb/Amazon poster URLs (>64 bytes), whereas
    // TMDB supplies short relative paths. Keep either address intact.
    poster_path: [256]u8 = std.mem.zeroes([256]u8),
    poster_path_len: usize = 0,
    poster_fetching: bool = false,
    // Failure latch: a fetch that completed (fetching true→false) without
    // producing pixels marks poster_failed so the renderer stops re-spawning a
    // worker every frame (thread/alloc storm). poster_attempted distinguishes
    // "never tried" from "tried and failed".
    poster_attempted: bool = false,
    poster_failed: bool = false,
    poster_pixels: ?[]u8 = null,
    poster_w: u32 = 0,
    poster_h: u32 = 0,
    poster_tex: ?dvui.Texture = null,
    expanded: bool = false,
};

pub const JfView = enum { Libraries, Browse, Search, Resume };

/// Audiobookshelf client view: pick a library, then browse its books.
pub const AbsView = enum { Libraries, Books };

pub const JfItem = struct {
    id: [64]u8 = std.mem.zeroes([64]u8),
    id_len: usize = 0,
    media_source_id: [64]u8 = std.mem.zeroes([64]u8),
    media_source_id_len: usize = 0,
    name: [256]u8 = std.mem.zeroes([256]u8),
    name_len: usize = 0,
    media_type: [32]u8 = std.mem.zeroes([32]u8),
    media_type_len: usize = 0,
    year: u16 = 0,
    overview: [512]u8 = std.mem.zeroes([512]u8),
    overview_len: usize = 0,
    is_folder: bool = false,
    has_subtitles: bool = false,
    // Item carries a Primary image (parsed from ImageTags) — lets the web
    // companion render a poster card vs. a text-only fallback row.
    has_image: bool = false,
    runtime_ticks: i64 = 0,
    played_ticks: i64 = 0,
    is_favorite: bool = false,
    is_played: bool = false,
    user_data_gen: u32 = 0,
    poster_fetching: bool = false,
    // Failure latch (mirrors TmdbItem): a fetch that completed without
    // producing pixels marks poster_failed so the renderer stops re-spawning a
    // worker every frame. poster_attempted distinguishes "never tried" from
    // "tried and failed".
    poster_attempted: bool = false,
    poster_failed: bool = false,
    poster_pixels: ?[]u8 = null,
    poster_w: u32 = 0,
    poster_h: u32 = 0,
    poster_tex: ?dvui.Texture = null,
    expanded: bool = false,
};

pub const JfLibrary = struct {
    id: [64]u8 = std.mem.zeroes([64]u8),
    id_len: usize = 0,
    name: [64]u8 = std.mem.zeroes([64]u8),
    name_len: usize = 0,
    collection_type: [32]u8 = std.mem.zeroes([32]u8),
    collection_type_len: usize = 0,
};

pub const JfNavEntry = struct {
    parent_id: [64]u8 = std.mem.zeroes([64]u8),
    parent_id_len: usize = 0,
    name: [128]u8 = std.mem.zeroes([128]u8),
    name_len: usize = 0,
};

pub const YtItem = struct {
    video_id: [32]u8 = std.mem.zeroes([32]u8),
    video_id_len: usize = 0,
    title: [128]u8 = std.mem.zeroes([128]u8),
    title_len: usize = 0,
    uploader: [64]u8 = std.mem.zeroes([64]u8),
    uploader_len: usize = 0,
    // "UC…" id — powers the clickable channel → channel-videos view.
    channel_id: [32]u8 = std.mem.zeroes([32]u8),
    channel_id_len: usize = 0,
    duration: i64 = 0,
    views: i64 = 0,
    thumbnail_url: [512]u8 = std.mem.zeroes([512]u8),
    thumbnail_url_len: usize = 0,
    thumb_fetching: bool = false,
    thumb_request_id: u64 = 0,
    // Failure-latch: a thumb worker that ran but produced no pixels (404 /
    // undecodable) marks thumb_failed so the grid stops re-spawning a full
    // HTTP+DB worker every frame. thumb_attempted = "tried" vs "never tried".
    thumb_attempted: bool = false,
    thumb_attempts: u8 = 0,
    thumb_ready_ms: i64 = 0,
    thumb_failed: bool = false,
    thumb_pixels: ?[]u8 = null,
    thumb_w: u32 = 0,
    thumb_h: u32 = 0,
    thumb_tex: ?dvui.Texture = null,
};

// ══════════════════════════════════════════════════════════
// Structured Application State (Phase 2b)
// ══════════════════════════════════════════════════════════

fn initVoiceBuf() [16]u8 {
    var buf: [16]u8 = std.mem.zeroes([16]u8);
    @memcpy(buf[0..4], "Luna");
    return buf;
}

fn initTranslateLangBuf() [8]u8 {
    var buf: [8]u8 = std.mem.zeroes([8]u8);
    @memcpy(buf[0..2], "es");
    return buf;
}

pub const AppState = struct {
    // ── UI ──
    incognito_mode: bool = false,
    // Adaptive 1.0× default. DVUI handles display DPI; the shell adapts its
    // navigation/grid breakpoints to available on-screen points.
    ui_scale: f32 = 1.0,
    // When true (the default), 1.0× is the adaptive density: screen-size
    // responsiveness remains automatic. Picking another scale makes it a
    // persistent manual override.
    ui_scale_auto: bool = true,
    channel_previews: bool = true,
    reduce_motion: bool = false,
    /// macOS: merge Opal's top bar into a transparent title bar (opt-in,
    /// applied at launch — experimental until header clicks are verified).
    unified_titlebar: bool = false,
    // Set true once config.load() has run, so the first frame can safely
    // decide whether to apply the auto device scale (config load is async on
    // the init worker; without this the device scale could race the saved
    // ui_scale/ui_scale_auto values).
    // Release/acquire atomic: the detached config worker stores `true` AFTER it
    // has applied every saved pref (incl. tmdb.api_key bytes+len), so a UI/worker
    // thread that loads `true` with .acquire is guaranteed to see the fully
    // published key — fixes both the fire-before-ready race and the torn key read
    // that left the first-launch Trending fetch permanently empty.
    config_loaded: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // Published after config + optional mpv-script discovery. The UI uses this
    // narrow barrier to prewarm libmpv while unrelated startup I/O continues.
    player_prewarm_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // Random, persistent per-install identity shared by server adapters. This
    // prevents every Opal client from appearing as the same physical device.
    install_id: [32]u8 = std.mem.zeroes([32]u8),
    grid_mode: GridMode = .auto,
    watching_filter: u8 = 0,
    watching_kind_filter: u8 = 0,
    seek_sync: bool = false,
    // Hardware video decoding (VideoToolbox/VAAPI/D3D11 via mpv "auto-safe").
    // ON by default — software decode was the main CPU eater during playback;
    // auto-safe falls back to software per-codec when hw fails, so there's no
    // compatibility downside. Persisted as "hwdec2" (legacy "hwdec" rows were
    // auto-persisted 0 and are deliberately ignored — apfel-migration pattern).
    hwdec_enabled: bool = true,
    show_cell_overlay: bool = true,
    hovered_cell_idx: ?usize = null,
    // Show the complete frame by default. Cropping is an explicit choice.
    video_fill_mode: VideoFillMode = .fit,
    cheatsheet_open: bool = false,
    /// Command palette overlay (Ctrl/Cmd+K). Ephemeral — deliberately not
    /// persisted; reopening the app into a modal search box would be hostile.
    command_palette_open: bool = false,
    media_info_open: bool = false,
    stats_overlay_open: bool = false,
    sub_picker_open: bool = false,
    playlist_drawer_open: bool = false,
    last_mouse_x: f32 = 0,
    last_mouse_y: f32 = 0,
    last_mouse_move_ms: i64 = 0,
    magnet_buf: [2048]u8 = std.mem.zeroes([2048]u8),
    drawer_open: bool = false,
    drawer_tab: DrawerTab = .Search,
    drawer_width_px: f32 = 640.0,
    sidebar_closed_groups: u8 = 0b11100, // Read, Web, and Manage start folded.

    // ── Page-shell redesign (see ui/shell.zig) ──
    // The new website-like page router is the default UI. Set OPAL_PAGE_SHELL=0
    // to fall back to the legacy header+grid+drawer layout.
    page_shell_enabled: bool = true,
    router: @import("router.zig").History = .{},
    // In-page sub-navigation for the shell's Browse / Library / System routes.
    browse_source: DrawerTab = .TMDB,
    library_tab: DrawerTab = .Queue,
    system_tab: DrawerTab = .Logs,
    /// Sub-tab of the Plugins route (its own nav-bar menu since the split from
    /// the old combined "Logs & Plugins" page).
    plugin_tab: @import("router.zig").PluginTab = .sources,

    // dvui window handle — set once in appInit. Stored here so worker
    // threads (e.g. the mpv render-update callback) can wake the UI loop
    // via dvui.refresh(win, @src(), null) from any thread.
    dvui_win: ?*dvui.Window = null,

    // Headless server mode: when true, the app runs without a window/display.
    // mpv stays fully active for audio + control, but no render context is
    // created and no pixel buffer is allocated. Default false → windowed mode
    // is byte-identical to before.
    is_headless: bool = false,

    // Window geometry persistence
    win_x: i32 = 0,
    win_y: i32 = 0,
    win_w: i32 = 1440,
    win_h: i32 = 800,
    win_restore_pending: bool = false,
    is_drawer_resizing: bool = false,
    drawer_expanded: bool = false,
    drawer_saved_width: f32 = 640.0,
    rss_show_add: bool = false,
    dragging_magnet_buf: [4096]u8 = std.mem.zeroes([4096]u8),
    dragging_magnet_len: usize = 0,
    last_clicked_search_idx: usize = 99999,
    last_clicked_time: i64 = 0,
    nsfw_filter_enabled: bool = true,
    continue_hide_nsfw: bool = true,
    /// Opt-in: mask Continue covers and titles until hovered (shared screens).
    continue_private: bool = false,
    // Route image-gallery / art / booru URLs to gallery-dl instead of the HTTP
    // downloader. Effective only when a gallery-dl binary is installed (see
    // services/gallerydl.zig enabled()); default ON.
    gallerydl_enabled: bool = true,
    // Opt-in browser fallback for blocked scraper fetches: when a plain HTTP
    // fetch comes back as a Cloudflare / DDoS-Guard / captcha challenge, retry
    // through the paired browser, then the anti-detect engine
    // (services/extraction_policy_pure.zig). Default OFF: no extraction path
    // starts or borrows a browser until the user turns this on.
    extraction_browser_opt_in: bool = false,

    // ── Playback options verified present in upstream mpv (2026-08-01) ──
    // All three default OFF: each trades something real, so none should turn
    // itself on. See player.zig for what each costs.
    /// `prefetch-playlist` — start the next playlist item while this one plays.
    prefetch_playlist: bool = false,
    torrent_memory_only: bool = false,
    torrent_memory_limit_mib: i32 = 256,
    /// `audio-spdif` — bitstream compressed audio to an AVR instead of decoding.
    audio_passthrough: bool = false,
    /// `audio-exclusive` — take exclusive control of the output device.
    audio_exclusive: bool = false,
    // "Personalized suggestions (local-only)" — gates the activity/taste
    // engine (services/activity.zig): recording AND the Home "For You" row.
    taste_enabled: bool = true,
    // Encrypted persistent content cache (core/content_cache.zig): cache search
    // results / browse listings to disk so cold-start views paint instantly,
    // refreshing in the background when stale (SWR). Default ON.
    content_cache_enabled: bool = true,
    universal_search: bool = true, // Default to universal mode (the king feature)
    nsfw_confirm_pending: bool = false,
    nsfw_confirm_link_buf: [4096]u8 = std.mem.zeroes([4096]u8),
    nsfw_confirm_link_len: usize = 0,
    nsfw_confirm_name_buf: [256]u8 = std.mem.zeroes([256]u8),
    nsfw_confirm_name_len: usize = 0,
    settings_open: bool = false,
    settings_tab: SettingsTab = .General,
    deps_modal_open: bool = false,
    deps_modal_checked: bool = false,
    toast_buf: [128]u8 = std.mem.zeroes([128]u8),
    toast_len: usize = 0,
    toast_expire: i64 = 0, // wall-clock ms deadline (milliTimestamp), NOT seconds
    toast_type: ToastType = .info,
    // Monotonic per-toast id. Keys the toast fade-in's AnimateWidget id so each
    // new toast re-triggers the fade — toast_expire has only 1s granularity, so
    // two toasts in the same second would otherwise collide and the 2nd wouldn't
    // fade (see footer.renderToast).
    toast_seq: u64 = 0,
    config_dirty: bool = false,
    last_config_save: i64 = 0,
    // ── Usage metrics (Home dashboard) ──
    usage_seconds_total: i64 = 0, // persisted lifetime seconds in-app
    usage_last_tick: i64 = 0, // last accrual timestamp (in-memory)
    session_start_s: i64 = 0, // this session's launch timestamp (in-memory)
    proxy_url: [128]u8 = std.mem.zeroes([128]u8), // e.g. "socks5://127.0.0.1:1080"
    proxy_url_len: usize = 0,
    // DPI-bypass sidecar (services/dpi_bypass.zig): a loopback proxy that
    // fragments the TLS ClientHello to defeat SNI-based ISP blocking. Off by
    // default; mode is one of the CLI's "sni" / "split:1".
    dpi_bypass_enabled: bool = false,
    dpi_bypass_mode: [16]u8 = std.mem.zeroes([16]u8),
    dpi_bypass_mode_len: usize = 0,

    // ── Workspace UI ──
    ws_save_open: bool = false,
    ws_load_open: bool = false,
    ws_name_input: [64]u8 = std.mem.zeroes([64]u8),
    ws_names: [16][64]u8 = std.mem.zeroes([16][64]u8),
    ws_name_lens: [16]usize = std.mem.zeroes([16]usize),
    ws_count: usize = 0,

    // ── Player ──
    players: std.ArrayListUnmanaged(*MediaPlayer) = .empty,
    active_player_idx: usize = 0,
    fullscreen_player_idx: ?usize = null,
    pending_remove_player_idx: i32 = -1,
    auto_advance: bool = true,
    // ── M3U playlist playback behavior (drawer Playlist tab) ──
    // Advance decisions route through player/playlist_pure.zig
    // (nextIndex/prevIndex). Persisted as config keys like auto_advance.
    playlist_repeat: @import("../player/playlist_pure.zig").RepeatMode = .off,
    playlist_shuffle: bool = false,
    // Persists the active shuffle permutation across restarts. Both M3U and
    // durable Queue playback derive their order from this shared seed.
    playlist_shuffle_seed: u64 = 0,

    // ── Recently closed players (Ctrl+Shift+T undo stack) ──
    closed_urls: [16][2048]u8 = std.mem.zeroes([16][2048]u8),
    closed_url_lens: [16]usize = std.mem.zeroes([16]usize),
    closed_count: usize = 0,

    // ── Session restore: URLs loaded in players at last exit ──
    session_restore_urls: [16][2048]u8 = std.mem.zeroes([16][2048]u8),
    session_restore_lens: [16]usize = std.mem.zeroes([16]usize),
    session_restore_count: usize = 0,
    session_restore_done: bool = false,
    session_saved: bool = false,
    session_close_captured: bool = false,
    session_route: @import("router.zig").Route = .home,
    session_position: f64 = 0,
    session_duration: f64 = 0,
    session_paused: bool = true,
    session_speed: f64 = 1,
    session_file_idx: i32 = -1,
    session_tv_id: i32 = 0,
    session_tv_season: i32 = 0,
    session_tv_episode: i32 = 0,
    resume_prompt_session: bool = false,

    // ── Pending TV watch commit ──
    // Armed when the user launches an episode; committed (DB + Trakt +
    // Continue-Watching upsert + in-memory flag) only after playback actually
    // reaches the completion threshold (tmdb_pure.tvWatchCommitDue) —
    // clicking ▶ alone no longer marks anything watched. Written by the UI
    // thread on arm; read + committed from the player event thread (bool
    // flip-gated, same convention as the worker-written watched flags).
    pending_watch: struct {
        armed: bool = false,
        committed: bool = false,
        tmdb_id: i32 = 0,
        season: i32 = 0,
        episode: i32 = 0,
        name: [128]u8 = std.mem.zeroes([128]u8),
        name_len: usize = 0,
        poster_path: [64]u8 = std.mem.zeroes([64]u8),
        poster_path_len: usize = 0,
    } = .{},

    /// Which episode the player is currently playing, for the whole playback.
    ///
    /// Distinct from `pending_watch`, which is *consumed* at the completion
    /// commit and so cannot carry this. The player needs the binding to persist
    /// for the entire session in order to save a per-episode resume position into
    /// tv_watched (keyed by tmdb_id+season+episode — real episode identity, unlike
    /// watch_history, whose `name` PK holds a torrent display name or a URL
    /// depending on which of its two writers got there first).
    ///
    /// The binding is to a specific stream URL, not just "an episode is playing".
    /// `armed` is set when an episode is launched; the next file the player loads
    /// claims it and copies its URL into `url`, at which point `active` is true.
    /// Save/resume then only fire when the player's current URL MATCHES.
    ///
    /// Without that URL guard, playing an episode and then playing a movie would
    /// write the movie's position into the episode's resume row and then resume
    /// the movie at the episode's timestamp — the binding has to end when the
    /// media does.
    playing_episode: struct {
        armed: bool = false,
        active: bool = false,
        tmdb_id: i32 = 0,
        season: i32 = 0,
        episode: i32 = 0,
        url: [4096]u8 = std.mem.zeroes([4096]u8),
        url_len: usize = 0,

        played_seconds: f64 = 0,
        sample_ms: i64 = 0,
        sample_pos: f64 = 0,

        pub fn matches(self: *const @This(), url: []const u8) bool {
            return self.active and self.url_len > 0 and
                std.mem.eql(u8, self.url[0..self.url_len], url);
        }
    } = .{},

    // First-run onboarding. Defaults FALSE so a fresh install runs the wizard.
    //
    // It defaulted true — i.e. off — because the wizard was once a macOS/brew
    // dependency checklist that just nagged on Windows. That is no longer what
    // it is: page 0 now offers to install the starter sources (without which
    // search and "click a movie" return nothing at all), and
    // points at the AI settings; the rest is a feature tour. Leaving it off
    // meant every new user landed on the full UI with no orientation and no
    // sources — reported as "TMDB shows no output when I click on any movie"
    // and "its kinda confusing, the whole ui" (issue #21).
    //
    // Existing installs are unaffected: config.load() honors a persisted
    // `onboarded` row, and grandfathers any config carrying a real TMDB key or
    // installed sources.
    onboarded: bool = false,

    // ── "Resume last played?" launch prompt (replaces silent session restore) ──
    init_history_loaded: bool = false, // set on the init worker after watch.load()
    resume_prompt_checked: bool = false, // one-shot: armed once watch history loads
    resume_prompt_active: bool = false, // banner currently shown
    resume_prompt_link: [2048]u8 = std.mem.zeroes([2048]u8), // URL/magnet/path to reopen
    resume_prompt_link_len: usize = 0,
    resume_prompt_label: [128]u8 = std.mem.zeroes([128]u8), // cleaned title for the banner
    resume_prompt_label_len: usize = 0,
    resume_prompt_pct: u8 = 0, // saved progress (0–100)
    resume_prompt_pos_secs: f64 = 0, // exact saved position; 0 = percent-only legacy row
    // Last explicit transport preferences. These apply to every new player and
    // survive restart independently of whether session restore is accepted.
    playback_volume: f64 = 100,
    playback_speed: f64 = 1,
    playback_muted: bool = false,
    eq_preset: usize = 0,
    // Video color filters — persisted i32 in mpv's -100..100 range. Replayed at
    // player init (player.zig) so they survive restart / apply to new files;
    // written by the Settings ± buttons and clamped via av_pure.clampVideoFilter.
    /// Picture preset (av_pure.PicturePreset as an int). Default `auto`, which
    /// applies the HDR correction only to material whose transfer function says
    /// it is HDR. Stored as an int so config round-tripping stays trivial.
    picture_preset: usize = 0,
    vf_brightness: i32 = 0,
    vf_contrast: i32 = 0,
    vf_saturation: i32 = 0,
    vf_gamma: i32 = 0,
    // Mutable: the drawer's move-up/move-down reorder swaps entries in place.
    playlist: ?*@import("../player/m3u.zig").M3UPlaylist = null,
    thumb_state: thumbnail.ThumbnailState = thumbnail.ThumbnailState.init(),
    sub_engine: subtitles_mod.SubtitleEngine = subtitles_mod.SubtitleEngine.init(),

    // ── Torrent / Downloads ──
    // Written once by the detached torrent_init() worker after a 5-10s DHT
    // bootstrap, read every frame by the UI + remote threads. Atomic with
    // acquire/release ordering — access via state.torrentSession() /
    // state.setTorrentSession() (never touch the field directly).
    torrent_ses: std.atomic.Value(c.mpv.TorrentSession) = std.atomic.Value(c.mpv.TorrentSession).init(null),
    pending_magnet_tid: i32 = -1,
    pending_magnet_player_idx: usize = 0,
    pending_source_url: [2048]u8 = std.mem.zeroes([2048]u8),
    pending_source_url_len: usize = 0,
    dropped_file_path: [2048]u8 = std.mem.zeroes([2048]u8),
    dropped_file_len: usize = 0,
    dropped_file_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    dropped_file_lock: @import("sync.zig").Mutex = .{},
    // Paths/URLs forwarded by other `opal <file>` launches (remote /api/open,
    // written on an API connection thread). A FIFO, not a single slot: Windows
    // Explorer fires one process per file when several are opened at once, and
    // each second instance POSTs before the UI thread runs its next frame — a
    // single slot would keep only the last file. appFrame drains the whole
    // queue (first plays, the rest are queued) via browser.loadContent — the
    // same route a direct CLI open takes.
    remote_open_queue: [REMOTE_OPEN_QUEUE_CAP]RemoteOpenEntry = std.mem.zeroes([REMOTE_OPEN_QUEUE_CAP]RemoteOpenEntry),
    remote_open_head: usize = 0,
    remote_open_count: usize = 0,
    remote_open_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    remote_open_lock: @import("sync.zig").Mutex = .{},
    pending_has_metadata: bool = false,
    pending_files_selection: [2048]bool = std.mem.zeroes([2048]bool),
    download_rate_limit: i32 = 0,
    // ── HTTP downloader (services/download_engine.zig) ──
    /// Connections per HTTP download (segmented Range requests). Clamped 1..8.
    http_dl_segments: u32 = 4,
    /// Simultaneous HTTP downloads; the rest queue FIFO. Clamped 1..8.
    http_dl_max_concurrent: u32 = 3,
    // ── Torrent transfer policy (services/transfer_policy_pure.zig) ──
    /// Concurrent background torrent downloads; the rest queue. 0 = unlimited.
    torrent_max_active: u32 = 0,
    /// Free space (MiB) to keep on the download volume; below it downloads pause.
    torrent_reserve_mb: u32 = 256,
    /// Stop seeding at this share ratio x100 (150 = 1.5). 0 = off.
    torrent_seed_ratio_x100: u32 = 0,
    /// Stop seeding after this many minutes. 0 = off.
    torrent_seed_minutes: u32 = 0,
    save_path_buf: [256]u8 = std.mem.zeroes([256]u8),
    save_path_len: usize = 0,

    // Stashed right before a TMDB-linked play (movie search or TV episode)
    // kicks off a torrent resolve, so whichever call site next sets a
    // player's current_torrent_id (see search.zig's addMagnetToEngine) can
    // copy it onto that player's loading_* fields for the poster+trivia
    // loading screen. Cleared once consumed so it can't leak onto an
    // unrelated later magnet (e.g. a raw drag-dropped torrent).
    pending_play_title: [128]u8 = std.mem.zeroes([128]u8),
    pending_play_title_len: usize = 0,
    // 256, not 64: this used to hold a bare TMDB path fragment ("/abc.jpg")
    // with the image base hard-coded at the render site, which is why no
    // non-TMDB source could ever show art on the loading screen. It now holds
    // either a fragment or a full URL (a Subsonic/Jellyfin/Plex cover, an
    // anime poster) — see core/loading_pure.posterUrl.
    pending_play_art: [256]u8 = std.mem.zeroes([256]u8),
    pending_play_art_len: usize = 0,
    pending_play_overview: [400]u8 = std.mem.zeroes([400]u8),
    pending_play_overview_len: usize = 0,
    pending_play_is_tv: bool = false,
    /// core/loading_pure.MediaKind as an integer (fixed-size-state convention).
    pending_play_kind: u8 = 0,
    pending_play_year: [8]u8 = std.mem.zeroes([8]u8),
    pending_play_year_len: usize = 0,
    pending_play_rating: f32 = 0,
    /// Free-form third field on the meta line — an artist for music, "S2E4"
    /// for an episode.
    pending_play_extra: [96]u8 = std.mem.zeroes([96]u8),
    pending_play_extra_len: usize = 0,
    /// Stable catalog identity for account history sync. Zero means the play
    /// did not originate from a metadata item with a verified TMDB identity.
    pending_play_tmdb_id: i32 = 0,

    // Directory that holds bundled runtime resources (engines/, scripts/, …).
    // Empty = use the current working directory (dev: launched from project
    // root). Set at startup to the macOS bundle's Resources dir when the app is
    // launched from /Applications (CWD is "/" there, so relative paths fail).
    resource_root: [1024]u8 = std.mem.zeroes([1024]u8),
    resource_root_len: usize = 0,
    ytdl_format_idx: usize = 1,
    youtube_auto_load_more: bool = true,
    sub_lang_buf: [8]u8 = [_]u8{ 'e', 'n', 'g', 0, 0, 0, 0, 0 },
    sub_lang_len: usize = 3,
    /// Babel (services/babel.zig): live-caption source language ("auto" or a
    /// whisper code), "Translate subtitles to" target ("" = off), recaps.
    babel_caption_lang: [8]u8 = [_]u8{ 'a', 'u', 't', 'o', 0, 0, 0, 0 },
    babel_caption_lang_len: usize = 4,
    babel_translate_lang: [8]u8 = std.mem.zeroes([8]u8),
    babel_translate_lang_len: usize = 0,
    babel_recap_enabled: bool = true,
    babel_recap_tts: bool = false,
    /// Last explicit subtitle visibility choice; reapplied to new media.
    subtitles_enabled: bool = true,
    /// Last explicitly selected embedded audio language. Track IDs are local to
    /// each file, so remembering the language is the portable cross-file form.
    audio_lang_buf: [16]u8 = std.mem.zeroes([16]u8),
    audio_lang_len: usize = 0,
    /// Last output device and aspect choice, replayed before each media load.
    audio_device_buf: [256]u8 = std.mem.zeroes([256]u8),
    audio_device_len: usize = 0,
    video_aspect_buf: [16]u8 = [_]u8{ '-', '1', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    video_aspect_len: usize = 2,

    // ── Search & Download History ──
    search_history_buf: [MAX_SEARCH_HISTORY][MAX_QUERY_LEN]u8 = std.mem.zeroes([MAX_SEARCH_HISTORY][MAX_QUERY_LEN]u8),
    search_history_len: [MAX_SEARCH_HISTORY]usize = std.mem.zeroes([MAX_SEARCH_HISTORY]usize),
    search_history_count: usize = 0,
    dl_history_names: [MAX_DL_HISTORY][MAX_DL_NAME_LEN]u8 = std.mem.zeroes([MAX_DL_HISTORY][MAX_DL_NAME_LEN]u8),
    dl_history_name_lens: [MAX_DL_HISTORY]usize = std.mem.zeroes([MAX_DL_HISTORY]usize),
    dl_history_links: [MAX_DL_HISTORY][MAX_DL_LINK_LEN]u8 = std.mem.zeroes([MAX_DL_HISTORY][MAX_DL_LINK_LEN]u8),
    dl_history_link_lens: [MAX_DL_HISTORY]usize = std.mem.zeroes([MAX_DL_HISTORY]usize),
    dl_history_count: usize = 0,

    // ── TMDB ──
    tmdb: struct {
        view: TmdbView = .Trending,
        category: TmdbCategory = .trending,
        media_filter: TmdbMediaFilter = .all,
        time_window: TmdbTimeWindow = .week,
        // Index into tmdb_pure.GENRES (0 = All genres → category endpoints;
        // otherwise browse goes through /discover with with_genres).
        genre_idx: usize = 0,
        // Discover sort (genre mode only): tag for tmdb_pure.discoverSortParam
        // — 0=popularity, 1=rating, 2=newest.
        discover_sort: u8 = 0,
        last_fetch_s: i64 = 0, // SWR cache timestamp (Trending view)
        page: u32 = 1,
        total_pages: u32 = 1,
        // `results` is UI-THREAD-OWNED: only the UI thread mutates it (the
        // frame-start apply in tmdb_api.applyPendingResults + shutdown deinit).
        // Fetch workers stage into `pending_results` under `results_mutex`;
        // the worker used to clear/append `results` directly, which raced the
        // render loop iterating it → renderCatalogRail out-of-bounds panic
        // (crash reports 2026-07-03). Non-UI READERS (remote HTTP thread,
        // ai_intent worker) must hold `results_mutex` too — the apply mutates
        // under that same lock.
        results: std.ArrayListUnmanaged(TmdbItem) = .empty,
        pending_results: std.ArrayListUnmanaged(TmdbItem) = .empty,
        pending_append: bool = false,
        pending_total_pages: u32 = 1,
        pending_ready: bool = false,
        results_mutex: @import("sync.zig").Mutex = .{},
        favorites: std.ArrayListUnmanaged(TmdbItem) = .empty,
        watchlist: std.ArrayListUnmanaged(TmdbItem) = .empty,
        watching: std.ArrayListUnmanaged(TmdbItem) = .empty,
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        // Atomic: written by detached fetch workers, read by UI/remote/ai threads
        // (matches yt.is_loading / jellyfin loaders). A plain bool here is a data race.
        is_loading: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        thread: ?std.Thread = null,
        api_key: [256]u8 = std.mem.zeroes([256]u8),
        api_key_len: usize = 0,
        // True when api_key holds the build-time embedded default rather than a
        // user-supplied key. Kept out of the saved config (so key rotation
        // reaches everyone) and out of the "already onboarded" heuristic.
        api_key_is_default: bool = false,
        loaded_once: bool = false,
        // Gallery target width in layout units; users can adjust with +/−.
        card_w: f32 = 180,

        // ── TV seasons/episodes detail (Netflix-style drill-down) ──
        // Opened by clicking a media_type=="tv" card. seasons from /tv/{id};
        // episodes from /tv/{id}/season/{n}; episode → resolver play; watched
        // flags persisted via db tv_watched.
        tv_detail_open: bool = false,
        tv_id: i32 = 0,
        tv_imdb_id: [16]u8 = std.mem.zeroes([16]u8),
        tv_imdb_id_len: usize = 0,
        tv_name: [128]u8 = std.mem.zeroes([128]u8),
        tv_name_len: usize = 0,
        tv_poster_path: [256]u8 = std.mem.zeroes([256]u8),
        tv_poster_path_len: usize = 0,
        tv_seasons: []TvSeason = &.{},
        tv_season_count: usize = 0,
        tv_sel_season: usize = 0, // index into tv_seasons
        tv_seasons_loading: bool = false,
        tv_seasons_failed: bool = false,
        tv_seasons_refresh_pending: bool = false,
        tv_season_retry_count: u8 = 0,
        tv_season_retry_at_ms: i64 = 0,
        tv_episodes: []TvEpisode = &.{},
        tv_episode_count: usize = 0,
        tv_episodes_loading: bool = false,
        tv_episodes_failed: bool = false,
        tv_episode_retry_count: u8 = 0,
        tv_episode_retry_at_ms: i64 = 0,
        // episode N of the selected season → tv_episode_watched[N-1].
        tv_episode_watched: []bool = &.{},
    } = .{},

    // ── OpenSubtitles ──
    opensub_api_key: [128]u8 = std.mem.zeroes([128]u8),
    opensub_api_key_len: usize = 0,

    // ── OMDb (omdbapi.com) ratings enrichment ──
    // Free key (omdbapi.com, 1k/day) for real IMDb / RT / Metacritic scores.
    // May be user-supplied or the build-time embedded default; empty → the OMDb
    // worker is fully inert (no fetch). User keys persist like tmdb/opensub keys;
    // the embedded default does not (see config.zig / omdb_api_key_is_default).
    omdb_api_key: [128]u8 = std.mem.zeroes([128]u8),
    omdb_api_key_len: usize = 0,
    // True when omdb_api_key holds the build-time embedded default (mirrors
    // tmdb.api_key_is_default): kept out of the saved config.
    omdb_api_key_is_default: bool = false,

    // ── Subdl (api.subdl.com) subtitle provider ──
    // User-supplied FREE per-user key (subdl.com → panel → API). Empty → the
    // Subdl provider is fully inert (no fetch). Persisted like the other keys;
    // see config.zig. Downloads arrive as ZIP archives (extracted in-process).
    subdl_api_key: [128]u8 = std.mem.zeroes([128]u8),
    subdl_api_key_len: usize = 0,
    // ── TheTVDB v4 (anime / obscure-show fallback) ──
    // User-supplied key only; nothing is shipped. Empty -> services/tvdb.zig is
    // fully inert. Persisted as a secret like the other keys (config.zig);
    // never logged.
    tvdb_api_key: [128]u8 = std.mem.zeroes([128]u8),
    tvdb_api_key_len: usize = 0,
    // Auto-download subtitles when a video starts and none are present
    // (embedded or sidecar). Needs opensub_api_key; no-ops silently without it.
    auto_download_subs: bool = true,
    auto_check_updates: bool = true,
    /// Wanted list: queue each tracked show's newest aired episode automatically.
    wanted_follow_tv: bool = false,
    /// Scheduled agent tasks run only while this is on (they spend the user's agent credit).
    agent_tasks_enabled: bool = false,
    /// Agents may read the page the user shared from their browser (and play its
    /// detected streams) only while this is on. Off by default. Only the UI flips
    /// it: no HTTP route and no tool reaches this field.
    browser_share_agents: bool = false,
    /// Agents may see the titles and hosts of the user's open tabs (reported by a
    /// paired browser that the user also allowed to) only while this is on. Off by
    /// default; only the UI flips it.
    browser_share_tabs: bool = false,
    /// The background operator (jobs handed to a coding agent behind the scenes) runs only while on.
    operator_enabled: bool = false,
    /// Spend ceiling per UTC day for operator jobs, in cents.
    operator_daily_cents: u32 = 100,
    /// Ask Opal: assistant-style omnibox inputs go to the user's coding agent (headless,
    /// Opal's tools under a restricted policy) instead of the local model. Only the UI
    /// flips it: no HTTP route and no tool reaches this field.
    ask_enabled: bool = false,
    /// Ask Opal answers with the small fast model (Claude Haiku) instead of Sonnet.
    ask_fast: bool = false,
    /// "Use my watch history for picks": lets the operator send the titles of recent
    /// watched items, favourites and tracked shows (never file paths) to the agent
    /// to build the Home "Picked for you" rail. Off by default and flipped only by the
    /// UI: no route and no tool reaches this field.
    operator_picks_enabled: bool = false,
    sub_search_buf: [256]u8 = std.mem.zeroes([256]u8),

    // ── MPV Scripts ──
    scripts_scanned: bool = false,
    script_names: [32][128]u8 = std.mem.zeroes([32][128]u8),
    script_name_lens: [32]usize = std.mem.zeroes([32]usize),
    script_paths: [32][512]u8 = std.mem.zeroes([32][512]u8),
    script_path_lens: [32]usize = std.mem.zeroes([32]usize),
    script_enabled: [32]bool = @as([32]bool, @splat(true)),
    script_count: usize = 0,

    // ── YouTube ──
    yt: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        results: std.ArrayListUnmanaged(YtItem) = .empty,
        is_loading: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        loaded_once: bool = false,
        last_fetch_s: i64 = 0, // SWR cache timestamp
    } = .{},
    sponsorblock_enabled: bool = true,
    // ── Anime-Skip (crowdsourced anime intro/recap/credits timestamps) ──
    // Master + per-type toggles. Credits/preview default OFF: users often
    // want to see the ED/next-episode preview. Segments themselves live in
    // services/anime_skip.zig (module-level, mutex-guarded).
    anime_skip_enabled: bool = true,
    anime_skip_intro: bool = true,
    anime_skip_recap: bool = true,
    anime_skip_credits: bool = false,
    anime_skip_preview: bool = false,
    // "Skip intros & credits" for ANY media (skip_policy_pure.Mode: 0 Off,
    // 1 Show button, 2 Auto-skip). Sources: Anime-Skip API > chapter titles >
    // local audio fingerprints (services/skip_segments.zig). When the config
    // has no `skip_mode` yet it is derived from anime_skip_enabled.
    skip_mode: u8 = 2,
    skip_mode_loaded: bool = false,
    deband_enabled: bool = true,
    video_scaler: u8 = 0, // 0=ewa_lanczossharp, 1=bilinear, 2=spline36
    // Web Remote JSON API (:41595). OFF by default — nothing should listen on
    // app start unless the user opted in (Settings › Scripts › Web Remote
    // Control). Persisted, so an explicit enable sticks across launches. The
    // OpalMenubar helper and web/ UI need this on to reach the app.
    web_remote_enabled: bool = false,
    party_host_ip_buf: [46]u8 = std.mem.zeroes([46]u8),

    // Custom (client-side) window title bar. On Windows the OS-native title bar
    // is replaced by an in-app one (see ui/titlebar.zig): the window goes
    // borderless and Opal draws its own bar + min/max/close. Default on for
    // Windows; persisted so it can be toggled off (Settings › General) to fall
    // back to native decorations. Ignored on macOS/Linux.
    custom_titlebar: bool = true,

    // ── Comics ──
    comic: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        url_buf: [512]u8 = std.mem.zeroes([512]u8),
        url_len: usize = 0,
        is_loading: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        // Deferred comic-load request from the remote API thread. loadComic()
        // frees page textures via dvui (UI-thread-only), so the remote thread sets
        // this and the UI thread drains it at frame top (cf. pending_remove_player_idx).
        pending_load_url: [512]u8 = std.mem.zeroes([512]u8),
        pending_load_len: usize = 0,
        pending_load: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        // Same deferral as pending_load, for the remote /api/comics/close route:
        // closeComic frees dvui textures, so only the UI thread may run it.
        pending_close: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        thread: ?std.Thread = null,
        page_urls: [128][512]u8 = std.mem.zeroes([128][512]u8),
        page_url_lens: [128]usize = std.mem.zeroes([128]usize),
        page_count: usize = 0,
        page_pixels: [128]?[]u8 = @as([128]?[]u8, @splat(null)),
        page_widths: [128]u32 = std.mem.zeroes([128]u32),
        page_heights: [128]u32 = std.mem.zeroes([128]u32),
        page_textures: [128]?dvui.Texture = @as([128]?dvui.Texture, @splat(null)),
        title: [256]u8 = std.mem.zeroes([256]u8),
        title_len: usize = 0,
        next_url: [512]u8 = std.mem.zeroes([512]u8),
        next_url_len: usize = 0,
        prev_url: [512]u8 = std.mem.zeroes([512]u8),
        prev_url_len: usize = 0,
        // Referer header a content-plugin's resolve response supplied for page
        // image fetches (some manga CDNs 403 without it). Empty → the fetch
        // worker derives the referer from each image URL's own origin. Replaced
        // a hardcoded coffeemanga.io referer that broke every other source.
        referer: [512]u8 = std.mem.zeroes([512]u8),
        referer_len: usize = 0,
        // Per-session HTTP header the page-download worker adds to every page
        // fetch, as a full "Name: value" line (e.g. "Authorization: Basic …").
        // Set when the reader is driven by an authenticated source (OPDS-PSE
        // page streaming from Komga/Kavita); CLEARED by loadComic() so a
        // subsequent scraper/MangaDex comic never sends stale credentials.
        auth_header: [512]u8 = std.mem.zeroes([512]u8),
        auth_header_len: usize = 0,
        // Reading mode (scroll / single page / two-page spread), page direction
        // and zoom. Ordering + stepping + sizing live in services/reader_pure.zig.
        view_mode: reader_pure.Mode = .scroll,
        rtl: bool = false,
        zoom: f32 = 1.0,
        current_page: usize = 0,
        dl_progress: std.atomic.Value(usize) = std.atomic.Value(usize).init(0), // images downloaded (atomic: written by ≤8 concurrent workers)
        // ── Download cancellation (UAF guard) ──
        // loadComic/closeComic bump `dl_gen` to invalidate in-flight page
        // download workers spawned for a PREVIOUS comic; `dl_in_flight` counts
        // active download writers so freeComicPages can wait for them to drain
        // before freeing page_pixels. See services/comics.zig.
        dl_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        dl_in_flight: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        // ── Comic Narration (OCR + TTS) ──
        ocr_texts: [128][4096]u8 = std.mem.zeroes([128][4096]u8),
        ocr_lens: [128]usize = std.mem.zeroes([128]usize),
        ocr_done: [128]bool = @as([128]bool, @splat(false)),
        narrating: bool = false,
        narrate_page: usize = 0,
        show_ocr_overlay: bool = false, // show OCR text overlay on current page
        scroll_to_page: bool = false, // signal render to scroll to comic_current_page
        ocr_thread: ?std.Thread = null,
        narrate_thread: ?std.Thread = null,

        // ── Reading resume (last-read page, persisted) ──
        // Page index the reader should jump to once pages finish staging. Set by
        // loadComic/loadPseBook from the persisted `comic_resume` row (and hence
        // by openDeepLink, which goes through loadComic); consumed exactly once
        // by comics.applyPendingResume on the UI thread. 0 = nothing to restore.
        pending_resume_page: usize = 0,
    } = .{},

    // ── Anime ──
    anime: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        // Atomic like the tmdb/yt/jf loaders: read by the UI + remote API threads,
        // written by detached fetch workers. A plain bool here is a data race.
        is_loading: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        last_fetch_s: i64 = 0, // SWR cache timestamp (trending)
        thread: ?std.Thread = null,
        results: [100]AnimeResult = std.mem.zeroes([100]AnimeResult),
        result_count: usize = 0,
        selected_idx: ?usize = null,
        episodes: [512]u8 = std.mem.zeroes([512]u8),
        episodes_len: usize = 0,
        episode_list: [MAX_ANIME_EPISODES][8]u8 = std.mem.zeroes([MAX_ANIME_EPISODES][8]u8),
        episode_list_lens: [MAX_ANIME_EPISODES]usize = std.mem.zeroes([MAX_ANIME_EPISODES]usize),
        episode_titles: [MAX_ANIME_EPISODES][80]u8 = std.mem.zeroes([MAX_ANIME_EPISODES][80]u8),
        episode_title_lens: [MAX_ANIME_EPISODES]usize = std.mem.zeroes([MAX_ANIME_EPISODES]usize),
        episode_aired: [MAX_ANIME_EPISODES][12]u8 = std.mem.zeroes([MAX_ANIME_EPISODES][12]u8),
        episode_aired_lens: [MAX_ANIME_EPISODES]usize = std.mem.zeroes([MAX_ANIME_EPISODES]usize),
        episode_scores: [MAX_ANIME_EPISODES]f32 = std.mem.zeroes([MAX_ANIME_EPISODES]f32),
        episode_filler: [MAX_ANIME_EPISODES]bool = std.mem.zeroes([MAX_ANIME_EPISODES]bool),
        episode_count: usize = 0,
        episodes_loading: std.atomic.Value(bool) = .init(false),
        stream_loading: std.atomic.Value(bool) = .init(false),

        // ── Netflix/Apple-TV+ browse: modes, seasons, calendar, tracking ──
        // The card grid (results[]) is reused by every grid mode; each mode just
        // fetches differently. See services/anime.zig.
        mode: AnimeMode = .trending,
        season_sel: AnimeSeasonSel = .now, // Seasonal mode selector
        season_year: u16 = 2026, // year for winter/spring/summer/fall
        cal_day: u8 = 0, // Calendar mode: 0=all, 1=Mon … 7=Sun
        // Per-result broadcast string ("Mondays at 01:00 (JST)") for Calendar.
        broadcast: [100][40]u8 = std.mem.zeroes([100][40]u8),
        broadcast_lens: [100]usize = std.mem.zeroes([100]usize),
        // Detail view: "Seasons & Related" rail (Jikan relations).
        relations: [16]AnimeRelation = std.mem.zeroes([16]AnimeRelation),
        relation_count: usize = 0,
        relations_loading: bool = false,
        // Tracking: per-episode watched flags for the selected anime (loaded
        // from db when episodes load); episode N → episode_watched[N-1].
        episode_watched: [MAX_ANIME_EPISODES]bool = std.mem.zeroes([MAX_ANIME_EPISODES]bool),
        // Continue-Watching rail (My List mode), loaded from db.
        continue_items: [12]ContinueItem = std.mem.zeroes([12]ContinueItem),
        continue_count: usize = 0,
        continue_loaded: bool = false,

        // ── Airing schedule ("Airing this week") — a VIEW inside the Anime tab,
        // NOT a browse mode/DrawerTab. Toggled by the toolbar; populated off-
        // thread from AniList's Page.airingSchedules by services/anime_schedule.zig
        // (published under its parse_mutex). See anime_schedule_pure.zig.
        sched_view: bool = false, // false = browse grid, true = airing schedule
        sched_loading: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        sched_loaded: bool = false,
        sched: [60]anime_schedule_pure.Slot = std.mem.zeroes([60]anime_schedule_pure.Slot),
        sched_count: usize = 0,
        // Window start + local tz offset the render needs for day-bucketing and
        // HH:MM formatting (both computed by the fetch worker).
        sched_window_start: i64 = 0,
        sched_tz_offset_s: i64 = 0,
    } = .{},

    // ── Live-action Asian drama (TMDB discover/search catalog) ──
    // Structural sibling of `anime`: grid → detail → play (via universal
    // resolver). Parsing/classification lives in services/drama_pure.zig; the
    // fetch worker publishes here under drama.zig's parse_mutex. See drama.zig.
    drama: struct {
        // Atomic like the anime/tmdb loaders (UI + remote threads read; a
        // detached worker writes). A plain bool would be a data race.
        is_loading: std.atomic.Value(bool) = .init(false),
        stream_loading: std.atomic.Value(bool) = .init(false),
        // Sized for infinite scroll: TMDB discover returns 20/page, so 300 holds
        // ~15 pages. Fixed array (not an ArrayList) → append never reallocates,
        // so lazy-poster pointers into results[] stay valid (CLAUDE.md).
        results: [300]DramaResult = std.mem.zeroes([300]DramaResult),
        result_count: usize = 0,
        selected_idx: ?usize = null,
        last_fetch_s: i64 = 0, // SWR cache timestamp
        loaded_once: bool = false,
    } = .{},

    // ── Podcasts (iTunes Search API → RSS episodes → audio via mpv) ──
    // Structural sibling of `anime`: search → show → episode list → play. All
    // parsing lives in services/podcasts_pure.zig; fetch workers publish here
    // under podcasts.zig's parse_mutex. See services/podcasts.zig.
    podcasts: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        // Atomic like the anime/jf loaders: read by the UI + remote API threads,
        // written by detached fetch workers. A plain bool here is a data race.
        is_loading: std.atomic.Value(bool) = .init(false),
        episodes_loading: std.atomic.Value(bool) = .init(false),
        fetch_error: bool = false,
        // True while results[] holds the once-per-session popular chart rather
        // than a user search — drives the grid heading only. Plain bool like
        // fetch_error (written by the UI/remote thread that starts the fetch).
        showing_popular: bool = false,
        results: [50]podcasts_pure.Podcast = std.mem.zeroes([50]podcasts_pure.Podcast),
        result_count: usize = 0,
        selected_idx: ?usize = null,
        // Selected show's name, snapshot for the episode-view header (results[]
        // may be reordered by a fresh search while episodes are open).
        selected_name: [160]u8 = std.mem.zeroes([160]u8),
        selected_name_len: usize = 0,
        episodes: [200]podcasts_pure.Episode = std.mem.zeroes([200]podcasts_pure.Episode),
        episode_count: usize = 0,

        // ── Now-playing episode (library_items mirror) ──
        // Snapshot of the episode handed to mpv, so podcasts.tickNowPlaying can
        // keep a proper `podcast` row in the unified read-model instead of the
        // anonymous playback entry mpv would leave behind. Position itself is
        // NOT stored here — watch_history already owns it, keyed by np_url.
        // Written and read on the UI thread only (playEpisode + the frame tick).
        np_url: [podcasts_pure.max_enclosure_url]u8 = @splat(0),
        np_url_len: usize = 0,
        np_title: [200]u8 = std.mem.zeroes([200]u8),
        np_title_len: usize = 0,
        np_show: [160]u8 = std.mem.zeroes([160]u8),
        np_show_len: usize = 0,
        np_art: [300]u8 = std.mem.zeroes([300]u8),
        np_art_len: usize = 0,
        np_active: bool = false,
        np_last_ms: i64 = 0,
    } = .{},

    // ── Internet Radio (RadioBrowser API → audio stream via mpv) ──
    // One level shallower than `podcasts`: search → station list → play. All
    // parsing lives in services/radio_pure.zig; the fetch worker publishes here
    // under radio.zig's parse_mutex. See services/radio.zig.
    radio: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        // Atomic like the podcasts/anime loaders: read by the UI + remote API
        // threads, written by the detached fetch worker. A plain bool is a race.
        is_loading: std.atomic.Value(bool) = .init(false),
        fetch_error: bool = false,
        // True while results[] holds the once-per-session most-voted stations
        // rather than a user search — drives the grid heading only.
        showing_popular: bool = false,
        // Sized for infinite scroll (radio-browser offset paging). Fixed array →
        // append never reallocates, so lazy-logo pointers into results[] hold.
        results: [180]radio_pure.Station = std.mem.zeroes([180]radio_pure.Station),
        result_count: usize = 0,
    } = .{},

    // ── Live TV / IPTV (iptv-org streams.json → HLS/m3u8 stream via mpv) ──
    // The VIDEO twin of `radio`: search → channel list → play. streams.json is a
    // single static array, so the worker parses ALL accepted channels up front
    // into this fixed buffer (capped at 300) and infinite scroll reveals them
    // progressively. Parsing + the NSFW/accept gate live in
    // services/iptv_pure.zig; the fetch worker publishes here under iptv.zig's
    // parse_mutex. Opt-in via the source_config-gated "iptv-org" plugin. See
    // services/iptv.zig.
    iptv: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        // Atomic like the radio/podcasts loaders: read by the UI + remote API
        // threads, written by the detached fetch worker. A plain bool is a race.
        is_loading: std.atomic.Value(bool) = .init(false),
        fetch_error: bool = false,
        // True while results[] holds the full popular directory rather than a
        // user search — drives the grid heading only.
        showing_popular: bool = false,
        // Fixed render window (never reallocated). The full directory lives in
        // the SQLite catalog (services/iptv_catalog.zig); this holds only the
        // paged slice the grid draws — see iptv_pure.RENDER_WINDOW.
        results: [iptv_pure.RENDER_WINDOW]iptv_pure.IptvChannel = std.mem.zeroes([iptv_pure.RENDER_WINDOW]iptv_pure.IptvChannel),
        result_count: usize = 0,
        // Browse filters (Live TV filter bar). Empty category/country = all;
        // filter_quality/sort_mode are QualityFilter/SortMode enum indices. A
        // change re-runs the fetch worker (services/iptv.zig applyFilters).
        filter_category: [32]u8 = std.mem.zeroes([32]u8),
        filter_category_len: usize = 0,
        filter_country: [8]u8 = std.mem.zeroes([8]u8),
        filter_country_len: usize = 0,
        filter_quality: u8 = 0,
        sort_mode: u8 = 0,
        // Quick-filter view: 0 = All (network), 1 = Favorites, 2 = Recent (both
        // loaded from the iptv_channels table — services/iptv_store.zig),
        // 3 = programme Guide (ui/live_tv_guide.zig).
        quick_filter: u8 = 0,
    } = .{},

    // ── Music (Subsonic/OpenSubsonic library → audio stream via mpv) ──
    // Self-hosted music (Navidrome/Airsonic/Funkwhale/Ampache). Search → track
    // list → play. Parsing/auth in services/music_subsonic_pure.zig; the fetch
    // worker publishes here. Opt-in via source_config ("subsonic"/base,user,pass).
    music: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        // 8 = combined public music; 9 = all configured sources.
        // Individual provider IDs remain 0..7.
        source: u8 = 8,
        is_loading: std.atomic.Value(bool) = .init(false),
        fetch_error: bool = false,
        results: [200]music_pure.MusicSong = std.mem.zeroes([200]music_pure.MusicSong),
        result_count: usize = 0,
        // Settings input buffers (Subsonic server URL + credentials). Persisted
        // via source_config on Save; the engine reads source_config, not these.
        cfg_base: [256]u8 = std.mem.zeroes([256]u8),
        cfg_user: [64]u8 = std.mem.zeroes([64]u8),
        cfg_pass: [160]u8 = std.mem.zeroes([160]u8),
        cfg_loaded: bool = false,
    } = .{},

    // Music discovery (ListenBrainz similar-artists + MusicBrainz studio
    // albums). OFF by default: services/music_discovery.zig opens no socket
    // until this flips (Settings › Network) or a `listenbrainz` source plugin
    // is installed. Persisted as config key "music_discovery".
    music_discovery_enabled: bool = false,

    // ── Novels (light-novel / web-novel reader) ──
    // Drill: search → novel → chapter list → paged text reader. Structural
    // sibling of `comic`, but renders TEXT, not page images. Search results and
    // the chapter list live as module statics in services/novels.zig (guarded by
    // its parse_mutex, like comics' sr_* arrays); this struct holds the selected
    // work, the reader's chapter text, and the view-mode machine. All parsing is
    // in services/novels_pure.zig. See services/novels.zig.
    novels: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        // Atomic like the comics/anime loaders: read by the UI + remote threads,
        // written by detached fetch workers. A plain bool here is a data race.
        is_loading: std.atomic.Value(bool) = .init(false), // search
        chapters_loading: std.atomic.Value(bool) = .init(false),
        text_loading: std.atomic.Value(bool) = .init(false),
        fetch_error: bool = false,
        // Selected work (snapshotted from the search grid on open — results[] can
        // be reordered by a fresh search while the chapter list / reader is open).
        work_title: [256]u8 = std.mem.zeroes([256]u8),
        work_title_len: usize = 0,
        // Reader: one chapter's extracted plain text. Capped for framing; the
        // fetch worker sets `text_truncated` when a chapter overran the buffer.
        current_chapter: usize = 0,
        chapter_label: [160]u8 = std.mem.zeroes([160]u8),
        chapter_label_len: usize = 0,
        text_buf: [131072]u8 = undefined, // 128 KiB — guarded by text_len
        text_len: usize = 0,
        text_truncated: bool = false,
        // View machine: which pane the tab shows. `reader` overlays the chapter
        // text; `chapters` the chapter list; `search` the discovery grid.
        view: enum { search, chapters, reader } = .search,
        // Reader typography — comfortable line width + user-adjustable font size.
        font_scale: f32 = 1.0,
    } = .{},

    // ── Visual Novels (VNDB catalog — browse/info surface, SFW-only) ──
    // Structural sibling of `radio`: popular/search grid → detail overlay. VNs
    // are NOT played in-app; this is a catalog like TMDB. All parsing + the SFW
    // filter live in services/vndb_pure.zig; the detached POST worker in
    // services/vndb.zig publishes here under its parse_mutex. is_loading is atomic
    // (UI + remote threads read it, the worker writes). See services/vndb.zig.
    vndb: struct {
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        // Atomic like the radio/podcasts loaders: read by the UI + remote threads,
        // written by the detached fetch worker. A plain bool is a data race.
        is_loading: std.atomic.Value(bool) = .init(false),
        fetch_error: bool = false,
        // True while results[] holds the once-per-session most-voted chart rather
        // than a user search — drives the grid heading only.
        showing_popular: bool = false,
        // Sized for infinite scroll (VNDB /kana/vn `page` field). Fixed array →
        // append never reallocates, so lazy-cover pointers into results[] hold.
        results: [180]@import("../services/vndb_pure.zig").Vn = std.mem.zeroes([180]@import("../services/vndb_pure.zig").Vn),
        result_count: usize = 0,
        // Detail overlay: index into results[] when non-null (else the grid shows).
        selected_idx: ?usize = null,
    } = .{},

    // ── Browser (global singleton — the in-app web browser lives in the
    //     Browse › Web tab now, independent of any MediaPlayer) ──
    browser: struct {
        url_buf: [2048]u8 = std.mem.zeroes([2048]u8),
        url_len: usize = 0,
        is_loading: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        thread: ?std.Thread = null,
        title: [256]u8 = std.mem.zeroes([256]u8),
        title_len: usize = 0,
        content: ?[]u8 = null, // stripped text content
        links: [128]BrowserLink = std.mem.zeroes([128]BrowserLink),
        link_count: usize = 0,
        history: [32][2048]u8 = std.mem.zeroes([32][2048]u8),
        history_lens: [32]usize = std.mem.zeroes([32]usize),
        history_count: usize = 0,
        history_pos: usize = 0,
    } = .{},

    // ── Language Learning ──
    lang_learn_enabled: bool = false,
    tts_voice_buf: [16]u8 = initVoiceBuf(),
    tts_voice_len: usize = 4,
    tts_speed: f32 = 1.0,
    tts_server_ok: bool = false,
    tts_health_check_time: i64 = 0,
    translate_enabled: bool = false,
    translate_lang_buf: [8]u8 = initTranslateLangBuf(),
    translate_lang_len: usize = 2,
    asr_enabled: bool = false,
    // Live-ASR (experimental): transcribe PLAYBACK audio for un-subtitled
    // content. OFF by default — needs an audio loopback device (see live_asr.zig).
    live_asr_enabled: bool = false,
    asr_text_buf: [1024]u8 = std.mem.zeroes([1024]u8),
    asr_text_len: usize = 0,
    asr_busy: bool = false,
    asr_last_pos: f64 = -1.0,
    dubbing_enabled: bool = false,
    dub_busy: bool = false,

    // ── Jellyfin ──
    jf: struct {
        server_url: [256]u8 = std.mem.zeroes([256]u8),
        server_url_len: usize = 0,
        token: [256]u8 = std.mem.zeroes([256]u8),
        token_len: usize = 0,
        user_id: [64]u8 = std.mem.zeroes([64]u8),
        user_id_len: usize = 0,
        connected: bool = false,
        is_loading: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        view: JfView = .Libraries,
        // Sized for infinite scroll (Jellyfin StartIndex+Limit paging). Fixed
        // array → append never reallocates, so poster pointers into items[] hold.
        items: [320]JfItem = std.mem.zeroes([320]JfItem),
        item_count: usize = 0,
        libraries: [16]JfLibrary = std.mem.zeroes([16]JfLibrary),
        library_count: usize = 0,
        search_buf: [256]u8 = std.mem.zeroes([256]u8),
        parent_id: [64]u8 = std.mem.zeroes([64]u8),
        parent_id_len: usize = 0,
        parent_name: [128]u8 = std.mem.zeroes([128]u8),
        parent_name_len: usize = 0,
        login_user_buf: [128]u8 = std.mem.zeroes([128]u8),
        login_pass_buf: [128]u8 = std.mem.zeroes([128]u8),
        login_error: [128]u8 = std.mem.zeroes([128]u8),
        login_error_len: usize = 0,
        resume_items: [16]JfItem = std.mem.zeroes([16]JfItem),
        resume_count: usize = 0,
        resume_loaded: std.atomic.Value(bool) = .init(false),
        nav_stack: [8]JfNavEntry = std.mem.zeroes([8]JfNavEntry),
        nav_depth: usize = 0,
    } = .{},

    // ── Device sync (library_items over /api/library/sync, ROADMAP 6.3) ──
    // UI-thread owned. Up to MAX_PEERS paired devices, each with its own
    // URL/token text-entry buffers, cursors (bound to the address they were
    // earned against), learned device id and status line. The worker in
    // services/library_sync.zig publishes results that its UI-thread tick()
    // folds in here.
    lsync: struct {
        peers: [lsync_pure.MAX_PEERS]lsync_pure.Peer = @as([lsync_pure.MAX_PEERS]lsync_pure.Peer, @splat(.{})),
        peer_count: usize = 0,
        auto: bool = false,
    } = .{},

    // ── Audiobookshelf (self-hosted audiobooks/podcasts) ──
    // Audio-first sibling of the jf client above. Parsing lives in
    // services/audiobookshelf_pure.zig; detached workers in audiobookshelf.zig
    // publish here under the module mutex. is_loading is atomic (UI + remote
    // threads read it, workers write). See services/audiobookshelf.zig.
    abs: struct {
        server_url: [256]u8 = std.mem.zeroes([256]u8),
        server_url_len: usize = 0,
        token: [256]u8 = std.mem.zeroes([256]u8),
        token_len: usize = 0,
        connected: bool = false,
        is_loading: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        view: AbsView = .Libraries,
        libraries: [16]audiobookshelf_pure.Library = std.mem.zeroes([16]audiobookshelf_pure.Library),
        library_count: usize = 0,
        // Sized for infinite scroll (Audiobookshelf page/limit paging). Fixed
        // array → append never reallocates, so cover pointers into books[] hold.
        books: [320]audiobookshelf_pure.Book = std.mem.zeroes([320]audiobookshelf_pure.Book),
        book_count: usize = 0,
        // Selected library's id (fetch worker input) + name (Books-view header).
        selected_lib_id: [64]u8 = std.mem.zeroes([64]u8),
        selected_lib_id_len: usize = 0,
        selected_lib_name: [96]u8 = std.mem.zeroes([96]u8),
        selected_lib_name_len: usize = 0,
        // Transient login form fields (never persisted; token is what we save).
        login_user_buf: [128]u8 = std.mem.zeroes([128]u8),
        login_pass_buf: [128]u8 = std.mem.zeroes([128]u8),
        login_error: [128]u8 = std.mem.zeroes([128]u8),
        login_error_len: usize = 0,
    } = .{},
    dub_last_hash: u64 = 0,

    // ── OPDS reading server (Komga / Kavita / Calibre-Web / LANraragi) ──
    // One OPDS 1.2 (Atom/XML) client covers every self-hosted comic/manga/ebook
    // server. server_url is the catalog root URL; HTTP Basic auth (user/pass) is
    // sent on every request (OPDS has no token exchange). Feed parsing lives in
    // services/opds_pure.zig; the fetch worker publishes here under opds.zig's
    // parse_mutex. Structural sibling of `jf`: connect → browse feed → drill into
    // subsections → open acquisition. See services/opds.zig.
    opds: struct {
        // Catalog root URL + Basic-auth credentials. The text-entry buffers are
        // edited in place by the login/settings form (like jf.server_url).
        server_url: [256]u8 = std.mem.zeroes([256]u8),
        server_url_len: usize = 0,
        user_buf: [128]u8 = std.mem.zeroes([128]u8),
        pass_buf: [128]u8 = std.mem.zeroes([128]u8),
        connected: bool = false,
        // Atomic like the jf/podcasts loaders: written by the detached fetch
        // worker, read by the UI + remote threads. A plain bool is a data race.
        is_loading: std.atomic.Value(bool) = .init(false),
        fetch_error: bool = false,
        error_msg: [160]u8 = std.mem.zeroes([160]u8),
        error_msg_len: usize = 0,
        // Current feed: title heading + parsed entries.
        feed_title: [160]u8 = std.mem.zeroes([160]u8),
        feed_title_len: usize = 0,
        // Sized for infinite scroll (OPDS rel="next" feed paging). Fixed array →
        // append never reallocates, so any entry pointers stay valid.
        entries: [300]opds_pure.OpdsEntry = std.mem.zeroes([300]opds_pure.OpdsEntry),
        entry_count: usize = 0,
        // The URL of the feed currently shown (base for relative hrefs).
        current_url: [512]u8 = std.mem.zeroes([512]u8),
        current_url_len: usize = 0,
        // Feed-URL navigation stack (drill into subsections, back out).
        nav_urls: [8][512]u8 = std.mem.zeroes([8][512]u8),
        nav_url_lens: [8]usize = std.mem.zeroes([8]usize),
        nav_titles: [8][160]u8 = std.mem.zeroes([8][160]u8),
        nav_title_lens: [8]usize = std.mem.zeroes([8]usize),
        nav_depth: usize = 0,
        // Deferred feed-open request from a non-UI thread (remote API): the URL
        // to fetch; the worker reads it. thread handle for detach.
        thread: ?std.Thread = null,
    } = .{},
};

/// The single global application state instance.
pub var app: AppState = .{};

/// Atomic accessors for the torrent session pointer (see AppState.torrent_ses).
/// The detached init worker publishes the session with setTorrentSession();
/// every reader (UI + remote threads) loads it with torrentSession().
pub fn torrentSession() c.mpv.TorrentSession {
    return app.torrent_ses.load(.acquire);
}
pub fn setTorrentSession(s: c.mpv.TorrentSession) void {
    app.torrent_ses.store(s, .release);
}

/// Storage changes apply only to new torrents; existing transfers keep their backend.
pub fn applyTorrentStorageIfReady() void {
    c.mpv.torrent_set_memory_storage(torrentSession(), if (app.torrent_memory_only) 1 else 0, app.torrent_memory_limit_mib);
}

/// Re-apply the persisted download rate limit to the torrent session, once the
/// session exists. The session (torrent_init worker) and the config (config load
/// worker) come up on independent threads, so this is called idempotently from
/// both edges — whichever finishes last actually applies the cap. A fresh
/// torrent_init() session defaults to unlimited, so without this the saved limit
/// stayed inactive until the user re-touched the control.
///
/// 0 is applied too, not skipped. It used to return early, which was harmless at
/// startup (a new session is already unlimited) but wrong for the /api/settings
/// path: choosing "unlimited" there left the previous cap in force, so the limit
/// could be raised and lowered but never removed. The wrapper maps <= 0 to -1 =
/// no limit, same as the desktop pickers passing 0 directly.
pub fn applyDownloadLimitIfReady() void {
    const lim = @import("../player/av_pure.zig").sanitizeDownloadLimit(app.download_rate_limit);
    const ses = torrentSession();
    if (ses == null) return;
    c.mpv.torrent_set_download_limit(ses, lim);
}

/// Push `proxy_url` into the torrent session. Same both-edges idempotence as
/// applyDownloadLimitIfReady: the session and the config load on independent
/// threads, so whichever lands last is the one that applies.
///
/// Called on config load and whenever the setting changes. An empty or
/// unparseable value CLEARS the proxy rather than leaving a stale one behind —
/// a user who blanks the field expects direct connections, not the previous
/// proxy still quietly in place.
pub fn applyTorrentProxyIfReady() void {
    const ses = torrentSession();
    if (ses == null) return;
    const raw = app.proxy_url[0..@min(app.proxy_url_len, app.proxy_url.len)];
    const pure = @import("../services/proxy_url_pure.zig");
    var host_buf: [128:0]u8 = undefined;
    var user_buf: [64:0]u8 = undefined;
    var pass_buf: [64:0]u8 = undefined;
    if (pure.parse(raw)) |px| {
        if (px.host.len >= host_buf.len or px.user.len >= user_buf.len or px.pass.len >= pass_buf.len) {
            @import("logs.zig").pushLog("error", "torrent", "Proxy URL too long — ignored", true);
            return;
        }
        @memcpy(host_buf[0..px.host.len], px.host);
        host_buf[px.host.len] = 0;
        @memcpy(user_buf[0..px.user.len], px.user);
        user_buf[px.user.len] = 0;
        @memcpy(pass_buf[0..px.pass.len], px.pass);
        pass_buf[px.pass.len] = 0;
        var scheme_buf: [8:0]u8 = undefined;
        const st = px.scheme.text();
        @memcpy(scheme_buf[0..st.len], st);
        scheme_buf[st.len] = 0;
        c.mpv.torrent_set_proxy(ses, &scheme_buf, &host_buf, @intCast(px.port), &user_buf, &pass_buf);
        var msg: [160]u8 = undefined;
        const line = std.fmt.bufPrint(&msg, "Torrent traffic routed via {s}://{s}:{d}", .{ st, px.host, px.port }) catch "Torrent proxy set";
        @import("logs.zig").pushLog("info", "torrent", line, false);
    } else {
        c.mpv.torrent_set_proxy(ses, "", "", 0, "", "");
    }
}

/// Serializes player teardown (UI thread frees players at frame top) against the
/// remote API server thread, which captures a *MediaPlayer and drives mpv on it.
/// Without this the remote thread can dereference a freed player → use-after-free.
/// Both the UI teardown (orderedRemove + deinit) and the remote player-dispatch
/// hold this.
pub var players_mutex: @import("sync.zig").Mutex = .{};

// ══════════════════════════════════════════════════════════
// Utility Functions
// ══════════════════════════════════════════════════════════

/// Copy a user-supplied TMDB token into app state (clears the "embedded
/// default" flag so it persists and counts as onboarding).
pub fn setTmdbKey(token: []const u8) void {
    const len = @min(token.len, app.tmdb.api_key.len);
    @memcpy(app.tmdb.api_key[0..len], token[0..len]);
    app.tmdb.api_key_len = len;
    app.tmdb.api_key_is_default = false;
}

/// Copy a user-supplied OMDb key into app state (clears the default flag).
pub fn setOmdbKey(key: []const u8) void {
    const len = @min(key.len, app.omdb_api_key.len);
    @memcpy(app.omdb_api_key[0..len], key[0..len]);
    app.omdb_api_key_len = len;
    app.omdb_api_key_is_default = false;
}

/// Copy a user-supplied TheTVDB key into app state.
pub fn setTvdbKey(key: []const u8) void {
    const trimmed = std.mem.trim(u8, key, " \t\r\n");
    const len = @min(trimmed.len, app.tvdb_api_key.len);
    @memcpy(app.tvdb_api_key[0..len], trimmed[0..len]);
    @memset(app.tvdb_api_key[len..], 0);
    app.tvdb_api_key_len = len;
}

/// Load the TMDB + OMDb keys at startup. Precedence, highest first:
///   1. environment vars ($OPAL_TMDB_TOKEN / $TMDB_API_TOKEN / legacy; and
///      $OPAL_OMDB_KEY / $OMDB_API_KEY),
///   2. a `.env` file (cwd, then the config dir),
///   3. the keys embedded at build time (build_options) — so a fresh install
///      works with no setup. A later config.load() (a saved Settings key) still
///      overrides everything here.
pub fn loadTmdbTokenFromEnv() void {
    // 1. Process env vars first.
    const tmdb_env = [_][*:0]const u8{ "OPAL_TMDB_TOKEN", "TMDB_API_TOKEN", "ZIGZAG_TMDB_TOKEN" };
    for (tmdb_env) |name| {
        if (if (std.c.getenv(name)) |raw| std.mem.span(raw) else null) |token| {
            if (token.len > 0) {
                setTmdbKey(token);
                break;
            }
        }
    }
    const tvdb_env = [_][*:0]const u8{ "OPAL_TVDB_KEY", "TVDB_API_KEY" };
    for (tvdb_env) |name| {
        if (if (std.c.getenv(name)) |raw| std.mem.span(raw) else null) |key| {
            if (key.len > 0) {
                setTvdbKey(key);
                break;
            }
        }
    }
    const omdb_env = [_][*:0]const u8{ "OPAL_OMDB_KEY", "OMDB_API_KEY" };
    for (omdb_env) |name| {
        if (if (std.c.getenv(name)) |raw| std.mem.span(raw) else null) |key| {
            if (key.len > 0) {
                setOmdbKey(key);
                break;
            }
        }
    }

    // 2. Fall back to .env (only fills keys still unset).
    loadTmdbFromDotEnv();

    // 3. Fall back to the build-time embedded defaults. Marked is_default so
    //    they are neither persisted nor treated as "the user brought a key".
    const build_options = @import("build_options");
    if (app.tmdb.api_key_len == 0 and build_options.tmdb_default_token.len > 0) {
        const len = @min(build_options.tmdb_default_token.len, app.tmdb.api_key.len);
        @memcpy(app.tmdb.api_key[0..len], build_options.tmdb_default_token[0..len]);
        app.tmdb.api_key_len = len;
        app.tmdb.api_key_is_default = true;
    }
    if (app.omdb_api_key_len == 0 and build_options.omdb_default_key.len > 0) {
        const len = @min(build_options.omdb_default_key.len, app.omdb_api_key.len);
        @memcpy(app.omdb_api_key[0..len], build_options.omdb_default_key[0..len]);
        app.omdb_api_key_len = len;
        app.omdb_api_key_is_default = true;
    }
}

fn readFileAll(dir_path: []const u8, name: []const u8, buf: []u8) ?[]const u8 {
    const io = @import("io_global.zig").io();
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return null;
    defer dir.close(io);
    const file = dir.openFile(io, name, .{}) catch return null;
    defer file.close(io);
    const n = file.readPositionalAll(io, buf, 0) catch return null;
    return buf[0..n];
}

fn loadTmdbFromDotEnv() void {
    // Search order: cwd (dev: `zig build run`) → ~/.config/opal (bundle / installed).
    // First hit wins; later locations are fallbacks.
    var buf: [4096]u8 = undefined;
    var cfg_buf: [512]u8 = undefined;
    const cfg_dir = paths.configDir(&cfg_buf);

    const content = blk: {
        // Try cwd first
        if (readFileAll(".", ".env", &buf)) |bytes| break :blk bytes;
        // Then ~/.config/opal/.env
        if (readFileAll(cfg_dir, ".env", &buf)) |bytes| break :blk bytes;
        return;
    };

    const env = @import("env.zig");

    // TMDB — only if not already set from process env
    if (app.tmdb.api_key_len == 0) {
        const keys = [_][]const u8{ "TMDB_API_TOKEN=", "OPAL_TMDB_TOKEN=", "ZIGZAG_TMDB_TOKEN=" };
        for (keys) |key| {
            if (env.findValue(content, key)) |token| {
                setTmdbKey(token);
                break;
            }
        }
    }

    // OMDb key (IMDb / RT / Metacritic ratings) — same pattern
    if (app.omdb_api_key_len == 0) {
        const keys = [_][]const u8{ "OMDB_API_KEY=", "OPAL_OMDB_KEY=" };
        for (keys) |key| {
            if (env.findValue(content, key)) |token| {
                setOmdbKey(token);
                break;
            }
        }
    }

    // OpenSubtitles key — same pattern
    if (app.opensub_api_key_len == 0) {
        if (env.findValue(content, "OPENSUB_API_KEY=")) |token| {
            const len = @min(token.len, app.opensub_api_key.len);
            @memcpy(app.opensub_api_key[0..len], token[0..len]);
            app.opensub_api_key_len = len;
        }
    }
}

/// Initialize download path from $HOME (called at runtime in appInit).
pub fn initPaths() void {
    var tmp: [256]u8 = undefined;
    const default = paths.defaultSavePath(&tmp);
    const len = @min(default.len, app.save_path_buf.len);
    @memcpy(app.save_path_buf[0..len], default[0..len]);
    app.save_path_len = len;
}

/// Get null-terminated save path for C API calls.
pub fn getSavePath() [*c]const u8 {
    // Clamp: if save_path_len == buf.len, writing the NUL at [save_path_len]
    // would be one byte past the end (buffer overflow).
    const i = @min(app.save_path_len, app.save_path_buf.len - 1);
    app.save_path_buf[i] = 0;
    return @ptrCast(&app.save_path_buf);
}

/// Directory holding bundled runtime resources (engines/, scripts/, …), or null
/// to use the current working directory. Set once at startup. Used as the child
/// working directory for `python3 engines/nova2.py` and similar relative spawns
/// so streaming works from a /Applications launch (CWD "/") as well as dev.
pub fn resourceRoot() ?[]const u8 {
    if (app.resource_root_len == 0) return null;
    return app.resource_root[0..app.resource_root_len];
}

/// Stash context for a TMDB-linked play (movie search or TV episode) right
/// before it kicks off a torrent resolve. Consumed by addMagnetToEngine
/// (search.zig) when the resolved torrent actually attaches to a player, so
/// the loading screen can show this title's poster + a trivia blurb instead
/// of a bare hourglass. Overwrites any previous unconsumed stash.
pub fn stashPendingPlay(title: []const u8, art: []const u8, overview: []const u8, is_tv: bool) void {
    stashPendingPlayFull(title, art, overview, if (is_tv) .tv else .movie, "", 0, "");
}

/// Full form: every source that knows more than a title and a poster (a year,
/// a score, an artist, an episode code) can hand it over, and the loading
/// screen shows a meta line instead of a bare title.
pub fn stashPendingPlayFull(
    title: []const u8,
    art: []const u8,
    overview: []const u8,
    kind: @import("loading_pure.zig").MediaKind,
    year: []const u8,
    rating: f32,
    extra: []const u8,
) void {
    pending_play_mutex.lock();
    defer pending_play_mutex.unlock();
    app.pending_play_tmdb_id = 0;
    app.pending_play_title_len = @min(title.len, app.pending_play_title.len);
    @memcpy(app.pending_play_title[0..app.pending_play_title_len], title[0..app.pending_play_title_len]);
    app.pending_play_art_len = @min(art.len, app.pending_play_art.len);
    @memcpy(app.pending_play_art[0..app.pending_play_art_len], art[0..app.pending_play_art_len]);
    app.pending_play_overview_len = @min(overview.len, app.pending_play_overview.len);
    @memcpy(app.pending_play_overview[0..app.pending_play_overview_len], overview[0..app.pending_play_overview_len]);
    app.pending_play_is_tv = (kind == .tv);
    app.pending_play_kind = kind.toInt();
    app.pending_play_year_len = @min(year.len, app.pending_play_year.len);
    @memcpy(app.pending_play_year[0..app.pending_play_year_len], year[0..app.pending_play_year_len]);
    app.pending_play_rating = rating;
    app.pending_play_extra_len = @min(extra.len, app.pending_play_extra.len);
    @memcpy(app.pending_play_extra[0..app.pending_play_extra_len], extra[0..app.pending_play_extra_len]);
}

/// Drop an unconsumed stash. Wrong metadata is worse than none: when the
/// stream we are about to play cannot be confidently tied to the title we
/// stashed for (see resolver_rank.metadataSafeFor), the loading screen must
/// fall back to the bare hourglass rather than wear another show's poster.
pub fn hasPendingPlay() bool {
    pending_play_mutex.lock();
    defer pending_play_mutex.unlock();
    return app.pending_play_title_len > 0 or app.pending_play_art_len > 0;
}
pub fn setPendingPlayCatalogId(id: i32) void {
    pending_play_mutex.lock();
    defer pending_play_mutex.unlock();
    app.pending_play_tmdb_id = id;
}
pub fn clearPendingPlay() void {
    pending_play_mutex.lock();
    defer pending_play_mutex.unlock();
    clearPendingPlayUnlocked();
}
fn clearPendingPlayUnlocked() void {
    app.pending_play_title_len = 0;
    app.pending_play_art_len = 0;
    app.pending_play_overview_len = 0;
    app.pending_play_is_tv = false;
    app.pending_play_kind = 0;
    app.pending_play_year_len = 0;
    app.pending_play_rating = 0;
    app.pending_play_extra_len = 0;
    app.pending_play_tmdb_id = 0;
}

/// Move the pending-play stash onto `p` and clear it, so the loading screen can
/// show art + a meta line + trivia for this play.
///
/// Lives here rather than inline at one call site because there are TWO ways
/// media reaches a player: the torrent path (search.attachTorrentToPlayer) and
/// the direct-URL path (browser.loadContentDirectMeta*, which is how music,
/// Jellyfin and every other stream plays). The copy used to exist only on the
/// torrent path, so a stash made by a direct-play source was never consumed and
/// its art never appeared.
pub const PendingPlay = struct {
    title: [128]u8 = std.mem.zeroes([128]u8),
    title_len: usize = 0,
    // 256, not 64: this used to hold a bare TMDB path fragment ("/abc.jpg")
    // with the image base hard-coded at the render site, which is why no
    // non-TMDB source could ever show art on the loading screen. It now holds
    // either a fragment or a full URL (a Subsonic/Jellyfin/Plex cover, an
    // anime poster) — see core/loading_pure.posterUrl.
    art: [256]u8 = std.mem.zeroes([256]u8),
    art_len: usize = 0,
    overview: [400]u8 = std.mem.zeroes([400]u8),
    overview_len: usize = 0,
    is_tv: bool = false,
    /// core/loading_pure.MediaKind as an integer (fixed-size-state convention).
    kind: u8 = 0,
    year: [8]u8 = std.mem.zeroes([8]u8),
    year_len: usize = 0,
    rating: f32 = 0,
    /// Free-form third field on the meta line — an artist for music, "S2E4"
    /// for an episode.
    extra: [96]u8 = std.mem.zeroes([96]u8),
    extra_len: usize = 0,
    /// Stable catalog identity for account history sync. Zero means the play
    /// did not originate from a metadata item with a verified TMDB identity.
    tmdb_id: i32 = 0,
};
var pending_play_mutex: @import("sync.zig").Mutex = .{};
var play_owner: std.atomic.Value(std.Thread.Id) = .init(0);
const PendingPlayerMetadata = struct { player: *MediaPlayer, serial: u64, lifetime: u64, metadata: PendingPlay };
var pending_metadata: [32]PendingPlayerMetadata = undefined;
var pending_metadata_count: usize = 0;
pub fn onPlayOwnerThread() bool {
    return play_owner.load(.acquire) == std.Thread.getCurrentId();
}
pub fn takePendingPlay() PendingPlay {
    pending_play_mutex.lock();
    defer pending_play_mutex.unlock();
    var snapshot: PendingPlay = .{};
    snapshot.title = app.pending_play_title;
    snapshot.title_len = app.pending_play_title_len;
    snapshot.art = app.pending_play_art;
    snapshot.art_len = app.pending_play_art_len;
    snapshot.overview = app.pending_play_overview;
    snapshot.overview_len = app.pending_play_overview_len;
    snapshot.is_tv = app.pending_play_is_tv;
    snapshot.kind = app.pending_play_kind;
    snapshot.year = app.pending_play_year;
    snapshot.year_len = app.pending_play_year_len;
    snapshot.rating = app.pending_play_rating;
    snapshot.extra = app.pending_play_extra;
    snapshot.extra_len = app.pending_play_extra_len;
    snapshot.tmdb_id = app.pending_play_tmdb_id;
    clearPendingPlayUnlocked();
    return snapshot;
}
pub fn consumePendingPlay(p: *MediaPlayer) void {
    const metadata = takePendingPlay();
    if (onPlayOwnerThread()) {
        applyPendingPlay(p, metadata);
        return;
    }
    pending_play_mutex.lock();
    defer pending_play_mutex.unlock();
    if (@import("workers.zig").isQuitting()) return;
    // Coalesce replacement metadata for the same live player.
    for (pending_metadata[0..pending_metadata_count]) |*entry| {
        if (entry.player == p and entry.lifetime == p.lifetime_id) {
            entry.* = .{ .player = p, .serial = p.load_serial, .lifetime = p.lifetime_id, .metadata = metadata };
            wakeUi();
            return;
        }
    }
    if (pending_metadata_count < pending_metadata.len) {
        pending_metadata[pending_metadata_count] = .{ .player = p, .serial = p.load_serial, .lifetime = p.lifetime_id, .metadata = metadata };
        pending_metadata_count += 1;
    }
    wakeUi();
}
pub fn clearDeferredPlayMetadata() void {
    pending_play_mutex.lock();
    defer pending_play_mutex.unlock();
    pending_metadata_count = 0;
    clearPendingPlayUnlocked();
}
/// Owner loop only; native callers must be inside Window.begin/end.
pub fn drainPendingPlay() void {
    play_owner.store(std.Thread.getCurrentId(), .release);
    var entries: [32]PendingPlayerMetadata = undefined;
    pending_play_mutex.lock();
    const count = pending_metadata_count;
    @memcpy(entries[0..count], pending_metadata[0..count]);
    pending_metadata_count = 0;
    pending_play_mutex.unlock();
    for (entries[0..count]) |entry| {
        for (app.players.items) |p| {
            if (p == entry.player and p.lifetime_id == entry.lifetime and p.load_serial == entry.serial) {
                applyPendingPlay(p, entry.metadata);
                break;
            }
        }
    }
}
pub fn applyPendingPlay(p: *MediaPlayer, metadata: PendingPlay) void {
    // Free any stale poster from a previous play on this (reused) player, and
    // reset the fetch latches so this play starts its own lookups.
    @import("poster.zig").deinitPoster(&p.loading_poster_pixels, &p.loading_poster_tex);
    p.loading_poster_w = 0;
    p.loading_poster_h = 0;
    p.loading_poster_fetching = false;
    p.loading_meta_fetch_started = false;
    p.loading_trivia_len = 0;
    p.loading_trivia_fetching = false;
    p.loading_card_manual = 0;
    p.loading_card_since_ms = 0;

    p.loading_title_len = metadata.title_len;
    @memcpy(p.loading_title[0..p.loading_title_len], metadata.title[0..p.loading_title_len]);
    p.loading_art_len = metadata.art_len;
    @memcpy(p.loading_art[0..p.loading_art_len], metadata.art[0..p.loading_art_len]);
    p.loading_overview_len = metadata.overview_len;
    @memcpy(p.loading_overview[0..p.loading_overview_len], metadata.overview[0..p.loading_overview_len]);
    p.loading_is_tv = metadata.is_tv;
    p.loading_kind = metadata.kind;
    p.loading_year_len = metadata.year_len;
    @memcpy(p.loading_year[0..p.loading_year_len], metadata.year[0..p.loading_year_len]);
    p.loading_rating = metadata.rating;
    p.loading_extra_len = metadata.extra_len;
    @memcpy(p.loading_extra[0..p.loading_extra_len], metadata.extra[0..p.loading_extra_len]);
    p.catalog_tmdb_id = metadata.tmdb_id;
    p.catalog_movie_committed = false;
    p.catalog_played_seconds = 0;
    p.catalog_sample_ms = 0;
    p.catalog_sample_pos = 0;
    p.loading_metadata_serial = p.load_serial;
}

/// Show a toast notification for 3 seconds.
pub const ToastType = enum(u8) {
    info,
    success,
    warning,
    err,
};

pub fn showToast(msg: []const u8) void {
    showToastTyped(msg, .info);
}

pub fn showToastTyped(msg: []const u8, toast_type: ToastType) void {
    const copy_len = @min(msg.len, app.toast_buf.len - 1);
    @memcpy(app.toast_buf[0..copy_len], msg[0..copy_len]);
    app.toast_len = copy_len;
    app.toast_expire = @import("io_global.zig").milliTimestamp() + 3500; // ms — fine-grained so the toast can fade out
    app.toast_seq +%= 1;
    // Auto-detect type from common emoji prefixes if caller used .info
    if (toast_type == .info and copy_len >= 2) {
        const txt = app.toast_buf[0..copy_len];
        if (std.mem.startsWith(u8, txt, "\xe2\x9c\x93") or // ✓
            std.mem.startsWith(u8, txt, "\xf0\x9f\x93\xb8") or // 📸
            std.mem.startsWith(u8, txt, "\xe2\x9c\x85")) // ✅
        {
            app.toast_type = .success;
        } else if (std.mem.startsWith(u8, txt, "\xe2\x9a\xa0") or // ⚠
            std.mem.startsWith(u8, txt, "\xf0\x9f\x95\xb6")) // 🕶
        {
            app.toast_type = .warning;
        } else if (std.mem.indexOf(u8, txt, "ailed") != null or
            std.mem.indexOf(u8, txt, "rror") != null)
        {
            app.toast_type = .err;
        } else {
            app.toast_type = .info;
        }
    } else {
        app.toast_type = toast_type;
    }
}

pub fn markConfigDirty() void {
    app.config_dirty = true;
}

/// Set while a player has a torrent attached that has not yet been handed to
/// mpv. Written by the UI thread (updateTorrentBackgroundTasks, once per frame)
/// and by whoever attaches a torrent off-frame; read by the stall watchdog
/// thread, which calls wakeUi() while it is true.
///
/// The torrent handoff only runs on a rendered frame, and the dvui loop sleeps
/// when idle — so without this a torrent added over the JSON API buffered to
/// 100% and never started playing, because nothing ever asked for a frame. See
/// torrent_stall_pure.awaitingHandoff.
pub var torrent_handoff_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Wake the UI thread so a state change made off-frame (worker completion,
/// deferred navigation) renders now instead of after the next mouse move.
/// Safe from any thread — dvui.refresh with an explicit window routes through
/// the backend. No-op before appInit stores the window.
pub fn wakeUi() void {
    if (app.dvui_win) |w| dvui.refresh(w, @src(), null);
}

/// Deferred cross-thread navigation. router.History.navigate() is a multi-step
/// non-atomic mutation on arrays the UI thread reads every frame; AI tools and
/// resolver callbacks used to call it directly from worker threads — a race
/// that could publish back_len before the back[] store and hand the render
/// switch an undefined Route byte. Workers now enqueue the tab here (single
/// atomic store) and appFrame applies it on the UI thread.
/// Encoding: 0 = none, else @intFromEnum(tab) + 1.
pub var pending_nav: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

/// Navigate to the page that hosts a given legacy DrawerTab — from ANY thread.
/// The actual router mutation is deferred to the next appFrame on the UI
/// thread (applyPendingNav); wakeUi() makes that frame happen immediately.
pub fn navigateToTab(tab: DrawerTab) void {
    pending_nav.store(@import("nav_pure.zig").encode(DrawerTab, tab), .release);
    wakeUi();
}

/// Consume a deferred navigateToTab request. Call once per frame from
/// appFrame, before rendering.
pub fn applyPendingNav() void {
    const v = pending_nav.swap(0, .acq_rel);
    if (v == 0) return;
    const tab = @import("nav_pure.zig").decode(DrawerTab, v) orelse return; // corrupted — drop rather than crash
    navigateToTabNow(tab);
}

/// Navigate to the page that hosts a given legacy DrawerTab. Updates BOTH the
/// new page router (+ the relevant Browse/Library/System sub-tab) and the
/// legacy drawer state, so navigation works whether or not page_shell is on.
/// UI THREAD ONLY — off-thread callers must use navigateToTab().
pub fn navigateToTabNow(tab: DrawerTab) void {
    app.drawer_tab = tab; // legacy drawer
    app.drawer_open = true;
    switch (tab) {
        .Search => app.router.navigate(.search),
        .TMDB => {
            app.browse_source = .TMDB;
            app.router.navigate(.browse);
        },
        .YouTube => {
            app.browse_source = .YouTube;
            app.router.navigate(.browse);
        },
        .Anime => {
            app.browse_source = .Anime;
            app.router.navigate(.browse);
        },
        .Podcasts => {
            app.browse_source = .Podcasts;
            app.router.navigate(.browse);
        },
        .Radio => {
            app.browse_source = .Radio;
            app.router.navigate(.browse);
        },
        .Iptv => {
            app.browse_source = .Iptv;
            app.router.navigate(.browse);
        },
        .Wallpapers => {
            app.browse_source = .Wallpapers;
            app.router.navigate(.browse);
        },
        .Music => {
            app.browse_source = .Music;
            app.router.navigate(.browse);
        },
        .Comics => {
            app.browse_source = .Comics;
            app.router.navigate(.browse);
        },
        .Web => {
            app.browse_source = .Web;
            app.router.navigate(.browse);
        },
        .Novels => {
            app.browse_source = .Novels;
            app.router.navigate(.browse);
        },
        .Vndb => {
            app.browse_source = .Vndb;
            app.router.navigate(.browse);
        },
        .Drama => {
            app.browse_source = .Drama;
            app.router.navigate(.browse);
        },
        .RSS => {
            app.browse_source = .RSS;
            app.router.navigate(.browse);
        },
        .Queue => app.router.navigate(.queue),
        .History => app.router.navigate(.history),
        .Downloads => app.router.navigate(.downloads),
        .Jellyfin => {
            app.browse_source = .Jellyfin;
            app.router.navigate(.browse);
        },
        .Plex => {
            app.browse_source = .Plex;
            app.router.navigate(.browse);
        },
        .Audiobooks => {
            app.browse_source = .Audiobooks;
            app.router.navigate(.browse);
        },
        .Opds => {
            app.browse_source = .Opds;
            app.router.navigate(.browse);
        },
        .Plugins => app.router.navigate(.plugins),
        .Logs => {
            app.system_tab = .Logs;
            app.router.navigate(.system);
        },
        .Settings => app.router.navigate(.settings),
        .AI => app.router.navigate(.assistant),
    }
}

/// Reveal the player: switch to the Player route (shell) and close the legacy
/// drawer so the grid is visible. Call from every playback entry point.
pub fn gotoPlayer() void {
    app.drawer_open = false;
    app.router.navigate(.player);
}

/// Push a URL onto the recently-closed stack (ring buffer, max 16).
pub fn pushClosedUrl(url: []const u8) void {
    if (url.len == 0) return;
    const slot = app.closed_count % 16;
    const copy_len = @min(url.len, 2048);
    @memcpy(app.closed_urls[slot][0..copy_len], url[0..copy_len]);
    app.closed_url_lens[slot] = copy_len;
    app.closed_count += 1;
}

/// Pop the most recently closed URL. Returns the slice, or null if empty.
pub fn popClosedUrl(buf: *[2048]u8) ?[]const u8 {
    if (app.closed_count == 0) return null;
    app.closed_count -= 1;
    const slot = app.closed_count % 16;
    const len = app.closed_url_lens[slot];
    if (len == 0) return null;
    @memcpy(buf[0..len], app.closed_urls[slot][0..len]);
    app.closed_url_lens[slot] = 0;
    return buf[0..len];
}
