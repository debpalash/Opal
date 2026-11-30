//! Native manager for the persistent local-media index.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("theme.zig");
const state = @import("../core/state.zig");
const library = @import("../services/local_library.zig");
const layout = @import("local_library_layout_pure.zig");
const components = @import("components.zig");
const icons = @import("icons");

var test_rows: [3]dvui.Rect.Physical = undefined;
var test_editor_fields: [2]dvui.Rect.Physical = undefined;
pub fn editorFieldsForTest() [2]dvui.Rect.Physical {
    if (!@import("builtin").is_test) @compileError("Native editor snapshot is test-only");
    return test_editor_fields;
}
var fixture_items: ?[]const library.Item = null;
var fixture_roots: ?[]const library.Root = null;
pub fn layoutRowsForTest() [3]dvui.Rect.Physical {
    if (!@import("builtin").is_test) @compileError("Native layout snapshot is test-only");
    return test_rows;
}

pub fn setFixtureForTest(items: ?[]const library.Item, roots: ?[]const library.Root, editor: ?library.Item) void {
    if (!@import("builtin").is_test) @compileError("Native local-library fixture is test-only");
    fixture_items = items;
    fixture_roots = roots;
    edit_id = 0;
    if (editor) |item| {
        edit_id = item.id;
        @memset(&edit_title, 0);
        @memset(&edit_kind, 0);
        @memcpy(edit_title[0..item.title_len], item.title[0..item.title_len]);
        @memcpy(edit_kind[0..item.kind_len], item.kind[0..item.kind_len]);
    }
}

const Snapshot = struct {
    roots: [library.MAX_ROOTS]library.Root = undefined,
    root_count: usize = 0,
    items: [library.MAX_RESULTS]library.Item = undefined,
    count: usize = 0,
    key: layout.QueryKey = .{},
};
var snapshot_mutex: @import("../core/sync.zig").Mutex = .{};
var snapshot: ?*Snapshot = null;
var requested_key: layout.QueryKey = .{};
var snapshot_busy = false;

fn ensureSnapshot(query: []const u8) void {
    const key = layout.QueryKey.init(query, duplicates_only, library.revision());
    snapshot_mutex.lock();
    defer snapshot_mutex.unlock();
    requested_key = key;
    if (snapshot_busy or (snapshot != null and snapshot.?.key.eql(key))) return;
    if (@import("../core/workers.zig").isQuitting()) return;
    snapshot_busy = true;
    if (@import("../core/workers.zig").spawnLegacy(snapshotWorker, .{key})) |thread| {
        @import("../core/workers.zig").release(thread);
    } else |_| snapshot_busy = false;
}

fn snapshotWorker(key: layout.QueryKey) void {
    const allocator = @import("../core/alloc.zig").allocator;
    const next = allocator.create(Snapshot) catch {
        snapshot_mutex.lock();
        snapshot_busy = false;
        snapshot_mutex.unlock();
        state.wakeUi();
        return;
    };
    next.* = .{ .key = key };
    next.root_count = library.listRoots(&next.roots);
    next.count = library.search(key.query[0..key.len], key.duplicates, &next.items);
    snapshot_mutex.lock();
    if (layout.acceptsSnapshot(requested_key, key, library.revision())) {
        if (snapshot) |old| allocator.destroy(old);
        snapshot = next;
    } else allocator.destroy(next);
    snapshot_busy = false;
    snapshot_mutex.unlock();
    state.wakeUi();
}

/// Called only after the owned-worker barrier.
pub fn deinit() void {
    snapshot_mutex.lock();
    defer snapshot_mutex.unlock();
    if (snapshot) |owned| @import("../core/alloc.zig").allocator.destroy(owned);
    snapshot = null;
}
fn loadingSnapshot() bool {
    snapshot_mutex.lock();
    defer snapshot_mutex.unlock();
    return snapshot_busy;
}

fn loadRoots(out: []library.Root) usize {
    if (@import("builtin").is_test) if (fixture_roots) |rows| {
        const count = @min(out.len, rows.len);
        @memcpy(out[0..count], rows[0..count]);
        return count;
    };
    ensureSnapshot(std.mem.sliceTo(&query_buf, 0));
    snapshot_mutex.lock();
    defer snapshot_mutex.unlock();
    const cached = snapshot orelse return 0;
    const count = @min(out.len, cached.root_count);
    @memcpy(out[0..count], cached.roots[0..count]);
    return count;
}

