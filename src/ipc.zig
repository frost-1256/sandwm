//! Unix-socket IPC server and line-oriented command dispatcher.
//!
//! The compositor listens on `$SANDWM_SOCKET`
//! (`$XDG_RUNTIME_DIR/sandwm-<WAYLAND_DISPLAY>.sock`, falling back to
//! `/tmp/sandwm-<WAYLAND_DISPLAY>.sock`) and answers one JSON object per line.
//! `sandctl` is the thin client; `waybar` scripts can use `socat` or any Unix
//! socket library directly.
//!
//! The dispatcher is deliberately independent of the compositor: it talks to
//! a small `Host` vtable so command parsing and JSON generation can be unit
//! tested without a Wayland display.

const std = @import("std");
const c = @import("c.zig").c;
const engine_mod = @import("script/engine.zig");

pub const WorkspaceInfo = struct {
    id: u32,
    active: bool,
    layout: []const u8,
    window_count: usize,
};

pub const WindowInfo = struct {
    id: u64,
    app_id: []const u8,
    title: []const u8,
    workspace: u32,
    floating: bool,
    maximized: bool = false,
    focused: bool,
};

pub const XwaylandInfo = struct {
    enabled: bool,
    running: bool,
    display: ?[]const u8,
    binary: []const u8,
};

/// Compositor operations exposed to IPC. All slices returned by `workspaces`
/// and `windows` are borrowed and only valid until the next dispatcher call.
pub const Host = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        reload: *const fn (ctx: *anyopaque) void,
        hasLayout: *const fn (ctx: *anyopaque, name: []const u8) bool,
        setLayout: *const fn (ctx: *anyopaque, name: []const u8) void,
        cycleLayout: *const fn (ctx: *anyopaque) void,
        switchWorkspace: *const fn (ctx: *anyopaque, workspace: u32) bool,
        evalLua: *const fn (
            ctx: *anyopaque,
            gpa: std.mem.Allocator,
            source: []const u8,
        ) anyerror!engine_mod.EvalResult,
        collectWorkspaces: *const fn (
            ctx: *anyopaque,
            gpa: std.mem.Allocator,
            out: *std.ArrayListUnmanaged(WorkspaceInfo),
        ) anyerror!void,
        collectWindows: *const fn (
            ctx: *anyopaque,
            gpa: std.mem.Allocator,
            out: *std.ArrayListUnmanaged(WindowInfo),
        ) anyerror!void,
        collectXwayland: *const fn (ctx: *anyopaque) XwaylandInfo,
        toggleFullscreen: *const fn (ctx: *anyopaque) void,
        toggleMaximized: *const fn (ctx: *anyopaque) void,
        quit: *const fn (ctx: *anyopaque) void,
    };
};

pub const ParseError = error{
    EmptyCommand,
    UnknownCommand,
    MissingArgument,
    InvalidWorkspace,
};

pub const Command = union(enum) {
    reload,
    layout: []const u8,
    workspace: u32,
    workspaces,
    windows,
    xwayland,
    fullscreen,
    maximize,
    eval: []const u8,
    quit,
};

pub const Action = enum {
    none,
    /// The dispatcher wrote a success response; the transport should flush it
    /// and then terminate the compositor.
    quit,
};

