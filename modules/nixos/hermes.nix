# Hermes agent (NousResearch flake module), runs as a container and talks to Synapse, via `homelab.hermes`.
{
  config,
  inputs,
  lib,
  options,
  ...
}:

let
  cfg = config.homelab.hermes;
  synapsePort = (import ./matrix/ports.nix).synapse;
  inboxMount = "/vault/inbox";
in
{
  imports = [
    inputs.hermes-agent.nixosModules.default
    ./containers.nix # the runtime this module needs; deduplicated if a host imports it too
    ./backup.nix
    ./notes # options only unless homelab.notes.enable; for `inbox`
  ];

  options.homelab.hermes = {
    enable = lib.mkEnableOption "the Hermes agent (container) with its Matrix adapter";
    # The container shares the host network: talk to Synapse's loopback listener directly
    # instead of looping out through Caddy on the tailnet name.
    homeserver = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString synapsePort}";
      description = "Matrix homeserver URL the bot logs in to.";
    };
    allowedUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      example = [ "@alice:host.tailnet-name.ts.net" ];
      description = "Matrix IDs the bot answers.";
    };
    # Must match the token's device (password login with this device_id). A device ID that
    # another client ever used is unusable: clients pin its old keys and never encrypt to ours.
    deviceId = lib.mkOption {
      type = lib.types.str;
      default = "HERMESBOT";
      description = "Matrix device ID of the bot's access token.";
    };
    # Set in Nix because `/sethome` writes to $HERMES_HOME/.env, which activation regenerates.
    homeRoom = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "!roomid:host.tailnet-name.ts.net";
      description = "Room for cron results and cross-platform messages (the user's DM with the bot).";
    };
    model = {
      provider = lib.mkOption {
        type = lib.types.str;
        default = "openrouter";
        description = "LLM provider; its API key comes from environmentFile.";
      };
      name = lib.mkOption {
        type = lib.types.str;
        default = "moonshotai/kimi-k3";
        description = "Default model at the provider.";
      };
    };
    environmentFile = lib.mkOption {
      type = lib.types.path;
      description = "Env file with OPENROUTER_API_KEY and MATRIX_ACCESS_TOKEN (bot @hermes, created manually in Synapse).";
    };
    # Whatever Hermes reads there goes to its LLM provider: the inbox is the only vault folder it sees.
    inbox = lib.mkEnableOption "the notes agent inbox (`homelab.notes.agents.dir`) read-write at ${inboxMount}";
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set environmentFile inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets.hermes-env.file = config.homelab.secrets.dir + "/hermes-secrets.env.age";
        homelab.hermes.environmentFile = lib.mkDefault config.age.secrets.hermes-env.path;
      })
      {
        assertions = [
          {
            assertion = cfg.inbox -> config.homelab.notes.enable && config.homelab.notes.agents.enable;
            message = "homelab.hermes.inbox needs homelab.notes with agents enabled";
          }
        ];

        homelab = {
          containers.enable = true;

          # The container runs as the host's hermes uid, so the inbox's ACL entry for that user applies.
          # Changing the mounts recreates the container (its writable layer is provisioned again).
          notes.agents.writers = lib.mkIf cfg.inbox [ config.services.hermes-agent.user ];

          # Sessions, memory, skills, cron and the bot's Matrix crypto store (its device keys: losing
          # them means a new device and re-verification). Caches are refetched.
          backup =
            let
              dir = config.services.hermes-agent.stateDir;
            in
            {
              paths = [ dir ];
              exclude = [
                "${dir}/home/.cache"
                "${dir}/.hermes/cache"
                "${dir}/.hermes/models_dev_cache.json"
              ];
              sqlite = map (db: "${dir}/.hermes/${db}") [
                "state.db"
                "kanban.db"
                "cron/executions.db"
                "platforms/matrix/store/crypto.db"
              ];
            };
        };

        services.hermes-agent = {
          enable = true;
          addToSystemPackages = true;

          # Writable layer (apt/npm) is provisioned on first start; state lives in /var/lib/hermes.
          container = {
            enable = true;
            backend = "podman";
            # Fully qualified (podman refuses ambiguous short names without a TTY) and pinned by
            # digest: the image docker ran until 2026-11-15.
            image = "docker.io/library/ubuntu:24.04@sha256:4fbb8e6a8395de5a7550b33509421a2bafbc0aab6c06ba2cef9ebffbc7092d90";
            extraVolumes = lib.optional cfg.inbox "${config.homelab.notes.agents.dir}:${inboxMount}:rw";
          };

          settings.model = {
            inherit (cfg.model) provider;
            default = cfg.model.name;
          };

          environmentFiles = [ cfg.environmentFile ];

          environment = {
            MATRIX_HOMESERVER = cfg.homeserver;
            MATRIX_ALLOWED_USERS = lib.concatStringsSep "," cfg.allowedUsers;
            # Element encrypts DMs by default. With E2EE off (the adapter's default) encrypted events
            # are dropped without a log line; "required" also refuses to start if the crypto deps vanish.
            MATRIX_E2EE_MODE = "required";
            MATRIX_DEVICE_ID = cfg.deviceId;
          }
          // lib.optionalAttrs (cfg.homeRoom != null) { MATRIX_HOME_ROOM = cfg.homeRoom; };
        };
      }
    ]
  );
}
