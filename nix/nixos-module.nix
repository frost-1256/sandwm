self:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.sandwm;
  defaultPackage = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
in
{
  options.programs.sandwm = {
    enable = lib.mkEnableOption "sandwm Wayland tiling compositor";

    package = lib.mkOption {
      type = lib.types.package;
      default = defaultPackage;
      defaultText = lib.literalExpression "inputs.sandwm.packages.\${pkgs.stdenv.hostPlatform.system}.default";
      description = "The sandwm package to install.";
    };

    xwayland.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to install xwayland-satellite for X11 application support.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages =
      [ cfg.package ] ++ lib.optional cfg.xwayland.enable pkgs.xwayland-satellite;

    services.displayManager.sessionPackages = [ cfg.package ];

    xdg.portal.enable = lib.mkDefault true;
    security.polkit.enable = lib.mkDefault true;
  };
}
