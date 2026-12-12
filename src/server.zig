//! The compositor core: owns the Wayland display, wlroots objects, the seat,
//! the scene graph and the list of mapped toplevels.
//!
//! This module deliberately keeps policy (focus order, keybindings) small and
//! separate from the protocol plumbing in output.zig / toplevel.zig / input.zig
//! so later phases (layouts, Lua configuration) can grow without rewrites.

const std = @import("std");
const c = @import("c.zig").c;
const animation = @import("animation.zig");
const config_mod = @import("config.zig");
const decoration_mod = @import("decoration.zig");
const engine_mod = @import("script/engine.zig");
const gles2_mod = @import("render/gles2.zig");
const ipc_mod = @import("ipc.zig");
const layer_mod = @import("layer.zig");
const layout_mod = @import("layout/engine.zig");
const floating_layout = @import("layout/floating.zig");
const layout_types = @import("layout/types.zig");
const luajit_mod = @import("script/luajit.zig");
const protocols_mod = @import("protocols.zig");
const runtime_mod = @import("script/runtime.zig");
const watcher_mod = @import("watcher.zig");
const workspace_mod = @import("workspace.zig");
const xwayland_mod = @import("xwayland.zig");
const input = @import("input.zig");
const output = @import("output.zig");
const toplevel = @import("toplevel.zig");

const ConfigRuntime = runtime_mod.ConfigRuntime;
const HostApi = engine_mod.HostApi;
const LogLevel = engine_mod.LogLevel;
const LuaJitEngine = luajit_mod.LuaJitEngine;
const Watcher = watcher_mod.Watcher;

pub const CursorMode = enum {
    passthrough,
    move,
    resize,
};

pub const DecPressState = struct {
    toplevel_id: u64,
    hit_id: []u8,
    press_x: f64,
    press_y: f64,
    press_time_ms: u32,
    button: u32,
    drag: bool,
    dragging: bool = false,
};

