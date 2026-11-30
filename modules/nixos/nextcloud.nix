# Files, calendars, contacts and tasks, via `homelab.nextcloud`: Nextcloud at `cloud.<zone>`.
# Packaging: nixpkgs module + package (policy rule 1; 35.0.2 vs upstream 35.0.3, one patch release).
# The major is pinned: Nextcloud upgrades one major at a time and nixpkgs asserts on skips, so a bump
# is its own commit, after `just snapshot`. Apps come from the matching nixpkgs set only (no app store).
#
# Web server: the nixpkgs module's own nginx on a loopback port behind `homelab.ingress`; Caddy only
# terminates TLS for the tailnet. nixpkgs maintains the rewrites, `.well-known` redirects, headers and
# php-fpm wiring; Caddy's php_fastcgi straight to the pool would mean rebuilding them by hand (S12 Log).
#
# Platform: the database on `homelab.postgres` (socket, peer auth, dumped), Redis on its Unix socket
# for file locking and the distributed cache, APCu as the local cache. /var/lib/nextcloud (config.php
# with the instance secret, and the data dir) is backed up; maintenance mode is on only while the
# databases are dumped (a `homelab.backup` hook), so after a restore run `occ files:scan --all`.
#
# Isolation: no egress. Settings turn off every outbound feature of 35 (config.sample.php, S12 Log),
# `nextcloud-settings` disables the bundled apps that call out, and every unit is loopback-only
# (IPAddressDeny=any). Server-side OIDC calls go to https://id.<zone>, which resolves to 127.0.0.1 on
# the host (`homelab.ingress`). Nextcloud's HTTP client pins DNS itself (bypassing /etc/hosts) and
# refuses local addresses, the tailnet's 100.64/10 included; `allow_local_remote_servers` lets it use
# the system resolver. The unit filter keeps loopback all it can reach, and its users are the owner.
#
# Login: Pocket ID through `user_oidc`, the default on the login page; users are created on first
# login with the Pocket ID `sub` as their ID (never matched by email, never onto an existing local
# account). The local `admin` (agenix password) is the break-glass login at /login?direct=1.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.nextcloud;
  nextcloud = config.services.nextcloud;
  inherit (nextcloud) home;
  occ = lib.getExe nextcloud.occ;
  port = 8180; # nginx, loopback only
  database = "nextcloud";
  client = config.homelab.identity.clients.nextcloud;
  providerName = "pocket-id";
  systemctl = lib.getExe' config.systemd.package "systemctl";

  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };

  # Every unit of the instance (the nginx unit is shared: any other nginx site is loopback-only too).
  units = [
    "phpfpm-nextcloud"
    "nextcloud-setup"
    "nextcloud-cron"
    "nextcloud-update-db"
    "nextcloud-settings"
    "nginx"
    "redis-nextcloud"
    "nextcloud-maintenance@"
  ];

  # Bundled apps that call out (feeds, weather, update checks, ExApps, federation
  # sync) or need the internet to be of any use. The unit filter would drop their calls anyway; off,
  # they also stop hanging requests and admin warnings.
  disabledApps = [
    "app_api"
    "federation"
    "nextcloud_announcements"
    "support"
    "survey_client"
    "updatenotification"
    "weather_status"
  ];

  # The OIDC provider as `occ user_oidc:provider` stores it (an upsert: re-running is a no-op).
  providerArgs = [
    "--clientid=${client.id}"
    "--clientsecret-file=${client.secretFile}" # read by occ itself: never in argv or the journal
    "--discoveryuri=${config.homelab.identity.issuer}/.well-known/openid-configuration"
    "--postlogouturi=https://${cfg.hostName}/"
    "--scope=openid email profile"
    "--unique-uid=0" # the user ID is the sub itself, not a hash of provider + sub
    "--mapping-uid=sub"
    "--mapping-display-name=name"
    "--mapping-email=email"
    "--check-bearer=0"
    "--send-id-token-hint=1"
  ];

  settingsScript = ''
    enabled=$(${occ} app:list --output=json | jq -r '.enabled | keys[]')
    for app in ${lib.escapeShellArgs disabledApps}; do
      if grep -qx "$app" <<<"$enabled"; then
        ${occ} app:disable "$app"
      fi
    done
  ''
  + lib.optionalString cfg.oidc ''
    ${occ} user_oidc:provider ${providerName} ${lib.escapeShellArgs providerArgs}
    # The only login on the login page: it redirects to Pocket ID (break-glass: /login?direct=1).
    ${occ} config:app:set --type=string --value=0 user_oidc allow_multiple_user_backends
    echo "OIDC provider ${providerName}: ${client.id} at ${config.homelab.identity.issuer}"
  '';
