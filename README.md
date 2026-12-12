# sandwm

A small, elegant, highly customizable Wayland tiling compositor written in Zig
on top of [wlroots](https://gitlab.freedesktop.org/wlroots/wlroots). It aims to
be pleasant for daily use: tiling layouts, a Lua configuration language with
safe hot reload, a custom GLES2 renderer, wlr-layer-shell support for bars and
launchers, and a small IPC interface for scripting.

Phases 1–8 are implemented:

- **Phase 1** — Nix dev shell, build system, minimal compositor with
  xdg-shell windows, keyboard/pointer input and a wlroots scene graph.
- **Phase 2** — LuaJIT configuration runtime with atomic hot reload, hooks,
  keybindings and rollback on errors.
- **Phase 3** — Master-stack and dwindle layouts, Lua custom layouts, and nine
  independent workspaces.
- **Phase 4** — Custom GLES2 renderer (rounded corners, gradient borders,
  shadows, Dual Kawase backdrop blur, user fragment shaders) and animated
  geometry/opacity with built-in or Lua easing curves.
- **Phase 5** — wlr-layer-shell (waybar, swaybg, fuzzel, notifications, …),
  `exclusive_zone`-aware tiling, the `sandwm` IPC socket and the `sandctl`
  command-line client.
- **Phase 6** — Comprehensive Wayland protocol suite for QuickShell, Noctalia,
  bars/docks, screen lockers, clipboard managers, screenshots, browsers, Qt6
  and GTK4 applications.
- **Phase 7** — Seamless `xwayland-satellite` integration (`sand.xwayland`,
  automatic `DISPLAY`, safe hot-reload restarts), automatic floating for
  modal/fixed-size windows, output-covering fullscreen with TOP-layer
  compositing, `sand.setenv` / `sand.spawn_once`, and `sandctl xwayland` /
  `fullscreen`.
- **Phase 8** — Three switchable dynamic layouts (`dwindle`, Stage
  Manager-style `stage`, free-floating `floating`), layout-aware decoration
  insets with instant re-evaluation, and eight-way edge/corner drag resizing
  with resize cursors.

## Features

- xdg-shell toplevels and popups, focus-follows-click and configurable
  focus-follows-mouse (boolean or Lua predicate), interactive move/resize for
  floating windows.
- Tiling layouts:
  - `master` — `master_count` master columns take `master_ratio` of the width,
    remaining windows are stacked vertically on the right.
  - `dwindle` — recursively halves the remaining area (Hyprland-style).
  - `stage` — macOS Stage Manager-style: the focused window sits on a large
    central stage with the other windows parked in a narrow left strip. Focus
    changes (click or `focus_next`/`focus_prev`) animate the swap.
  - `floating` — Windows/KDE-style free placement with a per-workspace cascade;
    each window keeps its own position/size across layout switches.
  - Lua custom layouts registered with `sand.register_layout`.
- Per-workspace dynamic layout switching (`set_layout`/`cycle_layout`) with
  immediate decoration re-evaluation, so a theme can show a titlebar in
  `stage`/`floating` and a border-only frame in `dwindle`.
- Eight-way edge/corner drag resizing for floating windows (8 px grab bands,
  matching resize cursors, 120x80 minimum; caption buttons win over the edge).
- Nine workspaces, each with its own layout, master ratio/count, tiling order
  and focus-restore state.
- LuaJIT configuration (`init.lua`) with hot reload:
  - atomic config swaps; syntax or validation errors keep the previous config,
  - `sand.style`, `sand.animations`, `sand.bind`, `sand.on`,
  - custom easing functions and custom layout callbacks,
  - `SIGUSR1` and inotify-triggered reloads.
- Custom GLES2 render pass:
  - SDF rounded corners, gradient borders, drop shadows,
  - Dual Kawase backdrop blur for translucent windows,
  - optional per-style custom GLSL ES 1.00 fragment shader with automatic
    fallback if compilation fails,
  - `wlr_scene` pixman fallback when no GLES2 renderer is available.
- wlr-layer-shell-v1:
  - `background`, `bottom`, `top` and `overlay` layers in the correct stacking
    order for both renderers,
  - per-output `usable_area` derived from `exclusive_zone` and margins, used by
    the tiling engine,
  - `KEYBOARD_INTERACTIVITY_EXCLUSIVE` / `ON_DEMAND` focus handling, with focus
    restored to the previous window when a launcher closes.
- IPC over a Unix socket with JSON responses and the `sandctl` CLI.
- Optional Xwayland integration through `xwayland-satellite`:
  - `DISPLAY` is exported to `sand.spawn` / `spawn_once` / `-s` children,
  - the first free X11 display is selected automatically,
  - hot reloads restart the satellite only when its settings changed,
  - missing binaries are logged and ignored instead of crashing.
- Automatic floating for modal dialogs and fixed-size windows (X11 utility
  windows, Steam dialogs, settings popups), centered over their parent.
- Fullscreen support covers the complete output (not the `usable_area`) and
  composites above TOP layer surfaces in the GLES2 renderer.
- No X11 dependency (Xwayland is optional and external).

## Toolchain

| Component | Version |
|-----------|---------|
| Zig       | 0.14.1  |
| wlroots   | 0.20.2  |
| nixpkgs   | `nixos-unstable` (pinned in `flake.lock`) |
| Wayland   | 1.26    |
| LuaJIT    | 2.1     |

wlroots 0.20 is the latest stable series in nixpkgs; its C API is used directly
through `@cImport` (with `WLR_USE_UNSTABLE`). Zig 0.14.1 is pinned because it is
the matching stable toolchain in nixpkgs and has the mature `std.Build` API this
project targets.

## Build and test

```sh
nix build                       # builds result/bin/sandwm, sandctl, desktop entry & example config
nix develop -c zig build        # builds zig-out/bin/sandwm and zig-out/bin/sandctl
nix develop -c zig build test   # runs the unit test suite
```

The build generates protocol bindings at build time with `wayland-scanner`:

- `xdg-shell` from `wayland-protocols`,
- `wlr-layer-shell-unstable-v1` from `wlr-protocols` (added to the dev shell in
  `flake.nix`).

Both binaries are installed into `zig-out/bin` (or `result/bin` with `nix build`):

```
zig-out/bin/sandwm    compositor
zig-out/bin/sandctl   IPC client
```

## NixOS and Home Manager

`flake.nix` exports:

- `packages.<system>.default` (and `packages.<system>.sandwm`, `apps.<system>.default`)
- `nixosModules.default` (and `nixosModules.sandwm`)
- `homeManagerModules.default` (and `homeManagerModules.sandwm`)

### Flake inputs

Add `sandwm` to your system/Home Manager `flake.nix`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    home-manager.url = "github:nix-community/home-manager";
    sandwm.url = "github:your-user/sandwm"; # or path:/path/to/sandwm
  };
}
```

### NixOS (`nixosModules.default`)

Import `inputs.sandwm.nixosModules.default` in your NixOS configuration:

```nix
{ inputs, ... }:
{
  imports = [ inputs.sandwm.nixosModules.default ];

  programs.sandwm = {
    enable = true;
    # xwayland.enable = true; # default: true (installs xwayland-satellite)
  };
}
```

Enabling `programs.sandwm.enable` installs `sandwm` and `sandctl`, registers the
Wayland session in `services.displayManager.sessionPackages`, adds
`xwayland-satellite` when `programs.sandwm.xwayland.enable` is `true`, and
enables `xdg.portal` and `security.polkit` by default.

### Home Manager (`homeManagerModules.default`)

Import `inputs.sandwm.homeManagerModules.default` in your Home Manager
configuration:

```nix
{ inputs, ... }:
{
  imports = [ inputs.sandwm.homeManagerModules.default ];

  wayland.windowManager.sandwm = {
    enable = true;
    # Set `package = null;` if sandwm is already installed via NixOS:
    # package = null;
  };
}
```

#### Iterative workflow: `~/.config/sandwm/init.lua` to Nix

Because sandwm hot-reloads `~/.config/sandwm/init.lua` automatically on save,
you can iterate on your configuration live before committing it to Nix:

1. **Iterate directly in `~/.config/sandwm/init.lua`**: leave both
   `configFile` and `extraConfig` unset in Home Manager (their defaults). Copy
   the shipped example config as a starting point and edit it freely:

   ```sh
   mkdir -p ~/.config/sandwm
   cp /run/current-system/sw/share/sandwm/examples/init.lua ~/.config/sandwm/init.lua
   # or from a local build: cp ./result/share/sandwm/examples/init.lua ~/.config/sandwm/init.lua
   ```

2. **Move it into your Nix dotfiles**: once you are happy with your config, copy
   it into your flake repo and point `configFile` at it (remove the manual
   `~/.config/sandwm/init.lua` first so Home Manager can manage the symlink):

   ```nix
   wayland.windowManager.sandwm = {
     enable = true;
     configFile = ./sandwm/init.lua;
   };
   ```

   Alternatively, for small inline snippets, use `extraConfig = '' ... '';`
   (mutually exclusive with `configFile`).

## Running

### Nested on an existing Wayland desktop

This is the easiest way to try sandwm without leaving your current session. When
`WAYLAND_DISPLAY` is set, wlroots automatically picks the Wayland backend and
sandwm appears as a regular window:

```sh
nix develop -c zig build
./zig-out/bin/sandwm -c examples/init.lua -s odango
```

`-s` starts a command with `WAYLAND_DISPLAY` pointing at the new compositor, so
`odango` (or any other terminal) becomes the first client. You can also start
sandwm alone and launch clients with `Alt+Return`:

```sh
./zig-out/bin/sandwm -c examples/init.lua
```

To force a specific backend, use wlroots' environment variables, for example:

```sh
WLR_BACKENDS=wayland ./zig-out/bin/sandwm
```

### Real hardware

Start sandwm from a free TTY (not from inside another compositor). wlroots then
selects the DRM backend and uses libinput/libseat for input. Make sure your user
can access DRM and input devices (for example via `seatd` or the `video`,
`input` and `render` groups):

```sh
nix develop -c zig build
./zig-out/bin/sandwm -c ~/.config/sandwm/init.lua
```

### Headless smoke test

Useful for CI or for exercising IPC without a display:

```sh
WLR_BACKENDS=headless WLR_RENDERER=pixman \
  ./zig-out/bin/sandwm -c examples/init.lua