pub const DecClickRecord = struct {
    toplevel_id: u64,
    hit_id: []u8,
    time_ms: u32,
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
    layer_shell: *c.wlr_layer_shell_v1 = undefined,

    output_layout: *c.wlr_output_layout = undefined,
    scene: *c.wlr_scene = undefined,
    scene_layout: *c.wlr_scene_output_layout = undefined,
    /// Root children are kept in a fixed stacking order:
    /// background layers, bottom layers, windows, top layers, overlay layers.
    windows_tree: *c.wlr_scene_tree = undefined,
    layer_trees: [layer_mod.LAYER_COUNT]*c.wlr_scene_tree = undefined,

    seat: *c.wlr_seat = undefined,
    cursor: *c.wlr_cursor = undefined,
    cursor_manager: *c.wlr_xcursor_manager = undefined,

    new_output: c.wl_listener = undefined,
    new_input: c.wl_listener = undefined,
    new_xdg_toplevel: c.wl_listener = undefined,
    new_xdg_popup: c.wl_listener = undefined,
    new_layer_surface: c.wl_listener = undefined,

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
    toplevels: std.ArrayListUnmanaged(*toplevel.Toplevel) = .{},
    layer_surfaces: std.ArrayListUnmanaged(*layer_mod.LayerSurface) = .{},

    workspaces: workspace_mod.Manager = undefined,
    workspaces_initialized: bool = false,
    applied_default_layout: ?[]u8 = null,
    arranging: bool = false,
    arrange_pending: bool = false,

    focused: ?*toplevel.Toplevel = null,
    /// Layer surface that currently owns keyboard focus (fuzzel etc.). The
    /// toplevel in `focused` is kept so focus can be restored on unmap.
    focused_layer: ?*layer_mod.LayerSurface = null,
    /// Caches the id of a hovered toplevel that evaluated focus-follows-mouse to
    /// `false` so pointer motion inside the same window does not re-invoke Lua.
    last_hover_toplevel_id: ?u64 = null,
    cursor_mode: CursorMode = .passthrough,
    grabbed: ?*toplevel.Toplevel = null,
    grab_x: f64 = 0,
    grab_y: f64 = 0,
    grab_geobox: c.wlr_box = undefined,
    resize_edges: u32 = 0,
    dec_press: ?DecPressState = null,
    dec_last_click: ?DecClickRecord = null,
    /// True while an edge/corner drag started by a decoration press is active;
    /// the matching button release must not be forwarded to the client.
    dec_resize: bool = false,
    /// True while the pointer currently shows a resize-edge cursor.
    edge_cursor_active: bool = false,

    startup_cmd: ?[]const u8 = null,
    startup_child: ?std.process.Child = null,
    socket_name: ?[*:0]const u8 = null,
    shutting_down: bool = false,

    xwayland: xwayland_mod.XwaylandManager = undefined,
    /// Commands already launched by `sand.spawn_once`; shared across hot
    /// reloads so a new Lua state does not restart autostart programs.
    spawn_once_seen: std.StringHashMapUnmanaged(void) = .{},

    runtime: ConfigRuntime = undefined,
    watcher: ?*Watcher = null,
    ipc: ?*ipc_mod.IpcServer = null,
    gles2: ?*gles2_mod.Gles2Renderer = null,
    protocols: protocols_mod.ProtocolManager = .{},
    animator: animation.Engine = .{},
    sigint_source: ?*c.wl_event_source = null,
    sigterm_source: ?*c.wl_event_source = null,
    sigusr1_source: ?*c.wl_event_source = null,
    next_toplevel_id: u64 = 1,

    pub fn init(
        gpa: std.mem.Allocator,
        startup_cmd: ?[]const u8,
        cli_config_path: ?[]const u8,
    ) !*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa };
        self.xwayland = xwayland_mod.XwaylandManager.init(gpa);
        errdefer self.xwayland.deinit();

        self.runtime = try ConfigRuntime.init(gpa, self.hostApi(), LuaJitEngine.create);
        errdefer self.runtime.deinit();

        if (startup_cmd) |cmd| {
            self.startup_cmd = try gpa.dupe(u8, cmd);
        }
        errdefer if (self.startup_cmd) |cmd| gpa.free(cmd);
        errdefer {
            self.toplevels.deinit(gpa);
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

        const compositor = c.wlr_compositor_create(self.display, 6, self.renderer);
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

        // Fixed stacking order: background, bottom, windows, top, overlay.
        // Toplevels live in their own subtree so raising a focused window
        // never lifts it above bars or launchers.
        const background_tree = c.wlr_scene_tree_create(&self.scene.tree) orelse
            return error.SceneTreeCreateFailed;
        const bottom_tree = c.wlr_scene_tree_create(&self.scene.tree) orelse
            return error.SceneTreeCreateFailed;
        self.windows_tree = c.wlr_scene_tree_create(&self.scene.tree) orelse
            return error.SceneTreeCreateFailed;
        const top_tree = c.wlr_scene_tree_create(&self.scene.tree) orelse
            return error.SceneTreeCreateFailed;
        const overlay_tree = c.wlr_scene_tree_create(&self.scene.tree) orelse
            return error.SceneTreeCreateFailed;
        self.layer_trees[layer_mod.LAYER_BACKGROUND] = background_tree;
        self.layer_trees[layer_mod.LAYER_BOTTOM] = bottom_tree;
        self.layer_trees[layer_mod.LAYER_TOP] = top_tree;
        self.layer_trees[layer_mod.LAYER_OVERLAY] = overlay_tree;

        // xdg-shell is the standard protocol for application windows.
        const xdg_shell = c.wlr_xdg_shell_create(self.display, 7);
        if (xdg_shell == null) return error.XdgShellCreateFailed;
        self.xdg_shell = xdg_shell;

        // wlr-layer-shell (waybar, swaybg, fuzzel, notifications, ...).
        const layer_shell = c.wlr_layer_shell_v1_create(self.display, 5);
        if (layer_shell == null) return error.LayerShellCreateFailed;
        self.layer_shell = layer_shell;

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
        try self.initConfig(cli_config_path);
        errdefer if (self.watcher) |w| {
            w.deinit();
            self.watcher = null;
        };

        if (c.wlr_renderer_is_gles2(self.renderer)) {
            self.gles2 = gles2_mod.Gles2Renderer.init(
                gpa,
                self.renderer,
                self.runtime.config.style.custom_shader,
            ) catch |err| blk: {
                log(c.WLR_ERROR, "sandwm: failed to initialize GLES2 custom renderer, falling back to scene: {s}", .{@errorName(err)});
                break :blk null;
            };
        } else {
            log(c.WLR_INFO, "sandwm: non-GLES2 renderer detected, using wlr_scene fallback", .{});
        }
        errdefer if (self.gles2) |g| {
            g.deinit();
            self.gles2 = null;
        };
        if (self.gles2) |g| {
            g.syncNamedShaders(self.runtime.config.named_shaders.items);
        }

        // Workspaces own their layout selection; seed each one from the
        // active configuration after the initial config load.
        self.workspaces = try workspace_mod.Manager.init(
            gpa,
            self.runtime.config.layout.default_layout,
        );
        self.workspaces_initialized = true;
        errdefer {
            self.workspaces.deinit();
            self.workspaces_initialized = false;
        }
        self.applied_default_layout = try gpa.dupe(
            u8,
            self.runtime.config.layout.default_layout,
        );
        errdefer if (self.applied_default_layout) |name| gpa.free(name);
        self.runtime.setApplyCallback(self, handleConfigApplied);

        try self.protocols.init(self);
        errdefer self.protocols.deinit();

        const socket = c.wl_display_add_socket_auto(self.display);
        if (socket == null) return error.WaylandSocketCreateFailed;
        self.socket_name = @ptrCast(socket);

        // Start the backend last: this enumerates outputs and inputs, so all
        // listeners must already be in place.
        if (!c.wlr_backend_start(self.backend)) return error.BackendStartFailed;

        _ = c.setenv("WAYLAND_DISPLAY", self.socket_name.?, 1);

        // IPC socket: `$XDG_RUNTIME_DIR/sandwm-<WAYLAND_DISPLAY>.sock` (or
        // /tmp). Children inherit SANDWM_SOCKET so nested clients can find it.
        const event_loop = c.wl_display_get_event_loop(self.display) orelse
            return error.EventLoopMissing;
        self.ipc = ipc_mod.IpcServer.init(
            self.gpa,
            self.ipcHost(),
            std.mem.span(self.socket_name.?),
            event_loop,
        ) catch |err| blk: {
            log(c.WLR_ERROR, "sandwm: failed to start IPC server: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (self.ipc) |ipc| {
            if (self.gpa.dupeZ(u8, ipc.path)) |socket_z| {
                _ = c.setenv("SANDWM_SOCKET", socket_z.ptr, 1);
                self.gpa.free(socket_z);
            } else |_| {}
            log(c.WLR_INFO, "sandwm: IPC listening on {s}", .{ipc.path});
        }

        // Start Xwayland before the optional startup command so `-s` children
        // inherit a usable DISPLAY on their very first launch.
        self.syncXwayland();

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

        self.new_layer_surface.notify = layer_mod.handleNewLayerSurface;
        c.wl_signal_add(&self.layer_shell.events.new_surface, &self.new_layer_surface);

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
        self.sigint_source = c.wl_event_loop_add_signal(loop, c.SIGINT, handleSignal, self);
        self.sigterm_source = c.wl_event_loop_add_signal(loop, c.SIGTERM, handleSignal, self);
        self.sigusr1_source = c.wl_event_loop_add_signal(loop, c.SIGUSR1, handleReloadSignal, self);
    }

    fn initConfig(self: *Server, cli_config_path: ?[]const u8) !void {
        const resolved = try config_mod.resolveConfigPath(self.gpa, cli_config_path);
        if (resolved) |res| {
            defer self.gpa.free(res.path);
            try self.runtime.setConfigPath(res.path);

            if (config_mod.fileExists(res.path)) {
                log(c.WLR_INFO, "sandwm: loading config from {s}", .{res.path});
                self.runtime.loadFile(res.path) catch {
                    log(c.WLR_ERROR, "sandwm: initial config load failed, using built-in defaults", .{});
                };
            } else if (res.explicit) {
                log(c.WLR_ERROR, "sandwm: config file '{s}' not found, using built-in defaults", .{res.path});
            }

            const loop = c.wl_display_get_event_loop(self.display) orelse return error.EventLoopMissing;
            self.watcher = Watcher.init(
                self.gpa,
                loop,
                res.path,
                self,
                handleConfigFileChanged,
            ) catch |err| blk: {
                log(c.WLR_INFO, "sandwm: file watcher not active for '{s}': {s}", .{
                    res.path,
                    @errorName(err),
                });
                break :blk null;
            };
        } else {
            log(c.WLR_INFO, "sandwm: no init.lua found, using built-in defaults", .{});
        }
    }

    pub fn run(self: *Server) void {
        c.wl_display_run(self.display);
    }

    pub fn deinit(self: *Server) void {
        self.shutting_down = true;

        // Reap xwayland-satellite (and restore DISPLAY) before clients are
        // disconnected so no Xwayland child or zombie outlives the compositor.
        self.xwayland.deinit();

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
        c.wl_list_remove(&self.new_layer_surface.link);
        c.wl_list_remove(&self.cursor_motion.link);
        c.wl_list_remove(&self.cursor_motion_absolute.link);
        c.wl_list_remove(&self.cursor_button.link);
        c.wl_list_remove(&self.cursor_axis.link);
        c.wl_list_remove(&self.cursor_frame.link);
        c.wl_list_remove(&self.request_set_cursor.link);
        c.wl_list_remove(&self.request_set_selection.link);

        self.protocols.deinit();

        if (self.watcher) |w| w.deinit();
        if (self.ipc) |ipc| {
            ipc.deinit();
            self.ipc = null;
        }
        if (self.sigint_source) |s| _ = c.wl_event_source_remove(s);
        if (self.sigterm_source) |s| _ = c.wl_event_source_remove(s);
        if (self.sigusr1_source) |s| _ = c.wl_event_source_remove(s);

        c.wlr_scene_node_destroy(&self.scene.tree.node);
        if (self.gles2) |g| {
            g.deinit();
            self.gles2 = null;
        }
        c.wlr_xcursor_manager_destroy(self.cursor_manager);
        c.wlr_cursor_destroy(self.cursor);
        c.wlr_allocator_destroy(self.wlr_allocator);
        c.wlr_renderer_destroy(self.renderer);
        c.wlr_backend_destroy(self.backend);
        c.wl_display_destroy(self.display);

        self.runtime.deinit();

        if (self.workspaces_initialized) self.workspaces.deinit();
        if (self.applied_default_layout) |name| self.gpa.free(name);

        self.toplevels.deinit(self.gpa);
        self.mapped.deinit(self.gpa);
        self.layer_surfaces.deinit(self.gpa);
        self.outputs.deinit(self.gpa);
        self.keyboards.deinit(self.gpa);

        var spawn_it = self.spawn_once_seen.keyIterator();
        while (spawn_it.next()) |key| self.gpa.free(key.*);
        self.spawn_once_seen.deinit(self.gpa);

        if (self.startup_cmd) |cmd| self.gpa.free(cmd);
        self.clearDecPress();
        self.clearDecLastClick();

        self.gpa.destroy(self);
    }

    pub fn clearDecPress(self: *Server) void {
        if (self.dec_press) |press| {
            self.gpa.free(press.hit_id);
            self.dec_press = null;
        }
    }

    pub fn clearDecLastClick(self: *Server) void {
        if (self.dec_last_click) |rec| {
            self.gpa.free(rec.hit_id);
            self.dec_last_click = null;
        }
    }

    pub fn isLocked(self: *const Server) bool {
        return self.protocols.isLocked();
    }

    /// True when the active workspace uses the free-floating layout.
    pub fn isFreeFloatingLayout(self: *const Server) bool {
        return std.mem.eql(
            u8,
            self.workspaces.activeWorkspaceConst().layout_name,
            layout_mod.LAYOUT_FLOATING,
        );
    }

    /// True when `t` should keep free geometry: either the whole workspace is
    /// in the `floating` layout or the window was individually floated (and
    /// is not currently maximized).
    pub fn windowKeepsFreeGeometry(self: *const Server, t: *const toplevel.Toplevel) bool {
        return !t.maximized and (t.floating or self.isFreeFloatingLayout());
    }

    /// Raise `t` to the top of the scene graph (GLES2 draw order) and move it
    /// to the end of `mapped` (topmost-last hit-test/decor order).
    pub fn raiseToplevel(self: *Server, t: *toplevel.Toplevel) void {
        c.wlr_scene_node_raise_to_top(&t.scene_tree.node);

        const len = self.mapped.items.len;
        if (len < 2) return;
        for (self.mapped.items, 0..) |item, i| {
            if (item != t) continue;
            if (i + 1 == len) return;
            const moved = self.mapped.orderedRemove(i);
            self.mapped.appendAssumeCapacity(moved);
            return;
        }
    }

    /// Give keyboard focus to `toplevel`, raise it in the scene graph and
    /// remember it for workspace focus restoration.
    pub fn focusToplevel(self: *Server, maybe_toplevel: ?*toplevel.Toplevel) void {
        if (self.isLocked()) return;
        const t = maybe_toplevel orelse return;
        if (!t.mapped) return;
        if (t.workspace != self.workspaces.active) return;

        // In the floating layout (and for individually floating or maximized
        // windows) every click must bring the window to the front, even when
        // it already owns keyboard focus.
        if (self.windowKeepsFreeGeometry(t) or t.maximized) self.raiseToplevel(t);

        // A launcher/bar may currently own keyboard focus. Re-enter the
        // toplevel even when it is already the logical focus.
        const had_layer_focus = self.focused_layer != null;
        self.focused_layer = null;

        if (self.focused == t) {
            self.workspaces.get(t.workspace).focus_id = t.id;
            if (had_layer_focus) self.notifyKeyboardEnter(t.xdg_surface.surface);
            return;
        }

        const prev_focused = self.focused;
        if (prev_focused) |prev| {
            _ = c.wlr_xdg_toplevel_set_activated(prev.xdg_toplevel, false);
        }

        c.wlr_scene_node_raise_to_top(&t.scene_tree.node);
        _ = c.wlr_xdg_toplevel_set_activated(t.xdg_toplevel, true);

        self.notifyKeyboardEnter(t.xdg_surface.surface);
        self.focused = t;
        self.workspaces.get(t.workspace).focus_id = t.id;
        self.protocols.onToplevelFocusChanged(prev_focused, t);
        self.runtime.fireHook(.window_focus, t.id);

        const now_ns = animation.monotonicNowNs();
        const anim_cfg = self.runtime.config.animations;
        if (prev_focused) |prev| {
            if (prev.anim.animateOpacity(prev.desiredOpacity(), anim_cfg, now_ns)) {
                self.animator.markActive();
            }
        }
        if (t.anim.animateOpacity(t.desiredOpacity(), anim_cfg, now_ns)) {
            self.animator.markActive();
        }

        // Stage Manager: the focused window slides onto the central stage and
        // the previously focused one shrinks into the left strip immediately.
        if (std.mem.eql(
            u8,
            self.workspaces.activeWorkspaceConst().layout_name,
            layout_mod.LAYOUT_STAGE,
        )) {
            self.arrange();
        }

        self.scheduleAllOutputFrames();
    }

    /// Evaluates focus-follows-mouse for a pointer-hovered toplevel.
    /// Skips evaluation if already focused or if the same window already
    /// resolved to `false` without leaving it first.
    pub fn maybeFocusFollowMouse(self: *Server, t: *toplevel.Toplevel) void {
        if (self.isLocked()) return;
        if (!t.mapped or t.workspace != self.workspaces.active) return;

        if (self.focused == t) {
            self.last_hover_toplevel_id = null;
            return;
        }

        // `disabled` and `always` need no window metadata or Lua call; only a
        // custom predicate pays for building FocusWindowInfo. This keeps the
        // 1000 Hz pointer path away from the script engine entirely.
        switch (self.runtime.config.focus_follows_mouse) {
            .disabled => {
                self.last_hover_toplevel_id = null;
                return;
            },
            .always => {
                self.last_hover_toplevel_id = null;
                self.focusToplevel(t);
                return;
            },
            .custom => {},
        }

        if (self.last_hover_toplevel_id) |last_id| {
            if (last_id == t.id) return;
        }

        const ws = self.workspaces.activeWorkspaceConst();
        const win_info = engine_mod.FocusWindowInfo{
            .app_id = toplevelAppId(t),
            .title = toplevelTitle(t),
            .floating = t.floating,
            .fullscreen = t.fullscreen,
            .maximized = t.maximized,
        };
        if (self.runtime.shouldFocusFollowMouse(ws.layout_name, ws.id, win_info)) {
            self.last_hover_toplevel_id = null;
            self.focusToplevel(t);
        } else {
            self.last_hover_toplevel_id = t.id;
        }
    }

    pub fn notifyKeyboardEnter(self: *Server, surface: *c.wlr_surface) void {
        self.protocols.onKeyboardFocusChanged(surface);
        const keyboard = c.wlr_seat_get_keyboard(self.seat);
        if (keyboard == null) return;
        const kb: *c.wlr_keyboard = @ptrCast(keyboard);
        c.wlr_seat_keyboard_notify_enter(
            self.seat,
            surface,
            &kb.keycodes,
            kb.num_keycodes,
            &kb.modifiers,
        );
    }

    /// Gives keyboard focus to a layer surface (EXCLUSIVE on map, ON_DEMAND on
    /// click). The previously focused toplevel stays in `self.focused` so
    /// `restoreFocusFromLayer()` can bring it back when the launcher closes.
    pub fn focusLayerSurface(self: *Server, ls: *layer_mod.LayerSurface, target_surface: ?*c.wlr_surface) void {
        if (self.shutting_down or self.isLocked() or !ls.mapped) return;
        const surface = target_surface orelse ls.wlr_layer_surface.surface;
        if (self.focused_layer == ls and self.seat.keyboard_state.focused_surface == surface) return;

        self.focused_layer = ls;
        self.notifyKeyboardEnter(surface);
        log(c.WLR_INFO, "sandwm: keyboard focus -> layer surface namespace={s}", .{ls.namespace()});
    }

    pub fn focusLayerPopup(self: *Server, ls: *layer_mod.LayerSurface, popup_surface: *c.wlr_surface) void {
        if (self.shutting_down or self.isLocked()) return;
        self.focused_layer = ls;
        self.notifyKeyboardEnter(popup_surface);
    }

    /// Called when the focused layer surface unmaps/destroys. Keyboard focus
    /// returns to the previously focused toplevel (or the workspace's last
    /// focused window) as if the launcher had never existed.
    pub fn restoreFocusFromLayer(self: *Server) void {
        self.focused_layer = null;
        if (self.shutting_down or self.isLocked()) return;

        if (self.focused) |t| {
            if (t.mapped and t.workspace == self.workspaces.active) {
                self.notifyKeyboardEnter(t.xdg_surface.surface);
                log(c.WLR_INFO, "sandwm: keyboard focus restored to toplevel id={d}", .{t.id});
                self.scheduleAllOutputFrames();
                return;
            }
        }
        self.focused = null;
        self.ensureFocus();
        self.scheduleAllOutputFrames();
    }

    /// Drop keyboard focus without touching workspace bookkeeping.
    pub fn clearFocus(self: *Server) void {
        const prev_focused = self.focused;
        if (prev_focused) |t| {
            _ = c.wlr_xdg_toplevel_set_activated(t.xdg_toplevel, false);
        }
        self.focused = null;
        self.focused_layer = null;
        self.protocols.onToplevelFocusChanged(prev_focused, null);
        self.protocols.onKeyboardFocusChanged(null);
        c.wlr_seat_keyboard_clear_focus(self.seat);
        if (prev_focused) |prev| {
            const now_ns = animation.monotonicNowNs();
            if (prev.anim.animateOpacity(prev.desiredOpacity(), self.runtime.config.animations, now_ns)) {
                self.animator.markActive();
            }
            self.scheduleAllOutputFrames();
        }
    }

    /// Restore focus inside the active workspace after a window or workspace
    /// disappeared: last focused window first, then tiling order.
    pub fn ensureFocus(self: *Server) void {
        if (self.shutting_down or self.isLocked()) return;
        if (self.focused != null) return;
        if (self.focused_layer != null) return;

        const ws = self.workspaces.activeWorkspace();
        if (ws.focus_id) |id| {
            if (self.findToplevelById(id)) |t| {
                if (t.mapped and t.workspace == ws.id) {
                    self.focusToplevel(t);
                    return;
                }
            }
        }
        for (ws.order.items) |id| {
            if (self.findToplevelById(id)) |t| {
                if (t.mapped and t.workspace == ws.id) {
                    self.focusToplevel(t);
                    return;
                }
            }
        }
    }

    pub fn allocToplevelId(self: *Server) u64 {
        const id = self.next_toplevel_id;
        self.next_toplevel_id += 1;
        return id;
    }

    pub fn findToplevelById(self: *const Server, id: u64) ?*toplevel.Toplevel {
        for (self.toplevels.items) |t| {
            if (t.id == id) return t;
        }
        return null;
    }

    pub fn removeToplevelRecord(self: *Server, t: *toplevel.Toplevel) void {
        for (self.toplevels.items, 0..) |item, i| {
            if (item == t) {
                _ = self.toplevels.orderedRemove(i);
                break;
            }
        }
    }

    /// Remove a toplevel from the mapped set and its workspace, and clear
    /// focus if it was focused.
    pub fn forgetToplevel(self: *Server, t: *toplevel.Toplevel) void {
        for (self.mapped.items, 0..) |item, i| {
            if (item == t) {
                _ = self.mapped.orderedRemove(i);
                break;
            }
        }
        self.workspaces.get(t.workspace).removeWindow(t.id);
        if (self.focused == t) {
            self.clearFocus();
        }
        if (self.grabbed == t) self.resetCursorMode();
        if (self.dec_press) |press| {
            if (press.toplevel_id == t.id) self.clearDecPress();
        }
        if (self.dec_last_click) |rec| {
            if (rec.toplevel_id == t.id) self.clearDecLastClick();
        }
    }

    /// Cycle forward through the active workspace's tiling order.
    pub fn cycleFocus(self: *Server) void {
        const ws = self.workspaces.activeWorkspace();
        const count = ws.order.items.len;
        if (count == 0) return;

        var next_index: usize = 0;
        if (self.focused) |focused| {
            if (ws.indexOf(focused.id)) |index| next_index = (index + 1) % count;
        } else if (ws.focus_id) |id| {
            if (ws.indexOf(id)) |index| next_index = (index + 1) % count;
        }
        if (self.findToplevelById(ws.order.items[next_index])) |target| {
            self.focusToplevel(target);
        }
    }

    /// Cycle backward through the active workspace's tiling order.
    pub fn cycleFocusPrev(self: *Server) void {
        const ws = self.workspaces.activeWorkspace();
        const count = ws.order.items.len;
        if (count == 0) return;

        var prev_index: usize = 0;
        if (self.focused) |focused| {
            if (ws.indexOf(focused.id)) |index| prev_index = (index + count - 1) % count;
        } else if (ws.focus_id) |id| {
            if (ws.indexOf(id)) |index| prev_index = (index + count - 1) % count;
        }
        if (self.findToplevelById(ws.order.items[prev_index])) |target| {
            self.focusToplevel(target);
        }
    }

    /// Bounding box of the outputs' `usable_area`s: the layout area shared by
    /// every workspace. Layer-shell exclusive zones (bars, docks) shrink each
    /// output's usable area before it is used for tiling.
    fn layoutArea(self: *Server) ?layout_mod.Rect {
        if (self.outputs.items.len == 0) return null;

        var min_x: i32 = std.math.maxInt(i32);
        var min_y: i32 = std.math.maxInt(i32);
        var max_x: i32 = std.math.minInt(i32);
        var max_y: i32 = std.math.minInt(i32);
        var any = false;

        for (self.outputs.items) |out| {
            const area = out.usable_area;
            if (area.width <= 0 or area.height <= 0) continue;
            any = true;
            min_x = @min(min_x, area.x);
            min_y = @min(min_y, area.y);
            max_x = @max(max_x, area.x + area.width);
            max_y = @max(max_y, area.y + area.height);
        }

        if (!any) return null;
        return .{
            .x = min_x,
            .y = min_y,
            .width = max_x - min_x,
            .height = max_y - min_y,
        };
    }

    /// Recompute layer-shell geometry for every output (which also refreshes
    /// `usable_area`) and retile windows.
    pub fn arrangeLayers(self: *Server) void {
        layer_mod.arrangeAll(self);
    }

    /// Recompute tile geometry for the active workspace and apply it to every
    /// tiled toplevel (floating windows keep their geometry).
    pub fn arrange(self: *Server) void {
        if (self.shutting_down) return;
        if (self.arranging) {
            // A custom layout (or a config reload it triggered) asked for a
            // new arrangement while we are computing; run another pass once
            // the current one finishes instead of recursing.
            self.arrange_pending = true;
            return;
        }

        self.arranging = true;
        defer self.arranging = false;

        var iterations: u8 = 0;
        while (iterations < 8) : (iterations += 1) {
            self.arrange_pending = false;
            self.arrangeOnce();
            if (!self.arrange_pending) break;
        }
    }

    /// Windows up to this count are laid out with stack buffers; larger
    /// workspaces fall back to heap allocation. 64 covers typical desktops
    /// while keeping the per-arrange stack footprint small (a few KB).
    pub const arrange_stack_windows: usize = 64;

    fn arrangeOnce(self: *Server) void {
        const area = self.layoutArea() orelse return;
        const ws = self.workspaces.activeWorkspace();

        // Copy the layout name: a Lua layout callback is allowed to trigger
        // actions (and thus layout changes) while we are computing. The
        // common case (a short layout name) stays on the stack.
        var layout_name_buf: [64]u8 = undefined;
        var layout_name_heap: ?[]u8 = null;
        defer if (layout_name_heap) |buf| self.gpa.free(buf);
        const layout_name: []const u8 = if (ws.layout_name.len <= layout_name_buf.len) blk: {
            @memcpy(layout_name_buf[0..ws.layout_name.len], ws.layout_name);
            break :blk layout_name_buf[0..ws.layout_name.len];
        } else blk: {
            layout_name_heap = self.gpa.dupe(u8, ws.layout_name) catch return;
            break :blk layout_name_heap.?;
        };

        // In the free-floating layout every window participates (even windows
        // toggled individually floating); otherwise explicit floating windows
        // stay out of the tiling set and keep their own geometry.
        const is_free_layout = std.mem.eql(u8, layout_name, layout_mod.LAYOUT_FLOATING);

        // Gather tiled windows without heap allocation in the common case.
        var order_stack: [arrange_stack_windows]*toplevel.Toplevel = undefined;
        var order_overflow: std.ArrayListUnmanaged(*toplevel.Toplevel) = .{};
        defer order_overflow.deinit(self.gpa);
        var order_len: usize = 0;
        var overflowed = false;

        for (ws.order.items) |window_id| {
            const t = self.findToplevelById(window_id) orelse continue;
            if (!t.mapped or t.fullscreen or t.maximized) continue;
            if (!is_free_layout and t.floating) continue;

            if (!overflowed and order_len < order_stack.len) {
                order_stack[order_len] = t;
                order_len += 1;
            } else if (!overflowed) {
                order_overflow.appendSlice(self.gpa, order_stack[0..order_len]) catch break;
                order_overflow.append(self.gpa, t) catch break;
                overflowed = true;
            } else {
                order_overflow.append(self.gpa, t) catch break;
            }
        }

        const order: []const *toplevel.Toplevel = if (overflowed)
            order_overflow.items
        else
            order_stack[0..order_len];

        if (order.len > 0) {
            var infos_stack: [arrange_stack_windows]layout_mod.WindowInfo = undefined;
            var infos_heap: ?[]layout_mod.WindowInfo = null;
            defer if (infos_heap) |buf| self.gpa.free(buf);
            const infos: []layout_mod.WindowInfo = if (order.len <= infos_stack.len) infos_stack[0..order.len] else blk: {
                infos_heap = self.gpa.alloc(layout_mod.WindowInfo, order.len) catch return;
                break :blk infos_heap.?;
            };
            for (order, 0..) |t, i| {
                infos[i] = .{
                    .app_id = toplevelAppId(t),
                    .title = toplevelTitle(t),
                    .floating = t.floating,
                    .focused = self.focused == t,
                };
            }

            var rects_stack: [arrange_stack_windows]layout_mod.Rect = undefined;
            var rects_heap: ?[]layout_mod.Rect = null;
            defer if (rects_heap) |buf| self.gpa.free(buf);
            const rects: []layout_mod.Rect = if (order.len <= rects_stack.len) rects_stack[0..order.len] else blk: {
                rects_heap = self.gpa.alloc(layout_mod.Rect, order.len) catch return;
                break :blk rects_heap.?;
            };

            const opts = layout_mod.Options{
                .gaps_in = self.runtime.config.style.gaps_in,
                .gaps_out = self.runtime.config.style.gaps_out,
                .master_ratio = ws.master_ratio,
                .master_count = ws.master_count,
            };

            var floating_inputs_stack: [arrange_stack_windows]floating_layout.Input = undefined;
            var floating_inputs_heap: ?[]floating_layout.Input = null;
            defer if (floating_inputs_heap) |buf| self.gpa.free(buf);
            const floating_inputs: []floating_layout.Input = if (is_free_layout) blk: {
                if (order.len <= floating_inputs_stack.len) {
                    break :blk floating_inputs_stack[0..order.len];
                }
                floating_inputs_heap = self.gpa.alloc(floating_layout.Input, order.len) catch return;
                break :blk floating_inputs_heap.?;
            } else &.{};

            // Natural outer size for first-time floating windows: the client's
            // current geometry plus decoration insets, or the layout default.
            if (is_free_layout) {
                for (order, 0..) |t, i| {
                    const insets = self.effectiveDecorationInsets(t);
                    const geo = t.xdg_surface.geometry;
                    const wanted = t.xdg_toplevel.current;
                    const client_w = if (geo.width > 0)
                        geo.width
                    else if (wanted.min_width > 0)
                        wanted.min_width
                    else
                        0;
                    const client_h = if (geo.height > 0)
                        geo.height
                    else if (wanted.min_height > 0)
                        wanted.min_height
                    else
                        0;
                    floating_inputs[i] = .{
                        .geo = t.floating_geo,
                        .natural_width = if (client_w > 0) client_w + insets.left + insets.right else 0,
                        .natural_height = if (client_h > 0) client_h + insets.top + insets.bottom else 0,
                    };
                }
            }

            const written = blk: {
                if (is_free_layout) {
                    const result = floating_layout.compute(
                        area,
                        opts,
                        floating_inputs,
                        ws.cascade_index,
                        rects,
                    );
                    ws.cascade_index = result.next_cascade;
                    for (order, 0..) |t, i| {
                        if (i >= result.written) break;
                        t.floating_geo = rects[i];
                    }
                    break :blk result.written;
                }

                // Custom layouts execute arbitrary Lua. Defer reloads requested
                // from inside them until the layout call has returned, so the
                // active Lua state/config cannot be freed underneath us.
                self.runtime.beginScriptCall();
                const result = layout_mod.compute(
                    &self.runtime.config,
                    layout_name,
                    area,
                    infos,
                    opts,
                    rects,
                );
                self.runtime.endScriptCall();
                break :blk result;
            };

            log(c.WLR_INFO, "sandwm: arrange workspace={d} layout={s} windows={d} area={d}x{d}", .{
                ws.id,
                layout_name,
                order.len,
                area.width,
                area.height,
            });

            const now_ns = animation.monotonicNowNs();
            const anim_cfg = self.runtime.config.animations;
            for (order, 0..) |t, i| {
                if (i >= written) break;
                const rect = rects[i];
                const insets = self.effectiveDecorationInsets(t);
                const client_w = @max(1, rect.width - insets.left - insets.right);
                const client_h = @max(1, rect.height - insets.top - insets.bottom);
                t.target_geo = rect;
                if (is_free_layout) t.floating_geo = rect;
                if (t.anim.animateTo(
                    animation.RectF.fromRect(rect),
                    t.desiredOpacity(),
                    anim_cfg,
                    now_ns,
                )) {
                    self.animator.markActive();
                }
                const cur = t.anim.current_geo.toRect();
                log(c.WLR_DEBUG, "sandwm: tile window={d} -> {d},{d} {d}x{d}", .{
                    t.id,
                    rect.x,
                    rect.y,
                    rect.width,
                    rect.height,
                });
                c.wlr_scene_node_set_position(&t.scene_tree.node, cur.x + insets.left, cur.y + insets.top);
                _ = c.wlr_xdg_toplevel_set_size(t.xdg_toplevel, client_w, client_h);
                self.protocols.syncToplevelOutput(t);
            }
        }

        // Maximized windows fill the output's usable area while keeping their
        // decorations (titlebar and caption buttons).
        for (ws.order.items) |window_id| {
            const t = self.findToplevelById(window_id) orelse continue;
            if (!t.mapped or t.fullscreen or !t.maximized) continue;
            if (self.usableAreaForToplevel(t)) |rect| {
                self.applyWindowRect(t, rect, true);
            }
        }

        // Fullscreen windows cover the complete output (not the usable area)
        // and stay above TOP layer surfaces in the GLES2 renderer.
        for (ws.order.items) |window_id| {
            const t = self.findToplevelById(window_id) orelse continue;
            if (!t.mapped or !t.fullscreen) continue;
            if (self.fullscreenRect(t)) |rect| {
                self.applyWindowRect(t, rect, true);
            }
        }

        self.scheduleAllOutputFrames();
    }

    /// Starts/stops/restarts xwayland-satellite after the initial load and
    /// after every hot reload.
    pub fn syncXwayland(self: *Server) void {
        const cfg = &self.runtime.config.xwayland;
        self.xwayland.sync(cfg.enabled, cfg.binary, cfg.display);
    }

    /// Marks a newly mapped modal/fixed-size window as floating and centers it
    /// over its parent (or the active output).
    pub fn maybeAutoFloat(self: *Server, t: *toplevel.Toplevel) void {
        if (t.floating or t.fullscreen or t.maximized) return;
        const cur = t.xdg_toplevel.current;
        if (!toplevel.shouldAutoFloat(
            t.xdg_toplevel.parent != null,
            cur.min_width,
            cur.max_width,
            cur.min_height,
            cur.max_height,
        )) return;

        t.floating = true;
        const rect = self.floatingPlacement(t);
        t.floating_geo = rect;
        self.applyWindowRect(t, rect, true);
    }

    pub fn setToplevelFloating(self: *Server, t: *toplevel.Toplevel, floating: bool) void {
        if (t.fullscreen or t.maximized) return;
        if (t.floating == floating) return;
        t.floating = floating;
        if (floating) {
            // Prefer the geometry the window had in the `floating` layout so
            // toggling floating on and off feels stable; otherwise keep the
            // current tiled rectangle.
            const rect = if (t.floating_geo) |geo|
                if (geo.width > 0 and geo.height > 0) geo else self.floatingPlacement(t)
            else if (t.target_geo.width > 0 and t.target_geo.height > 0)
                t.target_geo
            else
                self.floatingPlacement(t);
            t.floating_geo = rect;
            self.applyWindowRect(t, rect, true);
        }
        self.arrange();
    }

    pub fn setToplevelFloatingById(self: *Server, id: u64, floating: bool) void {
        if (self.findToplevelById(id)) |t| self.setToplevelFloating(t, floating);
    }

    pub fn toggleFocusedFullscreen(self: *Server) void {
        const t = self.focused orelse return;
        self.setToplevelFullscreen(t, !t.fullscreen);
    }

    /// Enters or leaves fullscreen, saving/restoring the original floating
    /// state and geometry.
    pub fn setToplevelFullscreen(self: *Server, t: *toplevel.Toplevel, fullscreen: bool) void {
        if (t.fullscreen == fullscreen) {
            // Acknowledge repeated client requests even when the state did not
            // change; xdg-shell requires a configure after every request.
            _ = c.wlr_xdg_toplevel_set_fullscreen(t.xdg_toplevel, fullscreen);
            if (t.xdg_surface.initialized) _ = c.wlr_xdg_surface_schedule_configure(t.xdg_surface);
            return;
        }

        if (fullscreen) {
            t.fullscreen_restore = .{
                .floating = t.floating,
                .target_geo = t.target_geo,
                .scene_x = t.scene_tree.node.x,
                .scene_y = t.scene_tree.node.y,
            };
            t.fullscreen = true;
        } else {
            t.fullscreen = false;
            if (t.fullscreen_restore) |restore| {
                t.floating = restore.floating;
                t.target_geo = restore.target_geo;
                if (restore.floating and restore.target_geo.width > 0 and restore.target_geo.height > 0) {
                    self.applyWindowRect(t, restore.target_geo, true);
                } else if (!restore.floating) {
                    c.wlr_scene_node_set_position(&t.scene_tree.node, restore.scene_x, restore.scene_y);
                }
            }
            t.fullscreen_restore = null;
        }

        _ = c.wlr_xdg_toplevel_set_fullscreen(t.xdg_toplevel, fullscreen);
        self.arrange();
        if (t.xdg_surface.initialized) _ = c.wlr_xdg_surface_schedule_configure(t.xdg_surface);
        self.scheduleAllOutputFrames();
    }

    pub fn setToplevelFullscreenById(self: *Server, id: u64, fullscreen: bool) void {
        if (self.findToplevelById(id)) |t| self.setToplevelFullscreen(t, fullscreen);
    }

    pub fn toggleMaximized(self: *Server, t: *toplevel.Toplevel) void {
        self.setToplevelMaximized(t, !t.maximized);
    }

    pub fn toggleFocusedMaximized(self: *Server) void {
        const t = self.focused orelse return;
        self.toggleMaximized(t);
    }

    /// Enters or leaves maximized state, filling `usable_area` while keeping
    /// decorations intact and restoring the original geometry on exit.
    pub fn setToplevelMaximized(self: *Server, t: *toplevel.Toplevel, enable: bool) void {
        if (t.fullscreen) {
            _ = c.wlr_xdg_toplevel_set_maximized(t.xdg_toplevel, false);
            if (t.xdg_surface.initialized) _ = c.wlr_xdg_surface_schedule_configure(t.xdg_surface);
            return;
        }
        if (t.maximized == enable) {
            _ = c.wlr_xdg_toplevel_set_maximized(t.xdg_toplevel, enable);
            if (t.xdg_surface.initialized) _ = c.wlr_xdg_surface_schedule_configure(t.xdg_surface);
            return;
        }

        if (enable) {
            t.pre_max_floating = t.floating;
            t.pre_max_geo = if (t.target_geo.width > 0 and t.target_geo.height > 0)
                t.target_geo
            else
                t.floating_geo;
            t.maximized = true;
            t.decoration.invalidate();
            self.raiseToplevel(t);
        } else {
            t.maximized = false;
            t.floating = t.pre_max_floating;
            t.decoration.invalidate();
            if (t.pre_max_geo) |restore_geo| {
                if (restore_geo.width > 0 and restore_geo.height > 0 and (t.floating or self.isFreeFloatingLayout())) {
                    t.floating_geo = restore_geo;
                    self.applyWindowRect(t, restore_geo, true);
                }
            }
            t.pre_max_geo = null;
        }

        _ = c.wlr_xdg_toplevel_set_maximized(t.xdg_toplevel, enable);
        self.arrange();
        if (t.xdg_surface.initialized) _ = c.wlr_xdg_surface_schedule_configure(t.xdg_surface);
        self.scheduleAllOutputFrames();
    }

    pub fn setToplevelMaximizedById(self: *Server, id: u64, enable: bool) void {
        if (self.findToplevelById(id)) |t| self.setToplevelMaximized(t, enable);
    }

    /// Placement for a floating window: centered over its transient parent,
    /// otherwise centered on the output's usable area.
    fn floatingPlacement(self: *Server, t: *toplevel.Toplevel) layout_types.Rect {
        const geo = t.xdg_surface.geometry;
        const cur = t.xdg_toplevel.current;
        const insets = self.effectiveDecorationInsets(t);
        const base_w = if (geo.width > 0) geo.width else if (cur.min_width > 0) cur.min_width else 640;
        const base_h = if (geo.height > 0) geo.height else if (cur.min_height > 0) cur.min_height else 480;
        var width = base_w + insets.left + insets.right;
        var height = base_h + insets.top + insets.bottom;

        const area = self.usableAreaForToplevel(t);
        if (area) |a| {
            width = @min(width, @max(a.width, 1));
            height = @min(height, @max(a.height, 1));
        }

        var rect = if (area) |a|
            toplevel.centeredRect(a, width, height)
        else
            layout_types.Rect{ .x = 0, .y = 0, .width = width, .height = height };

        if (t.xdg_toplevel.parent) |parent_xdg| {
            for (self.toplevels.items) |parent| {
                if (parent.xdg_toplevel != parent_xdg) continue;
                const parent_rect = self.toplevelBounds(parent);
                rect = toplevel.centeredRect(parent_rect, width, height);
                break;
            }
        }
        return rect;
    }

    fn toplevelBounds(self: *const Server, t: *toplevel.Toplevel) layout_types.Rect {
        _ = self;
        const x = t.scene_tree.node.x;
        const y = t.scene_tree.node.y;
        const geo = t.xdg_surface.geometry;
        const width = if (t.target_geo.width > 0)
            t.target_geo.width
        else if (geo.width > 0)
            geo.width
        else if (t.anim.initialized)
            t.anim.current_geo.toRect().width
        else
            640;
        const height = if (t.target_geo.height > 0)
            t.target_geo.height
        else if (geo.height > 0)
            geo.height
        else if (t.anim.initialized)
            t.anim.current_geo.toRect().height
        else
            480;
        return .{ .x = x, .y = y, .width = width, .height = height };
    }

    fn usableAreaForToplevel(self: *Server, t: *toplevel.Toplevel) ?layout_types.Rect {
        const cx: f64 = @floatFromInt(t.scene_tree.node.x + @divTrunc(@max(t.target_geo.width, 1), 2));
        const cy: f64 = @floatFromInt(t.scene_tree.node.y + @divTrunc(@max(t.target_geo.height, 1), 2));

        var wlr_out = c.wlr_output_layout_output_at(self.output_layout, cx, cy);
        if (wlr_out == null) {
            if (self.focused) |focused| {
                const fx: f64 = @floatFromInt(focused.scene_tree.node.x + @divTrunc(@max(focused.target_geo.width, 1), 2));
                const fy: f64 = @floatFromInt(focused.scene_tree.node.y + @divTrunc(@max(focused.target_geo.height, 1), 2));
                wlr_out = c.wlr_output_layout_output_at(self.output_layout, fx, fy);
            }
        }
        if (wlr_out == null and self.outputs.items.len > 0) {
            wlr_out = self.outputs.items[0].wlr_output;
        }
        const out = wlr_out orelse return null;
        for (self.outputs.items) |candidate| {
            if (candidate.wlr_output != out) continue;
            if (candidate.usable_area.width > 0 and candidate.usable_area.height > 0) {
                return candidate.usable_area;
            }
            break;
        }

        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, out, &box);
        if (c.wlr_box_empty(&box)) return null;
        return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    }

    fn fullscreenRect(self: *Server, t: *toplevel.Toplevel) ?layout_types.Rect {
        const cx: f64 = @floatFromInt(t.scene_tree.node.x + @divTrunc(@max(t.target_geo.width, 1), 2));
        const cy: f64 = @floatFromInt(t.scene_tree.node.y + @divTrunc(@max(t.target_geo.height, 1), 2));
        var wlr_out = c.wlr_output_layout_output_at(self.output_layout, cx, cy);
        if (wlr_out == null and self.outputs.items.len > 0) {
            wlr_out = self.outputs.items[0].wlr_output;
        }
        const out = wlr_out orelse return null;

        var box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(self.output_layout, out, &box);
        if (c.wlr_box_empty(&box)) return null;
        return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    }

    pub fn effectiveDecorationInsets(self: *Server, t: *toplevel.Toplevel) config_mod.Insets {
        return self.runtime.updateDecorationInsets(
            &t.decoration,
            t.id,
            toplevelTitle(t),
            self.focused == t,
            t.floating,
            t.fullscreen,
            t.maximized,
        );
    }

    pub fn prepareVisibleDecorations(self: *Server) void {
        if (self.shutting_down) return;
        const active_ws = self.workspaces.active;
        for (self.mapped.items) |t| {
            if (t.workspace != active_ws) continue;
            const cur = if (t.anim.initialized) t.anim.current_geo.toRect() else t.target_geo;
            self.runtime.updateDecorationState(
                &t.decoration,
                self.gpa,
                t.id,
                toplevelTitle(t),
                self.focused == t,
                t.floating,
                t.fullscreen,
                t.maximized,
                cur.width,
                cur.height,
            );
        }
    }

    fn applyWindowRect(
        self: *Server,
        t: *toplevel.Toplevel,
        rect: layout_types.Rect,
        animate: bool,
    ) void {
        const insets = self.effectiveDecorationInsets(t);
        const client_w = @max(1, rect.width - insets.left - insets.right);
        const client_h = @max(1, rect.height - insets.top - insets.bottom);
        t.target_geo = rect;
        const now_ns = animation.monotonicNowNs();
        const anim_cfg = self.runtime.config.animations;
        if (animate) {
            if (t.anim.animateTo(
                animation.RectF.fromRect(rect),
                t.desiredOpacity(),
                anim_cfg,
                now_ns,
            )) {
                self.animator.markActive();
            }
        } else {
            t.anim.snap(animation.RectF.fromRect(rect), t.desiredOpacity());
        }
        const cur = t.anim.current_geo.toRect();
        c.wlr_scene_node_set_position(&t.scene_tree.node, cur.x + insets.left, cur.y + insets.top);
        _ = c.wlr_xdg_toplevel_set_size(t.xdg_toplevel, client_w, client_h);
        self.protocols.syncToplevelOutput(t);
    }

    pub fn scheduleAllOutputFrames(self: *Server) void {
        if (self.shutting_down) return;
        for (self.outputs.items) |out| {
            c.wlr_output_schedule_frame(out.wlr_output);
        }
    }

    pub fn tickAnimations(self: *Server, now_ns: u64) bool {
        if (!self.animator.any_active) return false;
        var still_active = false;
        var active_count: usize = 0;
        for (self.mapped.items) |t| {
            // Inactive windows cannot move this frame; skipping them avoids a
            // full mapped-list walk once the bulk animation has settled.
            if (!t.anim.active) continue;
            if (t.anim.step(now_ns, &self.runtime)) {
                still_active = true;
                active_count += 1;
            }
            const cur = t.anim.current_geo.toRect();
            // Hidden workspaces must not evaluate layout-dependent insets with
            // the active workspace's layout; their caches are refreshed when
            // the workspace becomes active again.
            const insets = if (t.workspace == self.workspaces.active)
                self.effectiveDecorationInsets(t)
            else
                t.decoration.insets;
            c.wlr_scene_node_set_position(&t.scene_tree.node, cur.x + insets.left, cur.y + insets.top);
        }
        self.animator.any_active = still_active;
        self.animator.active_count = active_count;
        return still_active;
    }

    /// Switch the active workspace, hiding/showing toplevels and restoring
    /// focus to the workspace's last focused window.
    pub fn switchWorkspace(self: *Server, workspace: u32) void {
        if (!self.workspaces.setActive(workspace)) return;
        const target = self.workspaces.active;

        for (self.toplevels.items) |t| {
            const visible = t.mapped and t.workspace == target;
            c.wlr_scene_node_set_enabled(&t.scene_tree.node, visible);
        }

        // Decoration insets may depend on the workspace layout (Aero titlebar
        // in stage/floating, border-only in dwindle). Drop caches for the
        // windows that are about to become visible so `insets` is re-evaluated
        // in the context of this workspace.
        for (self.mapped.items) |t| {
            if (t.workspace == target) t.decoration.invalidate();
        }

        self.clearFocus();
        self.last_hover_toplevel_id = null;
        self.arrange();
        self.ensureFocus();
        if (self.focused) |t| c.wlr_scene_node_raise_to_top(&t.scene_tree.node);
        self.protocols.onWorkspaceSwitched(target);
        self.scheduleAllOutputFrames();
    }

    /// Move the focused window to another workspace.
    pub fn moveFocusedToWorkspace(self: *Server, workspace: u32) void {
        const target = std.math.clamp(workspace, 1, workspace_mod.MAX_WORKSPACES);
        const t = self.focused orelse return;
        if (t.workspace == target) return;

        self.workspaces.get(t.workspace).removeWindow(t.id);
        t.workspace = target;
        self.workspaces.get(target).addWindow(self.gpa, t.id) catch |err| {
            log(c.WLR_ERROR, "sandwm: failed to move window to workspace {d}: {s}", .{
                target,
                @errorName(err),
            });
            return;
        };

        if (target != self.workspaces.active) {
            c.wlr_scene_node_set_enabled(&t.scene_tree.node, false);
        }

        self.clearFocus();
        self.last_hover_toplevel_id = null;
        self.arrange();
        self.ensureFocus();
        self.protocols.refreshIdleInhibited();
        self.scheduleAllOutputFrames();
    }

    /// Drops the decoration caches of the active workspace and immediately
    /// re-evaluates `insets` (which may depend on the layout name, e.g. the
    /// Aero theme showing a titlebar only outside `dwindle`). The next draw
    /// pass regenerates the cached draw commands and hit regions.
    fn refreshActiveWorkspaceDecorations(self: *Server) void {
        const active = self.workspaces.active;
        for (self.mapped.items) |t| {
            if (t.workspace != active) continue;
            t.decoration.invalidate();
            _ = self.effectiveDecorationInsets(t);
        }
        self.prepareVisibleDecorations();
    }

    pub fn setActiveLayout(self: *Server, name: []const u8) void {
        if (!self.workspaces_initialized) {
            log(c.WLR_ERROR, "sandwm: set_layout('{s}') ignored before workspaces exist; use sand.layout in the configuration", .{name});
            return;
        }
        const workspace = self.workspaces.activeWorkspace();
        const workspace_id = workspace.id;
        self.workspaces.setLayout(workspace_id, name) catch |err| {
            log(c.WLR_ERROR, "sandwm: cannot set layout '{s}': {s}", .{ name, @errorName(err) });
            return;
        };
        log(c.WLR_INFO, "sandwm: workspace {d} layout={s}", .{ workspace_id, name });
        self.last_hover_toplevel_id = null;

        // Layout changes alter decoration insets (titlebar vs. border-only),
        // so cached insets/draw commands must be dropped before retiling.
        self.refreshActiveWorkspaceDecorations();

        if (std.mem.eql(u8, name, layout_mod.LAYOUT_FLOATING)) {
            if (self.focused) |focused| {
                if (focused.workspace == workspace_id) self.raiseToplevel(focused);
            }
        }

        self.arrange();
        self.scheduleAllOutputFrames();
    }

    /// Cycle dwindle -> stage -> floating -> registered custom layouts -> dwindle.
    pub fn cycleLayout(self: *Server) void {
        if (!self.workspaces_initialized) return;
        const current = self.workspaces.activeWorkspaceConst().layout_name;
        const next = layout_mod.nextLayout(
            current,
            self.runtime.config.layout.custom_layouts.items,
        );
        self.setActiveLayout(next);
    }

    pub fn adjustMasterRatio(self: *Server, delta: f32) void {
        self.workspaces.adjustMasterRatio(self.workspaces.active, delta);
        self.arrange();
    }

    pub fn adjustMasterCount(self: *Server, delta: i32) void {
        self.workspaces.adjustMasterCount(self.workspaces.active, delta);
        self.arrange();
    }

    pub fn swapNext(self: *Server) void {
        const ws = self.workspaces.activeWorkspace();
        const t = self.focused orelse return;
        const index = ws.indexOf(t.id) orelse return;
        if (index + 1 >= ws.order.items.len) return;
        ws.swapPositions(index, index + 1);
        self.arrange();
    }

    pub fn swapPrev(self: *Server) void {
        const ws = self.workspaces.activeWorkspace();
        const t = self.focused orelse return;
        const index = ws.indexOf(t.id) orelse return;
        if (index == 0) return;
        ws.swapPositions(index, index - 1);
        self.arrange();
    }

    pub fn swapMaster(self: *Server) void {
        const ws = self.workspaces.activeWorkspace();
        const t = self.focused orelse return;
        ws.moveToFront(t.id);
        self.arrange();
    }

    pub fn toggleFocusedFloating(self: *Server) void {
        const t = self.focused orelse return;
        if (t.fullscreen or t.maximized) return;
        self.setToplevelFloating(t, !t.floating);
    }

    /// Called by ConfigRuntime after every successful (re)load so style gap
    /// changes and a new default layout take effect immediately.
    pub fn applyReloadedConfig(self: *Server) void {
        const default_layout = self.runtime.config.layout.default_layout;
        const changed = if (self.applied_default_layout) |applied|
            !std.mem.eql(u8, applied, default_layout)
        else
            true;

        if (changed) {
            if (self.gpa.dupe(u8, default_layout)) |duped| {
                if (self.applied_default_layout) |old| self.gpa.free(old);
                self.applied_default_layout = duped;

                var workspace_id: u32 = 1;
                while (workspace_id <= workspace_mod.MAX_WORKSPACES) : (workspace_id += 1) {
                    self.workspaces.setLayout(workspace_id, default_layout) catch |err| {
                        log(c.WLR_ERROR, "sandwm: failed to apply layout to workspace {d}: {s}", .{
                            workspace_id,
                            @errorName(err),
                        });
                    };
                }
            } else |err| {
                log(c.WLR_ERROR, "sandwm: failed to update applied layout: {s}", .{@errorName(err)});
            }
        }

        if (self.gles2) |g| {
            g.updateCustomShader(self.runtime.config.style.custom_shader);
            g.syncNamedShaders(self.runtime.config.named_shaders.items);
        }

        // Start/stop/restart xwayland-satellite when `sand.xwayland` changed.
        self.syncXwayland();

        const now_ns = animation.monotonicNowNs();
        const anim_cfg = self.runtime.config.animations;
        for (self.mapped.items) |t| {
            if (t.anim.animateOpacity(t.desiredOpacity(), anim_cfg, now_ns)) {
                self.animator.markActive();
            }
        }
        for (self.toplevels.items) |t| {
            t.decoration.invalidate();
        }

        self.last_hover_toplevel_id = null;
        self.arrange();
        self.scheduleAllOutputFrames();
    }

    /// Politely ask the focused client to close.
    pub fn closeFocused(self: *Server) void {
        if (self.focused) |t| c.wlr_xdg_toplevel_send_close(t.xdg_toplevel);
    }

    pub fn execBuiltinAction(self: *Server, action: config_mod.BuiltinAction) void {
        switch (action) {
            .quit => c.wl_display_terminate(self.display),
            .reload => self.runtime.requestReload(),
            .focus_next => self.cycleFocus(),
            .focus_prev => self.cycleFocusPrev(),
            .close_focused => self.closeFocused(),
            .spawn_terminal => spawnDetached(self.gpa, &.{"odango"}),
        }
    }

    pub fn hostApi(self: *Server) HostApi {
        return .{
            .ctx = self,
            .vtable = &host_vtable,
        };
    }

    pub fn ipcHost(self: *Server) ipc_mod.Host {
        return .{
            .ctx = self,
            .vtable = &ipc_vtable,
        };
    }

    const ipc_vtable = ipc_mod.Host.VTable{
        .reload = ipcReload,
        .hasLayout = ipcHasLayout,
        .setLayout = ipcSetLayout,
        .cycleLayout = ipcCycleLayout,
        .switchWorkspace = ipcSwitchWorkspace,
        .evalLua = ipcEvalLua,
        .collectWorkspaces = ipcCollectWorkspaces,
        .collectWindows = ipcCollectWindows,
        .collectXwayland = ipcCollectXwayland,
        .toggleFullscreen = ipcToggleFullscreen,
        .toggleMaximized = ipcToggleMaximized,
        .quit = ipcQuit,
    };

    const host_vtable = HostApi.VTable{
        .quit = hostQuit,
        .reload = hostReload,
        .spawnShell = hostSpawnShell,
        .spawnArgv = hostSpawnArgv,
        .spawnOnceShell = hostSpawnOnceShell,
        .spawnOnceArgv = hostSpawnOnceArgv,
        .setenv = hostSetenv,
        .focusNext = hostFocusNext,
        .focusPrev = hostFocusPrev,
        .closeFocused = hostCloseFocused,
        .getWindowAppId = hostGetWindowAppId,
        .getWindowTitle = hostGetWindowTitle,
        .isWindowFocused = hostIsWindowFocused,
        .isWindowFloating = hostIsWindowFloating,
        .isWindowFullscreen = hostIsWindowFullscreen,
        .isWindowMaximized = hostIsWindowMaximized,
        .getWindowWorkspace = hostGetWindowWorkspace,
        .closeWindow = hostCloseWindow,
        .setWindowOpacity = hostSetWindowOpacity,
        .setWindowFloating = hostSetWindowFloating,
        .setWindowFullscreen = hostSetWindowFullscreen,
        .setWindowMaximized = hostSetWindowMaximized,
        .toggleWindowFloating = hostToggleWindowFloating,
        .toggleWindowFullscreen = hostToggleWindowFullscreen,
        .toggleWindowMaximized = hostToggleWindowMaximized,
        .toggleFullscreen = hostToggleFullscreen,
        .toggleMaximized = hostToggleMaximized,
        .log = hostLog,
        .setLayout = hostSetLayout,
        .cycleLayout = hostCycleLayout,
        .switchWorkspace = hostSwitchWorkspace,
        .moveToWorkspace = hostMoveToWorkspace,
        .adjustMasterRatio = hostAdjustMasterRatio,
        .adjustMasterCount = hostAdjustMasterCount,
        .swapNext = hostSwapNext,
        .swapPrev = hostSwapPrev,
        .swapMaster = hostSwapMaster,
        .toggleFloating = hostToggleFloating,
        .getLayout = hostGetLayout,
        .getWorkspace = hostGetWorkspace,
    };

    pub fn beginInteractive(self: *Server, t: *toplevel.Toplevel, mode: CursorMode, edges: u32) void {
        if (t.fullscreen or t.maximized) return;
        self.grabbed = t;
        self.cursor_mode = mode;

        const insets = self.effectiveDecorationInsets(t);
        if (mode == .move) {
            const outer_x = if (t.anim.initialized)
                t.anim.current_geo.toRect().x
            else if (t.target_geo.width > 0)
                t.target_geo.x
            else
                t.scene_tree.node.x - insets.left;
            const outer_y = if (t.anim.initialized)
                t.anim.current_geo.toRect().y
            else if (t.target_geo.height > 0)
                t.target_geo.y
            else
                t.scene_tree.node.y - insets.top;
            self.grab_x = self.cursor.x - @as(f64, @floatFromInt(outer_x));
            self.grab_y = self.cursor.y - @as(f64, @floatFromInt(outer_y));
        } else {
            const cur = if (t.anim.initialized) t.anim.current_geo.toRect() else t.target_geo;
            const box: c.wlr_box = if (cur.width > 0 and cur.height > 0) .{
                .x = cur.x,
                .y = cur.y,
                .width = cur.width,
                .height = cur.height,
            } else blk: {
                const geo = t.xdg_surface.geometry;
                break :blk .{
                    .x = t.scene_tree.node.x - insets.left + geo.x,
                    .y = t.scene_tree.node.y - insets.top + geo.y,
                    .width = geo.width + insets.left + insets.right,
                    .height = geo.height + insets.top + insets.bottom,
                };
            };
            const border_x = @as(f64, @floatFromInt(box.x)) +
                (if ((edges & @as(u32, @intCast(c.WLR_EDGE_RIGHT))) != 0)
                    @as(f64, @floatFromInt(box.width))
                else
                    0);
            const border_y = @as(f64, @floatFromInt(box.y)) +
                (if ((edges & @as(u32, @intCast(c.WLR_EDGE_BOTTOM))) != 0)
                    @as(f64, @floatFromInt(box.height))
                else
                    0);
            self.grab_x = self.cursor.x - border_x;
            self.grab_y = self.cursor.y - border_y;

            self.grab_geobox = box;
            self.resize_edges = edges;
        }
    }

    pub fn resetCursorMode(self: *Server) void {
        self.cursor_mode = .passthrough;
        self.grabbed = null;
        self.dec_resize = false;
    }
};