in
{
  imports = [
    # Shared platform modules; a host may import them too (same path, imported once).
    ./postgres.nix
    ./ingress.nix
    ./backup.nix
    ./identity.nix
  ];

  options.homelab.nextcloud = {
    enable = lib.mkEnableOption "Nextcloud (files, calendars, contacts, tasks) at `cloud.<zone>`";
    hostName = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = config.homelab.ingress.virtualHosts.cloud.hostName;
      defaultText = lib.literalExpression "config.homelab.ingress.virtualHosts.cloud.hostName";
      description = "Name clients use (desktop client, CalDAV/CardDAV accounts store it).";
    };
    adminPassFile = lib.mkOption {
      type = lib.types.str;
      description = ''
        Password of the local `admin` (break-glass), read once by `nextcloud-setup` at installation.
        Changing the file later changes nothing; use `nextcloud-occ user:resetpassword admin`.
      '';
    };
    oidc = lib.mkOption {
      type = lib.types.bool;
      default = config.homelab.identity.enable;
      defaultText = lib.literalExpression "config.homelab.identity.enable";
      description = "Log in through `homelab.identity` (Pocket ID), as the default login.";
    };
    workers = lib.mkOption {
      type = lib.types.ints.between 4 64;
      default = 8;
      description = "php-fpm `pm.max_children`: concurrent requests, about 60–100 MB of RAM each under load.";
    };
    phoneRegion = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "DE";
      description = "ISO 3166-1 country code for phone numbers without a country code (contacts).";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set adminPassFile inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets.nextcloud-admin.file = config.homelab.secrets.dir + "/nextcloud-admin.age";
        homelab.nextcloud.adminPassFile = lib.mkDefault config.age.secrets.nextcloud-admin.path;
      })
      {
        assertions = [
          {
            assertion = cfg.oidc -> config.homelab.identity.enable;
            message = "homelab.nextcloud.oidc needs homelab.identity.enable";
          }
        ];

        homelab = {
          postgres = {
            enable = true;
            databases.${database} = { };
          };

          backup = {
            # config/config.php holds the instance ID and secrets a restored database needs.
            paths = [ home ];
            exclude = [ "sh:${home}/data/appdata_*/preview" ]; # thumbnails, regenerated on demand
            # Clients get 503 for the seconds the dumps take; cron skips the run (ExecCondition). occ
            # runs in its own unit: it insists on a writable data dir, which the backup job has not.
            hooks.nextcloud = {
              pre = "${systemctl} start nextcloud-maintenance@on.service";
              post = "${systemctl} start nextcloud-maintenance@off.service";
            };
          };

          ingress = {
            enable = true;
            virtualHosts.cloud.upstream = "127.0.0.1:${toString port}";
          };

          identity.clients.nextcloud = lib.mkIf cfg.oidc {
            displayName = "Nextcloud";
            # With and without the front controller: Nextcloud builds both forms.
            redirectUris = [
              "https://${cfg.hostName}/apps/user_oidc/code"
              "https://${cfg.hostName}/index.php/apps/user_oidc/code"
            ];
            logoutRedirectUris = [ "https://${cfg.hostName}/" ];
            pkce = true; # user_oidc sends it whenever discovery offers S256
            owner = "nextcloud";
          };
        };

        services = {
          nextcloud = {
            enable = true;
            package = pkgs.nextcloud35;
            inherit (cfg) hostName;
            https = true; # HTTPS for generated links and HSTS; TLS itself ends at Caddy
            configureRedis = true;
            # No ImageMagick in PHP (user, 2026-11-17): a large parser of untrusted files for SVG/HEIC
            # thumbnails only; JPEG/PNG previews stay (GD), and photos go to Immich later (stage 2).
            enableImagemagick = false;
            database.createLocally = false; # homelab.postgres creates it
            config = {
              dbtype = "pgsql";
              dbname = database;
              dbuser = "nextcloud";
              dbhost = "/run/postgresql";
              adminuser = "admin";
              adminpassFile = cfg.adminPassFile;
            };
            extraApps = {
              inherit (pkgs.nextcloud35Packages.apps)
                calendar
                contacts
                tasks
                user_oidc
                ;
            };
            appstoreEnable = false;
            poolSettings = {
              pm = "dynamic";
              "pm.max_children" = toString cfg.workers;
              "pm.start_servers" = "2";
              "pm.min_spare_servers" = "1";
              "pm.max_spare_servers" = "3";
              "pm.max_requests" = "500";
            };
            settings = {
              # Behind Caddy on loopback.
              trusted_proxies = [ "127.0.0.1" ];
              overwriteprotocol = "https";
              overwritehost = cfg.hostName;
              "overwrite.cli.url" = "https://${cfg.hostName}";

              # No egress (config.sample.php of 35; appstoreenabled comes from appstoreEnable).
              has_internet_connection = false; # also skips the HIBP password check
              updatechecker = false;
              lookup_server = "";
              connectivity_check_domains = [ ];
              reference_opengraph = false; # link previews
              knowledgebaseenabled = false; # help and docs links
              allow_local_remote_servers = true; # see the header: id.<zone> is 127.0.0.1 here

              maintenance_window_start = 1; # heavy background jobs 01:00-05:00 UTC
              default_phone_region = lib.mkIf (cfg.phoneRegion != null) cfg.phoneRegion;

              # An OIDC login never takes over an account of another backend (the local admin).
              user_oidc.soft_auto_provision = false;
            };
          };

          nginx.virtualHosts.${cfg.hostName}.listen = [
            {
              addr = "127.0.0.1";
              inherit port;
            }
          ];
        };

        systemd.services = lib.mkMerge [
          (lib.genAttrs units (_: {
            serviceConfig = loopbackOnly;
          }))
          {
            # The platform creates the database and role (homelab.postgres).
            nextcloud-setup = {
              after = [ "postgresql-setup.service" ];
              requires = [ "postgresql-setup.service" ];
            };

            # `occ maintenance:mode --on|--off` as the service user (the backup hooks start it).
            "nextcloud-maintenance@" = {
              description = "Nextcloud maintenance mode %i";
              serviceConfig = {
                Type = "oneshot";
                User = "nextcloud";
                Group = "nextcloud";
                ExecStart = "${occ} maintenance:mode --%i";
              };
            };

            # Settings that live in Nextcloud's database, applied after every setup run (Requires=
            # restarts it with nextcloud-setup) and, with OIDC, every reconcile of the client secret.
            nextcloud-settings = {
              description = "Nextcloud settings kept in its database: disabled apps, the OIDC provider";
              wantedBy = [ "multi-user.target" ];
              after = [ "nextcloud-setup.service" ] ++ lib.optional cfg.oidc "identity-clients.service";
              requires = [ "nextcloud-setup.service" ] ++ lib.optional cfg.oidc "identity-clients.service";
              partOf = lib.optional cfg.oidc "identity-clients.service";
              path = [
                pkgs.gnugrep
                pkgs.jq
              ];
              script = settingsScript;
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                User = "nextcloud";
                Group = "nextcloud";
              };
            };
          }
        ];
      }
    ]
  );
}