```

To exercise the GLES2 renderer (including the Aero Glass shader) and the
built-in layout modes without a display:

```sh
XDG_RUNTIME_DIR=/tmp/sandwm-run WLR_BACKENDS=headless WLR_RENDERER=gles2 \
  LIBGL_ALWAYS_SOFTWARE=1 ./zig-out/bin/sandwm -c examples/aero7.lua &

export SANDWM_SOCKET=/tmp/sandwm-run/sandwm-wayland-0.sock
./zig-out/bin/sandctl layout stage
./zig-out/bin/sandctl layout floating
./zig-out/bin/sandctl layout dwindle
./zig-out/bin/sandctl quit
```

### Default keybindings (`examples/init.lua`)

| Keys | Action |
|------|--------|
| `Alt+Return` | spawn `odango` |
| `Alt+Escape` | quit sandwm |
| `Alt+Q` | close the focused window |
| `Alt+Tab` / `Alt+Shift+Tab` | focus next / previous window |
| `Alt+1..9` | switch workspace |
| `Alt+Shift+1..9` | move focused window to workspace |
| `Alt+Space` | toggle floating |
| `Alt+Shift+Space` | cycle layout (dwindle → stage → floating → custom → dwindle) |
| `Alt+Shift+D` / `Alt+Shift+S` / `Alt+Shift+F` | set dwindle / stage / floating layout |
| `Alt+Shift+M` | set the legacy master-stack layout |
| `Alt+Minus` / `Alt+Equal` | adjust master/stage ratio ∓0.05 |
| `Alt+Comma` / `Alt+Period` | adjust master count ∓1 |
| `Alt+Shift+J` / `Alt+Shift+K` | swap with next / previous tiled window |
| `Alt+Shift+H` | swap focused window with the master slot |
| `Alt+F` | toggle fullscreen for the focused window |
| `Alt+Shift+R` | reload configuration |
| Drag / `xdg_toplevel` move | move a floating window |
| Border / corner drag | eight-way resize a floating window |
| `xdg_toplevel` resize | resize a floating window |

On a real VT, use `Ctrl+Alt+F…` to switch back to another VT if needed.

## Configuration

sandwm looks for `init.lua` in this order:

1. `-c <path>` on the command line,
2. `$XDG_CONFIG_HOME/sandwm/init.lua`,
3. `$HOME/.config/sandwm/init.lua`.

If no file exists, a small built-in default configuration is used. The file is
reloaded automatically when it changes on disk; `SIGUSR1` and
`sandctl reload` also trigger a reload. Reloads are atomic: if the new file has
a syntax error or an invalid value, sandwm logs the error and keeps the
previous configuration and Lua state.

### `sand.layout` and layout modes

Selects the initial layout for every workspace:

```lua
sand.layout = "dwindle"   -- "dwindle", "stage", "floating", "master", or a custom layout
```

Each workspace keeps its own layout. Switch at runtime with
`sand.set_layout("stage")`, cycle with `sand.cycle_layout()`, or use the IPC
equivalent (`sandctl layout stage`). The built-in cycle is
`dwindle` → `stage` → `floating` → registered custom layouts → `dwindle`;
the legacy `master` layout stays available through `sand.set_layout("master")`
but is not part of the cycle.

- `dwindle` — Hyprland-style recursive halving. With a theme that returns zero
  insets for this layout it renders as a plain border.
- `stage` — macOS Stage Manager-style. The focused window fills the central
  stage; every other window is parked in a vertical strip on the left. The
  strip width is `clamp(inner_w * (1 - master_ratio), 180, 360)` (so
  `adjust_master_ratio` tunes the split). Clicking a strip window — or using
  `focus_next` / `focus_prev` — immediately re-arranges, animating the newly
  focused window onto the stage and the old one into the strip.
- `floating` — Windows/KDE-style free placement. Windows are never tiled: each
  keeps its own `floating_geo`. A window placed for the first time gets its
  natural client size (or 65% x 70% of the usable area, clamped to a 120x80
  minimum) and is cascaded by 32 px, wrapping back to the start when it would
  leave the usable area. Clicking a window raises it to the front (scene graph
  and draw order). Switching to `dwindle`/`stage` and back restores the saved
  position and size exactly.
- `master` — legacy master/stack (see the feature list above).

Every layout change invalidates the active workspace's decoration caches,
re-evaluates `sand.decoration.insets`, and re-arranges with animation. Themes
can therefore show an Aero titlebar in `stage`/`floating` and a border-only
frame in `dwindle` and have the switch take effect immediately.

#### Edge and corner resizing

Floating windows (either the whole workspace is in the `floating` layout or the
window was floated with `Alt+Space`) have an 8 px resize band around their
frame; with a decorated theme the left/right/bottom insets are fully grabbable
too. Hovering an edge changes the cursor to the matching
`top_side`/`bottom_side`/`left_side`/`right_side` or
`top_left_corner`/.../`bottom_right_corner` shape. Dragging with the left
button resizes smoothly, clamps to a 120x80 minimum, and stores the result in
`floating_geo`. Decoration caption buttons (close/maximize/minimize) always win
over the resize edge.

### `sand.focus_follows_mouse`

Controls whether moving the pointer into another window automatically transfers
keyboard focus (`false` by default, i.e. focus-follows-click). Can also be set
inside `sand.setup({ focus_follows_mouse = ... })`:

```lua
sand.focus_follows_mouse = false  -- or nil: disabled (focus-follows-click)
sand.focus_follows_mouse = true   -- always focus the hovered window

