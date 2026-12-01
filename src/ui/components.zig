const std = @import("std");
const i18n = @import("../core/i18n.zig");
const builtin = @import("builtin");
const dvui = @import("dvui");
const icons = @import("icons");
const theme = @import("theme.zig");
const poster = @import("../core/poster.zig");

// Local shim — colors are runtime (read theme.colors per-frame); spacing/radii/fonts are comptime.

const tk = struct {
    // ── colors (runtime — read fresh each frame from active theme) ──
    pub inline fn bg_deep() dvui.Color {
        return theme.colors.bg_deep;
    }
    pub inline fn bg_surface() dvui.Color {
        return theme.colors.bg_surface;
    }
    pub inline fn bg_elevated() dvui.Color {
        return theme.colors.bg_elevated;
    }
    pub inline fn bg_hover() dvui.Color {
        return theme.colors.bg_hover;
    }
    pub inline fn bg_pressed() dvui.Color {
        return theme.colors.bg_pressed;
    }
    pub inline fn bg_selected() dvui.Color {
        return theme.colors.bg_selected;
    }
    pub inline fn bg_muted() dvui.Color {
        return theme.colors.bg_app;
    }
    pub inline fn text_primary() dvui.Color {
        return theme.colors.text_primary;
    }
    pub inline fn text_secondary() dvui.Color {
        return theme.colors.text_secondary;
    }
    pub inline fn text_tertiary() dvui.Color {
        return theme.colors.text_tertiary;
    }
    pub inline fn text_on_accent() dvui.Color {
        return theme.colors.text_on_accent;
    }
    pub inline fn accent_primary() dvui.Color {
        return theme.colors.accent;
    }
    pub inline fn accent_dim() dvui.Color {
        return theme.colors.accent_dim;
    }
    pub inline fn accent_hover() dvui.Color {
        return theme.colors.accent_hover;
    }
    pub inline fn accent_pressed() dvui.Color {
        return theme.colors.accent_pressed;
    }
    pub inline fn semantic_success() dvui.Color {
        return theme.colors.success;
    }
    pub inline fn semantic_warn() dvui.Color {
        return theme.colors.warning;
    }
    pub inline fn semantic_error() dvui.Color {
        return theme.colors.danger;
    }
    pub inline fn border_subtle() dvui.Color {
        return theme.colors.border_subtle;
    }
    pub inline fn border_strong() dvui.Color {
        return theme.colors.border_strong;
    }

    // ── spacing (pixels) ──
    pub const sp_xs: f32 = theme.spacing.xs;
    pub const sp_sm: f32 = theme.spacing.sm;
    pub const sp_md: f32 = theme.spacing.md;
    pub const sp_lg: f32 = theme.spacing.lg;
    pub const sp_xl: f32 = theme.spacing.xl;
    pub const sp_xxl: f32 = theme.spacing.xxl;

    // ── radii (dvui.Rect-typed for corner_radius slots) ──
    pub const rad_xs = dvui.CornerRect.all(theme.radius.xs);
    pub const rad_sm = dvui.CornerRect.all(theme.radius.sm);
    pub const rad_md = dvui.CornerRect.all(theme.radius.md);
    pub const rad_lg = dvui.CornerRect.all(theme.radius.lg);
    pub const rad_pill = dvui.CornerRect.all(theme.radius.pill);

    // ── font sizes ──
    pub const fs_micro: f32 = theme.font_size.micro;
    pub const fs_small: f32 = theme.font_size.small;
    pub const fs_body: f32 = theme.font_size.body;
    pub const fs_subtitle: f32 = theme.font_size.subtitle;
    pub const fs_title: f32 = theme.font_size.title;
    pub const fs_display: f32 = theme.font_size.display;
};

fn fontAt(size: f32) dvui.Font {
    var f = dvui.themeGet().font_body;
    f.size = size;
    return f;
}

// ══════════════════════════════════════════════════════════════════════
// Per-frame reset
// ══════════════════════════════════════════════════════════════════════

var cover_skeleton_timer_armed: bool = false;
var skeleton_count_for_test: usize = 0;
pub fn skeletonStateForTest() struct { count: usize, animated: bool } {
    if (!@import("builtin").is_test) @compileError("Skeleton observation is test-only");
    return .{ .count = skeleton_count_for_test, .animated = cover_skeleton_timer_armed };
}
var worker_poll_timer_armed: bool = false;
var waiting_timer_armed: bool = false;
var waiting_interval_us: i32 = 0;

/// Reset the call-order sequence counters used for id_extra by
/// sectionHeader/divider/statusPill. MUST be called once at the top of every
/// frame (main.zig appFrame). Without the reset the counters grow forever, so
/// every one of these widgets gets a brand-new dvui id each frame — and dvui
/// calls refresh() unconditionally for first-frame ids (WidgetData
/// minSizeSetAndRefresh), forcing a full-rate repaint whenever Settings, the
/// drawer, or any status pill was visible. That silently defeated the phase-1
/// gated render loop. With a per-frame reset the ids are stable across frames
/// (call order) while staying unique within a frame.
pub fn beginFrame() void {
    sectionheader_seq = 0;
    divider_seq = 0;
    statuspill_seq = 0;
    cover_skeleton_timer_armed = false;
    if (@import("builtin").is_test) skeleton_count_for_test = 0;
    worker_poll_timer_armed = false;
    waiting_timer_armed = false;
}

/// Repaint a worker-backed status at a bounded rate. Calling `dvui.refresh`
/// directly from render code creates an unbounded full-window redraw loop for
/// the entire duration of a download or scan.
pub fn pollRefresh(interval_us: i32) void {
    if (worker_poll_timer_armed) return;
    worker_poll_timer_armed = true;
    const timer_id = dvui.Id.extendId(null, @src(), 0);
    if (dvui.timerDoneOrNone(timer_id)) dvui.timer(timer_id, @max(interval_us, 1));
}

/// Drive an animated "waiting" surface (spinner, progress, finding-stream) at a
/// bounded rate. `dvui.refresh` on its own re-renders the whole app as fast as
/// the CPU allows for as long as the state stays active — on a fast machine that
/// is far past the display refresh and it starves the playback threads it shares
/// the process with. 33 ms (30 Hz) is indistinguishable for a spinner.
pub fn animatedRefresh(interval_us: i32) void {
    // The power policy floors the rate (30 Hz on phones, slower on Low Power
    // Mode / thermal pressure) so no caller can pin a hot device at 60 Hz.
    const want = @max(interval_us, @import("../core/power.zig").minAnimIntervalUs(), 1);
    // One shared timer: the fastest request of the frame wins, so a slow
    // background poll drawn first cannot starve a spinner drawn later.
    if (waiting_timer_armed and want >= waiting_interval_us) return;
    waiting_timer_armed = true;
    waiting_interval_us = want;
    const timer_id = dvui.Id.extendId(null, @src(), 0);
    const left = dvui.timerGet(timer_id);
    if (left == null or left.? <= 0 or left.? > want) dvui.timer(timer_id, want);
}

/// Animated cover placeholder shared by every browse surface. One timer drives
/// all visible cards, keeping large grids smooth without one timer per tile.
pub fn coverSkeleton(src: std.builtin.SourceLocation, id_extra: usize, radius: f32) void {
    if (@import("builtin").is_test) skeleton_count_for_test += 1;
    const now_ms: i64 = @intCast(@divFloor(dvui.frameTimeNS(), std.time.ns_per_ms));
    const power = @import("../core/power.zig");
    const motion = @import("theme_pure.zig").skeletonMotion(now_ms, @import("../core/state.zig").app.reduce_motion or power.reduceMotion());

    if (motion.animate and !cover_skeleton_timer_armed) {
        cover_skeleton_timer_armed = true;
        const timer_id = dvui.Id.extendId(null, @src(), 0);
        if (dvui.timerDoneOrNone(timer_id)) dvui.timer(timer_id, @max(40_000, power.minAnimIntervalUs()));
    }

    var stack = dvui.overlay(src, .{ .id_extra = id_extra, .expand = .both });
    defer stack.deinit();

    var base = dvui.box(@src(), .{}, .{
        .id_extra = id_extra,
        .expand = .both,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(mixColor(theme.colors.bg_elevated, theme.colors.bg_hover, 0.18 + motion.glow * 0.18)),
        .corners = dvui.CornerRect.all(radius),
    });
    base.deinit();

    var shine = theme.colors.text_secondary;
    shine.a = 24;
    var band = dvui.box(@src(), .{}, .{
        .id_extra = id_extra,
        .expand = .vertical,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(shine),
        .corners = dvui.CornerRect.all(radius),
        .min_size_content = .{ .w = 34, .h = 1 },
        .max_size_content = .{ .w = 34, .h = std.math.floatMax(f32) },
        .gravity_x = motion.phase,
    });
    band.deinit();
}

