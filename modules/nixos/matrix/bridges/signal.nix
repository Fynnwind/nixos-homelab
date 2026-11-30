# mautrix-signal puppeting bridge, registered with the local Synapse (packaging: see common.nix).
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
  bridge = cfg.bridges.signal;
in
{
  options.homelab.matrix.bridges.signal = common.options "signal" {
    environmentFile = common.envFileOption "signal" "MAUTRIX_SIGNAL_ENCRYPTION_PICKLE_KEY";
  };

  config = lib.mkIf (cfg.enable && bridge.enable) (
    lib.mkMerge [
      (common.envSecret options config "signal")
      (common.backup config "signal")
      (common.encryption {
        name = "signal";
        inherit (bridge) environmentFile;
      })
      {
        services.mautrix-signal = {
          enable = true;
          package = common.goolm pkgs.mautrix-signal;
          registerToSynapse = true;
          settings = common.settings cfg "signal";
        };

        systemd.services.mautrix-signal-registration = common.registrationUnit config "signal";
      }
    ]
  );
}
