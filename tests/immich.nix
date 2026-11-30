# VM test for homelab.immich: the pinned images start from the store (no registry), Immich answers
# through Caddy, logins go through Pocket ID only (web and the app's custom-scheme callback; a group's
# custom claim makes an admin; the quota applies), an uploaded image is processed by the ML service
# with the build-time models (thumbnail, CLIP search, faces and OCR run, nothing downloaded), both
# containers reach loopback only although they share the host network, and the backup holds the
# originals and a database dump that restores with its extensions, without the regenerable folders.
_:

let
  zone = "home.test";
  photos = "https://photos.${zone}";
  issuer = "https://id.${zone}";
  apiKey = "vm-test-static-api-key-0123456789";
  targetPort = 8000;
  quotaGiB = 20;

  # A photo-like test image: a gradient with a word on it (for OCR), made at build time.
  testImage =
    pkgs:
    pkgs.runCommand "immich-test-image" { nativeBuildInputs = [ pkgs.imagemagick ]; } ''
      mkdir $out
      magick -size 1200x800 gradient:'#d02020'-'#2040d0' \
        -font ${pkgs.dejavu_fonts}/share/fonts/truetype/DejaVuSans-Bold.ttf -pointsize 140 -fill white \
        -annotate +120+450 'HOMELAB' -quality 90 $out/test.jpg
    '';

  # The zone's certificate is the ACME placeholder (Let's Encrypt is unreachable), signed by this CA,
  # which the host trusts: so do curl here and, through the host bundle it mounts, the Immich server.
  testCa =
    pkgs:
    pkgs.runCommand "immich-test-ca" { nativeBuildInputs = [ pkgs.openssl ]; } ''
      mkdir $out && cd $out
      openssl genrsa -traditional -out ca.key 2048
      openssl req -x509 -new -key ca.key -days 3650 -subj /CN=homelab-test-ca -out ca.crt \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
    '';
