-- sandwm Windows 7 Aero Glass theme & complete configuration
-- Launch with: sandwm -c examples/aero7.lua

sand.layout = "dwindle"

sand.focus_follows_mouse = function(ctx)
    return ctx.layout == "dwindle"
end

sand.style = {
    gaps_in = 8,
    gaps_out = 14,
    border_width = 0,
    border_radius = 7,
    background = { "#0b2545", "#1d4e89", angle = 135 },
    opacity_active = 1.0,
    opacity_inactive = 0.96,
    blur = {
        enabled = true,
        radius = 8.0,
        passes = 2,
    },
    shadow = {
        enabled = true,
        range = 22.0,
        offset_x = 0.0,
        offset_y = 6.0,
        color = "#00000088",
    },
}

sand.animations = {
    enabled = true,
    duration_ms = 200,
    easing = "ease_out_cubic",
}

-- ============================================================================
-- Windows 7 Aero Glass Custom GLSL ES 1.00 Fragment Shaders
-- ============================================================================

sand.register_shader("aero_glass", [[
    precision mediump float;
    uniform vec2 u_size;
    uniform float u_radius;
    uniform float u_time;
    uniform float u_focused;
    uniform float u_opacity;
    uniform vec4 u_params; // top_h, left_w, right_w, bottom_h
    varying vec2 v_uv;
    varying vec2 v_local_px;

    float sdBox(vec2 p, vec2 b) {
        vec2 d = abs(p) - b;
        return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
    }

    float sdRoundedBox(vec2 p, vec2 b, float r) {
        vec2 q = abs(p) - b + vec2(r);
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    }

    float sdRoundedBoxCorners(vec2 p, vec2 b, vec4 r) {
        r.xy = (p.x > 0.0) ? r.xy : r.zw;
        float rad = (p.y > 0.0) ? r.y : r.x;
        vec2 q = abs(p) - b + vec2(rad);
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rad;
    }

    void main() {
        vec2 p = v_local_px - u_size * 0.5;
        float r = min(u_radius, min(u_size.x, u_size.y) * 0.5);
        float d_outer = sdRoundedBox(p, u_size * 0.5, r);
        float outer_mask = 1.0 - smoothstep(-0.5, 0.5, d_outer);

        float top_h = u_params.x;
        float left_w = u_params.y;
        float right_w = u_params.z;
        float bottom_h = u_params.w;

        // Clear Windows 7 Aero ice-blue glass tint
        vec3 focused_tint = vec3(0.40, 0.67, 0.90);
        vec3 unfocused_tint = vec3(0.54, 0.68, 0.83);
        vec3 glass_rgb = mix(unfocused_tint, focused_tint, u_focused);

        // Subtle upper titlebar luminance band
        float in_title = (top_h > 0.5)
            ? (1.0 - smoothstep(top_h - 1.0, top_h + 1.0, v_local_px.y))
            : 0.0;
        float top_band = 1.0 - clamp(v_local_px.y / max(top_h, 1.0), 0.0, 1.0);
        glass_rgb += vec3(0.18, 0.24, 0.30) * top_band * in_title * (0.45 + 0.55 * u_focused);

        // Soft diagonal Aero Glass reflection streaks across the frame
        float diag = (v_local_px.x * 0.56 + v_local_px.y * 0.83) / max(u_size.x, 1.0);
        float d1 = (diag - 0.24) * 17.0;
        float d2 = (diag - 0.33) * 26.0;
        float d3 = (diag - 0.61) * 14.0;
        float s1 = exp(-(d1 * d1));
        float s2 = exp(-(d2 * d2)) * 0.65;
        float s3 = exp(-(d3 * d3)) * 0.55;
        float streaks = (s1 + s2 + s3) * (0.35 + 0.65 * u_focused);

        // Top specular rim inside the titlebar
        float top_spec = (1.0 - smoothstep(0.0, 5.0, v_local_px.y)) * (0.14 + 0.22 * u_focused);

        vec3 rgb = clamp(glass_rgb + vec3(1.0) * (streaks * 0.36 + top_spec), 0.0, 1.0);
        float base_alpha = mix(0.28, 0.38, u_focused);
        float alpha = clamp(base_alpha + streaks * 0.18 + top_spec * 0.16, 0.0, 0.85);

        // Client area recessed inner bevel (1px dark border + 1px white outer highlight)
        vec2 c_size = u_size - vec2(left_w + right_w, top_h + bottom_h);
        if (top_h > 0.5 && c_size.x > 2.0 && c_size.y > 2.0) {
            vec2 c_center = vec2(left_w, top_h) + c_size * 0.5;
            float d_client = sdBox(v_local_px - c_center, c_size * 0.5);

            // Soften tint directly behind client surface
            float in_client = 1.0 - smoothstep(-0.5, 0.5, d_client);
            alpha *= mix(1.0, 0.65, in_client);

            float c_dark = smoothstep(-0.2, 0.4, d_client) * (1.0 - smoothstep(0.6, 1.2, d_client));
            float c_white = smoothstep(0.6, 1.2, d_client) * (1.0 - smoothstep(1.6, 2.2, d_client));

            vec3 c_dark_col = mix(vec3(0.26, 0.38, 0.52), vec3(0.10, 0.20, 0.34), u_focused);
            float c_dark_a = mix(0.55, 0.78, u_focused) * c_dark;
            float c_white_a = mix(0.38, 0.65, u_focused) * c_white;

            rgb = mix(rgb, c_dark_col, c_dark_a);
            alpha = max(alpha, c_dark_a);
            rgb = mix(rgb, vec3(1.0), c_white_a);
            alpha = max(alpha, c_white_a);
        }

        // Caption button group (3 joined buttons) outer U-bevel:
        // 1px dark rim (left/bottom/right) + 1px soft white outer highlight
        float right_pad = max(right_w, 6.0);
        float group_w = 107.0; // 29 + 1 + 27 + 1 + 49
        float group_x = u_size.x - right_pad - group_w;
        if (top_h >= 20.0 && group_x > 8.0) {
            vec2 cap_c = vec2(group_x + group_w * 0.5, 11.0);
            vec2 cap_b = vec2(group_w * 0.5, 10.0);
            float d_cap = sdRoundedBoxCorners(v_local_px - cap_c, cap_b, vec4(0.0, 3.0, 0.0, 3.0));
            float below_top = smoothstep(0.5, 1.5, v_local_px.y);

            float cap_dark = smoothstep(-0.2, 0.35, d_cap) * (1.0 - smoothstep(0.65, 1.2, d_cap)) * below_top;
            float cap_white = smoothstep(0.65, 1.2, d_cap) * (1.0 - smoothstep(1.65, 2.2, d_cap)) * below_top;

            vec3 cap_dark_col = mix(vec3(0.20, 0.32, 0.45), vec3(0.08, 0.16, 0.26), u_focused);
            float cap_dark_a = mix(0.68, 0.86, u_focused) * cap_dark;
            float cap_white_a = mix(0.35, 0.58, u_focused) * cap_white;

            rgb = mix(rgb, cap_dark_col, cap_dark_a);
            alpha = max(alpha, cap_dark_a);
            rgb = mix(rgb, vec3(1.0), cap_white_a);
            alpha = max(alpha, cap_white_a);
        }

        // Outer double bevel: 1px dark contour + 1px crisp white inner highlight
        float rim_dark = smoothstep(-1.35, -0.65, d_outer) * (1.0 - smoothstep(-0.35, 0.45, d_outer));
        float rim_white = smoothstep(-2.35, -1.65, d_outer) * (1.0 - smoothstep(-1.35, -0.65, d_outer));
        float top_boost = 1.0 - smoothstep(0.0, 4.0, v_local_px.y);

        vec3 dark_col = mix(vec3(0.18, 0.29, 0.42), vec3(0.05, 0.11, 0.19), u_focused);
        float dark_a = mix(0.72, 0.88, u_focused) * rim_dark;
        float white_a = mix(mix(0.30, 0.58, top_boost), mix(0.52, 0.90, top_boost), u_focused) * rim_white;

        rgb = mix(rgb, vec3(1.0), white_a);
        alpha = max(alpha, white_a);
        rgb = mix(rgb, dark_col, dark_a);
        alpha = max(alpha, dark_a);

        float final_a = alpha * outer_mask * u_opacity;
        gl_FragColor = vec4(rgb * final_a, final_a);
    }
]])