-- Or a predicate evaluated when the cursor enters a different window:
sand.focus_follows_mouse = function(ctx)
    return ctx.layout == "dwindle"
end
```

The `ctx` table passed to the predicate contains:

- `ctx.layout` — active workspace layout name (e.g. `"dwindle"`, `"stage"`,
  `"floating"`, `"master"` or a custom name),
- `ctx.workspace` — active workspace number (`1..9`),
- `ctx.window` — hovered window table `{ app_id, title, floating, fullscreen }`.

If the callback raises a Lua error, sandwm logs the error and safely falls back
to `false`. While the session is locked, an interactive move/resize is active,
or an exclusive-keyboard layer surface (such as a launcher) is focused, focus is
not changed. Moving the cursor onto the background keeps the current focus.

### `sand.style`

```lua
sand.style = {
    gaps_in = 6,
    gaps_out = 12,
    border_width = 2,
    border_radius = 10,

    -- Solid "#rrggbb" / "#rrggbbaa" or a two-stop gradient:
    background = { "#0f172a", "#1e293b", angle = 135 },
    border_active = { "#89b4fa", "#cba6f7", angle = 45 },
    border_inactive = "#45475a",

    opacity_active = 1.0,
    opacity_inactive = 0.92,

    blur = {
        enabled = true,
        radius = 8.0,
        passes = 2,       -- Dual Kawase down/up passes, 1..6
    },
    shadow = {
        enabled = true,
        range = 20.0,
        offset_x = 0.0,
        offset_y = 6.0,
        color = "#00000070",
    },

    -- Optional custom GLSL ES 1.00 fragment shader for windows:
    -- custom_shader = [[ ... ]],
}
```

Colors accept `#rrggbb` or `#rrggbbaa`. Gradient tables accept either
`{ colors = { c1, c2 }, angle = deg }` or `{ c1, c2, angle = deg }`.

