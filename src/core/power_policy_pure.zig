//! Battery and thermal policy. One decision — frame pacing, animation level,
//! Live TV previews — from the device's power state, so iOS Low Power Mode,
//! thermal pressure and desktop battery all degrade the same way. Pure: the
//! runtime half (core/power.zig) feeds host-reported inputs and applies it.
const std = @import("std");

/// NSProcessInfoThermalState order. An unknown future raw value clamps to
/// `critical` — a state we cannot name is never treated as cool.
pub const Thermal = enum(u8) {
    nominal = 0,
    fair = 1,
    serious = 2,
    critical = 3,

    pub fn fromRaw(raw: i32) Thermal {
        if (raw <= 0) return .nominal;
        return switch (raw) {
            1 => .fair,
            2 => .serious,
            else => .critical,
        };
    }
};

pub const Animation = enum(u8) { full, reduced, minimal };

pub const Inputs = struct {
    mobile: bool = false,
    low_power_mode: bool = false,
    thermal: Thermal = .nominal,
    /// A non-paused player published a frame within PLAYING_FRAME_WINDOW_MS.
    playing_video: bool = false,
    /// Measured publish rate; 0 = not known yet.
    video_fps: f32 = 0,
    on_battery: bool = false,
    /// Real touch/pointer input within INTERACTION_WINDOW_MS.
    interacting: bool = false,
};

/// CADisplayLink-style request in Hz (min <= preferred <= max). All zero =
/// host default: desktop stays vsync-paced and event-driven, no cap.
pub const FrameRange = struct {
    min: u8 = 0,
    max: u8 = 0,
    preferred: u8 = 0,

    pub fn uncapped(self: FrameRange) bool {
        return self.max == 0;
    }
};

pub const Policy = struct {
    frames: FrameRange = .{},
    animation: Animation = .full,
    /// Floor for components.animatedRefresh and the skeleton shimmer timer (µs).
    min_anim_interval_us: i32 = 16_667,
    channel_previews: bool = true,

    pub fn reduceMotion(self: Policy) bool {
        return self.animation == .minimal;
    }
};

/// Phones never get a 120 Hz UI, even on ProMotion iPads/iPhones.
pub const MOBILE_MAX_FPS: u8 = 60;
pub const INTERACTION_WINDOW_MS: i64 = 1200;
pub const PLAYING_FRAME_WINDOW_MS: i64 = 500;
/// Fallback pace while a video plays but its rate is not measured yet.
pub const UNKNOWN_VIDEO_FPS: u8 = 30;

fn uiCeiling(in: Inputs) u8 {
    return switch (in.thermal) {
        .nominal, .fair => MOBILE_MAX_FPS,
        .serious => 30,
        .critical => 20,
    };
}

/// Display-link rate while nothing is being touched (spinners, skeletons,
/// toasts animate at this rate; a static screen costs one no-op tick).
fn idleRate(in: Inputs) u8 {
    return switch (in.thermal) {
        .nominal, .fair => if (in.low_power_mode) 20 else 30,
        .serious => 20,
        .critical => 15,
    };
}

/// Video keeps its own cadence up to 30 Hz under thermal pressure: dropping
/// below the content rate would only add judder, the decode cost is the same.
fn videoCeiling(in: Inputs) u8 {
    return if (@backingInt(in.thermal) >= @backingInt(Thermal.serious)) 30 else MOBILE_MAX_FPS;
}

pub fn videoRate(fps: f32, ceiling: u8) u8 {
    if (!(fps > 0)) return @min(UNKNOWN_VIDEO_FPS, ceiling);
    const rounded = @ceil(fps - 0.05); // 23.976 -> 24, 29.97 -> 30
    if (rounded >= @as(f32, @floatFromInt(ceiling))) return ceiling;
    return @max(@as(u8, 10), @as(u8, @intFromFloat(@max(rounded, 1))));
}

