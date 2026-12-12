{
  description = "sandwm — a lightweight, elegant, highly customizable Wayland tiling compositor";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          # Zig 0.14 is the build toolchain this project targets.
          # wlroots 0.20 is the latest stable release in nixpkgs; its
          # scene-graph API is what this compositor is written against.
          zig = pkgs.zig_0_14;
          wlroots = pkgs.wlroots_0_20;
        in
        {
          default = pkgs.mkShell {
            name = "sandwm";

            packages = [
              zig
              wlroots
              pkgs.wayland
              pkgs.wayland-protocols
              pkgs.wayland-scanner
              pkgs.wlr-protocols
              pkgs.pixman
              pkgs.libxkbcommon
              pkgs.libinput
              pkgs.libdrm
              pkgs.mesa
              pkgs.libGL
              pkgs.luajit
              pkgs.xwayland-satellite
              pkgs.pkg-config
              pkgs.git
            ];

            shellHook = ''
              export SANDWM_DEV_SHELL=1
              echo "sandwm dev shell: zig $(zig version), wlroots $(pkg-config --modversion wlroots-0.20)"
            '';
          };
        }
      );
    };
}
