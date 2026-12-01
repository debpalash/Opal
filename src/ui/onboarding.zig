//! First-run actions. Source setup lives on the selected title.
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const components = @import("components.zig");
const theme = @import("theme.zig");

var replay_active: bool = false;

pub fn replay() void {
    replay_active = true;
    state.app.onboarded = false;
    state.markConfigDirty();
}

pub fn render() void {
    if (!state.app.config_loaded.load(.acquire) or state.app.is_headless) return;
    if (!replay_active and state.app.onboarded) return;

    const dialog_size = theme.fitWindowSize(.{ .w = 420, .h = 170 }, .{ .w = 240, .h = 140 });
    var open = true;
    var win = dvui.floatingWindow(@src(), .{
        .modal = true,
        .modal_alpha = components.backdropAlpha(),
        .center_on = dvui.windowRect(),
        .window_avoid = .none,
        .open_flag = &open,
        .resize = .none,
    }, components.dialogOptions(.{
        .min_size_content = dialog_size,
        .max_size_content = dvui.Options.MaxSize.size(dialog_size),
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        .border = dvui.Rect.all(1),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .corners = dvui.CornerRect.all(theme.radius.lg),
    }));
    defer win.deinit();
    components.sheet(win);

    win.autoPosition();
    win.autoSize();

    win.dragAreaSet(components.dialogHeader("Welcome to Opal", &open));
    if (!open) {
        finish();
        return;
    }

    var body = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .both,
        .padding = dvui.Rect.all(theme.spacing.lg),
    });
    defer body.deinit();

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    components.bodyText(@src(), "Play a file on this device or explore movies and TV.", theme.colors.text_secondary);
    _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = theme.spacing.md } });
    // One action row, primary last (rightmost) — the dialog convention.
    var actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    defer actions.deinit();
    var gap = dvui.box(@src(), .{}, .{ .expand = .horizontal });
    gap.deinit();
    if (components.actionButton(@src(), "Browse movies & TV", .secondary, 2)) {
        state.app.browse_source = .TMDB;
        state.app.router.navigate(.browse);
        finish();
    }
    if (components.actionButton(@src(), "Open a file…", .primary, 1)) {
        @import("ui.zig").triggerFileOpen();
        // Desktop keeps Welcome available when the native picker is cancelled.
        if (comptime @import("../core/platform_pure.zig").mobile) finish();
    }
}

pub fn finish() void {
    if (state.app.onboarded and !replay_active) return;
    replay_active = false;
    state.app.onboarded = true;
    state.markConfigDirty();
}
