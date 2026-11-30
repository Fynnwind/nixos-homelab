# The homelab's one OIDC provider, via `homelab.identity`: Pocket ID at `id.<zone>`, passkeys only.
# Packaging: nixpkgs module + package (policy rule 1; 2.19.1 vs upstream 2.19.3, two patch releases,
# closed by the monthly nixpkgs update). Named for the concern, so apps register with
# `homelab.identity` whatever provider sits behind it.
#
# Platform: the database on `homelab.postgres` (Unix socket, dumped by S10's backup), uploads in
# `homelab.backup.paths`, the site on `homelab.ingress` with the zone's certificate. The issuer URL is
# the same for browsers and servers: both reach it through Caddy on this host.
#
# Accounts: no self-signup, no SMTP (so no egress); the admin creates users, and a lost passkey is
# recovered with a one-time login code made on the host (`homelab-login-code`, `just login-code`).
#
# Isolation: loopback only (IPAddressDeny=any, like alert@). Outbound features of 2.19, from its
# source (S11 Log): the analytics heartbeat and the GitHub version check are switched off, the icon
# library (jsDelivr) is disabled, GeoLite downloads need a MaxMind key (none set), OpenTelemetry
# exports nothing unless OTEL_* is set; logo/metadata/SCIM/JWKS fetches only follow URLs an admin
# enters, and the unit filter drops them anyway.
#
# Clients (S11 step 0, option A): apps declare `homelab.identity.clients.<name>`; the oneshot
# `identity-clients` makes Pocket ID match through its admin API, authenticated by STATIC_API_KEY
# (agenix, no key made in the UI). Client ID = <name>, so it is the same on every host and after a
# restore. Each confidential client's secret is generated once into
# /var/lib/identity-clients/<name>/secret (backed up next to the database) and pushed to Pocket ID,
# which keeps only a hash and a 4-character prefix: a prefix that no longer matches the file (one
# restored without the other) re-pushes the file. Managed clients carry a marker description; only
# those are deleted when no longer declared. Fixed secrets from agenix (B) would mean one hand-made
# secret per app, clicking them in the admin UI (C) hand work on every host.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.identity;
  pocketId = config.services.pocket-id;
  port = 1411;
  actorsPort = 1414; # the embedded actor runtime's listener (defaults to 0.0.0.0)
  database = "pocket-id";
  vhost = config.homelab.ingress.virtualHosts.id;
  clientsDir = "/var/lib/identity-clients";
  marker = "Managed by NixOS (homelab.identity.clients); edits are overwritten";

  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };

  # What identity-clients reconciles: the API's client fields plus the secret file's owner.
  declared = pkgs.writeText "identity-clients.json" (
    builtins.toJSON (
      lib.mapAttrs (_: c: {
        name = c.displayName;
        description = marker;
        callbackURLs = c.redirectUris;
        logoutCallbackURLs = c.logoutRedirectUris;
        isPublic = c.public;
        pkceEnabled = c.pkce;
        inherit (c) skipConsent owner;
      }) cfg.clients
    )
  );

  reconcile = pkgs.writeShellApplication {
    name = "identity-clients";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      declared=$1
      base=http://127.0.0.1:${toString port}
      dir=${clientsDir}
      marker=${lib.escapeShellArg marker}

      # The key goes to curl in a config file (the unit's private /tmp, umask 077), never as an
      # argument (visible in ps); stdin stays free for request bodies that carry a secret.
      auth=$(mktemp)
      trap 'rm -f "$auth"' EXIT
      printf 'header = "X-API-Key: %s"\n' "$STATIC_API_KEY" >"$auth"
      call() { # call <method> <api path> [curl args]
        local method=$1 path=$2
        shift 2
        curl -fsS -g --max-time 20 --config "$auth" -X "$method" -H 'Content-Type: application/json' \
          "$base/api$path" "$@"
      }

      for _ in $(seq 120); do
        curl -fsS --max-time 2 -o /dev/null "$base/healthz" && break
        sleep 1
      done

      # Every client in Pocket ID, paged (the API caps a page at 100).
      existing=$(
        page=1
        while :; do
          resp=$(call GET "/oidc/clients?pagination[limit]=100&pagination[page]=$page")
          jq -c '.data[] | {id, description}' <<<"$resp"
          (( page < $(jq .pagination.totalPages <<<"$resp") )) || break
          page=$((page + 1))
        done | jq -sc .
      )

      for id in $(jq -r 'keys[]' "$declared"); do
        client=$(jq -c --arg id "$id" '.[$id]' "$declared")
        body=$(jq -c 'del(.owner) + {credentials: {}}' <<<"$client")
        owner=$(jq -r .owner <<<"$client")
        if jq -e --arg id "$id" 'any(.[]; .id == $id)' <<<"$existing" >/dev/null; then
          jq -e --arg id "$id" --arg m "$marker" 'any(.[]; .id == $id and .description == $m)' <<<"$existing" >/dev/null ||
            echo "$id: taking over a client made outside Nix"
          call PUT "/oidc/clients/$id" --data "$body" >/dev/null
          echo "$id: updated"
        else
          call POST /oidc/clients --data "$(jq -c --arg id "$id" '. + {id: $id}' <<<"$body")" >/dev/null
          echo "$id: created"
        fi

        if [[ $(jq -r .isPublic <<<"$client") == true ]]; then
          rm -rf "''${dir:?}/$id"
          continue
        fi

        # The secret: the file is the source; Pocket ID must hold exactly it, active, without expiry.
        file=$dir/$id/secret
        install -d -m 0755 "$dir/$id"
        secrets=$(call GET "/oidc/clients/$id/secrets")
        if [[ -s $file ]] && jq -e --arg p "$(head -c 4 "$file")" \
          'length == 1 and .[0].isActive and .[0].prefix == $p and .[0].expiresAt == null' <<<"$secrets" >/dev/null; then
          echo "$id: secret in place"
        else
          if [[ ! -s $file ]]; then
            (umask 077 && head -c 48 /dev/urandom | base64 -w0 | tr -d '/+=' >"$file")
            echo "$id: secret generated"
          fi
          for secret in $(jq -r '.[].id' <<<"$secrets"); do
            call DELETE "/oidc/clients/$id/secrets/$secret" >/dev/null
          done
          # Body on stdin, so the secret never is an argument. Pocket ID generates its own secret for
          # an empty body, which would lock the app out: check what it stored.
          jq -Rn --rawfile s "$file" '{secret: $s}' |
            call POST "/oidc/clients/$id/secrets" --data @- |
            jq -e --arg p "$(head -c 4 "$file")" '.prefix == $p' >/dev/null
          echo "$id: secret pushed"
        fi
        chown "$owner": "$file"
        chmod 0400 "$file"
      done

      # Only what this service made goes; clients from the admin UI stay.
      for id in $(jq -r --arg m "$marker" '.[] | select(.description == $m) | .id' <<<"$existing"); do
        if ! jq -e --arg id "$id" 'has($id)' "$declared" >/dev/null; then
          call DELETE "/oidc/clients/$id" >/dev/null
          rm -rf "''${dir:?}/$id"
          echo "$id: deleted (no longer declared)"
        fi
      done
    '';
  };
  # The service's user, directory, environment and egress filter, for its CLI.
  cliProperties = [
    "User=${pocketId.user}"
    "Group=${pocketId.group}"
    "WorkingDirectory=${pocketId.dataDir}"
    "PrivateTmp=yes"
  ]
  ++ map (f: "EnvironmentFile=${f}") config.systemd.services.pocket-id.serviceConfig.EnvironmentFile
  ++ lib.mapAttrsToList (k: v: "${k}=${v}") loopbackOnly;

  # A one-time login link (valid 1 h) from Pocket ID's CLI, run as the service with its environment:
  # account recovery without a passkey, and the VM test's login. The link goes to the caller's
  # terminal only (--pipe), not to the journal. Its transient unit is named by a fixed prefix, so the
  # drop-in below can exempt it from alerts: a failure (unknown user) is already on the terminal.
  loginCodeUnit = "homelab-login-code";
  loginCode = pkgs.writeShellApplication {
    name = "homelab-login-code";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
    ];
    text = ''
      user=''${1:?usage: homelab-login-code <username or email>}
      exec systemd-run --quiet --wait --pipe --collect --service-type=exec \
        --unit="${loginCodeUnit}-$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')" \
        ${lib.concatMapStringsSep " " (p: "--property=${lib.escapeShellArg p}") cliProperties} \
        -- ${lib.getExe pocketId.package} one-time-access-token "$user"
    '';
  };
