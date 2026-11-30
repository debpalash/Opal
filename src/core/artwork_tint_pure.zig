//! Ambient tint from cover artwork — the "black opal" colour flash behind a
//! title. Pure: sampled RGBA in, one RGB out, so the shipped logic is tested.
const std = @import("std");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// Saturation-weighted mean of a coarse sample grid. Grey/near-black pixels
/// (letterbox bars, dark backgrounds) barely count, so a poster's dominant
/// hue wins. The result is then pulled into a band that reads as a glow on a
/// near-black page: never muddy, never neon. Null for empty/malformed input.
pub fn ambientTint(rgba: []const u8, w: u32, h: u32) ?Rgb {
    if (w == 0 or h == 0) return null;
    const px: usize = @as(usize, w) * @as(usize, h);
    if (rgba.len < px * 4) return null;
    const steps: u32 = 24;
    var sr: f64 = 0;
    var sg: f64 = 0;
    var sb: f64 = 0;
    var sw: f64 = 0;
    var y: u32 = 0;
    while (y < steps) : (y += 1) {
        var x: u32 = 0;
        while (x < steps) : (x += 1) {
            const sx = (x * w + w / 2) / steps;
            const sy = (y * h + h / 2) / steps;
            const i = (@as(usize, sy) * w + sx) * 4;
            const r: f64 = @floatFromInt(rgba[i]);
            const g: f64 = @floatFromInt(rgba[i + 1]);
            const b: f64 = @floatFromInt(rgba[i + 2]);
            const a: f64 = @as(f64, @floatFromInt(rgba[i + 3])) / 255.0;
            const mx = @max(r, @max(g, b));
            const mn = @min(r, @min(g, b));
            const sat = if (mx <= 0) 0 else (mx - mn) / mx;
            const light = mx / 255.0;
            // Saturated, reasonably lit pixels dominate; a small floor keeps
            // fully grey artwork from dividing by zero.
            const weight = a * (0.04 + sat * sat * light);
            sr += r * weight;
            sg += g * weight;
            sb += b * weight;
            sw += weight;
        }
    }
    if (sw <= 0) return null;
    return normalize(.{ sr / sw, sg / sw, sb / sw });
}

/// Rescale so the brightest channel sits in [150, 210]: dark posters still
/// glow, bright ones do not wash the page out. Hue is preserved.
fn normalize(c: [3]f64) Rgb {
    const mx = @max(c[0], @max(c[1], c[2]));
    if (mx < 1) return .{ .r = 150, .g = 150, .b = 150 };
    const target = std.math.clamp(mx, 150, 210);
    const k = target / mx;
    return .{
        .r = @intFromFloat(@min(255, c[0] * k)),
        .g = @intFromFloat(@min(255, c[1] * k)),
        .b = @intFromFloat(@min(255, c[2] * k)),
    };
}

/// Linear blend a→b by t (0 = a, 1 = b), per channel.
pub fn mix(a: Rgb, b: Rgb, t: f32) Rgb {
    const k = std.math.clamp(t, 0, 1);
    const f = struct {
        fn ch(x: u8, y: u8, kk: f32) u8 {
            const xf: f32 = @floatFromInt(x);
            const yf: f32 = @floatFromInt(y);
            return @intFromFloat(@round(xf + (yf - xf) * kk));
        }
    };
    return .{ .r = f.ch(a.r, b.r, k), .g = f.ch(a.g, b.g, k), .b = f.ch(a.b, b.b, k) };
}

fn solid(buf: []u8, r: u8, g: u8, b: u8) void {
    var i: usize = 0;
    while (i < buf.len) : (i += 4) {
        buf[i] = r;
        buf[i + 1] = g;
        buf[i + 2] = b;
        buf[i + 3] = 255;
    }
}

test "ambientTint keeps a saturated poster's hue" {
    var buf: [16 * 16 * 4]u8 = undefined;
    solid(&buf, 200, 40, 40);
    const t = ambientTint(&buf, 16, 16).?;
    try std.testing.expect(t.r > t.g + 80 and t.r > t.b + 80);
    try std.testing.expect(t.r >= 150 and t.r <= 210);
}

test "ambientTint ignores grey letterbox bars around a coloured centre" {
    var buf: [20 * 20 * 4]u8 = undefined;
    solid(&buf, 20, 20, 20);
    // Coloured block in the middle third only.
    var y: usize = 7;
    while (y < 13) : (y += 1) {
        var x: usize = 0;
        while (x < 20) : (x += 1) {
            const i = (y * 20 + x) * 4;
            buf[i] = 30;
            buf[i + 1] = 90;
            buf[i + 2] = 220;
        }
    }
    const t = ambientTint(&buf, 20, 20).?;
    try std.testing.expect(t.b > t.r + 60 and t.b > t.g);
}

test "ambientTint lifts dark art and rejects malformed input" {
    var buf: [8 * 8 * 4]u8 = undefined;
    solid(&buf, 10, 30, 12);
    const t = ambientTint(&buf, 8, 8).?;
    try std.testing.expect(@max(t.r, @max(t.g, t.b)) >= 150);
    try std.testing.expect(ambientTint(buf[0..10], 8, 8) == null);
    try std.testing.expect(ambientTint(&buf, 0, 8) == null);
}

test "mix blends per channel" {
    const a: Rgb = .{ .r = 0, .g = 100, .b = 200 };
    const b: Rgb = .{ .r = 100, .g = 100, .b = 0 };
    try std.testing.expectEqual(Rgb{ .r = 50, .g = 100, .b = 100 }, mix(a, b, 0.5));
    try std.testing.expectEqual(a, mix(a, b, -1));
}
