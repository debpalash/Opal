//! UI-owned cache of stills from visible channel covers. One supervised worker
//! owns the shared pixel buffer until it publishes completion. There is no queue.
const std = @import("std");
const dvui = @import("dvui");
const sdl = @import("../core/c.zig").sdl;
const state = @import("../core/state.zig");
const workers = @import("../core/workers.zig");
const io = @import("../core/io_global.zig");
const process = @import("../core/bounded_process.zig");
const Channel = @import("../services/iptv_pure.zig").IptvChannel;

const width = 160;
const height = 90;
const dwell_ms = 650;
const retry_ms = 600_000;
const Slot = struct {
    key: ?u64 = null,
    channel: Channel = .{},
    texture: ?dvui.Texture = null,
    seen: u64 = 0,
    due: i64 = 0,

    fn clear(self: *Slot) void {
        if (self.texture) |t| dvui.textureDestroyLater(t);
        self.* = .{};
    }
};

var slots: [48]Slot = @splat(.{});
var frame: u64 = 0;
var visiting = false;
var cached = false;
var scroll_y: ?f32 = null;
var settle_at: i64 = 0;
var now: i64 = 0;
var next_start: i64 = 0;
var battery = false;
var check_power_at: i64 = 0;
var active: ?usize = null;
var cancelled = false;
var generation: std.atomic.Value(u32) = .init(0);
var finished: std.atomic.Value(bool) = .init(false);
var pixels: [width * height * 4]u8 = undefined;
var result: process.Failure = .none;

pub fn beginGrid(y: f32) void {
    if (!state.app.channel_previews or state.app.settings_open or state.app.command_palette_open) return;
    // Off on phones and whenever the device is saving power or hot (Low Power
    // Mode, serious/critical thermal): each still is a separate stream decode.
    if (!@import("../core/power.zig").previewsAllowed()) return;
    const window = state.app.dvui_win orelse return;
    const flags = sdl.SDL_GetWindowFlags(@ptrCast(window.backend.impl.window));
    if (flags & sdl.SDL_WINDOW_INPUT_FOCUS == 0 or flags & (sdl.SDL_WINDOW_MINIMIZED | sdl.SDL_WINDOW_HIDDEN) != 0) return;
    for (state.app.players.items) |player| {
        if (player.current_url_len > 0 and !player.cached_paused) return;
    }
    now = io.monotonicMilliTimestamp();
    if (now >= check_power_at) {
        battery = sdl.SDL_GetPowerInfo(null, null) == sdl.SDL_POWERSTATE_ON_BATTERY;
        check_power_at = now + 60_000;
    }
    beginVisible(y, now);
}

fn beginVisible(y: f32, time: i64) void {
    now = time;
    visiting = true;
    frame +%= 1;
    if (scroll_y == null or scroll_y.? != y) settle_at = now + dwell_ms;
    scroll_y = y;
}

