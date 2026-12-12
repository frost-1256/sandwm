//! The compositor core: owns the Wayland display, wlroots objects, the seat,
//! the scene graph and the list of mapped toplevels.
//!
//! This module deliberately keeps policy (focus order, keybindings) small and
//! separate from the protocol plumbing in output.zig / toplevel.zig / input.zig
//! so later phases (layouts, Lua configuration) can grow without rewrites.

const std = @import("std");
const c = @import("c.zig").c;
const input = @import("input.zig");
const output = @import("output.zig");
const toplevel = @import("toplevel.zig");

pub const CursorMode = enum {
    passthrough,
    move,
    resize,
};

pub const Server = struct {
    gpa: std.mem.Allocator,

    display: *c.wl_display = undefined,
    backend: *c.wlr_backend = undefined,
    renderer: *c.wlr_renderer = undefined,
    wlr_allocator: *c.wlr_allocator = undefined,

    compositor: *c.wlr_compositor = undefined,
    subcompositor: *c.wlr_subcompositor = undefined,
    data_device_manager: *c.wlr_data_device_manager = undefined,
    xdg_shell: *c.wlr_xdg_shell = undefined,

    output_layout: *c.wlr_output_layout = undefined,
    scene: *c.wlr_scene = undefined,
    scene_layout: *c.wlr_scene_output_layout = undefined,

    seat: *c.wlr_seat = undefined,
    cursor: *c.wlr_cursor = undefined,
    cursor_manager: *c.wlr_xcursor_manager = undefined,

    new_output: c.wl_listener = undefined,
    new_input: c.wl_listener = undefined,
    new_xdg_toplevel: c.wl_listener = undefined,
    new_xdg_popup: c.wl_listener = undefined,

    cursor_motion: c.wl_listener = undefined,
    cursor_motion_absolute: c.wl_listener = undefined,
    cursor_button: c.wl_listener = undefined,
    cursor_axis: c.wl_listener = undefined,
    cursor_frame: c.wl_listener = undefined,

    request_set_cursor: c.wl_listener = undefined,
    request_set_selection: c.wl_listener = undefined,

    outputs: std.ArrayListUnmanaged(*output.Output) = .{},
    keyboards: std.ArrayListUnmanaged(*input.Keyboard) = .{},
    mapped: std.ArrayListUnmanaged(*toplevel.Toplevel) = .{},

    focused: ?*toplevel.Toplevel = null,
    cursor_mode: CursorMode = .passthrough,
    grabbed: ?*toplevel.Toplevel = null,
    grab_x: f64 = 0,
    grab_y: f64 = 0,
    grab_geobox: c.wlr_box = undefined,
    resize_edges: u32 = 0,

    startup_cmd: ?[]const u8 = null,
    startup_child: ?std.process.Child = null,
    socket_name: ?[*:0]const u8 = null,
    shutting_down: bool = false,

    pub fn init(gpa: std.mem.Allocator, startup_cmd: ?[]const u8) !*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa };

        if (startup_cmd) |cmd| {
            self.startup_cmd = try gpa.dupe(u8, cmd);
        }
        errdefer if (self.startup_cmd) |cmd| gpa.free(cmd);
        errdefer {
            self.mapped.deinit(gpa);
            self.outputs.deinit(gpa);
            self.keyboards.deinit(gpa);
        }

        // The Wayland display owns the socket and the protocol globals.
        const display = c.wl_display_create() orelse return error.WaylandDisplayCreateFailed;
        self.display = display;
        errdefer c.wl_display_destroy(self.display);

        // Pick a backend from the environment (DRM, Wayland, headless, ...).
        const backend = c.wlr_backend_autocreate(
            c.wl_display_get_event_loop(self.display),
            null,
        );
        if (backend == null) return error.BackendCreateFailed;
        self.backend = backend;
        errdefer c.wlr_backend_destroy(self.backend);

        // Prefer GLES2 (wlroots tries it first unless WLR_RENDERER is set) and
        // fall back to whatever renderer the backend can provide.
        const renderer = c.wlr_renderer_autocreate(self.backend);
        if (renderer == null) return error.RendererCreateFailed;
        self.renderer = renderer;
        errdefer c.wlr_renderer_destroy(self.renderer);

        if (!c.wlr_renderer_init_wl_display(self.renderer, self.display)) {
            return error.RendererInitDisplayFailed;
        }

        const allocator = c.wlr_allocator_autocreate(self.backend, self.renderer);
        if (allocator == null) return error.AllocatorCreateFailed;
        self.wlr_allocator = allocator;
        errdefer c.wlr_allocator_destroy(self.wlr_allocator);

        const compositor = c.wlr_compositor_create(self.display, 5, self.renderer);
        if (compositor == null) return error.CompositorCreateFailed;
        self.compositor = compositor;

        const subcompositor = c.wlr_subcompositor_create(self.display);
        if (subcompositor == null) return error.SubcompositorCreateFailed;
        self.subcompositor = subcompositor;

        const data_device_manager = c.wlr_data_device_manager_create(self.display);
        if (data_device_manager == null) return error.DataDeviceManagerCreateFailed;
        self.data_device_manager = data_device_manager;

        // Output layout keeps track of monitor positions. The scene graph
        // handles rendering and damage tracking for us.
        const output_layout = c.wlr_output_layout_create(self.display);
        if (output_layout == null) return error.OutputLayoutCreateFailed;
        self.output_layout = output_layout;

        const scene = c.wlr_scene_create();
        if (scene == null) return error.SceneCreateFailed;
        self.scene = scene;
        errdefer c.wlr_scene_node_destroy(&self.scene.tree.node);

        const scene_layout = c.wlr_scene_attach_output_layout(
            self.scene,
            self.output_layout,
        ) orelse return error.SceneLayoutCreateFailed;
        self.scene_layout = scene_layout;

        // xdg-shell is the standard protocol for application windows.
        const xdg_shell = c.wlr_xdg_shell_create(self.display, 3);
        if (xdg_shell == null) return error.XdgShellCreateFailed;
        self.xdg_shell = xdg_shell;

        // Cursor + Xcursor theme manager. Even without a pointer device we
        // advertise the pointer capability so clients can create cursors.
        const cursor = c.wlr_cursor_create();
        if (cursor == null) return error.CursorCreateFailed;
        self.cursor = cursor;
        errdefer c.wlr_cursor_destroy(self.cursor);
        c.wlr_cursor_attach_output_layout(self.cursor, self.output_layout);

        const cursor_manager = c.wlr_xcursor_manager_create(null, 24);
        if (cursor_manager == null) return error.CursorManagerCreateFailed;
        self.cursor_manager = cursor_manager;
        errdefer c.wlr_xcursor_manager_destroy(self.cursor_manager);
        c.wlr_cursor_set_xcursor(self.cursor, self.cursor_manager, "default");

        const seat = c.wlr_seat_create(self.display, "seat0");
        if (seat == null) return error.SeatCreateFailed;
        self.seat = seat;

        self.installListeners();

        const socket = c.wl_display_add_socket_auto(self.display);
        if (socket == null) return error.WaylandSocketCreateFailed;
        self.socket_name = @ptrCast(socket);

        // Start the backend last: this enumerates outputs and inputs, so all
        // listeners must already be in place.
        if (!c.wlr_backend_start(self.backend)) return error.BackendStartFailed;

        _ = c.setenv("WAYLAND_DISPLAY", self.socket_name.?, 1);

        if (self.startup_cmd) |cmd| {
            var child = std.process.Child.init(&.{ "/bin/sh", "-c", cmd }, self.gpa);
            child.stdin_behavior = .Inherit;
            child.stdout_behavior = .Inherit;
            child.stderr_behavior = .Inherit;
            if (child.spawn()) |_| {
                self.startup_child = child;
            } else |err| {
                log(c.WLR_ERROR, "sandwm: failed to spawn startup command: {s}", .{@errorName(err)});
            }
        }

        log(c.WLR_INFO, "sandwm: listening on WAYLAND_DISPLAY={s}", .{std.mem.span(self.socket_name.?)});
        log(c.WLR_INFO, "sandwm: event loop starting", .{});

        return self;
    }

    fn installListeners(self: *Server) void {
        self.new_output.notify = output.handleNewOutput;
        c.wl_signal_add(&self.backend.events.new_output, &self.new_output);

        self.new_input.notify = input.handleNewInput;
        c.wl_signal_add(&self.backend.events.new_input, &self.new_input);

        self.new_xdg_toplevel.notify = toplevel.handleNewToplevel;
        c.wl_signal_add(&self.xdg_shell.events.new_toplevel, &self.new_xdg_toplevel);

        self.new_xdg_popup.notify = toplevel.handleNewPopup;
        c.wl_signal_add(&self.xdg_shell.events.new_popup, &self.new_xdg_popup);

        self.cursor_motion.notify = input.handleCursorMotion;
        c.wl_signal_add(&self.cursor.events.motion, &self.cursor_motion);
        self.cursor_motion_absolute.notify = input.handleCursorMotionAbsolute;
        c.wl_signal_add(&self.cursor.events.motion_absolute, &self.cursor_motion_absolute);
        self.cursor_button.notify = input.handleCursorButton;
        c.wl_signal_add(&self.cursor.events.button, &self.cursor_button);
        self.cursor_axis.notify = input.handleCursorAxis;
        c.wl_signal_add(&self.cursor.events.axis, &self.cursor_axis);
        self.cursor_frame.notify = input.handleCursorFrame;
        c.wl_signal_add(&self.cursor.events.frame, &self.cursor_frame);

        self.request_set_cursor.notify = input.handleRequestSetCursor;
        c.wl_signal_add(&self.seat.events.request_set_cursor, &self.request_set_cursor);
        self.request_set_selection.notify = input.handleRequestSetSelection;
        c.wl_signal_add(&self.seat.events.request_set_selection, &self.request_set_selection);

        const loop = c.wl_display_get_event_loop(self.display);
        _ = c.wl_event_loop_add_signal(loop, c.SIGINT, handleSignal, self);
        _ = c.wl_event_loop_add_signal(loop, c.SIGTERM, handleSignal, self);
    }

    pub fn run(self: *Server) void {
        c.wl_display_run(self.display);
    }

    pub fn deinit(self: *Server) void {
        self.shutting_down = true;

        // Tear down clients first: this drops every xdg_toplevel and lets the
        // toplevel destroy handlers unlink themselves while the seat is alive.
        c.wl_display_destroy_clients(self.display);

        // The startup command (usually a terminal) may be waiting for the
        // compositor socket; disconnect happened above. Ask it to exit, then
        // make sure it cannot keep the compositor alive.
        if (self.startup_child) |*child| {
            _ = std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
            std.Thread.sleep(100 * std.time.ns_per_ms);
            _ = std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
            _ = child.wait() catch {};
            self.startup_child = null;
        }

        c.wl_list_remove(&self.new_output.link);
        c.wl_list_remove(&self.new_input.link);
        c.wl_list_remove(&self.new_xdg_toplevel.link);
        c.wl_list_remove(&self.new_xdg_popup.link);
        c.wl_list_remove(&self.cursor_motion.link);
        c.wl_list_remove(&self.cursor_motion_absolute.link);
        c.wl_list_remove(&self.cursor_button.link);
        c.wl_list_remove(&self.cursor_axis.link);
        c.wl_list_remove(&self.cursor_frame.link);
        c.wl_list_remove(&self.request_set_cursor.link);
        c.wl_list_remove(&self.request_set_selection.link);

        c.wlr_scene_node_destroy(&self.scene.tree.node);
        c.wlr_xcursor_manager_destroy(self.cursor_manager);
        c.wlr_cursor_destroy(self.cursor);
        c.wlr_allocator_destroy(self.wlr_allocator);
        c.wlr_renderer_destroy(self.renderer);
        c.wlr_backend_destroy(self.backend);
        c.wl_display_destroy(self.display);

        self.mapped.deinit(self.gpa);
        self.outputs.deinit(self.gpa);
        self.keyboards.deinit(self.gpa);

        if (self.startup_cmd) |cmd| self.gpa.free(cmd);

        self.gpa.destroy(self);
    }

    /// Give keyboard focus to `toplevel`, raise it in the scene and remember it
    /// as the most recently used window.
    pub fn focusToplevel(self: *Server, maybe_toplevel: ?*toplevel.Toplevel) void {
        const t = maybe_toplevel orelse return;
        if (self.focused == t) return;

        if (self.seat.keyboard_state.focused_surface) |prev_surface| {
            const prev = c.wlr_xdg_toplevel_try_from_wlr_surface(prev_surface);
            if (prev != null) _ = c.wlr_xdg_toplevel_set_activated(prev, false);
        }

        c.wlr_scene_node_raise_to_top(&t.scene_tree.node);

        // Keep the MRU order: the focused toplevel is always at the end.
        for (self.mapped.items, 0..) |item, i| {
            if (item == t) {
                _ = self.mapped.orderedRemove(i);
                break;
            }
        }
        self.mapped.append(self.gpa, t) catch |err| {
            log(c.WLR_ERROR, "sandwm: failed to track focused toplevel: {s}", .{@errorName(err)});
            return;
        };

        _ = c.wlr_xdg_toplevel_set_activated(t.xdg_toplevel, true);
        const keyboard = c.wlr_seat_get_keyboard(self.seat);
        if (keyboard != null) {
            const kb: *c.wlr_keyboard = @ptrCast(keyboard);
            c.wlr_seat_keyboard_notify_enter(
                self.seat,
                t.xdg_surface.surface,
                &kb.keycodes,
                kb.num_keycodes,
                &kb.modifiers,
            );
        }
        self.focused = t;
    }

    /// Remove a toplevel from the MRU list and clear focus if it was focused.
    pub fn forgetToplevel(self: *Server, t: *toplevel.Toplevel) void {
        for (self.mapped.items, 0..) |item, i| {
            if (item == t) {
                _ = self.mapped.orderedRemove(i);
                break;
            }
        }
        if (self.focused == t) {
            self.focused = null;
            c.wlr_seat_keyboard_clear_focus(self.seat);
        }
        if (self.grabbed == t) self.resetCursorMode();
    }

    /// Alt+Tab: cycle through mapped windows in MRU order.
    pub fn cycleFocus(self: *Server) void {
        const count = self.mapped.items.len;
        if (count == 0) return;

        var next_index: usize = count - 1;
        if (self.focused) |focused| {
            for (self.mapped.items, 0..) |item, i| {
                if (item == focused) {
                    next_index = (i + 1) % count;
                    break;
                }
            }
        }
        self.focusToplevel(self.mapped.items[next_index]);
    }

    /// Alt+Q: politely ask the focused client to close.
    pub fn closeFocused(self: *Server) void {
        if (self.focused) |t| c.wlr_xdg_toplevel_send_close(t.xdg_toplevel);
    }

    pub fn beginInteractive(self: *Server, t: *toplevel.Toplevel, mode: CursorMode, edges: u32) void {
        self.grabbed = t;
        self.cursor_mode = mode;

        if (mode == .move) {
            self.grab_x = self.cursor.x - @as(f64, @floatFromInt(t.scene_tree.node.x));
            self.grab_y = self.cursor.y - @as(f64, @floatFromInt(t.scene_tree.node.y));
        } else {
            const geo = t.xdg_surface.geometry;
            const border_x = @as(f64, @floatFromInt(t.scene_tree.node.x + geo.x)) +
                (if ((edges & @as(u32, @intCast(c.WLR_EDGE_RIGHT))) != 0)
                    @as(f64, @floatFromInt(geo.width))
                else
                    0);
            const border_y = @as(f64, @floatFromInt(t.scene_tree.node.y + geo.y)) +
                (if ((edges & @as(u32, @intCast(c.WLR_EDGE_BOTTOM))) != 0)
                    @as(f64, @floatFromInt(geo.height))
                else
                    0);
            self.grab_x = self.cursor.x - border_x;
            self.grab_y = self.cursor.y - border_y;

            self.grab_geobox = geo;
            self.grab_geobox.x += t.scene_tree.node.x;
            self.grab_geobox.y += t.scene_tree.node.y;
            self.resize_edges = edges;
        }
    }

    pub fn resetCursorMode(self: *Server) void {
        self.cursor_mode = .passthrough;
        self.grabbed = null;
    }
};

fn handleSignal(signal: c_int, data: ?*anyopaque) callconv(.c) c_int {
    const self: *Server = @ptrCast(@alignCast(data.?));
    log(c.WLR_INFO, "sandwm: received signal {d}, shutting down", .{signal});
    c.wl_display_terminate(self.display);
    return 0;
}

pub fn log(importance: c_int, comptime fmt: []const u8, args: anytype) void {
    // _wlr_log is the function behind the wlr_log() macro. A small Zig
    // wrapper keeps our call sites tidy without hiding wlroots' logger.
    const msg = std.fmt.allocPrintZ(std.heap.c_allocator, fmt, args) catch return;
    defer std.heap.c_allocator.free(msg);
    c._wlr_log(@intCast(importance), "%s", msg.ptr);
}
