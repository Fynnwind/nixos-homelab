# VM test for homelab.backup: back up a Postgres database, a SQLite database under constant writes
# (WAL) and a directory; check the archive; destroy the data; restore it the documented way; compare.
{ self }:

let
  db = "/var/lib/app/app.db";
  hookDir = "/var/lib/hooks";
  # Keeps the SQLite file busy in WAL mode the way the bridges do: a fixed table to compare after the
  # restore, plus a row every 50 ms so the copy is always taken mid-write.
  writer = ''
    import sqlite3, time
    c = sqlite3.connect("${db}", isolation_level=None)
    c.execute("PRAGMA journal_mode=WAL")
    c.execute("CREATE TABLE IF NOT EXISTS fixed (id INTEGER PRIMARY KEY, v TEXT)")
    c.execute("WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < 500) "
              "INSERT OR IGNORE INTO fixed SELECT n, 'row ' || n FROM s")
    c.execute("CREATE TABLE IF NOT EXISTS ticks (id INTEGER PRIMARY KEY, v TEXT)")
    while True:
        c.execute("INSERT INTO ticks (v) VALUES (?)", ("x" * 200,))
        time.sleep(0.05)
  '';
in
{
  name = "backup";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.backup ];

      virtualisation.memorySize = 1536;

      homelab = {
        postgres = {
          enable = true;
          databases.app = { };
        };
        # Test-only passphrase, inline in the store: VM tests must not depend on agenix.
        backup = {
          enable = true;
          passphraseFile = pkgs.writeText "borg-passphrase" "vm-test-passphrase";
          paths = [
            "/var/lib/app"
            hookDir
          ];
          sqlite = [ db ];
          # Logs each phase into a dir only the hook may write (ProtectSystem=strict otherwise);
          # /run/backup-test/fail-pre makes `pre` fail.
          hooks.test = {
            pre = ''
              if [ -e /run/backup-test/fail-pre ]; then echo pre-failed >>${hookDir}/log; exit 1; fi
              echo pre >>${hookDir}/log
            '';
            post = "echo post >>${hookDir}/log";
            readWritePaths = [ hookDir ];
          };
        };
      };

      systemd.tmpfiles.rules = [ "d ${hookDir} 0700 root root -" ];

      users = {
        users.app = {
          isSystemUser = true;
          group = "app";
        };
        groups.app = { };
      };

      systemd.services.app = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          User = "app";
          StateDirectory = "app";
          ExecStart = "${pkgs.python3}/bin/python3 ${pkgs.writeText "writer.py" writer}";
        };
      };

      environment.systemPackages = [ pkgs.sqlite ];
    };

  testScript = ''
    def sh(cmd):
        return machine.succeed(cmd).strip()

    def pg(sql, user="app", database="app"):
        return sh(f"runuser -u {user} -- psql -d {database} -tAc \"{sql}\"")

    def fingerprint():
        return {
            "postgres": pg("SELECT md5(string_agg(id || ':' || v, ',' ORDER BY id)) FROM items"),
            "sqlite": sh("sqlite3 -readonly ${db} \"SELECT count(*) || '/' || sum(length(v)) || '/' || max(id) FROM fixed\""),
            "file": sh("sha256sum /var/lib/app/files/blob | cut -d' ' -f1"),
        }

    start_all()
    machine.wait_for_unit("postgresql.service")
    machine.wait_for_unit("app.service")
    machine.wait_until_succeeds("test -s ${db}-wal")

    pg("CREATE TABLE items (id int PRIMARY KEY, v text)")
    pg("INSERT INTO items SELECT g, md5(g::text) FROM generate_series(1, 1000) g")
    machine.succeed("install -d -o app -g app /var/lib/app/files")
    machine.succeed("head -c 1M /dev/urandom > /var/lib/app/files/blob && chown app:app /var/lib/app/files/blob")
    before = fingerprint()

    with subtest("backup job: one encrypted archive, SQLite only as its online copy"):
        machine.succeed("systemctl start borgbackup-job-local.service")
        archive = sh("borg-job-local list --last 1 --format '{archive}'")
        assert archive.startswith("machine-local-"), archive
        machine.succeed("borg-job-local info | grep -q 'Encrypted: Yes (repokey BLAKE2b)'")
        paths = sh(f"borg-job-local list ::{archive} --format '{{path}}{{NL}}'").splitlines()
        for wanted in ["var/lib/app/files/blob", "homelab-backup/manifest.json",
                       "homelab-backup/postgres/app.dump", "homelab-backup/sqlite${db}"]:
            assert wanted in paths, f"{wanted} missing from the archive"
        for raw in ["${db}", "${db}-wal", "${db}-shm"]:
            assert raw.lstrip("/") not in paths, f"live {raw} was archived raw"
        # Copied as the owner: no root-owned -wal/-shm left behind to lock the service out.
        assert sh("stat -c %U ${db} ${db}-wal ${db}-shm | sort -u") == "app"
        machine.succeed("test ! -e /var/backup/staging/local")  # dumps deleted after the run

    with subtest("restore test passes on the archive"):
        out = sh("homelab-restore-test")
        print(out)
        assert "4/4 ok" in out, out

    with subtest("hooks bracket the dump step; post runs before the files are archived"):
        assert sh("cat ${hookDir}/log") == "pre\npost"
        hook_log = "${hookDir}/log".lstrip("/")  # archive paths are relative
        assert sh(f"borg-job-local extract --stdout ::{archive} {hook_log}") == "pre\npost"

    with subtest("a failing pre hook fails the job, and post still runs"):
        machine.succeed("mkdir -p /run/backup-test && touch /run/backup-test/fail-pre && : > ${hookDir}/log")
        machine.fail("systemctl start borgbackup-job-local.service")
        assert sh("cat ${hookDir}/log") == "pre-failed\npost"
        machine.succeed("rm /run/backup-test/fail-pre && systemctl reset-failed borgbackup-job-local.service")

    with subtest("snapshot: named archive from the template unit"):
        machine.succeed("systemctl start \"borgbackup-snapshot-local@$(systemd-escape pre-test).service\"")
        snaps = sh("borg-job-local list --glob-archives 'snap-*' --format '{archive}{NL}'")
        assert snaps.startswith("snap-pre-test-"), snaps

    with subtest("restore after loss: data identical"):
        machine.succeed("systemctl stop app.service")
        pg("DROP DATABASE app", user="postgres", database="postgres")
        machine.succeed("rm -rf /var/lib/app")
        # The documented procedure: paths in place, dumps aside, SQLite copies back as the owner,
        # each database recreated from its dump.
        machine.succeed(f"cd / && borg-job-local extract ::{archive} var/lib/app")
        machine.succeed(f"mkdir /root/restore && cd /root/restore && borg-job-local extract ::{archive} homelab-backup")
        machine.succeed("install -o app -g app -m 0640 /root/restore/homelab-backup/sqlite${db} ${db}")
        machine.succeed(
            "runuser -u postgres -- pg_restore --create --dbname=postgres < /root/restore/homelab-backup/postgres/app.dump"
        )
        after = fingerprint()
        assert after == before, f"{before} != {after}"
        assert int(sh("sqlite3 -readonly ${db} 'SELECT count(*) FROM ticks'")) > 0
        machine.succeed("systemctl start app.service")
        machine.sleep(2)
        machine.succeed("systemctl is-active app.service")

    with subtest("negative control: restore test fails on a broken archive"):
        machine.succeed(
            "mkdir -p /root/broken/homelab-backup/postgres"
            " && cp /root/restore/homelab-backup/manifest.json /root/broken/homelab-backup/"
            " && echo garbage > /root/broken/homelab-backup/postgres/app.dump"
            " && cd /root/broken && borg-job-local create ::broken homelab-backup"
        )
        status, out = machine.execute("homelab-restore-test local broken")
        print(out)
        assert status != 0, "restore test passed a broken archive"
        for failed in ["FAIL  postgres app", "FAIL  sqlite ${db}", "FAIL  path /var/lib/app"]:
            assert failed in out, f"{failed!r} not reported"

    with subtest("repository check"):
        machine.succeed("systemctl start borgbackup-check-local.service")
  '';
}
