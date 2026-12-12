# sandwm

A small, elegant, highly customizable Wayland tiling compositor written in
Zig on top of wlroots. Phase 1 provides the foundation: a Nix development
environment and a working minimal compositor with xdg-shell windows, keyboard
and pointer input, and a wlroots scene graph.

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
WLR_BACKENDS=headless WLR_RENDERER=pixman timeout 3 ./zig-out/bin/sandwm
```

Keybindings:

| Keys | Action |
|------|--------|
| `Alt+Escape` | quit sandwm |
| `Alt+Q` | close the focused window |
| `Alt+Tab` | focus the next window |
| Drag / `xdg_toplevel` move | move a window |
| `xdg_toplevel` resize | resize a window |

## Source layout

```
flake.nix        Nix dev shell (Zig, wlroots, Wayland, LuaJIT, ...)
build.zig        Zig build, wayland-scanner protocol generation, linking
src/c.zig        single @cImport boundary for all C APIs
src/main.zig     CLI (-s, -h), compositor lifetime
src/server.zig   display/backend/renderer/scene/seat, focus policy, shutdown
src/output.zig   output hotplug, modes, scene outputs, frame rendering
src/toplevel.zig xdg-shell toplevels/popups, hit testing, focus, move/resize
src/input.zig    keyboards, pointer cursor, keybindings
```

The module boundaries are intentional. Later phases add:

- **Phase 2**: LuaJIT configuration and hot reload behind a narrow runtime
  interface, so the C/Zig core does not depend on Lua internals.
- **Phase 3**: master-stack / dwindle layouts, Lua custom layouts and
  workspaces. `Server.focusToplevel` / the mapped list are the insertion
  points for layout policy.
- **Phase 4**: custom GLES2 render pass (rounded corners, gradients, borders,
  shadows, blur) and animations, replacing the plain scene-output commit.
- **Phase 5**: wlr-layer-shell and IPC.

## Shutdown

`SIGINT` / `SIGTERM` (and `Alt+Escape`) terminate the Wayland event loop. The
shutdown path disconnects clients, reaps the optional `-s` child, destroys the
scene, cursor, allocator, renderer, backend and display in wlroots' required
order, and exits cleanly.