fn handleSignal(signal: c_int, data: ?*anyopaque) callconv(.c) c_int {
    const self: *Server = @ptrCast(@alignCast(data.?));
    log(c.WLR_INFO, "sandwm: received signal {d}, shutting down", .{signal});
    c.wl_display_terminate(self.display);
    return 0;
}

fn handleReloadSignal(signal: c_int, data: ?*anyopaque) callconv(.c) c_int {
    _ = signal;
    const self: *Server = @ptrCast(@alignCast(data.?));
    log(c.WLR_INFO, "sandwm: received SIGUSR1, reloading configuration", .{});
    self.runtime.requestReload();
    return 0;
}

fn handleConfigFileChanged(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    log(c.WLR_INFO, "sandwm: configuration file changed, reloading", .{});
    self.runtime.requestReload();
}

fn handleConfigApplied(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.applyReloadedConfig();
}

fn toplevelAppId(t: *toplevel.Toplevel) []const u8 {
    if (t.xdg_toplevel.app_id == null) return "";
    return std.mem.span(@as([*:0]const u8, @ptrCast(t.xdg_toplevel.app_id)));
}

fn toplevelTitle(t: *toplevel.Toplevel) []const u8 {
    if (t.xdg_toplevel.title == null) return "";
    return std.mem.span(@as([*:0]const u8, @ptrCast(t.xdg_toplevel.title)));
}

