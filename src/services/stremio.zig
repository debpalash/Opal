const std = @import("std");
const state = @import("../core/state.zig");
const logs = @import("../core/logs.zig");

const alloc = @import("../core/alloc.zig").allocator;

var results_mutex: @import("../core/sync.zig").Mutex = .{};

// ══════════════════════════════════════════════════════════
// Stremio Addon Catalog — browse community addons and
// install them to get streaming sources
// ══════════════════════════════════════════════════════════

pub const Addon = struct {
    name: [64]u8 = std.mem.zeroes([64]u8),
    name_len: usize = 0,
    description: [256]u8 = std.mem.zeroes([256]u8),
    desc_len: usize = 0,
    url: [256]u8 = std.mem.zeroes([256]u8),
    url_len: usize = 0,
    types: [64]u8 = std.mem.zeroes([64]u8), // "movie,series"
    types_len: usize = 0,
    installed: bool = false,
};

pub var addons: [32]Addon = undefined;
pub var addon_count: usize = 0;
pub var installed_addons: [32]Addon = undefined;
pub var installed_count: usize = 0;
pub var is_loading: bool = false;
pub var catalog_loaded: bool = false;

// Stream results from addon queries
pub const StreamResult = struct {
    title: [128]u8 = std.mem.zeroes([128]u8),
    title_len: usize = 0,
    url: [8192]u8 = std.mem.zeroes([8192]u8),
    transport: @import("stream_source_pure.zig").Source = .{},
    url_len: usize = 0,
    addon_name: [32]u8 = std.mem.zeroes([32]u8),
    addon_name_len: usize = 0,
};

pub var streams: [32]StreamResult = undefined;
pub var stream_count: usize = 0;
pub var stream_loading: bool = false;

/// Fetch community addon catalog
pub fn fetchCatalog() void {
    if (is_loading) return;
    is_loading = true;
    addon_count = 0;

    if (@import("../core/workers.zig").spawnLegacy(struct {
        fn worker() void {
            defer is_loading = false;

            // Fetch the community addon list from Stremio's public API
            const url = "https://stremio-addons.com/catalog.json";
            const buf = alloc.alloc(u8, 256 * 1024) catch return;
            defer alloc.free(buf);
            @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
            const n = if (@import("reliable_fetch.zig").fetch(url, buf, .{ .keep_head_on_overflow = true, .timeout_secs = 15, .impersonate = false })) |b| b.len else 0;
            if (n == 0) logs.pushLog("error", "stremio", "Failed to fetch catalog", true);

            if (n < 10) {
                // Fallback: add well-known community addons
                results_mutex.lock();
                addKnownAddons();
                catalog_loaded = true;
                results_mutex.unlock();
                return;
            }

            // Parse JSON array of addons
            // Format: [{"name":"...","description":"...","transportUrl":"...","types":["movie","series"]}]
            var pos: usize = 0;
            results_mutex.lock();
            defer results_mutex.unlock();
            while (pos < n and addon_count < 32) {
                const name_key = "\"name\":\"";
                const next = std.mem.indexOf(u8, buf[pos..], name_key) orelse break;
                const abs = pos + next;

                var addon = &addons[addon_count];
                addon.* = std.mem.zeroes(Addon);

                // Name
                const ns = abs + name_key.len;
                const ne = std.mem.indexOfScalar(u8, buf[ns..], '"') orelse break;
                const nlen = @min(ne, 63);
                @memcpy(addon.name[0..nlen], buf[ns .. ns + nlen]);
                addon.name_len = nlen;

                // Description
                if (std.mem.indexOf(u8, buf[ns..], "\"description\":\"")) |dp| {
                    const ds = ns + dp + 15;
                    if (ds < n) {
                        const de = std.mem.indexOfScalar(u8, buf[ds..], '"') orelse 0;
                        const dlen = @min(de, 255);
                        @memcpy(addon.description[0..dlen], buf[ds .. ds + dlen]);
                        addon.desc_len = dlen;
                    }
                }

                // Transport URL
                if (std.mem.indexOf(u8, buf[ns..], "\"transportUrl\":\"")) |tp| {
                    const ts = ns + tp + 16;
                    if (ts < n) {
                        const te = std.mem.indexOfScalar(u8, buf[ts..], '"') orelse 0;
                        const tlen = @min(te, 255);
                        @memcpy(addon.url[0..tlen], buf[ts .. ts + tlen]);
                        addon.url_len = tlen;
                    }
                }

                // Check if installed
                addon.installed = isInstalled(addon.name[0..addon.name_len]);

                addon_count += 1;
                pos = ns + ne;
            }

            if (addon_count == 0) addKnownAddons();
            catalog_loaded = true;

            logs.pushLog("info", "stremio", "Catalog loaded", false);
        }
    }.worker, .{})) |t| @import("../core/workers.zig").release(t) else |_| {}
}

