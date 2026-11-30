# VM test for homelab.identity: Pocket ID behind the zone's ingress, a declared client reconciled
# idempotently (and healed when its secret file is lost), the full authorization-code flow with PKCE
# logged in through a one-time login code (no passkey), the token's claims, revocation on code
# replay, and no egress from the unit. The zone's certificate is the ACME placeholder (Let's Encrypt
# is unreachable), so clients use -k as in tests/ingress.nix.
_:

let
  zone = "home.test";
  issuer = "https://id.${zone}";
  redirectUri = "https://app.${zone}/callback";
  apiKey = "vm-test-static-api-key-0123456789";
  targetPort = 9999; # plain HTTP listener on eth1: something non-loopback to try to reach
in
{
  name = "identity";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ../modules/nixos/identity.nix ];

      virtualisation.memorySize = 2048;

      homelab = {
        ingress = {
          inherit zone;
          acme = {
            dnsProvider = "desec";
            environmentFile = pkgs.writeText "acme-dns.env" "DESEC_TOKEN=vm-test"; # never used: no network
          };
        };
        identity = {
          enable = true;
          # Test values inline (no agenix in VM tests).
          environmentFile = pkgs.writeText "pocket-id.env" "ENCRYPTION_KEY=vm-test-encryption-key-0123456789";
          apiKeyFile = pkgs.writeText "pocket-id-api.env" "STATIC_API_KEY=${apiKey}";
          clients.app = {
            redirectUris = [ redirectUri ];
            pkce = true;
            owner = "app";
          };
        };
      };

      users = {
        users.app = {
          isSystemUser = true;
          group = "app";
        };
        groups.app = { };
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
      import base64, hashlib, json, re, secrets, urllib.parse

      issuer = "${issuer}"
      redirect_uri = "${redirectUri}"
      jar = "/tmp/cookies"

      def https(path, *args):
          """HTTPS through Caddy on loopback, as browsers and app servers reach the issuer."""
          return (f"curl -sSk --max-time 20 --resolve id.${zone}:443:127.0.0.1 -b {jar} -c {jar}"
                  f" {' '.join(args)} '{issuer}{path}'")

      def api(method, path, data=None):
          body = f"-H 'Content-Type: application/json' --data '{json.dumps(data)}'" if data is not None else ""
          return json.loads(machine.succeed(
              f"curl -fsS -g --max-time 20 -X {method} -H 'X-API-Key: ${apiKey}' {body} http://127.0.0.1:1411/api{path}"
          ) or "null")

      def clients():
          return api("GET", "/oidc/clients?pagination[limit]=100")["data"]

      def b64url_json(segment):
          return json.loads(base64.urlsafe_b64decode(segment + "=" * (-len(segment) % 4)))

      def in_cgroup(unit, cmd):
          cg = machine.succeed(f"systemctl show {unit} -p ControlGroup --value").strip()
          return f"sh -c 'echo $$ > /sys/fs/cgroup{cg}/cgroup.procs && exec {cmd}'"

      def reconciled():
          """Restart Pocket ID; identity-clients follows (PartOf) and reports the client again."""
          before = machine.succeed("journalctl -u identity-clients -o cat | grep -c '^app: ' || true").strip()
          machine.succeed("systemctl restart pocket-id.service")
          machine.wait_until_succeeds(
              f"test $(journalctl -u identity-clients -o cat | grep -c '^app: ') -gt {before}"
              " && systemctl is-active identity-clients.service",
              timeout=120,
          )

      machine.wait_for_unit("caddy.service")
      machine.wait_for_unit("identity-clients.service")

      with subtest("discovery through Caddy, issuer = its URL"):
          conf = json.loads(machine.succeed(https("/.well-known/openid-configuration", "-f")))
          assert conf["issuer"] == issuer, conf["issuer"]
          assert conf["authorization_endpoint"].startswith(issuer + "/"), conf["authorization_endpoint"]
          assert "S256" in conf.get("code_challenge_methods_supported", []), conf

      with subtest("declared client: exists once, secret file for its owner, idempotent across restarts"):
          app = [c for c in clients() if c["id"] == "app"]
          assert len(app) == 1, app
          assert app[0]["callbackURLs"] == [redirect_uri], app
          assert app[0]["pkceEnabled"] and not app[0]["isPublic"], app
          assert machine.succeed("stat -c '%U %a' /var/lib/identity-clients/app/secret").strip() == "app 400"
          secret = machine.succeed("cat /var/lib/identity-clients/app/secret")
          reconciled()
          assert [c["id"] for c in clients()].count("app") == 1
          assert machine.succeed("cat /var/lib/identity-clients/app/secret") == secret, "secret rotated on restart"
          machine.succeed("journalctl -u identity-clients -o cat | grep -q '^app: secret in place'")

      with subtest("a lost secret file is regenerated and pushed, the old secret stops working"):
          machine.succeed("rm /var/lib/identity-clients/app/secret")
          reconciled()
          new = machine.succeed("cat /var/lib/identity-clients/app/secret")
          assert new != secret
          stored = api("GET", "/oidc/clients/app/secrets")
          assert len(stored) == 1 and stored[0]["prefix"] == new[:4], stored
          old_secret, secret = secret, new

      with subtest("a client made in the admin UI is left alone"):
          api("POST", "/oidc/clients", {"id": "manual", "name": "manual", "callbackURLs": [redirect_uri]})
          reconciled()
          assert "manual" in [c["id"] for c in clients()]

      with subtest("authorization code flow with PKCE, logged in through a one-time login code"):
          user = api("POST", "/users", {
              "username": "alice", "email": "alice@${zone}", "emailVerified": True,
              "firstName": "Alice", "lastName": "Test", "displayName": "Alice Test",
          })
          link = machine.succeed("homelab-login-code alice")
          found = re.search(r"/lc/(\S+)", link)
          assert found, link
          token = found.group(1)
          machine.succeed(https(f"/api/one-time-access-token/{token}", "-f -X POST -o /dev/null"))

          verifier = secrets.token_urlsafe(48)
          challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
          # state and nonce: at least 8 characters, or Pocket ID (fosite) rejects them as too weak.
          query = urllib.parse.urlencode({
              "client_id": "app", "response_type": "code", "scope": "openid profile email",
              "redirect_uri": redirect_uri, "state": "state-0123456789", "nonce": "nonce-0123456789",
              "code_challenge": challenge, "code_challenge_method": "S256",
          })
          location = machine.succeed(https(f"/authorize?{query}", "-o /dev/null -w '%{redirect_url}'")).strip()
          for _ in range(5):  # consent or other interaction steps, as the browser UI would complete them
              if location.startswith(redirect_uri):
                  break
              iid = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)["interaction"][0]
              session = json.loads(machine.succeed(https(f"/api/oidc/interactions/{iid}", "-f")))
              step = {"step": session["currentStep"], "scopes": session["scopes"]}
              done = json.loads(machine.succeed(https(
                  f"/api/oidc/interactions/{iid}/complete",
                  f"-f -H 'Content-Type: application/json' --data '{json.dumps(step)}'",
              )))
              location = done.get("redirectUrl", "")
              if location and not location.startswith(redirect_uri):
                  path = location.removeprefix(issuer)
                  location = machine.succeed(https(path, "-o /dev/null -w '%{redirect_url}'")).strip()
          assert location.startswith(redirect_uri), location
          params = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)
          assert "code" in params, location
          assert params["state"] == ["state-0123456789"], params
          code = params["code"][0]

          def exchange(client_secret, code_verifier):
              return https("/api/oidc/token",
                  f"-u app:{client_secret} -d grant_type=authorization_code -d code={code}"
                  f" --data-urlencode redirect_uri={redirect_uri} -d code_verifier={code_verifier}")

          machine.fail(exchange(old_secret, verifier) + " -f")  # the replaced secret
          tokens = json.loads(machine.succeed(exchange(secret, verifier) + " -f"))

      with subtest("token: iss, aud and sub as expected; userinfo agrees"):
          claims = b64url_json(tokens["id_token"].split(".")[1])
          aud = claims["aud"] if isinstance(claims["aud"], list) else [claims["aud"]]
          assert claims["iss"] == issuer, claims
          assert aud == ["app"], claims
          assert claims["sub"] == user["id"], (claims, user["id"])
          assert claims["nonce"] == "nonce-0123456789", claims
          # As an app server calls it: the discovered endpoint, the bearer token, no browser session.
          def userinfo():
              return json.loads(machine.succeed(
                  f"curl -sSk --max-time 20 --resolve id.${zone}:443:127.0.0.1"
                  f" -H 'Authorization: Bearer {tokens['access_token']}' {conf['userinfo_endpoint']}"
              ))
          info = userinfo()
          assert info.get("sub") == user["id"] and info.get("email") == "alice@${zone}", info

      with subtest("a replayed code fails and revokes the tokens issued from it (RFC 6749 4.1.2)"):
          machine.fail(exchange(secret, verifier) + " -f")
          assert "sub" not in userinfo(), "access token still valid after the code was replayed"

      with subtest("isolation: loopback listeners, no egress from the unit"):
          # TCP 1411 (HTTP) and UDP 1414 (the actor runtime, QUIC).
          listeners = machine.succeed("ss -ltunpH | grep pocket-id | awk '{print $5}'").split()
          assert len(listeners) == 2, listeners
          assert listeners and all(l.startswith("127.0.0.1:") for l in listeners), listeners
          machine.wait_for_unit("egress-target.service")
          target = "http://${eth1}:${toString targetPort}/"
          machine.wait_until_succeeds(f"curl -fsS --max-time 5 -o /dev/null {target}")  # positive control
          machine.succeed(in_cgroup("pocket-id", "curl -fsS --max-time 5 -o /dev/null http://127.0.0.1:1411/healthz"))
          machine.fail(in_cgroup("pocket-id", f"curl -sS --max-time 5 -o /dev/null {target}"))
    '';
}
