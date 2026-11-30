# Eval tests for homelab.notes: CouchDB on loopback behind its vhost with login required and only the
# Obsidian origins, no password in the store, every unit loopback-only (epmd included), the bridge
# limited by Deno's permissions to CouchDB's port, the inbox closed to everyone but its ACL entries,
# the git history outside the inbox and offline, state backed up without view indexes, failures alerted.
{ self, lib }:

{
  module = {
    imports = [
      self.nixosModules.notes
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
      notes = {
        enable = true;
        adminEnvironmentFile = "/run/test/notes-couchdb.env";
        vaultEnvironmentFile = "/run/test/notes-vault.env";
        agents.writers = [ "agent" ];
      };
      alerts = {
        enable = true;
        room = "#alerts:matrix.test";
        environmentFile = "/run/test/alerts.env";
      };
    };
    users = {
      users.agent = {
        isSystemUser = true;
        group = "agent";
      };
      groups.agent = { };
    };
  };

  appliesTo = config: config.homelab.notes.enable or false; # hosts import the module to use it

  tests =
    config:
    let
      notes = config.homelab.notes;
      couchdb = config.services.couchdb;
      units = config.systemd.services;
      vhost = config.homelab.ingress.virtualHosts.notes;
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
      bridgeArgs = lib.splitString " " units.notes-bridge.serviceConfig.ExecStart;
      aclRule = lib.findFirst (
        r: lib.hasPrefix "A+ ${notes.agents.dir} " r
      ) "" config.systemd.tmpfiles.rules;
      acl = lib.splitString "," (lib.last (lib.splitString " " aclRule));
    in
    {
      testListenerOnLoopback = {
        expr = {
          inherit (couchdb) bindAddress port;
          epmd = units.couchdb.environment.ERL_EPMD_ADDRESS;
        };
        expected = {
          bindAddress = "127.0.0.1";
          port = 5984;
          epmd = "127.0.0.1";
        };
      };
      testVhostProxiesToTheListener = {
        expr = {
          inherit (vhost) upstream certificate;
        };
        expected = {
          upstream = "127.0.0.1:5984";
          certificate = "acme";
        };
      };
      testLoginRequired = {
        expr = {
          chttpd = couchdb.extraConfig.chttpd.require_valid_user;
          auth = couchdb.extraConfig.chttpd_auth.require_valid_user;
        };
        expected = {
          chttpd = true;
          auth = true;
        };
      };
      testOnlyObsidianOrigins = {
        expr = couchdb.extraConfig.cors.origins;
        expected = "app://obsidian.md,capacitor://localhost,http://localhost";
      };
      testNoSecretsInStore = {
        expr = {
          inherit (couchdb) adminPass;
          admins = couchdb.extraConfig ? admins;
          adminFile = lib.hasPrefix builtins.storeDir (toString notes.adminEnvironmentFile);
          vaultFile = lib.hasPrefix builtins.storeDir (toString notes.vaultEnvironmentFile);
        };
        expected = {
          adminPass = null;
          admins = false;
          adminFile = false;
          vaultFile = false;
        };
      };
      # API changes to the config (and the hashed admin password) live on tmpfs, gone at restart.
      testRuntimeConfigNotPersistent = {
        expr = lib.hasPrefix "/run/couchdb/" couchdb.configFile;
        expected = true;
      };
      testServerUuidFixed = {
        expr = couchdb.extraConfig.couchdb.uuid == notes.uuid && builtins.stringLength notes.uuid == 32;
        expected = true;
      };
      testNoEgress = {
        expr = lib.genAttrs [
          "couchdb"
          "notes-couchdb-setup"
          "notes-bridge"
          "notes-history"
        ] (u: egressFilter units.${u}.serviceConfig);
        expected = lib.genAttrs [
          "couchdb"
          "notes-couchdb-setup"
          "notes-bridge"
          "notes-history"
        ] (_: loopbackOnly);
      };
      testHistoryOffline = {
        expr = units.notes-history.serviceConfig.PrivateNetwork;
        expected = true;
      };
      testBridgeDenoPermissions = {
        expr = {
          net = lib.filter (lib.hasPrefix "--allow-net") bridgeArgs;
          all = lib.any (
            a: a == "-A" || a == "--allow-all" || a == "--allow-run" || a == "--allow-ffi"
          ) bridgeArgs;
        };
        expected = {
          net = [ "--allow-net=127.0.0.1:5984" ];
          all = false;
        };
      };
      testBridgeGetsOnlyVaultSecrets = {
        expr = units.notes-bridge.serviceConfig.LoadCredential;
        expected = "vault:${toString notes.vaultEnvironmentFile}";
      };
      testInboxClosedButForAcl = {
        expr = {
          others = lib.filter (e: lib.hasPrefix "d:o::" e || lib.hasPrefix "o::" e) acl;
          users = lib.filter (e: lib.hasPrefix "u:" e) acl;
          dirRule = lib.elem "d ${notes.agents.dir} 0770 notes-bridge notes-bridge -" config.systemd.tmpfiles.rules;
        };
        expected = {
          others = [ "d:o::---" ];
          users = [
            "u:notes-history:r-x"
            "u:notes-bridge:rwx"
          ]
          ++ map (w: "u:${w}:rwx") notes.agents.writers;
          dirRule = true;
        };
      };
      testHistoryOutsideInbox = {
        expr = {
          gitDir = units.notes-history.environment.GIT_DIR;
          readWrite = units.notes-history.serviceConfig.ReadWritePaths;
        };
        expected = {
          gitDir = "/var/lib/notes/history.git";
          readWrite = [ "/var/lib/notes/history.git" ];
        };
      };
      testStateBackedUpWithoutIndexes = {
        expr = {
          couchdb = lib.elem couchdb.databaseDir config.homelab.backup.paths;
          inbox = lib.elem "/var/lib/notes" config.homelab.backup.paths;
          indexes = lib.elem "${couchdb.viewIndexDir}/.shards" config.homelab.backup.exclude;
        };
        expected = {
          couchdb = true;
          inbox = true;
          indexes = true;
        };
      };
      testUnitAlertsOnFailure = {
        expr = dropIns."service.d/10-homelab-alert.conf" or null;
        expected = if config.homelab.alerts.enable then "[Unit]\nOnFailure=alert@%n.service\n" else null;
      };
    };
}
