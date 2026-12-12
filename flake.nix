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

      mkToolchain =
        pkgs:
        let
          # Zig 0.14 is the build toolchain this project targets.
          # wlroots 0.20 is the latest stable release in nixpkgs; its
          # scene-graph API is what this compositor is written against.
          zig = pkgs.zig_0_14;
          wlroots = pkgs.wlroots_0_20;
        in
        {
          inherit zig wlroots;
          nativeBuildInputs = [
            zig
            pkgs.pkg-config
            pkgs.wayland-scanner
          ];
          buildInputs = [
            wlroots
            pkgs.wayland
            pkgs.wayland-protocols
            pkgs.wlr-protocols
            pkgs.pixman
            pkgs.libxkbcommon
            pkgs.libinput
            pkgs.libdrm
            pkgs.mesa
            pkgs.libGL
            pkgs.luajit
          ];
        };
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          tc = mkToolchain pkgs;
          desktopFile = pkgs.writeText "sandwm.desktop" ''
            [Desktop Entry]
            Name=sandwm
            Comment=Lightweight Wayland tiling compositor with LuaJIT
            Exec=sandwm
            Type=Application
            DesktopNames=sandwm
          '';

          sandwm = pkgs.stdenv.mkDerivation {
            pname = "sandwm";
            version = "0.1.0";

            src = self;

            inherit (tc) nativeBuildInputs buildInputs;

            # zig_0_14's setup hook injects its own configure/build/check/install
            # phases and default `--release=safe` flags; handle them explicitly
            # so ReleaseFast and `$TMPDIR/zig-cache` are always used cleanly.
            dontUseZigConfigure = true;
            dontUseZigBuild = true;
            dontUseZigCheck = true;
            dontUseZigInstall = true;

            buildPhase = ''
              runHook preBuild

              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-cache"
              mkdir -p "$ZIG_GLOBAL_CACHE_DIR"

              zig build -Doptimize=ReleaseFast --prefix "$out"

              runHook postBuild
            '';

            doCheck = true;

            checkPhase = ''
              runHook preCheck

              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-cache"
              zig build test

              runHook postCheck
            '';

            installPhase = ''
              runHook preInstall

              install -Dm644 ${desktopFile} "$out/share/wayland-sessions/sandwm.desktop"
              install -Dm644 examples/init.lua "$out/share/sandwm/examples/init.lua"

              runHook postInstall
            '';

            passthru.providedSessions = [ "sandwm" ];

            meta = {
              description = "Lightweight, elegant, highly customizable Wayland tiling compositor";
              mainProgram = "sandwm";
              platforms = systems;
            };
          };
        in
        {
          default = sandwm;
          inherit sandwm;
        }
      );

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/sandwm";
        };
        sandwm = self.apps.${system}.default;
      });

      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          tc = mkToolchain pkgs;
        in
        {
          default = pkgs.mkShell {
            name = "sandwm";

            packages =
              tc.nativeBuildInputs
              ++ tc.buildInputs
              ++ [
                pkgs.xwayland-satellite
                pkgs.git
              ];

            shellHook = ''
              export SANDWM_DEV_SHELL=1
              echo "sandwm dev shell: zig $(zig version), wlroots $(pkg-config --modversion wlroots-0.20)"
            '';
          };
        }
      );

      nixosModules = {
        default = self.nixosModules.sandwm;
        sandwm = import ./nix/nixos-module.nix self;
      };

      homeManagerModules = {
        default = self.homeManagerModules.sandwm;
        sandwm = import ./nix/hm-module.nix self;
      };
    };
}
