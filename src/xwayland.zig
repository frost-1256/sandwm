//! `xwayland-satellite` lifecycle management.
//!
//! sandwm stays a Wayland-only compositor; when `sand.xwayland` is enabled we
//! start `xwayland-satellite` as a child process and export `DISPLAY` so every
//! application spawned through `sand.spawn`, `sand.spawn_once` or `-s` can talk
//! to X11 transparently.
//!
//! The manager is deliberately independent from the rest of the compositor so
//! display-number selection and the missing-binary fallback can be unit tested
//! without a Wayland display.

const std = @import("std");
const c = @import("c.zig").c;

pub const MAX_DISPLAYS: u8 = 64;
const X11_SOCKET_DIR = "/tmp/.X11-unix";

/// Parses an xdg-style display spec (`":0"`, `":12"`) into its number.
pub fn parseDisplayNumber(spec: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, spec, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != ':') return null;
    const number = std.fmt.parseInt(u8, trimmed[1..], 10) catch return null;
    if (number >= MAX_DISPLAYS) return null;
    return number;
}

/// Returns true when the X11 socket (or its lock file) for `number` exists.
pub fn displayInUse(number: u8) bool {
    var socket_buf: [64]u8 = undefined;
    if (std.fmt.bufPrint(&socket_buf, X11_SOCKET_DIR ++ "/X{d}", .{number})) |socket_path| {
        if (std.fs.cwd().access(socket_path, .{})) |_| {
            return true;
        } else |err| {
            if (err != error.FileNotFound) return true;
        }
    } else |_| {}

    var lock_buf: [64]u8 = undefined;
    if (std.fmt.bufPrint(&lock_buf, "/tmp/.X{d}-lock", .{number})) |lock_path| {
        if (std.fs.cwd().access(lock_path, .{})) |_| {
            return true;
        } else |err| {
            if (err != error.FileNotFound) return true;
        }
    } else |_| {}

    return false;
}

/// Picks the smallest display number >= `start` that is not present in
/// `in_use`. Pure helper so the selection logic is unit-testable.
pub fn selectFreeDisplay(in_use: []const u8, start: u8) ?u8 {
    var number = start;
    while (number < MAX_DISPLAYS) : (number += 1) {
        if (std.mem.indexOfScalar(u8, in_use, number) == null) return number;
    }
    return null;
}

/// Scans `/tmp/.X11-unix` and the X lock files for a free display number.
pub fn findFreeDisplay(start: u8) ?u8 {
    var in_use: [MAX_DISPLAYS]u8 = undefined;
    var count: usize = 0;
    var number: u8 = 0;
    while (number < MAX_DISPLAYS) : (number += 1) {
        if (displayInUse(number)) {
            in_use[count] = number;
            count += 1;
        }
    }
    return selectFreeDisplay(in_use[0..count], start);
}