fn hostQuit(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    c.wl_display_terminate(self.display);
}

fn hostReload(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.runtime.requestReload();
}

fn hostSpawnShell(ctx: *anyopaque, cmd: []const u8) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    spawnDetached(self.gpa, &.{ "/bin/sh", "-c", cmd });
}

fn hostSpawnArgv(ctx: *anyopaque, argv: []const []const u8) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    spawnDetached(self.gpa, argv);
}

fn spawnOnceKey(gpa: std.mem.Allocator, argv: []const []const u8) ?[]u8 {
    var buffer = std.ArrayList(u8).init(gpa);
    errdefer buffer.deinit();
    for (argv, 0..) |arg, i| {
        if (i != 0) buffer.append(0x1f) catch return null;
        buffer.appendSlice(arg) catch return null;
    }
    return buffer.toOwnedSlice() catch null;
}

/// Returns true exactly once per distinct command, even across hot reloads.
fn markSpawnOnce(self: *Server, key: []const u8) bool {
    if (key.len == 0) return false;
    if (self.spawn_once_seen.contains(key)) return false;
    const owned = self.gpa.dupe(u8, key) catch return false;
    self.spawn_once_seen.put(self.gpa, owned, {}) catch {
        self.gpa.free(owned);
        return false;
    };
    return true;
}

