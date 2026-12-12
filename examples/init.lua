-- sandwm example configuration
-- Copy to $XDG_CONFIG_HOME/sandwm/init.lua or ~/.config/sandwm/init.lua

-- Default tiling layout ("dwindle", "master", or a custom registered name)
sand.layout = "dwindle"

-- Visual style (used by Phase 3 layout & Phase 4 GLES2 renderer)
sand.style = {
    gaps_in = 6,
    gaps_out = 12,
    border_width = 2,
    border_radius = 10,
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

-- Keybindings (supports both "mod1+mod2" strings and {"mod1", "mod2"} tables)
sand.bind("alt", "Return", function()
    sand.spawn("foot")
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

-- Window lifecycle hooks
sand.on("window_open", function(win)
    if win.app_id == "foot" or win.app_id == "Alacritty" then
        win:set_opacity(0.95)
    end
end)

sand.on("config_reload", function()
    -- Runs automatically after every successful hot reload
end)

-- Example custom layout function (invoked by the Phase 3 layout engine)
sand.register_layout("centered_master", function(area, windows)
    local results = {}
    local n = #windows
    if n == 0 then
        return results
    end
    -- Phase 3 maps returned { x, y, width, height } rects to each window
    local master_w = math.floor(area.width * 0.6)
    results[1] = {
        x = area.x + math.floor((area.width - master_w) / 2),
        y = area.y,
        width = master_w,
        height = area.height,
    }
    return results
end)
