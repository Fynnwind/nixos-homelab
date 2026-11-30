# The homelab's forge, via `homelab.forgejo`: Forgejo (LTS) at `git.<zone>`, git over the host's
# OpenSSH on port 22, logins through `homelab.identity` only, push mirrors off the box.
# Packaging: nixpkgs module + package (policy rule 1; forgejo-lts 15.0.11 = upstream's LTS, end of
# life 2027-07-15). The package is pinned here, so the upgrade to the next LTS is a visible change
# with a snapshot first (S13 decision record: the forge must stay replaceable).
#
# Platform: the database on `homelab.postgres` (Unix socket, dumped by the backup), repositories, LFS
# and Forgejo's generated secrets (SECRET_KEY, INTERNAL_TOKEN, JWT keys) in `homelab.backup.paths`,
# the site on `homelab.ingress`.
#
# SSH: clone URLs are `git@git.<zone>:owner/repo.git`, so the service runs as system user `git`
# (OpenSSH logs in that account and `forgejo serv` must own the repositories). sshd asks Forgejo for
# that user's keys (AuthorizedKeysCommand, `Match User git` only); no authorized_keys file is written.
# Postgres maps the OS user to a role of the same name, so the role is `git` and the database
# `forgejo` is created by forgejo-db-init (homelab.postgres creates databases only for same-name roles).
#
# Accounts: only through the OIDC source `pocket-id` (auto-registration, local registration and the
# password form off). Site admins are the members of a Pocket ID group (`adminGroup`), applied at each
# login: Forgejo 15's CLI cannot promote a user. The source is written in Forgejo's preStart, so the
# running server always has it loaded (a source added to a running Forgejo by the CLI is not).
#
# Isolation: loopback only (IPAddressDeny=any). Phone-home off (OFFLINE_MODE, no Gravatar, no update
# checker), no mailer, no federation, no migrations or pull mirrors. One audited egress exception:
# push mirrors over HTTPS through `homelab.egress.proxies.forgejo`, which allows `mirrorHosts` only.
# Server-side OIDC calls reach `id.<zone>` through Caddy on loopback.
#
# Backup consistency: a push during the nightly run can leave a ref newer than the database dump;
# `forgejo doctor check --all --fix` repairs that after a restore.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.forgejo;
  forgejo = config.services.forgejo;
  exe = lib.getExe forgejo.package;
  user = "git";
  database = "forgejo";
  port = 3000;
  proxyPort = 8889;
  vhost = config.homelab.ingress.virtualHosts.git;
  rootUrl = "https://${vhost.hostName}/";
  oidcSource = "pocket-id";
  oidcClient = config.homelab.identity.clients.forgejo;
  discoveryUrl = "${config.homelab.identity.issuer}/.well-known/openid-configuration";
  proxy = config.homelab.egress.proxies.forgejo;
  mirrorsDir = "/var/lib/forgejo-push-mirrors";
  keysCommand = "ssh/forgejo-keys"; # under /etc
  psql = "${config.services.postgresql.package}/bin/psql";
  # Names served on this host: Forgejo's own calls to them (OIDC) stay direct, not via the proxy.
  noProxy = lib.concatStringsSep "," [
    "localhost"
    "127.0.0.1"
    "::1"
    vhost.hostName
    config.homelab.ingress.virtualHosts.id.hostName
  ];

  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };

  # What the Forgejo CLI needs to find its configuration (as the service sets it).
  cliEnvironment = {
    USER = user;
    HOME = forgejo.stateDir;
    FORGEJO_WORK_DIR = forgejo.stateDir;
    FORGEJO_CUSTOM = forgejo.customDir;
  };

  # The OIDC source's settings, except name and secret (same flags for add-oauth and update-oauth).
  oidcArgs = [
    "--provider"
    "openidConnect"
    "--key"
    oidcClient.id
    "--auto-discover-url"
    discoveryUrl
    "--scopes"
    "openid"
    "--scopes"
    "email"
    "--scopes"
    "profile"
    "--scopes"
    "groups"
    "--group-claim-name"
    "groups"
    "--admin-group"
    cfg.adminGroup
    "--skip-local-2fa"
  ];

  # Runs at the end of Forgejo's preStart (as `git`, after `migrate`): create or update the source.
  # The secret is a CLI argument for that one call (Forgejo 15 has no file flag), so it is only made
  # when the settings or the secret changed. Forgejo registers the provider once, at startup, by
  # fetching the discovery document: wait for it (Caddy restarts when tailscale0 appears at boot).
  oidcSourceScript = ''
    for _ in $(seq 60); do
      ${lib.getExe pkgs.curl} -fsS --max-time 2 -o /dev/null ${discoveryUrl} && break
      sleep 1
    done
    secret_file=${oidcClient.secretFile}
    stamp=${forgejo.stateDir}/.homelab-oidc-source
    if [[ ! -r $secret_file ]]; then
      echo "OIDC: $secret_file missing (identity-clients not run yet?): login source left as it is"
    else
      secret=$(<"$secret_file")
      args=(${lib.escapeShellArgs oidcArgs})
      want=$( (printf '%s\n' "''${args[@]}"; printf '%s' "$secret") | sha256sum | cut -d' ' -f1)
      id=$(${exe} admin auth list | while read -r source_id name _; do
        if [[ $name == ${oidcSource} ]]; then echo "$source_id"; fi
      done)
      if [[ -z $id ]]; then
        ${exe} admin auth add-oauth --name ${oidcSource} "''${args[@]}" --secret "$secret"
        echo "OIDC: source ${oidcSource} created"
      elif [[ $(cat "$stamp" 2>/dev/null) != "$want" ]]; then
        ${exe} admin auth update-oauth --id "$id" --name ${oidcSource} "''${args[@]}" --secret "$secret"
        echo "OIDC: source ${oidcSource} updated"
      fi
      echo "$want" >"$stamp"
    fi
  '';

  declaredMirrors = pkgs.writeText "forgejo-push-mirrors.json" (
    builtins.toJSON (
      lib.mapAttrs (_: m: {
        inherit (m)
          url
          username
          tokenVariable
          interval
          syncOnCommit
          ;
      }) cfg.pushMirrors
    )
  );

  # Makes Forgejo's push mirrors match homelab.forgejo.pushMirrors, through its API with a token of
  # each repository's owner (generated by the CLI, kept in the state dir, renewed when rejected).
  reconcileMirrors = pkgs.writeShellApplication {
    name = "forgejo-push-mirrors";
    runtimeInputs = [
      forgejo.package
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      declared=$1
      base=http://127.0.0.1:${toString port}/api/v1
      dir=${mirrorsDir}

      # Tokens go to curl in a config file (private /tmp, umask 077), never as an argument.
      auth=$(mktemp)
      trap 'rm -f "$auth"' EXIT
      use_token() { printf 'header = "Authorization: token %s"\n' "$(<"$dir/tokens/$1")" >"$auth"; }
      call() { # call <method> <api path> [curl args]
        local method=$1 path=$2
        shift 2
        curl -fsS --max-time 30 --config "$auth" -X "$method" -H 'Content-Type: application/json' \
          "$base$path" "$@"
      }
      key() { printf '%s' "$1" | sha256sum | cut -c1-16; } # file name for a mirror URL

      for _ in $(seq 120); do
        curl -fsS --max-time 2 -o /dev/null http://127.0.0.1:${toString port}/api/healthz && break
        sleep 1
      done

      install -d -m 0700 "$dir/tokens" "$dir/mirrors"

      # A working token for the owner, or none (owner not in Forgejo yet).
      owner_token() {
        local owner=$1
        if [[ -s $dir/tokens/$owner ]]; then
          use_token "$owner"
          [[ $(call GET /user | jq -r .login) == "$owner" ]] && return 0
          echo "$owner: stored token rejected, generating a new one"
        fi
        forgejo admin user generate-access-token --username "$owner" --raw \
          --token-name "homelab-push-mirrors-$(date +%s)" --scopes write:repository,read:user \
          >"$dir/tokens/$owner.new" 2>/dev/null || {
          rm -f "$dir/tokens/$owner.new"
          return 1
        }
        mv "$dir/tokens/$owner.new" "$dir/tokens/$owner"
        use_token "$owner"
      }

      for repo in $(jq -r 'keys[]' "$declared"); do
        owner=''${repo%%/*}
        m=$(jq -c --arg r "$repo" '.[$r]' "$declared")
        url=$(jq -r .url <<<"$m")
        if ! owner_token "$owner"; then
          echo "$repo: owner $owner is not a Forgejo user yet: skipped"
          continue
        fi
        if ! call GET "/repos/$repo" -o /dev/null 2>/dev/null; then
          echo "$repo: no such repository yet: skipped"
          continue
        fi
        var=$(jq -r .tokenVariable <<<"$m")
        if [[ -z ''${!var:-} ]]; then
          echo "$repo: \$$var is not set in the mirror environment file: skipped"
          continue
        fi
        state=$dir/mirrors/$repo/$(key "$url")
        want=$( (jq -c . <<<"$m"; printf '%s' "''${!var}") | sha256sum | cut -d' ' -f1)
        present=$(call GET "/repos/$repo/push_mirrors" | jq -c --arg u "$url" '[.[] | select(.remote_address == $u) | .remote_name]')
        if [[ $(jq length <<<"$present") == 1 && -s $state && $(<"$state") == "$want" ]]; then
          echo "$repo -> $url: in place"
          continue
        fi
        # The API cannot change a mirror's credentials: replace it.
        for name in $(jq -r '.[]' <<<"$present"); do
          call DELETE "/repos/$repo/push_mirrors/$name" >/dev/null
        done
        jq -c --arg t "''${!var}" '{remote_address: .url, remote_username: .username, remote_password: $t,
          interval: .interval, sync_on_commit: .syncOnCommit}' <<<"$m" |
          call POST "/repos/$repo/push_mirrors" --data @- >/dev/null
        call POST "/repos/$repo/push_mirrors-sync" >/dev/null
        install -d -m 0700 "$(dirname "$state")"
        echo "$want" >"$state"
        echo "$repo -> $url: created, first push queued"
      done

      # Mirrors this service made that are no longer declared go; mirrors made in the UI stay.
      while IFS= read -r state; do
        repo=''${state#"$dir/mirrors/"}
        repo=''${repo%/*}
        if jq -e --arg r "$repo" 'has($r)' "$declared" >/dev/null; then
          url=$(jq -r --arg r "$repo" '.[$r].url' "$declared")
          [[ $state == "$dir/mirrors/$repo/$(key "$url")" ]] && continue
        fi
        owner=''${repo%%/*}
        if owner_token "$owner" && call GET "/repos/$repo" -o /dev/null 2>/dev/null; then
          call GET "/repos/$repo/push_mirrors" | jq -r '.[] | [.remote_name, .remote_address] | @tsv' |
            while IFS=$'\t' read -r name mirror_url; do
              if [[ $state == "$dir/mirrors/$repo/$(key "$mirror_url")" ]]; then
                call DELETE "/repos/$repo/push_mirrors/$name" >/dev/null
              fi
            done
        fi
        rm -f "$state"
        echo "$repo: a mirror no longer declared was removed"
      done < <(find "$dir/mirrors" -type f)
    '';
  };
in
{
  imports = [
    # Shared platform modules; a host may import them too (same path, imported once).
    ./postgres.nix
    ./ingress.nix
    ./backup.nix
    ./identity.nix
    ./egress.nix
  ];

  options.homelab.forgejo = {
    enable = lib.mkEnableOption "Forgejo, the forge at git.<zone> (git over SSH on port 22, OIDC logins)";
    adminGroup = lib.mkOption {
      type = lib.types.str;
      default = "forgejo-admins";
      description = "Pocket ID group whose members are Forgejo site admins (applied at each login).";
    };
    mirrorHosts = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      default = [ "github.com" ];
      description = ''
        Host names push mirrors may reach (HTTPS through the egress proxy). Also the only hosts a
        mirror may be created for.
      '';
    };
    mirrorEnvironmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Env file with the remote tokens the push mirrors use (`tokenVariable`); agenix
        `forgejo-mirror.env.age` on hosts.
      '';
    };
    pushMirrors = lib.mkOption {
      description = ''
        Push mirrors, keyed by `<owner>/<repo>` in Forgejo (the owner must be a user). Created
        once the user and the repository exist (forgejo-push-mirrors runs at every Forgejo start).
      '';
      default = { };
      example = lib.literalExpression ''
        {
          "alice/nixos-config".url = "https://github.com/alice/nixos-config.git";
        }
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            url = lib.mkOption {
              type = lib.types.str;
              description = "HTTPS URL of the remote repository (its host must be in `mirrorHosts`).";
            };
            username = lib.mkOption {
              type = lib.types.str;
              default = "oauth2";
              description = "Remote user name; GitHub and Forgejo accept any name with a token.";
            };
            tokenVariable = lib.mkOption {
              type = lib.types.str;
              default = "GITHUB_TOKEN";
              description = "Variable in `mirrorEnvironmentFile` that holds the remote token (write access).";
            };
            interval = lib.mkOption {
              type = lib.types.str;
              default = "8h0m0s";
              description = "Periodic push in Go duration syntax (≥ 10m), on top of `syncOnCommit`.";
            };
            syncOnCommit = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Push after every push to the repository.";
            };
          };
        }
      );
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base) and only once the user has created the token.
      (lib.optionalAttrs (options ? age) {
        age.secrets.forgejo-mirror = lib.mkIf (cfg.pushMirrors != { }) {
          file = config.homelab.secrets.dir + "/forgejo-mirror.env.age";
          owner = user;
        };
        homelab.forgejo.mirrorEnvironmentFile = lib.mkIf (cfg.pushMirrors != { }) (
          lib.mkDefault config.age.secrets.forgejo-mirror.path
        );
      })
      {
        assertions = [
          {
            assertion = cfg.pushMirrors != { } -> cfg.mirrorEnvironmentFile != null;
            message = "homelab.forgejo.pushMirrors needs homelab.forgejo.mirrorEnvironmentFile (the remote tokens)";
          }
        ]
        ++ lib.mapAttrsToList (repo: m: {
          assertion =
            builtins.match "[^/]+/[^/]+" repo != null
            && lib.any (h: lib.hasPrefix "https://${h}/" m.url) cfg.mirrorHosts;
          message = "homelab.forgejo.pushMirrors.\"${repo}\": key must be <owner>/<repo> and url an https:// URL on one of mirrorHosts";
        }) cfg.pushMirrors;

        homelab = {
          # The role only: forgejo-db-init creates the database for it (the role is not named `forgejo`).
          postgres = {
            enable = true;
            databases.${database} = {
              owner = user;
              create = false;
            };
          };

          # Repositories, LFS objects, attachments, packages and the generated secrets (which must
          # match the database, dumped via homelab.postgres.dumps).
          backup.paths = [ forgejo.stateDir ];

          ingress = {
            enable = true;
            virtualHosts.git.upstream = "127.0.0.1:${toString port}";
          };

          identity = {
            enable = true;
            clients.forgejo = {
              displayName = "Forgejo";
              redirectUris = [ "${rootUrl}user/oauth2/${oidcSource}/callback" ];
              owner = user;
            };
          };

          egress.proxies.forgejo = {
            port = proxyPort;
            allow = cfg.mirrorHosts;
          };
        };

        services = {
          forgejo = {
            enable = true;
            package = pkgs.forgejo-lts; # pinned on purpose: an LTS upgrade is its own change
            inherit user;
            group = user;
            database = {
              type = "postgres";
              name = database;
              inherit user;
              socket = "/run/postgresql";
              createDatabase = false;
            };
            lfs.enable = true;
            settings = {
              DEFAULT.APP_NAME = "Forgejo";
              server = {
                PROTOCOL = "http";
                HTTP_ADDR = "127.0.0.1";
                HTTP_PORT = port;
                DOMAIN = vhost.hostName;
                ROOT_URL = rootUrl;
                OFFLINE_MODE = true;
                LANDING_PAGE = "login";
                # Host OpenSSH, port 22; sshd asks Forgejo for keys (below), so no key file.
                START_SSH_SERVER = false;
                SSH_DOMAIN = vhost.hostName;
                SSH_PORT = 22;
                SSH_CREATE_AUTHORIZED_KEYS_FILE = false;
              };
              session.COOKIE_SECURE = true;
              service = {
                DISABLE_REGISTRATION = false; # true would also block registration through OIDC
                ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
                SHOW_REGISTRATION_BUTTON = false;
                ENABLE_INTERNAL_SIGNIN = false; # no password form; the CLI stays the way in
                REQUIRE_SIGNIN_VIEW = true;
                DEFAULT_KEEP_EMAIL_PRIVATE = true;
                ENABLE_NOTIFY_MAIL = false;
              };
              oauth2_client = {
                ENABLE_AUTO_REGISTRATION = true;
                USERNAME = "nickname"; # goth fills NickName from preferred_username
                ACCOUNT_LINKING = "auto"; # one provider, no local accounts to take over
                UPDATE_AVATAR = false; # would fetch the picture URL
              };
              mailer.ENABLED = false;
              federation.ENABLED = false;
              picture = {
                DISABLE_GRAVATAR = true;
                ENABLE_FEDERATED_AVATAR = false;
              };
              "cron.update_checker".ENABLED = false;
              # Actions server side only: no runner is registered (its own session, stack plan §4).
              actions.ENABLED = true;
              packages.ENABLED = true;
              repository.DISABLE_MIGRATIONS = true;
              mirror = {
                ENABLED = true;
                DISABLE_NEW_PULL = true;
              };
              # The push-mirror allowlist (checked when a mirror is made and before each push) ...
              migrations = {
                ALLOWED_DOMAINS = lib.concatStringsSep "," cfg.mirrorHosts;
                ALLOW_LOCALNETWORKS = false;
              };
              # ... and the proxy for Forgejo's own HTTP clients (LFS push); git gets HTTPS_PROXY below.
              proxy = {
                PROXY_ENABLED = true;
                PROXY_URL = proxy.url;
                PROXY_HOSTS = lib.concatStringsSep "," cfg.mirrorHosts;
              };
              git.PATH = lib.getExe pkgs.git;
              log.LEVEL = "Warn";
            };
          };

          # Only the `git` account asks Forgejo; every other login keeps the global key files. Keys-only
          # login and the firewall (22 on tailscale0) come from homelab.networking.
          openssh = {
            enable = true;
            extraConfig = lib.mkAfter ''
              Match User ${user}
                AuthorizedKeysFile none
                AuthorizedKeysCommand /etc/${keysCommand} %u %t %k
                AuthorizedKeysCommandUser ${user}
                AllowAgentForwarding no
                AllowTcpForwarding no
                AllowStreamLocalForwarding no
                PermitTTY no
                X11Forwarding no
              Match all
            '';
          };
        };

        # sshd refuses an AuthorizedKeysCommand under /nix/store (group-writable): a copy, not a symlink,
        # owned by root, which execs the store path.
        environment.etc.${keysCommand} = {
          mode = "0555";
          text = ''
            #!${pkgs.runtimeShell}
            exec ${exe} --config ${forgejo.customDir}/conf/app.ini --work-path ${forgejo.stateDir} \
              keys -e ${user} -u "$1" -t "$2" -k "$3"
          '';
        };

        users = {
          users.${user} = {
            description = "Forgejo (git over SSH)";
            home = forgejo.stateDir;
            useDefaultShell = true; # sshd runs Forgejo's forced command through the login shell
            group = user;
            isSystemUser = true;
          };
          groups.${user} = { };
        };

        systemd.services = {
          forgejo-db-init = {
            description = "Create Forgejo's database, owned by the git role";
            wantedBy = [ "forgejo.service" ];
            before = [ "forgejo.service" ];
            # postgresql-setup creates the git role (ensureUsers) the database is owned by.
            after = [ "postgresql-setup.service" ];
            requires = [ "postgresql-setup.service" ];
            serviceConfig = loopbackOnly // {
              Type = "oneshot";
              RemainAfterExit = true;
              User = "postgres";
            };
            script = ''
              if ! ${psql} -tAc "SELECT 1 FROM pg_database WHERE datname = '${database}'" | grep -q 1; then
                ${psql} -c 'CREATE DATABASE "${database}" OWNER "${user}"'
              fi
            '';
          };

          forgejo = {
            after = [
              "forgejo-db-init.service"
              "identity-clients.service"
              "caddy.service"
            ];
            requires = [ "forgejo-db-init.service" ];
            # Not required: git over SSH keeps working while Pocket ID is down.
            wants = [ "identity-clients.service" ];
            preStart = lib.mkAfter oidcSourceScript;
            # git push (mirrors) reads the proxy from the environment; everything on this host stays direct.
            environment = {
              HTTPS_PROXY = proxy.url;
              https_proxy = proxy.url;
              NO_PROXY = noProxy;
              no_proxy = noProxy;
            };
            serviceConfig = loopbackOnly;
          };

          # Runs after every Forgejo (re)start (PartOf) and on every switch that changes a mirror.
          forgejo-push-mirrors = lib.mkIf (cfg.pushMirrors != { }) {
            description = "Forgejo push mirrors as declared in homelab.forgejo.pushMirrors";
            wantedBy = [ "multi-user.target" ];
            after = [ "forgejo.service" ];
            requires = [ "forgejo.service" ];
            partOf = [ "forgejo.service" ];
            environment = cliEnvironment;
            serviceConfig = loopbackOnly // {
              Type = "oneshot";
              RemainAfterExit = true;
              User = user;
              Group = user;
              WorkingDirectory = forgejo.stateDir;
              ExecStart = "${lib.getExe reconcileMirrors} ${declaredMirrors}";
              EnvironmentFile = cfg.mirrorEnvironmentFile;
              StateDirectory = "forgejo-push-mirrors";
              StateDirectoryMode = "0700";
              UMask = "0077";
              CapabilityBoundingSet = "";
              LockPersonality = true;
              NoNewPrivileges = true;
              PrivateDevices = true;
              PrivateTmp = true;
              ProtectHome = true;
              ProtectSystem = "strict";
              ReadWritePaths = [ forgejo.stateDir ];
              RestrictAddressFamilies = [
                "AF_UNIX"
                "AF_INET"
                "AF_INET6"
              ];
              SystemCallArchitectures = "native";
              SystemCallFilter = [ "@system-service" ];
            };
          };
        };
      }
    ]
  );
}
