# services.mautrix-telegram for the Go rewrite, replacing nixpkgs' module for the legacy Python bridge.
# Mirrors nixpkgs' bridgev2 modules (mautrix-whatsapp/-signal): same options, preStart and hardening, so
# common.nix (encryption, registrationUnit) treats all three bridges alike. Remove together with
# telegram-package.nix once nixpkgs ships the Go bridge (NixOS/nixpkgs#510662).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.mautrix-telegram;
  dataDir = "/var/lib/mautrix-telegram";
  registrationFile = "${dataDir}/telegram-registration.yaml";
  settingsFile = "${dataDir}/config.yaml";
  settingsFormat = pkgs.formats.json { };
  settingsFileUnsubstituted = settingsFormat.generate "mautrix-telegram-config-unsubstituted.json" cfg.settings;
  bin = lib.getExe cfg.package;

  # Same names as the Python bridge used (bot, ghost template, DB file), so its in-place migration keeps
  # the registration namespaces, ghosts and portals.
  defaultConfig = {
    database = {
      type = "sqlite3-fk-wal";
      uri = "file:${dataDir}/mautrix-telegram.db?_txlock=immediate";
    };
    appservice = {
      id = "telegram";
      bot = {
        username = "telegrambot";
        displayname = "Telegram bridge bot";
      };
      username_template = "telegram_{{.}}";
      as_token = "";
      hs_token = "";
    };
    bridge.command_prefix = "!tg";
    encryption.pickle_key = "";
    provisioning.shared_secret = "";
    public_media.signing_key = "";
    direct_media.server_key = "";
    logging = {
      min_level = "info";
      writers = lib.singleton {
        type = "stdout";
        format = "pretty-colored";
        time_format = " ";
      };
    };
  };
in
{
  disabledModules = [ "services/matrix/mautrix-telegram.nix" ];

  options.services.mautrix-telegram = {
    enable = lib.mkEnableOption "mautrix-telegram (Go), a Matrix-Telegram puppeting bridge";
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./telegram-package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./telegram-package.nix { }";
      description = "The Go mautrix-telegram package.";
    };
    settings = lib.mkOption {
      inherit (settingsFormat) type;
      apply = lib.recursiveUpdate defaultConfig;
      default = { };
      description = "config.yaml as Nix; `$VAR`s are substituted from environmentFile.";
    };
    environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Env file whose variables are substituted into the config (secrets).";
    };
    registerToSynapse = lib.mkOption {
      type = lib.types.bool;
      default = config.services.matrix-synapse.enable;
      defaultText = lib.literalExpression "config.services.matrix-synapse.enable";
      description = "Add the registration to Synapse's app_service_config_files.";
    };
  };

  config = lib.mkIf cfg.enable {
    users = {
      users.mautrix-telegram = {
        isSystemUser = true;
        group = "mautrix-telegram";
        home = dataDir;
        description = "Mautrix-Telegram bridge user";
      };
      groups.mautrix-telegram = { };
    };

    services.matrix-synapse = lib.mkIf cfg.registerToSynapse {
      settings.app_service_config_files = [ registrationFile ];
    };

    systemd.services = {
      matrix-synapse = lib.mkIf cfg.registerToSynapse {
        serviceConfig.SupplementaryGroups = [ "mautrix-telegram" ];
      };

      mautrix-telegram = {
        description = "mautrix-telegram, a Matrix-Telegram puppeting bridge";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ] ++ lib.optional cfg.registerToSynapse "matrix-synapse.service";
        after = [ "network-online.target" ] ++ lib.optional cfg.registerToSynapse "matrix-synapse.service";
        path = [
          pkgs.ffmpeg-headless
          pkgs.lottieconverter # animated stickers
        ];

        # As nixpkgs' bridgev2 modules, plus api_id back to a number: envsubst can only fill it in as a
        # string and the Go config wants an int.
        preStart = ''
          test -f '${settingsFile}' && rm -f '${settingsFile}'
          old_umask=$(umask)
          umask 0177
          ${lib.getExe pkgs.envsubst} -o '${settingsFile}' -i '${settingsFileUnsubstituted}'
          umask $old_umask

          if [ ! -f '${registrationFile}' ]; then
            ${bin} --generate-registration --config='${settingsFile}' --registration='${registrationFile}'
          fi
          chmod 640 '${registrationFile}'

          umask 0177
          ${pkgs.yq}/bin/yq -s '.[0].appservice.as_token = .[1].as_token
            | .[0].appservice.hs_token = .[1].hs_token
            | .[0]
            | if .network.api_id | type == "string" then .network.api_id |= tonumber else . end' \
            '${settingsFile}' '${registrationFile}' > '${settingsFile}.tmp'
          mv '${settingsFile}.tmp' '${settingsFile}'
          umask $old_umask
        '';

        serviceConfig = {
          Type = "simple";
          User = "mautrix-telegram";
          Group = "mautrix-telegram";
          EnvironmentFile = cfg.environmentFile;
          StateDirectory = baseNameOf dataDir;
          WorkingDirectory = dataDir;
          ExecStart = "${bin} --config='${settingsFile}' --registration='${registrationFile}'";
          Restart = "on-failure";
          RestartSec = "30s";
          UMask = "0027";
          LockPersonality = true;
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          PrivateUsers = true;
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectSystem = "strict";
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          SystemCallErrorNumber = "EPERM";
          SystemCallFilter = [ "@system-service" ];
        };
        restartTriggers = [ settingsFileUnsubstituted ];
      };
    };
  };
}
