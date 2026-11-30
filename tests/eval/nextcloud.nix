# Eval tests for homelab.nextcloud: no app store and no internet features, nginx on loopback behind
# Caddy with the proxy settings, every unit loopback-only and alerting, its state and database backed
# up with maintenance mode around the dump, and the OIDC client it registers with homelab.identity.
{ self, lib }:

{
  module = {
    imports = [
      self.nixosModules.nextcloud
      self.nixosModules.alerts
    ];
    homelab = {
      ingress = {
        zone = "home.test";
        acme = {
          dnsProvider = "desec";
          environmentFile = "/run/test/acme-dns.env";
        };
      };
      identity = {
        enable = true;
        environmentFile = "/run/test/pocket-id.env";
        apiKeyFile = "/run/test/pocket-id-api.env";
      };
      nextcloud = {
        enable = true;
        adminPassFile = "/run/test/nextcloud-admin";
      };
      backup = {
        enable = true;
        passphraseFile = "/run/test/borg-passphrase";
      };
      alerts = {
        enable = true;
        room = "#alerts:matrix.test";
        environmentFile = "/run/test/alerts.env";
      };
    };
  };

  appliesTo = config: config.homelab.nextcloud.enable or false; # hosts import the module to use it

  tests =
    config:
    let
      cfg = config.homelab.nextcloud;
      nc = config.services.nextcloud;
      inherit (nc) settings;
      units = config.systemd.services;
      vhost = config.homelab.ingress.virtualHosts.cloud;
      nginxSite = config.services.nginx.virtualHosts.${cfg.hostName};
      filtered = [
        "phpfpm-nextcloud"
        "nextcloud-setup"
        "nextcloud-cron"
        "nextcloud-update-db"
        "nextcloud-settings"
        "nginx"
        "redis-nextcloud"
        "nextcloud-maintenance@"
      ];
      dropIns = lib.listToAttrs (
        map (p: lib.nameValuePair (lib.removePrefix "/lib/systemd/system/" p.destination) p.text) (
          lib.filter (p: p ? destination) config.systemd.packages
        )
      );
    in
    {
      testNoAppStoreNoInternet = {
        expr = {
          inherit (nc) appstoreEnable;
          inherit (settings)
            has_internet_connection
            updatechecker
            lookup_server
            connectivity_check_domains
            reference_opengraph
            knowledgebaseenabled
            ;
          autoUpdateApps = nc.autoUpdateApps.enable;
        };
        expected = {
          appstoreEnable = false;
          has_internet_connection = false;
          updatechecker = false;
          lookup_server = "";
          connectivity_check_domains = [ ];
          reference_opengraph = false;
          knowledgebaseenabled = false;
          autoUpdateApps = false;
        };
      };
      testOnlyNixpkgsApps = {
        expr = lib.sort lib.lessThan (lib.attrNames nc.extraApps);
        expected = [
          "calendar"
          "contacts"
          "tasks"
          "user_oidc"
        ];
      };
      testNginxOnLoopbackOnly = {
        expr = map (l: l.addr) nginxSite.listen;
        expected = [ "127.0.0.1" ];
      };
      testOnlyNginxSiteIsNextcloud = {
        expr = lib.attrNames config.services.nginx.virtualHosts;
        expected = [ cfg.hostName ];
      };
      testCaddyProxiesToNginx = {
        expr = vhost.upstream;
        expected = "127.0.0.1:${toString (lib.head nginxSite.listen).port}";
      };
      testProxySettings = {
        expr = {
          inherit (settings) trusted_proxies overwriteprotocol overwritehost;
          inherit (nc) https;
        };
        expected = {
          trusted_proxies = [ "127.0.0.1" ];
          overwriteprotocol = "https";
          overwritehost = vhost.hostName;
          https = true;
        };
      };
      testRedisOnSocketOnly = {
        expr = config.services.redis.servers.nextcloud.port;
        expected = 0;
      };
      testUnitsHaveNoEgress = {
        expr = lib.filter (
          u:
          lib.getAttrs [
            "IPAddressDeny"
            "IPAddressAllow"
            "RestrictNetworkInterfaces"
          ] units.${u}.serviceConfig != {
            IPAddressDeny = "any";
            IPAddressAllow = "localhost";
            RestrictNetworkInterfaces = "lo";
          }
        ) filtered;
        expected = [ ];
      };
      testUnitsAlertOnFailure = {
        expr = dropIns."service.d/10-homelab-alert.conf" or null;
        expected = if config.homelab.alerts.enable then "[Unit]\nOnFailure=alert@%n.service\n" else null;
      };
      testStateBackedUp = {
        expr = {
          home = lib.elem nc.home config.homelab.backup.paths;
          datadir = lib.any (p: lib.hasPrefix p settings.datadirectory) config.homelab.backup.paths;
          database = lib.elem nc.config.dbname config.homelab.postgres.dumps;
        };
        expected = {
          home = true;
          datadir = true;
          database = true;
        };
      };
      testMaintenanceModeAroundTheDump = {
        expr = {
          pre = lib.hasSuffix "start nextcloud-maintenance@on.service" config.homelab.backup.hooks.nextcloud.pre;
          post = lib.hasSuffix "start nextcloud-maintenance@off.service" config.homelab.backup.hooks.nextcloud.post;
          unit = units."nextcloud-maintenance@".serviceConfig.ExecStart;
          # occ runs in its own unit: the backup job keeps no write access to Nextcloud's state.
          writable = lib.filter (lib.hasInfix nc.home) units.borgbackup-job-local.serviceConfig.ReadWritePaths;
        };
        expected = {
          pre = true;
          post = true;
          unit = "${lib.getExe nc.occ} maintenance:mode --%i";
          writable = [ ];
        };
      };
      testDatabaseOnSocket = {
        expr = {
          inherit (nc.config) dbtype dbhost;
          inherit (nc.database) createLocally;
          ordered = lib.elem "postgresql-setup.service" units.nextcloud-setup.after;
        };
        expected = {
          dbtype = "pgsql";
          dbhost = "/run/postgresql";
          createLocally = false;
          ordered = true;
        };
      };
      testAdminPasswordNotInStore = {
        expr = lib.hasPrefix builtins.storeDir (toString nc.config.adminpassFile);
        expected = false;
      };
      # No ImageMagick (user, 2026-11-17). nixpkgs adds the imagick PHP extension exactly when this
      # option is on; the wrapped PHP does not expose its extension list without a build.
      testNoImagemagick = {
        expr = nc.enableImagemagick;
        expected = false;
      };
      testMajorPinned = {
        expr = lib.versions.major nc.package.version;
        expected = "35";
      };
    }
    // lib.optionalAttrs cfg.oidc (
      let
        client = config.homelab.identity.clients.nextcloud;
        settingsUnit = units.nextcloud-settings;
      in
      {
        testOidcClient = {
          expr = {
            inherit (client) redirectUris pkce owner;
            secretOwnerIsTheService = client.owner == nc.config.dbuser;
          };
          expected = {
            redirectUris = [
              "https://${cfg.hostName}/apps/user_oidc/code"
              "https://${cfg.hostName}/index.php/apps/user_oidc/code"
            ];
            pkce = true;
            owner = "nextcloud";
            secretOwnerIsTheService = true;
          };
        };
        # The secret goes to occ as a file path, never as an argument value.
        testProviderSecretByFile = {
          expr = {
            byFile = lib.hasInfix "--clientsecret-file=${client.secretFile}" settingsUnit.script;
            inArgv = lib.hasInfix "--clientsecret=" settingsUnit.script;
          };
          expected = {
            byFile = true;
            inArgv = false;
          };
        };
        # Matched by the stable sub, never onto a local account, and the login page goes to Pocket ID.
        testUsersMatchedBySub = {
          expr = {
            uid = lib.hasInfix "'--unique-uid=0' '--mapping-uid=sub'" settingsUnit.script;
            softAutoProvision = settings.user_oidc.soft_auto_provision;
            defaultLogin = lib.hasInfix "--value=0 user_oidc allow_multiple_user_backends" settingsUnit.script;
          };
          expected = {
            uid = true;
            softAutoProvision = false;
            defaultLogin = true;
          };
        };
        # A regenerated client secret (identity-clients re-run) is pushed into Nextcloud again.
        testSettingsFollowTheClient = {
          expr = lib.all (l: lib.elem "identity-clients.service" settingsUnit.${l}) [
            "after"
            "requires"
            "partOf"
          ];
          expected = true;
        };
        # Server-side discovery and token calls stay on loopback through Caddy.
        testIssuerOnLoopback = {
          expr = {
            hosts = lib.elem config.homelab.ingress.virtualHosts.id.hostName (
              config.networking.hosts."127.0.0.1" or [ ]
            );
            inherit (settings) allow_local_remote_servers;
          };
          expected = {
            hosts = true;
            allow_local_remote_servers = true;
          };
        };
      }
    );
}
