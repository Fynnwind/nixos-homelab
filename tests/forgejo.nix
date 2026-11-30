# VM test for homelab.forgejo: an OIDC login through a Pocket ID one-time code creates the account
# (group -> site admin), a repository is pushed over SSH (host OpenSSH, port 22) and HTTPS with an
# LFS object, the declared push mirror reaches a second Forgejo standing in for GitHub through the
# egress proxy (repository and LFS object, again on the next push), Forgejo reaches nothing else, and
# the admin's own SSH login still works. Node `mirror` is the stand-in; `lab` runs the homelab.
# One test CA signs everything: it is pre-seeded as the ACME placeholder's minica CA (so the lab's
# zone certificate chains to it) and signs the mirror's certificate; both nodes trust it.
_:

let
  zone = "home.test";
  gitHost = "git.${zone}";
  mirrorHost = "mirror.test";
  apiKey = "vm-test-static-api-key-0123456789";

  pki =
    pkgs:
    pkgs.runCommand "forgejo-test-pki"
      {
        nativeBuildInputs = [
          pkgs.openssl
          pkgs.openssh
        ];
      }
      ''
        mkdir $out && cd $out
        openssl genrsa -traditional -out ca.key 2048
        openssl req -x509 -new -key ca.key -days 3650 -subj /CN=homelab-test-ca -out ca.crt \
          -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
        openssl req -new -newkey rsa:2048 -nodes -keyout mirror.key -subj /CN=${mirrorHost} -out mirror.csr
        printf 'subjectAltName=DNS:${mirrorHost},DNS:other.test\n' >ext
        openssl x509 -req -in mirror.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 3650 \
          -extfile ext -out mirror.crt
        chmod 0444 mirror.key
        ssh-keygen -q -t ed25519 -N "" -C admin -f admin
        ssh-keygen -q -t ed25519 -N "" -C alice -f alice
      '';