in
{
  imports = [
    # Shared platform modules; a host may import them too (same path, imported once).
    ./postgres.nix
    ./ingress.nix
    ./backup.nix
  ];

  options.homelab.identity = {
    enable = lib.mkEnableOption "Pocket ID, the OIDC provider for every app (passkeys only)";
    issuer = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "https://${vhost.hostName}";
      defaultText = lib.literalExpression ''"https://''${config.homelab.ingress.virtualHosts.id.hostName}"'';
      description = ''
        OIDC issuer URL apps are configured with (discovery at `<issuer>/.well-known/openid-configuration`).
        Passkeys are bound to this name: changing it invalidates every passkey.
      '';
    };
    environmentFile = lib.mkOption {
      type = lib.types.path;
      description = ''
        Env file with ENCRYPTION_KEY, which encrypts the token signing keys in the database (a restored
        database needs the same key).
      '';
    };
    apiKeyFile = lib.mkOption {
      type = lib.types.path;
      description = "Env file with STATIC_API_KEY (≥ 16 characters), the admin API key identity-clients uses.";
    };
    clients = lib.mkOption {
      description = ''
        OIDC clients, keyed by client ID. An app module declares its own and reads back `id` and
        `secretFile` (plus `homelab.identity.issuer`).
      '';
      default = { };
      example = lib.literalExpression ''
        {
          nextcloud = {
            redirectUris = [ "https://cloud.''${zone}/apps/user_oidc/code" ];
            owner = "nextcloud";
          };
        }
      '';
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, config, ... }:
          {
            options = {
              displayName = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Name shown on the consent screen and in the user's app list (≤ 50 characters).";
              };
              redirectUris = lib.mkOption {
                type = lib.types.nonEmptyListOf lib.types.str;
                description = "Allowed callback URLs (HTTPS; `*` wildcards as Pocket ID allows them).";
              };
              logoutRedirectUris = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Allowed post-logout redirect URLs.";
              };
              public = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "A client without a secret (native/SPA): PKCE only.";
              };
              pkce = lib.mkOption {
                type = lib.types.bool;
                default = config.public;
                defaultText = lib.literalExpression "public";
                description = "Require PKCE. Always on for public clients; turn on for apps that send it.";
              };
              skipConsent = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Skip the consent screen: the homelab's own apps, not third parties.";
              };
              owner = lib.mkOption {
                type = lib.types.str;
                default = "root";
                description = "User that can read `secretFile` (the app's service user).";
              };
              id = lib.mkOption {
                type = lib.types.str;
                readOnly = true;
                default = name;
                description = "Client ID in Pocket ID.";
              };
              secretFile = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                readOnly = true;
                default = if config.public then null else "${clientsDir}/${name}/secret";
                defaultText = lib.literalExpression ''if public then null else "${clientsDir}/<name>/secret"'';
                description = ''
                  Client secret, written by identity-clients.service (order the app after it); null
                  for public clients.
                '';
              };
            };
          }
        )
      );
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set both files inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets = {
          pocket-id-env.file = config.homelab.secrets.dir + "/pocket-id.env.age";
          pocket-id-api.file = config.homelab.secrets.dir + "/pocket-id-api.env.age";
        };
        homelab.identity = {
          environmentFile = lib.mkDefault config.age.secrets.pocket-id-env.path;
          apiKeyFile = lib.mkDefault config.age.secrets.pocket-id-api.path;
        };
      })
      {
        assertions = lib.flatten (
          lib.mapAttrsToList (name: c: [
            {
              assertion = builtins.match "[a-zA-Z0-9._-]+" name != null;
              message = "homelab.identity.clients.${name}: a client ID may only hold letters, digits, '.', '_' and '-'";
            }
            {
              assertion = c.public -> c.pkce;
              message = "homelab.identity.clients.${name}: a public client needs pkce = true";
            }
            {
              assertion = lib.stringLength c.displayName <= 50;
              message = "homelab.identity.clients.${name}: displayName is longer than 50 characters";
            }
          ]) cfg.clients
        );

        homelab = {
          postgres = {
            enable = true;
            databases.${database} = { };
          };

          # Uploads (logos, profile pictures) and the client secrets, which must match the database
          # (dumped via homelab.postgres.dumps) after a restore.
          backup.paths = [
            pocketId.dataDir
            clientsDir
          ];

          ingress = {
            enable = true;
            virtualHosts.id.upstream = "127.0.0.1:${toString port}";
          };
        };

        services.pocket-id = {
          enable = true;
          inherit (cfg) environmentFile;
          settings = {
            APP_URL = cfg.issuer;
            TRUST_PROXY = true; # client IPs in the audit log come from Caddy's X-Forwarded-For
            HOST = "127.0.0.1";
            PORT = toString port;
            ACTORS_HOST = "127.0.0.1";
            ACTORS_PORT = toString actorsPort;
            # Peer auth over the socket as the service user: no password anywhere.
            DB_CONNECTION_STRING = "postgres://${pocketId.user}@/${database}?host=/run/postgresql";
            ANALYTICS_DISABLED = true;
            VERSION_CHECK_DISABLED = true;
            ICON_LIBRARY_URL = "disabled";
            # Callback URLs must be HTTPS (every app sits behind the zone's certificate).
            ALLOW_INSECURE_CALLBACK_URLS = false;
          };
        };

        systemd = {
          services = {
            pocket-id = {
              after = [ "postgresql-setup.service" ];
              requires = [ "postgresql-setup.service" ];
              serviceConfig = loopbackOnly // {
                # The admin API key too; the nixpkgs module takes one environmentFile.
                EnvironmentFile = [ cfg.apiKeyFile ];
              };
            };

            # Runs after every Pocket ID (re)start (PartOf) and on every switch that changes a client
            # (the declaration is in ExecStart).
            identity-clients = {
              description = "Pocket ID OIDC clients as declared in homelab.identity.clients";
              wantedBy = [ "multi-user.target" ];
              after = [ "pocket-id.service" ];
              requires = [ "pocket-id.service" ];
              partOf = [ "pocket-id.service" ];
              serviceConfig = loopbackOnly // {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStart = "${lib.getExe reconcile} ${declared}";
                EnvironmentFile = cfg.apiKeyFile;
                StateDirectory = "identity-clients";
                StateDirectoryMode = "0755";
                UMask = "0077";
                # Root only to hand each secret file to its app's user, and to read it back from there.
                CapabilityBoundingSet = [
                  "CAP_CHOWN"
                  "CAP_FOWNER"
                  "CAP_DAC_READ_SEARCH"
                ];
                LockPersonality = true;
                MemoryDenyWriteExecute = true;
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
                  "AF_INET"
                  "AF_INET6"
                ];
                RestrictNamespaces = true;
                RestrictRealtime = true;
                RestrictSUIDSGID = true;
                SystemCallArchitectures = "native";
                SystemCallFilter = [ "@system-service" ];
              };
            };
          };

          # Present before the first client, so the backup always finds the registered path.
          tmpfiles.rules = [ "d ${clientsDir} 0755 root root -" ];

          # homelab.alerts posts every failed service (a top-level service.d drop-in). The same file name
          # in the prefix directory of the login-code units masks it there, and its empty OnFailure=
          # resets the list either way, as for alert@ itself.
          packages = [
            (pkgs.writeTextFile {
              name = "homelab-login-code-no-alert";
              destination = "/lib/systemd/system/${loginCodeUnit}-.service.d/10-homelab-alert.conf";
              text = ''
                [Unit]
                OnFailure=
              '';
            })
          ];
        };

        environment.systemPackages = [ loginCode ];
      }
    ]
  );
}