/// Reusable lazy cover state for browse providers that keep metadata separate
/// from UI textures. The URL is copied by poster.fetchAsync before its worker
/// starts, so callers may build it in a stack buffer.
pub const CoverSlot = struct {
    pixels: ?[]u8 = null,
    tex: ?dvui.Texture = null,
    w: u32 = 0,
    h: u32 = 0,
    fetching: bool = false,
    attempted: bool = false,
    failed: bool = false,
    url_hash: u64 = 0,
    desired_url_hash: u64 = 0,
    /// Ambient tint sampled from the decoded pixels before upload (see
    /// ambientFill); null until the art decodes.
    tint: ?artwork_tint.Rgb = null,

    pub fn reset(self: *CoverSlot) void {
        if (self.fetching) return;
        poster.deinitPoster(&self.pixels, &self.tex);
        self.tint = null;
        self.w = 0;
        self.h = 0;
        self.attempted = false;
        self.failed = false;
        self.url_hash = 0;
    }
};

pub fn syncCoverSlot(slot: *CoverSlot, key: []const u8) void {
    const hash = if (key.len > 0) std.hash.Fnv1a_64.hash(key) else 0;
    slot.desired_url_hash = hash;
    if (slot.url_hash != hash and !slot.fetching) {
        slot.reset();
        slot.url_hash = hash;
    }
}

pub fn pollCoverSlot(slot: *CoverSlot) void {
    if (slot.url_hash != slot.desired_url_hash) {
        if (slot.fetching) return;
        const desired = slot.desired_url_hash;
        slot.reset();
        slot.url_hash = desired;
    }
    if (slot.tint == null and slot.tex == null) if (slot.pixels) |px| {
        if (px.len == @as(usize, slot.w) * slot.h * 4) slot.tint = artwork_tint.ambientTint(px, slot.w, slot.h);
    };
    _ = poster.uploadIfReady(&slot.pixels, slot.w, slot.h, &slot.tex);
    if (slot.fetching) {
        slot.attempted = true;
    } else if (slot.attempted and slot.pixels == null and slot.tex == null) {
        slot.failed = true;
    }
}

pub fn renderCoverSlot(src: std.builtin.SourceLocation, id_extra: usize, slot: *CoverSlot, expects_art: bool, fallback_icon: []const u8, radius: f32) void {
    if (slot.url_hash == slot.desired_url_hash) if (slot.tex) |tex| {
        _ = dvui.image(src, .{ .source = .{ .texture = tex } }, .{
            .id_extra = id_extra,
            .expand = .both,
            .corners = dvui.CornerRect.all(radius),
        });
        return;
    };
    if (expects_art and (!slot.failed or slot.url_hash != slot.desired_url_hash)) {
        coverSkeleton(src, id_extra, radius);
        return;
    }
    _ = dvui.icon(src, "cover-fallback", fallback_icon, .{}, .{
        .id_extra = id_extra,
        .color_text = @import("color_compat.zig").wrap(theme.colors.accent_dim),
        .min_size_content = theme.iconSize(.lg),
        .max_size_content = dvui.Options.MaxSize.size(theme.iconSize(.lg)),
        .gravity_x = 0.5,
        .gravity_y = 0.5,
    });
}

/// Fixed gallery geometry with a centered crop; real covers keep their aspect
/// ratio instead of being stretched to match a different content format.
pub fn galleryCoverArt(src: std.builtin.SourceLocation, id: usize, slot: *CoverSlot, url: []const u8, fallback: []const u8, radius: f32, width: f32, height: f32) void {
    syncCoverSlot(slot, url);
    pollCoverSlot(slot);
    if (@import("search_gallery_pure.zig").shouldFetchCover(url.len > 0, slot.failed, slot.fetching, slot.pixels != null, slot.tex != null)) {
        poster.fetchAsync(url, &slot.pixels, &slot.w, &slot.h, &slot.fetching);
        if (slot.fetching) slot.attempted = true;
    }
    if (slot.url_hash == slot.desired_url_hash) if (slot.tex) |tex| {
        const crop = @import("search_gallery_pure.zig").coverCrop(.{ .w = @floatFromInt(slot.w), .h = @floatFromInt(slot.h) }, .{ .w = width, .h = height });
        _ = dvui.image(src, .{ .source = .{ .texture = tex }, .uv = .{ .x = crop.x, .y = crop.y, .w = crop.w, .h = crop.h } }, .{ .id_extra = id, .min_size_content = .{ .w = width, .h = height }, .max_size_content = .{ .w = width, .h = height }, .corners = dvui.CornerRect.all(radius) });
        return;
    };
    // Skeleton and fallback icon fill their parent: give them the cover's
    // exact box, or a summary row's icon floats to the middle of the row.
    var frame = dvui.box(src, .{}, .{
        .id_extra = id +% 0x5eed,
        .min_size_content = .{ .w = width, .h = height },
        .max_size_content = .{ .w = width, .h = height },
        .background = true,
        .color_fill = .{ .color = theme.colors.bg_elevated },
        .corners = dvui.CornerRect.all(radius),
        .gravity_y = 0.5,
    });
    defer frame.deinit();
    renderCoverSlot(src, id, slot, url.len > 0, fallback, radius);
}

/// Fill the current parent with a fetched cover, an animated loading skeleton,
/// or a quiet fallback icon. This keeps image lifecycle and failure latching
/// identical across secondary browse pages.
pub fn coverArt(src: std.builtin.SourceLocation, id_extra: usize, slot: *CoverSlot, url: []const u8, fallback_icon: []const u8, radius: f32) void {
    syncCoverSlot(slot, url);
    pollCoverSlot(slot);

    if (@import("search_gallery_pure.zig").shouldFetchCover(url.len > 0, slot.failed, slot.fetching, slot.pixels != null, slot.tex != null)) {
        poster.fetchAsync(url, &slot.pixels, &slot.w, &slot.h, &slot.fetching);
        if (slot.fetching) slot.attempted = true;
    }
    renderCoverSlot(src, id_extra, slot, url.len > 0, fallback_icon, radius);
}

/// A responsive gallery can use the same placeholder geometry as its real
/// cards while the first page is loading, avoiding a full-page layout jump.
pub fn coverSkeletonGrid(src: std.builtin.SourceLocation, id_base: usize, cols: usize, card_w: f32, poster_h: f32, footer_h: f32, rows: usize) void {
    var r: usize = 0;
    while (r < rows) : (r += 1) {
        var row = dvui.box(src, .{ .dir = .horizontal }, .{ .id_extra = id_base + r * 100, .expand = .horizontal });
        defer row.deinit();
        var col: usize = 0;
        while (col < cols) : (col += 1) {
            const id = id_base + r * 100 + col + 1;
            var card = dvui.box(src, .{ .dir = .vertical }, .{
                .id_extra = id,
                .min_size_content = .{ .w = card_w, .h = poster_h + footer_h },
                .max_size_content = .{ .w = card_w, .h = poster_h + footer_h },
                .margin = dvui.Rect.all(theme.spacing.xs),
            });
            defer card.deinit();
            var image = dvui.box(src, .{}, .{
                .id_extra = id + 20,
                .min_size_content = .{ .w = card_w, .h = poster_h },
                .max_size_content = .{ .w = card_w, .h = poster_h },
            });
            coverSkeleton(src, id + 21, theme.radius.md);
            image.deinit();
            var title = dvui.box(src, .{}, .{
                .id_extra = id + 40,
                .background = true,
                .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
                .corners = dvui.CornerRect.all(theme.radius.pill),
                .min_size_content = .{ .w = card_w * 0.72, .h = 8 },
                .max_size_content = .{ .w = card_w * 0.72, .h = 8 },
                .margin = .{ .x = 5, .y = 7, .w = 0, .h = 0 },
            });
            title.deinit();
        }
    }
}

fn mixColor(a: dvui.Color, b: dvui.Color, t: f32) dvui.Color {
    const mix = @import("theme_pure.zig").mixChannel;
    return .{ .r = mix(a.r, b.r, t), .g = mix(a.g, b.g, t), .b = mix(a.b, b.b, t), .a = mix(a.a, b.a, t) };
}

/// Resting / hovered / held fill for a hand-built interactive box. dvui's
/// `color_fill_hover` / `color_fill_press` are read by ButtonWidget only, so
/// plain boxes (rows, segments, chips) resolve their state here after
/// `dvui.clicked` has reported hover, then repaint with drawBackground().
fn stateFill(rest: dvui.Color, hovered: bool, pressed: bool) dvui.Color {
    if (pressed) return tk.bg_pressed();
    if (hovered) return tk.bg_hover();
    return rest;
}

// ══════════════════════════════════════════════════════════════════════
// Tooltip helper — uses dvui.tooltip / FloatingTooltipWidget
// ══════════════════════════════════════════════════════════════════════
// Usage: var wd: dvui.WidgetData = undefined;
//        if (dvui.buttonIcon(@src(), "lbl", ic, .{}, .{}, .{ .data_out = &wd, ... })) { ... }
//        tip(@src(), wd, "Full description");
pub fn tip(src: std.builtin.SourceLocation, wd: dvui.WidgetData, text: []const u8) void {
    tipId(src, wd, text, 0);
}

