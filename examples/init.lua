-- sandwm example configuration
-- Copy to $XDG_CONFIG_HOME/sandwm/init.lua or ~/.config/sandwm/init.lua

-- Default tiling layout ("dwindle", "stage", "floating", "master", or a
-- custom registered name). Switch with Alt+Shift+D/S/F or cycle with
-- Alt+Shift+Space.
sand.layout = "dwindle"

-- Focus follows mouse: boolean or function(ctx)
sand.focus_follows_mouse = function(ctx)
    return ctx.layout == "dwindle"
end

-- Visual style (used by the Phase 3 layout & Phase 4 GLES2 renderer)
sand.style = {
    gaps_in = 6,
    gaps_out = 12,
    border_width = 2,
    border_radius = 10,
    background = { "#0f172a", "#1e293b", angle = 135 },
    border_active = { "#89b4fa", "#cba6f7", angle = 45 },
    border_inactive = "#45475a",
    opacity_active = 1.0,
    opacity_inactive = 0.92,
    blur = {
        enabled = true,
        radius = 8.0,
        passes = 2,
    },
    shadow = {
        enabled = true,
        range = 20.0,
        offset_x = 0.0,
        offset_y = 6.0,
        color = "#00000070",
    },
    -- Optional custom GLSL ES 1.00 fragment shader for windows.
    -- Available uniforms: u_tex (sampler2D), u_size (vec2), u_radius (float),
    -- u_opacity (float), u_has_alpha (float), u_time (float), u_focused (float).
    -- Varying inputs: v_uv (vec2), v_tex_uv (vec2), v_local_px (vec2).
    -- custom_shader = [[
    --     precision mediump float;
    --     uniform sampler2D u_tex;
    --     uniform float u_opacity;
    --     varying vec2 v_tex_uv;
    --     void main() {
    --         vec4 c = texture2D(u_tex, v_tex_uv);
    --         gl_FragColor = c * u_opacity;
    --     }
    -- ]],
}

-- Animations with a custom Lua easing curve (ease-out cubic)
sand.animations = {
    enabled = true,
    duration_ms = 220,
    easing = function(t)
        local inv = 1.0 - t
        return 1.0 - (inv * inv * inv)
    end,
}

-- ============================================================================
-- Xwayland (xwayland-satellite)
--
-- sandwm stays Wayland-only; enabling this starts xwayland-satellite and
-- exports DISPLAY so X11 applications (Steam, games, Java apps, dialogs, ...)
-- work through the compositor. `display` is optional: when omitted the first
-- free `:0`, `:1`, ... is selected automatically.
-- ============================================================================

-- sand.xwayland = true
-- sand.xwayland = {
--     enabled = true,
--     binary = "xwayland-satellite",
--     display = ":0",
-- }

-- Environment variables apply to every process spawned afterwards. Use
-- sand.setenv(key, nil) to unset one again.
-- sand.setenv("MOZ_ENABLE_WAYLAND", "0")
-- sand.setenv("GDK_SCALE", "1")

-- sand.spawn_once runs exactly once per compositor session: hot reloads do not
-- restart bars/wallpaper daemons. sand.spawn is used for normal launch actions.
-- sand.spawn_once("waybar")
-- sand.spawn_once("swaybg -i ~/Pictures/wallpaper.png")
-- sand.spawn_once({ "quickshell", "-p", "noctalia" })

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

-- Layout selection and cycling.
-- `dwindle` (Hyprland-style recursive halves), `stage` (macOS Stage Manager),
-- `floating` (Windows/KDE-style free placement), plus Lua custom layouts.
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

-- Master-stack tuning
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

-- Reorder the tiling sequence
sand.bind("alt+shift", "j", function()
    sand.swap_next()
end)

sand.bind("alt+shift", "k", function()
    sand.swap_prev()
end)

sand.bind("alt+shift", "h", function()
    sand.swap_master()
end)

-- Floating toggle
sand.bind("alt", "space", function()
    sand.toggle_floating()
end)

-- Fullscreen (full output, above bars/docks)
sand.bind("alt", "f", function()
    sand.toggle_fullscreen()
end)

-- Workspaces: alt+1..9 switches, alt+shift+1..9 moves the focused window
for i = 1, 9 do
    sand.bind("alt", tostring(i), function()
        sand.workspace(i)
    end)

    sand.bind("alt+shift", tostring(i), function()
        sand.move_to_workspace(i)
    end)
end

-- ============================================================================
-- Window lifecycle hooks
-- ============================================================================

sand.on("window_open", function(win)
    if win.app_id == "odango" or win.app_id == "foot" or win.app_id == "Alacritty" then
        win:set_opacity(0.95)
    end
    -- X11 utility windows are auto-floated by sandwm; explicit control is
    -- also available:
    -- win:set_floating(true)
    -- win:set_fullscreen(true)
end)

sand.on("config_reload", function()
    -- Runs automatically after every successful hot reload
end)

-- ============================================================================
-- Lua custom layouts
--
-- A layout receives `area`, `windows` and `opts` and must return exactly
-- #windows `{ x, y, width, height }` tables. Layouts run in a sandbox: errors
-- or malformed results are logged and sandwm falls back to "dwindle".
-- ============================================================================

-- Centered master: masters sit in a centered column, remaining windows are
-- stacked vertically on the right.
sand.register_layout("centered_master", function(area, windows, opts)
    local rects = {}
    local n = #windows
    if n == 0 then
        return rects
    end

    local gap_in = opts.gaps_in or 0
    local gap_out = opts.gaps_out or 0
    local ratio = math.min(math.max(opts.master_ratio or 0.55, 0.15), 0.85)
    local count = math.min(math.max(opts.master_count or 1, 1), n)

    -- The engine hands us the whole output area; apply the outer gap here.
    local x = area.x + gap_out
    local y = area.y + gap_out
    local w = math.max(area.width - gap_out * 2, 1)
    local h = math.max(area.height - gap_out * 2, 1)

    if count >= n then
        local cell = math.floor((w - gap_in * (n - 1)) / n)
        for i = 1, n do
            rects[i] = {
                x = x + (i - 1) * (cell + gap_in),
                y = y,
                width = cell,
                height = h,
            }
        end
        return rects
    end

    local master_w = math.floor((w - gap_in) * ratio)
    local master_cell = math.floor((master_w - gap_in * (count - 1)) / count)
    local master_x = x + math.floor((master_w - (master_cell * count + gap_in * (count - 1))) / 2)
    for i = 1, count do
        rects[i] = {
            x = master_x + (i - 1) * (master_cell + gap_in),
            y = y,
            width = master_cell,
            height = h,
        }
    end

    local stack_x = x + master_w + gap_in
    local stack_w = w - master_w - gap_in
    local stack_n = n - count
    local stack_h = math.floor((h - gap_in * (stack_n - 1)) / stack_n)
    for i = 1, stack_n do
        rects[count + i] = {
            x = stack_x,
            y = y + (i - 1) * (stack_h + gap_in),
            width = stack_w,
            height = stack_h,
        }
    end

    return rects
end)

-- Monocle: every window fills the usable area (overlapping stack).
sand.register_layout("monocle", function(area, windows, opts)
    local rects = {}
    local gap_out = opts.gaps_out or 0
    local x = area.x + gap_out
    local y = area.y + gap_out
    local w = math.max(area.width - gap_out * 2, 1)
    local h = math.max(area.height - gap_out * 2, 1)
    for i = 1, #windows do
        rects[i] = { x = x, y = y, width = w, height = h }
    end
    return rects
end)
