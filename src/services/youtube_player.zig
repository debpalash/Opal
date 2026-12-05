const std = @import("std");
const state = @import("../core/state.zig");
const sync = @import("../core/sync.zig");
const workers = @import("../core/workers.zig");
const alloc = @import("../core/alloc.zig").allocator;
const pure = @import("youtube_player_pure.zig");
const browser_context = @import("browser_integration.zig");

const Job = struct {
    id: [11]u8,
    target_address: usize,
    load_serial: u64,
    browser_session: u64 = 0,
    config: [2048:0]u8 = @splat(0),
    agent: [513]u8 = @splat(0),
};
const Publication = struct {
    target_address: usize = 0,
    load_serial: u64 = 0,
    success: bool = false,
    browser_session: u64 = 0,
    streams: pure.Streams = .{},
};

var publications: [8]Publication = undefined;
var publication_count: usize = 0;
var publication_mutex = sync.Mutex{};
var visitor_cache: [2048]u8 = undefined;
var visitor_cache_len: usize = 0;
var visitor_mutex = sync.Mutex{};

var stream_cache: pure.StreamCache = .{};
var stream_cache_mutex = sync.Mutex{};

pub fn invalidateCached(url: []const u8) void {
    const value = pure.videoId(url) orelse return;
    var id: [11]u8 = undefined;
    @memcpy(&id, value);
    stream_cache_mutex.lock();
    defer stream_cache_mutex.unlock();
    stream_cache.invalidate(id);
}

pub fn resolveAsync(url: []const u8, target: *@import("../player/player.zig").MediaPlayer, load_serial: u64) bool {
    if (target.youtube_streams.native_session != 0) return false;
    const id = pure.videoId(url) orelse return false;
    var job: Job = .{ .id = undefined, .target_address = @intFromPtr(target), .load_serial = load_serial };
    @memcpy(&job.id, id);
    workers.spawn(resolveWorker, .{job}) catch return false;
    return true;
}
pub fn resolveBrowserAsync(url: []const u8, target: *@import("../player/player.zig").MediaPlayer, serial: u64, session: u64, config: []const u8, agent: []const u8) bool {
    const id = pure.videoId(url) orelse return false;
    var job: Job = .{ .id = undefined, .target_address = @intFromPtr(target), .load_serial = serial, .browser_session = session };
    if (config.len >= job.config.len or agent.len >= job.agent.len) return false;
    @memcpy(&job.id, id);
    @memcpy(job.config[0..config.len], config);
    @memcpy(job.agent[0..agent.len], agent);
    browser_context.retain(session);
    workers.spawn(resolveBrowserWorker, .{job}) catch {
        browser_context.release(session);
        return false;
    };
    return true;
}
fn resolveBrowserWorker(job: Job) void {
    var url: [96]u8 = undefined;
    const watch = std.fmt.bufPrint(&url, "https://www.youtube.com/watch?v={s}", .{job.id}) catch unreachable;
    const buffer = alloc.alloc(u8, 1024 * 1024) catch {
        publishResult(job, null);
        return;
    };
    defer alloc.free(buffer);
    const ytdlp = @import("ytdlp.zig");
    const result = @import("../core/bounded_process.zig").run(&.{ ytdlp.binary(), "--ignore-config", "--config-locations", std.mem.sliceTo(&job.config, 0), "--js-runtimes", ytdlp.jsRuntime(), "--no-warnings", "--no-playlist", "-J", watch }, buffer, .{ .timeout_ms = 30_000, .terminate_grace_ms = 150 });
    var streams: pure.Streams = .{};
    if (result.ok() and pure.parseYtdlpStreams(alloc, result.output, &streams) and @import("browser_handoff_pure.zig").extractorHeaders(alloc, result.output, std.mem.sliceTo(&job.agent, 0), &streams)) {
        streams.native_session = job.browser_session;
        publishResult(job, streams);
    } else publishResult(job, null);
}

