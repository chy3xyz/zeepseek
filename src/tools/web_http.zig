//! Small GET helper for the web tools.
//!
//! Zig 0.17 `std.http.Client.request` does not expose a per-request timeout
//! (`ConnectTcpOptions.timeout` is not applied by `connectTcpOptions`). Callers
//! bound the read with `max_bytes` instead. Redirects are not followed.

const std = @import("std");

pub const GetResult = struct {
    body: []u8,
    capped: bool,
};

pub fn httpGet(alloc: std.mem.Allocator, url: []const u8, max_bytes: usize) !GetResult {
    const uri = try std.Uri.parse(url);

    var threaded = std.Io.Threaded.init(alloc, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    var request = try client.request(.GET, uri, .{
        .redirect_behavior = .not_allowed,
        .keep_alive = false,
        .headers = .{
            .accept_encoding = .{ .override = "identity" },
            .user_agent = .{ .override = "zeepseek" },
        },
    });
    defer request.deinit();

    try request.sendBodiless();

    var redirect_buf: [1024]u8 = undefined;
    var response = try request.receiveHead(&redirect_buf);
    const status: u16 = @backingInt(response.head.status);
    if (status < 200 or status >= 300) return error.HttpStatus;

    var transfer_buf: [8192]u8 = undefined;
    const body_reader = response.reader(&transfer_buf);

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);

    var capped = false;
    body_reader.appendRemaining(alloc, &list, .limited(max_bytes)) catch |err| switch (err) {
        error.StreamTooLong => capped = true,
        else => return err,
    };

    return .{
        .body = try list.toOwnedSlice(alloc),
        .capped = capped,
    };
}