/// Ensure at least the well-known addons are installed so streaming sources
/// work without manual UI setup. Idempotent: no-op once any addon is installed.
/// Substitute {provider}/{key} in a debrid URL template, or null if it won't fit.
fn applyDebrid(tmpl: []const u8, provider: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    var tmp: [512]u8 = undefined;
    const s1_len = std.mem.replacementSize(u8, tmpl, "{provider}", provider);
    if (s1_len > tmp.len) return null;
    _ = std.mem.replace(u8, tmpl, "{provider}", provider, &tmp);
    const out_len = std.mem.replacementSize(u8, tmp[0..s1_len], "{key}", key);
    if (out_len > out.len) return null;
    _ = std.mem.replace(u8, tmp[0..s1_len], "{key}", key, out);
    return out[0..out_len];
}

/// Neutral: populate installed_addons ONLY from user-installed Stremio plugins
/// (~/.config/opal/plugins/sources/<id>.json files that carry a "stremio" field
/// = the addon manifest URL, written by the plugin manager). No addon is active
/// until the user installs it. The universal resolver reads installed_addons.
pub fn loadInstalledAddons() void {
    installed_count = readInstalledAddons(&installed_addons).len;
}

pub fn readInstalledAddons(out: []Addon) []Addon {
    const io = @import("../core/io_global.zig");
    const sc = @import("../core/source_config.zig");
    var count: usize = 0;

    var dir_buf: [600]u8 = undefined;
    const dir_path = sc.sourcesDir(&dir_buf);
    var dir = io.cwdOpenDir(dir_path, .{ .iterate = true }) catch return out[0..0];
    defer dir.close(io.io());

    var it = dir.iterate();
    while (it.next(io.io()) catch null) |entry| {
        if (count >= out.len) break;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;

        var fp_buf: [700]u8 = undefined;
        const fp = std.fmt.bufPrint(&fp_buf, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
        const body = io.cwdReadFileAlloc(fp, alloc, 16 * 1024) catch continue;
        defer alloc.free(body);

        var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const url_v = parsed.value.object.get("stremio") orelse continue; // not a Stremio addon
        if (url_v != .string or url_v.string.len == 0) continue;

        var inst = &out[count];
        inst.* = std.mem.zeroes(Addon);
        const id = entry.name[0 .. entry.name.len - 5];
        const nlen = @min(id.len, inst.name.len - 1);
        @memcpy(inst.name[0..nlen], id[0..nlen]);
        inst.name_len = nlen;

        // Debrid: if the user set a debrid key and this add-on carries a "debrid"
        // URL template, use the substituted URL (instant cached HTTP streams).
        var dbuf: [512]u8 = undefined;
        var addon_url = url_v.string;
        const pr = @import("plugin_repo.zig");
        if (pr.debridKey().len > 0) {
            if (parsed.value.object.get("debrid")) |dv| if (dv == .string) {
                if (applyDebrid(dv.string, pr.debridProvider(), pr.debridKey(), &dbuf)) |u| addon_url = u;
            };
        }
        const ulen = @min(addon_url.len, inst.url.len - 1);
        @memcpy(inst.url[0..ulen], addon_url[0..ulen]);
        inst.url_len = ulen;
        if (parsed.value.object.get("types")) |tv| if (tv == .string) {
            const tl = @min(tv.string.len, inst.types.len - 1);
            @memcpy(inst.types[0..tl], tv.string[0..tl]);
            inst.types_len = tl;
        };
        inst.installed = true;
        count += 1;
    }
    return out[0..count];
}

/// Populates installed_addons directly (the universal resolver reads that list).
pub fn ensureDefaultAddons() void {
    if (installed_count > 0) return;
    if (addon_count == 0) addKnownAddons();
    for (0..addon_count) |i| {
        if (installed_count >= installed_addons.len) break;
        var inst = &installed_addons[installed_count];
        inst.* = addons[i];
        inst.installed = true;
        addons[i].installed = true;
        installed_count += 1;
    }
}

/// Add well-known addons as fallback when the catalog API is unavailable.
///
/// CyberFlix and KnightCrawler used to be in this list and were removed: as
/// of 2026-07 cyberflix.elfhosted.com/manifest.json returns 404 and
/// knightcrawler.elfhosted.com redirects to a page literally titled
/// "KnightCrawler is deprecated". A dead entry here is worse than a missing
/// one — it is offered to the user as a working addon. ThePirateBay+ went the
/// same way (2026-11: thepiratebay-plus.strem.fun refuses connections).
fn addKnownAddons() void {
    const known = [_]struct { name: []const u8, desc: []const u8, url: []const u8, types: []const u8 }{
        .{ .name = "Torrentio", .desc = "Torrent streams from multiple indexers", .url = "https://torrentio.strem.fun/manifest.json", .types = "movie,series" },
        // 2026-11: mediafusion.elfhosted.com answers {"streams":[]} and
        // comet.elfhosted.com 403 without a per-user config; these public
        // instances return torrent streams unconfigured.
        .{ .name = "MediaFusion", .desc = "Combined torrent and DDL streams", .url = "https://mediafusionfortheweebs.midnightignite.me/manifest.json", .types = "movie,series" },
        .{ .name = "Comet", .desc = "Large torrent stream index", .url = "https://comet.feels.legal/manifest.json", .types = "movie,series" },
        .{ .name = "TorrentsDB", .desc = "Torrent streams from scraped indexers", .url = "https://torrentsdb.com/manifest.json", .types = "movie,series" },
        .{ .name = "StremThru Torz", .desc = "Crowdsourced torrent streams (P2P)", .url = "https://stremthru.elfhosted.com/stremio/torz/eyJzdG9yZXMiOlt7ImMiOiJwMnAiLCJ0IjoiIn1dfQ==/manifest.json", .types = "movie,series" },
        .{ .name = "Peerflix", .desc = "Spanish and English torrent streams", .url = "https://addon.peerflix.mov/manifest.json", .types = "movie,series" },
        .{ .name = "Anime Kitsu", .desc = "Anime catalog with Kitsu integration", .url = "https://anime-kitsu.strem.fun/manifest.json", .types = "anime" },
        .{ .name = "OpenSubtitles", .desc = "Subtitles from OpenSubtitles.com", .url = "https://opensubtitles-v3.strem.io/manifest.json", .types = "movie,series" },
        .{ .name = "TMDB", .desc = "Rich movie/series catalog + metadata", .url = "https://tmdb.elfhosted.com/manifest.json", .types = "movie,series" },
        .{ .name = "USA TV Next", .desc = "Live US TV channels", .url = "https://raw.githubusercontent.com/yowmamasita/usa-tv-next/main/manifest.json", .types = "tv" },
        .{ .name = "Streaming Catalogs", .desc = "Trending on Netflix/Disney+/HBO/Prime", .url = "https://7a82163c306e-stremio-netflix-catalog-addon.baby-beamup.club/manifest.json", .types = "movie,series" },
        .{ .name = "Public Domain Movies", .desc = "Legal public-domain films with streams", .url = "https://caching.stremio.net/publicdomainmovies.now.sh/manifest.json", .types = "movie" },
        .{ .name = "Cinemeta", .desc = "Canonical IMDb metadata backbone", .url = "https://v3-cinemeta.strem.io/manifest.json", .types = "movie,series" },
        .{ .name = "WatchHub", .desc = "Deep-links to legal streaming services", .url = "https://watchhub.strem.io/manifest.json", .types = "movie,series" },
        .{ .name = "YouTube Channels", .desc = "Browse YouTube channels", .url = "https://v3-channels.strem.io/manifest.json", .types = "channel" },
    };
    for (known, 0..) |k, i| {
        if (i >= 32) break;
        var a = &addons[i];
        a.* = std.mem.zeroes(Addon);
        const nlen = @min(k.name.len, 63);
        @memcpy(a.name[0..nlen], k.name[0..nlen]);
        a.name_len = nlen;
        const dlen = @min(k.desc.len, 255);
        @memcpy(a.description[0..dlen], k.desc[0..dlen]);
        a.desc_len = dlen;
        const ulen = @min(k.url.len, 255);
        @memcpy(a.url[0..ulen], k.url[0..ulen]);
        a.url_len = ulen;
        const tlen = @min(k.types.len, 63);
        @memcpy(a.types[0..tlen], k.types[0..tlen]);
        a.types_len = tlen;
        a.installed = isInstalled(a.name[0..a.name_len]);
    }
    addon_count = known.len;
}

fn isInstalled(name: []const u8) bool {
    for (0..installed_count) |i| {
        if (std.mem.eql(u8, installed_addons[i].name[0..installed_addons[i].name_len], name)) return true;
    }
    return false;
}

/// Install an addon (store its URL for stream queries)
pub fn installAddon(idx: usize) void {
    if (idx >= addon_count or installed_count >= installed_addons.len) return;
    const addon = &addons[idx];
    if (addon.installed) return;

    var inst = &installed_addons[installed_count];
    inst.* = addon.*;
    inst.installed = true;
    installed_count += 1;
    addon.installed = true;

    var msg: [128]u8 = undefined;
    const toast = std.fmt.bufPrint(&msg, "Installed {s}", .{addon.name[0..addon.name_len]}) catch "Addon installed";
    state.showToast(toast);
}

/// Remove installed addon
pub fn removeAddon(idx: usize) void {
    if (idx >= installed_count) return;
    const name = installed_addons[idx].name[0..installed_addons[idx].name_len];

    // Unmark in catalog
    for (0..addon_count) |ci| {
        if (std.mem.eql(u8, addons[ci].name[0..addons[ci].name_len], name)) {
            addons[ci].installed = false;
        }
    }

    // Shift installed list
    var i = idx;
    while (i + 1 < installed_count) : (i += 1) {
        installed_addons[i] = installed_addons[i + 1];
    }
    installed_count -= 1;
}

const CapabilityEntry = struct { key: u64 = 0, serves: bool = false };
var capability_cache: [64]CapabilityEntry = @splat(.{});
var capability_next: usize = 0;
var capability_mutex: @import("../core/sync.zig").Mutex = .{};

/// Whether the addon at `manifest_url` declares a stream resource for this
/// type/id (stremio_pure.servesStream), fetched once per process. null = the
/// manifest could not be fetched or parsed (not cached: the addon may recover).
pub fn servesStream(manifest_url: []const u8, media_type: []const u8, id: []const u8) ?bool {
    const pure = @import("stremio_pure.zig");
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(manifest_url);
    hasher.update("\x00");
    hasher.update(media_type);
    hasher.update("\x00");
    hasher.update(id[0..@min(id.len, 2)]); // id family: "tt", "ki"(tsu), …
    const key = hasher.final() | 1;
    {
        capability_mutex.lock();
        defer capability_mutex.unlock();
        for (capability_cache) |entry| if (entry.key == key) return entry.serves;
    }
    var url_buf: [320]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}/manifest.json", .{pure.addonBase(manifest_url)}) catch return null;
    const buf = alloc.alloc(u8, 256 * 1024) catch return null;
    defer alloc.free(buf);
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const body = @import("../core/http.zig").fetch(url, buf, .{ .timeout_secs = 6, .max_response = buf.len }) orelse return null;
    const serves = pure.servesStream(alloc, body, media_type, id) orelse return null;
    capability_mutex.lock();
    defer capability_mutex.unlock();
    capability_cache[capability_next % capability_cache.len] = .{ .key = key, .serves = serves };
    capability_next += 1;
    return serves;
}

