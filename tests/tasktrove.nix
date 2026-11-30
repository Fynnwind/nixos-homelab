# VM test for homelab.tasktrove behind the ingress OIDC gate: an anonymous request is sent to Pocket ID
# (only the PWA manifest and icons pass), a group member logs in through a one-time code and the full
# OIDC flow, a Pocket ID user outside the group is refused, the app's own password (set by
# tasktrove-setup) opens the API, a task survives a container restart, the container reaches neither
# the network nor the host (its namespace holds only loopback), the forward and the gate reach
# loopback only, and the backup's consistent copy of data.json brings the task back.
# One test CA is pre-seeded as the ACME placeholder's minica CA, so the zone certificate verifies for
# the gate (Go) and curl, as the real one does on the host.
_:

let
  zone = "home.test";
  tasks = "https://tasks.${zone}";
  issuer = "https://id.${zone}";
  apiKey = "vm-test-static-api-key-0123456789";
  password = "vm-test-app-password";
  targetPort = 9999; # plain HTTP listener on all interfaces: something to try to reach

  pki =
    pkgs:
    pkgs.runCommand "tasktrove-test-pki" { nativeBuildInputs = [ pkgs.openssl ]; } ''
      mkdir $out && cd $out
      openssl genrsa -traditional -out ca.key 2048
      openssl req -x509 -new -key ca.key -days 3650 -subj /CN=homelab-test-ca -out ca.crt \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
    '';