in
{
  name = "forgejo";

  nodes = {
    lab =
      { nodes, pkgs, ... }:
      {
        imports = [ ../modules/nixos/forgejo.nix ];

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
          identity = {
            environmentFile = pkgs.writeText "pocket-id.env" "ENCRYPTION_KEY=vm-test-encryption-key-0123456789";
            apiKeyFile = pkgs.writeText "pocket-id-api.env" "STATIC_API_KEY=${apiKey}";
          };
          forgejo = {
            enable = true;
            mirrorHosts = [ mirrorHost ];
            # Written by the test script once the mirror's token exists (empty until then).
            mirrorEnvironmentFile = "/run/forgejo-mirror.env";
            pushMirrors."alice/repo" = {
              url = "https://${mirrorHost}/bob/repo.git";
              username = "bob";
            };
          };
        };

        networking = {
          hosts = {
            # A non-private address, so only the allowlist (not the proxy's private-range filter) decides.
            ${nodes.mirror.networking.primaryIPv6Address} = [
              mirrorHost
              "other.test"
            ];
          };
          firewall.allowedTCPPorts = [ 22 ]; # homelab.networking opens it on tailscale0
        };

        security.pki.certificateFiles = [ "${pki pkgs}/ca.crt" ];

        # The ACME placeholder (minica) signs with this CA instead of a fresh random one.
        systemd.tmpfiles.rules = [
          "d /var/lib/acme/.minica 0755 acme acme -"
          "C /var/lib/acme/.minica/key.pem - - - - ${pki pkgs}/ca.key"
          "C /var/lib/acme/.minica/cert.pem - - - - ${pki pkgs}/ca.crt"
          "z /var/lib/acme/.minica/key.pem 0600 acme acme -"
          "z /var/lib/acme/.minica/cert.pem 0644 acme acme -"
          "f /run/forgejo-mirror.env 0600 git git -"
        ];

        # As homelab.networking sets it on hosts: keys only.
        services.openssh.settings = {
          PasswordAuthentication = false;
          KbdInteractiveAuthentication = false;
          PermitRootLogin = "no";
        };
        users.users.admin = {
          isNormalUser = true;
          openssh.authorizedKeys.keyFiles = [ "${pki pkgs}/admin.pub" ];
        };

        environment.systemPackages = [
          pkgs.git
          pkgs.git-lfs
          pkgs.jq
        ];
      };

    # Stands in for GitHub: a second Forgejo behind Caddy at https://mirror.test.
    mirror =
      { nodes, pkgs, ... }:
      {
        virtualisation.memorySize = 1024;

        services = {
          forgejo = {
            enable = true;
            lfs.enable = true;
            settings.server = {
              DOMAIN = mirrorHost;
              ROOT_URL = "https://${mirrorHost}/";
              HTTP_ADDR = "127.0.0.1";
              HTTP_PORT = 3000;
            };
          };
          caddy = {
            enable = true;
            virtualHosts.${mirrorHost}.extraConfig = ''
              tls ${pki pkgs}/mirror.crt ${pki pkgs}/mirror.key
              reverse_proxy 127.0.0.1:3000
            '';
          };
        };

        networking = {
          firewall.allowedTCPPorts = [ 443 ];
          # The user's laptop view: the forge's name at the lab's address.
          hosts.${nodes.lab.networking.primaryIPAddress} = [ gitHost ];
        };

        security.pki.certificateFiles = [ "${pki pkgs}/ca.crt" ];

        environment.systemPackages = [
          pkgs.git
          pkgs.jq
        ];
      };
  };

  testScript =
    { nodes, ... }:
    let
      keys = pki nodes.lab.nixpkgs.pkgs;
      labForgejo = "${nodes.lab.services.forgejo.package}/bin/forgejo";
      mirrorForgejo = "${nodes.mirror.services.forgejo.package}/bin/forgejo";
    in
    ''
      import json, re, urllib.parse

      issuer = "https://id.${zone}"
      git_url = "https://${gitHost}"
      callback = f"{git_url}/user/oauth2/pocket-id/callback"
      jar = "/tmp/cookies"

      def https(url, *args):
          """HTTPS as a browser on the lab host: through Caddy, with the shared cookie jar."""
          return f"curl -sS --max-time 30 -b {jar} -c {jar} {' '.join(args)} '{url}'"

      def pocket(method, path, data=None):
          body = f"-H 'Content-Type: application/json' --data '{json.dumps(data)}'" if data is not None else ""
          return json.loads(lab.succeed(
              f"curl -fsS --max-time 20 -X {method} -H 'X-API-Key: ${apiKey}' {body} http://127.0.0.1:1411/api{path}"
          ) or "null")

      def cli(machine, exe, user, args):
          return machine.succeed(
              f"runuser -u {user} -- env HOME=/var/lib/forgejo FORGEJO_WORK_DIR=/var/lib/forgejo"
              f" FORGEJO_CUSTOM=/var/lib/forgejo/custom {exe} {args}"
          )

      def api(machine, base, token, method, path, data=None):
          body = f"-H 'Content-Type: application/json' --data '{json.dumps(data)}'" if data is not None else ""
          out = machine.succeed(
              f"curl -fsS --max-time 30 -X {method} -H 'Authorization: token {token}' {body} {base}/api/v1{path}"
          )
          return json.loads(out or "null")

      def in_cgroup(unit, cmd):
          cg = lab.succeed(f"systemctl show {unit} -p ControlGroup --value").strip()
          return f"sh -c 'echo $$ > /sys/fs/cgroup{cg}/cgroup.procs && exec {cmd}'"

      start_all()
      lab.wait_for_unit("identity-clients.service")
      lab.wait_for_unit("forgejo.service")
      lab.wait_for_unit("caddy.service")
      mirror.wait_for_unit("forgejo.service")
      mirror.wait_for_unit("caddy.service")
      lab.wait_until_succeeds("curl -fsS --max-time 5 https://${gitHost}/api/healthz")

      # -n: ssh must not read stdin, which is the test driver's command channel.
      ssh_opts = "-n -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes"
      git_ssh = "ssh " + ssh_opts.removeprefix("-n ")  # git talks to ssh over its stdin
      mirror.succeed(
          "install -d -m 0700 /root/.ssh"
          " && install -m 0600 ${keys}/admin /root/.ssh/admin"
          " && install -m 0600 ${keys}/alice /root/.ssh/alice"
      )

      with subtest("admin SSH: the admin logs in with a key; the git account only takes Forgejo's keys"):
          mirror.wait_for_open_port(22, "${gitHost}")
          assert mirror.succeed(f"ssh {ssh_opts} -i /root/.ssh/admin admin@${gitHost} whoami").strip() == "admin"
          mirror.fail(f"ssh {ssh_opts} -i /root/.ssh/admin git@${gitHost} true")
          mirror.fail(f"ssh {ssh_opts} -i /root/.ssh/alice admin@${gitHost} true")

      with subtest("login page: no password form, no sign-up; the source was made at start"):
          page = lab.succeed(https(f"{git_url}/user/login"))
          assert 'name="password"' not in page, "password form is shown"
          assert "/user/oauth2/pocket-id" in page, "no OIDC button"
          lab.succeed("journalctl -u forgejo -o cat | grep -q 'OIDC: source pocket-id created'")

      with subtest("OIDC: one-time code at Pocket ID, auto-registration, group -> site admin"):
          user = pocket("POST", "/users", {
              "username": "alice", "email": "alice@${zone}", "emailVerified": True,
              "firstName": "Alice", "lastName": "Test", "displayName": "Alice Test",
          })
          group = pocket("POST", "/user-groups", {"name": "forgejo-admins", "friendlyName": "Forgejo admins"})
          pocket("PUT", f"/user-groups/{group['id']}/users", {"userIds": [user["id"]]})
          link = lab.succeed("homelab-login-code alice")
          found = re.search(r"/lc/(\S+)", link)
          assert found, link
          token = found.group(1)
          lab.succeed(https(f"{issuer}/api/one-time-access-token/{token}", "-f -X POST -o /dev/null"))

          location = lab.succeed(https(f"{git_url}/user/oauth2/pocket-id", "-o /dev/null -w '%{redirect_url}'")).strip()
          assert location.startswith(issuer + "/authorize"), location
          location = lab.succeed(https(location, "-o /dev/null -w '%{redirect_url}'")).strip()
          for _ in range(5):  # consent or other interaction steps, as the browser UI would complete them
              if location.startswith(callback):
                  break
              iid = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)["interaction"][0]
              session = json.loads(lab.succeed(https(f"{issuer}/api/oidc/interactions/{iid}", "-f")))
              step = {"step": session["currentStep"], "scopes": session["scopes"]}
              done = json.loads(lab.succeed(https(
                  f"{issuer}/api/oidc/interactions/{iid}/complete",
                  f"-f -H 'Content-Type: application/json' --data '{json.dumps(step)}'",
              )))
              location = done.get("redirectUrl", "")
              if location and not location.startswith(callback):
                  location = lab.succeed(https(location, "-o /dev/null -w '%{redirect_url}'")).strip()
          assert location.startswith(callback), location
          lab.succeed(https(location, "-f -o /dev/null"))
          assert lab.succeed(https(f"{git_url}/user/settings", "-o /dev/null -w '%{http_code}'")).strip() == "200", \
              "not logged in after the callback"

          users = cli(lab, "${labForgejo}", "git", "admin user list")
          row = [l.split() for l in users.splitlines() if " alice " in f" {l} "]
          assert row, users
          assert "true" in row[0][4].lower(), f"alice is not a site admin: {users}"

      with subtest("repository: push over SSH (port 22) and HTTPS, with an LFS object"):
          alice = cli(lab, "${labForgejo}", "git",
                      "admin user generate-access-token --username alice --token-name vm --scopes all --raw").strip()
          api(lab, git_url, alice, "POST", "/user/keys", {"title": "alice", "key": lab.succeed("cat ${keys}/alice.pub").strip()})
          api(lab, git_url, alice, "POST", "/user/repos", {"name": "repo", "private": True, "default_branch": "main"})

          greeting = mirror.execute(f"ssh {ssh_opts} -i /root/.ssh/alice git@${gitHost} 2>&1")[1]
          assert "successfully authenticated" in greeting and "alice" in greeting, greeting

          mirror.succeed(
              "git -c init.defaultBranch=main init -q /tmp/repo && cd /tmp/repo"
              " && git -c user.name=alice -c user.email=alice@${zone} commit -q --allow-empty -m 'over ssh'"
              f" && GIT_SSH_COMMAND='{git_ssh} -i /root/.ssh/alice' git push -q git@${gitHost}:alice/repo.git main"
          )
          lab.succeed(
              f"git clone -q https://alice:{alice}@${gitHost}/alice/repo.git /tmp/work && cd /tmp/work"
              " && git lfs install --local && git lfs track '*.bin' && head -c 1048576 /dev/urandom >big.bin"
              " && git add .gitattributes big.bin"
              " && git -c user.name=alice -c user.email=alice@${zone} commit -q -m 'over https, with lfs'"
              " && git push -q origin main"
          )
          lfs_sha = lab.succeed("sha256sum /tmp/work/big.bin").split()[0]
          head = lab.succeed("git -C /tmp/work rev-parse HEAD").strip()
          assert lab.succeed(
              f"curl -fsS -H 'Authorization: token {alice}' {git_url}/api/v1/repos/alice/repo/media/big.bin | sha256sum"
          ).split()[0] == lfs_sha, "LFS object not stored"

      with subtest("push mirror: declared, created through the API, pushed through the proxy (with LFS)"):
          # Missing pieces are skipped, not failures: at boot alice did not exist; now the token is missing.
          lab.wait_until_succeeds("journalctl -u forgejo-push-mirrors -o cat | grep -q 'owner alice is not a Forgejo user yet: skipped'", timeout=60)
          lab.succeed("systemctl restart forgejo-push-mirrors.service")
          lab.succeed("journalctl -u forgejo-push-mirrors -o cat | grep -q 'GITHUB_TOKEN is not set'")
          cli(mirror, "${mirrorForgejo}", "forgejo",
              "admin user create --username bob --email bob@${mirrorHost} --random-password --must-change-password=false")
          bob = cli(mirror, "${mirrorForgejo}", "forgejo",
                    "admin user generate-access-token --username bob --token-name vm --scopes all --raw").strip()
          api(mirror, "http://127.0.0.1:3000", bob, "POST", "/user/repos", {"name": "repo", "default_branch": "main"})

          lab.succeed(f"echo 'GITHUB_TOKEN={bob}' >/run/forgejo-mirror.env")
          lab.succeed("systemctl restart forgejo-push-mirrors.service")
          lab.succeed("journalctl -u forgejo-push-mirrors -o cat | grep -q 'alice/repo -> https://${mirrorHost}/bob/repo.git: created'")

          mirror.wait_until_succeeds(
              f"curl -fsS -H 'Authorization: token {bob}' http://127.0.0.1:3000/api/v1/repos/bob/repo/branches/main"
              f" | jq -e '.commit.id == \"{head}\"'", timeout=120)
          assert mirror.succeed(
              f"curl -fsS -H 'Authorization: token {bob}' http://127.0.0.1:3000/api/v1/repos/bob/repo/media/big.bin | sha256sum"
          ).split()[0] == lfs_sha, "LFS object not mirrored"

      with subtest("push mirror: idempotent across restarts, follows the next push"):
          lab.succeed("systemctl restart forgejo-push-mirrors.service")
          lab.succeed("journalctl -u forgejo-push-mirrors -o cat | grep -q 'alice/repo -> https://${mirrorHost}/bob/repo.git: in place'")
          assert len(api(lab, git_url, alice, "GET", "/repos/alice/repo/push_mirrors")) == 1
          lab.succeed(
              "cd /tmp/work && git -c user.name=alice -c user.email=alice@${zone} commit -q --allow-empty -m next"
              " && git push -q origin main"
          )
          head = lab.succeed("git -C /tmp/work rev-parse HEAD").strip()
          mirror.wait_until_succeeds(
              f"curl -fsS -H 'Authorization: token {bob}' http://127.0.0.1:3000/api/v1/repos/bob/repo/branches/main"
              f" | jq -e '.commit.id == \"{head}\"'", timeout=120)

      with subtest("isolation: loopback listener; no egress but the proxy, the proxy only to the allowlist"):
          # By PID: the process name is the Nix wrapper's, not "forgejo".
          pid = lab.succeed("systemctl show forgejo -p MainPID --value").strip()
          listeners = lab.succeed(f"ss -ltunpH | grep 'pid={pid},' | awk '{{print $5}}'").split()
          assert listeners == ["127.0.0.1:3000"], listeners
          target = "https://${mirrorHost}/api/healthz"
          lab.succeed(f"curl -fsS --max-time 5 -o /dev/null {target}")  # positive control: the host reaches it
          lab.succeed(in_cgroup("forgejo", "curl -fsS --max-time 5 -o /dev/null http://127.0.0.1:3000/api/healthz"))
          lab.fail(in_cgroup("forgejo", f"curl -sS --noproxy * --max-time 5 -o /dev/null {target}"))
          lab.fail(in_cgroup("forgejo", "curl -sS --max-time 5 -o /dev/null http://${nodes.mirror.networking.primaryIPAddress}:443/"))
          lab.succeed(in_cgroup("forgejo", f"curl -fsS --max-time 10 -x http://127.0.0.1:8889 -o /dev/null {target}"))
          # curl fails when CONNECT is refused; the code it saw is still printed.
          code = lab.execute(in_cgroup("forgejo",
              "curl -s --max-time 10 -x http://127.0.0.1:8889 -o /dev/null -w %{http_connect} https://other.test/"))[1].strip()
          assert code == "403", f"proxy answered {code} for a name off the allowlist"

      with subtest("admin SSH still works at the end"):
          assert mirror.succeed(f"ssh {ssh_opts} -i /root/.ssh/admin admin@${gitHost} whoami").strip() == "admin"
    '';
}