#### `custom_shader`

`sand.style.custom_shader` is a GLSL ES 1.00 fragment shader used for window
surfaces. If compilation or linking fails, sandwm logs the error and falls back
to the built-in rounded-texture shader.

Available uniforms:

| Uniform | Type | Meaning |
|---------|------|---------|
| `u_tex` | `sampler2D` | window texture |
| `u_size` | `vec2` | window size in pixels |
| `u_radius` | `float` | configured corner radius |
| `u_opacity` | `float` | animated opacity |
| `u_has_alpha` | `float` | 1.0 if the client buffer has alpha |
| `u_time` | `float` | seconds since startup |
| `u_focused` | `float` | 1.0 for the focused window |

Varyings: `v_uv`, `v_tex_uv`, `v_local_px`.

```lua
sand.style.custom_shader = [[
    precision mediump float;
    uniform sampler2D u_tex;
    uniform float u_opacity;
    varying vec2 v_tex_uv;
    void main() {
        vec4 c = texture2D(u_tex, v_tex_uv);
        gl_FragColor = c * u_opacity;
    }
]]
```

### `sand.decoration` and `sand.register_shader`

sandwm provides a programmable window decoration API so titlebars, borders,
caption buttons, hover glows, click/double-click actions, and custom GLSL ES
1.00 shaders can all be implemented in Lua. When `enabled` is `false` (the
default), `sand.style` borders are used directly.

#### Windows 7 Aero Glass example (`examples/aero7.lua`)

Run sandwm with the included Windows 7 Aero Glass theme:

```sh
./zig-out/bin/sandwm -c examples/aero7.lua -s odango
```

`examples/aero7.lua` implements frosted backdrop blur, a diagonal glass-sheen
custom GLSL fragment shader (`aero_glass`), double-bevel glass borders, a
draggable titlebar with double-click fullscreen toggle, drop-shadowed title
text, and top-right Windows 7 caption buttons (`—`, `□`, `×`) with hover glows.
Its `insets` callback is layout-aware: `dwindle` is border-only
(`{ 0, 0, 0, 0 }`), while `stage` and `floating` show the Aero titlebar
(`{ top = 28, right = 6, bottom = 6, left = 6 }`). Switch modes with
`Alt+Shift+D` (dwindle), `Alt+Shift+S` (stage), `Alt+Shift+F` (floating), or
cycle with `Alt+Shift+Space`; the frame changes immediately.

#### `sand.register_shader(name, glsl_fragment_src)`

Registers a named GLSL ES 1.00 fragment shader usable via `ui:shader(name, ...)`.
Compile/link errors are logged and the shader is safely skipped without
crashing the compositor.

Available uniforms:

| Uniform | Type | Meaning |
|---------|------|---------|
| `u_size` | `vec2` | quad size in pixels |
| `u_radius` | `float` | `opts.radius` |
| `u_time` | `float` | seconds since startup |
| `u_focused` | `float` | `1.0` if window is focused, `0.0` otherwise |
| `u_params` | `vec4` | `opts.params` (`{ p0, p1, p2, p3 }`) |
| `u_opacity` | `float` | animated window opacity |

Varyings: `v_uv` (`0..1`), `v_local_px` (`0..u_size`).

#### `sand.decoration`

