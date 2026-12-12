//! One place for all C imports. Keeping `@cImport` in a single module makes
//! compilation predictable and gives every Zig module the same view of the
//! wlroots / Wayland / xkbcommon APIs.
//!
//! wlroots 0.20 still exposes parts of its C API behind WLR_USE_UNSTABLE.
//! We define it here before any wlroots header is pulled in.

pub const c = @cImport({
    @cDefine("WLR_USE_UNSTABLE", "1");
    @cDefine("_GNU_SOURCE", "1");

    // Wayland core (server side)
    @cInclude("wayland-server-core.h");
    @cInclude("wayland-server-protocol.h");
    @cInclude("pixman.h");

    // wlroots
    @cInclude("wlr/backend.h");
    @cInclude("wlr/render/allocator.h");
    @cInclude("wlr/render/egl.h");
    @cInclude("wlr/render/gles2.h");
    @cInclude("wlr/render/pass.h");
    @cInclude("wlr/render/wlr_renderer.h");
    @cInclude("wlr/render/wlr_texture.h");
    @cInclude("wlr/types/wlr_alpha_modifier_v1.h");
    @cInclude("wlr/types/wlr_buffer.h");
    @cInclude("wlr/types/wlr_compositor.h");
    @cInclude("wlr/types/wlr_content_type_v1.h");
    @cInclude("wlr/types/wlr_cursor.h");
    @cInclude("wlr/types/wlr_cursor_shape_v1.h");
    @cInclude("wlr/types/wlr_data_control_v1.h");
    @cInclude("wlr/types/wlr_data_device.h");
    @cInclude("wlr/types/wlr_export_dmabuf_v1.h");
    @cInclude("wlr/types/wlr_ext_data_control_v1.h");
    @cInclude("wlr/types/wlr_ext_foreign_toplevel_list_v1.h");
    @cInclude("wlr/types/wlr_ext_image_capture_source_v1.h");
    @cInclude("wlr/types/wlr_ext_image_copy_capture_v1.h");
    @cInclude("wlr/types/wlr_ext_workspace_v1.h");
    @cInclude("wlr/types/wlr_fixes.h");
    @cInclude("wlr/types/wlr_foreign_toplevel_management_v1.h");
    @cInclude("wlr/types/wlr_fractional_scale_v1.h");
    @cInclude("wlr/types/wlr_gamma_control_v1.h");
    @cInclude("wlr/types/wlr_idle_inhibit_v1.h");
    @cInclude("wlr/types/wlr_idle_notify_v1.h");
    @cInclude("wlr/types/wlr_input_device.h");
    @cInclude("wlr/types/wlr_keyboard.h");
    @cInclude("wlr/types/wlr_keyboard_shortcuts_inhibit_v1.h");
    @cInclude("wlr/types/wlr_layer_shell_v1.h");
    @cInclude("wlr/types/wlr_linux_drm_syncobj_v1.h");
    @cInclude("wlr/types/wlr_output.h");
    @cInclude("wlr/types/wlr_output_layout.h");
    @cInclude("wlr/types/wlr_output_management_v1.h");
    @cInclude("wlr/types/wlr_output_power_management_v1.h");
    @cInclude("wlr/types/wlr_pointer.h");
    @cInclude("wlr/types/wlr_pointer_constraints_v1.h");
    @cInclude("wlr/types/wlr_pointer_gestures_v1.h");
    @cInclude("wlr/types/wlr_presentation_time.h");
    @cInclude("wlr/types/wlr_primary_selection.h");
    @cInclude("wlr/types/wlr_primary_selection_v1.h");
    @cInclude("wlr/types/wlr_relative_pointer_v1.h");
    @cInclude("wlr/types/wlr_scene.h");
    @cInclude("wlr/types/wlr_screencopy_v1.h");
    @cInclude("wlr/types/wlr_seat.h");
    @cInclude("wlr/types/wlr_session_lock_v1.h");
    @cInclude("wlr/types/wlr_single_pixel_buffer_v1.h");
    @cInclude("wlr/types/wlr_subcompositor.h");
    @cInclude("wlr/types/wlr_viewporter.h");
    @cInclude("wlr/types/wlr_xcursor_manager.h");
    @cInclude("wlr/types/wlr_xdg_activation_v1.h");
    @cInclude("wlr/types/wlr_xdg_decoration_v1.h");
    @cInclude("wlr/types/wlr_xdg_dialog_v1.h");
    @cInclude("wlr/types/wlr_xdg_foreign_registry.h");
    @cInclude("wlr/types/wlr_xdg_foreign_v1.h");
    @cInclude("wlr/types/wlr_xdg_foreign_v2.h");
    @cInclude("wlr/types/wlr_xdg_output_v1.h");
    @cInclude("wlr/types/wlr_xdg_shell.h");
    @cInclude("wlr/types/wlr_xdg_system_bell_v1.h");
    @cInclude("wlr/types/wlr_xdg_toplevel_icon_v1.h");
    @cInclude("wlr/types/wlr_xdg_toplevel_tag_v1.h");
    @cInclude("wlr/util/box.h");
    @cInclude("wlr/util/edges.h");
    @cInclude("wlr/util/log.h");
    @cInclude("wlr/util/region.h");
    @cInclude("wlr/util/transform.h");

    // OpenGL ES 2.0 / EGL (used by the custom GLES2 renderer)
    @cInclude("EGL/egl.h");
    @cInclude("GLES2/gl2.h");
    @cInclude("GLES2/gl2ext.h");

    // Input / keyboard handling
    @cInclude("xkbcommon/xkbcommon.h");

    // libc bits used by the event loop and the startup command
    @cInclude("signal.h");
    @cInclude("stdlib.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});
