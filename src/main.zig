//! Zeepseek entry point
//!
//! Default invocation opens the inline scrollback shell (fx-style terminal UX).
//! `zeepseek --tui` opens the legacy full-screen ZigZag TUI.
//! `zeepseek ask [flags] <prompt>` runs a non-interactive one-shot request.
//! `zeepseek --serve [port]` runs the embedded HTTP server (default port 8787).

const std = @import("std");
const app = @import("ui/app.zig");
const serve_http = @import("serve_http.zig");
const ask_cli = @import("cli/ask.zig");
const shell_mod = @import("cli/shell.zig");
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

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--tui")) {
            try app.main(init);
            return;
        }
    }

    // Default: fx-style inline shell.
    shell_mod.setGlobalIo(init.io);
    cli_bridge.installAskCapabilities(init.gpa, init.io);
    defer cli_bridge.cleanupAskCapabilities();

    var model: []const u8 = "deepseek-chat";
    var permission_mode: []const u8 = "auto";
    var endpoint: []const u8 = "https://api.deepseek.com";
    if (std.c.getenv("ZEEPSEEK_ENDPOINT")) |ep| endpoint = std.mem.span(ep);
    var resume_last = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--continue")) {
            resume_last = true;
        } else if ((std.mem.eql(u8, a, "--model") or std.mem.eql(u8, a, "--permission-mode")) and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, a, "--model")) model = args[i] else permission_mode = args[i];
        } else if (std.mem.eql(u8, a, "--full-access")) {
            permission_mode = "full-access";
        } else if (std.mem.eql(u8, a, "--ask")) {
            permission_mode = "ask";
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            const msg =
                \\Usage: zeepseek [options]
                \\
                \\Opens the inline terminal shell (conversation prints into scrollback).
                \\
                \\Options:
                \\  -c, --continue          Resume most recent inline session
                \\  --model <name>          Start with a specific model
                \\  --ask                   Confirm every write/shell action
                \\  --full-access           Allow all tool calls without prompting
                \\  --permission-mode <m>   ask | auto | full-access
                \\  --tui                   Open the legacy full-screen TUI
                \\  ask [flags] <prompt>    Non-interactive one-shot request
                \\  --serve [port]           Embedded HTTP server
                \\
            ;
            try std.Io.File.stdout().writeStreamingAll(init.io, msg);
            return;
        }
    }

    const tools_json = try cli_bridge.buildFullToolsJson(init.gpa);
    defer init.gpa.free(tools_json);
    const extra_instr = cli_bridge.buildShellExtraInstructions(init.gpa, init.io);
    defer init.gpa.free(extra_instr);

    var shell = try shell_mod.Shell.init(init.gpa, init.io, cli_bridge.makeShellHooks(tools_json), .{
        .model = model,
        .endpoint = endpoint,
        .permission_mode = permission_mode,
        .extra_instructions = extra_instr,
    });
    defer shell.deinit();

    const code = shell.runInteractive(resume_last) catch |err| {
        std.debug.print("shell error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (code != 0) std.process.exit(code);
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
