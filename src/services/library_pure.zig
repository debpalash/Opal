//! Pure types + decisions for the unified `library_items` read-model.
const std = @import("std");

/// Shared media vocabulary for every producer and presentation. Persistence
/// remains string-compatible, while routing code gets an exhaustive enum.
pub const ContentKind = enum {
    watch,
    movie,
    tv,
    anime,
    podcast,
    audiobook,
    music,
    radio,
    iptv,
    comics,
    novels,
    search,
    other,

    pub fn id(self: ContentKind) []const u8 {
        return @tagName(self);
    }
};

pub fn parseKind(value: []const u8) ContentKind {
    inline for (comptime @import("opal-reflect").fields(ContentKind)) |field| {
        if (std.ascii.eqlIgnoreCase(value, field.name)) return @fromBackingInt(@intCast(field.value));
    }
    return .other;
}

/// A denormalized cross-vertical library row (fixed buffers per Opal convention).
pub const LibraryItem = struct {
    // A local shelf can retrieve an oversized key or link on click without
    // copying kilobytes of paths into every card on every frame.
    overflow_rowid: ?i64 = null,
    overflow_id_hash: u64 = 0,
    kind: [16]u8 = std.mem.zeroes([16]u8),
    kind_len: usize = 0,
    item_id: [128]u8 = std.mem.zeroes([128]u8),
    item_id_len: usize = 0,
    title: [200]u8 = std.mem.zeroes([200]u8),
    title_len: usize = 0,
    poster: [256]u8 = std.mem.zeroes([256]u8),
    poster_len: usize = 0,
    resume_secs: f64 = 0,
    duration_secs: f64 = 0,
    percent: f64 = 0,
    is_favorite: bool = false,
    /// Personal 0..10 rating; -1 means unrated.
    user_rating: f64 = -1,
    next_label: [48]u8 = std.mem.zeroes([48]u8),
    next_label_len: usize = 0,
    deep_link: [512]u8 = std.mem.zeroes([512]u8),
    deep_link_len: usize = 0,
    /// Home-only presentation state. Hiding never deletes source progress.
    home_hidden: bool = false,
    home_pinned: bool = false,
};

/// Percent from resume/duration, clamped to [0,100]. 0 when duration is unknown.
pub fn percentOf(resume_secs: f64, duration_secs: f64) f64 {
    if (!std.math.isFinite(resume_secs) or !std.math.isFinite(duration_secs) or duration_secs <= 0 or resume_secs <= 0) return 0;
    const p = resume_secs / duration_secs * 100.0;
    return std.math.clamp(p, 0, 100);
}

/// Reading adapters store pages/chapters in the clock fields. Only timed media
/// can promise minutes remaining; malformed and unknown clocks have no estimate.
pub fn remainingMinutes(kind: ContentKind, resume_secs: f64, duration_secs: f64) ?u32 {
    switch (kind) {
        .watch, .movie, .tv, .anime, .podcast, .audiobook, .music => {},
        else => return null,
    }
    if (!std.math.isFinite(resume_secs) or !std.math.isFinite(duration_secs) or
        resume_secs < 0 or duration_secs <= resume_secs) return null;
    const minutes = @ceil((duration_secs - resume_secs) / 60);
    if (minutes > std.math.maxInt(u32)) return null;
    return @intFromFloat(minutes);
}

/// The lower edge of the "Continue" band. It exists to keep an accidental
/// few-second play off the rail, NOT to gate on absolute progress — chapter 1
/// of a 100-chapter novel is exactly 1%, and a `> 1.0` floor silently hid every
/// such first chapter. A 2-second touch of a 2-hour film is 0.03%, so a lower
/// floor still filters the case this guard is actually for.
pub const CONTINUE_MIN_PCT: f64 = 0.5;
pub const CONTINUE_MAX_PCT: f64 = 95.0;

/// A row belongs on the "Continue watching" rail when it's meaningfully started
/// but not essentially finished.
pub fn isContinue(percent: f64) bool {
    return percent > CONTINUE_MIN_PCT and percent < CONTINUE_MAX_PCT;
}

test "percentOf + isContinue bands" {
    try std.testing.expectEqual(@as(f64, 50), percentOf(60, 120));
    try std.testing.expectEqual(@as(f64, 0), percentOf(60, 0)); // unknown duration
    try std.testing.expect(isContinue(50));
    try std.testing.expect(!isContinue(0.03)); // a 2s touch of a 2h film
    try std.testing.expect(!isContinue(0.5)); // exactly at the floor — excluded
    // Regression: chapter 1 of a 100-chapter novel is exactly 1%. A `> 1.0`
    // floor hid every first chapter from the Continue rail.
    try std.testing.expect(isContinue(1.0));
    try std.testing.expect(!isContinue(98)); // essentially done
}

test "content kind keeps persisted adapters typed" {
    try std.testing.expectEqual(ContentKind.podcast, parseKind("podcast"));
    try std.testing.expectEqual(ContentKind.iptv, parseKind("IPTV"));
    try std.testing.expectEqual(ContentKind.other, parseKind("future-adapter"));
    try std.testing.expectEqualStrings("audiobook", ContentKind.audiobook.id());
}

test "saved search works reopen through search instead of a media URL" {
    try std.testing.expectEqual(ContentKind.search, parseKind("search"));
}

test "invalid playback clocks never produce invalid library progress" {
    try std.testing.expectEqual(@as(f64, 0), percentOf(std.math.nan(f64), 100));
    try std.testing.expectEqual(@as(f64, 0), percentOf(20, std.math.nan(f64)));
    try std.testing.expectEqual(@as(f64, 0), percentOf(std.math.inf(f64), 100));
    try std.testing.expectEqual(@as(f64, 0), percentOf(20, std.math.inf(f64)));
}

test "remaining time rounds up and never treats reading progress as seconds" {
    try std.testing.expectEqual(@as(?u32, 23), remainingMinutes(.movie, 1230, 2600));
    try std.testing.expectEqual(@as(?u32, 1), remainingMinutes(.podcast, 299, 300));
    try std.testing.expectEqual(@as(?u32, null), remainingMinutes(.comics, 10, 40));
    try std.testing.expectEqual(@as(?u32, null), remainingMinutes(.novels, 10, 40));
    try std.testing.expectEqual(@as(?u32, null), remainingMinutes(.movie, 300, 300));
    try std.testing.expectEqual(@as(?u32, null), remainingMinutes(.movie, 10, std.math.inf(f64)));
}
