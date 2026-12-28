//! Zeepseek Test Runner
//! Runs inline tests from all listed modules.

const std = @import("std");

test {
    _ = @import("net/sse_parser.zig");
    _ = @import("net/sse.zig");
    _ = @import("net/circuit_breaker.zig");
    _ = @import("net/rate_limiter.zig");
    _ = @import("net/http_client.zig");
    _ = @import("storage/keyspace.zig");
    _ = @import("storage/store_api.zig");
    _ = @import("storage/migrations.zig");
    _ = @import("storage/recovery.zig");
    _ = @import("utils/dangerous.zig");
    _ = @import("utils/dangerous_patterns.zig");
    _ = @import("i18n/manager.zig");
    _ = @import("i18n/strings.zig");
    _ = @import("providers/models.zig");
    _ = @import("providers/manager.zig");
    _ = @import("acp/mod.zig");
    _ = @import("acp/zed_adapter.zig");
    _ = @import("utils/config.zig");
    _ = @import("tools/mod.zig");
    _ = @import("tools/file.zig");
    _ = @import("tools/shell.zig");
    _ = @import("skills/manifest.zig");
    _ = @import("skills/registry.zig");
    _ = @import("utils/tokenizer.zig");
    _ = @import("utils/validation.zig");
    _ = @import("utils/exec_policy.zig");
    _ = @import("utils/tool_registry.zig");
    _ = @import("utils/notifications.zig");
    _ = @import("utils/sandbox.zig");
    _ = @import("utils/clipboard.zig");
    _ = @import("utils/doctor.zig");
    _ = @import("utils/doctor_checks/config.zig");
    _ = @import("utils/doctor_checks/network.zig");
    _ = @import("storage/session_catalog.zig");
    _ = @import("cache/reasonix.zig");
    _ = @import("dispatch/context_manager.zig");
    _ = @import("dispatch/cache_first_loop.zig");
    _ = @import("storage/store.zig");
    _ = @import("storage/session_manager.zig");
    _ = @import("storage/mmap_store.zig");
    _ = @import("agent/subagent.zig");
    _ = @import("agent/sub_worker.zig");
    _ = @import("net/stream_client.zig");
    _ = @import("net/deepseek_client.zig");
    // Legacy full-screen TUI superseded by cli/shell.zig (kept build-verified via --tui).
    _ = @import("ui/slash_command_dispatcher.zig");
    _ = @import("ui/ansi_text.zig");
    _ = @import("storage/journal.zig");
    _ = @import("rsi/mod.zig");
    _ = @import("tools/web.zig");
    _ = @import("tools/git.zig");
    _ = @import("tools/process.zig");
    _ = @import("workspace/side_git.zig");
    _ = @import("skills/installer.zig");
    _ = @import("utils/host_io.zig");
    _ = @import("utils/project_instructions.zig");
    _ = @import("tools/tool_result_store.zig");
    _ = @import("utils/permission_rules.zig");
    _ = @import("utils/action_reviewer.zig");
    _ = @import("utils/toolbox.zig");
    _ = @import("agent/profiles.zig");
    _ = @import("mcp/client.zig");
    _ = @import("mcp/stdio_transport.zig");
    _ = @import("cli/ask.zig");
    _ = @import("cli/shell.zig");
    _ = @import("cli/line_editor.zig");
    _ = @import("cli/chat_stream.zig");
    _ = @import("cli_bridge.zig");
    _ = @import("mcp/manager.zig");
    _ = @import("toolbox_catalog.zig");
    _ = @import("agent/profile_runner.zig");
}