fn hostSpawnOnceShell(ctx: *anyopaque, cmd: []const u8) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    if (!markSpawnOnce(self, cmd)) return;
    spawnDetached(self.gpa, &.{ "/bin/sh", "-c", cmd });
}

fn hostSpawnOnceArgv(ctx: *anyopaque, argv: []const []const u8) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    if (argv.len == 0) return;
    const key = spawnOnceKey(self.gpa, argv) orelse return;
    defer self.gpa.free(key);
    if (!markSpawnOnce(self, key)) return;
    spawnDetached(self.gpa, argv);
}

fn hostSetenv(ctx: *anyopaque, key: []const u8, value: ?[]const u8) void {
    _ = ctx;
    if (key.len == 0 or
        std.mem.indexOfScalar(u8, key, 0) != null or
        std.mem.indexOfScalar(u8, key, '=') != null)
    {
        log(c.WLR_ERROR, "sandwm: sand.setenv rejected invalid variable name", .{});
        return;
    }
    if (value) |v| {
        if (std.mem.indexOfScalar(u8, v, 0) != null) {
            log(c.WLR_ERROR, "sandwm: sand.setenv rejected a value containing NUL", .{});
            return;
        }
    }

    const key_z = std.heap.c_allocator.dupeZ(u8, key) catch return;
    defer std.heap.c_allocator.free(key_z);
    if (value) |v| {
        const value_z = std.heap.c_allocator.dupeZ(u8, v) catch return;
        defer std.heap.c_allocator.free(value_z);
        if (c.setenv(key_z.ptr, value_z.ptr, 1) != 0) {
            log(c.WLR_ERROR, "sandwm: sand.setenv failed for '{s}'", .{key});
        }
    } else {
        _ = c.unsetenv(key_z.ptr);
    }
}