```lua
sand.decoration = {
    enabled = true,
    insets = { top = 30, right = 6, bottom = 6, left = 6 }, -- or function(win) ... end
    draw = function(win, ui)
        -- accumulate draw commands and hit regions
    end,
}
```

- `enabled` (`bool`, default `false`): enables programmable decorations.
- `insets`: `{ top, right, bottom, left }` table or `function(win)` returning
  one. Client windows are sized to `(outer_w - left - right, outer_h - top - bottom)`
  and placed at `(outer_x + left, outer_y + top)`. Fullscreen windows
  automatically use `{ 0, 0, 0, 0 }`.
- `draw(win, ui)`: evaluated only when `(w, h, focused, floating, title, hovered, pressed, config)`
  changes; normal frames render directly from the per-window command cache
  without invoking Lua. Errors in `insets` or `draw` are logged and safely fall
  back to zero insets / empty decorations.

`win` exposes fields `app_id`, `title`, `focused`, `floating`, `fullscreen`,
`workspace`, `id`, and methods `win:close()`, `win:toggle_floating()`,
`win:toggle_fullscreen()`, `win:set_floating(b)`, `win:set_fullscreen(b)`,
`win:set_opacity(a)`.

`ui` exposes fields `ui.w`, `ui.h`, `ui.insets` (`{ top, right, bottom, left }`),
`ui.hovered` (region id or `nil`), `ui.pressed` (region id or `nil`), and methods:

| Method | Options |
|--------|---------|
| `ui:blur(x, y, w, h, opts)` | `radius`, `passes` |
| `ui:rect(x, y, w, h, opts)` | `color` or `gradient`, `radius` |
| `ui:border(x, y, w, h, opts)` | `width`, `radius`, `color` or `gradient` |
| `ui:line(x1, y1, x2, y2, opts)` | `thickness`, `color` |
| `ui:shader(name, x, y, w, h, opts)` | `radius`, `params = { p0, p1, p2, p3 }` |
| `ui:text(str, x, y, opts)` | `max_w`, `color`, `shadow`, `shadow_color`, `scale` |
| `ui:hit(id, x, y, w, h, opts)` | `drag`, `on_click`, `on_double_click` |

Hit regions are tested in reverse registration order (last added has priority).
`drag = true` starts interactive window move (`CursorMode.move`). `on_click`
fires on press-and-release inside the same region; `on_double_click` fires on
repeated clicks within 400 ms.

### `sand.animations`

```lua
sand.animations = {
    enabled = true,
    duration_ms = 220,
    easing = "ease_out_cubic",  -- or a Lua function
}
```

Built-in easings: `linear`, `ease_out_cubic`, `ease_in_out_cubic`,
`ease_out_quad`, `ease_out_expo`, `spring`.

A custom easing receives normalized time `t` in `[0, 1]` and must return a
value in the same range. Errors, NaN and infinity fall back to
`ease_out_cubic`:

```lua
sand.animations = {
    enabled = true,
    duration_ms = 220,
    easing = function(t)
        local inv = 1.0 - t
        return 1.0 - inv * inv * inv
    end,
}
```

Animations apply to tile geometry and focus opacity. When animations are
disabled, windows snap immediately.

### `sand.xwayland`

sandwm is a Wayland-only compositor, but it can manage an
[`xwayland-satellite`](https://github.com/Supreeeme/xwayland-satellite) child
so X11 applications run seamlessly:

```lua
-- shorthand: default binary, automatic free display
sand.xwayland = true

-- full form
sand.xwayland = {
    enabled = true,
    binary = "xwayland-satellite",
    display = ":0",  -- optional; ":0", ":1", ... picked automatically when nil
}
```

- On startup (and on hot reload when the settings change) sandwm starts
  `xwayland-satellite :<n>` and exports `DISPLAY` so every process launched by
  `sand.spawn`, `sand.spawn_once`, `sandctl eval "sand.spawn(...)"`, or `-s`
  inherits it.
- When `display` is omitted the first unused number is chosen by checking
  `/tmp/.X11-unix/X<n>` and `/tmp/.X<n>-lock`.
- A missing binary or a failed spawn only logs a warning; sandwm keeps running
  as a pure Wayland compositor and the previous `DISPLAY` value is restored.
- Disabling Xwayland or changing `binary`/`display` during a reload stops the
  old process (`SIGTERM`, then `SIGKILL` if needed, followed by `wait`) and
  starts the new one, without leaving zombies.
- sandwm itself does not link against libX11 and never requires an X server;
  Xwayland support is entirely optional and external.

### `sand.setenv` and `sand.spawn_once`

```lua
sand.setenv("MOZ_ENABLE_WAYLAND", "0")
sand.setenv("GDK_SCALE", "1")
sand.setenv("SOMETHING", nil)          -- unset

sand.spawn_once("waybar")              -- starts once per compositor session
sand.spawn_once("swaybg -i ~/wall.png")
sand.spawn_once({ "quickshell", "-p", "noctalia" })
```

`setenv` affects processes spawned after the call. `spawn_once` remembers the
command on the compositor side, so re-running `init.lua` during a hot reload
does not restart bars, notification daemons or wallpapers; use `sand.spawn` for
normal launch actions. Invalid variable names (empty or containing `=`) and NUL
values are rejected with a log message.

### `sand.register_layout`

```lua
sand.register_layout("monocle", function(area, windows, opts)
    local rects = {}
    local gap = opts.gaps_out
    for i = 1, #windows do
        rects[i] = {
            x = area.x + gap,
            y = area.y + gap,
            width = area.width - gap * 2,
            height = area.height - gap * 2,
        }
    end
    return rects
end)
```

Arguments:

- `area` — `{ x, y, width, height }` of the output's usable area (exclusive
  zones already removed),
