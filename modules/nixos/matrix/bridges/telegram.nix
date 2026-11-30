# mautrix-telegram puppeting bridge (Go rewrite), registered with the local Synapse. nixpkgs has only the
# legacy Python bridge, so the package and service are our own (telegram-package.nix, telegram-service.nix).
{
  config,
  lib,
  options,
  ...
}:
let
  common = import ./common.nix { inherit lib; };
  cfg = config.homelab.matrix;
  bridge = cfg.bridges.telegram;
in
{
  imports = [ ./telegram-service.nix ];

  options.homelab.matrix.bridges.telegram = common.options "telegram" {
    environmentFile = common.envFileOption "telegram" "MAUTRIX_TELEGRAM_TELEGRAM_API_ID/_API_HASH (Telegram app credentials) and MAUTRIX_TELEGRAM_ENCRYPTION_PICKLE_KEY";
  };

  config = lib.mkIf (cfg.enable && bridge.enable) (
    lib.mkMerge [
      (common.envSecret options config "telegram")
      (common.backup config "telegram")
      (common.encryption {
        name = "telegram";
        inherit (bridge) environmentFile;
      })
      {
        services.mautrix-telegram = {
          enable = true;
          registerToSynapse = true;
          settings = lib.recursiveUpdate (common.settings cfg "telegram") {
            # Variable names kept from the Python bridge's env overrides: the secret stays as it is.
            network = {
              api_id = "$MAUTRIX_TELEGRAM_TELEGRAM_API_ID";
              api_hash = "$MAUTRIX_TELEGRAM_TELEGRAM_API_HASH";
            };
          };
        };

        systemd.services.mautrix-telegram-registration = common.registrationUnit config "telegram";
      }
    ]
  );
}