/// Owns the `xwayland-satellite` child process and the `DISPLAY` environment
/// variable it exports.
pub const XwaylandManager = struct {
    gpa: std.mem.Allocator,
    child: ?std.process.Child = null,
    display_number: ?u8 = null,
    display_buf: [16]u8 = undefined,
    display_len: usize = 0,
    binary: ?[]u8 = null,
    explicit_display: bool = false,
    saved_display: ?[]u8 = null,
    display_exported: bool = false,

    pub fn init(gpa: std.mem.Allocator) XwaylandManager {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *XwaylandManager) void {
        self.stop();
    }

    pub fn isRunning(self: *const XwaylandManager) bool {
        return self.child != null;
    }

    /// The active `":n"` display, or null when Xwayland is not running.
    pub fn display(self: *const XwaylandManager) ?[]const u8 {
        if (self.child == null or self.display_number == null) return null;
        return self.display_buf[0..self.display_len];
    }

    pub fn displayNumber(self: *const XwaylandManager) ?u8 {
        return self.display_number;
    }

    pub fn binaryName(self: *const XwaylandManager) ?[]const u8 {
        return self.binary;
    }

    /// Starts `xwayland-satellite [display]` and exports `DISPLAY`.
    ///
    /// Returns false (without crashing) when the display range is exhausted or
    /// when the binary cannot be spawned; callers keep running as a pure
    /// Wayland compositor in that case.
    pub fn start(self: *XwaylandManager, display_override: ?[]const u8, binary: []const u8) bool {
        if (self.child != null) return true;
        if (binary.len == 0) {
            logWlr(c.WLR_ERROR, "sandwm: xwayland binary is empty, Xwayland disabled", .{});
            return false;
        }

        var explicit = false;
        var number: u8 = undefined;
        if (display_override) |spec| {
            if (parseDisplayNumber(spec)) |parsed| {
                number = parsed;
                explicit = true;
            } else {
                logWlr(
                    c.WLR_ERROR,
                    "sandwm: invalid xwayland display '{s}', auto-detecting instead",
                    .{spec},
                );
                number = findFreeDisplay(0) orelse return false;
            }
        } else {
            number = findFreeDisplay(0) orelse {
                logWlr(c.WLR_ERROR, "sandwm: no free X11 display number found", .{});
                return false;
            };
        }

        const display_str = std.fmt.bufPrint(&self.display_buf, ":{d}", .{number}) catch return false;
        self.display_len = display_str.len;

        var argv = [_][]const u8{ binary, display_str };
        var child = std.process.Child.init(&argv, self.gpa);
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Inherit;
        child.stderr_behavior = .Inherit;
        child.spawn() catch |err| {
            logWlr(
                c.WLR_ERROR,
                "sandwm: failed to start xwayland-satellite '{s}': {s} (continuing without Xwayland)",
                .{ binary, @errorName(err) },
            );
            self.display_len = 0;
            return false;
        };
        child.waitForSpawn() catch |err| {
            logWlr(
                c.WLR_ERROR,
                "sandwm: failed to start xwayland-satellite '{s}': {s} (continuing without Xwayland)",
                .{ binary, @errorName(err) },
            );
            _ = child.wait() catch {};
            self.display_len = 0;
            return false;
        };

        self.binary = self.gpa.dupe(u8, binary) catch null;
        self.child = child;
        self.display_number = number;
        self.explicit_display = explicit;
        self.exportDisplay(display_str);

        logWlr(c.WLR_INFO, "sandwm: xwayland-satellite started on DISPLAY={s} (pid {d})", .{
            display_str,
            child.id,
        });
        return true;
    }

    /// Sends SIGTERM, waits for the child and reaps it so no zombie remains.
    pub fn stop(self: *XwaylandManager) void {
        if (self.child) |*child| {
            _ = std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
            std.Thread.sleep(50 * std.time.ns_per_ms);
            _ = std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
            _ = child.wait() catch {};
            self.child = null;
            logWlr(c.WLR_INFO, "sandwm: xwayland-satellite stopped", .{});
        }

        self.display_number = null;
        self.display_len = 0;
        self.explicit_display = false;
        if (self.binary) |value| {
            self.gpa.free(value);
            self.binary = null;
        }
        if (self.display_exported) {
            self.restoreDisplayEnv();
            self.display_exported = false;
        }
    }

    /// Applies a (re)loaded configuration. Starts, stops or restarts the
    /// satellite only when the effective settings changed.
    pub fn sync(
        self: *XwaylandManager,
        enabled: bool,
        binary: []const u8,
        display_override: ?[]const u8,
    ) void {
        if (!enabled) {
            if (self.child != null) self.stop();
            return;
        }
        if (self.child != null and self.matches(binary, display_override)) return;
        if (self.child != null) self.stop();
        _ = self.start(display_override, binary);
    }

    fn matches(self: *const XwaylandManager, binary: []const u8, display_override: ?[]const u8) bool {
        const current_binary = self.binary orelse return false;
        if (!std.mem.eql(u8, current_binary, binary)) return false;

        if (display_override) |spec| {
            if (!self.explicit_display) return false;
            const wanted = parseDisplayNumber(spec) orelse return false;
            return self.display_number == wanted;
        }
        return !self.explicit_display;
    }

    fn exportDisplay(self: *XwaylandManager, display_str: []const u8) void {
        if (std.posix.getenv("DISPLAY")) |old| {
            if (self.saved_display == null) {
                self.saved_display = self.gpa.dupe(u8, old) catch null;
            }
        }

        var buf: [32]u8 = undefined;
        const z = std.fmt.bufPrintZ(&buf, "{s}", .{display_str}) catch return;
        if (c.setenv("DISPLAY", z.ptr, 1) != 0) {
            logWlr(c.WLR_ERROR, "sandwm: failed to export DISPLAY={s}", .{display_str});
            return;
        }
        self.display_exported = true;
    }

    fn restoreDisplayEnv(self: *XwaylandManager) void {
        if (self.saved_display) |old| {
            defer {
                self.gpa.free(old);
                self.saved_display = null;
            }
            var buf: [256]u8 = undefined;
            if (old.len < buf.len) {
                @memcpy(buf[0..old.len], old);
                buf[old.len] = 0;
                const z: [*:0]const u8 = @ptrCast(buf[0..old.len :0]);
                _ = c.setenv("DISPLAY", z, 1);
                return;
            }
        }
        _ = c.unsetenv("DISPLAY");
    }
};

fn logWlr(importance: c_int, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrintZ(std.heap.c_allocator, fmt, args) catch return;
    defer std.heap.c_allocator.free(msg);
    c._wlr_log(@intCast(importance), "%s", msg.ptr);
}