fn safeHint(hint: []const u8) bool {
    for (hint) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Called only after the cover intersects DVUI's effective clip rectangle.
pub fn visible(ch: *const Channel, admit: bool) ?dvui.Texture {
    if (!visiting or ch.nsfw or ch.url_len > ch.url.len or ch.user_agent_len > ch.user_agent.len or ch.referrer_len > ch.referrer.len) return null;
    const url = ch.url[0..ch.url_len];
    const ua = ch.user_agent[0..ch.user_agent_len];
    const ref = ch.referrer[0..ch.referrer_len];
    if (!@import("../services/iptv_playlist_pure.zig").isAllowedStreamUrl(url) or !safeHint(ua) or !safeHint(ref)) return null;
    var hash = std.hash.Wyhash.init(0);
    for ([_][]const u8{ url, ua, ref }) |part| {
        hash.update(part);
        hash.update(&.{0});
    }
    const key = hash.final();
    var oldest: ?usize = null;
    for (&slots, 0..) |*slot, i| {
        if (slot.key == key) {
            if (admit) slot.seen = frame;
            return slot.texture;
        }
        if (i != active and slot.seen != frame and (oldest == null or slot.seen < slots[oldest.?].seen)) oldest = i;
    }
    if (!admit) return null;
    const slot = &slots[oldest orelse return null];
    slot.clear();
    slot.* = .{ .channel = ch.*, .key = key, .seen = frame, .due = now + dwell_ms };
    cached = true;
    return null;
}

fn capture(ch: *const Channel, epoch: u32) process.Failure {
    // zig fmt: off
    const args = [_][]const u8{
        @import("../services/live_captions_engine.zig").ffmpegPath(), "-nostdin", "-loglevel", "error",
        "-protocol_whitelist", "http,https,tcp,tls,crypto",
        "-format_whitelist", "hls,mpegts,mov,flv,matroska,webm,mpeg,mpegvideo,aac,mp3",
        "-rw_timeout", "3000000", "-probesize", "262144", "-analyzeduration", "500000",
        "-max_pixels", "9437184", "-threads", "1",
        "-user_agent", if (ch.user_agent_len > 0) ch.user_agent[0..ch.user_agent_len] else "Opal",
        "-referer", ch.referrer[0..ch.referrer_len], "-i", ch.url[0..ch.url_len],
        "-map", "0:v:0", "-an", "-sn", "-dn", "-frames:v", "1",
        "-filter_threads", "1", "-vf", "scale=160:90:force_original_aspect_ratio=decrease:flags=fast_bilinear,pad=160:90:(ow-iw)/2:(oh-ih)/2",
        "-pix_fmt", "rgba", "-threads", "1", "-f", "rawvideo", "pipe:1",
    };
    // zig fmt: on
    const run = process.run(&args, &pixels, .{ .timeout_ms = 5000, .terminate_grace_ms = 50, .cancel_epoch = .{ .epoch32 = .{ .value = &generation, .expected = epoch } } });
    if (!run.ok()) return run.failure;
    return if (run.output.len == pixels.len) .none else .read;
}

fn worker(ch: Channel, epoch: u32) void {
    result = capture(&ch, epoch);
    finished.store(true, .release);
    state.wakeUi();
}

fn finishActive() void {
    const idx = active orelse return;
    const slot = &slots[idx];
    if ((!visiting or slot.seen != frame) and !cancelled) {
        _ = generation.fetchAdd(1, .acq_rel);
        cancelled = true;
    }
    if (!finished.swap(false, .acq_rel)) return;
    active = null;
    if (visiting) next_start = @max(next_start, now + pauseMs());
    if (cancelled) return;
    const tex = if (result == .none) dvui.Texture.fromImageSource(.{ .pixels = .{ .rgba = &pixels, .width = width, .height = height, .interpolation = .linear } }) catch null else null;
    if (slot.texture) |old| dvui.textureDestroyLater(old);
    slot.texture = tex;
    slot.due = now + if (tex == null) @as(i64, retry_ms) else if (battery) @as(i64, 300_000) else @as(i64, 90_000);
    if (result == .spawn) next_start = now + retry_ms;
    dvui.refresh(null, @src(), null);
}

fn nextVisible() ?usize {
    var best: ?usize = null;
    for (&slots, 0..) |*slot, i| {
        if (slot.key != null and slot.seen == frame and (best == null or slot.due < slots[best.?].due)) best = i;
    }
    return best;
}

fn pauseMs() i64 {
    return if (battery) 4000 else 1500;
}

/// Also runs on frames where another route, a modal or playback hid the grid.
pub fn endFrame() void {
    finishActive();
    if (!visiting) {
        if (cached) for (&slots) |*slot| slot.clear();
        cached = false;
        scroll_y = null;
        return;
    }
    visiting = false;
    if (active != null) return;
    const i = nextVisible() orelse return;
    const due = @max(slots[i].due, settle_at, next_start);
    if (now < due) {
        dvui.timer(dvui.Id.extendId(null, @src(), 0), @intCast((due - now) * 1000));
        return;
    }
    next_start = now + pauseMs();
    active = i;
    cancelled = false;
    workers.spawn(worker, .{ slots[i].channel, generation.load(.acquire) }) catch {
        active = null;
        next_start = now + retry_ms;
        dvui.timer(dvui.Id.extendId(null, @src(), 0), retry_ms * 1000);
        return;
    };
}

test "Native shell offline route pixel capture visible channel preview scheduling" {
    const Fixture = struct {
        var step: usize = 0;
        const url = "https://example.invalid/channel";
        fn draw() !void {
            var ch = Channel{};
            @memcpy(ch.url[0..url.len], url);
            ch.url_len = url.len;
            defer step += 1;
            switch (step) {
                0 => {
                    beginVisible(0, 1000);
                    _ = visible(&ch, false);
                    try std.testing.expect(nextVisible() == null);
                    ch.url_len = ch.url.len + 1;
                    _ = visible(&ch, true);
                    try std.testing.expect(nextVisible() == null);
                    ch.url_len = url.len;
                    _ = visible(&ch, true);
                    try std.testing.expectEqual(@as(i64, 1650), slots[nextVisible().?].due);
                    endFrame();
                    try std.testing.expect(active == null);
                },
                1 => {
                    beginVisible(30, 1600);
                    _ = visible(&ch, true);
                    try std.testing.expectEqual(@as(i64, 2250), settle_at);
                    endFrame();
                    try std.testing.expect(active == null);
                },
                2 => {
                    // Simulate a decoder finishing just as its cover scrolls away.
                    active = 0;
                    const previous = generation.load(.acquire);
                    beginVisible(400, 2300);
                    finished.store(true, .release);
                    endFrame();
                    try std.testing.expectEqual(previous +% 1, generation.load(.acquire));
                    try std.testing.expect(active == null and slots[0].texture == null);
                },
                3 => {
                    beginVisible(0, 3000);
                    _ = visible(&ch, true);
                    active = nextVisible();
                    cancelled = false;
                    result = .none;
                    @memset(&pixels, 255);
                    finished.store(true, .release);
                    battery = true;
                    endFrame();
                    try std.testing.expectEqual(@as(i64, 303000), slots[0].due);
                    try std.testing.expect(slots[0].texture != null);
                },
                4 => {
                    beginVisible(0, 4000);
                    try std.testing.expect(visible(&ch, true) != null);
                    // Different request headers at the same URL cannot reuse a still.
                    ch.user_agent[0] = 'X';
                    ch.user_agent_len = 1;
                    try std.testing.expect(visible(&ch, true) == null);
                    active = nextVisible();
                    result = .timeout;
                    finished.store(true, .release);
                    endFrame();
                    try std.testing.expectEqual(@as(i64, 4000 + retry_ms), slots[1].due);
                },
                else => {
                    // Rendering a different page frees both success and failure entries.
                    endFrame();
                    try std.testing.expect(slots[0].key == null and slots[1].key == null);
                },
            }
        }
    };
    Fixture.step = 0;
    defer {
        next_start = 0;
        battery = false;
        cancelled = false;
    }
    try @import("native_capture.zig").capture(320, 180, "channel-preview-policy", null, Fixture.draw, null);
}