/// Query all installed addons for streams matching an IMDB ID
pub fn queryStreams(imdb_id: []const u8, media_type: []const u8) void {
    if (stream_loading) return;
    stream_loading = true;
    stream_count = 0;

    // Copy args for thread
    var id_buf: [32]u8 = std.mem.zeroes([32]u8);
    const id_len = @min(imdb_id.len, 31);
    @memcpy(id_buf[0..id_len], imdb_id[0..id_len]);

    var type_buf: [16]u8 = std.mem.zeroes([16]u8);
    const type_len = @min(media_type.len, 15);
    @memcpy(type_buf[0..type_len], media_type[0..type_len]);

    if (@import("../core/workers.zig").spawnLegacy(struct {
        fn worker(id: [32]u8, idl: usize, mt: [16]u8, mtl: usize) void {
            defer stream_loading = false;

            const imdb = id[0..idl];
            const mtype = mt[0..mtl];

            for (0..installed_count) |ai| {
                if (stream_count >= 32) break;
                const addon = &installed_addons[ai];
                const base = addon.url[0..addon.url_len];

                // Stremio addon protocol: {base_url}/stream/{type}/{id}.json
                // Remove /manifest.json suffix to get base
                var base_url: [256]u8 = undefined;
                const blen = if (std.mem.indexOf(u8, base, "/manifest.json")) |mp|
                    @min(mp, 255)
                else
                    @min(base.len, 255);
                @memcpy(base_url[0..blen], base[0..blen]);

                var url_buf: [512]u8 = undefined;
                const url = std.fmt.bufPrint(&url_buf, "{s}/stream/{s}/{s}.json", .{
                    base_url[0..blen], mtype, imdb,
                }) catch continue;

                if (servesStream(base, mtype, imdb) != true) continue;
                // Heap, and sized for Torrentio's ~300 KB lists: a truncated
                // head is not parseable JSON.
                const resp_buf = alloc.alloc(u8, @import("stremio_pure.zig").max_stream_response) catch continue;
                defer alloc.free(resp_buf);
                @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
                const rn = if (@import("reliable_fetch.zig").fetch(url, resp_buf, .{ .timeout_secs = 10, .impersonate = false })) |b| b.len else 0;

                if (rn < 10) continue;

                const parsed = alloc.alloc(@import("stream_source_pure.zig").Source, 32) catch continue;
                defer alloc.free(parsed);
                const count = @import("stream_source_pure.zig").parseStreams(alloc, resp_buf[0..rn], parsed) orelse continue;
                for (parsed[0..count]) |source| {
                    results_mutex.lock();
                    defer results_mutex.unlock();
                    if (stream_count >= streams.len) break;
                    var sr = &streams[stream_count];
                    sr.* = std.mem.zeroes(StreamResult);
                    sr.transport = source;
                    sr.url_len = source.url_len;
                    @memcpy(sr.url[0..sr.url_len], source.url[0..source.url_len]);
                    sr.title_len = @min(source.title_len, sr.title.len);
                    @memcpy(sr.title[0..sr.title_len], source.title[0..sr.title_len]);
                    sr.addon_name_len = @min(addon.name_len, sr.addon_name.len);
                    @memcpy(sr.addon_name[0..sr.addon_name_len], addon.name[0..sr.addon_name_len]);
                    stream_count += 1;
                }
            }

            if (stream_count > 0) {
                logs.pushLog("info", "stremio", "Streams found", false);
            } else {
                logs.pushLog("info", "stremio", "No streams found", false);
            }
        }
    }.worker, .{ id_buf, id_len, type_buf, type_len })) |t| @import("../core/workers.zig").release(t) else |_| {
        stream_loading = false;
    }
}
