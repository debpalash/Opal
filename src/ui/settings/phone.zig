//! Phone Settings (mobile builds, narrow region): one pane. A list of
//! sections (icon + label + chevron, 44pt rows) pushes one section
//! full-width under a back control. Decisions live in settings_phone_pure.zig;
//! desktop and tablets never reach this file (`active` is comptime false on
//! desktop).
const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const components = @import("../components.zig");
const state = @import("../../core/state.zig");
const theme = @import("../theme.zig");
const cc = @import("../color_compat.zig");
const settings = @import("../settings.zig");
const pure = @import("../settings_phone_pure.zig");
const mobile = @import("../../core/platform_pure.zig").mobile;

/// UI thread only.
var nav: pure.Nav = .{};

pub fn active(region_w: f32) bool {
    if (comptime !mobile) return false;
    const window_w = @import("../../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale);
    return pure.phoneMode(true, region_w, window_w);
}

/// `id` is the Settings root box (its dvui data is dropped whenever Settings
/// skips a frame, which is how a fresh visit is detected). `pane` draws the
/// selected section (settings.renderRightPane).
pub fn render(id: dvui.Id, tabs: []const settings.NavTab, pane: *const fn (bool) void) void {
    const fresh = dvui.dataGet(null, id, "phone_settings_seen", bool) == null;
    dvui.dataSet(null, id, "phone_settings_seen", true);
    nav = pure.frame(nav, fresh, @backingInt(state.app.settings_tab));

    var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
    defer column.deinit();

    if (nav.detail) {
        for (tabs, 0..) |nt, i| {
            if (nt.tab != state.app.settings_tab) continue;
            if (row(i, icons.tvg.lucide.@"chevron-left", nt.label, .back)) nav = pure.back(nav);
            break;
        }
        // Detail = the shared section pane with the compact gutter.
        if (nav.detail) pane(true) else state.wakeUi();
        return;
    }

    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var list = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = .{ .x = theme.spacing.lg, .y = theme.spacing.lg, .w = theme.spacing.lg, .h = theme.spacing.xl },
    });
    defer list.deinit();
    components.heroTitle(@src(), "Settings", true);

    var group = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .margin = .{ .x = 0, .y = theme.spacing.lg, .w = 0, .h = 0 },
        .background = true,
        .color_fill = cc.wrap(theme.colors.bg_surface),
        .corners = dvui.CornerRect.all(theme.radius.lg),
    });
    defer group.deinit();
    var shown: usize = 0;
    for (tabs, 0..) |nt, i| {
        if (settings.hiddenOnMobile(nt.tab)) continue;
        if (shown > 0) hairline(i);
        shown += 1;
        if (row(i, nt.icon, nt.label, .section)) {
            state.app.settings_tab = nt.tab;
            nav = pure.open(@backingInt(nt.tab));
            state.wakeUi();
        }
    }
}

const RowKind = enum { section, back };

/// One 44pt touch row: whole row clickable, keyboard tab stop (Enter/Space).
/// Section rows: icon + label + trailing chevron. Back row: chevron-left +
/// the open section's title.
fn row(id: usize, icon: []const u8, label: []const u8, kind: RowKind) bool {
    var hovered = false;
    var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = pure.ROW_H },
        .background = true,
        .color_fill = cc.wrap(theme.transparent),
        .corners = dvui.CornerRect.all(theme.radius.lg),
        .padding = .{ .x = theme.spacing.md, .y = 0, .w = theme.spacing.md, .h = 0 },
        .color_border = cc.wrap(theme.colors.border_subtle),
        .border = if (kind == .back) .{ .x = 0, .y = 0, .w = 0, .h = 1 } else dvui.Rect.all(0),
    });
    defer box.deinit();

    var clicked = false;
    const rid = box.data().id;
    dvui.tabIndexSet(rid, null, null);
    const focused = dvui.focusedWidgetId() == rid;
    if (focused) {
        for (dvui.events()) |*e| {
            if (e.handled) continue;
            if (e.evt == .key and e.evt.key.action == .down and e.evt.key.matchBind("activate")) {
                e.handle(@src(), box.data());
                clicked = true;
            }
        }
    }
    if (dvui.clicked(box.data(), .{ .hovered = &hovered })) clicked = true;
    if (hovered) box.data().options.color_fill = cc.wrap(theme.colors.bg_hover);
    box.drawBackground();
    if (focused) box.data().focusBorder();

    const back = kind == .back;
    dvui.icon(@src(), label, icon, .{}, .{
        .id_extra = id,
        .gravity_y = 0.5,
        .color_text = cc.wrap(if (back) theme.colors.text_primary else theme.colors.text_secondary),
        .min_size_content = theme.iconSize(.sm),
        .max_size_content = dvui.Options.MaxSize.size(theme.iconSize(.sm)),
        .margin = .{ .x = 0, .y = 0, .w = theme.spacing.md, .h = 0 },
    });
    _ = dvui.label(@src(), "{s}", .{label}, .{
        .id_extra = id,
        .gravity_y = 0.5,
        .color_text = cc.wrap(theme.colors.text_primary),
        .font = if (back) dvui.themeGet().font_heading.withSize(theme.font_size.title) else dvui.themeGet().font_body.withSize(theme.font_size.subtitle),
    });
    if (!back) {
        var fill = dvui.box(@src(), .{}, .{ .id_extra = id, .expand = .horizontal });
        fill.deinit();
        dvui.icon(@src(), "open", icons.tvg.lucide.@"chevron-right", .{}, .{
            .id_extra = id,
            .gravity_y = 0.5,
            .color_text = cc.wrap(theme.colors.text_tertiary),
            .min_size_content = theme.iconSize(.sm),
            .max_size_content = dvui.Options.MaxSize.size(theme.iconSize(.sm)),
        });
    }
    return clicked;
}

/// Inset hairline between section rows (aligned with the labels).
fn hairline(id: usize) void {
    var line = dvui.box(@src(), .{}, .{
        .id_extra = id,
        .expand = .horizontal,
        .background = true,
        .color_fill = cc.wrap(theme.colors.border_subtle),
        .min_size_content = .{ .w = 0, .h = 1 },
        .max_size_content = .{ .w = std.math.floatMax(f32), .h = 1 },
        .margin = .{ .x = theme.spacing.md + theme.spacing.lg + theme.spacing.md, .y = 0, .w = 0, .h = 0 },
    });
    line.deinit();
}
