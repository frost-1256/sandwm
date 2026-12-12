//! Linux inotify directory watcher integrated into Wayland's `wl_event_loop`.
//!
//! Watching the parent directory rather than the file inode directly ensures
//! atomic editor saves (write temp file + rename over target) and delete+create
//! workflows reliably trigger config reloads.

const std = @import("std");
const c = @import("c.zig").c;

const IN = std.os.linux.IN;
const inotify_event = std.os.linux.inotify_event;

pub const Callback = *const fn (ctx: *anyopaque) void;

pub const Watcher = struct {
    gpa: std.mem.Allocator,
    inotify_fd: i32,
    watch_fd: i32,
    event_source: *c.wl_event_source,
    dir_path: []u8,
    target_filename: []u8,
    ctx: *anyopaque,
    on_change: Callback,

    pub fn init(
        gpa: std.mem.Allocator,
        loop: *c.wl_event_loop,
        file_path: []const u8,
        ctx: *anyopaque,
        on_change: Callback,
    ) !*Watcher {
        const dir = std.fs.path.dirname(file_path) orelse ".";
        const base = std.fs.path.basename(file_path);

        const dir_path = try gpa.dupe(u8, dir);
        errdefer gpa.free(dir_path);

        const target_filename = try gpa.dupe(u8, base);
        errdefer gpa.free(target_filename);

        const fd = try std.posix.inotify_init1(IN.NONBLOCK | IN.CLOEXEC);
        errdefer std.posix.close(fd);

        const mask: u32 = IN.CLOSE_WRITE | IN.MOVED_TO | IN.CREATE;
        const wd = try std.posix.inotify_add_watch(fd, dir_path, mask);
        errdefer std.posix.inotify_rm_watch(fd, wd);

        const self = try gpa.create(Watcher);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .inotify_fd = fd,
            .watch_fd = wd,
            .event_source = undefined,
            .dir_path = dir_path,
            .target_filename = target_filename,
            .ctx = ctx,
            .on_change = on_change,
        };

        const source = c.wl_event_loop_add_fd(
            loop,
            fd,
            @intCast(c.WL_EVENT_READABLE),
            handleFdReadable,
            self,
        ) orelse return error.EventSourceCreateFailed;
        self.event_source = source;

        return self;
    }

    pub fn deinit(self: *Watcher) void {
        _ = c.wl_event_source_remove(self.event_source);
        std.posix.inotify_rm_watch(self.inotify_fd, self.watch_fd);
        std.posix.close(self.inotify_fd);
        self.gpa.free(self.dir_path);
        self.gpa.free(self.target_filename);
        self.gpa.destroy(self);
    }

    fn handleFdReadable(fd: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
        _ = mask;
        const self: *Watcher = @ptrCast(@alignCast(data.?));

        var buf: [4096]u8 align(@alignOf(inotify_event)) = undefined;
        var matched = false;

        while (true) {
            const bytes_read = std.posix.read(@intCast(fd), &buf) catch |err| switch (err) {
                error.WouldBlock => break,
                else => break,
            };
            if (bytes_read == 0) break;

            var offset: usize = 0;
            while (offset + @sizeOf(inotify_event) <= bytes_read) {
                const ev: *const inotify_event = @ptrCast(@alignCast(&buf[offset]));
                const name_start = offset + @sizeOf(inotify_event);
                const event_end = name_start + ev.len;
                if (event_end > bytes_read) break;

                if (ev.len > 0 and (ev.mask & (IN.CLOSE_WRITE | IN.MOVED_TO | IN.CREATE)) != 0) {
                    const name_raw = buf[name_start..event_end];
                    const name = std.mem.sliceTo(name_raw, 0);
                    if (std.mem.eql(u8, name, self.target_filename)) {
                        matched = true;
                    }
                }
                offset = event_end;
            }
        }

        if (matched) {
            self.on_change(self.ctx);
        }
        return 0;
    }
};
