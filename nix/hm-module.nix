self:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.wayland.windowManager.sandwm;
  defaultPackage = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
in
{
  options.wayland.windowManager.sandwm = {
    enable = lib.mkEnableOption "sandwm Wayland tiling compositor";

    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = defaultPackage;
      defaultText = lib.literalExpression "inputs.sandwm.packages.\${pkgs.stdenv.hostPlatform.system}.default";
      description = ''
        The sandwm package to install. Set to `null` to use a system-wide
        installation provided by NixOS (`programs.sandwm.enable = true`).
      '';
    };

    configFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path to a Lua configuration file to link to
        `$XDG_CONFIG_HOME/sandwm/init.lua`. Mutually exclusive with
        `extraConfig`. Leave both unset to manage `~/.config/sandwm/init.lua`
        manually.
      '';
    };

    extraConfig = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = ''
        Inline Lua configuration written to
        `$XDG_CONFIG_HOME/sandwm/init.lua`. Mutually exclusive with
        `configFile`.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(cfg.configFile != null && cfg.extraConfig != "");
        message = ''
          wayland.windowManager.sandwm: `configFile` and `extraConfig` cannot both be set.
          Set only one of `configFile` or `extraConfig`, or leave both unset to manage `~/.config/sandwm/init.lua` manually.
        '';
      }
    ];

    home.packages = lib.optional (cfg.package != null) cfg.package;

    xdg.configFile = lib.mkMerge [
      (lib.mkIf (cfg.configFile != null) {
        "sandwm/init.lua".source = cfg.configFile;
      })
      (lib.mkIf (cfg.extraConfig != "") {
        "sandwm/init.lua".text = cfg.extraConfig;
      })
    ];
  };
}
