const std = @import("std");
const c = @import("c.zig").c;
const Server = @import("server.zig").Server;

const usage =
    \\Usage: sandwm [options]
    \\
    \\Options:
    \\  -c <path>     load configuration from <path>
    \\  -s <command>  start <command> with WAYLAND_DISPLAY set to sandwm's socket
    \\  -h, --help    show this help
    \\
    \\Default keybindings (when no init.lua is loaded):
    \\  Alt+Escape    quit sandwm
    \\  Alt+Q         close the focused window
    \\  Alt+Tab       focus the next window
    \\
;

pub fn main() void {
    run() catch |err| {
        std.debug.print("sandwm: fatal error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run() !void {
    const gpa = std.heap.c_allocator;
    const argv = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, argv);

    var startup_cmd: ?[]const u8 = null;
    var config_path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-c")) {
            i += 1;
            if (i >= argv.len) {
                std.debug.print("{s}", .{usage});
                return error.MissingConfigPath;
            }
            config_path = argv[i];
        } else if (std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= argv.len) {
                std.debug.print("{s}", .{usage});
                return error.MissingStartupCommand;
            }
            startup_cmd = argv[i];
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try std.io.getStdOut().writeAll(usage);
            return;
        } else {
            std.debug.print("sandwm: unknown option '{s}'\n{s}", .{ arg, usage });
            return error.UnknownOption;
        }
    }

    c.wlr_log_init(@intCast(c.WLR_INFO), null);

    const server = try Server.init(gpa, startup_cmd, config_path);
    defer server.deinit();

    server.run();
}
