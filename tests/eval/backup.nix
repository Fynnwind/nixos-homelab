# Eval tests for homelab.backup: everything registered reaches every job, encrypted, pruned, no egress.
{ self, lib }:

{
  module = {
    imports = [ self.nixosModules.backup ];
    homelab = {
      postgres = {
        enable = true;
        databases = {
          app = { };
          other = { };
        };
      };
      backup = {
        enable = true;
        passphraseFile = "/run/test/borg-passphrase";
        paths = [ "/var/lib/app" ];
        sqlite = [ "/var/lib/app/app.db" ];
        hooks.app = {
          pre = "echo pre";
          post = "echo post";
          readWritePaths = [ "/var/lib/app/config" ];
        };
      };
    };
  };

  appliesTo = config: config.homelab.backup.enable;

  tests =
    config:
    let
      cfg = config.homelab.backup;
      jobs = config.services.borgbackup.jobs;
      units = config.systemd.services;
      # Every job (scheduled and snapshot) that is missing one of `items` in its `attr`, as name -> missing.
      missingIn =
        attr: items:
        lib.filterAttrs (_: missing: missing != [ ]) (
          lib.mapAttrs (_: job: lib.subtractLists job.${attr} items) jobs
        );
      # SQLite databases of the enabled mautrix bridges, from their own database URIs.
      bridgeDbs = lib.mapAttrsToList (
        _: svc: lib.head (lib.splitString "?" (lib.removePrefix "file:" svc.settings.database.uri))
      ) (lib.filterAttrs (n: svc: lib.hasPrefix "mautrix-" n && svc.enable or false) config.services);
    in
    {
      testEveryDatabaseIsDumped = {
        expr = cfg.manifest.postgres;
        expected = config.homelab.postgres.dumps;
      };
      testEveryPathInEveryJob = {
        expr = missingIn "paths" (cfg.paths ++ [ "homelab-backup" ]);
        expected = { };
      };
      testSqliteArchivedAsCopyOnly = {
        expr = missingIn "exclude" (
          lib.concatMap (db: [
            db
            "${db}-wal"
            "${db}-shm"
          ]) cfg.sqlite
        );
        expected = { };
      };
      testEncrypted = {
        expr = lib.unique (lib.mapAttrsToList (_: job: job.encryption.mode) jobs);
        expected = [ "repokey-blake2" ];
      };
      testPassphraseNotInStore = {
        expr = lib.hasPrefix builtins.storeDir (toString cfg.passphraseFile);
        expected = false;
      };
      testPrune = {
        expr = map (job: jobs.${job}.prune) [
          "local"
          "local-snapshot"
        ];
        expected = [
          {
            keep = {
              daily = 7;
              weekly = 4;
              monthly = 6;
            };
            prefix = "${config.networking.hostName}-local";
          }
          {
            keep.last = 10;
            prefix = "snap-";
          }
        ];
      };
      testLocalRepoLoopbackOnly = {
        expr =
          map (u: lib.getAttrs [ "IPAddressDeny" "RestrictNetworkInterfaces" ] units.${u}.serviceConfig)
            [
              "borgbackup-job-local"
              "borgbackup-snapshot-local@"
              "borgbackup-check-local"
            ];
        expected = lib.replicate 3 {
          IPAddressDeny = "any";
          RestrictNetworkInterfaces = "lo";
        };
      };
      testSnapshotTemplateNamesArchive = {
        expr = [
          units."borgbackup-snapshot-local@".environment.SNAPSHOT_LABEL
          units."borgbackup-job-local-snapshot".enable
          (config.systemd.timers ? "borgbackup-job-local-snapshot")
        ];
        expected = [
          "%I"
          false
          false
        ];
      };
      testWeeklyCheck = {
        expr = config.systemd.timers.borgbackup-check-local.timerConfig;
        expected = {
          OnCalendar = [ "Sun *-*-* 04:30:00" ];
          Persistent = true;
        };
      };
      # Hooks run in the dump step of every job unit, which is ProtectSystem=strict: what they write
      # must be writable there (optional, "-"), in the scheduled job and the snapshot template alike.
      testHookPathsWritableInEveryJobUnit = {
        expr =
          let
            wanted = map (p: "-${p}") (lib.concatMap (h: h.readWritePaths) (lib.attrValues cfg.hooks));
          in
          lib.filter (u: lib.subtractLists units.${u}.serviceConfig.ReadWritePaths wanted != [ ]) (
            lib.concatMap (repo: [
              "borgbackup-job-${repo}"
              "borgbackup-snapshot-${repo}@"
            ]) (lib.attrNames cfg.repos)
          );
        expected = [ ];
      };
      testNoTailscaleState = {
        expr = lib.filter (p: lib.hasPrefix "/var/lib/tailscale" p) cfg.paths;
        expected = [ ];
      };
      # Host targets: every running bridge's DB is copied and its data dir archived.
      testBridgesRegistered = {
        expr = [
          (lib.subtractLists cfg.sqlite bridgeDbs)
          (lib.subtractLists cfg.paths (map dirOf bridgeDbs))
        ];
        expected = [
          [ ]
          [ ]
        ];
      };
    };
}
