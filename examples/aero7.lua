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
-- Windows 7 Aero Glass Custom GLSL ES 1.00 Fragment Shader
-- ============================================================================

sand.register_shader("aero_glass", [[
    precision mediump float;
    uniform vec2 u_size;
    uniform float u_radius;
    uniform float u_time;
    uniform float u_focused;
    uniform vec4 u_params;
    varying vec2 v_uv;
    varying vec2 v_local_px;

    float sdRoundedBox(vec2 p, vec2 b, float r) {
        vec2 q = abs(p) - b + vec2(r);
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    }

    void main() {
        vec2 p = v_local_px - u_size * 0.5;
        float r = min(u_radius, min(u_size.x, u_size.y) * 0.5);
        float mask = 1.0;
        if (r > 0.001) {
            float d = sdRoundedBox(p, u_size * 0.5, r);
            mask = 1.0 - smoothstep(-0.5, 0.5, d);
        }

        float title_h = max(u_params.x, 28.0);
        float in_title = 1.0 - smoothstep(title_h - 1.0, title_h + 1.0, v_local_px.y);

        // Aero Glass base tint: luminous sky-blue when focused, cool silver-slate when inactive
        vec3 focused_tint = vec3(0.30, 0.60, 0.88);
        vec3 unfocused_tint = vec3(0.46, 0.54, 0.65);
        vec3 base = mix(unfocused_tint, focused_tint, u_focused);

        // Glossy top-half highlight band across the titlebar
        float top_gloss = smoothstep(0.0, 1.0, 1.0 - v_local_px.y / max(title_h, 1.0));
        base += vec3(0.20, 0.27, 0.34) * top_gloss * in_title * (0.40 + 0.60 * u_focused);

        // Diagonal white Aero Glass reflection stripes
        float diag = (v_local_px.x * 0.58 + v_local_px.y * 0.82) / max(u_size.x, 1.0);
        float d1 = (diag - 0.26) * 18.0;
        float d2 = (diag - 0.34) * 26.0;
        float d3 = (diag - 0.62) * 14.0;
        float s1 = exp(-(d1 * d1));
        float s2 = exp(-(d2 * d2)) * 0.65;
        float s3 = exp(-(d3 * d3)) * 0.55;
        float stripes = (s1 + s2 + s3) * (0.35 + 0.65 * u_focused);

        // Specular rim along top glass edge
        float top_spec = (1.0 - smoothstep(0.0, 4.0, v_local_px.y)) * (0.18 + 0.28 * u_focused);

        vec3 col = clamp(base + vec3(1.0) * (stripes * 0.36 + top_spec), 0.0, 1.0);
        float base_alpha = mix(0.44, 0.62, u_focused);
        float alpha = clamp(base_alpha + stripes * 0.16 + top_spec * 0.18, 0.0, 0.92) * mask;

        gl_FragColor = vec4(col * alpha, alpha);
    }
]])

-- ============================================================================
-- Programmable Window Decoration (Aero Glass Frame + Win7 Caption Buttons)
-- ============================================================================

local function draw_glass_button(ui, id, x, y, w, h, focused, is_close)
    local hovered = ui.hovered == id
    local pressed = ui.pressed == id

    if is_close then
        local fill
        if pressed then
            fill = { "#a31e14ee", "#7d140dee", angle = 90 }
        elseif hovered then
            fill = { "#ff7c70ff", "#dc2618ff", angle = 90 }
        elseif focused then
            fill = { "#e3695eee", "#b8281cee", angle = 90 }
        else
            fill = { "#b86b66bb", "#8c3c36bb", angle = 90 }
        end
        ui:rect(x, y, w, h, { gradient = fill, radius = 3 })
        if hovered then
            ui:rect(x - 1, y - 1, w + 2, h + 2, { color = "#ff9b8f55", radius = 4 })
        end
    else
        if pressed then
            ui:rect(x, y, w, h, { gradient = { "#2969a8dd", "#174878dd", angle = 90 }, radius = 3 })
        elseif hovered then
            ui:rect(x - 1, y - 1, w + 2, h + 2, { color = "#7cd4ff55", radius = 4 })
            ui:rect(x, y, w, h, { gradient = { "#72ceffee", "#1f7ad1ee", angle = 90 }, radius = 3 })
        else
            local top_c = focused and "#ffffff44" or "#ffffff22"
            local bot_c = focused and "#7aaed633" or "#64748b22"
            ui:rect(x, y, w, h, { gradient = { top_c, bot_c, angle = 90 }, radius = 3 })
        end
    end

    -- Top-half glossy highlight + crisp inner rim
    ui:rect(x + 1, y + 1, math.max(0, w - 2), math.max(0, h * 0.45), {
        color = hovered and "#ffffff55" or "#ffffff33",
        radius = 2,
    })
    ui:border(x, y, w, h, {
        width = 1,
        radius = 3,
        color = hovered and "#ffffffcc" or (focused and "#1c334d88" or "#3e506666"),
    })
end

