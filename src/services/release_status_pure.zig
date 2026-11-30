//! Where a film is in its release window — coming, in theaters only, or out
//! on digital — from TMDB `/movie/{id}/release_dates`. Pure: JSON + "today"
//! in, a status and a human line out, so the shipped logic is tested.
//!
//! TMDB release types: 1 premiere, 2 limited theatrical, 3 theatrical,
//! 4 digital, 5 physical, 6 TV.
const std = @import("std");

/// Days since 1970-01-01 (proleptic Gregorian). Comparable and addable.
pub const Day = i32;

pub const Dates = struct {
    theatrical: ?Day = null,
    digital: ?Day = null,
};

pub const Status = enum { unknown, upcoming, in_theaters, digital };

/// When no digital date is announced, studios have typically moved films to
/// digital (PVOD) about this long after theatrical release.
pub const typical_digital_window_days: Day = 45;

/// Days from civil (Howard Hinnant's algorithm).
pub fn dayFromCivil(y_in: i32, m: u8, d: u8) Day {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i32 = if (m > 2) @as(i32, m) - 3 else @as(i32, m) + 9;
    const doy = @divFloor(153 * mp + 2, 5) + @as(i32, d) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Civil = struct { y: i32, m: u8, d: u8 };

pub fn civilFromDay(z_in: Day) Civil {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const y = yoe + era * 400 + @as(i32, if (m <= 2) 1 else 0);
    return .{ .y = y, .m = m, .d = d };
}

/// "2026-10-16" or "2026-10-16T00:00:00.000Z" → Day. Null when malformed.
pub fn parseDay(text: []const u8) ?Day {
    if (text.len < 10 or text[4] != '-' or text[7] != '-') return null;
    const y = std.fmt.parseInt(i32, text[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u8, text[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, text[8..10], 10) catch return null;
    if (m < 1 or m > 12 or d < 1 or d > 31) return null;
    return dayFromCivil(y, m, d);
}

fn earliest(a: ?Day, b: Day) Day {
    return if (a) |x| @min(x, b) else b;
}

/// Earliest theatrical (types 2/3) and digital-or-physical (4/5) dates. The
/// `region` entry wins when it has a date of that kind; otherwise the
/// earliest worldwide date is used. Null when the JSON is not a release list.
pub fn parseReleaseDates(gpa: std.mem.Allocator, json: []const u8, region: []const u8) ?Dates {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const results = parsed.value.object.get("results") orelse return null;
    if (results != .array) return null;
    var world: Dates = .{};
    var local: Dates = .{};
    for (results.array.items) |entry| {
        if (entry != .object) continue;
        const iso = if (entry.object.get("iso_3166_1")) |v| (if (v == .string) v.string else "") else "";
        const list = entry.object.get("release_dates") orelse continue;
        if (list != .array) continue;
        for (list.array.items) |rd| {
            if (rd != .object) continue;
            const kind = if (rd.object.get("type")) |v| (if (v == .integer) v.integer else 0) else 0;
            const date_text = if (rd.object.get("release_date")) |v| (if (v == .string) v.string else "") else "";
            const day = parseDay(date_text) orelse continue;
            const target: *Dates = &world;
            switch (kind) {
                2, 3 => target.theatrical = earliest(target.theatrical, day),
                4, 5 => target.digital = earliest(target.digital, day),
                else => continue,
            }
            if (std.ascii.eqlIgnoreCase(iso, region)) switch (kind) {
                2, 3 => local.theatrical = earliest(local.theatrical, day),
                4, 5 => local.digital = earliest(local.digital, day),
                else => {},
            };
        }
    }
    return .{
        .theatrical = local.theatrical orelse world.theatrical,
        .digital = local.digital orelse world.digital,
    };
}

/// Where the film stands today. `fallback_release` (TMDB's primary
/// release_date) covers titles with no release list yet.
pub fn classify(d: Dates, fallback_release: ?Day, today: Day) Status {
    if (d.digital) |dig| if (dig <= today) return .digital;
    const theatrical = d.theatrical orelse fallback_release orelse return .unknown;
    if (theatrical > today) return .upcoming;
    return .in_theaters;
}

/// Announced digital date, or the typical window after theatrical release.
pub fn expectedDigital(d: Dates, fallback_release: ?Day) ?struct { day: Day, estimated: bool } {
    if (d.digital) |dig| return .{ .day = dig, .estimated = false };
    const t = d.theatrical orelse fallback_release orelse return null;
    return .{ .day = t + typical_digital_window_days, .estimated = true };
}

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// "Oct 16, 2026".
pub fn formatDay(buf: []u8, day: Day) []const u8 {
    const c = civilFromDay(day);
    return std.fmt.bufPrint(buf, "{s} {d}, {d}", .{ months[c.m - 1], c.d, c.y }) catch "";
}

/// One human line for the details dialog.
pub fn describe(buf: []u8, status: Status, d: Dates, fallback_release: ?Day) []const u8 {
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    const theatrical = d.theatrical orelse fallback_release;
    const exp = expectedDigital(d, fallback_release);
    return switch (status) {
        .unknown => "Release date not announced yet",
        .digital => std.fmt.bufPrint(buf, "Out on digital since {s}", .{formatDay(&a, d.digital.?)}) catch "",
        .upcoming => if (exp) |e|
            std.fmt.bufPrint(buf, "In theaters {s} · digital {s}{s}", .{ formatDay(&a, theatrical.?), if (e.estimated) "expected around " else "", formatDay(&b, e.day) }) catch ""
        else
            std.fmt.bufPrint(buf, "In theaters {s}", .{formatDay(&a, theatrical.?)}) catch "",
        .in_theaters => if (exp) |e|
            std.fmt.bufPrint(buf, "In theaters since {s} · digital {s}{s}", .{ formatDay(&a, theatrical.?), if (e.estimated) "expected around " else "", formatDay(&b, e.day) }) catch ""
        else
            std.fmt.bufPrint(buf, "In theaters since {s}", .{formatDay(&a, theatrical.?)}) catch "",
    };
}

/// Copies are only expected once the film is out on digital (or physical).
/// Before that, auto-grab is the primary action and searching is optional.
pub fn grabFirst(status: Status) bool {
    return status == .upcoming or status == .in_theaters;
}

test "civil day round-trips and orders" {
    const d = dayFromCivil(2026, 10, 16);
    try std.testing.expectEqual(Civil{ .y = 2026, .m = 10, .d = 16 }, civilFromDay(d));
    try std.testing.expectEqual(@as(Day, 0), dayFromCivil(1970, 1, 1));
    try std.testing.expect(dayFromCivil(2024, 3, 1) - dayFromCivil(2024, 2, 28) == 2); // leap year
    try std.testing.expectEqual(dayFromCivil(2026, 10, 16), parseDay("2026-10-16T00:00:00.000Z").?);
    try std.testing.expect(parseDay("2026-13-01") == null);
}

test "parseReleaseDates prefers the region, falls back worldwide" {
    const json =
        \\{"id":1,"results":[
        \\{"iso_3166_1":"GB","release_dates":[{"type":3,"release_date":"2026-10-09T00:00:00.000Z"},{"type":4,"release_date":"2026-11-20T00:00:00.000Z"}]},
        \\{"iso_3166_1":"US","release_dates":[{"type":1,"release_date":"2026-10-01T00:00:00.000Z"},{"type":3,"release_date":"2026-10-16T00:00:00.000Z"}]}]}
    ;
    const d = parseReleaseDates(std.testing.allocator, json, "US").?;
    try std.testing.expectEqual(dayFromCivil(2026, 10, 16), d.theatrical.?); // US theatrical, not GB's earlier one
    try std.testing.expectEqual(dayFromCivil(2026, 11, 20), d.digital.?); // no US digital → worldwide
    try std.testing.expect(parseReleaseDates(std.testing.allocator, "[]", "US") == null);
}

test "Street Fighter regression: a film in theaters is not 'check availability' noise" {
    const opened = dayFromCivil(2026, 10, 16);
    const d: Dates = .{ .theatrical = opened };
    const today = dayFromCivil(2026, 11, 30);
    try std.testing.expectEqual(Status.in_theaters, classify(d, null, today));
    try std.testing.expect(grabFirst(.in_theaters));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("In theaters since Oct 16, 2026 · digital expected around Nov 30, 2026", describe(&buf, .in_theaters, d, null));
}

test "classify covers upcoming, digital and unknown" {
    const today = dayFromCivil(2026, 11, 30);
    try std.testing.expectEqual(Status.upcoming, classify(.{ .theatrical = today + 10 }, null, today));
    try std.testing.expectEqual(Status.digital, classify(.{ .theatrical = today - 90, .digital = today - 10 }, null, today));
    try std.testing.expectEqual(Status.in_theaters, classify(.{ .digital = today + 5 }, today - 30, today));
    try std.testing.expectEqual(Status.unknown, classify(.{}, null, today));
    try std.testing.expect(!grabFirst(.digital));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Out on digital since Nov 20, 2026", describe(&buf, .digital, .{ .digital = today - 10 }, null));
    try std.testing.expectEqualStrings("In theaters Dec 10, 2026 · digital Jan 15, 2027", describe(&buf, .upcoming, .{ .theatrical = today + 10, .digital = dayFromCivil(2027, 1, 15) }, null));
}