in
{
  name = "immich";

  nodes.lab =
    { pkgs, ... }:
    {
      imports = [ ../modules/nixos/immich.nix ];

      virtualisation = {
        memorySize = 3584;
        cores = 2;
        diskSize = 12288; # both images loaded into podman's storage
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
        immich = {
          enable = true;
          inherit quotaGiB;
        };
        backup = {
          enable = true;
          passphraseFile = pkgs.writeText "borg-passphrase" "vm-test-passphrase";
        };
      };

      environment.systemPackages = [ pkgs.jq ];

      security.pki.certificateFiles = [ "${testCa pkgs}/ca.crt" ];

      # The ACME placeholder (minica) signs with this CA instead of a fresh random one.
      systemd.tmpfiles.rules = [
        "d /var/lib/acme/.minica 0755 acme acme -"
        "C /var/lib/acme/.minica/key.pem - - - - ${testCa pkgs}/ca.key"
        "C /var/lib/acme/.minica/cert.pem - - - - ${testCa pkgs}/ca.crt"
        "z /var/lib/acme/.minica/key.pem 0600 acme acme -"
        "z /var/lib/acme/.minica/cert.pem 0644 acme acme -"
      ];

      # Stands in for the internet: an HTTP server on the VM's own LAN address.
      systemd.services.egress-target = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString targetPort}";
      };
    };

  testScript =
    { nodes, ... }:
    let
      eth1 = (builtins.head nodes.lab.networking.interfaces.eth1.ipv4.addresses).address;
      image = "${testImage nodes.lab.nixpkgs.pkgs}/test.jpg";
    in
    ''
      import base64, hashlib, json, re, secrets, urllib.parse

      photos = "${photos}"
      issuer = "${issuer}"
      target = "http://${eth1}:${toString targetPort}/"

      def sh(cmd):
          return lab.succeed(cmd).strip()

      def curl(url, *args, jar="/tmp/cookies"):
          """HTTPS through Caddy; zone names resolve to 127.0.0.1 on the host (homelab.ingress)."""
          return f"curl -sS --max-time 60 -b {jar} -c {jar} {' '.join(args)} '{url}'"

      def api(method, path, data=None, token=None, jar="/tmp/cookies", expect_ok=True):
          args = [f"-X {method}", "-H 'Content-Type: application/json'"]
          if data is not None:
              args.append(f"--data '{json.dumps(data)}'")
          if token:
              args.append(f"-H 'Authorization: Bearer {token}'")
          if expect_ok:
              args.append("-f")
          out = sh(curl(f"{photos}/api{path}", *args, jar=jar))
          return json.loads(out) if out else None

      def pocket(method, path, data=None):
          body = f"-H 'Content-Type: application/json' --data '{json.dumps(data)}'" if data is not None else ""
          return json.loads(sh(
              f"curl -fsS --max-time 20 -X {method} -H 'X-API-Key: ${apiKey}' {body} http://127.0.0.1:1411/api{path}"
          ) or "null")

      def redirect(url, jar):
          """The Location header, as sent: curl's %{redirect_url} is empty for the app's custom scheme."""
          headers = sh(curl(url, "-o /dev/null -D -", jar=jar))
          found = re.search(r"^location:\s*(\S+)", headers, re.IGNORECASE | re.MULTILINE)
          return urllib.parse.urljoin(url, found.group(1)) if found else ""

      def follow_to(location, prefix, jar):
          """Walks Pocket ID's authorize redirects and interaction steps until `prefix` (the callback)."""
          location = redirect(location, jar)
          for _ in range(5):
              if location.startswith(prefix):
                  return location
              iid = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)["interaction"][0]
              session = json.loads(sh(curl(f"{issuer}/api/oidc/interactions/{iid}", "-f", jar=jar)))
              step = {"step": session["currentStep"], "scopes": session["scopes"]}
              done = json.loads(sh(curl(
                  f"{issuer}/api/oidc/interactions/{iid}/complete",
                  f"-f -H 'Content-Type: application/json' --data '{json.dumps(step)}'", jar=jar,
              )))
              location = done.get("redirectUrl", "")
              if location and not location.startswith(prefix):
                  location = redirect(location, jar)
          assert location.startswith(prefix), location
          return location

      def login_code(user, jar):
          """A Pocket ID session for `user` in `jar`, through a one-time code (as `just login-code`)."""
          link = sh(f"homelab-login-code {user}")
          found = re.search(r"/lc/(\S+)", link)
          assert found, link
          sh(curl(f"{issuer}/api/one-time-access-token/{found.group(1)}", "-f -X POST -o /dev/null", jar=jar))

      def unit_pids(unit):
          cg = sh(f"systemctl show {unit} -p ControlGroup --value")
          return set(sh(f"find /sys/fs/cgroup{cg} -name cgroup.procs -exec cat {{}} +").split())

      def in_container(name, cmd):
          return f"podman exec {name} {cmd}"

      node_fetch = ("node -e \"fetch(process.argv[1], {{signal: AbortSignal.timeout(5000)}})"
                    ".then(r => process.exit(r.ok ? 0 : 2), () => process.exit(1))\" {}")
      py_fetch = "python3 -c \"import sys, urllib.request; urllib.request.urlopen(sys.argv[1], timeout=5)\" {}"

      start_all()
      lab.wait_for_unit("identity-clients.service")
      lab.wait_for_unit("immich-db-init.service")
      lab.wait_for_unit("immich-machine-learning.service")
      lab.wait_for_unit("immich-server.service")
      lab.wait_for_unit("caddy.service")
      lab.wait_until_succeeds(f"curl -fsS --max-time 5 {photos}/api/server/ping | grep -q pong", timeout=600)

      with subtest("images: loaded from the store, pinned version, no registry"):
          images = sh("podman images --format '{{.Repository}}:{{.Tag}}'").split()
          assert "ghcr.io/immich-app/immich-server:v3.4.1-7c489add298f" in images, images
          assert "ghcr.io/immich-app/immich-machine-learning:v3.4.1-8adebf414256" in images, images
          assert len(images) == 2, images  # the untagged load name is gone
          assert json.loads(sh(f"curl -fsS {photos}/api/server/version"))["major"] == 3

      with subtest("config: OIDC only, no admin sign-up, phone-home and map off"):
          features = api("GET", "/server/features")
          assert features["oauth"] and not features["passwordLogin"], features
          assert not features["map"], features
          code = sh(curl(f"{photos}/api/auth/admin-sign-up", "-o /dev/null -w '%{http_code}'",
                         "-H 'Content-Type: application/json'",
                         """--data '{"email": "x@${zone}", "password": "x", "name": "x"}'"""))
          assert code.startswith("4"), f"admin sign-up answered {code}"
          sh("test \"$(stat -c '%U %a' /run/immich-server/config.json)\" = 'immich 400'")

      with subtest("OIDC (web): Pocket ID login, auto-registration, group claim -> admin, quota"):
          alice = pocket("POST", "/users", {
              "username": "alice", "email": "alice@${zone}", "emailVerified": True,
              "firstName": "Alice", "lastName": "Test", "displayName": "Alice Test",
          })
          group = pocket("POST", "/user-groups", {"name": "immich-admins", "friendlyName": "Immich admins"})
          pocket("PUT", f"/user-groups/{group['id']}/users", {"userIds": [alice["id"]]})
          pocket("PUT", f"/custom-claims/user-group/{group['id']}", [{"key": "immich_role", "value": "admin"}])
          login_code("alice", "/tmp/cookies")

          url = api("POST", "/oauth/authorize", {"redirectUri": f"{photos}/auth/login"})["url"]
          assert url.startswith(issuer + "/authorize"), url
          callback = follow_to(url, f"{photos}/auth/login", "/tmp/cookies")
          session = api("POST", "/oauth/callback", {"url": callback})
          token = session["accessToken"]
          me = api("GET", "/users/me", token=token)
          assert me["isAdmin"], me
          assert me["quotaSizeInBytes"] == ${toString quotaGiB} * 1024**3, me

      with subtest("OIDC (app): the custom-scheme callback is accepted, PKCE from the client"):
          sh("rm -f /tmp/app-cookies")
          login_code("alice", "/tmp/app-cookies")
          verifier = secrets.token_urlsafe(48)
          challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
          state = secrets.token_urlsafe(16)
          url = api("POST", "/oauth/authorize", {
              "redirectUri": "app.immich:///oauth-callback", "state": state, "codeChallenge": challenge,
          }, jar="/tmp/app-cookies")["url"]
          callback = follow_to(url, "app.immich:///oauth-callback", "/tmp/app-cookies")
          app = api("POST", "/oauth/callback", {"url": callback, "state": state, "codeVerifier": verifier},
                    jar="/tmp/app-cookies")
          assert app["userId"] == session["userId"], (app, session)

      with subtest("upload: thumbnail, CLIP search, faces and OCR with the build-time models"):
          asset = json.loads(sh(curl(
              f"{photos}/api/assets", "-f", f"-H 'Authorization: Bearer {token}'",
              "-F assetData=@${image}", "-F fileCreatedAt=2026-11-18T10:00:00Z",
              "-F fileModifiedAt=2026-11-18T10:00:00Z",
          )))
          aid = asset["id"]
          # Every queue drains (no job stuck or failed by a missing model).
          lab.wait_until_succeeds(
              f"curl -fsS -H 'Authorization: Bearer {token}' {photos}/api/queues"
              " | jq -e 'all(.[]; .statistics.active == 0 and .statistics.waiting == 0 and .statistics.delayed == 0)'",
              timeout=600)
          sh(curl(f"{photos}/api/assets/{aid}/thumbnail?size=thumbnail", "-f -o /tmp/thumb",
                  f"-H 'Authorization: Bearer {token}'"))
          assert int(sh("stat -c %s /tmp/thumb")) > 0
          hits = api("POST", "/search/smart", {"query": "a red and blue gradient"}, token=token)
          assert any(a["id"] == aid for a in hits["assets"]["items"]), hits
          log = sh("journalctl -u immich-machine-learning -o cat")
          for model in ["ViT-B-32__openai", "buffalo_l", "PP-OCRv5_mobile"]:
              assert re.search(rf"[Ll]oading .*'{model}'", log), f"{model} never loaded:\n{log}"
          assert "Downloading" not in log, log
          # The originals land in the storage template's tree (library/<label>/<year>/...).
          lab.wait_until_succeeds("find /var/lib/immich/library -name '*.jpg' | grep -q 2026")

      with subtest("isolation: loopback listeners, payload in the unit's cgroup, no egress from either container"):
          for name in ["immich-server", "immich-machine-learning"]:
              cgroup = sh(f"podman inspect -f '{{{{.State.CgroupPath}}}}' {name}")
              assert f"/system.slice/{name}.service/" in cgroup, cgroup
              pids = unit_pids(f"{name}.service")
              listeners = [l.split() for l in sh("ss -ltnpH").splitlines()]
              mine = [l[3] for l in listeners if any(f"pid={p}," in l[-1] for p in pids)]
              assert mine and all(a.startswith("127.0.0.1:") for a in mine), (name, mine)
          lab.wait_until_succeeds(f"curl -fsS --max-time 5 -o /dev/null {target}")  # positive control: the host
          # Positive controls inside: Immich itself, and Pocket ID through Caddy with the host's CA.
          sh(in_container("immich-server", node_fetch.format("http://127.0.0.1:2283/api/server/ping")))
          sh(in_container("immich-server", node_fetch.format(f"{issuer}/.well-known/openid-configuration")))
          sh(in_container("immich-machine-learning", py_fetch.format("http://127.0.0.1:3003/ping")))
          lab.fail(in_container("immich-server", node_fetch.format(target)))
          lab.fail(in_container("immich-machine-learning", py_fetch.format(target)))
          # Negative control: the same filter on a transient unit; with oci-containers' default
          # (--cgroups=enabled) the payload lands in machine.slice and gets out, with split it does not.
          ml_ref = sh("podman inspect -f '{{.ImageName}}' immich-machine-learning")
          def probe(mode):
              return ("systemd-run --quiet --wait --pipe --collect -p IPAddressDeny=any -p IPAddressAllow=localhost"
                      f" -p RestrictNetworkInterfaces=lo -p Delegate=yes -- podman run --rm --network=host"
                      f" --cgroups={mode} --entrypoint python3 {ml_ref} -c"
                      f" 'import urllib.request; urllib.request.urlopen(\"{target}\", timeout=5)'")
          lab.succeed(probe("enabled"))
          lab.fail(probe("split"))
          assert sh("podman exec immich-server id -u") == "380"
          assert sh("podman exec immich-machine-learning id -u") == "381"

      with subtest("backup: originals and dump in, regenerable folders out; the dump restores"):
          lab.succeed("systemctl start borgbackup-job-local.service")
          archive = sh("borg-job-local list --last 1 --format '{archive}'")
          paths = sh(f"borg-job-local list ::{archive} --format '{{path}}{{NL}}'").splitlines()
          assert "homelab-backup/postgres/immich.dump" in paths
          assert any(p.startswith("var/lib/immich/library/") and p.endswith(".jpg") for p in paths), paths
          assert not any(p.startswith(("var/lib/immich/thumbs/", "var/lib/immich/encoded-video/")) for p in paths)
          out = sh("homelab-restore-test")
          print(out)
          assert "FAIL" not in out, out
          sh(f"cd /tmp && borg-job-local extract ::{archive} homelab-backup/postgres/immich.dump")
          sh("runuser -u postgres -- createdb immich_restore")
          sh("runuser -u postgres -- pg_restore --exit-on-error --no-owner --dbname=immich_restore"
             " < /tmp/homelab-backup/postgres/immich.dump")
          assert sh("runuser -u postgres -- psql -tA -d immich_restore -c 'SELECT count(*) FROM asset'") == "1"

      with subtest("restore drill: without thumbs and transcodes the server still starts"):
          lab.succeed("systemctl stop immich-server.service")
          lab.succeed("rm -rf /var/lib/immich/thumbs /var/lib/immich/encoded-video")
          lab.succeed("systemctl start immich-server.service")
          lab.wait_until_succeeds(f"curl -fsS --max-time 5 {photos}/api/server/ping | grep -q pong", timeout=300)
          assert api("GET", f"/assets/{aid}", token=token)["id"] == aid
          lab.fail("systemctl is-failed immich-server.service")
          # The image was loaded once, at the first start, not again at the restart.
          assert sh("journalctl -u immich-server -o cat | grep -c '^Loaded image'") == "1"
    '';
}
