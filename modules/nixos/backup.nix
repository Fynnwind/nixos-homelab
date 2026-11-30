# Backups of every service's state with borg, one job per repository, via `homelab.backup`.
# Packaging: nixpkgs module + package (policy rule 1; borg 1.4 is upstream's stable line, borg 2 is
# beta). Modules register their state (`paths`, `exclude`, `sqlite`), the way they register vhosts;
# databases in `homelab.postgres.dumps` are dumped without registering anything.
#
# Each run first fills a staging directory: `pg_dump` per database, an online `sqlite3 .backup` per
# SQLite file (copying a live SQLite/WAL file can tear) and `manifest.json`, the list of what the
# archive must contain, which `homelab-restore-test` checks it against. The live SQLite files are
# excluded from `paths`, so nothing is archived twice. Archive layout: the registered absolute paths
# (`var/lib/…`) plus `homelab-backup/{manifest.json,postgres/<db>.dump,sqlite/<absolute path>}`.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.backup;
  postgres = config.homelab.postgres;
  pgPackage = config.services.postgresql.package;

  # Top-level directory of the dumps inside every archive (relative: the job runs from its staging dir).
  dumpDir = "homelab-backup";
  stagingRoot = "/var/backup/staging";
  staging = job: "${stagingRoot}/${job}";
  isLocal = repo: lib.hasPrefix "/" repo.path;

  # A live SQLite file is never archived raw; its copy is (see dump).
  sqliteExcludes = lib.concatMap (db: [
    db
    "${db}-wal"
    "${db}-shm"
    "${db}-journal"
  ]) cfg.sqlite;

  manifest = pkgs.writeText "homelab-backup-manifest.json" (builtins.toJSON cfg.manifest);

  # One strict-mode script per hook and phase, in attribute-name order (post: reversed).
  hookScripts =
    phase:
    lib.mapAttrsToList (
      name: hook:
      lib.nameValuePair name (
        pkgs.writeShellApplication {
          name = "homelab-backup-${phase}-${name}";
          text = hook.${phase};
        }
      )
    ) (lib.filterAttrs (_: hook: hook.${phase} != "") cfg.hooks);

  # Fills the staging dir given as $1. Runs inside the job unit (as root, private /tmp). The hooks
  # bracket only this step: `post` runs from the EXIT trap, so also after a failed `pre` or dump, and
  # a failing `post` fails the job (a service left in maintenance must alert).
  dump = pkgs.writeShellApplication {
    name = "homelab-backup-dump";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.sqlite
      pkgs.util-linux # setpriv
    ]
    ++ lib.optional postgres.enable pgPackage;
    text = ''
      stage=$1

      post_hooks() {
        local rc=$? failed=0
        set +e
        ${lib.concatMapStrings (h: ''
          ${lib.getExe h.value} || { echo "backup hook ${h.name} (post) failed" >&2; failed=1; }
        '') (lib.reverseList (hookScripts "post"))}
        if ((rc == 0 && failed)); then rc=1; fi
        exit "$rc"
      }
      trap post_hooks EXIT
      ${lib.concatMapStrings (h: ''
        ${lib.getExe h.value}
      '') (hookScripts "pre")}

      rm -rf "$stage"
      install -d -m 0700 "$stage/${dumpDir}/postgres" "$stage/${dumpDir}/sqlite"
      install -m 0400 ${manifest} "$stage/${dumpDir}/manifest.json"

      as() { local user=$1; shift; setpriv --reuid="$user" --regid="$(id -gn "$user")" --init-groups -- "$@"; }

      # -Z0: borg deduplicates the uncompressed dump between runs and compresses it itself.
      databases=(${lib.escapeShellArgs cfg.manifest.postgres})
      for db in "''${databases[@]}"; do
        as postgres pg_dump --format=custom --compress=0 --dbname="$db" >"$stage/${dumpDir}/postgres/$db.dump"
      done

      # As the file's owner: a root reader could leave root-owned -wal/-shm files that lock the
      # service out. The owner writes into this unit's private /tmp; the copy then moves to staging.
      sqlite=(${lib.escapeShellArgs cfg.sqlite})
      for src in "''${sqlite[@]}"; do
        owner=$(stat -c %U "$src")
        tmp=$(as "$owner" mktemp -d)
        as "$owner" sqlite3 "$src" ".backup '$tmp/copy.db'"
        install -D -m 0400 "$tmp/copy.db" "$stage/${dumpDir}/sqlite$src"
        rm -rf "$tmp"
      done
    '';
  };

  # Jobs differ only in name, schedule, archive name and prune policy.
  mkJob =
    job: repo: extra:
    {
      repo = repo.path;
      paths = cfg.paths ++ [ dumpDir ];
      exclude = cfg.exclude ++ sqliteExcludes;
      encryption = {
        mode = "repokey-blake2";
        passCommand = "cat ${cfg.passphraseFile}";
      };
      compression = "auto,zstd";
      extraArgs = "--lock-wait 600"; # a snapshot or check waits for a running job instead of failing
      extraCreateArgs = "--stats";
      persistentTimer = true; # a run missed while the host was off happens at the next boot
      readWritePaths = [ stagingRoot ];
      preHook = ''
        ${lib.getExe dump} ${staging job}
        cd ${staging job}
      '';
      postHook = "rm -rf ${staging job}";
    }
    // extra;

  # Jobs on a local repository may reach loopback only; a remote one gets its own audited exception.
  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };

  # Both nixpkgs job units (scheduled and snapshot) get these.
  jobUnit = {
    # Postgres must be up for the dumps (a boot-time catch-up run would otherwise race it).
    after = lib.optional postgres.enable "postgresql.service";
    serviceConfig = {
      Type = "oneshot"; # `systemctl start` returns when the archive exists (or failed)
      # The sqlite dirs: WAL readers write the -shm file; what hooks write. "-": a service not
      # started yet has no dir.
      ReadWritePaths = map (dir: "-${dir}") (
        lib.unique (
          map dirOf cfg.sqlite ++ lib.concatMap (hook: hook.readWritePaths) (lib.attrValues cfg.hooks)
        )
      );
    };
  };

  repoUnits = lib.concatMapAttrs (
    name: repo:
    let
      job = config.systemd.services."borgbackup-job-${name}";
      snapshotJob = config.systemd.services."borgbackup-job-${name}-snapshot";
    in
    {
      "borgbackup-job-${name}" = jobUnit;

      # `snapshot.sh <label>` starts borgbackup-snapshot-<repo>@<label>: the nixpkgs snapshot job's
      # own unit as a template, its label from the instance name. The plain unit is not installed.
      "borgbackup-job-${name}-snapshot" = jobUnit // {
        enable = false;
      };
      "borgbackup-snapshot-${name}@" = {
        description = "BorgBackup snapshot %I of ${name}";
        inherit (snapshotJob) path after serviceConfig;
        environment = removeAttrs snapshotJob.environment [ "PATH" ] // {
          SNAPSHOT_LABEL = "%I";
        };
      };

      # Consistency of the repository weekly; once a month (first week) it also reads every chunk.
      "borgbackup-check-${name}" = {
        description = "BorgBackup check of ${name}";
        startAt = repo.checkAt;
        inherit (job) path;
        environment = removeAttrs job.environment [ "PATH" ];
        script = ''
          if [ "$(date +%-d)" -le 7 ]; then
            borg check --lock-wait 600 --verify-data
          else
            borg check --lock-wait 600
          fi
        '';
        serviceConfig = {
          Type = "oneshot";
          inherit (job.serviceConfig)
            CPUSchedulingPolicy
            IOSchedulingClass
            ProtectSystem
            PrivateTmp # borg needs a writable temp dir; ProtectSystem leaves /tmp read-only
            ;
          ReadWritePaths = lib.filter (
            p: !(lib.hasPrefix "-" p) && p != stagingRoot
          ) job.serviceConfig.ReadWritePaths;
        };
      };
    }
  ) cfg.repos;

  # Merged separately (mkMerge, not //, which would replace the unit definitions above).
  repoEgress = lib.concatMapAttrs (
    name: repo:
    lib.optionalAttrs (isLocal repo) (
      lib.genAttrs
        [
          "borgbackup-job-${name}"
          "borgbackup-snapshot-${name}@"
          "borgbackup-check-${name}"
        ]
        (_: {
          serviceConfig = loopbackOnly;
        })
    )
  ) cfg.repos;