/// Same as `tip`, but takes an explicit `id_extra` so callers that emit many
/// tooltips from one source location under one parent (e.g. the drawer rail's
/// tab/bottom-icon helpers) can give each tooltip a distinct, collision-free
/// id. Without this they all hash to the same FloatingTooltip id and dvui logs
/// "duplicate widget id" every frame a tooltip is shown.
pub fn tipId(src: std.builtin.SourceLocation, wd: dvui.WidgetData, text: []const u8, id_extra: usize) void {
    if (comptime @import("../core/platform_pure.zig").mobile) return; // Touch has no hover cursor.
    // FloatingTooltipWidget derives its widget id from the source location
    // alone — it builds its WidgetData from a fixed Options and ignores any
    // caller-supplied .id_extra. So a tooltip that reuses its owner widget's
    // @src() (as iconButton() does: buttonIcon(src) then tip(src)) hashes to
    // the *same* id as that widget under the same parent, and dvui logs
    // "duplicate widget id ... FloatingTooltip" on every frame the tooltip is
    // shown. Offset the column to give the tooltip a distinct, collision-free
    // id without disturbing the owner widget's id; fold in id_extra so repeated
    // calls from one source location stay distinct.
    var tip_src = src;
    tip_src.column +%= 0x1000 +% @as(u32, @truncate(id_extra));
    dvui.tooltip(tip_src, .{ .active_rect = wd.borderRectScale().r }, "{s}", .{text}, .{
        .color_fill = @import("color_compat.zig").wrap(tk.bg_elevated()),
        .color_text = @import("color_compat.zig").wrap(tk.text_primary()),
        .color_border = @import("color_compat.zig").wrap(tk.border_subtle()),
        .border = dvui.Rect.all(1),
        .corners = tk.rad_md,
        .padding = .{ .x = 8, .y = 5, .w = 8, .h = 5 },
        .box_shadow = theme.elevation.md(),
    });
}

// ══════════════════════════════════════════════════════════════════════
// Legacy primitives (preserved — live callers only)
// ══════════════════════════════════════════════════════════════════════

pub fn ProgressBar(src: std.builtin.SourceLocation, fraction: f32, label: []const u8, id_extra: usize) void {
    var container = dvui.box(src, .{ .dir = .vertical }, .{ .id_extra = id_extra, .expand = .horizontal, .margin = .{ .x = 0, .y = 4, .w = 0, .h = 4 } });
    defer container.deinit();

    if (label.len > 0) {
        _ = dvui.label(@src(), "{s}", .{label}, .{ .id_extra = id_extra, .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary) });
    }

    // Read-only display. This was a dvui.slider, which captured drags and
    // showed press affordances on a value the user can't actually edit —
    // dvui.progress is the passive equivalent.
    dvui.progress(@src(), .{ .percent = std.math.clamp(fraction, 0.0, 1.0), .color = theme.colors.accent }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .min_size_content = .{ .w = 10, .h = 8 },
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .corners = tk.rad_pill,
    });
}

// ══════════════════════════════════════════════════════════════════════
// Canonical shared widget library (v2 — drawer & settings)
// ══════════════════════════════════════════════════════════════════════

/// Convert an ASCII label to uppercase into a stack-local 96-byte buffer.
/// Falls back to the original slice when over budget (never allocates).
fn upperBuf(buf: *[96]u8, label: []const u8) []const u8 {
    if (label.len > buf.len) return label;
    var i: usize = 0;
    while (i < label.len) : (i += 1) {
        buf[i] = std.ascii.toUpper(label[i]);
    }
    return buf[0..label.len];
}

/// Uppercase tracked-out heading inside a panel.
/// Color: text_tertiary, font_size.small.
/// Padding: spacing.lg above, spacing.sm below.
//
// Like divider() below, every sectionHeader() call shares THIS function's
// @src(), so two headers under the same parent hash to the same widget id and
// dvui flags the collision (red box). A monotonic sequence number as id_extra
// keeps each call's box + label unique within a frame.
var sectionheader_seq: usize = 0;
pub fn sectionHeader(label: []const u8) void {
    sectionheader_seq +%= 1;
    var pad_box = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = sectionheader_seq,
        .expand = .horizontal,
        .margin = .{ .x = 0, .y = tk.sp_md, .w = 0, .h = tk.sp_xs },
    });
    defer pad_box.deinit();

    var upper_buf: [96]u8 = undefined;
    const upper = upperBuf(&upper_buf, label);

    _ = dvui.label(@src(), "{s}", .{upper}, .{
        .id_extra = sectionheader_seq,
        .color_text = @import("color_compat.zig").wrap(tk.text_tertiary()),
        .font = fontAt(tk.fs_small).withWeight(.bold),
    });
}

/// 1px horizontal rule. Color: border_subtle.
/// Vertical margin: spacing.sm above and below.
// Every divider() call shares THIS function's @src(), so two dividers under the
// same parent would hash to the same widget id and dvui flags the collision by
// drawing a red box (the "empty red boxes" seen in Settings). A monotonic
// sequence number as id_extra keeps each call's id unique within a frame.
var divider_seq: usize = 0;
pub fn divider() void {
    divider_seq +%= 1;
    var d = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = divider_seq,
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(tk.border_subtle()),
        .min_size_content = .{ .w = 0, .h = 1 },
        .max_size_content = .{ .w = std.math.floatMax(f32), .h = 1 },
        .margin = .{ .x = 0, .y = tk.sp_sm, .w = 0, .h = tk.sp_sm },
    });
    d.deinit();
}

