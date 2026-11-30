# mautrix-whatsapp puppeting bridge, registered with the local Synapse (packaging: see common.nix).
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  common = import ./common.nix { inherit lib; };
  cfg = config.homelab.matrix;
  bridge = cfg.bridges.whatsapp;
in
{
  options.homelab.matrix.bridges.whatsapp = common.options "whatsapp" {
    environmentFile = common.envFileOption "whatsapp" "MAUTRIX_WHATSAPP_ENCRYPTION_PICKLE_KEY";
  };

  config = lib.mkIf (cfg.enable && bridge.enable) (
    lib.mkMerge [
      (common.envSecret options config "whatsapp")
      (common.backup config "whatsapp")
      (common.encryption {
        name = "whatsapp";
        inherit (bridge) environmentFile;
      })
      {
        services.mautrix-whatsapp = {
          enable = true;
          package = common.goolm pkgs.mautrix-whatsapp;
          registerToSynapse = true;
          settings = common.settings cfg "whatsapp";
        };

        systemd.services.mautrix-whatsapp-registration = common.registrationUnit config "whatsapp";
      }
    ]
  );
}
