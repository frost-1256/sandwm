//! Custom GLES2 rendering pipeline cooperating with wlroots 0.20.2.
//!
//! Renders per-frame output backgrounds, SDF rounded drop shadows, Dual Kawase
//! backdrop blur (with per-output FBO caching), SDF rounded window/subsurface
//! textures (`GL_TEXTURE_2D` & `GL_TEXTURE_EXTERNAL_OES`), SDF gradient
//! borders, and user-provided Lua custom GLSL fragment shaders with automatic
//! fallback on compile/link errors.

const std = @import("std");
const c = @import("../c.zig").c;
const animation = @import("../animation.zig");
const config_mod = @import("../config.zig");
const decoration_mod = @import("../decoration.zig");
const font = @import("font.zig");
const layer_mod = @import("../layer.zig");
const protocols_mod = @import("../protocols.zig");
const shaders = @import("shaders.zig");
const toplevel_mod = @import("../toplevel.zig");

const BorderColor = config_mod.BorderColor;
const Color = config_mod.Color;
const RectF = animation.RectF;
const StyleConfig = config_mod.StyleConfig;
const Toplevel = toplevel_mod.Toplevel;

pub const max_blur_passes: u32 = 6;

const Program = struct {
    id: c.GLuint = 0,
    u_proj: c.GLint = -1,
    u_rect: c.GLint = -1,
    u_tex_rect: c.GLint = -1,
    u_tex: c.GLint = -1,
    u_color0: c.GLint = -1,
    u_color1: c.GLint = -1,
    u_dir: c.GLint = -1,
    u_box_size: c.GLint = -1,
    u_radius: c.GLint = -1,
    u_range: c.GLint = -1,
    u_color: c.GLint = -1,
    u_opacity: c.GLint = -1,
    u_offset: c.GLint = -1,
    u_clip_interior: c.GLint = -1,
    u_halfpixel: c.GLint = -1,
    u_fb_size: c.GLint = -1,
    u_size: c.GLint = -1,
    u_has_alpha: c.GLint = -1,
    u_clip_enabled: c.GLint = -1,
    u_clip_offset: c.GLint = -1,
    u_clip_size: c.GLint = -1,
    u_clip_radius: c.GLint = -1,
    u_inner_size: c.GLint = -1,
    u_outer_size: c.GLint = -1,
    u_quad_size: c.GLint = -1,
    u_radius_inner: c.GLint = -1,
    u_radius_outer: c.GLint = -1,
    u_time: c.GLint = -1,
    u_focused: c.GLint = -1,
    u_params: c.GLint = -1,
    u_p0: c.GLint = -1,
    u_p1: c.GLint = -1,
    u_half_width: c.GLint = -1,

    fn deinit(self: *Program) void {
        if (self.id != 0) {
            c.glDeleteProgram(self.id);
            self.id = 0;
        }
    }

    fn initFrom(id: c.GLuint) Program {
        const p = Program{
            .id = id,
            .u_proj = c.glGetUniformLocation(id, "u_proj"),
            .u_rect = c.glGetUniformLocation(id, "u_rect"),
            .u_tex_rect = c.glGetUniformLocation(id, "u_tex_rect"),
            .u_tex = c.glGetUniformLocation(id, "u_tex"),
            .u_color0 = c.glGetUniformLocation(id, "u_color0"),
            .u_color1 = c.glGetUniformLocation(id, "u_color1"),
            .u_dir = c.glGetUniformLocation(id, "u_dir"),
            .u_box_size = c.glGetUniformLocation(id, "u_box_size"),
            .u_radius = c.glGetUniformLocation(id, "u_radius"),
            .u_range = c.glGetUniformLocation(id, "u_range"),
            .u_color = c.glGetUniformLocation(id, "u_color"),
            .u_opacity = c.glGetUniformLocation(id, "u_opacity"),
            .u_offset = c.glGetUniformLocation(id, "u_offset"),
            .u_clip_interior = c.glGetUniformLocation(id, "u_clip_interior"),
            .u_halfpixel = c.glGetUniformLocation(id, "u_halfpixel"),
            .u_fb_size = c.glGetUniformLocation(id, "u_fb_size"),
            .u_size = c.glGetUniformLocation(id, "u_size"),
            .u_has_alpha = c.glGetUniformLocation(id, "u_has_alpha"),
            .u_clip_enabled = c.glGetUniformLocation(id, "u_clip_enabled"),
            .u_clip_offset = c.glGetUniformLocation(id, "u_clip_offset"),
            .u_clip_size = c.glGetUniformLocation(id, "u_clip_size"),
            .u_clip_radius = c.glGetUniformLocation(id, "u_clip_radius"),
            .u_inner_size = c.glGetUniformLocation(id, "u_inner_size"),
            .u_outer_size = c.glGetUniformLocation(id, "u_outer_size"),
            .u_quad_size = c.glGetUniformLocation(id, "u_quad_size"),
            .u_radius_inner = c.glGetUniformLocation(id, "u_radius_inner"),
            .u_radius_outer = c.glGetUniformLocation(id, "u_radius_outer"),
            .u_time = c.glGetUniformLocation(id, "u_time"),
            .u_focused = c.glGetUniformLocation(id, "u_focused"),
            .u_params = c.glGetUniformLocation(id, "u_params"),
            .u_p0 = c.glGetUniformLocation(id, "u_p0"),
            .u_p1 = c.glGetUniformLocation(id, "u_p1"),
            .u_half_width = c.glGetUniformLocation(id, "u_half_width"),
        };
        // The sampler always reads texture unit 0; uniform state is stored per
        // program, so bind it once at link time instead of on every draw call.
        c.glUseProgram(id);
        if (p.u_tex >= 0) c.glUniform1i(p.u_tex, 0);
        return p;
    }
};

const OutputBlurBuffers = struct {
    wlr_output: *c.wlr_output,
    fb_width: i32 = 0,
    fb_height: i32 = 0,
    passes: u32 = 0,
    scene_fbo: c.GLuint = 0,
    scene_tex: c.GLuint = 0,
    mip_fbos: [max_blur_passes]c.GLuint = .{0} ** max_blur_passes,
    mip_texs: [max_blur_passes]c.GLuint = .{0} ** max_blur_passes,
    mip_widths: [max_blur_passes]i32 = .{0} ** max_blur_passes,
    mip_heights: [max_blur_passes]i32 = .{0} ** max_blur_passes,

    fn destroyGl(self: *OutputBlurBuffers) void {
        if (self.scene_fbo != 0) {
            c.glDeleteFramebuffers(1, &self.scene_fbo);
            self.scene_fbo = 0;
        }
        if (self.scene_tex != 0) {
            c.glDeleteTextures(1, &self.scene_tex);
            self.scene_tex = 0;
        }
        for (&self.mip_fbos) |*fbo| {
            if (fbo.* != 0) {
                c.glDeleteFramebuffers(1, fbo);
                fbo.* = 0;
            }
        }
        for (&self.mip_texs) |*tex| {
            if (tex.* != 0) {
                c.glDeleteTextures(1, tex);
                tex.* = 0;
            }
        }
        self.fb_width = 0;
        self.fb_height = 0;
        self.passes = 0;
    }

    fn ensure(self: *OutputBlurBuffers, fb_width: i32, fb_height: i32, passes: u32) bool {
        if (fb_width <= 0 or fb_height <= 0 or passes == 0) return false;
        const clamped_passes = @min(passes, max_blur_passes);
        if (self.scene_fbo != 0 and
            self.fb_width == fb_width and
            self.fb_height == fb_height and
            self.passes == clamped_passes)
        {
            return true;
        }

        self.destroyGl();

        if (!createColorTarget(fb_width, fb_height, &self.scene_fbo, &self.scene_tex)) {
            self.destroyGl();
            return false;
        }

        var w = @max(@divTrunc(fb_width, 2), 1);
        var h = @max(@divTrunc(fb_height, 2), 1);
        var i: usize = 0;
        while (i < clamped_passes) : (i += 1) {
            if (!createColorTarget(w, h, &self.mip_fbos[i], &self.mip_texs[i])) {
                self.destroyGl();
                return false;
            }
            self.mip_widths[i] = w;
            self.mip_heights[i] = h;
            w = @max(@divTrunc(w, 2), 1);
            h = @max(@divTrunc(h, 2), 1);
        }

        self.fb_width = fb_width;
        self.fb_height = fb_height;
        self.passes = clamped_passes;
        return true;
    }
};

const EglGuard = struct {
    display: c.EGLDisplay,
    prev_display: c.EGLDisplay,
    prev_draw: c.EGLSurface,
    prev_read: c.EGLSurface,
    prev_context: c.EGLContext,
    active: bool,

    fn enter(wlr_renderer: *c.wlr_renderer) ?EglGuard {
        const wlr_egl = c.wlr_gles2_renderer_get_egl(wlr_renderer) orelse return null;
        const dpy = c.wlr_egl_get_display(wlr_egl);
        const ctx = c.wlr_egl_get_context(wlr_egl);
        if (dpy == null or ctx == null) return null;

        const prev_dpy = c.eglGetCurrentDisplay();
        const prev_draw = c.eglGetCurrentSurface(c.EGL_DRAW);
        const prev_read = c.eglGetCurrentSurface(c.EGL_READ);
        const prev_ctx = c.eglGetCurrentContext();

        if (prev_dpy == dpy and prev_ctx == ctx) {
            return .{
                .display = dpy,
                .prev_display = prev_dpy,
                .prev_draw = prev_draw,
                .prev_read = prev_read,
                .prev_context = prev_ctx,
                .active = false,
            };
        }

        if (c.eglMakeCurrent(dpy, null, null, ctx) != c.EGL_TRUE) {
            return null;
        }
        return .{
            .display = dpy,
            .prev_display = prev_dpy,
            .prev_draw = prev_draw,
            .prev_read = prev_read,
            .prev_context = prev_ctx,
            .active = true,
        };
    }

    fn leave(self: EglGuard) void {
        if (!self.active) return;
        if (self.prev_display != null) {
            _ = c.eglMakeCurrent(self.prev_display, self.prev_draw, self.prev_read, self.prev_context);
        } else {
            _ = c.eglMakeCurrent(self.display, null, null, null);
        }
    }
};

