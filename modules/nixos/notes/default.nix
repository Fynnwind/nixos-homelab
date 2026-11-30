# Notes, via `homelab.notes`: Self-hosted LiveSync's CouchDB at `notes.<zone>` for the user's Obsidian
# vault, plus the agent inbox, a host folder that mirrors one vault folder (`agents.folder`) and nothing else.
# Packaging: nixpkgs CouchDB module + package (policy rule 1; couchdb3 3.5.1 = upstream). The bridge
# (vrtmrz/livesync-bridge) has no releases and is Nix-built from a pinned commit (./bridge-package.nix).
#
# Login: LiveSync speaks only CouchDB's basic auth, so Pocket ID does not apply. The devices log in as
# the vault user (`database`, member of that database only); `admin` is break-glass. Both passwords,
# the E2EE passphrase and the vault's ID key (`sls-id-v1:…`) come from two agenix env files, so
# CouchDB never sees the vault's secrets and the bridge never sees the admin password. Path
# obfuscation uses the E2EE passphrase (as the plugin does). Devices get everything through a Setup
# URI printed by `notes-setup-uri` (root) in the user's terminal; nothing is stored or logged.
#
# CouchDB is declarative: the file CouchDB writes runtime changes to (`local.ini`) is on tmpfs and
# rewritten at each start with the admin password from a systemd credential, so `_config` changes
# made over the API do not survive a restart and no password reaches the store. The server uuid is
# fixed: PouchDB keys replication checkpoints on it.
#
# Agent inbox (`agents.dir`): the bridge decrypts only `agents.folder` into it and writes edits back,
# both ways, continuously. Whatever is there may reach an agent's LLM provider; the rest of the vault
# never touches the disk in plaintext. Access: the bridge owns the folder; agents (`agents.writers`,
# e.g. Hermes in its container, same uid as on the host) get rw through POSIX ACLs (default ACLs, so
# new files inherit them), the history user read-only. Every 5 minutes `notes-history` commits the
# folder into a git repository outside it (`history.git`), which neither agents nor the bridge can
# write, so every edit can be reverted (`notes-inbox-history`, see the Log of S14).
#
# Isolation: CouchDB (and its epmd), the setup oneshot, the bridge and the history timer reach loopback
# only (IPAddressDeny=any); the bridge also runs under Deno's own permissions (net: CouchDB's port).
# Deliberate deviation (S14, coordinator OK): the bridge's syscall filter adds `@pkey` to
# `@system-service`, because V8 calls pkey_alloc and dies with SIGSYS without it; no other unit has it.
# Backup: the CouchDB files (append-only: CouchDB's docs allow a live copy; view indexes are
# rebuildable and excluded, which is what their ordering rule is about) and /var/lib/notes (inbox +
# history). The vault in CouchDB stays ciphertext in the archive.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.notes;
  couchdb = config.services.couchdb;
  port = 5984;
  url = "http://127.0.0.1:${toString port}";
  vhost = config.homelab.ingress.virtualHosts.notes;
  stateDir = "/var/lib/notes";
  agentsDir = "${stateDir}/agents";
  historyDir = "${stateDir}/history.git";
  bridgeUser = "notes-bridge";
  historyUser = "notes-history";
  bridgeRuntime = "/run/notes-bridge";
  bridgeState = "/var/lib/notes-bridge";
  bridge = pkgs.callPackage ./bridge-package.nix { };
  curl = lib.getExe pkgs.curl;
  jq = lib.getExe pkgs.jq;

  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };

  hardening = {
    CapabilityBoundingSet = "";
    LockPersonality = true;
    NoNewPrivileges = true;
    PrivateDevices = true;
    PrivateTmp = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHome = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectSystem = "strict";
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
    ];
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = [ "@system-service" ];
    UMask = "0077";
  };

  # Bash helpers for the env files: `KEY=value` lines, value raw up to the end of the line (no quotes).
  # Secrets go to curl in a config file and to jq through the environment, never as arguments.
  shellLib = ''
    env_value() { # env_value <file> <KEY>
      local line
      while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == "$2="* ]]; then
          printf '%s' "''${line#*=}"
          return 0
        fi
      done <"$1"
      echo "$2 missing in $1" >&2
      return 1
    }
    curl_user() { # curl config line for --config: user = "name:password"
      local v=$1
      v=''${v//\\/\\\\}
      printf 'user = "%s"\n' "''${v//\"/\\\"}"
    }
  '';

  # The vault's chunk and encryption settings ("tweaks") as a vault from the Setup URI has them
  # (commonlib 0.3.1 new-vault defaults, read back from the milestone in vm-notes). Pinned instead of
  # `useRemoteTweaks`: adopting them makes the bridge build a second database client at every start,
  # and a changes listener of the first one then hit its closed database, so the bridge never
  # watched (vm-notes, 1 run in 3). The wrapper compares them with the vault before every start.
  vaultSettings = {
    customChunkSize = 0;
    minimumChunkSize = 20;
    hashAlg = "xxhash64";
    useEden = false;
    maxAgeInEden = 10;
    maxTotalLengthInEden = 1024;
    maxChunksInEden = 10;
    useDynamicIterationCount = false;
    enableChunkSplitterV2 = false;
    chunkSplitterVersion = "v3-rabin-karp";
    E2EEAlgorithm = "v2";
    handleFilenameCaseSensitive = false;
    encryptInternalMetadata = true;
    enableCompression = false;
  };
  # What the vault must say on top: encrypted, paths obfuscated.
  expectedTweaks = pkgs.writeText "notes-vault-tweaks.json" (
    builtins.toJSON (
      vaultSettings
      // {
        encrypt = true;
        usePathObfuscation = true;
      }
    )
  );

  # Vault folder <-> agents.dir. Legacy path identity (the default): what a vault from the Setup URI uses.
  bridgeConfig = pkgs.writeText "livesync-bridge.json" (
    builtins.toJSON {
      peers = [
        {
          type = "storage";
          name = "inbox";
          group = "agents";
          baseDir = "${agentsDir}/";
          scanOfflineChanges = true;
        }
        (
          {
            type = "couchdb";
            name = "vault";
            group = "agents";
            inherit url;
            inherit (cfg) database;
            username = cfg.database;
            baseDir = "${cfg.agents.folder}/";
            useRemoteTweaks = false;
            # filled from the credential at start
            password = "";
            passphrase = "";
            obfuscatePassphrase = "";
            idDerivationKey = "";
          }
          // vaultSettings
        )
      ];
    }
  );

  # The bridge reads the vault's milestone document once, at start: on a vault no device has
  # initialised yet it connects, finds nothing to watch and never looks again (S14 spike). It also
  # needs the sync parameters (the E2EE salt), which a device writes with its first upload, not when
  # it joins; started in between, the bridge fails to decrypt and never watches (vm-notes, 1 run in 3).
  # So it starts once both exist, and only if the vault's settings are the pinned ones (else exit 78:
  # the unit fails and alerts instead of restarting). Waits inside ExecStart: a waiting start job
  # would hold up `nixos-rebuild switch` until the first device appears.
  bridgeWhenVaultExists = pkgs.writeShellScript "notes-bridge-when-vault-exists" ''
    set -euo pipefail
    ${shellLib}
    password=$(env_value "$CREDENTIALS_DIRECTORY/vault" VAULT_PASSWORD)
    get() { # get <_local doc>: the body, or nothing (and false) if it does not exist
      ${curl} -sf --max-time 10 --config <(curl_user "${cfg.database}:$password") \
        "${url}/${cfg.database}/_local/$1"
    }
    waiting=
    until get obsidian_livesync_sync_parameters >/dev/null && milestone=$(get obsydian_livesync_milestone); do
      [[ -n $waiting ]] || echo "vault ${cfg.database} not initialised yet: waiting for the first device to sync"
      waiting=1
      sleep 10
    done
    unset password
    mismatch=$(${jq} -r --slurpfile want ${expectedTweaks} '
      (.tweak_values | .PREFERRED // (to_entries[0].value)) as $t
      | $want[0] | to_entries[] | select($t[.key] != null and $t[.key] != .value)
      | "\(.key): vault \($t[.key]), bridge \(.value)"' <<<"$milestone")
    if [[ -n $mismatch ]]; then
      echo "vault settings differ from the bridge's pinned ones (homelab.notes vaultSettings):" >&2
      echo "$mismatch" >&2
      exit 78
    fi
    exec "$@"
  '';

  bridgeConfigScript = pkgs.writeShellScript "notes-bridge-config" ''
    set -euo pipefail
    ${shellLib}
    vault=$CREDENTIALS_DIRECTORY/vault
    PASSWORD=$(env_value "$vault" VAULT_PASSWORD)
    PASSPHRASE=$(env_value "$vault" LIVESYNC_PASSPHRASE)
    ID_KEY=$(env_value "$vault" LIVESYNC_ID_KEY)
    export PASSWORD PASSPHRASE ID_KEY
    ${jq} '.peers[1] += {password: env.PASSWORD, passphrase: env.PASSPHRASE,
      obfuscatePassphrase: env.PASSPHRASE, idDerivationKey: env.ID_KEY}' \
      ${bridgeConfig} >${bridgeRuntime}/config.json
  '';

  # CouchDB's state that a fresh server lacks: system databases, the vault database, its user (password
  # re-set when the credential changed) and its members. Runs after every CouchDB (re)start.
  setupScript = pkgs.writeShellScript "notes-couchdb-setup" ''
    set -euo pipefail
    ${shellLib}
    admin_cfg=$(mktemp)
    trap 'rm -f "$admin_cfg"' EXIT
    curl_user "admin:$(env_value "$CREDENTIALS_DIRECTORY/admin" COUCHDB_ADMIN_PASSWORD)" >"$admin_cfg"
    VAULT_PASSWORD=$(env_value "$CREDENTIALS_DIRECTORY/vault" VAULT_PASSWORD)
    export VAULT_PASSWORD
    call() { ${curl} -sS --max-time 10 --config "$admin_cfg" -H 'Content-Type: application/json' -o /dev/null -w '%{http_code}' "$@"; }

    for _ in $(seq 60); do
      [[ $(call ${url}/_up) == 200 ]] && break
      sleep 1
    done
    for db in _users _replicator ${cfg.database}; do
      code=$(call -X PUT "${url}/$db")
      [[ $code == 201 || $code == 412 ]] || { echo "create $db: HTTP $code" >&2; exit 1; }
    done

    # Only when the vault user cannot log in: a PUT with the same password would change nothing but its rev.
    if [[ $(${curl} -sS --max-time 10 --config <(curl_user "${cfg.database}:$VAULT_PASSWORD") \
      -o /dev/null -w '%{http_code}' ${url}/_session) != 200 ]]; then
      doc=${url}/_users/org.couchdb.user:${cfg.database}
      rev=$(${curl} -sS --max-time 10 --config "$admin_cfg" "$doc" | ${jq} -r '._rev // empty')
      export REV=$rev
      code=$(${jq} -n '{_id: "org.couchdb.user:${cfg.database}", name: "${cfg.database}", type: "user",
        roles: [], password: env.VAULT_PASSWORD} + (if env.REV != "" then {_rev: env.REV} else {} end)' |
        call -X PUT "$doc" --data @-)
      [[ $code == 201 || $code == 202 ]] || { echo "vault user: HTTP $code" >&2; exit 1; }
      echo "vault user ${cfg.database}: password set"
    fi

    code=$(${jq} -n '{admins: {names: [], roles: ["_admin"]}, members: {names: ["${cfg.database}"], roles: []}}' |
      call -X PUT ${url}/${cfg.database}/_security --data @-)
    [[ $code == 200 ]] || { echo "_security: HTTP $code" >&2; exit 1; }
  '';

  # Root only: the vault secrets in the user's terminal, as a Setup URI for new devices.
  setupUri = pkgs.writeShellApplication {
    name = "notes-setup-uri";
    text = ''
      ${shellLib}
      if [[ $EUID != 0 ]]; then
        echo "run as root: it reads ${cfg.vaultEnvironmentFile}" >&2
        exit 1
      fi
      vault=${cfg.vaultEnvironmentFile}
      LIVESYNC_PASS=$(env_value "$vault" VAULT_PASSWORD)
      LIVESYNC_PASSPHRASE=$(env_value "$vault" LIVESYNC_PASSPHRASE)
      id_recovery_code=$(env_value "$vault" LIVESYNC_ID_KEY)
      export LIVESYNC_PASS LIVESYNC_PASSPHRASE id_recovery_code
      export LIVESYNC_HOST=https://${vhost.hostName} LIVESYNC_USER=${cfg.database} LIVESYNC_DB=${cfg.database}
      export DENO_DIR=/tmp/notes-setup-uri-deno DENO_NO_UPDATE_CHECK=1
      exec ${bridge}/bin/livesync-setup-uri
    '';
  };

  gitEnvironment = {
    GIT_DIR = historyDir;
    GIT_WORK_TREE = agentsDir;
    GIT_CONFIG_NOSYSTEM = "1";
    GIT_CONFIG_GLOBAL = "/dev/null";
    GIT_AUTHOR_NAME = historyUser;
    GIT_AUTHOR_EMAIL = "${historyUser}@localhost";
    GIT_COMMITTER_NAME = historyUser;
    GIT_COMMITTER_EMAIL = "${historyUser}@localhost";
  };

  # Read-only view of the history for the admin: `notes-inbox-history log`, `… show <rev>:<path>`.
  historyCli = pkgs.writeShellApplication {
    name = "notes-inbox-history";
    runtimeInputs = [
      pkgs.git
      pkgs.util-linux
    ];
    text = ''
      ${lib.concatStrings (
        lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}\n") gitEnvironment
      )}
      exec runuser -u ${historyUser} -- git -c safe.directory='*' "$@"
    '';
  };

  # A user-level ACL entry for each name, on the folder and as the default for what is created in it.
  # The bridge needs one too: a file an agent creates is owned by the agent, and `d:u::` is the owner.
  aclFor = perms: user: "u:${user}:${perms},d:u:${user}:${perms}";
  agentsAcl = lib.concatStringsSep "," (
    [
      "d:u::rwx"
      "d:g::---"
      "d:o::---"
      "d:m::rwx"
      (aclFor "r-x" historyUser)
      (aclFor "rwx" bridgeUser)
    ]
    ++ map (aclFor "rwx") cfg.agents.writers
  );