/// Row with label on left, optional hint below, toggle switch on right.
/// Whole row clickable; hover state lifts the background; the row takes a tab
/// stop so keyboard users can reach and flip it (Enter/Space).
/// Toggle: pill, accent_primary when on, bg_elevated when off, with a knob
/// that slides between the ends on theme.motion.fast.
pub const ToggleBounds = struct { row: dvui.Rect.Physical, pill: dvui.Rect.Physical };
var native_toggle_bounds: [64]ToggleBounds = undefined;
var native_toggle_count: usize = 0;
pub fn clearToggleBoundsForTest() void {
    if (!builtin.is_test) @compileError("Native toggle bounds are test-only");
    native_toggle_count = 0;
}
pub fn toggleBoundsForTest() []const ToggleBounds {
    if (!builtin.is_test) @compileError("Native toggle bounds are test-only");
    return native_toggle_bounds[0..native_toggle_count];
}
pub fn toggleRow(
    src: std.builtin.SourceLocation,
    label: []const u8,
    hint: ?[]const u8,
    value: *bool,
) void {
    toggleRowStyle(src, label, hint, value, false);
}
pub fn compactToggle(src: std.builtin.SourceLocation, label: []const u8, value: *bool) void {
    toggleRowStyle(src, label, null, value, true);
}
fn toggleRowStyle(src: std.builtin.SourceLocation, label: []const u8, hint: ?[]const u8, value: *bool, compact: bool) void {
    var hovered: bool = false;

    var row = dvui.box(src, .{ .dir = .horizontal }, .{
        .expand = if (compact) .none else .horizontal,
        .gravity_y = if (compact) 0.5 else 0,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(tk.bg_surface()),
        .corners = tk.rad_sm,
        .padding = if (compact) dvui.Rect.all(4) else .{ .x = tk.sp_md, .y = tk.sp_sm, .w = tk.sp_md, .h = tk.sp_sm },
        .margin = .{ .x = 0, .y = 1, .w = 0, .h = 1 },
    });

    // Keyboard access: give the row a tab stop and flip on Enter/Space.
    const rid = row.data().id;
    dvui.tabIndexSet(rid, null, null);
    const row_focused = dvui.focusedWidgetId() == rid;
    if (row_focused) {
        for (dvui.events()) |*e| {
            if (e.handled) continue;
            if (e.evt == .key and e.evt.key.action == .down and e.evt.key.matchBind("activate")) {
                e.handle(@src(), row.data());
                value.* = !value.*;
            }
        }
    }

    // Toggle on click anywhere in the row.
    if (dvui.clicked(row.data(), .{ .hovered = &hovered })) {
        value.* = !value.*;
        if (builtin.mode == .debug) {
            std.debug.print("[components.toggleRow] '{s}' -> {}\n", .{ label, value.* });
        }
    }
    // Hover lift. dvui.box() draws the background at creation, BEFORE hover is
    // known (Options.color_fill_hover is button-only — plain boxes never read
    // it), so the old `if (hovered)` ternary at init could never render. Mutate
    // the stored options now that hover IS known and repaint over the base fill.
    row.data().options.color_fill = @import("color_compat.zig").wrap(stateFill(tk.bg_surface(), hovered, dvui.captured(rid)));
    row.drawBackground();
    if (row_focused) row.data().focusBorder();

    // Left: label + optional hint stacked vertically.
    {
        var text_col = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = if (compact) .none else .horizontal,
            // Long help text must not publish an intrinsic minimum that
            // pushes the independent switch outside the available row.
            .max_size_content = .{ .w = if (compact) std.math.floatMax(f32) else 0, .h = std.math.floatMax(f32) },
            .margin = .{ .w = tk.sp_md },
            .gravity_y = 0.5,
        });
        defer text_col.deinit();

        _ = dvui.label(@src(), "{s}", .{label}, .{
            .expand = .horizontal,
            .color_text = @import("color_compat.zig").wrap(tk.text_primary()),
            .font = fontAt(tk.fs_body),
        });
        if (hint) |h| {
            if (h.len > 0) {
                var help = dvui.textLayout(@src(), .{ .break_lines = true }, .{
                    .expand = .horizontal,
                    .background = false,
                    .color_text = @import("color_compat.zig").wrap(tk.text_tertiary()),
                    .font = fontAt(tk.fs_small),
                    .margin = .{ .x = 0, .y = 2, .w = 0, .h = 0 },
                });
                help.addText(h, .{});
                help.deinit();
            }
        }
    }

    // Right: pill toggle. The knob's position (and the pill's fill) animate
    // between the two ends over theme.motion.fast; dvui keyed animations force
    // repaints while running, so the slide plays out even under the gated
    // frame loop.
    {
        const pill_w: f32 = 36;
        const pill_h: f32 = 20;
        const knob: f32 = 14;
        var pill = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_y = 0.5,
            .background = true,
            // Fill alone signals state — accent when on, bg_elevated when off.
            // No border (calm: avoid the extra hairline ring around the pill).
            .color_fill = @import("color_compat.zig").wrap(if (value.*) tk.accent_primary() else tk.bg_elevated()),
            .corners = tk.rad_pill,
            .min_size_content = .{ .w = pill_w, .h = pill_h },
            .max_size_content = .{ .w = pill_w, .h = pill_h },
            .padding = .{ .x = 3, .y = 3, .w = 3, .h = 3 },
        });
        defer pill.deinit();
        if (builtin.is_test and native_toggle_count < native_toggle_bounds.len) {
            native_toggle_bounds[native_toggle_count] = .{ .row = row.data().borderRectScale().r, .pill = pill.data().borderRectScale().r };
            native_toggle_count += 1;
        }

        // Kick a slide animation whenever the value changed since last frame;
        // if a slide is still in flight, start from its current position.
        const pid = pill.data().id;
        const target: f32 = if (value.*) 1.0 else 0.0;
        const prev_target = dvui.dataGet(null, pid, "_on", f32) orelse target;
        if (prev_target != target) {
            const from = if (dvui.animationGet(pid, "knob")) |a| std.math.clamp(a.value(), 0.0, 1.0) else prev_target;
            dvui.animation(pid, "knob", .{
                .start_val = from,
                .end_val = target,
                .end_time = theme.motionDuration(theme.motion.fast),
                .easing = theme.motion.move,
            });
        }
        dvui.dataSet(null, pid, "_on", target);
        const frac: f32 = if (dvui.animationGet(pid, "knob")) |a| std.math.clamp(a.value(), 0.0, 1.0) else target;

        // Crossfade the pill fill along the same curve (overdraws the baked
        // end-state fill from init — children render after, so this is safe).
        pill.data().options.color_fill = @import("color_compat.zig").wrap(tk.bg_elevated().lerp(tk.accent_primary(), frac));
        pill.drawBackground();

        var knob_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(if (frac > 0.5) tk.text_on_accent() else tk.text_primary()),
            .corners = tk.rad_pill,
            .box_shadow = theme.elevation.sm(),
            .min_size_content = .{ .w = knob, .h = knob },
            .max_size_content = .{ .w = knob, .h = knob },
            .gravity_x = frac,
            .gravity_y = 0.5,
        });
        knob_box.deinit();
    }

    row.deinit();
}

/// Minimal segmented control — replaces saturated filled-pill single-selects.
/// A single bg_surface container (rad_sm, no border) holds N segments laid out
/// horizontally. The active segment carries a quiet bg_elevated fill +
/// text_primary; inactive segments are transparent + text_secondary. No
/// per-segment border, no accent fill (calm). Returns the index the user
/// clicked this frame, or null when nothing was clicked.
pub fn segment(
    src: std.builtin.SourceLocation,
    options: []const []const u8,
    selected: usize,
) ?usize {
    var clicked_index: ?usize = null;

    // Flexbox so many-option ramps (UI Scale, Theme) wrap to a second row on
    // narrow panes instead of clipping the last options off the edge.
    var bar = dvui.flexbox(src, .{ .justify_content = .start }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(tk.bg_surface()),
        .corners = tk.rad_sm,
        .padding = dvui.Rect.all(tk.sp_xs),
    });
    defer bar.deinit();

    for (options, 0..) |opt, i| {
        const is_active = i == selected;
        var hovered: bool = false;

        var seg = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = i,
            .background = true,
            // Active = subtle bg_elevated fill; inactive = transparent.
            // No per-segment border (calm).
            .color_fill = @import("color_compat.zig").wrap(if (is_active) tk.bg_elevated() else theme.transparent),
            .corners = tk.rad_sm,
            .padding = .{ .x = tk.sp_sm, .y = tk.sp_xs, .w = tk.sp_sm, .h = tk.sp_xs },
            .margin = .{ .x = 1, .y = 1, .w = 1, .h = 1 },
        });

        // Keyboard: each segment takes a tab stop; Enter/Space selects it.
        const sid = seg.data().id;
        dvui.tabIndexSet(sid, null, null);
        const seg_focused = dvui.focusedWidgetId() == sid;
        if (seg_focused) {
            for (dvui.events()) |*e| {
                if (e.handled) continue;
                if (e.evt == .key and e.evt.key.action == .down and e.evt.key.matchBind("activate")) {
                    e.handle(@src(), seg.data());
                    clicked_index = i;
                }
            }
        }
        if (dvui.clicked(seg.data(), .{ .hovered = &hovered })) {
            clicked_index = i;
        }
        // Inactive segments get a hover fill so they read as clickable — the
        // background drawn at init couldn't know hover yet (see toggleRow).
        if (!is_active) seg.data().options.color_fill = @import("color_compat.zig").wrap(stateFill(theme.transparent, hovered, dvui.captured(sid)));
        if (is_active) seg.data().options.box_shadow = theme.elevation.sm();
        seg.drawBackground();
        if (seg_focused) seg.data().focusBorder();

        _ = dvui.label(@src(), "{s}", .{opt}, .{
            .id_extra = i,
            .gravity_y = 0.5,
            .color_text = @import("color_compat.zig").wrap(if (is_active) tk.text_primary() else tk.text_secondary()),
            .font = fontAt(tk.fs_small),
        });

        seg.deinit();
    }

    return clicked_index;
}

/// 32px square icon button.  Active: subtle bg_elevated fill + accent_primary
/// glyph, no border.  Inactive: transparent fill + text_secondary glyph, no
/// border.  Returns true on click.  Tooltip uses `dvui.tooltip` via the local
/// `tip` helper.
// ══════════════════════════════════════════════════════════
// Premium surfaces — artwork-led detail pages ("black opal")
// ══════════════════════════════════════════════════════════

const artwork_tint = @import("../core/artwork_tint_pure.zig");

fn tintToColor(c: artwork_tint.Rgb) dvui.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = 255 };
}

fn colorToTint(c: dvui.Color) artwork_tint.Rgb {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}

/// Stops must outlive the box that consumes them this frame; one page fill
/// per frame, so a module-level array is enough.
var ambient_stops: [3]dvui.Gradient.Stop = undefined;

/// Page fill: an artwork-tinted glow bleeding down from the top edge into
/// bg_deep — the colour flash a title brings with it. Flat bg_deep when no
/// tint is known yet (artwork still decoding, or none). Use as `color_fill`.
pub fn ambientFill(tint: ?artwork_tint.Rgb) dvui.ColorOrGradient {
    const base = theme.colors.bg_deep;
    const t = tint orelse return .{ .color = base };
    const b = colorToTint(base);
    ambient_stops = .{
        .{ .color = tintToColor(artwork_tint.mix(b, t, 0.26)), .offset = 0 },
        .{ .color = tintToColor(artwork_tint.mix(b, t, 0.08)), .offset = 0.22 },
        .{ .color = base, .offset = 0.5 },
    };
    return .{ .gradient = .{ .linear = .{ .stops = &ambient_stops, .angle_degrees = 90 } } };
}

/// The title tint as an accent-strength colour (for a hairline, progress fill
/// or glow ring) — falls back to the theme accent.
pub fn tintAccent(tint: ?artwork_tint.Rgb) dvui.Color {
    return if (tint) |t| tintToColor(t) else theme.colors.accent;
}