in
{
  name = "tasktrove";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ../modules/nixos/tasktrove.nix ];

      virtualisation = {
        memorySize = 3072;
        cores = 2;
        diskSize = 4096;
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
          environmentFile = pkgs.writeText "pocket-id.env" "ENCRYPTION_KEY=vm-test-encryption-key-0123456789";
          apiKeyFile = pkgs.writeText "pocket-id-api.env" "STATIC_API_KEY=${apiKey}";
        };
        tasktrove = {
          enable = true;
          environmentFile = pkgs.writeText "tasktrove.env" ''
            AUTH_SECRET=vm-test-auth-secret-0123456789abcdef
            TASKTROVE_PASSWORD=${password}
          '';
        };
        backup = {
          enable = true;
          passphraseFile = pkgs.writeText "borg-passphrase" "vm-test-passphrase";
        };
      };

      security.pki.certificateFiles = [ "${pki pkgs}/ca.crt" ];

      # The ACME placeholder (minica) signs with this CA instead of a fresh random one.
      systemd = {
        tmpfiles.rules = [
          "d /var/lib/acme/.minica 0755 acme acme -"
          "C /var/lib/acme/.minica/key.pem - - - - ${pki pkgs}/ca.key"
          "C /var/lib/acme/.minica/cert.pem - - - - ${pki pkgs}/ca.crt"
          "z /var/lib/acme/.minica/key.pem 0600 acme acme -"
          "z /var/lib/acme/.minica/cert.pem 0644 acme acme -"
        ];
        services.egress-target = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString targetPort}";
        };
      };

      environment.systemPackages = [ pkgs.jq ];
    };

  testScript =
    { nodes, ... }:
    let
      eth1 = (builtins.head nodes.machine.networking.interfaces.eth1.ipv4.addresses).address;
    in
    ''
      import json, re, urllib.parse, uuid

      tasks = "${tasks}"
      issuer = "${issuer}"
      callback = f"{tasks}/oauth2/callback"

      def https(jar, url, *args):
          """HTTPS as a browser on the host would send it: through Caddy, with a cookie jar."""
          return f"curl -sS --max-time 30 -b {jar} -c {jar} {' '.join(args)} '{url}'"

      def code(jar, url, *args):
          return machine.succeed(https(jar, url, "-o /dev/null -w '%{http_code} %{redirect_url}'", *args)).split(" ", 1)

      def pocket(method, path, data=None):
          body = f"-H 'Content-Type: application/json' --data '{json.dumps(data)}'" if data is not None else ""
          return json.loads(machine.succeed(
              f"curl -fsS -g --max-time 20 -X {method} -H 'X-API-Key: ${apiKey}' {body} http://127.0.0.1:1411/api{path}"
          ) or "null")

      def in_cgroup(unit, cmd):
          cg = machine.succeed(f"systemctl show {unit} -p ControlGroup --value").strip()
          return f"sh -c 'echo $$ > /sys/fs/cgroup{cg}/cgroup.procs && exec {cmd}'"

      def node_fetch(url):
          """A request from inside the container (distroless: node is the only tool)."""
          js = (f"fetch('{url}', {{signal: AbortSignal.timeout(5000)}})"
                ".then(r => {console.log(r.status); process.exit(0)},"
                " e => {console.log(String(e.cause && e.cause.code || e)); process.exit(1)})")
          return machine.execute(f"podman exec tasktrove /nodejs/bin/node -e \"{js}\"")

      def login(jar, user):
          """Pocket ID session through a one-time code, then the gate's OIDC flow; returns the callback's answer."""
          link = machine.succeed(f"homelab-login-code {user}")
          found = re.search(r"/lc/(\S+)", link)
          assert found, link
          machine.succeed(https(jar, f"{issuer}/api/one-time-access-token/{found.group(1)}", "-f -X POST -o /dev/null"))
          status, location = code(jar, f"{tasks}/oauth2/start?rd=/")
          assert status == "302" and location.startswith(issuer + "/authorize"), (status, location)
          status, location = code(jar, location)
          for _ in range(5):  # consent or other interaction steps, as the browser UI would complete them
              if location.startswith(callback):
                  break
              iid = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)["interaction"][0]
              session = json.loads(machine.succeed(https(jar, f"{issuer}/api/oidc/interactions/{iid}", "-f")))
              step = {"step": session["currentStep"], "scopes": session["scopes"]}
              done = json.loads(machine.succeed(https(
                  jar, f"{issuer}/api/oidc/interactions/{iid}/complete",
                  f"-f -H 'Content-Type: application/json' --data '{json.dumps(step)}'",
              )))
              location = done.get("redirectUrl", "")
              if location and not location.startswith(callback):
                  status, location = code(jar, location)
          assert location.startswith(callback), location
          return code(jar, location)

      def api(jar, method, path, data=None):
          body = f"-H 'Content-Type: application/json' --data '{json.dumps(data)}'" if data is not None else ""
          return json.loads(machine.succeed(https(jar, f"{tasks}/api/v1{path}", f"-f -X {method} {body}")))

      machine.wait_for_unit("identity-clients.service")
      machine.wait_for_unit("caddy.service")
      machine.wait_for_unit("oidc-gate-tasks.service")
      machine.wait_for_unit("tasktrove-setup.service")

      with subtest("setup: the app password was set from the env file, once"):
          machine.succeed("journalctl -u tasktrove-setup -o cat | grep -qx 'password set'")
          machine.succeed("systemctl restart tasktrove-setup.service")
          machine.succeed("journalctl -u tasktrove-setup -o cat | grep -qx 'password already set'")

      with subtest("gate: anonymous requests go to Pocket ID; only the PWA manifest and icons pass"):
          for path in ["/", "/api/v1/tasks", "/api/health", "/signin"]:
              status, location = code("/tmp/anon", tasks + path)
              assert status == "302" and location.startswith(f"{tasks}/oauth2/start?rd="), (path, status, location)
          manifest = json.loads(machine.succeed(https("/tmp/anon", f"{tasks}/manifest.webmanifest", "-f")))
          assert manifest["name"] == "TaskTrove" and manifest["display"] == "standalone", manifest
          for path in ["/apple-icon.png", "/web-app-manifest-192x192.png"]:
              assert code("/tmp/anon", tasks + path)[0] == "200", path
          status, location = code("/tmp/anon", f"{tasks}/oauth2/start?rd=/")
          assert status == "302" and location.startswith(issuer + "/authorize"), location
          query = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)
          assert query["client_id"] == ["gate-tasks"] and query["code_challenge_method"] == ["S256"], query
          assert "groups" in query["scope"][0].split() and "offline_access" in query["scope"][0].split(), query

      with subtest("gate: a group member gets through, a Pocket ID user outside the group does not"):
          group = pocket("POST", "/user-groups", {"name": "tasktrove", "friendlyName": "TaskTrove"})
          for name in ["alice", "bob"]:
              user = pocket("POST", "/users", {
                  "username": name, "email": f"{name}@${zone}", "emailVerified": False,
                  "firstName": name, "lastName": "Test", "displayName": name,
              })
              if name == "alice":
                  pocket("PUT", f"/user-groups/{group['id']}/users", {"userIds": [user["id"]]})
          status, location = login("/tmp/alice", "alice")
          assert status == "302" and location == f"{tasks}/", (status, location)
          assert machine.succeed("grep -c _oidc_gate /tmp/alice").strip() != "0"
          # Through the gate, the app itself answers: its own login page.
          status, location = code("/tmp/alice", f"{tasks}/")
          assert status in ("302", "307") and location == f"{tasks}/signin", (status, location)  # the public name, never localhost
          headers = machine.succeed(https("/tmp/alice", f"{tasks}/signin", "-f -D - -o /dev/null")).lower()
          assert "content-security-policy: default-src 'self'" in headers and "connect-src 'self'" in headers, headers
          status, _ = login("/tmp/bob", "bob")
          assert status == "403", f"bob (no group) got {status}"
          assert code("/tmp/bob", f"{tasks}/")[0] != "200"

      with subtest("app login behind the gate, a task through the API, kept across a restart"):
          assert code("/tmp/alice", f"{tasks}/api/v1/tasks")[0] == "401"  # the app's own login still applies
          csrf = json.loads(machine.succeed(https("/tmp/alice", f"{tasks}/api/auth/csrf", "-f")))["csrfToken"]
          status, location = code("/tmp/alice", f"{tasks}/api/auth/callback/credentials",
                                  f"--data-urlencode csrfToken={csrf} --data-urlencode password=${password}"
                                  f" --data-urlencode callbackUrl={tasks}/")
          assert status == "302" and "error" not in location and location.startswith(tasks), (status, location)
          task_id = str(uuid.uuid4())
          api("/tmp/alice", "POST", "/tasks", {
              "id": task_id, "title": "vm test task", "completed": False, "priority": 4,
              "labels": [], "subtasks": [], "comments": [], "createdAt": "2026-11-18T12:00:00.000Z",
              "recurringMode": "dueDate",
          })
          assert task_id in [t["id"] for t in api("/tmp/alice", "GET", "/tasks")["tasks"]]
          machine.succeed("systemctl restart podman-tasktrove.service")
          machine.wait_for_unit("tasktrove-setup.service")
          machine.wait_until_succeeds(https("/tmp/alice", f"{tasks}/api/v1/tasks", "-f -o /dev/null"), timeout=120)
          assert task_id in [t["id"] for t in api("/tmp/alice", "GET", "/tasks")["tasks"]], "task lost on restart"
          owner = machine.succeed("stat -c '%U %a' /var/lib/tasktrove/data/data.json").strip()
          assert owner.startswith("tasktrove "), owner

      with subtest("isolation: the container's namespace holds loopback only; it reaches neither network nor host"):
          links = machine.succeed("ip -n tasktrove -o link show | awk -F': ' '{print $2}'").split()
          assert links == ["lo"], links
          assert machine.succeed("ip -n tasktrove route show").strip() == "", "a route in the namespace"
          mode = machine.succeed("podman inspect tasktrove --format '{{.HostConfig.NetworkMode}}'").strip()
          assert mode == "ns:/run/netns/tasktrove", mode
          ports = machine.succeed("podman inspect tasktrove --format '{{json .HostConfig.PortBindings}}'").strip()
          assert ports in ("{}", "null"), ports
          machine.wait_for_unit("egress-target.service")
          machine.wait_until_succeeds("curl -fsS --max-time 5 -o /dev/null http://${eth1}:${toString targetPort}/")  # positive control
          ok, out = node_fetch("http://127.0.0.1:3000/api/health")  # node works in there
          assert ok == 0, out
          for target in ["http://${eth1}:${toString targetPort}/", "http://10.0.2.2/", "http://1.1.1.1/", "http://example.com/"]:
              ok, out = node_fetch(target)
              assert ok != 0, f"container reached {target}: {out}"
          # The app listens in its namespace only: nothing on the host's port 3000.
          machine.fail("curl -sS --max-time 5 -o /dev/null http://127.0.0.1:3000/")

      with subtest("isolation: loopback listeners; forward and gate reach only loopback"):
          for port in [3180, 4180]:
              listeners = machine.succeed(f"ss -ltnH 'sport = :{port}' | awk '{{print $4}}'").split()
              assert listeners == [f"127.0.0.1:{port}"], (port, listeners)
          target = "http://${eth1}:${toString targetPort}/"
          for unit, local in [("tasktrove-proxy", "http://127.0.0.1:3180/api/health"), ("oidc-gate-tasks", "http://127.0.0.1:4180/ping")]:
              machine.succeed(in_cgroup(unit, f"curl -fsS --max-time 5 -o /dev/null {local}"))
              machine.fail(in_cgroup(unit, f"curl -sS --max-time 5 -o /dev/null {target}"))
          netns = machine.succeed("readlink /proc/$(systemctl show tasktrove-proxy -p MainPID --value)/ns/net").strip()
          assert netns == machine.succeed("readlink /proc/$(podman inspect tasktrove --format '{{.State.Pid}}')/ns/net").strip(), \
              "the forward does not run in the container's namespace"

      with subtest("backup: the archive holds the consistent copy, not the live file, and it has the task"):
          machine.succeed("systemctl start borgbackup-job-local.service")
          archive = machine.succeed("borg-job-local list --last 1 --format '{archive}'").strip()
          paths = machine.succeed(f"borg-job-local list ::{archive} --format '{{path}}{{NL}}'").splitlines()
          assert "var/lib/tasktrove/snapshot/data.json" in paths, [p for p in paths if "tasktrove" in p]
          assert "var/lib/tasktrove/data/data.json" not in paths, "the live file was archived"
          print(machine.succeed("homelab-restore-test"))
          machine.succeed("systemctl stop podman-tasktrove.service && rm /var/lib/tasktrove/data/data.json")
          machine.succeed(f"cd / && borg-job-local extract ::{archive} var/lib/tasktrove/snapshot")
          machine.succeed("install -o tasktrove -g tasktrove -m 0640 /var/lib/tasktrove/snapshot/data.json /var/lib/tasktrove/data/data.json")
          machine.succeed("systemctl start podman-tasktrove.service")
          machine.wait_until_succeeds(https("/tmp/alice", f"{tasks}/api/v1/tasks", "-f -o /dev/null"), timeout=120)
          assert task_id in [t["id"] for t in api("/tmp/alice", "GET", "/tasks")["tasks"]], "task not restored"
    '';
}
