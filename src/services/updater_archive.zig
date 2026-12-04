const std = @import("std");
const checksum = @import("ytdlp_update_pure.zig");

/// Check the downloaded file before either staging an app bundle or opening an installer.
pub fn verify(io: std.Io, file: std.Io.File, expected_size: u64, expected_sha256: []const u8, cancelled: *const fn () bool) !void {
    const size = try file.length(io);
    if (size == 0 or (expected_size != 0 and size != expected_size)) return error.ChecksumMismatch;

    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [32768]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        if (cancelled()) return error.Cancelled;
        const n = try file.readPositionalAll(io, &buffer, offset);
        if (n == 0) break;
        offset += n;
        if (offset > size) return error.ChecksumMismatch;
        sha.update(buffer[0..n]);
    }
    var digest: [32]u8 = undefined;
    sha.final(&digest);
    if (offset != size or !checksum.checksumMatches(expected_sha256, digest)) return error.ChecksumMismatch;
}

test "update archive verifies every byte across Windows and POSIX file reads" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var payload: [70000]u8 = @splat(0x54);
    payload[payload.len - 1] = 0x80;
    const file_name = "Opal-update-test-windows-x86_64.msi";
    try temp.dir.writeFile(io, .{ .sub_path = file_name, .data = &payload });
    const file = try temp.dir.openFile(io, file_name, .{});
    defer file.close(io);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&payload, &digest, .{});
    const expected = std.fmt.bytesToHex(digest, .lower);
    const running = struct {
        fn cancelled() bool {
            return false;
        }
    }.cancelled;
    try verify(io, file, payload.len, &expected, running);
    try std.testing.expectError(error.ChecksumMismatch, verify(io, file, payload.len - 1, &expected, running));
    payload[payload.len - 1] = 0;
    std.crypto.hash.sha2.Sha256.hash(&payload, &digest, .{});
    const corrupt = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectError(error.ChecksumMismatch, verify(io, file, payload.len, &corrupt, running));
}