sand.register_shader("aero_button", [[
    precision mediump float;
    uniform vec2 u_size;
    uniform float u_radius;
    uniform float u_time;
    uniform float u_focused;
    uniform float u_opacity;
    uniform vec4 u_params; // kind (0=min, 1=max, 2=close), hovered, pressed, corner_mode (0=none, 1=bl, 2=br)
    varying vec2 v_uv;
    varying vec2 v_local_px;

    float sdRoundedBoxCorners(vec2 p, vec2 b, vec4 r) {
        r.xy = (p.x > 0.0) ? r.xy : r.zw;
        float rad = (p.y > 0.0) ? r.y : r.x;
        vec2 q = abs(p) - b + vec2(rad);
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rad;
    }

    void main() {
        float kind = u_params.x;
        float hovered = u_params.y;
        float pressed = u_params.z;
        float corner_mode = u_params.w;

        vec4 corners = vec4(0.0);
        if (corner_mode > 1.5) {
            corners = vec4(0.0, 3.0, 0.0, 0.0); // bottom-right rounded
        } else if (corner_mode > 0.5) {
            corners = vec4(0.0, 0.0, 0.0, 3.0); // bottom-left rounded
        }

        vec2 p = v_local_px - u_size * 0.5;
        float d = sdRoundedBoxCorners(p, u_size * 0.5, corners);
        float mask = 1.0 - smoothstep(-0.5, 0.5, d);

        // Two-tier Aero Glass split around 47% height
        float split = smoothstep(0.45, 0.49, v_uv.y);
        float top_t = clamp(v_uv.y / 0.47, 0.0, 1.0);
        float bot_t = clamp((v_uv.y - 0.47) / 0.53, 0.0, 1.0);

        // Soft bottom-center radial internal glow
        vec2 g = vec2((v_uv.x - 0.5) * 1.35, v_uv.y - 1.0);
        float bottom_glow = exp(-dot(g, g) * 4.0);

        vec3 top_col;
        vec3 bot_col;
        float alpha;

        if (kind > 1.5) {
            // Close button (X)
            if (pressed > 0.5) {
                top_col = mix(vec3(0.76, 0.34, 0.30), vec3(0.60, 0.16, 0.13), top_t);
                bot_col = mix(vec3(0.46, 0.07, 0.05), vec3(0.58, 0.12, 0.08), bot_t)
                    + vec3(0.80, 0.28, 0.14) * bottom_glow * 0.42;
                alpha = 0.94;
            } else if (hovered > 0.5) {
                top_col = mix(vec3(1.00, 0.75, 0.70), vec3(0.98, 0.44, 0.36), top_t);
                bot_col = mix(vec3(0.82, 0.13, 0.08), vec3(0.92, 0.22, 0.10), bot_t)
                    + vec3(1.00, 0.62, 0.24) * bottom_glow * 0.78;
                alpha = 0.96;
            } else if (u_focused > 0.5) {
                top_col = mix(vec3(0.95, 0.68, 0.64), vec3(0.85, 0.42, 0.36), top_t);
                bot_col = mix(vec3(0.60, 0.10, 0.06), vec3(0.72, 0.16, 0.09), bot_t)
                    + vec3(0.96, 0.42, 0.18) * bottom_glow * 0.60;
                alpha = 0.92;
            } else {
                // Inactive window: calm translucent glass blue (not red)
                top_col = mix(vec3(0.68, 0.82, 0.95), vec3(0.50, 0.68, 0.86), top_t);
                bot_col = mix(vec3(0.26, 0.44, 0.64), vec3(0.32, 0.52, 0.74), bot_t)
                    + vec3(0.48, 0.68, 0.88) * bottom_glow * 0.35;
                alpha = mix(0.44, 0.56, split);
            }
        } else {
            // Minimize (-) and Maximize/Restore buttons
            if (pressed > 0.5) {
                top_col = mix(vec3(0.54, 0.78, 0.96), vec3(0.30, 0.56, 0.80), top_t);
                bot_col = mix(vec3(0.12, 0.34, 0.58), vec3(0.18, 0.45, 0.72), bot_t)
                    + vec3(0.32, 0.66, 0.94) * bottom_glow * 0.55;
                alpha = 0.88;
            } else if (hovered > 0.5) {
                top_col = mix(vec3(0.84, 0.96, 1.00), vec3(0.48, 0.82, 0.99), top_t);
                bot_col = mix(vec3(0.14, 0.48, 0.78), vec3(0.22, 0.62, 0.92), bot_t)
                    + vec3(0.48, 0.90, 1.00) * bottom_glow * 0.80;
                alpha = 0.90;
            } else if (u_focused > 0.5) {
                top_col = mix(vec3(0.94, 0.96, 0.99), vec3(0.82, 0.88, 0.94), top_t);
                bot_col = mix(vec3(0.45, 0.57, 0.69), vec3(0.56, 0.68, 0.80), bot_t)
                    + vec3(0.72, 0.84, 0.96) * bottom_glow * 0.48;
                alpha = mix(0.64, 0.58, split);
            } else {
                top_col = mix(vec3(0.68, 0.82, 0.95), vec3(0.50, 0.68, 0.86), top_t);
                bot_col = mix(vec3(0.26, 0.44, 0.64), vec3(0.32, 0.52, 0.74), bot_t)
                    + vec3(0.48, 0.68, 0.88) * bottom_glow * 0.35;
                alpha = mix(0.44, 0.56, split);
            }
        }

        vec3 rgb = mix(top_col, bot_col, split);

        // Crisp 1px white inner specular highlight rim inside button edges
        float inner_rim = smoothstep(-1.4, -0.7, d) * (1.0 - smoothstep(-0.35, 0.35, d));
        float top_rim = 1.0 - smoothstep(0.6, 1.5, v_local_px.y);
        float rim_strength = max(inner_rim * 0.45, top_rim * 0.55);
        if (pressed > 0.5) {
            rgb = mix(rgb, vec3(0.10, 0.18, 0.28), top_rim * 0.35);
        } else {
            rgb = mix(rgb, vec3(1.0), rim_strength * mix(0.45, 0.85, max(u_focused, hovered)));
        }

        float final_a = alpha * mask * u_opacity;
        gl_FragColor = vec4(clamp(rgb, 0.0, 1.0) * final_a, final_a);
    }
]])