fn frameRange(in: Inputs) FrameRange {
    if (!in.mobile) return .{};
    const ui = uiCeiling(in);
    const idle = idleRate(in);
    if (in.playing_video) {
        const vceil = videoCeiling(in);
        const v = videoRate(in.video_fps, vceil);
        // min = content rate so the system never paces below it; max lets a
        // 60 Hz panel pick 30 for 24 fps while ProMotion can match 24 exactly.
        if (in.interacting) {
            const pref = @max(v, ui);
            return .{ .min = v, .max = @max(vceil, pref), .preferred = pref };
        }
        return .{ .min = v, .max = vceil, .preferred = v };
    }
    if (in.interacting) return .{ .min = @min(idle, ui), .max = ui, .preferred = ui };
    return .{ .min = idle, .max = idle, .preferred = idle };
}

fn animationLevel(in: Inputs) Animation {
    if (@backingInt(in.thermal) >= @backingInt(Thermal.serious)) return .minimal;
    if (in.low_power_mode) return .reduced;
    if (in.mobile and in.thermal == .fair) return .reduced;
    if (!in.mobile and in.on_battery) return .reduced;
    return .full;
}

pub fn evaluate(in: Inputs) Policy {
    const anim = animationLevel(in);
    return .{
        .frames = frameRange(in),
        .animation = anim,
        .min_anim_interval_us = switch (anim) {
            .full => if (in.mobile) 33_333 else 16_667,
            .reduced => 50_000,
            .minimal => 100_000,
        },
        // Previews decode extra streams in the background; phones (and any
        // device that is already saving power or hot) skip them entirely.
        .channel_previews = !in.mobile and !in.low_power_mode and
            @backingInt(in.thermal) < @backingInt(Thermal.serious),
    };
}

pub fn interacting(now_ms: i64, last_input_ms: i64) bool {
    return last_input_ms > 0 and now_ms >= last_input_ms and now_ms - last_input_ms < INTERACTION_WINDOW_MS;
}

pub fn playingVideo(now_ms: i64, last_publish_ms: i64, paused: bool) bool {
    return !paused and last_publish_ms > 0 and now_ms >= last_publish_ms and now_ms - last_publish_ms < PLAYING_FRAME_WINDOW_MS;
}

/// Video frame rate from the render worker's publish counter. Sampled on UI
/// frames but measured on worker timestamps/counts, so a capped UI rate can
/// never feed back into a lower estimate.
pub const FpsMeter = struct {
    window_start_ms: i64 = 0,
    window_start_count: u32 = 0,
    fps: f32 = 0,

    pub const WINDOW_MS: i64 = 1000;

    pub fn sample(self: *FpsMeter, now_ms: i64, count: u32) void {
        if (self.window_start_ms == 0 or now_ms < self.window_start_ms) {
            self.window_start_ms = now_ms;
            self.window_start_count = count;
            return;
        }
        const elapsed = now_ms - self.window_start_ms;
        if (elapsed < WINDOW_MS) return;
        const frames = count -% self.window_start_count;
        self.fps = @as(f32, @floatFromInt(frames)) * 1000 / @as(f32, @floatFromInt(elapsed));
        self.window_start_ms = now_ms;
        self.window_start_count = count;
    }
};

// ── tests ──

fn allInputs(buf: []Inputs) usize {
    const bools = [_]bool{ false, true };
    var n: usize = 0;
    for (bools) |mobile| {
        for (bools) |lpm| {
            for ([_]Thermal{ .nominal, .fair, .serious, .critical }) |th| {
                for (bools) |video| {
                    for ([_]f32{ 0, 23.976, 30, 60, 120 }) |fps| {
                        for (bools) |bat| {
                            for (bools) |touch| {
                                buf[n] = .{ .mobile = mobile, .low_power_mode = lpm, .thermal = th, .playing_video = video, .video_fps = fps, .on_battery = bat, .interacting = touch };
                                n += 1;
                            }
                        }
                    }
                }
            }
        }
    }
    return n;
}

