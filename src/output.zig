//! Output hotplug handling: configure each new wlr_output, attach a
//! wlr_scene_output and render on the output's frame signal.

const std = @import("std");
const c = @import("c.zig").c;
const animation = @import("animation.zig");
const layer_mod = @import("layer.zig");
const layout_types = @import("layout/types.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const log = server_mod.log;

pub const Output = struct {
    server: *Server,
    wlr_output: *c.wlr_output,
    scene_output: *c.wlr_scene_output,
    /// Output rectangle minus layer-shell exclusive zones. Tiling happens here.
    usable_area: layout_types.Rect = .{},
    destroying: bool = false,
    last_width: i32 = 0,
    last_height: i32 = 0,

    frame: c.wl_listener = undefined,
    request_state: c.wl_listener = undefined,
    commit: c.wl_listener = undefined,
    destroy: c.wl_listener = undefined,
};

pub fn handleNewOutput(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const server: *Server = @fieldParentPtr("new_output", listener.?);
    const wlr_output: *c.wlr_output = @ptrCast(@alignCast(data.?));

    if (!c.wlr_output_init_render(wlr_output, server.wlr_allocator, server.renderer)) {
        log(c.WLR_ERROR, "sandwm: failed to initialize rendering for output", .{});
        return;
    }

    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    defer c.wlr_output_state_finish(&state);

    c.wlr_output_state_set_enabled(&state, true);

    const mode = c.wlr_output_preferred_mode(wlr_output);
    if (mode != null) {
        c.wlr_output_state_set_mode(&state, mode);
    } else if (wlr_output.width == 0 or wlr_output.height == 0) {
        // Headless outputs may not advertise a mode list at all.
        c.wlr_output_state_set_custom_mode(&state, 1280, 720, 0);
    }

    if (!c.wlr_output_commit_state(wlr_output, &state)) {
        log(c.WLR_ERROR, "sandwm: failed to commit initial output state", .{});
        return;
    }

    const output = server.gpa.create(Output) catch {
        log(c.WLR_ERROR, "sandwm: out of memory while adding output", .{});
        return;
    };
    output.* = .{
        .server = server,
        .wlr_output = wlr_output,
        .scene_output = undefined,
    };

    const layout_output = c.wlr_output_layout_add_auto(server.output_layout, wlr_output);
    if (layout_output == null) {
        log(c.WLR_ERROR, "sandwm: failed to add output to layout", .{});
        server.gpa.destroy(output);
        return;
    }

    const scene_output = c.wlr_scene_output_create(server.scene, wlr_output);
    if (scene_output == null) {
        log(c.WLR_ERROR, "sandwm: failed to create scene output", .{});
        server.gpa.destroy(output);
        return;
    }
    output.scene_output = scene_output;
    c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);

    server.outputs.append(server.gpa, output) catch {
        log(c.WLR_ERROR, "sandwm: out of memory while tracking output", .{});
        c.wlr_scene_output_destroy(scene_output);
        server.gpa.destroy(output);
        return;
    };

    output.frame.notify = handleFrame;
    c.wl_signal_add(&wlr_output.events.frame, &output.frame);
    output.request_state.notify = handleRequestState;
    c.wl_signal_add(&wlr_output.events.request_state, &output.request_state);
    output.commit.notify = handleCommit;
    c.wl_signal_add(&wlr_output.events.commit, &output.commit);
    output.destroy.notify = handleDestroy;
    c.wl_signal_add(&wlr_output.events.destroy, &output.destroy);

    output.last_width = wlr_output.width;
    output.last_height = wlr_output.height;

    var output_box: c.wlr_box = undefined;
    c.wlr_output_layout_get_box(server.output_layout, wlr_output, &output_box);
    output.usable_area = .{
        .x = output_box.x,
        .y = output_box.y,
        .width = output_box.width,
        .height = output_box.height,
    };

    const name = std.mem.span(@as([*:0]const u8, @ptrCast(wlr_output.name)));
    log(c.WLR_INFO, "sandwm: new output {s} ({d}x{d})", .{
        name,
        wlr_output.width,
        wlr_output.height,
    });

    // New output area: place layer surfaces, then recompute tiles for the
    // active workspace inside the resulting usable area.
    server.arrangeLayers();
    server.protocols.onOutputAdded(wlr_output);
}

fn handleFrame(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const output: *Output = @fieldParentPtr("frame", listener.?);
    const server = output.server;
    if (server.shutting_down) return;

    const now_ns = animation.monotonicNowNs();
    _ = server.tickAnimations(now_ns);
    server.prepareVisibleDecorations();

    if (server.gles2) |gles2| {
        var state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);

        const pass = c.wlr_output_begin_render_pass(output.wlr_output, &state, null);
        if (pass != null) {
            gles2.renderOutput(
                output.wlr_output,
                server.output_layout,
                server.windows_tree,
                server.layer_surfaces.items,
                server.isLocked(),
                server.protocols.lockSurfaces(),
                server.workspaces.active,
                server.focused,
                server.runtime.config.style,
                server.runtime.config.decoration.enabled,
                &state,
                now_ns,
            );
            c.wlr_output_add_software_cursors_to_render_pass(output.wlr_output, pass, null);
            if (c.wlr_render_pass_submit(pass)) {
                _ = c.wlr_output_commit_state(output.wlr_output, &state);
            } else {
                log(c.WLR_ERROR, "sandwm: failed to submit GLES2 render pass", .{});
            }
        } else {
            commitSceneFallback(output);
        }
    } else {
        commitSceneFallback(output);
    }

    if (server.animator.any_active) {
        c.wlr_output_schedule_frame(output.wlr_output);
    }
}

fn commitSceneFallback(output: *Output) void {
    _ = c.wlr_scene_output_commit(output.scene_output, null);

    var now: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &now);
    c.wlr_scene_output_send_frame_done(output.scene_output, &now);
}

fn handleRequestState(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const output: *Output = @fieldParentPtr("request_state", listener.?);
    if (output.server.shutting_down) return;
    const event: *c.wlr_output_event_request_state = @ptrCast(@alignCast(data.?));
    _ = c.wlr_output_commit_state(output.wlr_output, event.state);
}

/// Output commits carry mode/window-size changes (mode switches, headless
/// resize, fractional scale). Re-layout only when the pixel size changed.
fn handleCommit(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const output: *Output = @fieldParentPtr("commit", listener.?);
    if (output.server.shutting_down) return;

    const width = output.wlr_output.width;
    const height = output.wlr_output.height;
    if (width == output.last_width and height == output.last_height) return;

    output.last_width = width;
    output.last_height = height;
    if (width > 0 and height > 0) {
        output.server.arrangeLayers();
        output.server.protocols.onOutputLayoutChanged();
    }
}

fn handleDestroy(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = data;
    const output: *Output = @fieldParentPtr("destroy", listener.?);
    const server = output.server;

    c.wl_list_remove(&output.frame.link);
    c.wl_list_remove(&output.request_state.link);
    c.wl_list_remove(&output.commit.link);
    c.wl_list_remove(&output.destroy.link);

    // Layer surfaces belong to this output; destroy them before the Output
    // record (and the wlr_output) disappears.
    output.destroying = true;
    layer_mod.handleOutputDestroyed(server, output);

    for (server.outputs.items, 0..) |item, i| {
        if (item == output) {
            _ = server.outputs.orderedRemove(i);
            break;
        }
    }

    if (server.gles2) |gles2| {
        gles2.removeOutput(output.wlr_output);
    }

    server.protocols.onOutputRemoved(output.wlr_output);
    server.gpa.destroy(output);
    server.arrange();
}