/// Parses a single line (`reload`, `layout master`, `eval return 1 + 2`, ...).
/// The returned slices borrow from `line`.
pub fn parseLine(line: []const u8) ParseError!Command {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyCommand;

    const split = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
    const name = trimmed[0..split];
    const rest = std.mem.trimLeft(u8, trimmed[split..], " \t");

    if (std.mem.eql(u8, name, "reload")) return .reload;
    if (std.mem.eql(u8, name, "workspaces")) return .workspaces;
    if (std.mem.eql(u8, name, "windows")) return .windows;
    if (std.mem.eql(u8, name, "xwayland")) return .xwayland;
    if (std.mem.eql(u8, name, "fullscreen")) return .fullscreen;
    if (std.mem.eql(u8, name, "maximize")) return .maximize;
    if (std.mem.eql(u8, name, "quit")) return .quit;

    if (std.mem.eql(u8, name, "layout")) {
        if (rest.len == 0) return error.MissingArgument;
        return .{ .layout = rest };
    }
    if (std.mem.eql(u8, name, "workspace")) {
        if (rest.len == 0) return error.MissingArgument;
        const id = std.fmt.parseInt(u32, rest, 10) catch return error.InvalidWorkspace;
        if (id < 1 or id > 9) return error.InvalidWorkspace;
        return .{ .workspace = id };
    }
    if (std.mem.eql(u8, name, "eval")) {
        if (rest.len == 0) return error.MissingArgument;
        return .{ .eval = rest };
    }

    return error.UnknownCommand;
}

/// Dispatches one command, appending a single JSON object to `out`.
pub fn dispatch(
    host: Host,
    gpa: std.mem.Allocator,
    line: []const u8,
    out: *std.ArrayList(u8),
) Action {
    return dispatchFallible(host, gpa, line, out) catch blk: {
        out.clearRetainingCapacity();
        writeError(out.writer(), "out of memory building IPC response") catch {};
        break :blk .none;
    };
}

fn dispatchFallible(
    host: Host,
    gpa: std.mem.Allocator,
    line: []const u8,
    out: *std.ArrayList(u8),
) !Action {
    const command = parseLine(line) catch |err| {
        try writeParseError(out.writer(), err);
        return .none;
    };

    var writer = out.writer();
    switch (command) {
        .reload => {
            host.vtable.reload(host.ctx);
            try writer.writeAll("{\"ok\":true,\"command\":\"reload\"}");
        },
        .layout => |arg| {
            if (std.mem.eql(u8, arg, "cycle")) {
                host.vtable.cycleLayout(host.ctx);
                try writeOk(writer, "{\"ok\":true,\"command\":\"layout cycle\"}");
            } else if (host.vtable.hasLayout(host.ctx, arg)) {
                host.vtable.setLayout(host.ctx, arg);
                try writer.writeAll("{\"ok\":true,\"command\":\"layout\",\"layout\":");
                try writeJsonString(writer, arg);
                try writer.writeByte('}');
            } else {
                try writeUnknownLayout(writer, arg);
            }
        },
        .workspace => |id| {
            if (host.vtable.switchWorkspace(host.ctx, id)) {
                try writer.print("{{\"ok\":true,\"workspace\":{d}}}", .{id});
            } else {
                try writeError(writer, "cannot switch workspace");
            }
        },
        .workspaces => try writeWorkspaces(host, gpa, writer),
        .windows => try writeWindows(host, gpa, writer),
        .xwayland => try writeXwayland(host, writer),
        .fullscreen => {
            host.vtable.toggleFullscreen(host.ctx);
            try writer.writeAll("{\"ok\":true,\"command\":\"fullscreen\"}");
        },
        .maximize => {
            host.vtable.toggleMaximized(host.ctx);
            try writer.writeAll("{\"ok\":true,\"command\":\"maximize\"}");
        },
        .eval => |source| try writeEval(host, gpa, source, writer),
        .quit => {
            try writer.writeAll("{\"ok\":true,\"command\":\"quit\"}");
            return .quit;
        },
    }
    return .none;
}

fn writeOk(writer: anytype, json: []const u8) !void {
    try writer.writeAll(json);
}

fn writeParseError(writer: anytype, err: ParseError) !void {
    const message: []const u8 = switch (err) {
        error.EmptyCommand => "empty command",
        error.UnknownCommand => "unknown command (try: reload, layout, workspace, workspaces, windows, xwayland, fullscreen, maximize, eval, quit)",
        error.MissingArgument => "missing argument",
        error.InvalidWorkspace => "workspace must be an integer between 1 and 9",
    };
    try writeError(writer, message);
}

