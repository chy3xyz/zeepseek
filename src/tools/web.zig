//! Web search (DuckDuckGo instant answer) and public URL scrape.

const std = @import("std");
const tools_mod = @import("mod.zig");
const ToolCall = tools_mod.ToolCall;
const ToolResult = tools_mod.ToolResult;
const sandbox_mod = @import("../utils/sandbox.zig");
const Sandbox = sandbox_mod.Sandbox;
const web_http = @import("web_http.zig");

const search_cap: usize = 64 * 1024;
const scrape_cap: usize = 32 * 1024;
const scrape_cap_notice = "\n\n[truncated: response exceeded 32KB cap]";

pub fn executeSearch(alloc: std.mem.Allocator, sandbox: ?*Sandbox, call: ToolCall) !ToolResult {
    var map = tools_mod.parseArgs(alloc, call.arguments) catch {
        return ToolResult{ .success = false, .output = "", .err_msg = "Failed to parse arguments" };
    };
    defer tools_mod.freeArgs(alloc, &map);

    const query = map.get("query") orelse {
        return ToolResult{ .success = false, .output = "", .err_msg = "Missing query argument" };
    };
    if (std.mem.trim(u8, query, &std.ascii.whitespace).len == 0) {
        return ToolResult{ .success = false, .output = "", .err_msg = "Missing query argument" };
    }

    const limit = clampLimit(map.get("limit") orelse "5") catch {
        return ToolResult{ .success = false, .output = "", .err_msg = "Invalid limit argument" };
    };

    if (outboundDenied(sandbox)) {
        return ToolResult{
            .success = false,
            .output = "",
            .err_msg = "outbound network denied",
            .sandbox_violation = true,
        };
    }

    const url = try duckDuckGoSearchUrl(alloc, query);
    defer alloc.free(url);

    const fetched = web_http.httpGet(alloc, url, search_cap) catch {
        return ToolResult{ .success = false, .output = "", .err_msg = "search request failed" };
    };
    defer alloc.free(fetched.body);

    if (fetched.capped) {
        return ToolResult{ .success = false, .output = "", .err_msg = "search response exceeded 64KB" };
    }

    const output = parseDuckDuckGoInstant(alloc, fetched.body, limit) catch {
        return ToolResult{ .success = false, .output = "", .err_msg = "failed to parse search response" };
    };
    return ToolResult{ .success = true, .output = output };
}

pub fn executeScrape(alloc: std.mem.Allocator, sandbox: ?*Sandbox, call: ToolCall) !ToolResult {
    var map = tools_mod.parseArgs(alloc, call.arguments) catch {
        return ToolResult{ .success = false, .output = "", .err_msg = "Failed to parse arguments" };
    };
    defer tools_mod.freeArgs(alloc, &map);

    const url = map.get("url") orelse {
        return ToolResult{ .success = false, .output = "", .err_msg = "Missing url argument" };
    };
    if (url.len == 0) {
        return ToolResult{ .success = false, .output = "", .err_msg = "Missing url argument" };
    }
    if (publicHttpUrlError(url)) |why| {
        return ToolResult{ .success = false, .output = "", .err_msg = why };
    }
    if (outboundDenied(sandbox)) {
        return ToolResult{
            .success = false,
            .output = "",
            .err_msg = "outbound network denied",
            .sandbox_violation = true,
        };
    }

    const fetched = web_http.httpGet(alloc, url, scrape_cap) catch {
        return ToolResult{ .success = false, .output = "", .err_msg = "scrape request failed" };
    };
    defer alloc.free(fetched.body);

    const text = try stripHtml(alloc, fetched.body);
    if (!fetched.capped) {
        return ToolResult{ .success = true, .output = text };
    }

    defer alloc.free(text);
    const output = try std.fmt.allocPrint(alloc, "{s}{s}", .{ text, scrape_cap_notice });
    return ToolResult{ .success = true, .output = output };
}

/// Sandbox.Policy has no outbound-network flag. Seatbelt's profile allows
/// `network*`. Every existing policy therefore permits this GET.
fn outboundDenied(sandbox: ?*Sandbox) bool {
    const sb = sandbox orelse return false;
    return switch (sb.policy) {
        .none, .seatbelt, .landlock, .job_object => false,
    };
}

fn clampLimit(text: []const u8) error{InvalidLimit}!usize {
    const n = std.fmt.parseInt(i32, std.mem.trim(u8, text, &std.ascii.whitespace), 10) catch return error.InvalidLimit;
    if (n < 1) return 1;
    if (n > 8) return 8;
    return @intCast(n);
}

pub fn duckDuckGoSearchUrl(alloc: std.mem.Allocator, query: []const u8) ![]u8 {
    const encoded = try urlEncodeQuery(alloc, query);
    defer alloc.free(encoded);
    return std.fmt.allocPrint(alloc, "https://api.duckduckgo.com/?q={s}&format=json&no_html=1&skip_disambig=1", .{encoded});
}

