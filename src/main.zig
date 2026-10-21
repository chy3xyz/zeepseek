//! Zeepseek entry point
//!
//! This file is the build root so all subdirectories (ui, dispatch, net,
//! cache, utils, storage, tools, etc.) share one module namespace.
//!
//! `zeepseek --serve [port]` runs the embedded HTTP server instead of the TUI.
//! The default port is 8787.

const std = @import("std");
const app = @import("ui/app.zig");
const serve_http = @import("serve_http.zig");

pub fn main(init: std.process.Init) !void {
    if (try servePort(init)) |port| {
        var server = try serve_http.HttpServer.init(init.gpa, port);
        errdefer server.deinit();
        try server.start();
        return;
    }
    try app.main(init);
}

fn servePort(init: std.process.Init) !?u16 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    for (args, 0..) |arg, i| {
        if (!std.mem.eql(u8, arg, "--serve")) continue;
        if (i + 1 < args.len) {
            return std.fmt.parseInt(u16, args[i + 1], 10) catch 8787;
        }
        return 8787;
    }
    return null;
}
