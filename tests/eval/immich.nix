# Eval tests for homelab.immich: loopback listeners behind the vhost, both containers on the host
# network but inside their units' loopback-only filter, never a registry, no phone-home or map, OIDC
# only with the app's callback and a quota, models from the store, originals and the database backed
# up without the regenerable folders, failures alerted.
{ self, lib }:

{
  module = {
    imports = [
      self.nixosModules.immich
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
        environmentFile = "/run/test/pocket-id.env";
        apiKeyFile = "/run/test/pocket-id-api.env";
      };
      immich.enable = true;
      alerts = {
        enable = true;
        room = "#alerts:matrix.test";
        environmentFile = "/run/test/alerts.env";
      };
    };
  };

  appliesTo = config: config.homelab.immich.enable or false; # hosts import the module to use it

  tests =
    config:
    let
      inherit (config.homelab.immich) settings;
      containers = config.virtualisation.oci-containers.containers;
      server = containers.immich-server;
      ml = containers.immich-machine-learning;
      units = config.systemd.services;
      vhost = config.homelab.ingress.virtualHosts.photos;
      client = config.homelab.identity.clients.immich;
      backup = config.homelab.backup;
      loopbackOnly = {
        IPAddressDeny = "any";
        IPAddressAllow = "localhost";
        RestrictNetworkInterfaces = "lo";
      };
      egressFilter = lib.getAttrs [
        "IPAddressDeny"
        "IPAddressAllow"
        "RestrictNetworkInterfaces"
      ];
      dropIns = lib.listToAttrs (
        map (p: lib.nameValuePair (lib.removePrefix "/lib/systemd/system/" p.destination) p.text) (
          lib.filter (p: p ? destination) config.systemd.packages
        )
      );
      # What makes a container safe on the host network (see the module header).
      containerFacts = c: unit: {
        inherit (c) pull ports;
        # Loaded from a store tarball in preStart (once per pinned image), never pulled.
        fromStore = lib.hasInfix "load -i /nix/store/" unit.preStart && c.imageFile == null;
        hostNetwork = lib.elem "--network=host" c.extraOptions;
        # Later flags win: the module's split must come after oci-containers' `--cgroups=enabled`.
        inUnitCgroup = lib.elem "--cgroups=split" c.extraOptions;
        noCaps = lib.elem "--cap-drop=all" c.extraOptions;
        noHealthTimers = lib.elem "--no-healthcheck" c.extraOptions;
        listener = c.environment.IMMICH_HOST;
        notRoot = c.user != null && !(lib.hasPrefix "0:" c.user);
      };
      safeContainer = {
        pull = "never";
        ports = [ ];
        fromStore = true;
        hostNetwork = true;
        inUnitCgroup = true;
        noCaps = true;
        noHealthTimers = true;
        listener = "127.0.0.1";
        notRoot = true;
      };
    in
    {
      testServerContainerIsolated = {
        expr = containerFacts server units.immich-server;
        expected = safeContainer;
      };
      testMlContainerIsolated = {
        expr = containerFacts ml units.immich-machine-learning;
        expected = safeContainer;
      };
      testImagesPinnedToOneVersion = {
        expr = map (c: lib.head (lib.splitString "-" (lib.last (lib.splitString ":" c.image)))) [
          server
          ml
        ];
        expected = [
          "v3.4.1"
          "v3.4.1"
        ];
      };
      testNoEgress = {
        expr = lib.genAttrs [
          "immich-server"
          "immich-machine-learning"
          "redis-immich"
          "immich-db-init"
        ] (u: egressFilter units.${u}.serviceConfig);
        expected = lib.genAttrs [
          "immich-server"
          "immich-machine-learning"
          "redis-immich"
          "immich-db-init"
        ] (_: loopbackOnly);
      };
      testVhostProxiesToTheListener = {
        expr = vhost.upstream;
        expected = "127.0.0.1:${server.environment.IMMICH_PORT}";
      };
      testMlReachedOnLoopback = {
        expr = settings.machineLearning.urls;
        expected = [ "http://127.0.0.1:${ml.environment.IMMICH_PORT}" ];
      };
      testRedisSocketOnly = {
        expr = {
          inherit (config.services.redis.servers.immich) port;
          socket = server.environment.REDIS_SOCKET == config.services.redis.servers.immich.unixSocket;
        };
        expected = {
          port = 0;
          socket = true;
        };
      };
      testPhoneHomeAndMapOff = {
        expr = {
          versionCheck = settings.newVersionCheck.enabled;
          map = settings.map.enabled;
          smtp = settings.notifications.smtp.enabled;
          ownDbBackups = settings.backup.database.enabled;
          hfOffline = ml.environment.HF_HUB_OFFLINE;
        };
        expected = {
          versionCheck = false;
          map = false;
          smtp = false;
          ownDbBackups = false;
          hfOffline = "1";
        };
      };
      testOidcOnly = {
        expr = {
          password = settings.passwordLogin.enabled;
          inherit (settings.oauth)
            enabled
            autoRegister
            issuerUrl
            clientId
            roleClaim
            ;
          secretInStore = settings.oauth.clientSecret != "";
          setup = server.environment.IMMICH_ALLOW_SETUP;
        };
        expected = {
          password = false;
          enabled = true;
          autoRegister = true;
          issuerUrl = config.homelab.identity.issuer;
          clientId = "immich";
          roleClaim = "immich_role";
          secretInStore = false;
          setup = "false";
        };
      };
      testClientCallbacks = {
        expr = {
          inherit (client)
            redirectUris
            pkce
            public
            owner
            ;
        };
        expected = {
          redirectUris = [
            "https://${vhost.hostName}/auth/login"
            "https://${vhost.hostName}/user-settings"
            "app.immich:///oauth-callback"
          ];
          pkce = true;
          public = false;
          owner = "immich";
        };
      };
      testQuotaForNewUsers = {
        expr = settings.oauth.defaultStorageQuota;
        expected = config.homelab.immich.quotaGiB;
      };
      testModelsFromTheStore = {
        expr = {
          revision = ml.environment.MACHINE_LEARNING_MODEL_REVISION;
          # Copied from the pinned store directory before start; the container sees no store path.
          copiedFromStore = lib.hasInfix "-immich-ml-models-" units.immich-machine-learning.preStart;
          storeMounted = lib.any (lib.hasInfix "/nix/store") ml.volumes;
          models = {
            clip = settings.machineLearning.clip.modelName;
            faces = settings.machineLearning.facialRecognition.modelName;
            ocr = settings.machineLearning.ocr.modelName;
          };
        };
        expected = {
          revision = "v2";
          copiedFromStore = true;
          storeMounted = false;
          models = {
            clip = "ViT-B-32__openai";
            faces = "buffalo_l";
            ocr = "PP-OCRv5_mobile";
          };
        };
      };
      testDatabaseSharedAndDumped = {
        expr = {
          dumped = lib.elem "immich" config.homelab.postgres.dumps;
          vchordPreloaded = lib.elem "vchord.so" (
            lib.splitString "," (toString config.services.postgresql.settings.shared_preload_libraries)
          );
          peerAuthUrl = server.environment.DB_URL;
          initFirst = lib.elem "immich-db-init.service" units.immich-server.requires;
        };
        expected = {
          dumped = true;
          vchordPreloaded = true;
          peerAuthUrl = "postgresql://immich@/immich?host=/run/postgresql";
          initFirst = true;
        };
      };
      testMediaBackedUpWithoutRegenerable = {
        expr = {
          paths = lib.elem "/var/lib/immich" backup.paths;
          excluded = lib.subtractLists backup.exclude [
            "/var/lib/immich/thumbs"
            "/var/lib/immich/encoded-video"
            "/var/lib/immich/backups"
          ];
          mlCacheNotBackedUp = lib.any (p: lib.hasPrefix "/var/cache/immich-ml" p) backup.paths;
        };
        expected = {
          paths = true;
          excluded = [ ];
          mlCacheNotBackedUp = false;
        };
      };
      testUnitAlertsOnFailure = {
        expr = dropIns."service.d/10-homelab-alert.conf" or null;
        expected = if config.homelab.alerts.enable then "[Unit]\nOnFailure=alert@%n.service\n" else null;
      };
    };
}
