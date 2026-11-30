# Eval tests for homelab.identity: Pocket ID on loopback with no egress and no phone-home features,
# its issuer = its vhost, its database dumped and its state backed up, failures alerted.
{ self, lib }:

{
  module = {
    imports = [
      self.nixosModules.identity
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
        clients = {
          app = {
            redirectUris = [ "https://app.home.test/callback" ];
            owner = "nobody";
          };
          native = {
            redirectUris = [ "https://native.home.test/cb" ];
            public = true;
          };
        };
      };
      alerts = {
        enable = true;
        room = "#alerts:matrix.test";
        environmentFile = "/run/test/alerts.env";
      };
    };
  };

  appliesTo = config: config.homelab.identity.enable or false; # hosts import the module to use it

  tests =
    config:
    let
      identity = config.homelab.identity;
      settings = config.services.pocket-id.settings;
      unit = config.systemd.services.pocket-id;
      vhost = config.homelab.ingress.virtualHosts.id;
      # Drop-in files shipped through systemd.packages, as { <path under lib/systemd/system> = text; }.
      dropIns = lib.listToAttrs (
        map (p: lib.nameValuePair (lib.removePrefix "/lib/systemd/system/" p.destination) p.text) (
          lib.filter (p: p ? destination) config.systemd.packages
        )
      );
    in
    {
      testListenersOnLoopback = {
        expr = {
          inherit (settings) HOST ACTORS_HOST;
        };
        expected = {
          HOST = "127.0.0.1";
          ACTORS_HOST = "127.0.0.1";
        };
      };
      testVhostProxiesToTheListener = {
        expr = vhost.upstream;
        expected = "127.0.0.1:${settings.PORT}";
      };
      testNoEgress = {
        expr = lib.getAttrs [
          "IPAddressDeny"
          "IPAddressAllow"
          "RestrictNetworkInterfaces"
        ] unit.serviceConfig;
        expected = {
          IPAddressDeny = "any";
          IPAddressAllow = "localhost";
          RestrictNetworkInterfaces = "lo";
        };
      };
      testPhoneHomeOff = {
        expr = {
          inherit (settings) ANALYTICS_DISABLED VERSION_CHECK_DISABLED ICON_LIBRARY_URL;
          maxmind = settings ? MAXMIND_LICENSE_KEY;
          otel = lib.any (lib.hasPrefix "OTEL_") (lib.attrNames settings);
        };
        expected = {
          ANALYTICS_DISABLED = true;
          VERSION_CHECK_DISABLED = true;
          ICON_LIBRARY_URL = "disabled";
          maxmind = false;
          otel = false;
        };
      };
      testAppUrlIsTheVhost = {
        expr = [
          settings.APP_URL
          identity.issuer
        ];
        expected = [
          "https://${vhost.hostName}"
          "https://${vhost.hostName}"
        ];
      };
      testHttpsCallbacksOnly = {
        expr = settings.ALLOW_INSECURE_CALLBACK_URLS;
        expected = false;
      };
      testDatabaseOnSocketAndDumped = {
        expr = {
          dumped = lib.elem "pocket-id" config.homelab.postgres.dumps;
          socket = lib.hasSuffix "?host=/run/postgresql" settings.DB_CONNECTION_STRING;
          ordered = lib.elem "postgresql-setup.service" unit.after;
        };
        expected = {
          dumped = true;
          socket = true;
          ordered = true;
        };
      };
      testStateBackedUp = {
        expr = lib.elem config.services.pocket-id.dataDir config.homelab.backup.paths;
        expected = true;
      };
      testUnitAlertsOnFailure = {
        expr = dropIns."service.d/10-homelab-alert.conf" or null;
        expected = if config.homelab.alerts.enable then "[Unit]\nOnFailure=alert@%n.service\n" else null;
      };
      # An interactive login-code failure is on the caller's terminal already; no alert for it.
      testLoginCodeExemptFromAlerts = {
        expr = dropIns."homelab-login-code-.service.d/10-homelab-alert.conf" or null;
        expected = "[Unit]\nOnFailure=\n";
      };
      testSecretsNotInStore = {
        expr = lib.hasPrefix builtins.storeDir (toString config.services.pocket-id.environmentFile);
        expected = false;
      };
    }
    // lib.optionalAttrs (identity.clients != { }) (
      let
        reconciler = config.systemd.services.identity-clients;
      in
      {
        testReconcilerLoopbackOnly = {
          expr = lib.getAttrs [
            "IPAddressDeny"
            "IPAddressAllow"
            "RestrictNetworkInterfaces"
          ] reconciler.serviceConfig;
          expected = {
            IPAddressDeny = "any";
            IPAddressAllow = "localhost";
            RestrictNetworkInterfaces = "lo";
          };
        };
        # Re-runs whenever Pocket ID restarts (a restored database gets its clients back).
        testReconcilerFollowsPocketId = {
          expr = lib.all (l: lib.elem "pocket-id.service" reconciler.${l}) [
            "after"
            "requires"
            "partOf"
          ];
          expected = true;
        };
        testApiKeyNotInStore = {
          expr = map (f: lib.hasPrefix builtins.storeDir (toString f)) [
            reconciler.serviceConfig.EnvironmentFile
            identity.apiKeyFile
          ];
          expected = [
            false
            false
          ];
        };
        testSecretFilesBackedUp = {
          expr = lib.all (
            c:
            c.secretFile == null || lib.any (p: lib.hasPrefix "${p}/" c.secretFile) config.homelab.backup.paths
          ) (lib.attrValues identity.clients);
          expected = true;
        };
      }
    )
    // lib.optionalAttrs (config.homelab.ingress.zone == "home.test") {
      testIssuerUnderTheZone = {
        expr = identity.issuer;
        expected = "https://id.home.test";
      };
      testClientOutputs = {
        expr = {
          inherit (identity.clients.app) id secretFile pkce;
          native = { inherit (identity.clients.native) secretFile pkce; };
        };
        expected = {
          id = "app";
          secretFile = "/var/lib/identity-clients/app/secret";
          pkce = false;
          native = {
            secretFile = null;
            pkce = true;
          };
        };
      };
    };
}