sand.register_shader("aero_glyph", [[
    precision mediump float;
    uniform vec2 u_size;
    uniform float u_focused;
    uniform float u_opacity;
    uniform vec4 u_params; // glyph_type (0=min, 1=max, 2=restore, 3=close), hovered, 0, 0
    varying vec2 v_local_px;

    float sdBox(vec2 p, vec2 b) {
        vec2 d = abs(p) - b;
        return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
    }

    void main() {
        vec2 p = v_local_px - u_size * 0.5;
        float glyph_type = u_params.x;
        float hovered = u_params.y;
        float d = 100.0;

        if (glyph_type < 0.5) {
            // Minimize: lower horizontal bar (~10x3px)
            d = sdBox(p - vec2(0.0, 2.5), vec2(5.0, 1.3));
        } else if (glyph_type < 1.5) {
            // Maximize: hollow square (~10x9px) with thicker 2px top bar
            float d_out = sdBox(p, vec2(5.0, 4.5));
            float d_in = sdBox(p - vec2(0.0, 0.45), vec2(3.7, 2.75));
            d = max(d_out, -d_in);
        } else if (glyph_type < 2.5) {
            // Restore: overlapping dual windows
            float f_out = sdBox(p - vec2(-1.2, 1.2), vec2(3.8, 3.3));
            float f_in = sdBox(p - vec2(-1.2, 1.55), vec2(2.7, 1.85));
            float d_front = max(f_out, -f_in);

            float b_out = sdBox(p - vec2(1.3, -1.3), vec2(3.8, 3.3));
            float b_in = sdBox(p - vec2(1.3, -0.95), vec2(2.7, 1.85));
            float d_back = max(max(b_out, -b_in), -(f_out - 0.9));

            d = min(d_front, d_back);
        } else {
            // Close: crisp thick X (~10x9px)
            float b1 = abs(p.x * 0.68 - p.y * 0.73) - 1.15;
            float b2 = abs(p.x * 0.68 + p.y * 0.73) - 1.15;
            d = max(min(b1, b2), sdBox(p, vec2(4.8, 4.0)));
        }

        float fill_mask = 1.0 - smoothstep(-0.45, 0.45, d);
        float outline_mask = 1.0 - smoothstep(0.65, 1.45, d);

        float emph = max(u_focused, hovered);
        vec3 fill_col = mix(vec3(0.92, 0.96, 1.0), vec3(1.0), emph);
        vec3 outline_col = mix(vec3(0.14, 0.22, 0.34), vec3(0.07, 0.12, 0.20), emph);

        float out_a = outline_mask * mix(0.72, 0.90, emph);
        float fill_a = fill_mask * mix(0.90, 1.0, emph);

        // Premultiplied Porter-Duff Over: fill over outline
        vec3 rgb = fill_col * fill_a + outline_col * out_a * (1.0 - fill_a);
        float alpha = (fill_a + out_a * (1.0 - fill_a)) * u_opacity;
        gl_FragColor = vec4(rgb * u_opacity, alpha);
    }
]])