in
{
  imports = [ ./postgres.nix ]; # homelab.postgres.dumps; deduplicated if the host imports it too

  options.homelab.backup = {
    enable = lib.mkEnableOption "borg backups of the registered state";
    paths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/var/lib/app" ];
      description = "Directories and files to back up (modules append their state).";
    };
    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/var/lib/app/cache" ];
      description = "borg exclude patterns (caches, rebuildable data).";
    };
    sqlite = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/var/lib/app/app.db" ];
      description = ''
        SQLite database files, copied online with `sqlite3 .backup` before each run. The live file
        and its -wal/-shm are excluded from `paths`. Each must exist (a missing one fails the run).
      '';
    };
    hooks = lib.mkOption {
      description = ''
        Commands around the dump step of every job and snapshot (database dumps, SQLite copies), as
        root inside the job unit: `pre` before it, `post` right after it, also when `pre` or the dump
        failed. A failing `post` fails the job. `paths` are archived after `post`, so keep the window
        short (Nextcloud: maintenance mode for its database dump).
      '';
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            pre = lib.mkOption {
              type = lib.types.lines;
              default = "";
              description = "Shell commands before the dumps (strict mode).";
            };
            post = lib.mkOption {
              type = lib.types.lines;
              default = "";
              description = "Shell commands after the dumps; must undo `pre` whatever state it left.";
            };
            readWritePaths = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Paths the hooks write (the job unit has ProtectSystem=strict).";
            };
          };
        }
      );
    };
    passphraseFile = lib.mkOption {
      type = lib.types.path;
      description = "File with the repositories' passphrase (repokey-blake2: the key is in the repo).";
    };
    repos = lib.mkOption {
      description = "Repositories; each gets a job, a snapshot template and a check timer.";
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            path = lib.mkOption {
              type = lib.types.str;
              example = "/var/backup/borg";
              description = "Repository: a local path, or `user@host:path` (gets no egress yet).";
            };
            startAt = lib.mkOption {
              type = lib.types.str;
              default = "*-*-* 03:15:00";
              description = "When the job runs (systemd OnCalendar).";
            };
            checkAt = lib.mkOption {
              type = lib.types.str;
              default = "Sun *-*-* 04:30:00";
              description = "When `borg check` runs (weekly; with --verify-data in a month's first week).";
            };
          };
        }
      );
    };
    prune = lib.mkOption {
      type = lib.types.attrsOf lib.types.int;
      default = {
        daily = 7;
        weekly = 4;
        monthly = 6;
      };
      description = "borg prune --keep-* of the scheduled archives (snapshots: the last 10).";
    };
    manifest = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      internal = true;
      default = {
        inherit (cfg) paths sqlite;
        postgres = lib.optionals postgres.enable postgres.dumps;
      };
      description = "What every archive must contain (archived as manifest.json, read by the restore test).";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set passphraseFile inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets.borg-passphrase.file = config.homelab.secrets.dir + "/borg-passphrase.age";
        homelab.backup.passphraseFile = lib.mkDefault config.age.secrets.borg-passphrase.path;
      })
      {
        assertions = [
          {
            assertion = !(lib.any (p: lib.hasPrefix "/var/lib/tailscale" p) cfg.paths);
            message = "homelab.backup: never back up Tailscale state; a restored copy clones the node identity.";
          }
        ];

        homelab.backup.repos.local.path = lib.mkDefault "/var/backup/borg";

        services.borgbackup.jobs =
          lib.mapAttrs (
            name: repo:
            mkJob name repo {
              inherit (repo) startAt;
              prune.keep = cfg.prune;
            }
          ) cfg.repos
          // lib.mapAttrs' (
            name: repo:
            lib.nameValuePair "${name}-snapshot" (
              mkJob "${name}-snapshot" repo {
                startAt = [ ];
                wrapper = null; # borg-job-<repo> already reaches the repository
                archiveBaseName = "snap-$SNAPSHOT_LABEL"; # expanded by the job script at run time
                prune = {
                  keep.last = 10;
                  prefix = "snap-";
                };
              }
            )
          ) cfg.repos;

        systemd = {
          services = lib.mkMerge [
            repoUnits
            repoEgress
          ];
          timers = lib.mapAttrs' (
            name: _: lib.nameValuePair "borgbackup-check-${name}" { timerConfig.Persistent = true; }
          ) cfg.repos;
          tmpfiles.rules = [ "d ${stagingRoot} 0700 root root -" ];
        };

        environment.systemPackages = [
          (pkgs.writeShellApplication {
            name = "homelab-restore-test";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.jq
              pkgs.sqlite
              (if postgres.enable then pgPackage else pkgs.postgresql)
            ];
            text = builtins.readFile ../../scripts/restore-test.sh;
          })
        ];
      }
    ]
  );
}
