# Eval tests for homelab.forgejo: loopback listener behind its vhost, no egress but the mirror proxy,
# phone-home and every way in except OIDC off, git over the host's OpenSSH for the git account only,
# Tailscale SSH declared off, state backed up and the database dumped, failures alerted.
{ self, lib }:

{
  module = {
    imports = [
      self.nixosModules.forgejo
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
      forgejo = {
        enable = true;
        mirrorEnvironmentFile = "/run/test/forgejo-mirror.env";
        pushMirrors."alice/repo".url = "https://github.com/alice/repo.git";
      };
      alerts = {
        enable = true;
        room = "#alerts:matrix.test";
        environmentFile = "/run/test/alerts.env";
      };
    };
  };

  appliesTo = config: config.homelab.forgejo.enable or false; # hosts import the module to use it

  tests =
    config:
    let
      forgejo = config.homelab.forgejo;
      inherit (config.services.forgejo) settings;
      unit = config.systemd.services.forgejo;
      proxy = config.homelab.egress.proxies.forgejo;
      proxyUnit = config.systemd.services.egress-forgejo;
      vhost = config.homelab.ingress.virtualHosts.git;
      sshd = config.services.openssh;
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
      # The sshd lines after `Match User git`, up to the next Match.
      gitMatch =
        let
          after = lib.splitString "Match User git\n" sshd.extraConfig;
        in
        if lib.length after == 2 then
          map lib.trim (
            lib.filter (l: l != "") (
              lib.splitString "\n" (lib.head (lib.splitString "Match " (lib.last after)))
            )
          )
        else
          [ ];
    in
    {
      testLtsPinned = {
        expr = config.services.forgejo.package.pname;
        expected = "forgejo-lts";
      };
      testListenerOnLoopback = {
        expr = {
          inherit (settings.server) PROTOCOL HTTP_ADDR START_SSH_SERVER;
        };
        expected = {
          PROTOCOL = "http";
          HTTP_ADDR = "127.0.0.1";
          START_SSH_SERVER = false;
        };
      };
      testVhostProxiesToTheListener = {
        expr = vhost.upstream;
        expected = "127.0.0.1:${toString settings.server.HTTP_PORT}";
      };
      testRootUrlIsTheVhost = {
        expr = {
          inherit (settings.server) ROOT_URL DOMAIN SSH_DOMAIN;
        };
        expected = {
          ROOT_URL = "https://${vhost.hostName}/";
          DOMAIN = vhost.hostName;
          SSH_DOMAIN = vhost.hostName;
        };
      };
      testNoEgress = {
        expr = egressFilter unit.serviceConfig;
        expected = loopbackOnly;
      };
      testPhoneHomeOff = {
        expr = {
          inherit (settings.server) OFFLINE_MODE;
          inherit (settings.picture) DISABLE_GRAVATAR ENABLE_FEDERATED_AVATAR;
          updateChecker = settings."cron.update_checker".ENABLED;
          federation = settings.federation.ENABLED;
          mailer = settings.mailer.ENABLED;
          avatarFromIdp = settings.oauth2_client.UPDATE_AVATAR;
        };
        expected = {
          OFFLINE_MODE = true;
          DISABLE_GRAVATAR = true;
          ENABLE_FEDERATED_AVATAR = false;
          updateChecker = false;
          federation = false;
          mailer = false;
          avatarFromIdp = false;
        };
      };
      # Accounts come from Pocket ID only: no sign-up form, no password form.
      testOnlyOidcLogins = {
        expr = {
          inherit (settings.service)
            DISABLE_REGISTRATION
            ALLOW_ONLY_EXTERNAL_REGISTRATION
            SHOW_REGISTRATION_BUTTON
            ENABLE_INTERNAL_SIGNIN
            REQUIRE_SIGNIN_VIEW
            ;
          inherit (settings.oauth2_client) ENABLE_AUTO_REGISTRATION;
        };
        expected = {
          DISABLE_REGISTRATION = false;
          ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
          SHOW_REGISTRATION_BUTTON = false;
          ENABLE_INTERNAL_SIGNIN = false;
          REQUIRE_SIGNIN_VIEW = true;
          ENABLE_AUTO_REGISTRATION = true;
        };
      };
      testOidcClientRegistered = {
        expr = {
          inherit (config.homelab.identity.clients.forgejo) redirectUris owner public;
        };
        expected = {
          redirectUris = [ "${settings.server.ROOT_URL}user/oauth2/pocket-id/callback" ];
          owner = config.services.forgejo.user;
          public = false;
        };
      };
      # Nothing is pulled from the internet: no migrations, no pull mirrors.
      testNoPullFromOutside = {
        expr = {
          inherit (settings.repository) DISABLE_MIGRATIONS;
          inherit (settings.mirror) DISABLE_NEW_PULL;
          inherit (settings.migrations) ALLOW_LOCALNETWORKS;
        };
        expected = {
          DISABLE_MIGRATIONS = true;
          DISABLE_NEW_PULL = true;
          ALLOW_LOCALNETWORKS = false;
        };
      };
      # The one egress: push mirrors to mirrorHosts, through its own allowlisting proxy.
      testMirrorEgressOnlyViaProxy = {
        expr = {
          inherit (proxy) allow;
          forgejoAllowlist = settings.migrations.ALLOWED_DOMAINS;
          proxyHosts = settings.proxy.PROXY_HOSTS;
          proxyUrl = settings.proxy.PROXY_URL;
          gitProxy = unit.environment.HTTPS_PROXY;
        };
        expected = {
          allow = forgejo.mirrorHosts;
          forgejoAllowlist = lib.concatStringsSep "," forgejo.mirrorHosts;
          proxyHosts = lib.concatStringsSep "," forgejo.mirrorHosts;
          proxyUrl = proxy.url;
          gitProxy = proxy.url;
        };
      };
      testProxyOnLoopbackWithoutPrivateRanges = {
        expr = {
          url = lib.hasPrefix "http://127.0.0.1:" proxy.url;
          denied = lib.all (r: lib.elem r proxyUnit.serviceConfig.IPAddressDeny) [
            "10.0.0.0/8"
            "192.168.0.0/16"
            "100.64.0.0/10"
            "fc00::/7"
          ];
        };
        expected = {
          url = true;
          denied = true;
        };
      };
      # OIDC calls to id.<zone> stay on this host (Caddy on loopback), never via the proxy.
      testLocalNamesNotProxied = {
        expr = map (n: lib.elem n (lib.splitString "," unit.environment.NO_PROXY)) [
          config.homelab.ingress.virtualHosts.id.hostName
          "127.0.0.1"
        ];
        expected = [
          true
          true
        ];
      };
      # Only `git` asks Forgejo for keys; the admin's login uses the global key files.
      testGitOverHostSsh = {
        expr = {
          globalKeysCommand = sshd.authorizedKeysCommand;
          inherit (sshd) enable;
          port = settings.server.SSH_PORT;
          keysFile = settings.server.SSH_CREATE_AUTHORIZED_KEYS_FILE;
          match = lib.filter (
            l:
            lib.any (p: lib.hasPrefix p l) [
              "AuthorizedKeysFile"
              "AuthorizedKeysCommandUser"
              "AllowTcpForwarding"
              "PermitTTY"
            ]
          ) gitMatch;
          keysCommand = lib.elem "AuthorizedKeysCommand /etc/ssh/forgejo-keys %u %t %k" gitMatch;
          # sshd refuses a command in a group-writable directory such as /nix/store: a copied file.
          keysCommandFile = {
            inherit (config.environment.etc."ssh/forgejo-keys") mode;
            asksForgejo =
              lib.hasInfix "keys -e git -u \"$1\" -t \"$2\" -k \"$3\""
                config.environment.etc."ssh/forgejo-keys".text;
          };
        };
        expected = {
          globalKeysCommand = "none";
          enable = true;
          port = 22;
          keysFile = false;
          match = [
            "AuthorizedKeysFile none"
            "AuthorizedKeysCommandUser git"
            "AllowTcpForwarding no"
            "PermitTTY no"
          ];
          keysCommand = true;
          keysCommandFile = {
            mode = "0555";
            asksForgejo = true;
          };
        };
      };
      testServiceUserIsGit = {
        expr = {
          inherit (config.services.forgejo) user;
          dbUser = config.services.forgejo.database.user;
          dbName = config.services.forgejo.database.name;
          dbOwner = config.homelab.postgres.databases.forgejo.owner;
        };
        expected = {
          user = "git";
          dbUser = "git";
          dbName = "forgejo";
          dbOwner = "git";
        };
      };
      testDatabaseOnSocketAndDumped = {
        expr = {
          dumped = lib.elem "forgejo" config.homelab.postgres.dumps;
          inherit (settings.database) HOST;
          ordered = lib.elem "forgejo-db-init.service" unit.after;
        };
        expected = {
          dumped = true;
          HOST = "/run/postgresql";
          ordered = true;
        };
      };
      testStateBackedUp = {
        expr = lib.elem config.services.forgejo.stateDir config.homelab.backup.paths;
        expected = true;
      };
      testUnitAlertsOnFailure = {
        expr = dropIns."service.d/10-homelab-alert.conf" or null;
        expected = if config.homelab.alerts.enable then "[Unit]\nOnFailure=alert@%n.service\n" else null;
      };
    }
    // lib.optionalAttrs (forgejo.pushMirrors != { }) (
      let
        mirrors = config.systemd.services.forgejo-push-mirrors;
      in
      {
        testMirrorReconcilerLoopbackOnly = {
          expr = egressFilter mirrors.serviceConfig;
          expected = loopbackOnly;
        };
        testMirrorReconcilerFollowsForgejo = {
          expr = lib.all (l: lib.elem "forgejo.service" mirrors.${l}) [
            "after"
            "requires"
            "partOf"
          ];
          expected = true;
        };
        testMirrorTokensNotInStore = {
          expr = lib.hasPrefix builtins.storeDir (toString forgejo.mirrorEnvironmentFile);
          expected = false;
        };
      }
    )
    // lib.optionalAttrs (config.homelab.networking.enable or false) {
      # Port 22 on the tailnet is the host's OpenSSH (keys only), not tailscaled.
      testTailscaleSshOff = {
        expr = config.services.tailscale.extraSetFlags;
        expected = [ "--ssh=false" ];
      };
    };
}