/// `base` washed with `amount` of the artwork tint (opaque result, so text
/// contrast stays computable). `base` unchanged without a tint.
pub fn tintOver(tint: ?artwork_tint.Rgb, base: dvui.Color, amount: f32) dvui.Color {
    const t = tint orelse return base;
    return tintToColor(artwork_tint.mix(colorToTint(base), t, amount));
}

/// Display-size title for detail heroes. Bold, tight, primary ink.
pub fn heroTitle(src: std.builtin.SourceLocation, text: []const u8, compact: bool) void {
    var tl = dvui.textLayout(src, .{}, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .font = dvui.themeGet().font_heading.withSize(if (compact) theme.font_size.display else theme.font_size.hero).withLineHeight(theme.line_height.tight),
        .color_text = @import("color_compat.zig").wrap(tk.text_primary()),
    });
    tl.addText(text, .{});
    tl.deinit();
}

/// Quiet metadata line under a hero title: "2024 · 3 seasons · 8.1".
/// Empty parts are skipped; separators are tertiary ink.
pub fn metaLine(src: std.builtin.SourceLocation, parts: []const []const u8) void {
    var row = dvui.box(src, .{ .dir = .horizontal }, .{ .margin = .{ .x = 0, .y = tk.sp_xs, .w = 0, .h = 0 } });
    defer row.deinit();
    var shown: usize = 0;
    for (parts, 0..) |part, i| {
        if (part.len == 0) continue;
        if (shown > 0) dvui.labelNoFmt(@src(), "·", .{}, .{ .id_extra = i * 2, .color_text = @import("color_compat.zig").wrap(tk.text_tertiary()), .padding = .{ .x = tk.sp_sm, .y = 0, .w = tk.sp_sm, .h = 0 } });
        dvui.labelNoFmt(@src(), part, .{}, .{ .id_extra = i * 2 + 1, .color_text = @import("color_compat.zig").wrap(tk.text_secondary()), .padding = dvui.Rect.all(0) });
        shown += 1;
    }
}

/// Large call-to-action for heroes: icon + label, taller than actionButton
/// so the one thing to do next is unmistakable.
pub fn heroButton(src: std.builtin.SourceLocation, icon: []const u8, label: []const u8, kind: ActionKind, id_extra: usize) bool {
    const fg = switch (kind) {
        .primary => tk.text_on_accent(),
        .secondary => tk.text_primary(),
        .danger => tk.semantic_error(),
    };
    const fills = actionFills(kind);
    var bw: dvui.ButtonWidget = undefined;
    bw.init(src, .{}, .{
        .id_extra = id_extra,
        .color_fill = @import("color_compat.zig").wrap(fills[0]),
        .color_fill_hover = @import("color_compat.zig").wrap(fills[1]),
        .color_fill_press = @import("color_compat.zig").wrap(fills[2]),
        .border = dvui.Rect.all(0),
        .corners = tk.rad_md,
        .padding = .{ .x = tk.sp_lg, .y = tk.sp_sm, .w = tk.sp_lg + 2, .h = tk.sp_sm },
        .margin = .{ .x = 0, .y = 0, .w = tk.sp_sm, .h = 0 },
        .box_shadow = if (kind == .primary) theme.elevation.sm() else null,
        // Touch: the hero CTA meets the 44pt tap target (desktop keeps its height).
        .min_size_content = .{ .w = 0, .h = if (comptime @import("../core/platform_pure.zig").mobile) @import("media_card_pure.zig").TOUCH_TARGET - 2 * tk.sp_sm else 0 },
    });
    bw.processEvents();
    bw.drawBackground();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        defer row.deinit();
        dvui.icon(@src(), "", icon, .{}, .{
            .color_text = @import("color_compat.zig").wrap(fg),
            .min_size_content = theme.iconSize(.sm),
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = tk.sp_sm, .h = 0 },
        });
        _ = dvui.labelNoFmt(@src(), label, .{}, .{ .color_text = @import("color_compat.zig").wrap(fg), .gravity_y = 0.5, .font = fontAt(tk.fs_subtitle).withWeight(.bold) });
    }
    bw.drawFocus();
    const clicked = bw.clicked();
    bw.deinit();
    return clicked;
}

/// Dialog look + theme backdrop (defined in theme.zig so services that may only
/// import the theme can use them too).
pub const dialogOptions = theme.dialogOptions;
pub const backdropAlpha = theme.backdropAlpha;

/// Phones: present a modal dialog as a floating bottom sheet (thumb reach,
/// rides above the keyboard) instead of centred mid-screen. Call right after
/// `dvui.floatingWindow`. Desktop, tablets and landscape-wide windows: no-op.
pub fn sheet(win: *dvui.FloatingWindowWidget) void {
    if (comptime !@import("../core/platform_pure.zig").mobile) return;
    const nav = @import("phone_nav_pure.zig");
    const screen = dvui.windowRect();
    if (!nav.usePhoneNav(true, screen.w, screen.h)) return;
    win.auto_pos = false; // never centre; this helper owns the position
    const id = win.data().id;
    const keyboard = @import("shell.zig").host_insets.bottom;
    if (dvui.firstFrame(id)) {
        // The first frame is hidden and not written back: park the window
        // just below the screen so it rises into place instead of popping.
        const w = if (win.options.min_size_content) |m| m.w else screen.w - 2 * nav.SHEET_GAP;
        const o = nav.sheetOrigin(screen.w, screen.h, w, 0, keyboard);
        dvui.dataSet(null, id, "_rect", dvui.Rect{ .x = o.x, .y = screen.h, .w = 0, .h = 0 });
        return;
    }
    const r = &win.data().rect;
    const o = nav.sheetOrigin(screen.w, screen.h, r.w, r.h, keyboard);
    if (@abs(r.x - o.x) > 0.5 or @abs(r.y - o.y) > 0.5) {
        r.x = o.x;
        r.y = o.y;
        dvui.refresh(null, @src(), id);
    }
}

/// Themed dialog title bar — replaces `dvui.windowHeader`, whose stock bold
/// entypo cross and centered title ignored Opal's icon set and type ramp.
/// Title left, lucide close at the right, hairline below. Returns the drag
/// rect for `win.dragAreaSet`, exactly like `dvui.windowHeader`.
pub fn dialogHeader(title: []const u8, open_flag: ?*bool) dvui.Rect.Physical {
    var over = dvui.overlay(@src(), .{ .expand = .horizontal, .name = "DialogHeader" });
    dvui.labelNoFmt(@src(), title, .{ .align_x = 0.0 }, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .font = dvui.themeGet().font_heading.withSize(theme.font_size.subtitle),
        .color_text = @import("color_compat.zig").wrap(tk.text_primary()),
        .padding = .{ .x = tk.sp_md, .y = tk.sp_sm, .w = 40, .h = tk.sp_sm },
        .label = .{ .for_id = dvui.subwindowCurrentId() },
    });
    if (open_flag) |flag| {
        var close_box = dvui.box(@src(), .{}, .{ .gravity_x = 1.0, .gravity_y = 0.5, .margin = .{ .x = 0, .y = 0, .w = tk.sp_xs, .h = 0 } });
        if (iconButton(@src(), icons.tvg.lucide.x, "Close", false)) flag.* = false;
        close_box.deinit();
    }
    // Same event handling as dvui.windowHeader: a press raises the dialog and
    // continues into the window's drag-move.
    for (dvui.events()) |*e| {
        if (!dvui.eventMatch(e, .{ .id = over.data().id, .r = over.data().contentRectScale().r })) continue;
        if (e.evt == .mouse and e.evt.mouse.action == .press and e.evt.mouse.button.pointer()) {
            dvui.raiseSubwindow(dvui.subwindowCurrentId());
        } else if (e.evt == .mouse and e.evt.mouse.action == .focus) {
            e.handle(@src(), over.data());
        }
    }
    var ret = over.data().rectScale().r;
    over.deinit();
    var line = dvui.box(@src(), .{}, .{ .expand = .horizontal, .background = true, .min_size_content = .{ .w = 1, .h = 1 }, .color_fill = @import("color_compat.zig").wrap(tk.border_subtle()) });
    ret.h += line.data().rectScale().r.h;
    line.deinit();
    return ret;
}

pub fn iconButton(
    src: std.builtin.SourceLocation,
    icon: []const u8,
    tooltip: []const u8,
    active: bool,
) bool {
    return iconButtonEx(src, icon, tooltip, active, true);
}

/// iconButton with a disabled state: a disabled button renders as a plain
/// dimmed glyph (same footprint — no hover fill, no hand cursor, no click) so
/// e.g. Back/Forward read as unavailable instead of silently ignoring clicks.
pub fn iconButtonEx(
    src: std.builtin.SourceLocation,
    icon: []const u8,
    tooltip: []const u8,
    active: bool,
    enabled: bool,
) bool {
    return iconButtonExColors(src, icon, tooltip, active, enabled, tk.bg_elevated(), tk.bg_hover(), tk.bg_pressed());
}