fn loadItems(query: []const u8, out: []library.Item) usize {
    if (@import("builtin").is_test) if (fixture_items) |rows| {
        const count = @min(out.len, rows.len);
        @memcpy(out[0..count], rows[0..count]);
        return count;
    };
    ensureSnapshot(query);
    snapshot_mutex.lock();
    defer snapshot_mutex.unlock();
    const cached = snapshot orelse return 0;
    if (!cached.key.eql(requested_key)) return 0;
    const count = @min(out.len, cached.count);
    @memcpy(out[0..count], cached.items[0..count]);
    return count;
}

var query_buf: [256]u8 = std.mem.zeroes([256]u8);
var root_buf: [1024]u8 = std.mem.zeroes([1024]u8);
var duplicates_only = false;
var edit_id: i64 = 0;
var edit_title: [256]u8 = std.mem.zeroes([256]u8);
var edit_kind: [16]u8 = std.mem.zeroes([16]u8);

pub fn render() void {
    // Premium pass: a quiet surface (no border), title-size heading, themed
    // components throughout; Import folder is the panel's one primary action.
    var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        .corners = theme.dims.rad_md,
        .padding = dvui.Rect.all(theme.spacing.lg),
        .margin = dvui.Rect.all(theme.spacing.xl),
    });
    defer panel.deinit();

    var header = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    _ = dvui.label(@src(), "Local library", .{}, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .font = dvui.themeGet().font_heading.withSize(theme.font_size.title).withWeight(.bold),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
    });
    {
        var right = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
        defer right.deinit();
        if (components.iconActionButton(@src(), icons.tvg.lucide.@"refresh-cw", if (library.scanning.load(.acquire)) "Scanning…" else "Scan files", .secondary, 60101) and !library.scanning.load(.acquire)) library.scanAsync();
    }
    if (@import("builtin").is_test) test_rows[0] = header.data().borderRectScale().r;
    header.deinit();

    const stacked = layout.stackFormControls(panel.data().contentRect().w);
    var root_controls = dvui.box(@src(), .{ .dir = if (stacked) .vertical else .horizontal }, .{
        .expand = .horizontal,
        .margin = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = theme.spacing.sm },
    });
    var root_entry = dvui.textEntry(@src(), .{
        .text = .{ .buffer = &root_buf },
        .placeholder = "Add a media folder path",
    }, .{
        .expand = .horizontal,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .corners = theme.dims.rad_sm,
    });
    root_entry.deinit();
    if (components.actionButton(@src(), "Import folder", .primary, 60102)) {
        if (library.addRoot(std.mem.sliceTo(&root_buf, 0))) {
            @memset(&root_buf, 0);
            library.scanAsync();
            state.showToast("Media folder added");
        } else state.showToast("Folder is unavailable");
    }
    if (@import("builtin").is_test) test_rows[1] = root_controls.data().borderRectScale().r;
    root_controls.deinit();

    var roots: [library.MAX_ROOTS]library.Root = undefined;
    const root_count = loadRoots(&roots);
    for (roots[0..root_count], 0..) |*root, index| {
        var root_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = index,
            .expand = .horizontal,
            .padding = .{ .x = 0, .y = theme.spacing.xxs, .w = 0, .h = theme.spacing.xxs },
        });
        defer root_row.deinit();
        dvui.icon(@src(), "Media folder", icons.tvg.lucide.folder, .{}, .{
            .id_extra = index,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
            .min_size_content = theme.iconSize(.sm),
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
        });
        _ = dvui.labelNoFmt(@src(), root.path[0..root.path_len], .{}, .{
            .id_extra = index,
            .expand = .horizontal,
            .gravity_y = 0.5,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        });
        if (components.iconButton(@src(), icons.tvg.lucide.@"trash-2", "Remove media folder", false)) {
            if (library.removeRoot(root.id)) state.showToast("Media folder removed");
            break;
        }
    }

    var controls = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    var search = dvui.textEntry(@src(), .{
        .text = .{ .buffer = &query_buf },
        .placeholder = "Search indexed files…",
    }, .{
        .expand = .horizontal,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .corners = theme.dims.rad_sm,
    });
    search.deinit();
    // On/off → themed compact toggle (CLAUDE.md), not a label-swapping button.
    {
        var toggle = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 } });
        defer toggle.deinit();
        components.compactToggle(@src(), "Likely duplicates", &duplicates_only);
    }
    if (@import("builtin").is_test) test_rows[2] = controls.data().borderRectScale().r;
    controls.deinit();
    if (duplicates_only and @import("../services/phash.zig").hashing.load(.acquire))
        _ = dvui.labelNoFmt(@src(), "Comparing videos for visual duplicates…", .{}, .{
            .expand = .horizontal,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        });

    var items: [library.MAX_RESULTS]library.Item = undefined;
    const query = std.mem.sliceTo(&query_buf, 0);
    const count = loadItems(query, &items);
    for (items[0..count], 0..) |*item, index| {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = index,
            .expand = .horizontal,
            .padding = .{ .x = theme.spacing.xs, .y = theme.spacing.xs, .w = theme.spacing.xs, .h = theme.spacing.xs },
            .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
            .border = .{ .x = 0, .y = 0, .w = 0, .h = 1 },
        });
        defer row.deinit();
        _ = dvui.labelNoFmt(@src(), item.title[0..item.title_len], .{}, .{
            .id_extra = index,
            .expand = .horizontal,
            .gravity_y = 0.5,
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        });
        var meta_buf: [80]u8 = undefined;
        const meta = std.fmt.bufPrint(&meta_buf, "{d} MB{s}", .{
            item.size / (1024 * 1024),
            layout.duplicateLabel(item.duplicate_count, item.visual_count),
        }) catch "";
        _ = dvui.labelNoFmt(@src(), meta, .{}, .{ .id_extra = index, .gravity_y = 0.5, .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary) });
        // Secondary action stays a quiet glyph (rule 3), not a filled button.
        if (components.iconButton(@src(), icons.tvg.lucide.pencil, "Edit title and type", false)) {
            edit_id = item.id;
            @memset(&edit_title, 0);
            @memcpy(edit_title[0..item.title_len], item.title[0..item.title_len]);
            @memset(&edit_kind, 0);
            @memcpy(edit_kind[0..item.kind_len], item.kind[0..item.kind_len]);
        }
    }
    if (count == 0)
        _ = dvui.labelNoFmt(@src(), if (loadingSnapshot()) "Loading indexed files…" else layout.emptyHint(query.len, duplicates_only, root_count), .{}, .{
            .expand = .horizontal,
            .margin = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = 0 },
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        });

    if (edit_id > 0) renderEditor();
}

