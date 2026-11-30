# Eval tests for homelab.tasktrove: the image comes from the store pinned by digest, the container runs
# unprivileged in a loopback-only network namespace, nothing published, the only way in is a loopback forward
# that reaches nothing but the container, the setup oneshot stays on loopback, browsers may load nothing
# third-party (CSP), the site sits behind the Pocket ID gate (groups only, only PWA files public),
# data.json is archived only as its consistent copy, and failures alert.
{ self, lib }:

{
  module = {
    imports = [
      self.nixosModules.tasktrove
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
      tasktrove = {
        enable = true;
        environmentFile = "/run/test/tasktrove.env";
      };
      identity = {
        environmentFile = "/run/test/pocket-id.env";
        apiKeyFile = "/run/test/pocket-id-api.env";
      };
      alerts = {
        enable = true;
        room = "#alerts:matrix.test";
        environmentFile = "/run/test/alerts.env";
      };
    };
  };

  appliesTo = config: config.homelab.tasktrove.enable or false; # hosts import the module to use it

  tests =
    config:
    let
      cfg = config.homelab.tasktrove;
      units = config.systemd.services;
      container = config.virtualisation.oci-containers.containers.tasktrove;
      vhost = config.homelab.ingress.virtualHosts.tasks;
      csp = lib.findFirst (lib.hasPrefix "header Content-Security-Policy") "" (
        lib.splitString "\n" vhost.extraConfig
      );
      dropIns = lib.listToAttrs (
        map (p: lib.nameValuePair (lib.removePrefix "/lib/systemd/system/" p.destination) p.text) (
          lib.filter (p: p ? destination) config.systemd.packages
        )
      );
      egressFilter = lib.getAttrs [
        "IPAddressDeny"
        "IPAddressAllow"
      ];
      ourUnits = [
        "podman-tasktrove"
        "tasktrove-netns"
        "tasktrove-proxy"
        "tasktrove-setup"
      ];
    in
    {
      testImageFromStorePinnedByDigest = {
        expr = {
          inherit (container) image pull;
          digest = container.imageFile.imageDigest or null;
        };
        expected = {
          image = "ghcr.io/dohsimpson/tasktrove:v0.12.4";
          pull = "never";
          digest = "sha256:ecfda986ed36909cde78cbdec8b3b39eb60e39be41df3e42afdb102baba9850b";
        };
      };
      testContainerUnprivileged = {
        expr = {
          inherit (container) user capabilities privileged;
          readOnly = lib.elem "--read-only" container.extraOptions;
          noNewPrivileges = lib.elem "--security-opt=no-new-privileges" container.extraOptions;
        };
        expected = {
          user = "${toString cfg.uid}:${toString cfg.uid}";
          capabilities.ALL = false;
          privileged = false;
          readOnly = true;
          noNewPrivileges = true;
        };
      };
      testContainerUidIsNotARealUser = {
        expr = lib.filter (u: u.uid == cfg.uid && u.name != "tasktrove") (
          lib.attrValues config.users.users
        );
        expected = [ ];
      };
      # The container's network is a namespace with loopback only: nothing published, nothing added.
      testNothingPublishedLoopbackOnlyNamespace = {
        expr = {
          inherit (container) ports networks;
          commands = map (
            c: lib.last (lib.splitString "/bin/" c)
          ) units.tasktrove-netns.serviceConfig.ExecStart;
        };
        expected = {
          ports = [ ];
          networks = [ "ns:/run/netns/tasktrove" ];
          commands = [
            "ip netns add tasktrove"
            "ip -n tasktrove link set lo up"
          ];
        };
      };
      testLoopbackListenerOnly = {
        expr = config.systemd.sockets.tasktrove-proxy.listenStreams;
        expected = [ "127.0.0.1:3180" ];
      };
      # The forward runs inside the container's namespace and may use loopback only.
      testForwardInsideTheNamespaceOnly = {
        expr = {
          inherit (units.tasktrove-proxy.serviceConfig) NetworkNamespacePath;
          filter = egressFilter units.tasktrove-proxy.serviceConfig;
          socketNamespace = config.systemd.sockets.tasktrove-proxy.socketConfig.NetworkNamespacePath or null;
        };
        expected = {
          NetworkNamespacePath = "/run/netns/tasktrove";
          filter = {
            IPAddressDeny = "any";
            IPAddressAllow = "localhost";
          };
          socketNamespace = null; # the listener stays on the host's loopback
        };
      };
      testSetupLoopbackOnly = {
        expr = units.tasktrove-setup.serviceConfig.RestrictNetworkInterfaces;
        expected = "lo";
      };
      # The app builds redirects from its own URL (http://localhost:3000 in the container) unless told.
      testRedirectsUseThePublicName = {
        expr = container.environment.AUTH_URL or null;
        expected = "https://${vhost.hostName}";
      };
      testVhostProxiesTheForward = {
        expr = vhost.upstream;
        expected = "127.0.0.1:3180";
      };
      # One account for everyone let in: the gate must name groups, never "every Pocket ID user".
      testSiteBehindGroupGate = {
        expr = {
          inherit (vhost.oidcGate) enable;
          groups = vhost.oidcGate.allowedGroups != [ ];
          identity = config.homelab.identity.enable;
        };
        expected = {
          enable = true;
          groups = true;
          identity = true;
        };
      };
      # Only static PWA files skip the gate: no catch-all, no page, no API.
      testOnlyPwaAssetsPublic = {
        expr = lib.filter (
          p: !(lib.hasPrefix "/manifest" p || lib.hasPrefix "/web-app-manifest-" p || lib.hasInfix "icon" p)
        ) vhost.oidcGate.publicPaths;
        expected = [ ];
      };
      testBrowserLoadsNothingThirdParty = {
        expr = map (d: lib.hasInfix d csp) [
          "default-src 'self'"
          "connect-src 'self'"
          "script-src 'self' 'unsafe-inline';"
        ];
        expected = [
          true
          true
          true
        ];
      };
      testDataBackedUpOnlyAsConsistentCopy = {
        expr = {
          state = lib.elem "/var/lib/tasktrove" config.homelab.backup.paths;
          liveExcluded = lib.elem "/var/lib/tasktrove/data/data.json" config.homelab.backup.exclude;
          hook = config.homelab.backup.hooks.tasktrove.readWritePaths;
          hasPre = config.homelab.backup.hooks.tasktrove.pre != "";
        };
        expected = {
          state = true;
          liveExcluded = true;
          hook = [ "/var/lib/tasktrove/snapshot" ];
          hasPre = true;
        };
      };
      testSecretNotInStore = {
        expr = lib.hasPrefix "/nix/store" (toString cfg.environmentFile);
        expected = false;
      };
      testUnitsAlertOnFailure = {
        expr = {
          dropIn = dropIns."service.d/10-homelab-alert.conf" or null;
          overridden = lib.filter (u: (units.${u}.unitConfig.OnFailure or null) != null) ourUnits;
        };
        expected = {
          dropIn = if config.homelab.alerts.enable then "[Unit]\nOnFailure=alert@%n.service\n" else null;
          overridden = [ ];
        };
      };
    };
}