/// Player chrome variant: active state is expressed by the accent glyph alone.
/// Its resting surface is completely clear and hover/press feedback retains
/// only a low-opacity tint over the moving picture.
pub fn iconButtonOverlay(
    src: std.builtin.SourceLocation,
    icon: []const u8,
    tooltip: []const u8,
    active: bool,
    enabled: bool,
) bool {
    return iconButtonExColors(src, icon, tooltip, active, enabled, theme.transparent, theme.playerGlass(42), theme.playerGlass(64));
}

fn iconButtonExColors(
    src: std.builtin.SourceLocation,
    icon: []const u8,
    tooltip: []const u8,
    active: bool,
    enabled: bool,
    active_fill: dvui.Color,
    hover_fill: dvui.Color,
    press_fill: dvui.Color,
) bool {
    if (!enabled) {
        // Same geometry as the live button (ButtonWidget default margin 4 +
        // our padding 6 + 20px glyph) so layouts don't shift when state flips.
        dvui.icon(src, "iconButtonDisabled", icon, .{}, .{
            .color_text = @import("color_compat.zig").wrap(tk.text_tertiary()),
            .margin = dvui.Rect.all(4),
            .padding = dvui.Rect.all(6),
            .min_size_content = theme.iconSize(.md),
            .gravity_y = 0.5,
        });
        return false;
    }
    var wd: dvui.WidgetData = undefined;
    // Calm: active state is carried by the glyph color (accent) over a quiet
    // bg_elevated fill — no accent border ring. Inactive is fully transparent.
    // Hover/press fills are explicit: dvui derives them by lightening
    // color_fill, and lighten(transparent) is still transparent — every
    // transparent-fill button in the app had ZERO pointer feedback.
    const clicked = dvui.buttonIcon(src, "iconButton", icon, .{}, .{}, .{
        .data_out = &wd,
        .color_fill = @import("color_compat.zig").wrap(if (active) active_fill else theme.transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(hover_fill),
        .color_fill_press = @import("color_compat.zig").wrap(press_fill),
        .color_text = @import("color_compat.zig").wrap(if (active) tk.accent_primary() else tk.text_secondary()),
        .border = dvui.Rect.all(0),
        .corners = tk.rad_sm,
        .min_size_content = theme.iconSize(.md),
        .padding = .{ .x = 6, .y = 6, .w = 6, .h = 6 },
        .label = if (tooltip.len > 0) .{ .text = tooltip } else null,
    });
    if (tooltip.len > 0) {
        tip(src, wd, tooltip);
    }
    return clicked;
}

/// Player-chrome icon button with a full-size touch target (`touch` x `touch`
/// logical pt, no outer margin) and an accessible label. Mobile Back button.
pub fn iconButtonTouch(src: std.builtin.SourceLocation, icon: []const u8, label: []const u8, touch: f32, glyph: f32) bool {
    const pad = @max(0, (touch - glyph) / 2);
    return dvui.buttonIcon(src, "iconButtonTouch", icon, .{}, .{}, .{
        .color_fill = @import("color_compat.zig").wrap(theme.transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.playerGlass(42)),
        .color_fill_press = @import("color_compat.zig").wrap(theme.playerGlass(64)),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .border = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .corners = tk.rad_sm,
        .min_size_content = .{ .w = glyph, .h = glyph },
        .max_size_content = .{ .w = glyph, .h = glyph },
        .padding = dvui.Rect.all(pad),
        .label = .{ .text = label },
    });
}

/// Small status pill — info / success / warn / err. Semantic text on its
/// matching low-chroma `*_bg` capsule; `.info` is a neutral elevated capsule.
// Like divider()/sectionHeader(): every statusPill() shares this @src(), so
// two pills under the same parent (e.g. one per search result) collide on the
// same widget id (dvui draws red boxes + spams "duplicate widget id"). A
// monotonic sequence as id_extra keeps each call's box + label unique.
var statuspill_seq: usize = 0;
pub fn statusPill(label: []const u8, kind: enum { info, success, warn, err }) void {
    statuspill_seq +%= 1;
    const fg = switch (kind) {
        .info => tk.text_secondary(),
        .success => tk.semantic_success(),
        .warn => tk.semantic_warn(),
        .err => tk.semantic_error(),
    };
    // Quiet tinted capsule: each *_bg is tuned per preset so its fg clears
    // 4.5:1 (comptime-gated in theme.zig).
    const bg = switch (kind) {
        .info => tk.bg_elevated(),
        .success => theme.colors.success_bg,
        .warn => theme.colors.warning_bg,
        .err => theme.colors.danger_bg,
    };

    var pill = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = statuspill_seq,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(bg),
        .corners = tk.rad_pill,
        .padding = .{ .x = tk.sp_sm, .y = theme.spacing.xxs, .w = tk.sp_sm, .h = theme.spacing.xxs },
        .margin = .{ .x = 2, .y = 0, .w = 2, .h = 0 },
    });
    defer pill.deinit();

    _ = dvui.label(@src(), "{s}", .{label}, .{
        .id_extra = statuspill_seq,
        .color_text = @import("color_compat.zig").wrap(fg),
        .font = fontAt(tk.fs_small),
    });
}

/// Centered empty-state placeholder.  Large icon + title + hint.
/// A single selectable row: optional leading icon, label, optional trailing
/// text. Re-applied from feat/arch-build-distribution, which built it for the
/// command palette; it uses only tokens main already has.
pub fn listItem(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    leading_icon: ?[]const u8,
    label: []const u8,
    trailing: []const u8,
) bool {
    return selectableListItem(src, id_extra, leading_icon, label, trailing, .{});
}

pub fn selectableListItem(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    leading_icon: ?[]const u8,
    label: []const u8,
    trailing: []const u8,
    selection: struct { selected: bool = false, reveal: bool = false },
) bool {
    var hovered = false;
    var row = dvui.box(src, .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.transparent),
        .corners = tk.rad_sm,
        .padding = .{ .x = tk.sp_md, .y = tk.sp_sm, .w = tk.sp_md, .h = tk.sp_sm },
        .margin = .{ .x = 0, .y = 1, .w = 0, .h = 1 },
    });
    const clicked = dvui.clicked(row.data(), .{ .hovered = &hovered });
    // Hover is only known after clicked(); the init-time fill could never
    // show it, so resolve the state now and repaint.
    row.data().options.color_fill = @import("color_compat.zig").wrap(stateFill(if (selection.selected) theme.colors.bg_selected else theme.transparent, hovered, dvui.captured(row.data().id)));
    row.drawBackground();
    if (selection.reveal) dvui.scrollTo(.{ .screen_rect = row.data().borderRectScale().r });

    if (leading_icon) |ic| {
        dvui.icon(@src(), "li", ic, .{}, .{
            .id_extra = id_extra,
            .color_text = @import("color_compat.zig").wrap(tk.text_secondary()),
            .min_size_content = .{ .w = 16, .h = 16 },
            .max_size_content = .{ .w = 16, .h = 16 },
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = tk.sp_sm, .h = 0 },
        });
    }
    _ = dvui.label(@src(), "{s}", .{label}, .{ .id_extra = id_extra, .gravity_y = 0.5, .color_text = @import("color_compat.zig").wrap(tk.text_primary()), .font = fontAt(tk.fs_body) });
    {
        var s = dvui.box(@src(), .{}, .{ .id_extra = id_extra, .expand = .horizontal });
        s.deinit();
    }
    if (trailing.len > 0) {
        _ = dvui.label(@src(), "{s}", .{trailing}, .{ .id_extra = id_extra, .gravity_y = 0.5, .color_text = @import("color_compat.zig").wrap(tk.text_tertiary()), .font = fontAt(tk.fs_small) });
    }
    row.deinit();
    return clicked;
}

pub fn emptyState(icon: []const u8, title: []const u8, hint: []const u8) void {
    _ = emptyStateCta(icon, title, hint, "");
}