-- ============================================================================
-- Programmable Window Decoration (Aero Glass Frame + Win7 Caption Buttons)
-- ============================================================================

local function draw_aero_button(ui, id, x, y, w, h, kind, corner_mode, glyph_type)
    local hovered = ui.hovered == id and 1.0 or 0.0
    local pressed = ui.pressed == id and 1.0 or 0.0

    if hovered > 0.5 then
        local glow_col = (kind == 2.0) and "#ff6b5755" or "#6ed4ff55"
        ui:rect(x - 1, y, w + 2, h + 1, { color = glow_col, radius = 3 })
    end

    ui:shader("aero_button", x, y, w, h, {
        radius = 3.0,
        params = { kind, hovered, pressed, corner_mode },
    })
    ui:shader("aero_glyph", x, y, w, h, {
        params = { glyph_type, hovered, 0.0, 0.0 },
    })
end

sand.decoration = {
    enabled = true,
    insets = function(win)
        if win.fullscreen then
            return { top = 0, right = 0, bottom = 0, left = 0 }
        end
        if win.maximized then
            return { top = 28, right = 0, bottom = 0, left = 0 }
        end
        if sand.get_layout() == "dwindle" then
            return { top = 0, right = 0, bottom = 0, left = 0 }
        end
        return { top = 28, right = 6, bottom = 6, left = 6 }
    end,
    draw = function(win, ui)
        local ins = ui.insets
        local top_h = ins.top
        local focused = win.focused
        local maximized = win.maximized
        local outer_r = maximized and 0.0 or 7.0

        -- 1. Frosted backdrop blur + Aero Glass frame, bevels, and capsule rim
        ui:blur(0, 0, ui.w, ui.h, { radius = 8.0, passes = 2 })
        ui:shader("aero_glass", 0, 0, ui.w, ui.h, {
            radius = outer_r,
            params = { top_h, ins.left, ins.right, ins.bottom },
        })

        -- Titlebar and caption buttons exist whenever top_h > 0
        -- (maximized windows, stage layout, floating layout).
        if top_h > 0 then
            -- 2. Titlebar hit region (registered before buttons so buttons win)
            ui:hit("titlebar", 0, 0, ui.w, top_h, {
                drag = true,
                on_double_click = function()
                    win:toggle_maximized()
                end,
            })

            -- 3. Windows 7 top-right joined 3-button capsule: [—][□][×]
            local btn_y = 1
            local btn_h = 20
            local min_w = 29
            local max_w = 27
            local close_w = 49
            local right_pad = math.max(ins.right, 6)

            local close_x = ui.w - right_pad - close_w
            local max_x = close_x - 1 - max_w
            local min_x = max_x - 1 - min_w

            -- 4. Title text with drop shadow
            local title = (win.title ~= "" and win.title) or (win.app_id ~= "" and win.app_id) or "sandwm"
            local buttons_total_w = min_w + 1 + max_w + 1 + close_w + right_pad + 8
            local text_max_w = math.max(0, ui.w - buttons_total_w - 16)
            if text_max_w >= 8 then
                ui:text(title, 12, 7, {
                    max_w = text_max_w,
                    color = focused and "#ffffffff" or "#e2e8f0cc",
                    shadow = true,
                    shadow_color = "#000000bb",
                    scale = 1.0,
                })
            end

            if min_x > 8 then
                local div_col = focused and "#142942dd" or "#335273aa"

                -- Minimize / float toggle button (—)
                draw_aero_button(ui, "btn_float", min_x, btn_y, min_w, btn_h, 0.0, 1.0, 0.0)
                ui:hit("btn_float", min_x, btn_y, min_w, btn_h, {
                    on_click = function()
                        win:toggle_floating()
                    end,
                })

                -- 1px divider between — and □
                ui:line(min_x + min_w + 0.5, btn_y, min_x + min_w + 0.5, btn_y + btn_h, {
                    thickness = 1.0,
                    color = div_col,
                })

                -- Maximize / Restore toggle button (□ / ❐)
                local max_glyph = maximized and 2.0 or 1.0
                draw_aero_button(ui, "btn_max", max_x, btn_y, max_w, btn_h, 1.0, 0.0, max_glyph)
                ui:hit("btn_max", max_x, btn_y, max_w, btn_h, {
                    on_click = function()
                        win:toggle_maximized()
                    end,
                })

                -- 1px divider between □ and ×
                ui:line(max_x + max_w + 0.5, btn_y, max_x + max_w + 0.5, btn_y + btn_h, {
                    thickness = 1.0,
                    color = div_col,
                })
            end

            if close_x > 8 then
                -- Close button (×)
                draw_aero_button(ui, "btn_close", close_x, btn_y, close_w, btn_h, 2.0, 2.0, 3.0)
                ui:hit("btn_close", close_x, btn_y, close_w, btn_h, {
                    on_click = function()
                        win:close()
                    end,
                })
            end
        end
    end,
}