fn hostFocusNext(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.cycleFocus();
}

fn hostFocusPrev(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.cycleFocusPrev();
}

fn hostCloseFocused(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.closeFocused();
}

fn hostGetWindowAppId(ctx: *anyopaque, window_id: u64) []const u8 {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return "";
    return toplevelAppId(t);
}

fn hostGetWindowTitle(ctx: *anyopaque, window_id: u64) []const u8 {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return "";
    return toplevelTitle(t);
}

fn hostIsWindowFocused(ctx: *anyopaque, window_id: u64) bool {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return false;
    return self.focused == t;
}

fn hostIsWindowFloating(ctx: *anyopaque, window_id: u64) bool {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return false;
    return t.floating;
}

fn hostIsWindowFullscreen(ctx: *anyopaque, window_id: u64) bool {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return false;
    return t.fullscreen;
}

fn hostIsWindowMaximized(ctx: *anyopaque, window_id: u64) bool {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return false;
    return t.maximized;
}

fn hostGetWindowWorkspace(ctx: *anyopaque, window_id: u64) u32 {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return 0;
    return t.workspace;
}

fn hostCloseWindow(ctx: *anyopaque, window_id: u64) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return;
    c.wlr_xdg_toplevel_send_close(t.xdg_toplevel);
}

fn hostSetWindowOpacity(ctx: *anyopaque, window_id: u64, alpha: f32) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return;
    t.opacity = std.math.clamp(alpha, 0.0, 1.0);
    t.has_custom_opacity = true;
    if (t.mapped and t.anim.initialized) {
        if (t.anim.animateOpacity(
            t.desiredOpacity(),
            self.runtime.config.animations,
            animation.monotonicNowNs(),
        )) {
            self.animator.markActive();
        }
        self.scheduleAllOutputFrames();
    }
}