fn writeUnknownLayout(writer: anytype, name: []const u8) !void {
    try writer.writeAll("{\"ok\":false,\"error\":\"unknown layout: ");
    try writeJsonEscaped(writer, name);
    try writer.writeAll("\"}");
}

pub fn writeError(writer: anytype, message: []const u8) !void {
    try writer.writeAll("{\"ok\":false,\"error\":");
    try writeJsonString(writer, message);
    try writer.writeByte('}');
}

fn writeWorkspaces(host: Host, gpa: std.mem.Allocator, writer: anytype) !void {
    var list: std.ArrayListUnmanaged(WorkspaceInfo) = .{};
    defer list.deinit(gpa);
    host.vtable.collectWorkspaces(host.ctx, gpa, &list) catch |err| {
        try writer.print("{{\"ok\":false,\"error\":\"failed to collect workspaces: {s}\"}}", .{@errorName(err)});
        return;
    };

    var active: u32 = 1;
    for (list.items) |ws| {
        if (ws.active) active = ws.id;
    }

    try writer.print("{{\"ok\":true,\"active\":{d},\"workspaces\":[", .{active});
    for (list.items, 0..) |ws, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print(
            "{{\"id\":{d},\"active\":{s},\"layout\":",
            .{ ws.id, if (ws.active) "true" else "false" },
        );
        try writeJsonString(writer, ws.layout);
        try writer.print(",\"window_count\":{d}}}", .{ws.window_count});
    }
    try writer.writeAll("]}");
}

fn writeWindows(host: Host, gpa: std.mem.Allocator, writer: anytype) !void {
    var list: std.ArrayListUnmanaged(WindowInfo) = .{};
    defer list.deinit(gpa);
    host.vtable.collectWindows(host.ctx, gpa, &list) catch |err| {
        try writer.print("{{\"ok\":false,\"error\":\"failed to collect windows: {s}\"}}", .{@errorName(err)});
        return;
    };

    try writer.writeAll("{\"ok\":true,\"windows\":[");
    for (list.items, 0..) |win, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("{{\"id\":{d},\"app_id\":", .{win.id});
        try writeJsonString(writer, win.app_id);
        try writer.writeAll(",\"title\":");
        try writeJsonString(writer, win.title);
        try writer.print(
            ",\"workspace\":{d},\"floating\":{s},\"maximized\":{s},\"focused\":{s}}}",
            .{
                win.workspace,
                if (win.floating) "true" else "false",
                if (win.maximized) "true" else "false",
                if (win.focused) "true" else "false",
            },
        );
    }
    try writer.writeAll("]}");
}

fn writeXwayland(host: Host, writer: anytype) !void {
    const info = host.vtable.collectXwayland(host.ctx);
    try writer.print("{{\"ok\":true,\"enabled\":{s},\"running\":{s},\"display\":", .{
        if (info.enabled) "true" else "false",
        if (info.running) "true" else "false",
    });
    if (info.display) |display| {
        try writeJsonString(writer, display);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"binary\":");
    try writeJsonString(writer, info.binary);
    try writer.writeByte('}');
}

fn writeEval(host: Host, gpa: std.mem.Allocator, source: []const u8, writer: anytype) !void {
    var result = host.vtable.evalLua(host.ctx, gpa, source) catch |err| {
        try writer.print("{{\"ok\":false,\"error\":\"eval failed: {s}\"}}", .{@errorName(err)});
        return;
    };
    defer result.deinit(gpa);

    switch (result) {
        .ok => |value| {
            try writer.writeAll("{\"ok\":true,\"result\":");
            switch (value) {
                .nil_value => try writer.writeAll("null"),
                .boolean => |b| try writer.writeAll(if (b) "true" else "false"),
                .number => |n| try writer.print("{d}", .{n}),
                .string => |s| try writeJsonString(writer, s),
            }
            try writer.writeByte('}');
        },
        .err => |message| try writeError(writer, message),
    }
}