-- ============================================================================
-- Keybindings
-- ============================================================================

sand.bind("alt", "Return", function()
    sand.spawn("odango")
end)

sand.bind("alt", "q", function()
    sand.close_focused()
end)

sand.bind("alt", "Tab", function()
    sand.focus_next()
end)

sand.bind({ "alt", "shift" }, "Tab", function()
    sand.focus_prev()
end)

sand.bind("alt+shift", "r", function()
    sand.reload()
end)

sand.bind("alt", "Escape", function()
    sand.quit()
end)

sand.bind("alt+shift", "d", function()
    sand.set_layout("dwindle")
end)

sand.bind("alt+shift", "s", function()
    sand.set_layout("stage")
end)

sand.bind("alt+shift", "f", function()
    sand.set_layout("floating")
end)

sand.bind("alt+shift", "m", function()
    sand.set_layout("master")
end)

sand.bind("alt+shift", "space", function()
    sand.cycle_layout()
end)

sand.bind("alt", "minus", function()
    sand.adjust_master_ratio(-0.05)
end)

sand.bind("alt", "equal", function()
    sand.adjust_master_ratio(0.05)
end)

sand.bind("alt", "comma", function()
    sand.adjust_master_count(-1)
end)

sand.bind("alt", "period", function()
    sand.adjust_master_count(1)
end)

sand.bind("alt+shift", "j", function()
    sand.swap_next()
end)

sand.bind("alt+shift", "k", function()
    sand.swap_prev()
end)

sand.bind("alt+shift", "h", function()
    sand.swap_master()
end)

sand.bind("alt", "space", function()
    sand.toggle_floating()
end)

sand.bind("alt", "m", function()
    sand.toggle_maximized()
end)

sand.bind("alt", "f", function()
    sand.toggle_fullscreen()
end)

for i = 1, 9 do
    sand.bind("alt", tostring(i), function()
        sand.workspace(i)
    end)

    sand.bind("alt+shift", tostring(i), function()
        sand.move_to_workspace(i)
    end)
end