fn hostSetWindowFloating(ctx: *anyopaque, window_id: u64, floating: bool) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.setToplevelFloatingById(window_id, floating);
}

fn hostSetWindowFullscreen(ctx: *anyopaque, window_id: u64, fullscreen: bool) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.setToplevelFullscreenById(window_id, fullscreen);
}

fn hostSetWindowMaximized(ctx: *anyopaque, window_id: u64, maximized: bool) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.setToplevelMaximizedById(window_id, maximized);
}

fn hostToggleWindowFloating(ctx: *anyopaque, window_id: u64) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return;
    if (t.fullscreen or t.maximized) return;
    self.setToplevelFloating(t, !t.floating);
}

fn hostToggleWindowFullscreen(ctx: *anyopaque, window_id: u64) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return;
    self.setToplevelFullscreen(t, !t.fullscreen);
}

fn hostToggleWindowMaximized(ctx: *anyopaque, window_id: u64) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    const t = self.findToplevelById(window_id) orelse return;
    self.toggleMaximized(t);
}

fn hostToggleFullscreen(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.toggleFocusedFullscreen();
}

fn hostToggleMaximized(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.toggleFocusedMaximized();
}

fn hostSetLayout(ctx: *anyopaque, name: []const u8) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.setActiveLayout(name);
}