pub fn urlEncodeQuery(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const hex = "0123456789ABCDEF";
    for (raw) |c| {
        if (isUnreserved(c)) {
            try out.append(alloc, c);
        } else {
            try out.append(alloc, '%');
            try out.append(alloc, hex[c >> 4]);
            try out.append(alloc, hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn isUnreserved(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

/// Null when `url` is an http(s) URL whose host is not empty and not a blocked
/// loopback name. Otherwise a static rejection reason.
pub fn publicHttpUrlError(url: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return "invalid url";
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return "unsupported url scheme";
    }
    const host_comp = uri.host orelse return "empty host";
    const encoded = switch (host_comp) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (encoded.len == 0) return "empty host";
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    if (encoded.len > buf.len) return "invalid host";
    @memcpy(buf[0..encoded.len], encoded);
    const decoded = std.Uri.percentDecodeInPlace(buf[0..encoded.len]);
    if (hostBlocked(decoded)) return "url host is not allowed";
    return null;
}

fn hostBlocked(host: []const u8) bool {
    const trimmed = if (host.len > 0 and host[host.len - 1] == '.') host[0 .. host.len - 1] else host;
    if (trimmed.len == 0) return true;
    const blocked = [_][]const u8{
        "localhost",
        "127.0.0.1",
        "0.0.0.0",
        "[::1]",
        "::1",
        "[0:0:0:0:0:0:0:1]",
    };
    for (blocked) |name| {
        if (std.ascii.eqlIgnoreCase(trimmed, name)) return true;
    }
    return false;
}

pub fn parseDuckDuckGoInstant(alloc: std.mem.Allocator, payload: []const u8, limit: usize) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, payload, .{}) catch return error.InvalidSearchJson;
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.InvalidSearchJson,
    };
    const heading = objectString(root, "Heading");
    const abstract = objectString(root, "AbstractText");

    var topics: std.ArrayList([]const u8) = .empty;
    defer topics.deinit(alloc);

    if (root.get("RelatedTopics")) |related| {
        switch (related) {
            .array => |arr| {
                for (arr.items) |item| {
                    if (topics.items.len >= limit) break;
                    switch (item) {
                        .object => |obj| {
                            const text = objectString(obj, "Text");
                            if (text.len == 0) continue;
                            try topics.append(alloc, text);
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    return formatInstant(alloc, heading, abstract, topics.items);
}

fn objectString(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = obj.get(key) orelse return "";
    switch (value) {
        .string => |s| return std.mem.trim(u8, s, &std.ascii.whitespace),
        else => return "",
    }
}

fn formatInstant(alloc: std.mem.Allocator, heading: []const u8, abstract: []const u8, topics: []const []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);

    if (heading.len > 0) try buf.appendSlice(alloc, heading);
    if (abstract.len == 0) {
        if (buf.items.len > 0) try buf.appendSlice(alloc, "\n\n");
        try buf.appendSlice(alloc, "No instant answer.");
    } else {
        if (buf.items.len > 0) try buf.appendSlice(alloc, "\n\n");
        try buf.appendSlice(alloc, abstract);
    }
    if (topics.len > 0) {
        if (buf.items.len > 0) try buf.append(alloc, '\n');
        for (topics) |topic| {
            try buf.appendSlice(alloc, "\n- ");
            try buf.appendSlice(alloc, topic);
        }
    }
    return buf.toOwnedSlice(alloc);
}

pub fn stripHtml(alloc: std.mem.Allocator, html: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < html.len) {
        if (html[i] == '<') {
            if (isNamedTag(html, i, "script")) {
                i = skipNamedBlock(html, i, "script");
                try out.append(alloc, ' ');
                continue;
            }
            if (isNamedTag(html, i, "style")) {
                i = skipNamedBlock(html, i, "style");
                try out.append(alloc, ' ');
                continue;
            }
            if (std.mem.startsWith(u8, html[i..], "<!--")) {
                const end = findSlice(html, i + 4, "-->") orelse html.len;
                i = if (end == html.len) html.len else end + 3;
                try out.append(alloc, ' ');
                continue;
            }
            const gt = std.mem.indexOfScalarPos(u8, html, i, '>') orelse {
                try out.append(alloc, html[i]);
                i += 1;
                continue;
            };
            i = gt + 1;
            try out.append(alloc, ' ');
            continue;
        }
        if (html[i] == '&') {
            if (try consumeEntity(html, &i, &out, alloc)) continue;
        }
        try out.append(alloc, html[i]);
        i += 1;
    }

    const collapsed = collapseWhitespace(out.items);
    const owned = try alloc.dupe(u8, collapsed);
    out.deinit(alloc);
    return owned;
}

fn isNamedTag(html: []const u8, i: usize, name: []const u8) bool {
    if (i >= html.len or html[i] != '<') return false;
    const rest = html[i + 1 ..];
    if (rest.len < name.len) return false;
    if (!std.ascii.eqlIgnoreCase(rest[0..name.len], name)) return false;
    if (rest.len == name.len) return true;
    const next = rest[name.len];
    return next == '>' or next == '/' or std.ascii.isWhitespace(next);
}

fn skipNamedBlock(html: []const u8, i: usize, name: []const u8) usize {
    const open_end = std.mem.indexOfScalarPos(u8, html, i, '>') orelse return html.len;
    var j = open_end + 1;
    while (j + 2 + name.len <= html.len) : (j += 1) {
        if (html[j] != '<') continue;
        if (html[j + 1] != '/') continue;
        if (!std.ascii.eqlIgnoreCase(html[j + 2 ..][0..name.len], name)) continue;
        const after = j + 2 + name.len;
        if (after < html.len and html[after] != '>' and !std.ascii.isWhitespace(html[after])) continue;
        const gt = std.mem.indexOfScalarPos(u8, html, after, '>') orelse return html.len;
        return gt + 1;
    }
    return html.len;
}

fn findSlice(hay: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len == 0 or start >= hay.len or hay.len - start < needle.len) return null;
    var i = start;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.mem.eql(u8, hay[i..][0..needle.len], needle)) return i;
    }
    return null;
}

fn consumeEntity(html: []const u8, i: *usize, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !bool {
    const semi = std.mem.indexOfScalarPos(u8, html, i.*, ';') orelse return false;
    if (semi <= i.* or semi - i.* > 16) return false;
    const name = html[i.* + 1 .. semi];
    const ch: u8 = if (std.mem.eql(u8, name, "amp"))
        '&'
    else if (std.mem.eql(u8, name, "lt"))
        '<'
    else if (std.mem.eql(u8, name, "gt"))
        '>'
    else if (std.mem.eql(u8, name, "quot"))
        '"'
    else if (std.mem.eql(u8, name, "apos") or std.mem.eql(u8, name, "#39"))
        '\''
    else if (std.mem.eql(u8, name, "nbsp"))
        ' '
    else
        return false;
    try out.append(alloc, ch);
    i.* = semi + 1;
    return true;
}

fn collapseWhitespace(buf: []u8) []u8 {
    var w: usize = 0;
    var in_ws = true;
    for (buf) |c| {
        if (std.ascii.isWhitespace(c)) {
            if (in_ws) continue;
            in_ws = true;
            buf[w] = ' ';
            w += 1;
        } else {
            in_ws = false;
            buf[w] = c;
            w += 1;
        }
    }
    if (w > 0 and buf[w - 1] == ' ') w -= 1;
    return buf[0..w];
}

test "reject file and loopback urls" {
    try std.testing.expect(publicHttpUrlError("file:///etc/passwd") != null);
    try std.testing.expect(publicHttpUrlError("http://127.0.0.1/") != null);
    try std.testing.expect(publicHttpUrlError("http://127.0.0.1:8080/x") != null);
    try std.testing.expect(publicHttpUrlError("http://localhost/a") != null);
    try std.testing.expect(publicHttpUrlError("http://0.0.0.0/") != null);
    try std.testing.expect(publicHttpUrlError("http://[::1]/") != null);
    try std.testing.expect(publicHttpUrlError("http:///missing-host") != null);
    try std.testing.expect(publicHttpUrlError("https://example.com/docs") == null);
}

test "url-encode query with spaces and ampersand" {
    const alloc = std.testing.allocator;
    const url = try duckDuckGoSearchUrl(alloc, "zig lang & ddg");
    defer alloc.free(url);
    try std.testing.expectEqualStrings(
        "https://api.duckduckgo.com/?q=zig%20lang%20%26%20ddg&format=json&no_html=1&skip_disambig=1",
        url,
    );
}

test "parse duckduckgo instant answer fixture" {
    const alloc = std.testing.allocator;
    const fixture =
        \\{"Heading":"Zig","AbstractText":"A language.","RelatedTopics":[
        \\{"Text":"First topic","FirstURL":"https://example.com/a"},
        \\{"Name":"Group","Topics":[{"Text":"nested should skip"}]},
        \\{"Text":"Second topic"},
        \\{"Text":"Third topic"}
        \\]}
    ;
    const text = try parseDuckDuckGoInstant(alloc, fixture, 2);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "Zig\n\nA language.\n\n- First topic\n- Second topic",
        text,
    );

    const empty =
        \\{"Heading":"","AbstractText":"  ","RelatedTopics":[{"Topics":[{"Text":"hidden"}]}]}
    ;
    const none = try parseDuckDuckGoInstant(alloc, empty, 5);
    defer alloc.free(none);
    try std.testing.expectEqualStrings("No instant answer.", none);
}

test "strip html fixture" {
    const alloc = std.testing.allocator;
    const html = "<div><style>.x{y:1}</style><script>bad()</script><p>Hello &amp; <b>world</b></p></div>";
    const text = try stripHtml(alloc, html);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Hello & world", text);
}