/// emptyState with an optional call-to-action button beneath the hint, so
/// empty screens offer a way forward instead of dead-ending ("No watch history
/// yet" → "Browse"). Returns true when the CTA was clicked; pass "" for no CTA.
pub fn emptyStateCta(icon: []const u8, title: []const u8, hint: []const u8, cta: []const u8) bool {
    var cta_clicked = false;
    var container = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .padding = dvui.Rect.all(tk.sp_xl),
    });
    defer container.deinit();

    // Top spacer for vertical centering.
    {
        var s = dvui.box(@src(), .{}, .{ .expand = .vertical });
        s.deinit();
    }

    if (icon.len > 0) {
        dvui.icon(@src(), "empty-state", icon, .{}, .{
            .color_text = @import("color_compat.zig").wrap(tk.text_tertiary()),
            .min_size_content = theme.iconSize(.hero),
            .gravity_x = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = 0, .h = tk.sp_md },
        });
    }
    _ = dvui.label(@src(), "{s}", .{title}, .{
        .color_text = @import("color_compat.zig").wrap(tk.text_secondary()),
        .font = fontAt(tk.fs_title),
        .gravity_x = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = 0, .h = tk.sp_xs },
    });
    if (hint.len > 0) {
        _ = dvui.label(@src(), "{s}", .{hint}, .{
            .color_text = @import("color_compat.zig").wrap(tk.text_tertiary()),
            .font = fontAt(tk.fs_body),
            .gravity_x = 0.5,
        });
    }
    if (cta.len > 0) {
        cta_clicked = dvui.button(@src(), cta, .{}, .{
            .gravity_x = 0.5,
            .margin = .{ .x = 0, .y = tk.sp_md, .w = 0, .h = 0 },
            .color_fill = @import("color_compat.zig").wrap(tk.accent_primary()),
            .color_fill_hover = @import("color_compat.zig").wrap(tk.accent_hover()),
            .color_fill_press = @import("color_compat.zig").wrap(tk.accent_pressed()),
            .color_text = @import("color_compat.zig").wrap(tk.text_on_accent()),
            .border = dvui.Rect.all(0),
            .corners = tk.rad_sm,
            .padding = .{ .x = tk.sp_lg, .y = tk.sp_sm, .w = tk.sp_lg, .h = tk.sp_sm },
        });
    }

    // Bottom spacer for vertical centering.
    {
        var s = dvui.box(@src(), .{}, .{ .expand = .vertical });
        s.deinit();
    }
    return cta_clicked;
}

/// Centered loading placeholder: a self-refreshing spinner + quiet label.
/// Use instead of a static hourglass emptyState — the spinner keeps its own
/// repaint chain alive, so loading progress stays visible under the gated
/// frame loop even when the mouse is still.
pub fn loadingState(label: []const u8) void {
    var container = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .padding = dvui.Rect.all(tk.sp_xl),
    });
    defer container.deinit();

    {
        var s = dvui.box(@src(), .{}, .{ .expand = .vertical });
        s.deinit();
    }
    dvui.spinner(@src(), .{
        .color_text = @import("color_compat.zig").wrap(tk.accent_primary()),
        .min_size_content = theme.iconSize(.xl),
        .gravity_x = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = 0, .h = tk.sp_md },
    });
    if (label.len > 0) {
        _ = dvui.label(@src(), "{s}", .{label}, .{
            .color_text = @import("color_compat.zig").wrap(tk.text_secondary()),
            .font = fontAt(tk.fs_body),
            .gravity_x = 0.5,
        });
    }
    {
        var s = dvui.box(@src(), .{}, .{ .expand = .vertical });
        s.deinit();
    }
}

/// Two-step destructive button (immediate-mode confirm without a modal):
/// first click arms it — the label flips to "Click again to confirm" in the
/// danger color for 3 seconds — and only the confirming second click returns
/// true. A ghost/text button; pass a stable id_extra when emitting several
/// from one source location.
///
/// **Call this inside a HORIZONTAL parent.** It sets `gravity_y = 0.5`, which
/// centers the button in the space the parent hands it. In a horizontal row
/// that is vertical centering — correct. In a VERTICAL parent it centers in the
/// remaining height, so the button floats away from where it was written and
/// draws on top of later siblings. Settings → Storage hit exactly this: "Clear
/// Watch History" and "Clear cache" rendered over the Disk usage rows. Wrap the
/// call in `dvui.box(@src(), .{ .dir = .horizontal }, …)` if the surrounding
/// layout is a vertical stack.
/// Themed text button. **Use this instead of a bare `dvui.button`.**
///
/// A raw `dvui.button(@src(), "x", .{}, .{})` renders with dvui's built-in
/// palette, which is not Opal's — on a dark preset the label comes out near
/// invisible on a pale fill, and it ignores theme switching entirely. Every
/// call site used to re-specify the same six colour/radius/padding options by
/// hand, so any site that forgot one broke silently.
///
///   .primary   — accent fill, the one affirmative action in a group
///   .secondary — elevated fill, everything else
///   .danger    — error-tinted text, destructive but not confirm-gated
///     (for confirm-gated destruction use confirmDangerButton)
pub const ActionKind = enum { primary, secondary, danger };

pub var action_bounds_for_test: dvui.Rect.Physical = .{};

pub fn actionButton(
    src: std.builtin.SourceLocation,
    label: []const u8,
    kind: ActionKind,
    id_extra: usize,
) bool {
    const fills = actionFills(kind);
    var button: dvui.ButtonWidget = undefined;
    const options: dvui.Options = .{
        .id_extra = id_extra,
        .min_size_content = .{ .h = if (@import("../core/platform_pure.zig").mobile) 36 else 0 },
        .color_fill = @import("color_compat.zig").wrap(fills[0]),
        .color_fill_hover = @import("color_compat.zig").wrap(fills[1]),
        .color_fill_press = @import("color_compat.zig").wrap(fills[2]),
        .color_text = @import("color_compat.zig").wrap(switch (kind) {
            .primary => tk.text_on_accent(),
            .secondary => tk.text_primary(),
            .danger => tk.semantic_error(),
        }),
        .border = dvui.Rect.all(0),
        .corners = tk.rad_sm,
        .padding = .{ .x = tk.sp_md, .y = tk.sp_xs, .w = tk.sp_md, .h = tk.sp_xs },
        .margin = .{ .x = 0, .y = 0, .w = tk.sp_sm, .h = 0 },
        // NO gravity_y here. gravity_y = 0.5 centers the widget across the
        // FULL height of its parent, which is only what you want inside a
        // horizontal row. Placed directly in a vertical column it floats to the
        // middle of the whole panel and draws on top of unrelated widgets —
        // "Apply Port" landed on the Confirm-password field that way. Callers
        // that want vertical centering should put the button in a row box.
    };
    button.init(src, .{}, options);
    button.processEvents();
    button.drawBackground();
    const clicked = button.clicked();
    dvui.labelNoFmt(@src(), label, .{ .align_x = 0.5, .align_y = 0.5 }, options.strip().override(button.style()).override(.{ .gravity_x = 0.5, .gravity_y = 0.5 }));
    button.drawFocus();
    if (@import("builtin").is_test) action_bounds_for_test = button.data().borderRectScale().r;
    button.deinit();
    return clicked;
}

/// Rest / hover / press fills for actionButton-family buttons. Primary stays
/// on the accent hue: hovering it to bg_hover put text_on_accent (near-black)
/// on a near-black fill, so the label vanished under the pointer.
fn actionFills(kind: ActionKind) [3]dvui.Color {
    if (kind == .primary) return .{ tk.accent_primary(), tk.accent_hover(), tk.accent_pressed() };
    // Raised neutral: rest on bg_elevated, lift to bg_hover, sink to
    // bg_pressed — three distinct tokens in every preset. Danger warms its
    // hover into the danger_bg tint so the destructive intent reads early.
    const hover = if (kind == .danger) theme.colors.danger_bg else tk.bg_hover();
    return .{ tk.bg_elevated(), hover, tk.bg_pressed() };
}

/// actionButton with a leading lucide icon. Use this instead of putting a
/// glyph like "▶" / "←" in the label — those are absent from the UI font and
/// render as tofu. Same fills, radius and padding as actionButton.
pub fn iconActionButton(
    src: std.builtin.SourceLocation,
    icon: []const u8,
    label: []const u8,
    kind: ActionKind,
    id_extra: usize,
) bool {
    const fg = switch (kind) {
        .primary => tk.text_on_accent(),
        .secondary => tk.text_primary(),
        .danger => tk.semantic_error(),
    };
    const fills = actionFills(kind);
    var bw: dvui.ButtonWidget = undefined;
    bw.init(src, .{}, .{
        .id_extra = id_extra,
        .color_fill = @import("color_compat.zig").wrap(fills[0]),
        .color_fill_hover = @import("color_compat.zig").wrap(fills[1]),
        .color_fill_press = @import("color_compat.zig").wrap(fills[2]),
        .border = dvui.Rect.all(0),
        .corners = tk.rad_sm,
        .padding = .{ .x = tk.sp_md, .y = tk.sp_xs, .w = tk.sp_md, .h = tk.sp_xs },
        .margin = .{ .x = 0, .y = 0, .w = tk.sp_sm, .h = 0 },
    });
    bw.processEvents();
    bw.drawBackground();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5 });
        defer row.deinit();
        dvui.icon(@src(), "", icon, .{}, .{
            .color_text = @import("color_compat.zig").wrap(fg),
            .min_size_content = theme.iconSize(.sm),
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = tk.sp_xs, .h = 0 },
        });
        _ = dvui.labelNoFmt(@src(), label, .{}, .{ .color_text = @import("color_compat.zig").wrap(fg), .gravity_y = 0.5 });
    }
    bw.drawFocus();
    const clicked = bw.clicked();
    bw.deinit();
    return clicked;
}

