# Shared parts of the mautrix bridges: per-bridge options, the homeserver/appservice/permissions
# settings block and the registration unit. A plain function (not a module), imported by each bridge.
#
# Packaging route (S04a, 2026-11-16): nixpkgs module + nixpkgs package (policy rule 1), kept current
# by updating the `nixpkgs` input. Signal (and WhatsApp) servers reject bridge versions that fall a
# few months behind (mautrix-signal 26.06 got a 409 on device link once 26.07 added a capability),
# and nixos-26.05 backports each monthly mautrix release, so a stale lock, not the route, was the
# failure. Go bridges are built with goolm, dropping libolm. The Go telegram rewrite is not in nixpkgs
# yet: own package + service mirroring nixpkgs' (S04b, see telegram-package.nix for why not an image).
{ lib }:
let
  ports = import ../ports.nix;
in
{
  options =
    name: extra:
    {
      enable = lib.mkEnableOption "the mautrix-${name} bridge";
      port = lib.mkOption {
        type = lib.types.port;
        default = ports.bridges.${name};
        description = "Loopback port of the ${name} appservice.";
      };
    }
    // extra;

  # Pure-Go olm (goolm) instead of the deprecated, insecure libolm; same pickle format.
  goolm = package: package.override { withGoolm = true; };

  # End-to-bridge encryption for the Go (bridgev2) bridges: Element encrypts new DMs by default, and
  # a bridge without crypto cannot read them. The pickle key encrypts the bridge's crypto store; it
  # comes from the bridge's env file (envsubst in the nixpkgs preStart) and must never change, or
  # that store becomes unreadable. require = false: existing unencrypted rooms keep working.
  encryption =
    { name, environmentFile }:
    {
      services."mautrix-${name}" = {
        inherit environmentFile;
        settings.encryption = {
          allow = true;
          default = true;
          require = false;
          pickle_key = "$MAUTRIX_${lib.toUpper name}_ENCRYPTION_PICKLE_KEY";
        };
      };
    };

  envFileOption =
    name: what:
    lib.mkOption {
      type = lib.types.path;
      description = "Env file of the ${name} bridge with ${what}.";
    };

  # agenix only where it is loaded (hosts, via base); VM tests set environmentFile inline.
  envSecret =
    options: config: name:
    lib.optionalAttrs (options ? age) {
      age.secrets."mautrix-${name}-env".file =
        config.homelab.secrets.dir + "/matrix/mautrix-${name}.env.age";
      homelab.matrix.bridges.${name}.environmentFile =
        lib.mkDefault
          config.age.secrets."mautrix-${name}-env".path;
    };

  # Backup registration (homelab.backup): the data dir (config, registration with the appservice
  # tokens) and the SQLite DB, copied online; both derived from the bridge's database URI.
  backup =
    config: name:
    let
      db = lib.head (
        lib.splitString "?" (
          lib.removePrefix "file:" config.services."mautrix-${name}".settings.database.uri
        )
      );
    in
    {
      homelab.backup = {
        paths = [ (dirOf db) ];
        sqlite = [ db ];
      };
    };

  # The bridge reaches Synapse on loopback; Synapse reaches the bridge on its own loopback port.
  # 127.0.0.1, not localhost: Synapse binds IPv4 only and localhost resolves to ::1 first.
  settings = cfg: name: {
    homeserver = {
      address = "http://127.0.0.1:${toString ports.synapse}";
      inherit (cfg) domain;
    };
    appservice = {
      address = "http://127.0.0.1:${toString cfg.bridges.${name}.port}";
      hostname = "127.0.0.1";
      inherit (cfg.bridges.${name}) port;
      id = name;
    };
    bridge.permissions = lib.genAttrs cfg.admins (_: "admin");
    # warn: at info the bridges log every synced contact's name and phone number to the journal.
    logging.min_level = "warn";
  };

  # Synapse loads every registration file at startup, but the nixpkgs bridge units write theirs in
  # preStart and start after Synapse, so a fresh host fails Synapse once. This oneshot runs the
  # bridge's own (idempotent) preStart as the bridge user before Synapse instead. wantedBy, not
  # requiredBy: a broken bridge must not keep Synapse down once its file exists.
  registrationUnit =
    config: name:
    let
      unit = config.systemd.services."mautrix-${name}";
      registrationFile =
        lib.findFirst (lib.hasSuffix "/${name}-registration.yaml")
          (throw "no ${name} registration in Synapse's app_service_config_files")
          config.services.matrix-synapse.settings.app_service_config_files;
    in
    {
      description = "Generate the mautrix-${name} appservice registration";
      # Only while the file is missing (first boot). Otherwise an activation that restarts both
      # units runs this and the bridge's own preStart concurrently on the same config.yaml
      # (rm/envsubst/yq/mv): seen 2026-11-16, signal's mv lost its .tmp and whatsapp started with
      # empty tokens. `before` cannot prevent it once the bridge's start job is already running.
      unitConfig.ConditionPathExists = "!${registrationFile}";
      wantedBy = [ "matrix-synapse.service" ];
      before = [
        "matrix-synapse.service"
        "mautrix-${name}.service"
      ];
      environment = removeAttrs unit.environment [ "PATH" ]; # PATH comes from this unit's own path
      script = unit.preStart;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      }
      // lib.filterAttrs (
        key: _:
        builtins.elem key [
          "User"
          "Group"
          "EnvironmentFile"
          "StateDirectory"
          "WorkingDirectory"
          "UMask"
        ]
      ) unit.serviceConfig;
    };
}