fn hostCycleLayout(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.cycleLayout();
}

fn hostSwitchWorkspace(ctx: *anyopaque, workspace: u32) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.switchWorkspace(workspace);
}

fn hostMoveToWorkspace(ctx: *anyopaque, workspace: u32) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.moveFocusedToWorkspace(workspace);
}

fn hostAdjustMasterRatio(ctx: *anyopaque, delta: f32) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.adjustMasterRatio(delta);
}

fn hostAdjustMasterCount(ctx: *anyopaque, delta: i32) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.adjustMasterCount(delta);
}

fn hostSwapNext(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.swapNext();
}

fn hostSwapPrev(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.swapPrev();
}

fn hostSwapMaster(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.swapMaster();
}

fn hostToggleFloating(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.toggleFocusedFloating();
}

fn hostGetLayout(ctx: *anyopaque) []const u8 {
    const self: *Server = @ptrCast(@alignCast(ctx));
    if (!self.workspaces_initialized) return self.runtime.config.layout.default_layout;
    return self.workspaces.activeWorkspaceConst().layout_name;
}

fn hostGetWorkspace(ctx: *anyopaque) u32 {
    const self: *Server = @ptrCast(@alignCast(ctx));
    if (!self.workspaces_initialized) return 1;
    return self.workspaces.active;
}

fn ipcReload(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.runtime.requestReload();
}

fn ipcHasLayout(ctx: *anyopaque, name: []const u8) bool {
    const self: *Server = @ptrCast(@alignCast(ctx));
    if (layout_mod.isBuiltin(name)) return true;
    return self.runtime.config.layout.findCustom(name) != null;
}

fn ipcSetLayout(ctx: *anyopaque, name: []const u8) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.setActiveLayout(name);
}

fn ipcCycleLayout(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.cycleLayout();
}

fn ipcSwitchWorkspace(ctx: *anyopaque, workspace: u32) bool {
    const self: *Server = @ptrCast(@alignCast(ctx));
    if (workspace < 1 or workspace > workspace_mod.MAX_WORKSPACES) return false;
    self.switchWorkspace(workspace);
    return true;
}

fn ipcEvalLua(
    ctx: *anyopaque,
    gpa: std.mem.Allocator,
    source: []const u8,
) !engine_mod.EvalResult {
    const self: *Server = @ptrCast(@alignCast(ctx));
    return self.runtime.evalLua(gpa, source);
}

fn ipcCollectWorkspaces(
    ctx: *anyopaque,
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(ipc_mod.WorkspaceInfo),
) !void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    var id: u32 = 1;
    while (id <= workspace_mod.MAX_WORKSPACES) : (id += 1) {
        const ws = self.workspaces.getConst(id);
        try out.append(gpa, .{
            .id = id,
            .active = id == self.workspaces.active,
            .layout = ws.layout_name,
            .window_count = ws.order.items.len,
        });
    }
}

fn ipcCollectWindows(
    ctx: *anyopaque,
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(ipc_mod.WindowInfo),
) !void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    for (self.toplevels.items) |t| {
        if (!t.mapped) continue;
        try out.append(gpa, .{
            .id = t.id,
            .app_id = toplevelAppId(t),
            .title = toplevelTitle(t),
            .workspace = t.workspace,
            .floating = t.floating,
            .maximized = t.maximized,
            .focused = self.focused == t,
        });
    }
}

fn ipcQuit(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    log(c.WLR_INFO, "sandwm: quit requested via IPC", .{});
    c.wl_display_terminate(self.display);
}

fn ipcCollectXwayland(ctx: *anyopaque) ipc_mod.XwaylandInfo {
    const self: *Server = @ptrCast(@alignCast(ctx));
    return .{
        .enabled = self.runtime.config.xwayland.enabled,
        .running = self.xwayland.isRunning(),
        .display = self.xwayland.display(),
        .binary = self.xwayland.binaryName() orelse self.runtime.config.xwayland.binary,
    };
}

fn ipcToggleFullscreen(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.toggleFocusedFullscreen();
}

fn ipcToggleMaximized(ctx: *anyopaque) void {
    const self: *Server = @ptrCast(@alignCast(ctx));
    self.toggleFocusedMaximized();
}

fn hostLog(ctx: *anyopaque, level: LogLevel, msg: []const u8) void {
    _ = ctx;
    const wlr_level: c_int = switch (level) {
        .err => @intCast(c.WLR_ERROR),
        .warn => @intCast(c.WLR_ERROR),
        .info => @intCast(c.WLR_INFO),
        .debug => @intCast(c.WLR_DEBUG),
    };
    log(wlr_level, "{s}", .{msg});
}

/// Spawns `argv` via double-fork + `setsid` so launched programs are detached
/// from the compositor and never leave zombie processes.
fn spawnDetached(gpa: std.mem.Allocator, argv: []const []const u8) void {
    if (argv.len == 0) return;

    const argv_z = gpa.allocSentinel(?[*:0]const u8, argv.len, null) catch return;
    defer {
        for (argv_z) |maybe_ptr| {
            if (maybe_ptr) |ptr| gpa.free(std.mem.span(ptr));
        }
        gpa.free(argv_z);
    }

    for (argv, 0..) |arg, i| {
        const z = gpa.dupeZ(u8, arg) catch {
            for (0..i) |j| {
                gpa.free(std.mem.span(argv_z[j].?));
                argv_z[j] = null;
            }
            return;
        };
        argv_z[i] = z.ptr;
    }

    const pid1 = std.posix.fork() catch |err| {
        log(c.WLR_ERROR, "sandwm: fork failed in spawn: {s}", .{@errorName(err)});
        return;
    };
    if (pid1 == 0) {
        _ = c.setsid();
        const pid2 = std.posix.fork() catch c._exit(1);
        if (pid2 == 0) {
            _ = c.execvp(argv_z[0].?, @ptrCast(argv_z.ptr));
            c._exit(127);
        }
        c._exit(0);
    }
    _ = std.posix.waitpid(pid1, 0);
}

pub fn log(importance: c_int, comptime fmt: []const u8, args: anytype) void {
    // _wlr_log is the function behind the wlr_log() macro. A small Zig
    // wrapper keeps our call sites tidy without hiding wlroots' logger.
    const msg = std.fmt.allocPrintZ(std.heap.c_allocator, fmt, args) catch return;
    defer std.heap.c_allocator.free(msg);
    c._wlr_log(@intCast(importance), "%s", msg.ptr);
}