pub fn confirmDangerButton(src: std.builtin.SourceLocation, label: []const u8, id_extra: usize) bool {
    var bw: dvui.ButtonWidget = undefined;
    bw.init(src, .{}, .{
        .id_extra = id_extra,
        .color_fill = @import("color_compat.zig").wrap(theme.transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.danger_dim),
        .color_fill_press = @import("color_compat.zig").wrap(tk.bg_pressed()),
        .border = dvui.Rect.all(0),
        .corners = tk.rad_sm,
        .padding = .{ .x = tk.sp_sm, .y = tk.sp_xs, .w = tk.sp_sm, .h = tk.sp_xs },
        .gravity_y = 0.5,
        .margin = dvui.Rect.all(0),
    });
    bw.processEvents();

    const id = bw.data().id;
    var armed = dvui.dataGet(null, id, "_armed", bool) orelse false;
    if (armed and dvui.timerDone(id)) armed = false; // auto-disarm after 3s
    // Armed: hold an opaque danger_bg capsule so the confirm prompt is
    // unmistakable (danger fg on danger_bg is comptime-gated at 4.5:1).
    if (armed) bw.data().options.color_fill = @import("color_compat.zig").wrap(theme.colors.danger_bg);

    bw.drawBackground();
    _ = dvui.labelNoFmt(@src(), if (armed) i18n.t(.common_confirm_again) else label, .{ .align_x = 0.5, .align_y = 0.5 }, .{
        .color_text = @import("color_compat.zig").wrap(if (armed) tk.semantic_error() else tk.text_secondary()),
        .font = fontAt(tk.fs_small),
        .padding = dvui.Rect.all(0),
        .gravity_x = 0.5,
        .gravity_y = 0.5,
    });
    bw.drawFocus();
    const clicked = bw.clicked();
    bw.deinit();

    var confirmed = false;
    if (clicked) {
        if (armed) {
            armed = false;
            confirmed = true;
        } else {
            armed = true;
            dvui.timer(id, 3_000_000);
        }
    }
    dvui.dataSet(null, id, "_armed", armed);
    return confirmed;
}

/// Full-width search input with magnifier prefix and placeholder text.
/// Returns true when the value changed this frame.  `len` is kept in
/// sync with `std.mem.indexOfScalar(buf, 0)` so the caller can read
/// `buf[0..len.*]` for the live value.
pub fn searchInput(
    src: std.builtin.SourceLocation,
    buf: []u8,
    len: *usize,
    placeholder: []const u8,
) bool {
    var shell = dvui.box(src, .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(tk.bg_elevated()),
        .color_border = @import("color_compat.zig").wrap(tk.border_subtle()),
        .border = dvui.Rect.all(1),
        .corners = tk.rad_md,
        .padding = .{ .x = tk.sp_md, .y = tk.sp_xs, .w = tk.sp_md, .h = tk.sp_xs },
        .min_size_content = .{ .w = 0, .h = 32 },
    });
    defer shell.deinit();

    // Focus ring. The old code computed the focus colors BEFORE the text entry
    // existed (always false) and never redrew — dead code, so the field showed
    // no focus indication at all. Persist last frame's focus under the shell id
    // and repaint the shell with the accent border (one frame of lag is fine).
    const sid = shell.data().id;
    if (dvui.dataGet(null, sid, "_focus", bool) orelse false) {
        shell.data().options.color_border = @import("color_compat.zig").wrap(theme.colors.focus_ring);
        shell.data().options.box_shadow = .{ .color = theme.colors.accent_glow, .offset = .{ .x = 0, .y = 0 }, .fade = 4, .alpha = 1 };
        shell.drawBackground();
    }

    // Magnifier prefix.
    dvui.icon(@src(), "search", icons.tvg.lucide.search, .{}, .{
        .color_text = @import("color_compat.zig").wrap(tk.text_tertiary()),
        .min_size_content = theme.iconSize(.sm),
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = tk.sp_sm, .h = 0 },
    });

    // Text entry stripped of its own background — the shell box owns it.
    var te = dvui.textEntry(@src(), .{
        .text = .{ .buffer = buf },
        .placeholder = placeholder,
    }, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .color_fill = @import("color_compat.zig").wrap(theme.transparent),
        .color_text = @import("color_compat.zig").wrap(tk.text_primary()),
        .color_border = @import("color_compat.zig").wrap(theme.transparent),
        .border = dvui.Rect.all(0),
        .background = false,
        .min_size_content = .{ .w = 0, .h = 24 },
        .padding = dvui.Rect.all(0),
    });

    const changed = te.text_changed;
    var has_focus = false;
    if (dvui.focusedWidgetIdInCurrentSubwindow()) |fid| {
        has_focus = te.data().id == fid;
    }
    dvui.dataSet(null, sid, "_focus", has_focus);

    // Keep `len.*` honest so callers don't need a separate scan.
    const text_slice = te.getText();
    len.* = text_slice.len;

    te.deinit();

    return changed;
}

// ══════════════════════════════════════════════════════════
// Toolbar kit — ONE compact search input for every Browse sub-toolbar
// (Movies & TV / YouTube / Comics), so heights and padding stay aligned.
// ══════════════════════════════════════════════════════════

pub const TOOLBAR_INPUT_H: f32 = 24;

/// Canonical compact toolbar search box: fixed width, 24px content height,
/// tight padding, centered on the toolbar row. Returns enter_pressed.
pub fn toolbarSearch(src: std.builtin.SourceLocation, buf: []u8, placeholder: []const u8, width: f32) bool {
    var te = dvui.textEntry(src, .{ .text = .{ .buffer = buf }, .placeholder = placeholder }, .{
        .min_size_content = .{ .w = width, .h = TOOLBAR_INPUT_H },
        .max_size_content = .{ .w = width, .h = TOOLBAR_INPUT_H },
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .border = dvui.Rect.all(1),
        .corners = theme.dims.rad_sm,
        .padding = .{ .x = 8, .y = 3, .w = 8, .h = 3 },
        .gravity_y = 0.5,
    });
    const enter = te.enter_pressed;
    te.deinit();
    return enter;
}

/// Canonical compact toolbar action button (Go / Search) matched to the
/// toolbarSearch height.
pub fn toolbarGo(src: std.builtin.SourceLocation, label: []const u8) bool {
    return dvui.button(src, label, .{}, .{
        .color_fill = @import("color_compat.zig").wrap(theme.colors.accent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.accent_hover),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.accent_pressed),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_on_accent),
        .border = dvui.Rect.all(0),
        .corners = theme.dims.rad_sm,
        .padding = .{ .x = 10, .y = 4, .w = 10, .h = 4 },
        .margin = .{ .x = 4, .y = 0, .w = 0, .h = 0 },
        .gravity_y = 0.5,
    });
}

/// Wrapping copy for descriptions, setup guidance and recoverable errors.
pub fn bodyText(src: std.builtin.SourceLocation, text: []const u8, color: dvui.Color) void {
    var layout = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .color_fill = @import("color_compat.zig").wrap(theme.transparent),
        .color_text = @import("color_compat.zig").wrap(color),
        .margin = .{ .x = 0, .y = 2, .w = 0, .h = 6 },
    });
    layout.addText(text, .{});
    layout.deinit();
}

pub fn pageHeading(src: std.builtin.SourceLocation, title: []const u8, subtitle: []const u8) void {
    var heading = dvui.box(src, .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = .{ .x = theme.spacing.md, .y = theme.spacing.md, .w = theme.spacing.md, .h = theme.spacing.sm },
    });
    defer heading.deinit();
    _ = dvui.label(@src(), "{s}", .{title}, .{ .font = dvui.themeGet().font_heading, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary) });
    if (subtitle.len > 0) bodyText(@src(), subtitle, theme.colors.text_secondary);
}

pub fn twoLineTitle(text: []const u8, font: dvui.Font, width: f32, out: []u8) []const u8 {
    var normalized: [1024]u8 = undefined;
    var rest = std.mem.trim(u8, @import("../services/search_view_pure.zig").singleLine(&normalized, text), " \t\r\n");
    var written: usize = 0;
    for (0..2) |line| {
        if (rest.len == 0) break;
        var end: usize = 0;
        const reserve = if (line == 1) font.textSizeEx("…", .{}).w else 0;
        _ = font.textSizeEx(rest, .{ .max_width = @max(1, width - reserve), .end_idx = &end });
        if (end == 0) break;
        if (end < rest.len) if (std.mem.lastIndexOfScalar(u8, rest[0..end], ' ')) |space| {
            if (space > 0) end = space;
        };
        const piece = std.mem.trim(u8, rest[0..end], " \t\r\n");
        if (written + piece.len + 4 > out.len) break;
        @memcpy(out[written..][0..piece.len], piece);
        written += piece.len;
        rest = std.mem.trimStart(u8, rest[end..], " \t\r\n");
        if (rest.len > 0) {
            if (line == 1) {
                @memcpy(out[written..][0..3], "…");
                written += 3;
            } else {
                out[written] = '\n';
                written += 1;
            }
        }
    }
    return out[0..written];
}
