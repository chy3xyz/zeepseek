//! Zeepseek entry point
//!
//! This file is the build root so all subdirectories (ui, dispatch, net,
//! cache, utils, storage, tools, etc.) share one module namespace.
//!
//! `zeepseek ask [flags] <prompt>` runs a non-interactive one-shot request.
//! `zeepseek --serve [port]` runs the embedded HTTP server instead of the TUI.
//! The default port is 8787.

const std = @import("std");
const app = @import("ui/app.zig");
const serve_http = @import("serve_http.zig");
const ask_cli = @import("cli/ask.zig");
const cli_bridge = @import("cli_bridge.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len >= 2 and std.mem.eql(u8, args[1], "ask")) {
        cli_bridge.installAskCapabilities(init.gpa, init.io);
        const code = ask_cli.run(init.gpa, init.io, args[2..]) catch |err| {
            std.debug.print("error: ask failed: {s}\n", .{@errorName(err)});
            cli_bridge.cleanupAskCapabilities();
            std.process.exit(1);
        };
        cli_bridge.cleanupAskCapabilities();
        std.process.exit(code);
    }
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