- `windows` — array of `{ app_id, title, floating }`,
- `opts` — `{ gaps_in, gaps_out, master_ratio, master_count }`.

The function must return exactly `#windows` rectangles. A Lua error, wrong
count, or malformed rectangle is logged and the layout engine falls back to
`dwindle`, so a bad layout script can never crash the compositor.

### `sand.bind`

```lua
sand.bind("alt", "Return", function() sand.spawn("odango") end)
sand.bind({ "alt", "shift" }, "q", function() sand.quit() end)
```

- Modifiers: a `+`-separated string (`"alt+shift"`) or a table
  (`{ "alt", "shift" }`). Recognized names: `shift`, `ctrl`/`control`, `alt`/
  `mod1`, `super`/`logo`/`mod4`/`win`/`meta`, `mod2`, `mod3`, `mod5`. An empty
  string or `"none"` means no modifiers.
- Keys: any xkb keysym name accepted by `xkb_keysym_from_name`, e.g. `Return`,
  `Escape`, `Tab`, `h`, `1`, `minus`, `space`.
- Bindings replace earlier bindings with the same modifiers/keysym, so user
  overrides work cleanly.

Available actions inside `sand`:

| Function | Description |
|----------|-------------|
| `sand.quit()` | terminate sandwm |
| `sand.reload()` | reload `init.lua` (safe from inside callbacks) |
| `sand.spawn(cmd)` | spawn a shell command detached |
| `sand.spawn({ "foot", "-a", "sand" })` | spawn an argv vector |
| `sand.spawn_once(cmd)` | spawn only on the first load (not on hot reload) |
| `sand.setenv(key, value)` | set (`nil` clears) an inherited environment variable |
| `sand.focus_next()` / `sand.focus_prev()` | cycle focus |
| `sand.close_focused()` | ask the focused client to close |
| `sand.set_layout(name)` | set the active workspace layout |
| `sand.cycle_layout()` | cycle layouts |
| `sand.workspace(n)` | switch to workspace `1..9` |
| `sand.move_to_workspace(n)` | move the focused window |
| `sand.adjust_master_ratio(delta)` | change master/stage ratio |
| `sand.adjust_master_count(delta)` | change master count |
| `sand.swap_next()` / `sand.swap_prev()` | reorder tiling sequence |
| `sand.swap_master()` | move focused window to the master slot |
| `sand.toggle_floating()` | toggle floating for the focused window |
| `sand.toggle_fullscreen()` | toggle fullscreen for the focused window |
| `sand.get_layout()` | return the active workspace's layout name |
| `sand.get_workspace()` | return the active workspace number (`1..9`) |

### `sand.on`

```lua
sand.on("window_open", function(win)
    if win.app_id == "foot" then
        win:set_opacity(0.95)
    end
end)

sand.on("config_reload", function()
    -- runs after every successful reload
end)
```

Events: `window_open`, `window_close`, `window_focus`, `config_reload`.
Window objects expose `app_id`, `title`, `focused`, `floating`, `fullscreen`,
`workspace`, `id`, `win:close()`, `win:set_opacity(alpha)`,
`win:set_floating(bool)`, `win:set_fullscreen(bool)`,
`win:toggle_floating()` and `win:toggle_fullscreen()`.

Windows are automatically floated on their first map when they have a
transient parent (X11 dialogs) or advertise identical non-zero min/max sizes
(Steam utilities, settings dialogs); they are centered over the parent window
or the active output. `win:set_floating` can override this per window.

Actions such as `sand.spawn`, `sand.workspace`, `sand.get_layout()`, and
`sand.get_workspace()` are also available at the top level of `init.lua`;
configuration globals (`sand.style`, `sand.animations`, `sand.layout`,
`sand.focus_follows_mouse`, `sand.xwayland`, `sand.decoration`, `sand.bind`,
`sand.on`, `sand.register_layout`, `sand.register_shader`) may only be set while the file is loading. Calling them
later raises a Lua error instead of corrupting the live configuration.

## wlr-layer-shell

sandwm creates the `zwlr_layer_shell_v1` global (version 4). Each output has
four layer stacks:

```
background  →  bottom  →  windows  →  top  →  overlay
```

- `background` is typically used by `swaybg`,
- `bottom` by docks or status programs that should sit under windows,
- `top` by bars such as waybar,
- `overlay` by launchers, notification daemons and lock screens.

Each layer surface is configured according to its anchors, margins, desired
size, `exclusive_zone` and layer. Positive exclusive zones shrink the output's
`usable_area` (top/bottom/left/right); tiling then happens inside the remaining
area, so a 30px waybar automatically leaves a 30px strip free. The usable area
is restored when the surface unmaps or is destroyed.

Keyboard focus:

- `KEYBOARD_INTERACTIVITY_EXCLUSIVE` surfaces receive keyboard focus as soon as
  they map (fuzzel and similar launchers).
