//! Episode-card copy and geometry for the anime detail grid (anime.zig
//! renderEpisodeGrid). One title, ONE meta line with a single separator style;
//! "Up next" is not here — it rides the artwork as the only accent.
const std = @import("std");

pub const Meta = struct {
    /// Episode number as listed ("3", "12.5").
    number: []const u8,
    /// Prefix "E3" — off when the title already reads "Episode 3".
    show_number: bool = true,
    filler: bool = false,
    watched: bool = false,
    /// Air date as provided ("2026-10-01"); empty when unknown.
    aired: []const u8 = "",
    /// Jikan episode score (1–5); 0 = unrated, omitted.
    score: f32 = 0,
};

pub const SEP = " · ";

/// "E3 · Filler · Watched · 2026-10-01 · Rated 4.5" — empty parts skipped, one
/// separator throughout. Truncates cleanly (never mid-part) when `buf` is small.
pub fn metaLine(m: Meta, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var parts: usize = 0;
    var score_buf: [24]u8 = undefined;
    var num_buf: [24]u8 = undefined;
    const items = [_][]const u8{
        if (m.show_number and m.number.len > 0) (std.fmt.bufPrint(&num_buf, "E{s}", .{m.number}) catch "") else "",
        if (m.filler) "Filler" else "",
        if (m.watched) "Watched" else "",
        m.aired,
        if (m.score > 0 and std.math.isFinite(m.score)) (std.fmt.bufPrint(&score_buf, "Rated {d:.1}", .{m.score}) catch "") else "",
    };
    for (items) |part| {
        if (part.len == 0) continue;
        const before = w.end;
        if (parts > 0) w.writeAll(SEP) catch {
            w.end = before;
            break;
        };
        w.writeAll(part) catch {
            w.end = before;
            break;
        };
        parts += 1;
    }
    return w.buffered();
}

/// Card width for `columns` cards across `available`, each with `margin` on
/// both sides (so neighbours sit 2×margin apart). Never below 1.
pub fn cardWidth(available: f32, columns: usize, margin: f32) f32 {
    const n: f32 = @floatFromInt(@max(1, columns));
    return @max(1, (available - n * 2 * margin) / n);
}

test "episode meta uses one separator and skips empty parts" {
    var b: [96]u8 = undefined;
    try std.testing.expectEqualStrings("E3 · Watched · 2026-10-01 · Rated 4.5", metaLine(.{ .number = "3", .watched = true, .aired = "2026-10-01", .score = 4.5 }, &b));
    try std.testing.expectEqualStrings("E5 · Filler", metaLine(.{ .number = "5", .filler = true }, &b));
    try std.testing.expectEqualStrings("2026-10-01", metaLine(.{ .number = "1", .show_number = false, .aired = "2026-10-01" }, &b));
    try std.testing.expectEqualStrings("", metaLine(.{ .number = "1", .show_number = false }, &b));
}

test "regression: rated meta no longer mixes a double space with the dot separator" {
    var b: [96]u8 = undefined;
    const s = metaLine(.{ .number = "2", .show_number = false, .watched = true, .aired = "2026-10-01", .score = 4.5 }, &b);
    try std.testing.expect(std.mem.indexOf(u8, s, "  ") == null);
    try std.testing.expectEqualStrings("Watched · 2026-10-01 · Rated 4.5", s);
}

test "episode meta truncates at a part boundary when the buffer is short" {
    var b: [12]u8 = undefined;
    try std.testing.expectEqualStrings("E3 · Filler", metaLine(.{ .number = "3", .filler = true, .aired = "2026-10-01" }, &b));
}

test "episode card width leaves 2x margin between neighbours" {
    try std.testing.expectApproxEqAbs(@as(f32, 288), cardWidth(900, 3, 6), 0.01);
    try std.testing.expectEqual(@as(f32, 1), cardWidth(4, 2, 6));
    try std.testing.expectApproxEqAbs(@as(f32, 888), cardWidth(900, 0, 6), 0.01);
}
