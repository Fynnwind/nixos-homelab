# VM test for homelab.alerts on the matrix module: a failed service posts to the alert room on the
# local Synapse; template units work; a failing alert retries and never alerts about itself; a
# flapping unit is rate limited.
{ self }:

let
  domain = "matrix.test";
  synapse = "http://127.0.0.1:${toString (import "${self}/modules/nixos/matrix/ports.nix").synapse}";
  tokenFile = "/run/alerts.env"; # written by the test once the alert account exists
in
{
  name = "alerts";

  nodes.machine =
    { pkgs, ... }:
    let
      failing = {
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.coreutils}/bin/false";
        };
      };
    in
    {
      imports = [
        self.nixosModules.matrix
        self.nixosModules.alerts
      ];

      virtualisation.memorySize = 2048;

      homelab = {
        postgres.package = pkgs.postgresql_15;
        # Test-only secrets, inline in the store: VM tests must not depend on agenix.
        matrix = {
          enable = true;
          inherit domain;
          synapseSecretFile = pkgs.writeText "synapse-secrets.yaml" ''
            registration_shared_secret: vm-test-registration
            macaroon_secret_key: vm-test-macaroon
            form_secret: vm-test-form
          '';
        };
        alerts = {
          enable = true;
          room = "#alerts:${domain}";
          environmentFile = tokenFile;
        };
      };

      systemd.services = {
        fail-me = failing;
        "fail-tpl@" = failing;
        fail-two = failing;
        flap = failing;
      };

      environment.systemPackages = [ pkgs.jq ];
    };

  testScript = ''
    import json, urllib.parse

    def sh(cmd):
        return machine.succeed(cmd).strip()

    def api(method, path, token, body=None):
        data = f"-d '{json.dumps(body)}'" if body is not None else ""
        return json.loads(sh(
            f"curl -fsS -X {method} -H 'Authorization: Bearer {token}' {data} '${synapse}/_matrix/client/v3{path}'"
        ))

    def login(user):
        machine.succeed(f"matrix-synapse-register_new_matrix_user -u {user} -p {user}-pw --no-admin")
        return json.loads(sh(
            "curl -fsS -X POST ${synapse}/_matrix/client/v3/login -d "
            f"'{{\"type\":\"m.login.password\",\"identifier\":{{\"type\":\"m.id.user\",\"user\":\"{user}\"}},"
            f"\"password\":\"{user}-pw\"}}'"
        ))["access_token"]

    def write_token(token):
        machine.succeed(f"install -m 0400 /dev/stdin ${tokenFile} <<< 'MATRIX_ALERTS_TOKEN={token}'")

    def alerts():
        """Bodies of the alert account's messages in the room, oldest first."""
        chunk = api("GET", f"/rooms/{room_q}/messages?dir=b&limit=100", admin)["chunk"]
        return [e["content"]["body"] for e in reversed(chunk)
                if e["type"] == "m.room.message" and e["sender"] == "@alerts:${domain}"]

    def settle(unit):
        """Until no job is queued and the unit's alert is not running (or waiting to retry)."""
        machine.wait_until_succeeds(
            f"test -z \"$(systemctl list-jobs --no-legend)\" && "
            f"! systemctl show 'alert@{unit}.service' -p ActiveState --value | grep -qx activating",
            timeout=120,
        )

    start_all()
    machine.wait_for_unit("matrix-synapse.service")
    machine.wait_until_succeeds("curl -fsS ${synapse}/_matrix/client/versions")

    alerts_token, admin = login("alerts"), login("admin")
    room = api("POST", "/createRoom", alerts_token,
               {"preset": "private_chat", "room_alias_name": "alerts", "invite": ["@admin:${domain}"]})["room_id"]
    room_q = urllib.parse.quote(room)
    api("POST", f"/join/{room_q}", admin, {})
    write_token(alerts_token)

    with subtest("wiring: every service has OnFailure=alert@, alert@ itself has none"):
        assert sh("systemctl show fail-me.service -p OnFailure --value") == "alert@fail-me.service.service"
        assert sh("systemctl show alert@x.service -p OnFailure --value") == ""

    with subtest("a failed service posts unit, result and host to the room"):
        machine.fail("systemctl start fail-me.service")
        settle("fail-me.service")
        assert sh("systemctl show alert@fail-me.service.service -p Result --value") == "success"
        assert "fail-me.service failed on machine: exit-code (exited 1)" in alerts(), alerts()

    with subtest("template units: the instance name carries an @"):
        machine.fail("systemctl start fail-tpl@one.service")
        settle("fail-tpl@one.service")
        assert any(a.startswith("fail-tpl@one.service failed on machine") for a in alerts()), alerts()

    with subtest("a failing alert retries and never alerts about itself"):
        write_token("wrong-token")
        machine.fail("systemctl start fail-two.service")
        machine.wait_until_succeeds("journalctl -u alert@fail-two.service.service | grep -q 'returned error: 401'")
        machine.sleep(2)
        assert sh("systemctl list-units --all --no-legend 'alert@alert@*'") == ""
        write_token(alerts_token)  # the retry 30 s later delivers
        # Wait for the message itself: Result reads "success" for a moment while systemd schedules the
        # restart, before the retry has run (seen 2026-11-17).
        retry(lambda _: any(a.startswith("fail-two.service failed on machine") for a in alerts()), timeout_seconds=120)
        assert sh("systemctl show alert@fail-two.service.service -p Result --value") == "success"

    with subtest("rate limit: a flapping unit posts at most 5 alerts an hour"):
        for _ in range(8):
            machine.fail("systemctl start flap.service")
            settle("flap.service")
        count = sum(a.startswith("flap.service failed") for a in alerts())
        assert count == 5, f"{count} alerts for flap.service"
  '';
}