pub fn writeJsonString(writer: anytype, value: []const u8) !void {
    try writer.writeByte('"');
    try writeJsonEscaped(writer, value);
    try writer.writeByte('"');
}

fn writeJsonEscaped(writer: anytype, value: []const u8) !void {
    for (value) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x08 => try writer.writeAll("\\b"),
            0x0c => try writer.writeAll("\\f"),
            else => {
                if (ch < 0x20) {
                    try writer.print("\\u{x:0>4}", .{ch});
                } else {
                    try writer.writeByte(ch);
                }
            },
        }
    }
}

// ============================================================================
// Unix socket transport
// ============================================================================

const Client = struct {
    ipc: *IpcServer,
    fd: std.posix.fd_t,
    source: ?*c.wl_event_source = null,
    buffer: [4096]u8 = undefined,
    len: usize = 0,
};

pub const IpcServer = struct {
    gpa: std.mem.Allocator,
    host: Host,
    fd: std.posix.fd_t = -1,
    path: []u8,
    loop: *c.wl_event_loop,
    source: ?*c.wl_event_source = null,
    clients: std.ArrayListUnmanaged(*Client) = .{},

    /// Creates the socket (trying `$XDG_RUNTIME_DIR` first, then `/tmp`) and
    /// registers it with the Wayland event loop.
    pub fn init(
        gpa: std.mem.Allocator,
        host: Host,
        wayland_display: []const u8,
        loop: *c.wl_event_loop,
    ) !*IpcServer {
        const primary = try socketPath(gpa, primaryRuntimeDir(), wayland_display);
        defer gpa.free(primary);
        const fallback = try socketPath(gpa, "/tmp", wayland_display);
        defer gpa.free(fallback);

        var chosen: []const u8 = primary;
        const fd = createListeningSocket(primary) catch |primary_err| blk: {
            if (std.mem.eql(u8, primary, fallback)) return primary_err;
            chosen = fallback;
            break :blk try createListeningSocket(fallback);
        };
        errdefer std.posix.close(fd);

        const path = try gpa.dupe(u8, chosen);
        errdefer gpa.free(path);

        const self = try gpa.create(IpcServer);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .host = host,
            .fd = fd,
            .path = path,
            .loop = loop,
        };

        self.source = c.wl_event_loop_add_fd(
            loop,
            self.fd,
            c.WL_EVENT_READABLE,
            handleAccept,
            self,
        );
        if (self.source == null) return error.EventLoopAddFdFailed;

        return self;
    }

    pub fn deinit(self: *IpcServer) void {
        for (self.clients.items) |client| {
            if (client.source) |source| _ = c.wl_event_source_remove(source);
            std.posix.close(client.fd);
            self.gpa.destroy(client);
        }
        self.clients.deinit(self.gpa);

        if (self.source) |source| _ = c.wl_event_source_remove(source);
        if (self.fd >= 0) std.posix.close(self.fd);
        std.fs.cwd().deleteFile(self.path) catch {};
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    fn closeClient(self: *IpcServer, client: *Client) void {
        if (client.source) |source| _ = c.wl_event_source_remove(source);
        std.posix.close(client.fd);
        for (self.clients.items, 0..) |item, i| {
            if (item == client) {
                _ = self.clients.orderedRemove(i);
                break;
            }
        }
        self.gpa.destroy(client);
    }
};

pub fn socketPath(gpa: std.mem.Allocator, base_dir: []const u8, wayland_display: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(gpa, "sandwm-{s}.sock", .{wayland_display});
    defer gpa.free(name);
    return std.fs.path.join(gpa, &.{ base_dir, name });
}

fn primaryRuntimeDir() []const u8 {
    if (std.posix.getenv("XDG_RUNTIME_DIR")) |dir| {
        if (dir.len > 0) return dir;
    }
    return "/tmp";
}

