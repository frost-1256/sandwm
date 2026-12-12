# sandwm

A small, elegant, highly customizable Wayland tiling compositor written in
Zig on top of wlroots. Phases 1–3 are implemented: a minimal compositor with
xdg-shell windows, keyboard and pointer input and a wlroots scene graph; a
LuaJIT configuration runtime with safe hot reload; and a tiling engine with
master-stack, dwindle, Lua custom layouts and nine per-workspace layouts.

## Toolchain

| Component | Version |
|-----------|---------|
| Zig       | 0.14.1  |
| wlroots   | 0.20.2  |
| nixpkgs   | `nixos-unstable` (pinned in `flake.lock`) |
| Wayland   | 1.26    |

wlroots 0.20 is the latest stable series in nixpkgs; its C API is used directly
via `@cImport` (with `WLR_USE_UNSTABLE`). Zig 0.14.1 is pinned because it is the
matching stable toolchain in nixpkgs and has the mature `std.Build` API this
project targets.

## Build

```sh
nix develop
zig build
```

The binary is written to `zig-out/bin/sandwm`. The build generates the
`xdg-shell` protocol header and private code with `wayland-scanner` from the
`wayland-protocols` package discovered through pkg-config.

## Run

```sh
# Start on the current Wayland session (nested) or on DRM, depending on env:
./zig-out/bin/sandwm

# Start with a terminal (or any command) as a Wayland client:
./zig-out/bin/sandwm -s foot

# Headless smoke test:
WLR_BACKENDS=headless WLR_RENDERER=pixman timeout 3 ./zig-out/bin/sandwm -c examples/init.lua
```

Keybindings (from `examples/init.lua`):

| Keys | Action |
|------|--------|
| `Alt+Return` | spawn `foot` |
| `Alt+Escape` | quit sandwm |
| `Alt+Q` | close the focused window |
| `Alt+Tab` / `Alt+Shift+Tab` | focus next / previous window |
| `Alt+1..9` | switch workspace |
| `Alt+Shift+1..9` | move focused window to workspace |
| `Alt+Space` | toggle floating |
| `Alt+Shift+Space` | cycle layout (dwindle → master → custom → dwindle) |
| `Alt+Shift+D` / `Alt+Shift+M` | set dwindle / master layout |
| `Alt+Minus` / `Alt+Equal` | adjust master ratio ∓0.05 |
| `Alt+Comma` / `Alt+Period` | adjust master count ∓1 |
| `Alt+Shift+J` / `Alt+Shift+K` | swap with next / previous tiled window |
| `Alt+Shift+H` | swap focused window with the master slot |
| Drag / `xdg_toplevel` move | move a floating window |
| `xdg_toplevel` resize | resize a floating window |

## Layouts and workspaces

Each of the nine workspaces keeps its own layout name, `master_ratio`
(clamped to `0.15..0.85`), `master_count` (minimum 1), tiling order and the
last-focused window used for focus restoration.

Built-in layouts:

- `master` — up to `master_count` master columns take `master_ratio` of the
  width; remaining windows are stacked vertically to the right.
- `dwindle` — recursively halves the remaining area (left/right when
  `width >= height`, otherwise top/bottom).

Custom layouts are registered from Lua and receive `area`, `windows` and
`opts`; they must return one `{ x, y, width, height }` per window. A Lua error
or malformed result is logged and the engine falls back to `dwindle`:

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

`Server.arrange()` recomputes tiles on map/unmap/destroy, output changes,
layout/order/floating/workspace changes and after every successful hot reload,
so `gaps_in`, `gaps_out` and `sand.layout` updates apply immediately. Tiled
windows also receive a `target_geo` rectangle that the Phase 4 animation
engine can interpolate towards.

## Source layout

```
flake.nix        Nix dev shell (Zig, wlroots, Wayland, LuaJIT, ...)
build.zig        Zig build, wayland-scanner protocol generation, linking
src/c.zig        single @cImport boundary for all C APIs
src/main.zig     CLI (-s, -h), compositor lifetime
src/server.zig   display/backend/renderer/scene/seat, focus policy, arrange()
src/output.zig   output hotplug, modes, scene outputs, frame rendering
src/toplevel.zig xdg-shell toplevels/popups, hit testing, focus, move/resize
src/input.zig    keyboards, pointer cursor, keybindings
src/workspace.zig nine workspaces: layout state, tiling order, focus restore
src/layout/types.zig   shared Rect / WindowInfo / Options types
src/layout/engine.zig  built-in + Lua custom layout dispatch and fallback
src/layout/master.zig  master-stack calculator
src/layout/dwindle.zig dwindle calculator
src/config.zig   config model, style parsers, layout registry
src/script/      ScriptEngine abstraction, LuaJIT backend, hot-reload runtime
```

The module boundaries are intentional. Later phases add:

- **Phase 4**: custom GLES2 render pass (rounded corners, gradients, borders,
  shadows, blur) and animations, replacing the plain scene-output commit.
- **Phase 5**: wlr-layer-shell and IPC.

## Shutdown

`SIGINT` / `SIGTERM` (and `Alt+Escape`) terminate the Wayland event loop. The
shutdown path disconnects clients, reaps the optional `-s` child, destroys the
scene, cursor, allocator, renderer, backend and display in wlroots' required
order, and exits cleanly.