- `KEYBOARD_INTERACTIVITY_ON_DEMAND` surfaces receive focus when clicked.
- `KEYBOARD_INTERACTIVITY_NONE` surfaces never take keyboard focus.
- When a focused layer surface closes, focus returns to the previously focused
  toplevel (or the workspace's last focused window).

waybar works with its default layer-shell setup (`"layer": "top"`,
`"exclusive": true`); fuzzel uses the `overlay` layer and keyboard
interactivity, so it appears above windows and receives typed input. A minimal
bar with a 30px exclusive zone is exercised in the end-to-end tests: the tiling
area shrinks from `1256x696` to `1256x666` while the bar is mapped and returns
to `1256x696` when it closes.

## IPC and `sandctl`

sandwm listens on a Unix domain socket:

```
$XDG_RUNTIME_DIR/sandwm-<WAYLAND_DISPLAY>.sock
```

It falls back to `/tmp/sandwm-<WAYLAND_DISPLAY>.sock` when
`XDG_RUNTIME_DIR` is unset, too long for a Unix socket path, or not writable.
The chosen path is exported as `SANDWM_SOCKET`, so processes spawned by sandwm
(including `sand.spawn` children and the `-s` command) inherit it. The socket
is created with mode `0600` and removed on a clean exit.

Protocol: send one newline-terminated command; the server answers with one JSON
object and closes the connection.

### `sandctl`

```sh
SANDWM_SOCKET=/run/user/1000/sandwm-wayland-0.sock sandctl workspaces
sandctl --socket /tmp/sandwm-wayland-0.sock layout master
```

Commands:

| Command | Description |
|---------|-------------|
| `reload` | reload `init.lua` with safe rollback |
| `layout <name\|cycle>` | set the active workspace layout (`dwindle`, `stage`, `floating`, `master`, custom) or cycle it |
| `workspace <1-9>` | switch the active workspace |
| `workspaces` | JSON state of all nine workspaces |
| `windows` | JSON list of managed windows |
| `xwayland` | JSON Xwayland state (`enabled`, `running`, `display`, `binary`) |
| `fullscreen` | toggle fullscreen for the focused window |
| `eval <lua_code>` | evaluate Lua in the live VM and return the first result |
| `quit` | answer, then cleanly terminate the compositor |

Examples:

```sh
$ sandctl workspaces
{"ok":true,"active":1,"workspaces":[{"id":1,"active":true,"layout":"dwindle","window_count":0}, ...]}

$ sandctl windows
{"ok":true,"windows":[{"id":1,"app_id":"foot","title":"~","workspace":1,"floating":false,"focused":true}]}

$ sandctl eval "return 1 + 2"
{"ok":true,"result":3}

$ sandctl eval "sand.workspace(3)"
{"ok":true,"result":null}

$ sandctl layout master
{"ok":true,"command":"layout","layout":"master"}

$ sandctl xwayland
{"ok":true,"enabled":true,"running":true,"display":":0","binary":"xwayland-satellite"}

$ sandctl fullscreen
{"ok":true,"command":"fullscreen"}

$ sandctl quit
{"ok":true,"command":"quit"}
```

`sandctl` prints the raw JSON response. It exits `0` when the response has
`"ok": true` and non-zero on connection errors or `"ok": false` (for example
an unknown layout or an invalid workspace).

`eval` runs in the active LuaJIT VM. The first return value is converted to
JSON: `nil` → `null`, booleans and numbers as themselves, strings quoted, and
tables/functions/userdata through Lua's `tostring()`. Lua errors are returned
as `{"ok":false,"error":"..."}` without affecting the running VM. Reloads
requested from inside `eval` are deferred until the call returns.

Any Unix-socket client works too:

```sh
printf 'windows\n' | socat - UNIX-CONNECT:"$SANDWM_SOCKET"
```

The `workspaces` schema is convenient for waybar custom modules:

```json
{
  "ok": true,
  "active": 1,
  "workspaces": [
    { "id": 1, "active": true, "layout": "master", "window_count": 2 }
  ]
}
```

## Supported Wayland Protocols

sandwm implements the core Wayland and wlroots 0.20.2 protocol ecosystem for
desktop shells (QuickShell, Noctalia, Waybar), screen lockers, screenshot tools,
clipboard managers, browsers, and Qt6/GTK4 applications:

### Core & Display / Scaling / Buffers
- `wl_compositor` (v6), `wl_subcompositor` (v1), `wl_shm` (v2), `wl_seat` (v9),
  `wl_output` (v4), `wl_data_device_manager` (v3), `wl_fixes` (v1)
- `xdg_wm_base` (`xdg-shell`, v7) with server-side popup unconstraining
- `zwlr_layer_shell_v1` (v5) including nested `xdg_popup` positioning,
  unconstraining, and popup keyboard grabs
- `zxdg_output_manager_v1` (v3) — output names and logical layout geometry
- `wp_viewporter` (v1) — surface cropping and scaling
- `wp_fractional_scale_manager_v1` (v1) — fractional HiDPI scaling
- `wp_single_pixel_buffer_manager_v1` (v1) — solid-color buffers
- `wp_alpha_modifier_v1` (v1) — per-surface opacity multiplier
- `wp_presentation` (v2) — frame presentation timing feedback (GLES2 & pixman)
- `zwp_linux_dmabuf_v1` (v4) & `wp_linux_drm_syncobj_manager_v1` (v1, when DRM
  timeline sync is supported by renderer and backend)
- `zxdg_decoration_manager_v1` (v1) — responds `server_side` to prevent
  double titlebars
- `wp_cursor_shape_manager_v1` (v2) — theme cursor shape requests
- `zwlr_output_manager_v1` (v4) — `wlr-randr` / `kanshi` output configuration
  (`apply` & `test`)
- `zwlr_output_power_manager_v1` (v1) — DPMS output power control
- `zwlr_gamma_control_manager_v1` (v1) — `wlsunset` / `gammastep` color temperature

### Desktop Shell, Taskbars, Capture & Lock Screen
- `zwlr_foreign_toplevel_manager_v1` (v3) — window list sync, title/app_id/focus
  updates, `request_activate` (with workspace switch) and `request_close`
- `ext_foreign_toplevel_list_v1` (v1) — modern read-only toplevel enumeration
- `ext_workspace_manager_v1` (v1) — bidirectional sync for workspaces `1..9`
- `xdg_activation_v1` (v1) — cross-client surface activation and focus
- `zwlr_screencopy_manager_v1` (v3) — `grim` and shell preview capture
- `ext_image_copy_capture_manager_v1` (v1),
  `ext_output_image_capture_source_manager_v1` (v1), and
  `ext_foreign_toplevel_image_capture_source_manager_v1` (v1)
- `zwlr_export_dmabuf_manager_v1` (v1) — DMA-BUF frame export
- `ext_session_lock_manager_v1` (v1) — `swaylock` / `hyprlock` / Noctalia lock
  screen with isolated input/rendering (GLES2 & pixman) and focus restoration

### Clipboard, Idle, Input & Modern XDG Extensions
- `zwp_primary_selection_device_manager_v1` (v1) — middle-click paste
- `zwlr_data_control_manager_v1` (v2) & `ext_data_control_manager_v1` (v1) —
  `wl-copy` / `wl-paste` / `cliphist`
- `ext_idle_notifier_v1` (v2) & `zwp_idle_inhibit_manager_v1` (v1) — input
  activity notifications and per-surface idle inhibition
- `zwp_relative_pointer_manager_v1` (v1) & `zwp_pointer_constraints_v1` (v1) —
  relative pointer motion, pointer locking with cursor hint, and region
  confinement
- `zwp_pointer_gestures_v1` (v3) — touchpad swipe, pinch and hold gestures
- `zwp_keyboard_shortcuts_inhibit_manager_v1` (v1) — VM/remote-desktop shortcut
  passthrough
- `wp_content_type_manager_v1` (v1), `xdg_wm_dialog_v1` (v1),
  `xdg_system_bell_v1` (v1), `xdg_toplevel_icon_manager_v1` (v1),
  `xdg_toplevel_tag_manager_v1` (v1), `zxdg_exporter_v1`/`v2`,
  `zxdg_importer_v1`/`v2`

## Source layout

```
flake.nix              Nix flake: sandwm package, devShell, NixOS & Home Manager modules
nix/nixos-module.nix   NixOS module (`programs.sandwm`)
nix/hm-module.nix      Home Manager module (`wayland.windowManager.sandwm`)
build.zig              Zig build, protocol generation, sandwm + sandctl + tests
src/c.zig              single @cImport boundary for all C APIs
src/main.zig           CLI (-c, -s, -h), compositor lifetime
src/server.zig         display/backend/renderer/scene/seat, focus policy, arrange()
src/output.zig         output hotplug, modes, scene outputs, frame rendering
src/toplevel.zig       xdg-shell toplevels/popups, hit testing, focus, move/resize
src/layer.zig          wlr-layer-shell surfaces, layers, exclusive zones, focus
src/input.zig          keyboards, pointer cursor, keybindings
src/workspace.zig      nine workspaces: layout state, tiling order, focus restore
src/xwayland.zig       xwayland-satellite lifecycle, display selection, DISPLAY export
src/ipc.zig            Unix socket server, command parsing, JSON dispatch
src/sandctl.zig        sandctl CLI
src/layout/            Rect/WindowInfo types, master/dwindle/stage/floating, Lua dispatch
src/config.zig         config model, style/color parsers, layout & shader registry
src/decoration.zig     programmable decoration model, draw commands, hit regions, cache
src/script/            ScriptEngine abstraction, LuaJIT backend, hot-reload runtime
src/render/            GLES2 renderer, shader sources, built-in 8x16 bitmap font
src/protocols/         Wayland protocol extensions (display, shell, session lock, input)
src/tests.zig          unit tests (config, layouts, animations, layer zones, IPC, protocols)
examples/init.lua      default example configuration
examples/aero7.lua     Windows 7 Aero Glass theme using Lua Decoration API & GLSL shader
```

## Shutdown

`SIGINT`, `SIGTERM`, `Alt+Escape` and `sandctl quit` terminate the Wayland
event loop. The shutdown path disconnects clients, reaps the optional `-s`
child, destroys layer surfaces and the scene, removes the IPC socket, then
destroys the cursor, allocator, renderer, backend and display in wlroots'
required order. `sandctl quit` sends its JSON response before the compositor
exits, so scripts can rely on a successful reply and exit code.