fn createListeningSocket(path: []const u8) !std.posix.fd_t {
    const fd = try std.posix.socket(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
        0,
    );
    errdefer std.posix.close(fd);

    var addr = std.mem.zeroes(std.posix.sockaddr.un);
    addr.family = std.posix.AF.UNIX;
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);

    std.fs.cwd().deleteFile(path) catch {};
    const addr_len: std.posix.socklen_t = @intCast(
        @offsetOf(std.posix.sockaddr.un, "path") + path.len + 1,
    );
    try std.posix.bind(fd, @ptrCast(&addr), addr_len);
    errdefer std.fs.cwd().deleteFile(path) catch {};
    try std.posix.listen(fd, 16);
    // `eval` executes arbitrary Lua; keep the socket private even when the
    // /tmp fallback is used. (fchmod() on a socket inode is ignored by Linux,
    // so change the mode through the path.)
    std.posix.fchmodat(std.posix.AT.FDCWD, path, 0o600, 0) catch {};

    // Accept in an event-loop callback must never block.
    var flags: std.posix.O = @bitCast(@as(
        u32,
        @intCast(try std.posix.fcntl(fd, std.posix.F.GETFL, 0)),
    ));
    flags.NONBLOCK = true;
    _ = try std.posix.fcntl(fd, std.posix.F.SETFL, @as(u32, @bitCast(flags)));

    return fd;
}

fn handleAccept(fd: c_int, mask: c_uint, data: ?*anyopaque) callconv(.c) c_int {
    _ = fd;
    _ = mask;
    const self: *IpcServer = @ptrCast(@alignCast(data.?));

    while (true) {
        const client_fd = std.posix.accept(
            self.fd,
            null,
            null,
            std.posix.SOCK.CLOEXEC,
        ) catch |err| switch (err) {
            error.WouldBlock => return 0,
            else => return 0,
        };

        const client = self.gpa.create(Client) catch {
            std.posix.close(client_fd);
            return 0;
        };
        client.* = .{ .ipc = self, .fd = client_fd };

        client.source = c.wl_event_loop_add_fd(
            self.loop,
            client_fd,
            c.WL_EVENT_READABLE,
            handleClientReadable,
            client,
        );
        if (client.source == null) {
            std.posix.close(client_fd);
            self.gpa.destroy(client);
            return 0;
        }

        self.clients.append(self.gpa, client) catch {
            if (client.source) |source| _ = c.wl_event_source_remove(source);
            std.posix.close(client_fd);
            self.gpa.destroy(client);
            return 0;
        };
    }
}

fn handleClientReadable(fd: c_int, mask: c_uint, data: ?*anyopaque) callconv(.c) c_int {
    _ = mask;
    const client: *Client = @ptrCast(@alignCast(data.?));
    const self = client.ipc;

    if (client.len >= client.buffer.len) {
        self.closeClient(client);
        return 0;
    }

    const n = std.posix.read(fd, client.buffer[client.len..]) catch |err| {
        if (err == error.WouldBlock) return 0;
        self.closeClient(client);
        return 0;
    };
    if (n == 0) {
        self.closeClient(client);
        return 0;
    }
    client.len += n;

    const line_end = std.mem.indexOfScalar(u8, client.buffer[0..client.len], '\n');
    const line = if (line_end) |idx| client.buffer[0..idx] else blk: {
        if (client.len < client.buffer.len) return 0;
        break :blk client.buffer[0..client.len];
    };

    var response = std.ArrayList(u8).init(self.gpa);
    defer response.deinit();
    const action = dispatch(self.host, self.gpa, line, &response);

    if (response.items.len > 0) {
        var written: usize = 0;
        while (written < response.items.len) {
            const count = std.posix.write(fd, response.items[written..]) catch break;
            if (count == 0) break;
            written += count;
        }
        _ = std.posix.write(fd, "\n") catch 0;
    }

    self.closeClient(client);

    if (action == .quit) {
        self.host.vtable.quit(self.host.ctx);
    }
    return 0;
}
