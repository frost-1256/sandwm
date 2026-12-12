//! `sandctl` — control a running sandwm instance over its Unix socket.
//!
//! Usage:
//!   SANDWM_SOCKET=/run/user/1000/sandwm-wayland-0.sock sandctl workspaces
//!   sandctl --socket /tmp/sandwm-wayland-0.sock layout master
//!
//! The server answers with one JSON object per line. `sandctl` prints the
//! response verbatim and exits non-zero when `"ok"` is false or the socket
//! cannot be reached.

const std = @import("std");

const usage =
    \\Usage: sandctl [--socket <path>] <command> [args...]
    \\
    \\Commands:
    \\  reload              reload init.lua (safe rollback on errors)
    \\  layout <name|cycle> switch the active workspace layout
    \\  workspace <1-9>     switch the active workspace
    \\  workspaces          JSON: every workspace (id, active, layout, window_count)
    \\  windows             JSON: managed windows (id, app_id, title, workspace, floating, maximized, focused)
    \\  xwayland            JSON: Xwayland integration state
    \\  fullscreen          toggle fullscreen for the focused window
    \\  maximize            toggle maximize for the focused window
    \\  eval <lua_code>     evaluate Lua in the running VM and return the result
    \\  quit                cleanly terminate the compositor
    \\
    \\The socket is read from $SANDWM_SOCKET unless --socket is given.
    \\
;

pub fn main() void {
    run() catch |err| {
        std.debug.print("sandctl: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run() !void {
    const gpa = std.heap.c_allocator;
    const argv = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, argv);

    var socket_override: ?[]const u8 = null;
    var command_start: ?usize = null;

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try std.io.getStdOut().writeAll(usage);
            return;
        }
        if (std.mem.eql(u8, arg, "--socket")) {
            i += 1;
            if (i >= argv.len) {
                std.debug.print("sandctl: --socket requires a path\n{s}", .{usage});
                std.process.exit(1);
            }
            socket_override = argv[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--socket=")) {
            socket_override = arg["--socket=".len..];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            std.debug.print("sandctl: unknown option '{s}'\n{s}", .{ arg, usage });
            std.process.exit(1);
        }
        command_start = i;
        break;
    }

    const start = command_start orelse {
        std.debug.print("{s}", .{usage});
        std.process.exit(1);
    };

    const socket_path = socket_override orelse std.posix.getenv("SANDWM_SOCKET") orelse {
        std.debug.print(
            "sandctl: SANDWM_SOCKET is not set; pass --socket <path> or run sandctl from a child of sandwm\n",
            .{},
        );
        std.process.exit(1);
    };

    // Join the remaining arguments with single spaces. This keeps
    // `sandctl eval "return 1 + 2"` and `sandctl layout master` working the
    // same way while allowing unquoted multi-word eval snippets.
    var line = std.ArrayList(u8).init(gpa);
    defer line.deinit();
    for (argv[start..], 0..) |arg, arg_index| {
        if (arg_index != 0) try line.append(' ');
        try line.appendSlice(arg);
    }
    if (line.items.len == 0) {
        std.debug.print("{s}", .{usage});
        std.process.exit(1);
    }
    try line.append('\n');

    var stream = std.net.connectUnixSocket(socket_path) catch |err| {
        std.debug.print("sandctl: cannot connect to '{s}': {s}\n", .{
            socket_path,
            @errorName(err),
        });
        std.process.exit(1);
    };
    defer stream.close();

    try stream.writeAll(line.items);

    var response = std.ArrayList(u8).init(gpa);
    defer response.deinit();

    var buf: [4096]u8 = undefined;
    while (true) {
        const n = stream.read(&buf) catch |err| {
            std.debug.print("sandctl: read failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        if (n == 0) break;
        try response.appendSlice(buf[0..n]);
        if (response.items.len > 4 * 1024 * 1024) break;
    }

    const trimmed = std.mem.trim(u8, response.items, " \t\r\n");
    if (trimmed.len == 0) {
        std.debug.print("sandctl: empty response from compositor\n", .{});
        std.process.exit(1);
    }

    const stdout = std.io.getStdOut();
    try stdout.writeAll(trimmed);
    try stdout.writeAll("\n");

    if (!responseIsOk(gpa, trimmed)) std.process.exit(1);
}

fn responseIsOk(gpa: std.mem.Allocator, json: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json, .{}) catch return false;
    defer parsed.deinit();

    switch (parsed.value) {
        .object => |obj| {
            const ok = obj.get("ok") orelse return false;
            return switch (ok) {
                .bool => |value| value,
                else => false,
            };
        },
        else => return false,
    }
}