sand.decoration = {
    enabled = true,
    insets = function(win)
        -- Mode-aware frame: dwindle is Hyprland-style border-only, while the
        -- stage/floating layouts get the full Windows 7 Aero Glass titlebar
        -- and caption buttons. Switching layouts re-evaluates this immediately.
        if win.fullscreen or sand.get_layout() == "dwindle" then
            return { top = 0, right = 0, bottom = 0, left = 0 }
        end
        return { top = 28, right = 6, bottom = 6, left = 6 }
    end,
    draw = function(win, ui)
        local ins = ui.insets
        local top_h = ins.top
        local focused = win.focused

        -- 1. Frosted backdrop blur + Aero Glass diagonal reflection shader
        ui:blur(0, 0, ui.w, ui.h, { radius = 8.0, passes = 2 })
        ui:shader("aero_glass", 0, 0, ui.w, ui.h, {
            radius = 7.0,
            params = { top_h, 0.0, 0.0, 0.0 },
        })

        -- 2. Double bevel outer frame (dark rim + inner white glass highlight)
        ui:border(0, 0, ui.w, ui.h, {
            width = 1,
            radius = 7,
            color = focused and "#162d47cc" or "#384b61aa",
        })
        ui:border(1, 1, math.max(0, ui.w - 2), math.max(0, ui.h - 2), {
            width = 1,
            radius = 6,
            color = focused and "#ffffff99" or "#ffffff55",
        })

        -- Inner client bevel rim
        local cw = math.max(0, ui.w - ins.left - ins.right)
        local ch = math.max(0, ui.h - ins.top - ins.bottom)
        if cw > 2 and ch > 2 then
            ui:border(ins.left - 1, ins.top - 1, cw + 2, ch + 2, {
                width = 1,
                radius = 1,
                color = focused and "#1e3a5f99" or "#47556977",
            })
        end

        -- Titlebar and caption buttons exist only for Aero-framed layouts
        -- (stage/floating). dwindle is deliberately border-only: no
        -- titlebar hits, so clicks reach the client surface everywhere.
        if top_h > 0 then
            -- 3. Titlebar hit region (registered before buttons so buttons take priority)
            ui:hit("titlebar", 0, 0, ui.w, top_h, {
                drag = true,
                on_double_click = function()
                    win:toggle_fullscreen()
                end,
            })

            -- 4. Title text with drop shadow
            local title = (win.title ~= "" and win.title) or (win.app_id ~= "" and win.app_id) or "sandwm"
            local buttons_total_w = 114
            local text_max_w = math.max(0, ui.w - buttons_total_w - 20)
            if text_max_w >= 8 then
                ui:text(title, 12, 7, {
                    max_w = text_max_w,
                    color = focused and "#ffffffff" or "#e2e8f0cc",
                    shadow = true,
                    shadow_color = "#000000aa",
                    scale = 1.0,
                })
            end

            -- 5. Windows 7 top-right 3 caption buttons: [—] [□] [×]
            local btn_y = 4
            local btn_h = 20
            local gap = 2
            local close_w = 42
            local norm_w = 28
            local right_pad = 8

            local close_x = ui.w - right_pad - close_w
            local max_x = close_x - gap - norm_w
            local min_x = max_x - gap - norm_w

            if min_x > 8 then
                -- Floating toggle button (—)
                draw_glass_button(ui, "btn_float", min_x, btn_y, norm_w, btn_h, focused, false)
                local my = btn_y + 13
                ui:line(min_x + 9, my + 1, min_x + norm_w - 9, my + 1, { thickness = 1.6, color = "#00000066" })
                ui:line(min_x + 9, my, min_x + norm_w - 9, my, { thickness = 1.6, color = "#ffffffff" })
                ui:hit("btn_float", min_x, btn_y, norm_w, btn_h, {
                    on_click = function()
                        win:toggle_floating()
                    end,
                })

                -- Fullscreen toggle button (□)
                draw_glass_button(ui, "btn_max", max_x, btn_y, norm_w, btn_h, focused, false)
                local sx = max_x + 9
                local sy = btn_y + 5
                ui:border(sx + 1, sy + 1, 10, 10, { width = 1.4, radius = 0, color = "#00000066" })
                ui:border(sx, sy, 10, 10, { width = 1.4, radius = 0, color = "#ffffffff" })
                ui:hit("btn_max", max_x, btn_y, norm_w, btn_h, {
                    on_click = function()
                        win:toggle_fullscreen()
                    end,
                })
            end

            if close_x > 8 then
                -- Close button (×)
                draw_glass_button(ui, "btn_close", close_x, btn_y, close_w, btn_h, focused, true)
                local cx = close_x + close_w * 0.5
                local cy = btn_y + btn_h * 0.5
                local r = 4.0
                ui:line(cx - r + 0.8, cy - r + 0.8, cx + r + 0.8, cy + r + 0.8, { thickness = 1.7, color = "#00000066" })
                ui:line(cx + r + 0.8, cy - r + 0.8, cx - r + 0.8, cy + r + 0.8, { thickness = 1.7, color = "#00000066" })
                ui:line(cx - r, cy - r, cx + r, cy + r, { thickness = 1.7, color = "#ffffffff" })
                ui:line(cx + r, cy - r, cx - r, cy + r, { thickness = 1.7, color = "#ffffffff" })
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