test "regression: ProMotion devices never request a 120 Hz UI" {
    var buf: [2 * 2 * 4 * 2 * 5 * 2 * 2]Inputs = undefined;
    const n = allInputs(&buf);
    for (buf[0..n]) |in| {
        const r = evaluate(in).frames;
        if (!in.mobile) {
            try std.testing.expect(r.uncapped());
            continue;
        }
        try std.testing.expect(r.max <= MOBILE_MAX_FPS);
        try std.testing.expect(r.min > 0 and r.min <= r.preferred and r.preferred <= r.max);
    }
}

test "desktop frame pacing stays uncapped and event-driven" {
    const p = evaluate(.{ .playing_video = true, .video_fps = 24, .interacting = true });
    try std.testing.expect(p.frames.uncapped());
    try std.testing.expectEqual(Animation.full, p.animation);
    try std.testing.expectEqual(@as(i32, 16_667), p.min_anim_interval_us);
    try std.testing.expect(p.channel_previews);
}

test "video paces at the content rate, not the display rate" {
    const p = evaluate(.{ .mobile = true, .playing_video = true, .video_fps = 23.976 });
    try std.testing.expectEqual(FrameRange{ .min = 24, .max = 60, .preferred = 24 }, p.frames);
    const pal = evaluate(.{ .mobile = true, .playing_video = true, .video_fps = 25 });
    try std.testing.expectEqual(@as(u8, 25), pal.frames.preferred);
    const unknown = evaluate(.{ .mobile = true, .playing_video = true });
    try std.testing.expectEqual(@as(u8, UNKNOWN_VIDEO_FPS), unknown.frames.preferred);
    // Touching the chrome during playback lifts the UI to 60 without
    // letting the floor drop below the video.
    const touch = evaluate(.{ .mobile = true, .playing_video = true, .video_fps = 24, .interacting = true });
    try std.testing.expectEqual(FrameRange{ .min = 24, .max = 60, .preferred = 60 }, touch.frames);
}

test "regression: 60 fps video under serious thermal pressure is capped to 30" {
    const p = evaluate(.{ .mobile = true, .thermal = .serious, .playing_video = true, .video_fps = 59.94 });
    try std.testing.expectEqual(FrameRange{ .min = 30, .max = 30, .preferred = 30 }, p.frames);
    const crit = evaluate(.{ .mobile = true, .thermal = .critical, .playing_video = true, .video_fps = 24, .interacting = true });
    try std.testing.expect(crit.frames.max <= 30 and crit.frames.min == 24);
}

test "touch runs at 60, idle animation drops to 30, thermal degrades further" {
    try std.testing.expectEqual(@as(u8, 60), evaluate(.{ .mobile = true, .interacting = true }).frames.preferred);
    try std.testing.expectEqual(FrameRange{ .min = 30, .max = 30, .preferred = 30 }, evaluate(.{ .mobile = true }).frames);
    try std.testing.expectEqual(@as(u8, 20), evaluate(.{ .mobile = true, .low_power_mode = true }).frames.preferred);
    try std.testing.expectEqual(@as(u8, 30), evaluate(.{ .mobile = true, .thermal = .serious, .interacting = true }).frames.max);
    try std.testing.expectEqual(@as(u8, 20), evaluate(.{ .mobile = true, .thermal = .critical, .interacting = true }).frames.max);
    try std.testing.expectEqual(@as(u8, 15), evaluate(.{ .mobile = true, .thermal = .critical }).frames.preferred);
}