fn publish(job: Job, streams: ?pure.Streams) void {
    if (streams) |resolved| {
        stream_cache_mutex.lock();
        stream_cache.put(job.id, resolved, @import("../core/io_global.zig").monotonicMilliTimestamp());
        stream_cache_mutex.unlock();
    }
    publishResult(job, streams);
}

fn publishResult(job: Job, streams: ?pure.Streams) void {
    publication_mutex.lock();
    defer publication_mutex.unlock();
    if (publication_count == publications.len) {
        browser_context.release(publications[0].browser_session);
        // Keep the newest completion under pathological multi-player bursts.
        std.mem.copyForwards(Publication, publications[0 .. publications.len - 1], publications[1..]);
        publication_count -= 1;
    }
    const publication = &publications[publication_count];
    publication_count += 1;
    publication.* = .{ .target_address = job.target_address, .load_serial = job.load_serial, .success = streams != null };
    publication.browser_session = job.browser_session;
    if (streams) |resolved| publication.streams = resolved;
    state.wakeUi();
}

fn resolveWorker(job: Job) void {
    stream_cache_mutex.lock();
    const cached = stream_cache.get(job.id, @import("../core/io_global.zig").monotonicMilliTimestamp());
    stream_cache_mutex.unlock();
    if (cached) |streams| {
        publishResult(job, streams); // Cache hits do not extend signed URL lifetime.
        return;
    }
    // The bundled extractor follows YouTube's current client/signature rules.
    // Its signed URLs support seeks past the initial CDN window; the VR API
    // below remains a fallback when the executable is unavailable.
    const ytdlp = @import("ytdlp.zig");
    var extractor_url_buf: [96]u8 = undefined;
    if (std.fmt.bufPrint(&extractor_url_buf, "https://www.youtube.com/watch?v={s}", .{job.id})) |watch_url| {
        const output = alloc.alloc(u8, 1024 * 1024) catch null;
        if (output) |buf| {
            defer alloc.free(buf);
            const result = @import("../core/bounded_process.zig").run(
                &.{ ytdlp.binary(), "--ignore-config", "--js-runtimes", ytdlp.jsRuntime(), "--no-warnings", "--no-playlist", "-J", watch_url },
                buf,
                .{ .timeout_ms = 30_000, .terminate_grace_ms = 150 },
            );
            var streams: pure.Streams = .{};
            if (result.ok() and pure.parseYtdlpStreams(alloc, result.output, &streams)) {
                publish(job, streams);
                return;
            }
        }
    } else |_| {}

    var visitor: [2048]u8 = undefined;
    var visitor_len: usize = 0;
    visitor_mutex.lock();
    if (visitor_cache_len > 0) {
        visitor_len = visitor_cache_len;
        @memcpy(visitor[0..visitor_len], visitor_cache[0..visitor_len]);
    }
    visitor_mutex.unlock();
    if (visitor_len == 0) {
        var watch_url_buf: [96]u8 = undefined;
        const watch_url = std.fmt.bufPrint(&watch_url_buf, "https://www.youtube.com/watch?v={s}", .{job.id}) catch {
            publish(job, null);
            return;
        };
        const watch_buf = alloc.alloc(u8, 2 * 1024 * 1024) catch {
            publish(job, null);
            return;
        };
        defer alloc.free(watch_buf);
        var attempt: usize = 0;
        while (attempt < 2 and visitor_len == 0) : (attempt += 1) {
            @import("../core/rate_limit.zig").acquireUrl(watch_url, 5.0);
            if (@import("reliable_fetch.zig").fetch(watch_url, watch_buf, .{
                .user_agent = @import("../player/playback_load_pure.zig").browser_user_agent,
                .timeout_secs = 6,
                .impersonate = false,
            })) |html| {
                if (pure.visitorData(html, &visitor)) |value| {
                    visitor_len = value.len;
                    visitor_mutex.lock();
                    visitor_cache_len = value.len;
                    @memcpy(visitor_cache[0..value.len], value);
                    visitor_mutex.unlock();
                }
            }
        }
    }

    var body_buf: [1024]u8 = undefined;
    const body = pure.buildVrPlayerBody(&job.id, &body_buf) orelse {
        publish(job, null);
        return;
    };
    const response = alloc.alloc(u8, 512 * 1024) catch {
        publish(job, null);
        return;
    };
    defer alloc.free(response);
    const headers_with_visitor = [_]@import("reliable_fetch.zig").Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "X-YouTube-Client-Name", .value = "28" },
        .{ .name = "X-YouTube-Client-Version", .value = pure.VR_CLIENT_VERSION },
        .{ .name = "X-Goog-Visitor-Id", .value = visitor[0..visitor_len] },
        .{ .name = "Origin", .value = "https://www.youtube.com" },
    };
    if (visitor_len > 0) {
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            @import("../core/rate_limit.zig").acquireUrl(pure.PLAYER_URL, 5.0);
            const payload = @import("reliable_fetch.zig").fetch(pure.PLAYER_URL, response, .{
                .user_agent = pure.VR_USER_AGENT,
                .headers = &headers_with_visitor,
                .timeout_secs = 6,
                .impersonate = false,
                .post_body = body,
            }) orelse continue;
            var streams: pure.Streams = .{};
            if (pure.parseStreams(alloc, payload, &streams)) {
                publish(job, streams);
                return;
            }
        }
        // A cached visitor token can eventually expire. Make the next click
        // refresh it instead of repeatedly reusing a rejected token.
        visitor_mutex.lock();
        visitor_cache_len = 0;
        visitor_mutex.unlock();
    }

    // Reliable last resort: the Android client exposes a combined 360p MP4
    // whose range contract needs no adapter. This still avoids a slow yt-dlp
    // process when the adaptive endpoint is temporarily unavailable.
    const fallback_body = pure.buildPlayerBody(&job.id, &body_buf) orelse return publish(job, null);
    const fallback_headers = [_]@import("reliable_fetch.zig").Header{
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "X-YouTube-Client-Name", .value = "3" },
        .{ .name = "X-YouTube-Client-Version", .value = pure.CLIENT_VERSION },
        .{ .name = "Origin", .value = "https://www.youtube.com" },
    };
    @import("../core/rate_limit.zig").acquireUrl(pure.PLAYER_URL, 5.0);
    if (@import("reliable_fetch.zig").fetch(pure.PLAYER_URL, response, .{
        .user_agent = pure.USER_AGENT,
        .headers = &fallback_headers,
        .timeout_secs = 6,
        .impersonate = false,
        .post_body = fallback_body,
    })) |payload| {
        var streams: pure.Streams = .{};
        if (pure.parseStreams(alloc, payload, &streams)) return publish(job, streams);
    }
    publish(job, null);
}

/// Apply worker output on the UI thread. Stale clicks and cancelled loads are
/// discarded by the same address + serial identity used by other resolvers.
pub fn drainResolved() void {
    var result: Publication = undefined;
    publication_mutex.lock();
    if (publication_count == 0) {
        publication_mutex.unlock();
        return;
    }
    result = publications[0];
    publication_count -= 1;
    if (publication_count > 0)
        std.mem.copyForwards(Publication, publications[0..publication_count], publications[1 .. publication_count + 1]);
    publication_mutex.unlock();

    defer browser_context.release(result.browser_session);

    const target: ?*@import("../player/player.zig").MediaPlayer = for (state.app.players.items) |p| {
        if (@intFromPtr(p) == result.target_address and p.load_serial == result.load_serial) break p;
    } else null;
    const p = target orelse return;
    if (result.success)
        p.commitYoutubeStreams(result.streams)
    else if (result.browser_session != 0)
        p.failBrowserHandoff()
    else
        p.commitYoutubeFallback();
}