in
{
  imports = [
    # Shared platform modules; a host may import them too (same path, imported once).
    ../ingress.nix
    ../backup.nix
  ];

  options.homelab.notes = {
    enable = lib.mkEnableOption "Self-hosted LiveSync (CouchDB) at notes.<zone> with the agent inbox";
    database = lib.mkOption {
      type = lib.types.str;
      default = "vault";
      description = "CouchDB database of the vault; also the name of its user, which the devices log in as.";
    };
    uuid = lib.mkOption {
      type = lib.types.strMatching "[0-9a-f]{32}";
      default = builtins.substring 0 32 (
        builtins.hashString "sha256" "homelab-notes-${config.networking.hostName}"
      );
      defaultText = lib.literalExpression "a hash of the host name";
      description = "CouchDB server uuid (clients key replication checkpoints on it): keep it when moving hosts.";
    };
    corsOrigins = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "app://obsidian.md"
        "capacitor://localhost"
        "http://localhost"
      ];
      description = "Origins of the Obsidian apps (desktop, iOS/Android, Android's web view).";
    };
    adminEnvironmentFile = lib.mkOption {
      type = lib.types.path;
      description = "Env file with COUCHDB_ADMIN_PASSWORD (agenix `notes-couchdb.env.age` on hosts).";
    };
    vaultEnvironmentFile = lib.mkOption {
      type = lib.types.path;
      description = ''
        Env file with VAULT_PASSWORD, LIVESYNC_PASSPHRASE (E2EE and path obfuscation) and LIVESYNC_ID_KEY
        (`sls-id-v1:<64 hex>`), one `KEY=value` per line without quotes (agenix `notes-vault.env.age`).
      '';
    };
    vaultSettings = lib.mkOption {
      type = lib.types.attrs;
      default = vaultSettings;
      readOnly = true;
      internal = true;
      description = "Vault settings the bridge is pinned to and checks against the vault (tests read them).";
    };
    agents = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "The bridge from `folder` to `dir` and its git history.";
      };
      folder = lib.mkOption {
        type = lib.types.strMatching "[^/].*[^/]";
        default = "Inbox/Agents";
        description = "Vault folder (no leading or trailing slash) mirrored into `dir`; the only one the server decrypts.";
      };
      dir = lib.mkOption {
        type = lib.types.str;
        default = agentsDir;
        readOnly = true;
        description = "Host folder with the agent inbox; agents mount it.";
      };
      writers = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "System users (agents) that may read and write `dir`, through ACLs.";
      };
      historyInterval = lib.mkOption {
        type = lib.types.str;
        default = "*:0/5";
        description = "When `notes-history` commits the inbox (systemd OnCalendar); only if something changed.";
      };
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set the files inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets = {
          notes-couchdb.file = config.homelab.secrets.dir + "/notes-couchdb.env.age";
          notes-vault.file = config.homelab.secrets.dir + "/notes-vault.env.age";
        };
        homelab.notes = {
          adminEnvironmentFile = lib.mkDefault config.age.secrets.notes-couchdb.path;
          vaultEnvironmentFile = lib.mkDefault config.age.secrets.notes-vault.path;
        };
      })
      {
        homelab = {
          ingress = {
            enable = true;
            virtualHosts.notes.upstream = "127.0.0.1:${toString port}";
          };
          backup = {
            paths = [ couchdb.databaseDir ] ++ lib.optional cfg.agents.enable stateDir;
            exclude = [ "${couchdb.viewIndexDir}/.shards" ];
          };
        };

        services.couchdb = {
          enable = true;
          bindAddress = "127.0.0.1";
          inherit port;
          configFile = "/run/couchdb/local.ini";
          # Upstream's VM args plus no scheduler busy-waiting: idle, the BEAM spun one scheduler at
          # ~25 % of a thread on testnixos (63k reductions/s, i.e. no real work).
          argsFile = pkgs.runCommand "couchdb-vm.args" { } ''
            cat ${couchdb.package}/etc/vm.args >$out
            printf '%s\n' '+sbwt none' '+sbwtdcpu none' '+sbwtdio none' >>$out
          '';
          # What LiveSync needs (upstream's utils/couchdb/provision.ts), written once here.
          extraConfig = {
            couchdb = {
              single_node = true;
              max_document_size = 50000000;
              inherit (cfg) uuid;
            };
            chttpd = {
              require_valid_user = true;
              max_http_request_size = 4294967296;
              enable_cors = true;
            };
            chttpd_auth.require_valid_user = true;
            cluster.n = 1; # one node: no request for three replicas per shard
            httpd = {
              "WWW-Authenticate" = ''Basic realm="couchdb"'';
              enable_cors = true;
            };
            cors = {
              origins = lib.concatStringsSep "," cfg.corsOrigins;
              credentials = true;
              headers = "accept, authorization, content-type, origin, referer";
              methods = "GET, PUT, POST, HEAD, DELETE";
              max_age = 3600;
            };
            log = {
              writer = "journald";
              level = "warning";
            };
          };
        };

        environment.systemPackages = [
          setupUri
        ]
        ++ lib.optional cfg.agents.enable historyCli;

        users = {
          users = {
            ${bridgeUser} = {
              description = "LiveSync bridge (vault folder <-> agent inbox)";
              group = bridgeUser;
              isSystemUser = true;
            };
            ${historyUser} = {
              description = "Git history of the agent inbox";
              group = historyUser;
              isSystemUser = true;
            };
          };
          groups = {
            ${bridgeUser} = { };
            ${historyUser} = { };
          };
        };

        systemd = {
          services = {
            couchdb = {
              # epmd (Erlang's port mapper, started by CouchDB) listens on every address unless told.
              environment.ERL_EPMD_ADDRESS = "127.0.0.1";
              # After the module's own preStart (which only touches the file): admin from the credential.
              preStart = lib.mkAfter ''
                ${shellLib}
                password=$(env_value "$CREDENTIALS_DIRECTORY/admin" COUCHDB_ADMIN_PASSWORD)
                (umask 077; printf '[admins]\nadmin = %s\n' "$password" >${couchdb.configFile})
              '';
              serviceConfig =
                loopbackOnly
                // hardening
                // {
                  LoadCredential = "admin:${cfg.adminEnvironmentFile}";
                  RuntimeDirectory = "couchdb"; # local.ini (hashed admin password) goes with the service
                  RuntimeDirectoryMode = "0700";
                  ReadWritePaths = [
                    couchdb.databaseDir
                    couchdb.viewIndexDir
                    couchdb.logFile
                  ];
                  # The Erlang VM maps executable memory for its JIT.
                  MemoryDenyWriteExecute = false;
                };
            };

            notes-couchdb-setup = {
              description = "CouchDB databases and the vault user for LiveSync";
              wantedBy = [ "couchdb.service" ];
              after = [ "couchdb.service" ];
              requires = [ "couchdb.service" ];
              partOf = [ "couchdb.service" ];
              serviceConfig =
                loopbackOnly
                // hardening
                // {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  DynamicUser = true;
                  LoadCredential = [
                    "admin:${cfg.adminEnvironmentFile}"
                    "vault:${cfg.vaultEnvironmentFile}"
                  ];
                  ExecStart = setupScript;
                };
            };

            notes-bridge = lib.mkIf cfg.agents.enable {
              description = "LiveSync bridge: vault folder ${cfg.agents.folder} <-> ${agentsDir}";
              wantedBy = [ "multi-user.target" ];
              after = [ "notes-couchdb-setup.service" ];
              requires = [ "notes-couchdb-setup.service" ];
              environment = {
                HOME = bridgeState;
                DENO_DIR = "${bridgeState}/deno";
                DENO_NO_UPDATE_CHECK = "1";
                LSB_CONFIG = "${bridgeRuntime}/config.json";
                LSB_HEALTH_FILE = "${bridgeRuntime}/health.json";
              };
              serviceConfig =
                loopbackOnly
                // hardening
                // {
                  User = bridgeUser;
                  SyslogIdentifier = "notes-bridge"; # not the wrapper's store name
                  Group = bridgeUser;
                  UMask = "0007"; # the default ACL decides; this only keeps "other" out
                  StateDirectory = "notes-bridge";
                  StateDirectoryMode = "0700";
                  RuntimeDirectory = "notes-bridge";
                  RuntimeDirectoryMode = "0700";
                  LoadCredential = "vault:${cfg.vaultEnvironmentFile}";
                  ExecStartPre = bridgeConfigScript;
                  # No argument holds a space or quote (store paths, fixed dirs): joined as is, readable in tests.
                  ExecStart = lib.concatStringsSep " " [
                    bridgeWhenVaultExists
                    (lib.getExe bridge)
                    "--allow-net=127.0.0.1:${toString port}"
                    "--allow-env"
                    "--allow-read=${
                      lib.concatStringsSep "," [
                        "${bridge}"
                        agentsDir
                        bridgeState
                        bridgeRuntime
                      ]
                    }"
                    "--allow-write=${
                      lib.concatStringsSep "," [
                        agentsDir
                        bridgeState
                        bridgeRuntime
                      ]
                    }"
                  ];
                  ReadWritePaths = [ agentsDir ];
                  Restart = "always";
                  RestartSec = 10;
                  RestartPreventExitStatus = 78; # vault settings differ: fail (and alert), do not loop
                  # V8: a JIT (writable+executable memory) and memory protection keys (pkey_alloc).
                  MemoryDenyWriteExecute = false;
                  SystemCallFilter = [
                    "@system-service"
                    "@pkey"
                  ];
                };
            };

            # Commits the inbox when it changed; no change is a success (alerts fire on real failures).
            notes-history = lib.mkIf cfg.agents.enable {
              description = "Commit the agent inbox to its git history";
              startAt = cfg.agents.historyInterval;
              path = [ pkgs.git ];
              environment = gitEnvironment;
              script = ''
                git() { command git -c safe.directory='*' "$@"; }
                if [[ ! -e $GIT_DIR/HEAD ]]; then
                  git init --quiet --initial-branch=main
                fi
                git add --all
                if git diff --cached --quiet; then
                  exit 0
                fi
                git commit --quiet --message "inbox: $(git diff --cached --name-only | wc -l) file(s) changed" \
                  --message "$(git diff --cached --name-status | head -n 50)"
              '';
              serviceConfig =
                loopbackOnly
                // hardening
                // {
                  Type = "oneshot";
                  User = historyUser;
                  Group = historyUser;
                  PrivateNetwork = true;
                  ReadWritePaths = [ historyDir ];
                };
            };
          };

          tmpfiles.rules = lib.optionals cfg.agents.enable [
            "d ${stateDir} 0711 root root -"
            "d ${agentsDir} 0770 ${bridgeUser} ${bridgeUser} -"
            "A+ ${agentsDir} - - - - ${agentsAcl}"
            "d ${historyDir} 0700 ${historyUser} ${historyUser} -"
          ];
        };
      }
    ]
  );
}