test "animation level and refresh floor follow power state" {
    try std.testing.expectEqual(@as(i32, 33_333), evaluate(.{ .mobile = true }).min_anim_interval_us);
    const lpm = evaluate(.{ .mobile = true, .low_power_mode = true });
    try std.testing.expectEqual(Animation.reduced, lpm.animation);
    try std.testing.expectEqual(@as(i32, 50_000), lpm.min_anim_interval_us);
    try std.testing.expect(!lpm.reduceMotion());
    try std.testing.expectEqual(Animation.reduced, evaluate(.{ .mobile = true, .thermal = .fair }).animation);
    try std.testing.expectEqual(Animation.full, evaluate(.{ .mobile = true, .on_battery = true }).animation);
    try std.testing.expectEqual(Animation.reduced, evaluate(.{ .on_battery = true }).animation);
    const hot = evaluate(.{ .mobile = true, .thermal = .serious });
    try std.testing.expect(hot.reduceMotion());
    try std.testing.expectEqual(@as(i32, 100_000), hot.min_anim_interval_us);
}

test "Live TV previews: off on phones, low power and thermal pressure" {
    try std.testing.expect(!evaluate(.{ .mobile = true }).channel_previews);
    try std.testing.expect(!evaluate(.{ .low_power_mode = true }).channel_previews);
    try std.testing.expect(!evaluate(.{ .thermal = .serious }).channel_previews);
    try std.testing.expect(evaluate(.{ .thermal = .fair }).channel_previews);
    // Battery keeps previews; live_tv_previews already slows its cadence there.
    try std.testing.expect(evaluate(.{ .on_battery = true }).channel_previews);
}

test "thermal raw values clamp unknown states to critical" {
    try std.testing.expectEqual(Thermal.nominal, Thermal.fromRaw(-1));
    try std.testing.expectEqual(Thermal.nominal, Thermal.fromRaw(0));
    try std.testing.expectEqual(Thermal.fair, Thermal.fromRaw(1));
    try std.testing.expectEqual(Thermal.serious, Thermal.fromRaw(2));
    try std.testing.expectEqual(Thermal.critical, Thermal.fromRaw(3));
    try std.testing.expectEqual(Thermal.critical, Thermal.fromRaw(9));
}

test "interaction and playback windows" {
    try std.testing.expect(!interacting(5000, 0));
    try std.testing.expect(interacting(5000, 4000));
    try std.testing.expect(!interacting(5000, 5000 - INTERACTION_WINDOW_MS));
    try std.testing.expect(!interacting(5000, 6000));
    try std.testing.expect(playingVideo(1000, 900, false));
    try std.testing.expect(!playingVideo(1000, 900, true));
    try std.testing.expect(!playingVideo(1000, 0, false));
    try std.testing.expect(!playingVideo(2000, 1000, false));
}

test "regression: fps meter measures worker publishes, not the capped UI rate" {
    var m: FpsMeter = .{};
    m.sample(1000, 0);
    try std.testing.expectEqual(@as(f32, 0), m.fps);
    // UI sampled at 30 Hz while the worker published 60 frames in a second.
    m.sample(1033, 2);
    m.sample(2000, 60);
    try std.testing.expectApproxEqAbs(@as(f32, 60), m.fps, 0.01);
    // Counter wrap keeps the delta.
    var w: FpsMeter = .{ .window_start_ms = 1, .window_start_count = std.math.maxInt(u32) - 9 };
    w.sample(1001, 14);
    try std.testing.expectApproxEqAbs(@as(f32, 24), w.fps, 0.01);
}

test "videoRate rounds broadcast rates and clamps" {
    try std.testing.expectEqual(@as(u8, 24), videoRate(23.976, 60));
    try std.testing.expectEqual(@as(u8, 30), videoRate(29.97, 60));
    try std.testing.expectEqual(@as(u8, 60), videoRate(119.88, 60));
    try std.testing.expectEqual(@as(u8, 30), videoRate(59.94, 30));
    try std.testing.expectEqual(@as(u8, 10), videoRate(2, 60));
    try std.testing.expectEqual(@as(u8, 30), videoRate(std.math.nan(f32), 60));
}
