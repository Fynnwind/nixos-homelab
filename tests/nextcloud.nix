# VM test for homelab.nextcloud with Pocket ID in the same VM: status through Caddy, the login page
# redirecting to Pocket ID, the full OIDC login (a one-time login code, the code flow, a Nextcloud
# session for the user, its ID = the Pocket ID sub), the break-glass admin, an app password with a
# WebDAV round trip and CalDAV/CardDAV PROPFINDs, cron skipping quietly in maintenance, no egress,
# and the nightly backup with maintenance mode around the dump.
# The zone's certificate is the ACME placeholder (Let's Encrypt is unreachable): clients use -k, and
# Nextcloud trusts the placeholder's CA through its own certificate store (occ), as it would trust
# Let's Encrypt through the system bundle on a host.
_:

let
  zone = "home.test";
  cloud = "https://cloud.${zone}";
  issuer = "https://id.${zone}";
  apiKey = "vm-test-static-api-key-0123456789";
  adminPass = "vm-test-admin-password";
  targetPort = 9999; # plain HTTP listener on eth1: something non-loopback to try to reach
in
{
  name = "nextcloud";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ../modules/nixos/nextcloud.nix ];

      virtualisation = {
        memorySize = 3072;
        cores = 2;
      };

      homelab = {
        ingress = {
          inherit zone;
          acme = {
            dnsProvider = "desec";
            environmentFile = pkgs.writeText "acme-dns.env" "DESEC_TOKEN=vm-test"; # never used: no network
          };
        };
        # Test values inline (no agenix in VM tests).
        identity = {
          enable = true;
          environmentFile = pkgs.writeText "pocket-id.env" "ENCRYPTION_KEY=vm-test-encryption-key-0123456789";
          apiKeyFile = pkgs.writeText "pocket-id-api.env" "STATIC_API_KEY=${apiKey}";
        };
        nextcloud = {
          enable = true;
          adminPassFile = "${pkgs.writeText "nextcloud-admin" adminPass}";
        };
        backup = {
          enable = true;
          passphraseFile = pkgs.writeText "borg-passphrase" "vm-test-passphrase";
        };
      };

      environment.systemPackages = [ pkgs.jq ];

      systemd.services.egress-target = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString targetPort}";
      };
    };

  testScript =
    { nodes, ... }:
    let
      eth1 = (builtins.head nodes.machine.networking.interfaces.eth1.ipv4.addresses).address;
    in
    ''
      import json, re, urllib.parse

      cloud = "${cloud}"
      issuer = "${issuer}"
      jar = "/tmp/cookies"

      def sh(cmd):
          return machine.succeed(cmd).strip()

      def curl(url, *args):
          """HTTPS through Caddy; the zone names resolve to 127.0.0.1 on the host (homelab.ingress)."""
          return f"curl -sSk --max-time 60 -b {jar} -c {jar} {' '.join(args)} '{url}'"

      def redirect(url, *args):
          return sh(curl(url, "-o /dev/null -w '%{redirect_url}'", *args))

      def api(method, path, data=None):
          body = f"-H 'Content-Type: application/json' --data '{json.dumps(data)}'" if data is not None else ""
          return json.loads(sh(
              f"curl -fsS -g --max-time 20 -X {method} -H 'X-API-Key: ${apiKey}' {body} http://127.0.0.1:1411/api{path}"
          ) or "null")

      def occ(args):
          return sh(f"nextcloud-occ {args}")

      def in_cgroup(unit, cmd):
          cg = sh(f"systemctl show {unit} -p ControlGroup --value")
          return f"sh -c 'echo $$ > /sys/fs/cgroup{cg}/cgroup.procs && exec {cmd}'"

      def status():
          return json.loads(sh(curl(f"{cloud}/status.php", "-f")))

      machine.wait_for_unit("caddy.service")
      machine.wait_for_unit("identity-clients.service")
      machine.wait_for_unit("nextcloud-settings.service", timeout=600)
      machine.wait_for_unit("phpfpm-nextcloud.service")

      with subtest("status.php through Caddy: installed, not in maintenance"):
          s = status()
          assert s["installed"] and not s["maintenance"] and not s["needsDbUpgrade"], s
          assert s["versionstring"].startswith("35."), s

      with subtest("declared apps on, outbound apps off, no app store"):
          apps = json.loads(occ("app:list --output=json"))
          for app in ["user_oidc", "calendar", "contacts", "tasks"]:
              assert app in apps["enabled"], f"{app} not enabled"
          for app in ["updatenotification", "weather_status", "nextcloud_announcements", "survey_client"]:
              assert app not in apps["enabled"], f"{app} still enabled"
          assert occ("config:system:get appstoreenabled") == "false"
          assert occ("config:system:get has_internet_connection") == "false"

      with subtest("the login page redirects to Pocket ID; /login?direct=1 keeps the local login"):
          provider = json.loads(occ("user_oidc:provider --output=json"))
          assert [p["identifier"] for p in provider] == ["pocket-id"], provider
          provider_id = provider[0]["id"]
          assert redirect(f"{cloud}/login").endswith(f"/apps/user_oidc/login/{provider_id}")
          assert sh(curl(f"{cloud}/login?direct=1", "-o /dev/null -w '%{http_code}'")) == "200"

      with subtest("break-glass: the local admin authenticates"):
          me = json.loads(sh(curl(f"{cloud}/ocs/v2.php/cloud/user?format=json",
                                  "-f -u admin:${adminPass} -H 'OCS-APIRequest: true'")))
          assert me["ocs"]["data"]["id"] == "admin", me

      with subtest("OIDC login: one-time login code, code flow, a Nextcloud session for the sub"):
          # Nextcloud trusts the zone's (placeholder) certificate for its server-side calls.
          machine.succeed("install -m 0644 /var/lib/acme/.minica/cert.pem /tmp/zone-ca.pem")
          occ("security:certificates:import /tmp/zone-ca.pem")

          user = api("POST", "/users", {
              "username": "alice", "email": "alice@${zone}", "emailVerified": True,
              "firstName": "Alice", "lastName": "Test", "displayName": "Alice Test",
          })
          found = re.search(r"/lc/(\S+)", sh("homelab-login-code alice"))
          assert found, "no login code"
          token = found.group(1)
          machine.succeed(curl(f"{issuer}/api/one-time-access-token/{token}", "-f -X POST -o /dev/null"))

          final = ""
          url = f"{cloud}/apps/user_oidc/login/{provider_id}"
          for _ in range(10):  # Nextcloud -> Pocket ID (interaction steps, as the browser UI) -> Nextcloud
              location = redirect(url)
              if location.startswith(issuer) and "interaction=" in location:
                  iid = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)["interaction"][0]
                  session = json.loads(sh(curl(f"{issuer}/api/oidc/interactions/{iid}", "-f")))
                  step = {"step": session["currentStep"], "scopes": session["scopes"]}
                  done = json.loads(sh(curl(f"{issuer}/api/oidc/interactions/{iid}/complete",
                      f"-f -H 'Content-Type: application/json' --data '{json.dumps(step)}'")))
                  location = done["redirectUrl"]
              if location.startswith(f"{cloud}/apps/user_oidc/code"):
                  final = redirect(location)  # Nextcloud redeems the code server-side, over loopback
                  break
              assert location, f"redirect chain ended at {url}"
              url = location
          else:
              raise AssertionError("no callback to Nextcloud")
          assert final.startswith(cloud) and "/login" not in final, f"callback -> {final}"

          me = json.loads(sh(curl(f"{cloud}/ocs/v2.php/cloud/user?format=json", "-f -H 'OCS-APIRequest: true'")))
          uid = me["ocs"]["data"]["id"]
          assert uid == user["id"], (uid, user["id"])
          assert me["ocs"]["data"]["display-name"] == "Alice Test", me
          assert me["ocs"]["data"]["email"] == "alice@${zone}", me

      with subtest("app password: WebDAV round trip, CalDAV and CardDAV"):
          # -n: no password prompt; an OIDC user has no login password, so the app password has none.
          app_pw = occ(f"user:auth-tokens:add -n --name vm-test {uid}").splitlines()[-1]
          # As a DAV client: Basic auth, no browser session (a session cookie without a CSRF token
          # is refused by Nextcloud's DAV auth).
          def dav_curl(path, *args):
              return f"curl -sSk --max-time 60 -u '{uid}:{app_pw}' {' '.join(args)} '{cloud}/remote.php/dav{path}'"
          machine.succeed("head -c 300K /dev/urandom > /tmp/upload")
          code = sh(dav_curl(f"/files/{uid}/upload.bin", "-T /tmp/upload -o /dev/null -w '%{http_code}'"))
          assert code == "201", code
          machine.succeed(dav_curl(f"/files/{uid}/upload.bin", "-f -o /tmp/download") + " && cmp /tmp/upload /tmp/download")
          for well_known in ["caldav", "carddav"]:
              assert redirect(f"{cloud}/.well-known/{well_known}") == f"{cloud}/remote.php/dav/"
          cal = sh(dav_curl(f"/calendars/{uid}/", "-f -X PROPFIND -H 'Depth: 1'"))
          assert f"/remote.php/dav/calendars/{uid}/personal/" in cal, cal
          book = sh(dav_curl(f"/addressbooks/users/{uid}/", "-f -X PROPFIND -H 'Depth: 1'"))
          assert f"/remote.php/dav/addressbooks/users/{uid}/contacts/" in book, book

      def run_cron():
          """Type=exec: `systemctl start` returns once cron.php runs, so wait for the unit to finish."""
          machine.succeed("systemctl start nextcloud-cron.service")
          machine.wait_until_succeeds("test $(systemctl show nextcloud-cron -p ActiveState --value) = inactive", timeout=300)
          machine.fail("systemctl is-failed nextcloud-cron.service")
          return sh("systemctl show nextcloud-cron -p Result --value")

      with subtest("cron: runs, and skips quietly in maintenance mode"):
          assert run_cron() == "success"
          assert int(occ("config:app:get core lastcron")) > 0
          assert occ("config:app:get core backgroundjobs_mode") == "cron"
          before = occ("config:app:get core lastcron")
          occ("maintenance:mode --on")
          machine.sleep(1)
          # ExecCondition (occ status) skips the run: not failed, so no alert.
          assert run_cron() == "exec-condition"
          occ("maintenance:mode --off")
          assert occ("config:app:get core lastcron") == before, "cron ran in maintenance mode"

      with subtest("isolation: loopback listeners, no egress from php-fpm, nginx, cron"):
          listeners = sh("ss -ltnpH | grep -E '\"(nginx|redis-server|php-fpm)\"' | awk '{print $4}'").split()
          assert listeners and all(l.startswith("127.0.0.1:") for l in listeners), listeners
          machine.succeed("test -z \"$(ss -ltnH 'sport = :80')\"")
          machine.wait_for_unit("egress-target.service")
          target = "http://${eth1}:${toString targetPort}/"
          machine.wait_until_succeeds(f"curl -fsS --max-time 5 -o /dev/null {target}")  # positive control
          for unit in ["phpfpm-nextcloud", "nginx"]:
              machine.succeed(in_cgroup(unit, "curl -fsSk --max-time 10 -o /dev/null ${cloud}/status.php"))
              machine.fail(in_cgroup(unit, f"curl -sS --max-time 5 -o /dev/null {target}"))

      with subtest("backup: maintenance mode only around the dump, archive restorable"):
          machine.succeed("systemctl start borgbackup-job-local.service")
          # One journal, in time order: on, off, then borg's archive stats (files are read after `post`).
          log = sh("journalctl -u borgbackup-job-local -u 'nextcloud-maintenance@*' -o cat")
          on, off = log.find("Maintenance mode enabled"), log.find("Maintenance mode disabled")
          stats = log.find("Archive name:")
          assert 0 <= on < off < stats, log
          assert not status()["maintenance"]
          archive = sh("borg-job-local list --last 1 --format '{archive}'")
          paths = sh(f"borg-job-local list ::{archive} --format '{{path}}{{NL}}'").splitlines()
          for wanted in ["homelab-backup/postgres/nextcloud.dump", "var/lib/nextcloud/config/config.php",
                         f"var/lib/nextcloud/data/{uid}/files/upload.bin"]:
              assert wanted in paths, f"{wanted} missing from the archive"
          # Files are archived after the hook: a restored config.php is not stuck in maintenance.
          archived = sh(f"borg-job-local extract --stdout ::{archive} var/lib/nextcloud/config/config.php")
          assert re.search(r"'maintenance' => false", archived), "archived config.php in maintenance"
          out = sh("homelab-restore-test")
          print(out)
          assert "FAIL" not in out, out
    '';
}