fn renderEditor() void {
    const stacked = layout.stackFormControls(dvui.parentGet().data().contentRect().w);
    var editor = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .corners = theme.dims.rad_sm,
        .padding = dvui.Rect.all(theme.spacing.sm),
        .margin = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = 0 },
    });
    defer editor.deinit();
    var fields = dvui.box(@src(), .{ .dir = if (stacked) .vertical else .horizontal }, .{ .expand = .horizontal });
    var title = dvui.textEntry(@src(), .{ .text = .{ .buffer = &edit_title }, .placeholder = "Corrected title" }, .{
        .expand = .horizontal,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
    });
    if (@import("builtin").is_test) test_editor_fields[0] = title.data().borderRectScale().r;
    title.deinit();
    var kind = dvui.textEntry(@src(), .{ .text = .{ .buffer = &edit_kind }, .placeholder = "movie / tv / music / audiobook / other" }, .{
        .expand = if (stacked) .horizontal else .none,
        .min_size_content = .{ .w = 220, .h = dvui.themeGet().font_body.sizeM(1, 1).h },
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
    });
    if (@import("builtin").is_test) test_editor_fields[1] = kind.data().borderRectScale().r;
    kind.deinit();
    fields.deinit();
    var actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = 0 } });
    defer actions.deinit();
    if (components.actionButton(@src(), "Save", .primary, 60103)) {
        if (library.correct(edit_id, std.mem.sliceTo(&edit_title, 0), std.mem.sliceTo(&edit_kind, 0))) {
            state.showToast("Metadata saved");
            edit_id = 0;
        } else state.showToast("Use a supported media type");
    }
    if (components.actionButton(@src(), "Cancel", .secondary, 60104)) edit_id = 0;
}
