//! Pure display decisions for the podcast show page (premium pass): how a
//! stored listening position reads on an episode row, what the hero's primary
//! button says, and the row pitch used by the virtualised list.
const std = @import("std");

/// Listening state of one episode, derived from its stored position.
pub const Progress = struct {
    /// 0..1 share of the episode heard.
    fraction: f32,
    /// Finished: the row dims and drops its progress bar.
    played: bool,
};

/// Finished once ≥95% heard (the app-wide convention, see db.tvGetPosition)
/// or within the last 30 s — outros and ad tails rarely get played out.
pub fn classify(pos_secs: f64, dur_secs: f64) ?Progress {
    if (!std.math.isFinite(pos_secs) or !std.math.isFinite(dur_secs)) return null;
    if (dur_secs <= 0 or pos_secs <= 0) return null;
    const fraction: f32 = @floatCast(std.math.clamp(pos_secs / dur_secs, 0.0, 1.0));
    const played = fraction >= 0.95 or dur_secs - pos_secs <= 30;
    return .{ .fraction = if (played) 1 else fraction, .played = played };
}

/// Hero primary action label: resume when the newest episode is mid-listen.
pub fn heroPlayLabel(latest: ?Progress) []const u8 {
    if (latest) |p| if (!p.played) return "Resume";
    return "Play latest";
}

/// Episode row pitch: two title lines + one meta line + the progress track,
/// with spacing.sm insets, snapped up to the 4px grid (min 64).
pub const progress_track_h: f32 = 3;
pub fn rowHeight(title_line_h: f32, meta_line_h: f32) f32 {
    const raw = 2 * title_line_h + meta_line_h + progress_track_h + 4 + 2 * 8;
    return @max(64, @ceil(raw / 4) * 4);
}

test "classify: no position or bad numbers means no progress" {
    try std.testing.expect(classify(0, 1800) == null);
    try std.testing.expect(classify(120, 0) == null);
    try std.testing.expect(classify(std.math.nan(f64), 1800) == null);
    try std.testing.expect(classify(60, std.math.inf(f64)) == null);
}

test "classify: mid-listen keeps its fraction and is not played" {
    const p = classify(450, 1800).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), p.fraction, 0.001);
    try std.testing.expect(!p.played);
}

test "classify: 95% or the last 30 s counts as played" {
    try std.testing.expect(classify(1710, 1800).?.played);
    try std.testing.expect(classify(1775, 1800).?.played);
    try std.testing.expect(!classify(1700, 1800).?.played);
    try std.testing.expectEqual(@as(f32, 1), classify(1800, 1800).?.fraction);
}

test "heroPlayLabel resumes only an unfinished latest episode" {
    try std.testing.expectEqualStrings("Play latest", heroPlayLabel(null));
    try std.testing.expectEqualStrings("Resume", heroPlayLabel(classify(300, 1800)));
    try std.testing.expectEqualStrings("Play latest", heroPlayLabel(classify(1790, 1800)));
}

test "rowHeight sits on the 4px grid with a 64px floor" {
    try std.testing.expectEqual(@as(f32, 64), rowHeight(10, 10));
    const h = rowHeight(17, 14);
    try std.testing.expectEqual(@as(f32, 0), @mod(h, 4));
    try std.testing.expect(h >= 2 * 17 + 14 + progress_track_h + 4 + 16);
}