const CompiledNamedShader = struct {
    name: []u8,
    source: []u8,
    prog: Program = .{},
    compiled: bool = false,
};

pub const Gles2Renderer = struct {
    gpa: std.mem.Allocator,
    wlr_renderer: *c.wlr_renderer,
    has_oes_ext: bool = false,
    initialized_gl: bool = false,
    quad_vbo: c.GLuint = 0,
    font_tex: c.GLuint = 0,

    background_prog: Program = .{},
    shadow_prog: Program = .{},
    blur_down_prog: Program = .{},
    blur_up_prog: Program = .{},
    rounded_blur_prog: Program = .{},
    rounded_tex_prog: Program = .{},
    rounded_tex_oes_prog: Program = .{},
    border_prog: Program = .{},
    blit_prog: Program = .{},
    rect_prog: Program = .{},
    line_prog: Program = .{},
    text_prog: Program = .{},

    custom_prog: Program = .{},
    custom_oes_prog: Program = .{},
    custom_shader_source: ?[]u8 = null,
    named_shaders: std.ArrayListUnmanaged(CompiledNamedShader) = .{},

    output_buffers: std.ArrayListUnmanaged(OutputBlurBuffers) = .{},
    /// Toplevel gather buffer reused across frames so rendering does not
    /// allocate/free an ArrayList on every output frame.
    visible: std.ArrayListUnmanaged(*Toplevel) = .{},

    /// Cached GL state. Invalidated at the start of every render pass because
    /// wlroots may leave arbitrary state behind after `begin_render_pass`.
    current_program: c.GLuint = 0,
    current_fbo: c.GLuint = std.math.maxInt(c.GLuint),
    current_viewport_w: i32 = -1,
    current_viewport_h: i32 = -1,

    pub fn init(
        gpa: std.mem.Allocator,
        wlr_renderer: *c.wlr_renderer,
        initial_custom_shader: ?[]const u8,
    ) !*Gles2Renderer {
        const self = try gpa.create(Gles2Renderer);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .wlr_renderer = wlr_renderer,
            .has_oes_ext = c.wlr_gles2_renderer_check_ext(wlr_renderer, "GL_OES_EGL_image_external"),
        };

        if (EglGuard.enter(wlr_renderer)) |guard| {
            defer guard.leave();
            self.initGlResources();
            self.applyCustomShaderSource(initial_custom_shader);
        } else if (initial_custom_shader) |src| {
            self.custom_shader_source = try gpa.dupe(u8, src);
        }

        return self;
    }

    pub fn deinit(self: *Gles2Renderer) void {
        if (EglGuard.enter(self.wlr_renderer)) |guard| {
            defer guard.leave();
            self.destroyGlResources();
        }
        if (self.custom_shader_source) |src| {
            self.gpa.free(src);
        }
        for (self.named_shaders.items) |ns| {
            self.gpa.free(ns.name);
            self.gpa.free(ns.source);
        }
        self.named_shaders.deinit(self.gpa);
        self.visible.deinit(self.gpa);
        self.output_buffers.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Compiles and caches named GLSL ES 1.00 fragment shaders registered via
    /// `sand.register_shader`. Compile/link failures are logged and safely
    /// skipped so the compositor never crashes.
    pub fn syncNamedShaders(self: *Gles2Renderer, items: []const config_mod.NamedShader) void {
        var next_list: std.ArrayListUnmanaged(CompiledNamedShader) = .{};

        const guard = EglGuard.enter(self.wlr_renderer);
        defer if (guard) |g| g.leave();
        const can_compile = guard != null and self.initialized_gl;

        for (items) |item| {
            var reused: ?CompiledNamedShader = null;
            for (self.named_shaders.items, 0..) |*existing, idx| {
                if (std.mem.eql(u8, existing.name, item.name) and
                    std.mem.eql(u8, existing.source, item.source))
                {
                    reused = self.named_shaders.orderedRemove(idx);
                    break;
                }
            }
            if (reused) |entry| {
                next_list.append(self.gpa, entry) catch {};
                continue;
            }

            const name_copy = self.gpa.dupe(u8, item.name) catch continue;
            const src_copy = self.gpa.dupe(u8, item.source) catch {
                self.gpa.free(name_copy);
                continue;
            };
            var entry = CompiledNamedShader{
                .name = name_copy,
                .source = src_copy,
            };
            if (can_compile) {
                self.compileNamedShaderEntry(&entry);
            }
            next_list.append(self.gpa, entry) catch {
                if (can_compile) entry.prog.deinit();
                self.gpa.free(name_copy);
                self.gpa.free(src_copy);
            };
        }

        for (self.named_shaders.items) |*old| {
            if (guard != null) old.prog.deinit();
            self.gpa.free(old.name);
            self.gpa.free(old.source);
        }
        self.named_shaders.deinit(self.gpa);
        self.named_shaders = next_list;
    }

    fn compileNamedShaderEntry(self: *Gles2Renderer, entry: *CompiledNamedShader) void {
        entry.prog.deinit();
        entry.compiled = true;
        const src_z = self.gpa.dupeZ(u8, entry.source) catch return;
        defer self.gpa.free(src_z);

        if (linkProgram(self.gpa, shaders.quad_vert, src_z, entry.name)) |prog| {
            entry.prog = prog;
            wlrLog(c.WLR_INFO, "sandwm: compiled decoration shader '{s}'", .{entry.name});
        } else |_| {
            wlrLog(c.WLR_ERROR, "sandwm: decoration shader '{s}' compile/link failed; skipping", .{entry.name});
        }
    }

    pub fn removeOutput(self: *Gles2Renderer, wlr_output: *c.wlr_output) void {
        for (self.output_buffers.items, 0..) |*buf, i| {
            if (buf.wlr_output == wlr_output) {
                if (EglGuard.enter(self.wlr_renderer)) |guard| {
                    defer guard.leave();
                    buf.destroyGl();
                }
                _ = self.output_buffers.orderedRemove(i);
                return;
            }
        }
    }

    /// Updates the user custom fragment shader when `custom_shader` changes
    /// during config hot reload. On compile/link error, logs an error and
    /// safely clears `custom_prog` so the standard rounded texture shader runs.
    pub fn updateCustomShader(self: *Gles2Renderer, maybe_src: ?[]const u8) void {
        const same = if (self.custom_shader_source) |cur|
            if (maybe_src) |next| std.mem.eql(u8, cur, next) else false
        else
            maybe_src == null;
        if (same) return;

        if (EglGuard.enter(self.wlr_renderer)) |guard| {
            defer guard.leave();
            self.applyCustomShaderSource(maybe_src);
        } else {
            self.setStoredCustomSource(maybe_src);
        }
    }

    fn setStoredCustomSource(self: *Gles2Renderer, maybe_src: ?[]const u8) void {
        if (self.custom_shader_source) |old| {
            self.gpa.free(old);
            self.custom_shader_source = null;
        }
        if (maybe_src) |src| {
            self.custom_shader_source = self.gpa.dupe(u8, src) catch null;
        }
    }

    fn applyCustomShaderSource(self: *Gles2Renderer, maybe_src: ?[]const u8) void {
        self.setStoredCustomSource(maybe_src);
        self.custom_prog.deinit();
        self.custom_oes_prog.deinit();

        const src = maybe_src orelse return;
        const src_z = self.gpa.dupeZ(u8, src) catch return;
        defer self.gpa.free(src_z);

        if (linkProgram(self.gpa, shaders.quad_vert, src_z, "custom_shader")) |prog| {
            self.custom_prog = prog;
            wlrLog(c.WLR_INFO, "sandwm: compiled custom GLES2 fragment shader", .{});
        } else |_| {
            wlrLog(c.WLR_ERROR, "sandwm: custom_shader compile/link failed; falling back to standard shader", .{});
            return;
        }

        if (self.has_oes_ext) {
            if (shaders.buildCustomOesSource(self.gpa, src)) |oes_src| {
                defer self.gpa.free(oes_src);
                if (linkProgram(self.gpa, shaders.quad_vert, oes_src, "custom_shader_oes")) |oes_prog| {
                    self.custom_oes_prog = oes_prog;
                } else |_| {}
            } else |_| {}
        }
    }

    fn initGlResources(self: *Gles2Renderer) void {
        if (self.initialized_gl) return;

        const quad_vertices = [_]f32{
            0.0, 0.0,
            1.0, 0.0,
            0.0, 1.0,
            1.0, 1.0,
        };
        c.glGenBuffers(1, &self.quad_vbo);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.quad_vbo);
        c.glBufferData(
            c.GL_ARRAY_BUFFER,
            @sizeOf(@TypeOf(quad_vertices)),
            &quad_vertices,
            c.GL_STATIC_DRAW,
        );
        c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);

        self.background_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.background_frag, "background") catch .{};
        self.shadow_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.shadow_frag, "shadow") catch .{};
        self.blur_down_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.blur_down_frag, "blur_down") catch .{};
        self.blur_up_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.blur_up_frag, "blur_up") catch .{};
        self.rounded_blur_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.rounded_blur_frag, "rounded_blur") catch .{};
        self.rounded_tex_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.rounded_tex_frag, "rounded_tex") catch .{};
        if (self.has_oes_ext) {
            self.rounded_tex_oes_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.rounded_tex_oes_frag, "rounded_tex_oes") catch .{};
        }
        self.border_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.border_frag, "border") catch .{};
        self.blit_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.blit_frag, "blit") catch .{};
        self.rect_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.rect_frag, "rect") catch .{};
        self.line_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.line_frag, "line") catch .{};
        self.text_prog = linkProgram(self.gpa, shaders.quad_vert, shaders.text_frag, "text") catch .{};

        const atlas = font.buildAtlasRgba();
        c.glGenTextures(1, &self.font_tex);
        c.glBindTexture(c.GL_TEXTURE_2D, self.font_tex);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glTexImage2D(
            c.GL_TEXTURE_2D,
            0,
            c.GL_RGBA,
            @intCast(font.atlas_w),
            @intCast(font.atlas_h),
            0,
            c.GL_RGBA,
            c.GL_UNSIGNED_BYTE,
            &atlas,
        );
        c.glBindTexture(c.GL_TEXTURE_2D, 0);

        self.initialized_gl = true;
        for (self.named_shaders.items) |*entry| {
            if (!entry.compiled) self.compileNamedShaderEntry(entry);
        }
        wlrLog(c.WLR_INFO, "sandwm: GLES2 custom shaders initialized (OES_EGL_image_external={})", .{
            self.has_oes_ext,
        });
    }

    fn destroyGlResources(self: *Gles2Renderer) void {
        for (self.output_buffers.items) |*buf| {
            buf.destroyGl();
        }
        for (self.named_shaders.items) |*entry| {
            entry.prog.deinit();
            entry.compiled = false;
        }
        self.background_prog.deinit();
        self.shadow_prog.deinit();
        self.blur_down_prog.deinit();
        self.blur_up_prog.deinit();
        self.rounded_blur_prog.deinit();
        self.rounded_tex_prog.deinit();
        self.rounded_tex_oes_prog.deinit();
        self.border_prog.deinit();
        self.blit_prog.deinit();
        self.rect_prog.deinit();
        self.line_prog.deinit();
        self.text_prog.deinit();
        self.custom_prog.deinit();
        self.custom_oes_prog.deinit();
        if (self.font_tex != 0) {
            c.glDeleteTextures(1, &self.font_tex);
            self.font_tex = 0;
        }
        if (self.quad_vbo != 0) {
            c.glDeleteBuffers(1, &self.quad_vbo);
            self.quad_vbo = 0;
        }
        self.initialized_gl = false;
    }

    fn getOrCreateOutputBuffers(self: *Gles2Renderer, wlr_output: *c.wlr_output) ?*OutputBlurBuffers {
        for (self.output_buffers.items) |*buf| {
            if (buf.wlr_output == wlr_output) return buf;
        }
        self.output_buffers.append(self.gpa, .{ .wlr_output = wlr_output }) catch return null;
        return &self.output_buffers.items[self.output_buffers.items.len - 1];
    }

    fn useProgram(self: *Gles2Renderer, id: c.GLuint) void {
        if (self.current_program != id) {
            c.glUseProgram(id);
            self.current_program = id;
        }
    }

    fn bindFramebuffer(self: *Gles2Renderer, fbo: c.GLuint) void {
        if (self.current_fbo != fbo) {
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
            self.current_fbo = fbo;
        }
    }

    fn setViewport(self: *Gles2Renderer, width: i32, height: i32) void {
        if (self.current_viewport_w != width or self.current_viewport_h != height) {
            c.glViewport(0, 0, width, height);
            self.current_viewport_w = width;
            self.current_viewport_h = height;
        }
    }

    /// wlroots leaves arbitrary GL state behind after `begin_render_pass`;
    /// treat every cached value as stale at the start of our frame.
    fn invalidateGlStateCache(self: *Gles2Renderer) void {
        self.current_program = std.math.maxInt(c.GLuint);
        self.current_fbo = std.math.maxInt(c.GLuint);
        self.current_viewport_w = -1;
        self.current_viewport_h = -1;
    }

    fn restoreOutputState(self: *Gles2Renderer, output_fbo: c.GLuint, fb_w: i32, fb_h: i32) void {
        self.bindFramebuffer(output_fbo);
        self.setViewport(fb_w, fb_h);
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glDisableVertexAttribArray(0);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, 0);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, 0);
        self.useProgram(0);
    }

    /// Renders the complete compositor frame for `wlr_output` into `state.buffer`.
    /// Must be called while `wlr_output_begin_render_pass` is active (EGL current).
    pub fn renderOutput(
        self: *Gles2Renderer,
        wlr_output: *c.wlr_output,
        output_layout: *c.wlr_output_layout,
        windows_tree: *c.wlr_scene_tree,
        layers: []const *layer_mod.LayerSurface,
        is_locked: bool,
        lock_surfaces: []const *protocols_mod.LockSurface,
        active_workspace: u32,
        focused_toplevel: ?*Toplevel,
        style: StyleConfig,
        decoration_enabled: bool,
        state: *c.wlr_output_state,
        now_ns: u64,
    ) void {
        if (!self.initialized_gl) {
            self.initGlResources();
            if (self.custom_shader_source) |src| {
                const copy = self.gpa.dupe(u8, src) catch null;
                defer if (copy) |s| self.gpa.free(s);
                self.applyCustomShaderSource(copy);
            }
        }
        if (self.quad_vbo == 0 or self.background_prog.id == 0) return;

        const buffer: *c.wlr_buffer = @ptrCast(state.buffer orelse return);
        const output_fbo = c.wlr_gles2_renderer_get_buffer_fbo(self.wlr_renderer, buffer);
        const fb_w = buffer.width;
        const fb_h = buffer.height;
        if (fb_w <= 0 or fb_h <= 0) return;

        var out_box: c.wlr_box = undefined;
        c.wlr_output_layout_get_box(output_layout, wlr_output, &out_box);
        var eff_w_i: c_int = 0;
        var eff_h_i: c_int = 0;
        c.wlr_output_effective_resolution(wlr_output, &eff_w_i, &eff_h_i);
        if (eff_w_i <= 0 or eff_h_i <= 0) return;
        const eff_w: f32 = @floatFromInt(eff_w_i);
        const eff_h: f32 = @floatFromInt(eff_h_i);

        const proj = buildOutputProjection(eff_w, eff_h, wlr_output.transform);
        const now_ts = nsToTimespec(now_ns);
        const time_sec: f32 = @floatCast(@as(f64, @floatFromInt(now_ns)) / 1_000_000_000.0);

        self.invalidateGlStateCache();
        // All custom shaders sample GL_TEXTURE0; set the active unit once per
        // frame instead of on every textured quad.
        c.glActiveTexture(c.GL_TEXTURE0);

        if (is_locked) {
            c.glBindBuffer(c.GL_ARRAY_BUFFER, self.quad_vbo);
            c.glEnableVertexAttribArray(0);
            c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);
            c.glDisable(c.GL_SCISSOR_TEST);
            c.glDisable(c.GL_DEPTH_TEST);
            c.glEnable(c.GL_BLEND);
            c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);

            self.bindFramebuffer(output_fbo);
            self.setViewport(fb_w, fb_h);
            c.glClearColor(0.0, 0.0, 0.0, 1.0);
            c.glClear(c.GL_COLOR_BUFFER_BIT);

            for (lock_surfaces) |ls| {
                if (!ls.mapped) continue;
                if (ls.wlr_lock_surface.output != wlr_output) continue;
                var ctx = LayerDrawCtx{
                    .renderer = self,
                    .wlr_output = wlr_output,
                    .proj = &proj,
                    .root_x = 0.0,
                    .root_y = 0.0,
                    .time_sec = time_sec,
                    .now_ts = now_ts,
                };
                c.wlr_surface_for_each_surface(
                    ls.wlr_lock_surface.surface,
                    drawLayerSurfaceCallback,
                    &ctx,
                );
            }

            self.restoreOutputState(output_fbo, fb_w, fb_h);
            return;
        }

        // Gather visible toplevels in bottom-to-top scene order. The buffer is
        // retained across frames to avoid a heap allocation per output frame.
        const visible = &self.visible;
        visible.clearRetainingCapacity();

        var any_translucent = false;
        var any_deco_blur = false;
        var deco_blur_passes: u32 = 0;
        var fullscreen_cover = false;
        const out_x_f: f32 = @floatFromInt(out_box.x);
        const out_y_f: f32 = @floatFromInt(out_box.y);
        const out_w_f: f32 = @floatFromInt(out_box.width);
        const out_h_f: f32 = @floatFromInt(out_box.height);

        const head = &windows_tree.children;
        var link = head.next;
        while (link != null and link != head) : (link = link.*.next) {
            const link_ptr: *c.wl_list = @ptrCast(link.?);
            const node: *c.wlr_scene_node = @fieldParentPtr("link", link_ptr);
            if (node.data) |ptr| {
                const t: *Toplevel = @ptrCast(@alignCast(ptr));
                if (!t.mapped or t.workspace != active_workspace) continue;
                visible.append(self.gpa, t) catch break;

                if (t.fullscreen) {
                    if (rectCoversOutput(t.anim.current_geo, out_x_f, out_y_f, out_w_f, out_h_f, t.anim.current_opacity)) {
                        fullscreen_cover = true;
                    }
                } else {
                    const intersects = windowIntersectsOutput(t.anim.current_geo, out_x_f, out_y_f, out_w_f, out_h_f);
                    if (t.anim.current_opacity < 0.999 and intersects) {
                        // Only translucent windows actually visible on this output
                        // need the offscreen blur path.
                        any_translucent = true;
                    }
                    if (decoration_enabled and intersects) {
                        if (t.decoration.hasBlurCmd()) |passes| {
                            any_deco_blur = true;
                            deco_blur_passes = @max(deco_blur_passes, passes);
                        }
                    }
                }
            }
        }

        const blur_wanted = !fullscreen_cover and (needsBackdropBlur(style.blur, any_translucent) or any_deco_blur);
        const blur_passes = @max(if (style.blur.enabled) style.blur.passes else 0, deco_blur_passes);
        var blur_bufs: ?*OutputBlurBuffers = null;
        if (blur_wanted and blur_passes > 0) {
            if (self.getOrCreateOutputBuffers(wlr_output)) |bufs| {
                if (bufs.ensure(fb_w, fb_h, blur_passes)) {
                    blur_bufs = bufs;
                }
            }
        }

        const target_fbo: c.GLuint = if (blur_bufs) |b| b.scene_fbo else output_fbo;

        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.quad_vbo);
        c.glEnableVertexAttribArray(0);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, 0, null);
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glDisable(c.GL_DEPTH_TEST);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);

        self.bindFramebuffer(target_fbo);
        self.setViewport(fb_w, fb_h);

        // Fullscreen occlusion culling: a visible fullscreen window covers the
        // background, BACKGROUND/BOTTOM/TOP layer surfaces and every normal
        // window. Only the fullscreen windows themselves and OVERLAY surfaces
        // (launchers/notifications) can be seen, so skip everything else --
        // including the whole offscreen blur pipeline.
        if (fullscreen_cover) {
            const bg = extractPaintColors(style.background).c0;
            c.glClearColor(bg.r, bg.g, bg.b, bg.a);
            c.glClear(c.GL_COLOR_BUFFER_BIT);

            for (visible.items) |t| {
                if (!t.fullscreen) continue;
                self.drawFullscreenToplevel(wlr_output, &proj, out_box, t, focused_toplevel, time_sec, now_ts);
            }

            self.drawLayerSurfaces(
                wlr_output,
                layers,
                out_box,
                &proj,
                time_sec,
                now_ts,
                layer_mod.LAYER_OVERLAY,
                layer_mod.LAYER_OVERLAY,
            );

            self.restoreOutputState(output_fbo, fb_w, fb_h);
            return;
        }

        // 1. Background (solid or gradient), then BACKGROUND/BOTTOM layer
        // surfaces (wallpapers, docks, status bars below windows).
        self.drawBackground(&proj, eff_w, eff_h, style.background);
        self.drawLayerSurfaces(
            wlr_output,
            layers,
            out_box,
            &proj,
            time_sec,
            now_ts,
            layer_mod.LAYER_BACKGROUND,
            layer_mod.LAYER_BOTTOM,
        );

        // 2. Windows (bottom-to-top): shadow -> backdrop blur/decorations -> surface/subsurfaces -> border.
        for (visible.items) |t| {
            if (t.fullscreen) continue;
            self.drawToplevelWindow(
                wlr_output,
                &proj,
                out_box,
                t,
                focused_toplevel,
                style,
                decoration_enabled,
                blur_bufs,
                target_fbo,
                fb_w,
                fb_h,
                time_sec,
                now_ts,
            );
        }

        // 3. Blit offscreen blurred scene buffer back to the output swapchain FBO.
        if (blur_bufs) |bufs| {
            self.bindFramebuffer(output_fbo);
            self.setViewport(fb_w, fb_h);
            c.glDisable(c.GL_BLEND);
            self.drawBlit(bufs.scene_tex, @floatFromInt(fb_w), @floatFromInt(fb_h));

            // Layers above windows are not blurred: draw them onto the
            // output buffer after the blit.
            c.glEnable(c.GL_BLEND);
            c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        }

        // 4. TOP layer surfaces (bars) sit above normal windows.
        self.drawLayerSurfaces(
            wlr_output,
            layers,
            out_box,
            &proj,
            time_sec,
            now_ts,
            layer_mod.LAYER_TOP,
            layer_mod.LAYER_TOP,
        );

        // 5. Fullscreen windows cover the output above TOP layers, but stay
        // below OVERLAY (launchers/notifications) and the session lock.
        self.bindFramebuffer(output_fbo);
        self.setViewport(fb_w, fb_h);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        for (visible.items) |t| {
            if (!t.fullscreen) continue;
            self.drawFullscreenToplevel(wlr_output, &proj, out_box, t, focused_toplevel, time_sec, now_ts);
        }

        // 6. OVERLAY layer surfaces (launchers, notifications).
        self.drawLayerSurfaces(
            wlr_output,
            layers,
            out_box,
            &proj,
            time_sec,
            now_ts,
            layer_mod.LAYER_OVERLAY,
            layer_mod.LAYER_OVERLAY,
        );

        // Restore clean GL state for `wlr_output_add_software_cursors_to_render_pass`.
        self.restoreOutputState(output_fbo, fb_w, fb_h);
    }

    fn drawToplevelWindow(
        self: *Gles2Renderer,
        wlr_output: *c.wlr_output,
        proj: *const [9]f32,
        out_box: c.wlr_box,
        t: *Toplevel,
        focused_toplevel: ?*Toplevel,
        style: StyleConfig,
        decoration_enabled: bool,
        blur_bufs: ?*OutputBlurBuffers,
        target_fbo: c.GLuint,
        fb_w: i32,
        fb_h: i32,
        time_sec: f32,
        now_ts: c.timespec,
    ) void {
        const geo = t.anim.current_geo;
        if (geo.width <= 0.5 or geo.height <= 0.5) return;

        const out_x_f: f32 = @floatFromInt(out_box.x);
        const out_y_f: f32 = @floatFromInt(out_box.y);
        const wx = geo.x - out_x_f;
        const wy = geo.y - out_y_f;
        const ww = geo.width;
        const wh = geo.height;
        const eff_w: f32 = @floatFromInt(out_box.width);
        const eff_h: f32 = @floatFromInt(out_box.height);

        const bw: f32 = if (decoration_enabled) 0.0 else @floatFromInt(@max(style.border_width, 0));
        const shadow_pad: f32 = if (style.shadow.enabled)
            style.shadow.range + @max(@abs(style.shadow.offset_x), @abs(style.shadow.offset_y))
        else
            0.0;
        const cull_pad = @max(shadow_pad, bw);
        if (wx + ww + cull_pad < 0.0 or wy + wh + cull_pad < 0.0 or
            wx - cull_pad > eff_w or wy - cull_pad > eff_h)
        {
            return;
        }

        const eff_op = std.math.clamp(t.anim.current_opacity, 0.0, 1.0);
        const radius: f32 = if (t.maximized) 0.0 else @min(style.border_radius, @min(ww, wh) * 0.5);
        const is_focused = focused_toplevel == t;

        // 1. Outer drop shadow.
        if (!t.maximized and eff_op > 0.001 and style.shadow.enabled and style.shadow.range > 0.0 and style.shadow.color.a > 0.001) {
            self.drawShadow(proj, wx, wy, ww, wh, radius, eff_op, style.shadow);
        }

        if (decoration_enabled) {
            // 2. Programmable decoration draw commands (in Lua submission order).
            for (t.decoration.cmds.items) |cmd| {
                self.drawDecorationCmd(
                    cmd,
                    proj,
                    wx,
                    wy,
                    eff_op,
                    is_focused,
                    time_sec,
                    blur_bufs,
                    target_fbo,
                    fb_w,
                    fb_h,
                );
            }

            // 3. Client surface inset inside the outer frame.
            const ins = t.decoration.insets;
            const left_f: f32 = @floatFromInt(@max(ins.left, 0));
            const top_f: f32 = @floatFromInt(@max(ins.top, 0));
            const right_f: f32 = @floatFromInt(@max(ins.right, 0));
            const bottom_f: f32 = @floatFromInt(@max(ins.bottom, 0));
            const client_w = @max(1.0, ww - left_f - right_f);
            const client_h = @max(1.0, wh - top_f - bottom_f);
            const min_frame_inset = @min(@min(left_f, right_f), @min(top_f, bottom_f));
            const raw_client_r = @min(radius, @min(client_w, client_h) * 0.5);
            const client_radius = if (min_frame_inset > 0.0) @max(0.0, raw_client_r - min_frame_inset) else raw_client_r;

            var surface_ctx = SurfaceDrawCtx{
                .renderer = self,
                .wlr_output = wlr_output,
                .proj = proj,
                .root_surface = t.wlr_surface,
                .xdg_geo = t.xdg_surface.geometry,
                .win_rect = .{
                    .x = wx + left_f,
                    .y = wy + top_f,
                    .width = client_w,
                    .height = client_h,
                },
                .radius = client_radius,
                .opacity = eff_op,
                .time_sec = time_sec,
                .is_focused = is_focused,
                .now_ts = now_ts,
            };
            c.wlr_xdg_surface_for_each_surface(t.xdg_surface, drawSurfaceCallback, &surface_ctx);
            return;
        }

        // 2b. Dual Kawase backdrop blur for translucent windows.
        if (blur_bufs) |bufs| {
            if (eff_op < 0.999 and self.blur_down_prog.id != 0 and self.blur_up_prog.id != 0 and self.rounded_blur_prog.id != 0) {
                const blurred_tex = self.runDualKawaseBlur(bufs, style.blur.radius);
                self.bindFramebuffer(target_fbo);
                self.setViewport(fb_w, fb_h);
                c.glEnable(c.GL_BLEND);
                c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
                self.drawRoundedBlur(
                    proj,
                    blurred_tex,
                    @floatFromInt(fb_w),
                    @floatFromInt(fb_h),
                    wx,
                    wy,
                    ww,
                    wh,
                    radius,
                );
            }
        }

        // 2c. Window root surface + subsurfaces + popups.
        var surface_ctx = SurfaceDrawCtx{
            .renderer = self,
            .wlr_output = wlr_output,
            .proj = proj,
            .root_surface = t.wlr_surface,
            .xdg_geo = t.xdg_surface.geometry,
            .win_rect = .{ .x = wx, .y = wy, .width = ww, .height = wh },
            .radius = radius,
            .opacity = eff_op,
            .time_sec = time_sec,
            .is_focused = is_focused,
            .now_ts = now_ts,
        };
        c.wlr_xdg_surface_for_each_surface(t.xdg_surface, drawSurfaceCallback, &surface_ctx);

        // 2d. Gradient border.
        if (bw > 0.0 and eff_op > 0.001) {
            const border_paint = if (is_focused) style.border_active else style.border_inactive;
            self.drawBorder(proj, wx, wy, ww, wh, bw, radius, eff_op, border_paint);
        }
    }

    fn drawDecorationCmd(
        self: *Gles2Renderer,
        cmd: decoration_mod.DrawCmd,
        proj: *const [9]f32,
        wx: f32,
        wy: f32,
        opacity: f32,
        is_focused: bool,
        time_sec: f32,
        blur_bufs: ?*OutputBlurBuffers,
        target_fbo: c.GLuint,
        fb_w: i32,
        fb_h: i32,
    ) void {
        if (opacity <= 0.001) return;
        switch (cmd) {
            .blur => |b| {
                if (b.w <= 0.5 or b.h <= 0.5) return;
                const bufs = blur_bufs orelse return;
                if (self.blur_down_prog.id == 0 or self.blur_up_prog.id == 0 or self.rounded_blur_prog.id == 0) return;
                const blurred_tex = self.runDualKawaseBlur(bufs, b.radius);
                self.bindFramebuffer(target_fbo);
                self.setViewport(fb_w, fb_h);
                c.glEnable(c.GL_BLEND);
                c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
                self.drawRoundedBlur(
                    proj,
                    blurred_tex,
                    @floatFromInt(fb_w),
                    @floatFromInt(fb_h),
                    wx + b.x,
                    wy + b.y,
                    b.w,
                    b.h,
                    b.radius,
                );
            },
            .rect => |r| {
                if (r.w <= 0.5 or r.h <= 0.5) return;
                self.drawDecoRect(proj, wx + r.x, wy + r.y, r.w, r.h, r.radius, opacity, r.fill);
            },
            .border => |b| {
                if (b.w <= 0.5 or b.h <= 0.5 or b.width <= 0.0) return;
                self.drawDecoBorder(proj, wx + b.x, wy + b.y, b.w, b.h, b.width, b.radius, opacity, b.fill);
            },
            .line => |l| {
                if (l.thickness <= 0.0) return;
                self.drawDecoLine(proj, wx + l.x1, wy + l.y1, wx + l.x2, wy + l.y2, l.thickness, opacity, l.color);
            },
            .shader => |s| {
                if (s.w <= 0.5 or s.h <= 0.5) return;
                self.drawNamedShader(proj, s.name, wx + s.x, wy + s.y, s.w, s.h, s.radius, s.params, time_sec, is_focused, opacity);
            },
            .text => |t| {
                if (t.text.len == 0 or t.scale <= 0.0) return;
                self.drawDecoText(proj, t.text, wx + t.x, wy + t.y, t.max_w, t.color, t.shadow, t.shadow_color, t.scale, opacity);
            },
        }
    }

    fn drawDecoRect(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        opacity: f32,
        paint: BorderColor,
    ) void {
        const p = &self.rect_prog;
        if (p.id == 0) return;

        const colors = extractPaintColors(paint);
        const dir = angleDir(colors.angle_deg);

        self.useProgram(p.id);
        setCommonQuadUniforms(p, proj, x, y, w, h, 0, 0, 1, 1);
        if (p.u_size >= 0) c.glUniform2f(p.u_size, w, h);
        if (p.u_radius >= 0) c.glUniform1f(p.u_radius, radius);
        if (p.u_color0 >= 0) c.glUniform4f(p.u_color0, colors.c0.r, colors.c0.g, colors.c0.b, colors.c0.a);
        if (p.u_color1 >= 0) c.glUniform4f(p.u_color1, colors.c1.r, colors.c1.g, colors.c1.b, colors.c1.a);
        if (p.u_dir >= 0) c.glUniform2f(p.u_dir, dir[0], dir[1]);
        if (p.u_opacity >= 0) c.glUniform1f(p.u_opacity, opacity);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawDecoBorder(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        bw: f32,
        radius_outer: f32,
        opacity: f32,
        paint: BorderColor,
    ) void {
        const p = &self.border_prog;
        if (p.id == 0) return;

        const colors = extractPaintColors(paint);
        const dir = angleDir(colors.angle_deg);
        const clamped_bw = @min(bw, @min(w, h) * 0.5);
        const inner_w = @max(0.0, w - 2.0 * clamped_bw);
        const inner_h = @max(0.0, h - 2.0 * clamped_bw);
        const r_out = @min(radius_outer, @min(w, h) * 0.5);
        const r_in = @max(0.0, r_out - clamped_bw);

        self.useProgram(p.id);
        setCommonQuadUniforms(p, proj, x, y, w, h, 0, 0, 1, 1);
        if (p.u_outer_size >= 0) c.glUniform2f(p.u_outer_size, w, h);
        if (p.u_inner_size >= 0) c.glUniform2f(p.u_inner_size, inner_w, inner_h);
        if (p.u_radius_inner >= 0) c.glUniform1f(p.u_radius_inner, r_in);
        if (p.u_radius_outer >= 0) c.glUniform1f(p.u_radius_outer, r_out);
        if (p.u_color0 >= 0) c.glUniform4f(p.u_color0, colors.c0.r, colors.c0.g, colors.c0.b, colors.c0.a);
        if (p.u_color1 >= 0) c.glUniform4f(p.u_color1, colors.c1.r, colors.c1.g, colors.c1.b, colors.c1.a);
        if (p.u_dir >= 0) c.glUniform2f(p.u_dir, dir[0], dir[1]);
        if (p.u_opacity >= 0) c.glUniform1f(p.u_opacity, opacity);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawDecoLine(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        x1: f32,
        y1: f32,
        x2: f32,
        y2: f32,
        thickness: f32,
        opacity: f32,
        color: Color,
    ) void {
        const p = &self.line_prog;
        if (p.id == 0) return;

        const half_w = thickness * 0.5;
        const pad = half_w + 1.0;
        const qx = @min(x1, x2) - pad;
        const qy = @min(y1, y2) - pad;
        const qw = @abs(x2 - x1) + 2.0 * pad;
        const qh = @abs(y2 - y1) + 2.0 * pad;

        self.useProgram(p.id);
        setCommonQuadUniforms(p, proj, qx, qy, qw, qh, 0, 0, 1, 1);
        if (p.u_p0 >= 0) c.glUniform2f(p.u_p0, x1 - qx, y1 - qy);
        if (p.u_p1 >= 0) c.glUniform2f(p.u_p1, x2 - qx, y2 - qy);
        if (p.u_half_width >= 0) c.glUniform1f(p.u_half_width, half_w);
        if (p.u_color >= 0) c.glUniform4f(p.u_color, color.r, color.g, color.b, color.a);
        if (p.u_opacity >= 0) c.glUniform1f(p.u_opacity, opacity);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawNamedShader(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        name: []const u8,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        radius: f32,
        params: [4]f32,
        time_sec: f32,
        is_focused: bool,
        opacity: f32,
    ) void {
        var found: ?*const Program = null;
        for (self.named_shaders.items) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                found = &entry.prog;
                break;
            }
        }
        const p = found orelse return;
        if (p.id == 0) return;

        self.useProgram(p.id);
        setCommonQuadUniforms(p, proj, x, y, w, h, 0, 0, 1, 1);
        if (p.u_size >= 0) c.glUniform2f(p.u_size, w, h);
        if (p.u_radius >= 0) c.glUniform1f(p.u_radius, radius);
        if (p.u_time >= 0) c.glUniform1f(p.u_time, time_sec);
        if (p.u_focused >= 0) c.glUniform1f(p.u_focused, if (is_focused) 1.0 else 0.0);
        if (p.u_params >= 0) c.glUniform4f(p.u_params, params[0], params[1], params[2], params[3]);
        if (p.u_opacity >= 0) c.glUniform1f(p.u_opacity, opacity);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawDecoText(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        text: []const u8,
        x: f32,
        y: f32,
        max_w: f32,
        color: Color,
        shadow: bool,
        shadow_color: Color,
        scale: f32,
        opacity: f32,
    ) void {
        const p = &self.text_prog;
        if (p.id == 0 or self.font_tex == 0) return;

        self.useProgram(p.id);
        c.glBindTexture(c.GL_TEXTURE_2D, self.font_tex);

        if (shadow) {
            const off = @max(1.0, scale);
            self.drawTextRun(p, proj, text, x + off, y + off, max_w, shadow_color, scale, opacity);
        }
        self.drawTextRun(p, proj, text, x, y, max_w, color, scale, opacity);
    }

    fn drawTextRun(
        self: *Gles2Renderer,
        p: *const Program,
        proj: *const [9]f32,
        text: []const u8,
        start_x: f32,
        start_y: f32,
        max_w: f32,
        color: Color,
        scale: f32,
        opacity: f32,
    ) void {
        _ = self;
        if (p.u_color >= 0) c.glUniform4f(p.u_color, color.r, color.g, color.b, color.a);
        if (p.u_opacity >= 0) c.glUniform1f(p.u_opacity, opacity);

        const gw = @as(f32, @floatFromInt(font.glyph_w)) * scale;
        const gh = @as(f32, @floatFromInt(font.glyph_h)) * scale;
        var cursor_x = start_x;
        var it = font.AsciiIter{ .bytes = text };
        while (it.next()) |ch| {
            if (max_w > 0.0 and (cursor_x - start_x) + gw > max_w) break;
            if (ch != ' ') {
                const uv = font.glyphUv(ch);
                setCommonQuadUniforms(p, proj, cursor_x, start_y, gw, gh, uv.u0, uv.v0, uv.du, uv.dv);
                c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
            }
            cursor_x += gw;
        }
    }

    /// Fullscreen windows are drawn after TOP layers: square corners, no
    /// border and no shadow, covering the complete output.
    fn drawFullscreenToplevel(
        self: *Gles2Renderer,
        wlr_output: *c.wlr_output,
        proj: *const [9]f32,
        out_box: c.wlr_box,
        t: *Toplevel,
        focused_toplevel: ?*Toplevel,
        time_sec: f32,
        now_ts: c.timespec,
    ) void {
        const geo = t.anim.current_geo;
        if (geo.width <= 0.5 or geo.height <= 0.5) return;

        const out_x_f: f32 = @floatFromInt(out_box.x);
        const out_y_f: f32 = @floatFromInt(out_box.y);
        const wx = geo.x - out_x_f;
        const wy = geo.y - out_y_f;

        var surface_ctx = SurfaceDrawCtx{
            .renderer = self,
            .wlr_output = wlr_output,
            .proj = proj,
            .root_surface = t.wlr_surface,
            .xdg_geo = t.xdg_surface.geometry,
            .win_rect = .{ .x = wx, .y = wy, .width = geo.width, .height = geo.height },
            .radius = 0.0,
            .opacity = std.math.clamp(t.anim.current_opacity, 0.0, 1.0),
            .time_sec = time_sec,
            .is_focused = focused_toplevel == t,
            .now_ts = now_ts,
        };
        c.wlr_xdg_surface_for_each_surface(t.xdg_surface, drawSurfaceCallback, &surface_ctx);
    }

    fn drawBackground(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        eff_w: f32,
        eff_h: f32,
        paint: BorderColor,
    ) void {
        const p = &self.background_prog;
        if (p.id == 0) return;

        const colors = extractPaintColors(paint);
        const dir = angleDir(colors.angle_deg);

        self.useProgram(p.id);
        setCommonQuadUniforms(p, proj, 0, 0, eff_w, eff_h, 0, 0, 1, 1);
        if (p.u_color0 >= 0) c.glUniform4f(p.u_color0, colors.c0.r, colors.c0.g, colors.c0.b, colors.c0.a);
        if (p.u_color1 >= 0) c.glUniform4f(p.u_color1, colors.c1.r, colors.c1.g, colors.c1.b, colors.c1.a);
        if (p.u_dir >= 0) c.glUniform2f(p.u_dir, dir[0], dir[1]);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawShadow(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        wx: f32,
        wy: f32,
        ww: f32,
        wh: f32,
        radius: f32,
        opacity: f32,
        shadow: config_mod.ShadowConfig,
    ) void {
        const p = &self.shadow_prog;
        if (p.id == 0) return;

        const range = @max(shadow.range, 1.0);
        const qx = wx + shadow.offset_x - range;
        const qy = wy + shadow.offset_y - range;
        const qw = ww + range * 2.0;
        const qh = wh + range * 2.0;

        self.useProgram(p.id);
        setCommonQuadUniforms(p, proj, qx, qy, qw, qh, 0, 0, 1, 1);
        if (p.u_quad_size >= 0) c.glUniform2f(p.u_quad_size, qw, qh);
        if (p.u_box_size >= 0) c.glUniform2f(p.u_box_size, ww, wh);
        if (p.u_radius >= 0) c.glUniform1f(p.u_radius, radius);
        if (p.u_range >= 0) c.glUniform1f(p.u_range, range);
        if (p.u_color >= 0) c.glUniform4f(p.u_color, shadow.color.r, shadow.color.g, shadow.color.b, shadow.color.a);
        if (p.u_opacity >= 0) c.glUniform1f(p.u_opacity, opacity);
        if (p.u_offset >= 0) c.glUniform2f(p.u_offset, shadow.offset_x, shadow.offset_y);
        if (p.u_clip_interior >= 0) c.glUniform1f(p.u_clip_interior, if (opacity < 0.999) 1.0 else 0.0);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn runDualKawaseBlur(self: *Gles2Renderer, bufs: *OutputBlurBuffers, radius: f32) c.GLuint {
        const passes = bufs.passes;
        const offset = std.math.clamp(0.5 + radius * 0.25, 0.5, 6.0);
        c.glDisable(c.GL_BLEND);

        // Downsample chain: scene_tex -> mip[0] -> mip[1] -> ... -> mip[passes-1]
        var src_tex = bufs.scene_tex;
        var src_w = bufs.fb_width;
        var src_h = bufs.fb_height;

        self.useProgram(self.blur_down_prog.id);
        if (self.blur_down_prog.u_offset >= 0) c.glUniform1f(self.blur_down_prog.u_offset, offset);

        var i: usize = 0;
        while (i < passes) : (i += 1) {
            const dst_w = bufs.mip_widths[i];
            const dst_h = bufs.mip_heights[i];
            const dst_w_f: f32 = @floatFromInt(dst_w);
            const dst_h_f: f32 = @floatFromInt(dst_h);
            const ortho = buildOrthoProjection(dst_w_f, dst_h_f);

            self.bindFramebuffer(bufs.mip_fbos[i]);
            self.setViewport(dst_w, dst_h);
            c.glBindTexture(c.GL_TEXTURE_2D, src_tex);

            setCommonQuadUniforms(&self.blur_down_prog, &ortho, 0, 0, dst_w_f, dst_h_f, 0, 0, 1, 1);
            if (self.blur_down_prog.u_halfpixel >= 0) {
                c.glUniform2f(
                    self.blur_down_prog.u_halfpixel,
                    0.5 / @as(f32, @floatFromInt(src_w)),
                    0.5 / @as(f32, @floatFromInt(src_h)),
                );
            }
            c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);

            src_tex = bufs.mip_texs[i];
            src_w = dst_w;
            src_h = dst_h;
        }

        // Upsample chain: mip[passes-1] -> ... -> mip[0]
        if (passes > 1) {
            self.useProgram(self.blur_up_prog.id);
            if (self.blur_up_prog.u_offset >= 0) c.glUniform1f(self.blur_up_prog.u_offset, offset);

            var level: usize = passes - 1;
            while (level > 0) : (level -= 1) {
                const dst_idx = level - 1;
                const dst_w = bufs.mip_widths[dst_idx];
                const dst_h = bufs.mip_heights[dst_idx];
                const dst_w_f: f32 = @floatFromInt(dst_w);
                const dst_h_f: f32 = @floatFromInt(dst_h);
                const ortho = buildOrthoProjection(dst_w_f, dst_h_f);

                self.bindFramebuffer(bufs.mip_fbos[dst_idx]);
                self.setViewport(dst_w, dst_h);
                c.glBindTexture(c.GL_TEXTURE_2D, bufs.mip_texs[level]);

                setCommonQuadUniforms(&self.blur_up_prog, &ortho, 0, 0, dst_w_f, dst_h_f, 0, 0, 1, 1);
                if (self.blur_up_prog.u_halfpixel >= 0) {
                    c.glUniform2f(
                        self.blur_up_prog.u_halfpixel,
                        0.5 / @as(f32, @floatFromInt(bufs.mip_widths[level])),
                        0.5 / @as(f32, @floatFromInt(bufs.mip_heights[level])),
                    );
                }
                c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
            }
        }

        return bufs.mip_texs[0];
    }

    fn drawRoundedBlur(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        blurred_tex: c.GLuint,
        fb_w: f32,
        fb_h: f32,
        wx: f32,
        wy: f32,
        ww: f32,
        wh: f32,
        radius: f32,
    ) void {
        const p = &self.rounded_blur_prog;
        if (p.id == 0) return;

        self.useProgram(p.id);
        c.glBindTexture(c.GL_TEXTURE_2D, blurred_tex);
        setCommonQuadUniforms(p, proj, wx, wy, ww, wh, 0, 0, 1, 1);
        if (p.u_fb_size >= 0) c.glUniform2f(p.u_fb_size, fb_w, fb_h);
        if (p.u_size >= 0) c.glUniform2f(p.u_size, ww, wh);
        if (p.u_radius >= 0) c.glUniform1f(p.u_radius, radius);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawBorder(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        wx: f32,
        wy: f32,
        ww: f32,
        wh: f32,
        bw: f32,
        radius_inner: f32,
        opacity: f32,
        paint: BorderColor,
    ) void {
        const p = &self.border_prog;
        if (p.id == 0) return;

        const colors = extractPaintColors(paint);
        const dir = angleDir(colors.angle_deg);
        const radius_outer: f32 = if (radius_inner > 0.001) radius_inner + bw else 0.0;

        self.useProgram(p.id);
        setCommonQuadUniforms(p, proj, wx - bw, wy - bw, ww + 2.0 * bw, wh + 2.0 * bw, 0, 0, 1, 1);
        if (p.u_outer_size >= 0) c.glUniform2f(p.u_outer_size, ww + 2.0 * bw, wh + 2.0 * bw);
        if (p.u_inner_size >= 0) c.glUniform2f(p.u_inner_size, ww, wh);
        if (p.u_radius_inner >= 0) c.glUniform1f(p.u_radius_inner, radius_inner);
        if (p.u_radius_outer >= 0) c.glUniform1f(p.u_radius_outer, radius_outer);
        if (p.u_color0 >= 0) c.glUniform4f(p.u_color0, colors.c0.r, colors.c0.g, colors.c0.b, colors.c0.a);
        if (p.u_color1 >= 0) c.glUniform4f(p.u_color1, colors.c1.r, colors.c1.g, colors.c1.b, colors.c1.a);
        if (p.u_dir >= 0) c.glUniform2f(p.u_dir, dir[0], dir[1]);
        if (p.u_opacity >= 0) c.glUniform1f(p.u_opacity, opacity);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawBlit(self: *Gles2Renderer, src_tex: c.GLuint, fb_w: f32, fb_h: f32) void {
        const p = &self.blit_prog;
        if (p.id == 0) return;
        const ortho = buildOrthoProjection(fb_w, fb_h);

        self.useProgram(p.id);
        c.glBindTexture(c.GL_TEXTURE_2D, src_tex);
        setCommonQuadUniforms(p, &ortho, 0, 0, fb_w, fb_h, 0, 0, 1, 1);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    fn drawSurfaceTexture(
        self: *Gles2Renderer,
        proj: *const [9]f32,
        attribs: c.wlr_gles2_texture_attribs,
        dst: RectF,
        tex_u0: f32,
        tex_v0: f32,
        tex_du: f32,
        tex_dv: f32,
        radius: f32,
        opacity: f32,
        clip_rect: ?RectF,
        clip_radius: f32,
        allow_custom: bool,
        time_sec: f32,
        is_focused: bool,
    ) void {
        const is_oes = attribs.target == c.GL_TEXTURE_EXTERNAL_OES;
        const prog: *const Program = if (is_oes)
            (if (allow_custom and self.custom_oes_prog.id != 0) &self.custom_oes_prog else &self.rounded_tex_oes_prog)
        else
            (if (allow_custom and self.custom_prog.id != 0) &self.custom_prog else &self.rounded_tex_prog);
        if (prog.id == 0) return;

        self.useProgram(prog.id);
        c.glBindTexture(attribs.target, attribs.tex);
        c.glTexParameteri(attribs.target, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(attribs.target, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(attribs.target, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(attribs.target, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);

        setCommonQuadUniforms(prog, proj, dst.x, dst.y, dst.width, dst.height, tex_u0, tex_v0, tex_du, tex_dv);
        if (prog.u_size >= 0) c.glUniform2f(prog.u_size, dst.width, dst.height);
        if (prog.u_radius >= 0) c.glUniform1f(prog.u_radius, radius);
        if (prog.u_opacity >= 0) c.glUniform1f(prog.u_opacity, opacity);
        if (prog.u_has_alpha >= 0) c.glUniform1f(prog.u_has_alpha, if (attribs.has_alpha) 1.0 else 0.0);
        if (prog.u_time >= 0) c.glUniform1f(prog.u_time, time_sec);
        if (prog.u_focused >= 0) c.glUniform1f(prog.u_focused, if (is_focused) 1.0 else 0.0);

        if (clip_rect) |cr| {
            if (prog.u_clip_enabled >= 0) c.glUniform1f(prog.u_clip_enabled, 1.0);
            if (prog.u_clip_offset >= 0) c.glUniform2f(prog.u_clip_offset, dst.x - cr.x, dst.y - cr.y);
            if (prog.u_clip_size >= 0) c.glUniform2f(prog.u_clip_size, cr.width, cr.height);
            if (prog.u_clip_radius >= 0) c.glUniform1f(prog.u_clip_radius, clip_radius);
        } else {
            if (prog.u_clip_enabled >= 0) c.glUniform1f(prog.u_clip_enabled, 0.0);
        }

        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    /// Draws mapped layer surfaces of `wlr_output` whose layer index is in
    /// `[first_layer, last_layer]`. Positions come from the layer scene tree,
    /// which is kept up to date by wlroots' scene layer-shell helper.
    fn drawLayerSurfaces(
        self: *Gles2Renderer,
        wlr_output: *c.wlr_output,
        layers: []const *layer_mod.LayerSurface,
        out_box: c.wlr_box,
        proj: *const [9]f32,
        time_sec: f32,
        now_ts: c.timespec,
        first_layer: usize,
        last_layer: usize,
    ) void {
        const out_x: f32 = @floatFromInt(out_box.x);
        const out_y: f32 = @floatFromInt(out_box.y);

        for (layers) |ls| {
            if (!ls.mapped) continue;
            if (ls.output.wlr_output != wlr_output) continue;
            const layer_index = ls.layerIndex();
            if (layer_index < first_layer or layer_index > last_layer) continue;

            const node = &ls.scene_layer.tree.*.node;
            var ctx = LayerDrawCtx{
                .renderer = self,
                .wlr_output = wlr_output,
                .proj = proj,
                .root_x = @as(f32, @floatFromInt(node.x)) - out_x,
                .root_y = @as(f32, @floatFromInt(node.y)) - out_y,
                .time_sec = time_sec,
                .now_ts = now_ts,
            };
            c.wlr_layer_surface_v1_for_each_surface(
                ls.wlr_layer_surface,
                drawLayerSurfaceCallback,
                &ctx,
            );
        }
    }
};

const LayerDrawCtx = struct {
    renderer: *Gles2Renderer,
    wlr_output: *c.wlr_output,
    proj: *const [9]f32,
    root_x: f32,
    root_y: f32,
    time_sec: f32,
    now_ts: c.timespec,
};

fn surfaceAlphaMultiplier(surface: *c.wlr_surface) f32 {
    if (c.wlr_alpha_modifier_v1_get_surface_state(surface)) |state| {
        return @floatCast(std.math.clamp(state.*.multiplier, 0.0, 1.0));
    }
    return 1.0;
}

fn drawLayerSurfaceCallback(
    surface_c: ?*c.wlr_surface,
    sx: c_int,
    sy: c_int,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const surface: *c.wlr_surface = @ptrCast(surface_c orelse return);
    const ctx: *LayerDrawCtx = @ptrCast(@alignCast(user_data orelse return));

    c.wlr_surface_send_frame_done(surface, &ctx.now_ts);

    const texture_c = c.wlr_surface_get_texture(surface) orelse return;
    const texture: *c.wlr_texture = @ptrCast(texture_c);
    if (!c.wlr_texture_is_gles2(texture)) return;

    c.wlr_presentation_surface_textured_on_output(surface, ctx.wlr_output);

    var attribs: c.wlr_gles2_texture_attribs = undefined;
    c.wlr_gles2_texture_get_attribs(texture, &attribs);
    if (attribs.tex == 0) return;

    var src_box: c.wlr_fbox = undefined;
    c.wlr_surface_get_buffer_source_box(surface, &src_box);

    const tex_w: f32 = if (texture.width > 0) @floatFromInt(texture.width) else 1.0;
    const tex_h: f32 = if (texture.height > 0) @floatFromInt(texture.height) else 1.0;
    const tex_u0: f32 = @floatCast(src_box.x / tex_w);
    const tex_v0: f32 = @floatCast(src_box.y / tex_h);
    const tex_du: f32 = if (src_box.width > 0.0) @floatCast(src_box.width / tex_w) else 1.0;
    const tex_dv: f32 = if (src_box.height > 0.0) @floatCast(src_box.height / tex_h) else 1.0;

    const surf_w: f32 = @floatFromInt(@max(surface.current.width, 1));
    const surf_h: f32 = @floatFromInt(@max(surface.current.height, 1));
    const dst = RectF{
        .x = ctx.root_x + @as(f32, @floatFromInt(sx)),
        .y = ctx.root_y + @as(f32, @floatFromInt(sy)),
        .width = surf_w,
        .height = surf_h,
    };

    ctx.renderer.drawSurfaceTexture(
        ctx.proj,
        attribs,
        dst,
        tex_u0,
        tex_v0,
        tex_du,
        tex_dv,
        0.0,
        surfaceAlphaMultiplier(surface),
        null,
        0.0,
        false,
        ctx.time_sec,
        false,
    );
}

const SurfaceDrawCtx = struct {
    renderer: *Gles2Renderer,
    wlr_output: *c.wlr_output,
    proj: *const [9]f32,
    root_surface: *c.wlr_surface,
    xdg_geo: c.wlr_box,
    win_rect: RectF,
    radius: f32,
    opacity: f32,
    time_sec: f32,
    is_focused: bool,
    now_ts: c.timespec,
};

fn drawSurfaceCallback(
    surface_c: ?*c.wlr_surface,
    sx: c_int,
    sy: c_int,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const surface: *c.wlr_surface = @ptrCast(surface_c orelse return);
    const ctx: *SurfaceDrawCtx = @ptrCast(@alignCast(user_data orelse return));

    c.wlr_surface_send_frame_done(surface, &ctx.now_ts);

    const texture_c = c.wlr_surface_get_texture(surface) orelse return;
    const texture: *c.wlr_texture = @ptrCast(texture_c);
    if (!c.wlr_texture_is_gles2(texture)) return;

    c.wlr_presentation_surface_textured_on_output(surface, ctx.wlr_output);

    var attribs: c.wlr_gles2_texture_attribs = undefined;
    c.wlr_gles2_texture_get_attribs(texture, &attribs);
    if (attribs.tex == 0) return;

    var src_box: c.wlr_fbox = undefined;
    c.wlr_surface_get_buffer_source_box(surface, &src_box);

    const tex_w: f32 = if (texture.width > 0) @floatFromInt(texture.width) else 1.0;
    const tex_h: f32 = if (texture.height > 0) @floatFromInt(texture.height) else 1.0;
    var tex_u0: f32 = @floatCast(src_box.x / tex_w);
    var tex_v0: f32 = @floatCast(src_box.y / tex_h);
    var tex_du: f32 = if (src_box.width > 0.0) @floatCast(src_box.width / tex_w) else 1.0;
    var tex_dv: f32 = if (src_box.height > 0.0) @floatCast(src_box.height / tex_h) else 1.0;

    const surf_w: f32 = @floatFromInt(@max(surface.current.width, 1));
    const surf_h: f32 = @floatFromInt(@max(surface.current.height, 1));
    const base_w: f32 = if (ctx.xdg_geo.width > 0) @floatFromInt(ctx.xdg_geo.width) else surf_w;
    const base_h: f32 = if (ctx.xdg_geo.height > 0) @floatFromInt(ctx.xdg_geo.height) else surf_h;
    const scale_x = ctx.win_rect.width / @max(base_w, 1.0);
    const scale_y = ctx.win_rect.height / @max(base_h, 1.0);

    const is_root = surface == ctx.root_surface;
    const is_popup = !is_root and c.wlr_xdg_popup_try_from_wlr_surface(surface) != null;

    var dst: RectF = undefined;
    if (is_root and ctx.xdg_geo.width > 0 and ctx.xdg_geo.height > 0) {
        const fx0 = @as(f32, @floatFromInt(ctx.xdg_geo.x)) / surf_w;
        const fy0 = @as(f32, @floatFromInt(ctx.xdg_geo.y)) / surf_h;
        const fw = @as(f32, @floatFromInt(ctx.xdg_geo.width)) / surf_w;
        const fh = @as(f32, @floatFromInt(ctx.xdg_geo.height)) / surf_h;
        tex_u0 += fx0 * tex_du;
        tex_v0 += fy0 * tex_dv;
        tex_du *= fw;
        tex_dv *= fh;
        dst = ctx.win_rect;
    } else if (is_root) {
        dst = ctx.win_rect;
    } else {
        dst = .{
            .x = ctx.win_rect.x + @as(f32, @floatFromInt(sx - ctx.xdg_geo.x)) * scale_x,
            .y = ctx.win_rect.y + @as(f32, @floatFromInt(sy - ctx.xdg_geo.y)) * scale_y,
            .width = surf_w * scale_x,
            .height = surf_h * scale_y,
        };
    }

    ctx.renderer.drawSurfaceTexture(
        ctx.proj,
        attribs,
        dst,
        tex_u0,
        tex_v0,
        tex_du,
        tex_dv,
        if (is_root) ctx.radius else 0.0,
        ctx.opacity * surfaceAlphaMultiplier(surface),
        if (!is_root and !is_popup) ctx.win_rect else null,
        ctx.radius,
        is_root,
        ctx.time_sec,
        ctx.is_focused,
    );
}

fn createColorTarget(w: i32, h: i32, out_fbo: *c.GLuint, out_tex: *c.GLuint) bool {
    var tex: c.GLuint = 0;
    c.glGenTextures(1, &tex);
    c.glBindTexture(c.GL_TEXTURE_2D, tex);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
    c.glTexImage2D(
        c.GL_TEXTURE_2D,
        0,
        c.GL_RGBA,
        w,
        h,
        0,
        c.GL_RGBA,
        c.GL_UNSIGNED_BYTE,
        null,
    );
    c.glBindTexture(c.GL_TEXTURE_2D, 0);

    var fbo: c.GLuint = 0;
    c.glGenFramebuffers(1, &fbo);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, tex, 0);
    const status = c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);

    if (status != c.GL_FRAMEBUFFER_COMPLETE) {
        c.glDeleteFramebuffers(1, &fbo);
        c.glDeleteTextures(1, &tex);
        return false;
    }

    out_fbo.* = fbo;
    out_tex.* = tex;
    return true;
}

fn compileShader(
    gpa: std.mem.Allocator,
    shader_type: c.GLenum,
    source: [:0]const u8,
    label: []const u8,
) !c.GLuint {
    const shader = c.glCreateShader(shader_type);
    if (shader == 0) return error.ShaderCreateFailed;

    var ptrs = [_][*c]const c.GLchar{source.ptr};
    var lengths = [_]c.GLint{@intCast(source.len)};
    c.glShaderSource(shader, 1, &ptrs, &lengths);
    c.glCompileShader(shader);

    var ok: c.GLint = 0;
    c.glGetShaderiv(shader, c.GL_COMPILE_STATUS, &ok);
    if (ok == c.GL_FALSE) {
        var log_len: c.GLint = 0;
        c.glGetShaderiv(shader, c.GL_INFO_LOG_LENGTH, &log_len);
        if (log_len > 1) {
            if (gpa.alloc(u8, @intCast(log_len))) |buf| {
                defer gpa.free(buf);
                var written: c.GLsizei = 0;
                c.glGetShaderInfoLog(shader, log_len, &written, buf.ptr);
                const msg = std.mem.trim(u8, buf[0..@intCast(@max(written, 0))], " \t\r\n\x00");
                wlrLog(c.WLR_ERROR, "sandwm: shader '{s}' compile error: {s}", .{ label, msg });
            } else |_| {}
        } else {
            wlrLog(c.WLR_ERROR, "sandwm: shader '{s}' compile failed", .{label});
        }
        c.glDeleteShader(shader);
        return error.ShaderCompileFailed;
    }

    return shader;
}

fn linkProgram(
    gpa: std.mem.Allocator,
    vert_src: [:0]const u8,
    frag_src: [:0]const u8,
    label: []const u8,
) !Program {
    const vert = try compileShader(gpa, c.GL_VERTEX_SHADER, vert_src, label);
    defer c.glDeleteShader(vert);
    const frag = try compileShader(gpa, c.GL_FRAGMENT_SHADER, frag_src, label);
    defer c.glDeleteShader(frag);

    const prog = c.glCreateProgram();
    if (prog == 0) return error.ProgramCreateFailed;
    errdefer c.glDeleteProgram(prog);

    c.glAttachShader(prog, vert);
    c.glAttachShader(prog, frag);
    c.glBindAttribLocation(prog, 0, "a_pos");
    c.glLinkProgram(prog);

    var ok: c.GLint = 0;
    c.glGetProgramiv(prog, c.GL_LINK_STATUS, &ok);
    if (ok == c.GL_FALSE) {
        var log_len: c.GLint = 0;
        c.glGetProgramiv(prog, c.GL_INFO_LOG_LENGTH, &log_len);
        if (log_len > 1) {
            if (gpa.alloc(u8, @intCast(log_len))) |buf| {
                defer gpa.free(buf);
                var written: c.GLsizei = 0;
                c.glGetProgramInfoLog(prog, log_len, &written, buf.ptr);
                const msg = std.mem.trim(u8, buf[0..@intCast(@max(written, 0))], " \t\r\n\x00");
                wlrLog(c.WLR_ERROR, "sandwm: program '{s}' link error: {s}", .{ label, msg });
            } else |_| {}
        } else {
            wlrLog(c.WLR_ERROR, "sandwm: program '{s}' link failed", .{label});
        }
        return error.ProgramLinkFailed;
    }

    return Program.initFrom(prog);
}

fn setCommonQuadUniforms(
    p: *const Program,
    proj: *const [9]f32,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    tex_u0: f32,
    tex_v0: f32,
    tex_du: f32,
    tex_dv: f32,
) void {
    if (p.u_proj >= 0) c.glUniformMatrix3fv(p.u_proj, 1, c.GL_FALSE, proj);
    if (p.u_rect >= 0) c.glUniform4f(p.u_rect, x, y, w, h);
    if (p.u_tex_rect >= 0) c.glUniform4f(p.u_tex_rect, tex_u0, tex_v0, tex_du, tex_dv);
}

const PaintColors = struct {
    c0: Color,
    c1: Color,
    angle_deg: f32,
};

fn extractPaintColors(paint: BorderColor) PaintColors {
    return switch (paint) {
        .solid => |col| .{ .c0 = col, .c1 = col, .angle_deg = 0.0 },
        .gradient => |grad| .{ .c0 = grad.colors[0], .c1 = grad.colors[1], .angle_deg = grad.angle_deg },
    };
}

fn angleDir(angle_deg: f32) [2]f32 {
    const rad = angle_deg * (std.math.pi / 180.0);
    return .{ @cos(rad), @sin(rad) };
}

/// True when a window rectangle covers the complete output (within half a
/// pixel) and is fully opaque, i.e. nothing below it can be visible. Used to
/// cull the background, layer surfaces, normal windows and the whole blur
/// pipeline while a fullscreen window is shown.
pub fn rectCoversOutput(geo: RectF, out_x: f32, out_y: f32, out_w: f32, out_h: f32, opacity: f32) bool {
    if (opacity < 0.999) return false;
    if (geo.width <= 0.5 or geo.height <= 0.5) return false;
    return geo.x <= out_x + 0.5 and
        geo.y <= out_y + 0.5 and
        geo.x + geo.width >= out_x + out_w - 0.5 and
        geo.y + geo.height >= out_y + out_h - 0.5;
}

/// Conservative overlap test between a window rect and an output rect. Windows
/// outside the output never trigger the offscreen blur path.
pub fn windowIntersectsOutput(geo: RectF, out_x: f32, out_y: f32, out_w: f32, out_h: f32) bool {
    if (geo.width <= 0.0 or geo.height <= 0.0) return false;
    return geo.x < out_x + out_w and
        geo.x + geo.width > out_x and
        geo.y < out_y + out_h and
        geo.y + geo.height > out_y;
}

/// Backdrop blur is only worth its full-screen down/upsample chain when blur
/// is enabled *and* at least one translucent window is actually visible.
pub fn needsBackdropBlur(blur: config_mod.BlurConfig, any_translucent: bool) bool {
    return blur.enabled and blur.passes > 0 and blur.radius > 0.0 and any_translucent;
}

pub fn buildOrthoProjection(width: f32, height: f32) [9]f32 {
    return buildOutputProjection(width, height, @intCast(c.WL_OUTPUT_TRANSFORM_NORMAL));
}

pub fn buildOutputProjection(
    eff_w: f32,
    eff_h: f32,
    transform: c.enum_wl_output_transform,
) [9]f32 {
    const sx = 2.0 / @max(eff_w, 1.0);
    const sy = 2.0 / @max(eff_h, 1.0);

    // Maps logical [0..eff_w, 0..eff_h] -> NDC [-1..1, -1..1] with top-left (0,0)
    // at (-1, -1), then applies the output transform in NDC.
    const t: [4]f32 = switch (transform) {
        c.WL_OUTPUT_TRANSFORM_90 => .{ 0.0, 1.0, -1.0, 0.0 },
        c.WL_OUTPUT_TRANSFORM_180 => .{ -1.0, 0.0, 0.0, -1.0 },
        c.WL_OUTPUT_TRANSFORM_270 => .{ 0.0, -1.0, 1.0, 0.0 },
        c.WL_OUTPUT_TRANSFORM_FLIPPED => .{ -1.0, 0.0, 0.0, 1.0 },
        c.WL_OUTPUT_TRANSFORM_FLIPPED_90 => .{ 0.0, 1.0, 1.0, 0.0 },
        c.WL_OUTPUT_TRANSFORM_FLIPPED_180 => .{ 1.0, 0.0, 0.0, -1.0 },
        c.WL_OUTPUT_TRANSFORM_FLIPPED_270 => .{ 0.0, -1.0, -1.0, 0.0 },
        else => .{ 1.0, 0.0, 0.0, 1.0 },
    };

    // Column-major 3x3: M_ndc * [sx 0 -1; 0 sy -1; 0 0 1]
    return .{
        t[0] * sx,    t[2] * sx,    0.0,
        t[1] * sy,    t[3] * sy,    0.0,
        -t[0] - t[1], -t[2] - t[3], 1.0,
    };
}

fn nsToTimespec(now_ns: u64) c.timespec {
    return .{
        .tv_sec = @intCast(now_ns / std.time.ns_per_s),
        .tv_nsec = @intCast(now_ns % std.time.ns_per_s),
    };
}

fn wlrLog(importance: c_int, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrintZ(std.heap.c_allocator, fmt, args) catch return;
    defer std.heap.c_allocator.free(msg);
    c._wlr_log(@intCast(importance), "%s", msg.ptr);
}
