# VM test for homelab.matrix: Synapse + PostgreSQL + bridges, plus the tailnet-only isolation layers
# that can be checked without a tailnet (Caddy's tailscale certs cannot exist in a VM).
{ self }:

let
  domain = "matrix.test";
  ports = import "${self}/modules/nixos/matrix/ports.nix";
  synapse = "http://127.0.0.1:${toString ports.synapse}";
  proxy = "http://127.0.0.1:${toString ports.proxy}";
  bridges = [
    "whatsapp"
    "signal"
    "telegram"
  ];
  targetPort = 9999; # plain HTTP listener on eth1: something non-loopback to try to reach
in
{
  name = "matrix";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.matrix ];

      virtualisation.memorySize = 2048;

      # The major testnixos runs (its data is on 15), not the module default for new hosts.
      homelab.postgres.package = pkgs.postgresql_15;

      # Test-only secrets, inline in the store: VM tests must not depend on agenix.
      homelab.matrix = {
        enable = true;
        inherit domain;
        admins = [ "@admin:${domain}" ];
        synapseSecretFile = pkgs.writeText "synapse-secrets.yaml" ''
          registration_shared_secret: vm-test-registration
          macaroon_secret_key: vm-test-macaroon
          form_secret: vm-test-form
        '';
        bridges = {
          whatsapp = {
            enable = true;
            environmentFile = pkgs.writeText "mautrix-whatsapp.env" ''
              MAUTRIX_WHATSAPP_ENCRYPTION_PICKLE_KEY=vm-test-whatsapp-pickle
            '';
          };
          signal = {
            enable = true;
            environmentFile = pkgs.writeText "mautrix-signal.env" ''
              MAUTRIX_SIGNAL_ENCRYPTION_PICKLE_KEY=vm-test-signal-pickle
            '';
          };
          telegram = {
            enable = true;
            environmentFile = pkgs.writeText "mautrix-telegram.env" ''
              MAUTRIX_TELEGRAM_TELEGRAM_API_ID=12345
              MAUTRIX_TELEGRAM_TELEGRAM_API_HASH=0123456789abcdef0123456789abcdef
              MAUTRIX_TELEGRAM_ENCRYPTION_PICKLE_KEY=vm-test-telegram-pickle
            '';
          };
        };
      };

      environment.systemPackages = [
        pkgs.jq
        pkgs.yq # bridgev2 bridges rewrite their JSON config as YAML on start
      ];

      systemd.services.egress-target = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString targetPort}";
      };
    };

  testScript =
    { nodes, ... }:
    let
      eth1 = (builtins.head nodes.machine.networking.interfaces.eth1.ipv4.addresses).address;
      signalBin = "${nodes.machine.services.mautrix-signal.package}/bin/mautrix-signal";
      whatsappBin = "${nodes.machine.services.mautrix-whatsapp.package}/bin/mautrix-whatsapp";
      telegramBin = "${nodes.machine.services.mautrix-telegram.package}/bin/mautrix-telegram";
    in
    ''
      import json

      def in_cgroup(unit, cmd):
          """Run cmd inside unit's cgroup, so its IPAddress*/RestrictNetworkInterfaces BPF rules apply."""
          cg = machine.succeed(f"systemctl show {unit} -p ControlGroup --value").strip()
          return f"sh -c 'echo $$ > /sys/fs/cgroup{cg}/cgroup.procs && exec {cmd}'"

      def http_code(url, *curl_args):
          return machine.succeed(
              f"curl -s -o /dev/null -w '%{{http_code}}' --max-time 10 {' '.join(curl_args)} '{url}'"
          ).strip()

      start_all()
      machine.wait_for_unit("matrix-synapse.service")
      machine.wait_until_succeeds("curl -fsS ${synapse}/_matrix/client/versions")

      with subtest("client API answers"):
          versions = json.loads(machine.succeed("curl -fsS ${synapse}/_matrix/client/versions"))
          assert versions["versions"], versions

      with subtest("first boot: DB and registrations are ready before Synapse, no restart"):
          machine.succeed("systemctl show init-synapse-db -p Result --value | grep -qx success")
          machine.fail("journalctl -u init-synapse-db | grep -q 'does not exist'")
          for bridge in ${builtins.toJSON bridges}:
              machine.succeed(f"systemctl show mautrix-{bridge}-registration -p Result --value | grep -qx success")
          restarts = machine.succeed("systemctl show matrix-synapse -p NRestarts --value").strip()
          assert restarts == "0", f"matrix-synapse restarted {restarts}x on first boot"

      with subtest("synapse database uses C collation"):
          out = machine.succeed(
              "runuser -u postgres -- psql -tAc "
              "\"SELECT datcollate || '/' || datctype FROM pg_database WHERE datname = 'matrix-synapse'\""
          ).strip()
          assert out == "C/C", f"collation is {out!r}"

      with subtest("bridge registrations are loaded"):
          for bridge in ${builtins.toJSON bridges}:
              machine.wait_for_unit(f"mautrix-{bridge}.service")
              # The bot user only exists once Synapse accepted the bridge's as_token.
              machine.wait_until_succeeds(
                  f"curl -fsS ${synapse}/_matrix/client/v3/profile/@{bridge}bot:${domain}", timeout=300
              )

      with subtest("bridges use 127.0.0.1, goolm, and versions their networks still accept"):
          for bridge in ${builtins.toJSON bridges}:
              address = machine.succeed(f"yq -r .homeserver.address /var/lib/mautrix-{bridge}/config.yaml").strip()
              assert address == "${synapse}", f"{bridge}: homeserver.address is {address!r}"
          for binary in ["${signalBin}", "${whatsappBin}", "${telegramBin}"]:
              machine.fail(f"ldd {binary} | grep -q libolm")
          # 26.06 lacks the usernameChangeSyncMessage capability: Signal answers device links with 409.
          out = machine.succeed("${signalBin} --version").split()[1]
          assert tuple(map(int, out.lstrip("v").split(".")[:2])) >= (26, 7), f"mautrix-signal {out}"
          # telegram is the Go bridge; api_id comes from the env file and must end up a number.
          out = machine.succeed("${telegramBin} --version").split()[1]
          assert tuple(map(int, out.lstrip("v").split(".")[:2])) >= (26, 4), f"mautrix-telegram {out}"
          machine.succeed("yq -e '.network.api_id == 12345' /var/lib/mautrix-telegram/config.yaml")

      with subtest("register_new_matrix_user works"):
          machine.succeed("matrix-synapse-register_new_matrix_user -u alice -p alice-pw --no-admin")
          login = json.loads(machine.succeed(
              "curl -fsS -X POST ${synapse}/_matrix/client/v3/login -d "
              "'{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"alice\"},"
              "\"password\":\"alice-pw\"}'"
          ))
          assert login["user_id"] == "@alice:${domain}", login

      with subtest("all bridges run with encryption: pickle key substituted, bot device keys published"):
          for bridge in ${builtins.toJSON bridges}:
              key = machine.succeed(f"yq -r .encryption.pickle_key /var/lib/mautrix-{bridge}/config.yaml").strip()
              assert key == f"vm-test-{bridge}-pickle", f"{bridge}: pickle_key {key!r}"
              bot = f"@{bridge}bot:${domain}"
              query = json.dumps({"device_keys": {bot: []}})
              machine.wait_until_succeeds(
                  f"curl -fsS -H 'Authorization: Bearer {login['access_token']}' "
                  f"-X POST ${synapse}/_matrix/client/v3/keys/query -d '{query}' "
                  f"| jq -e '.device_keys[\"{bot}\"] | length > 0'",
                  timeout=120,
              )

      with subtest("re-activation: registration units skip, bridges restart cleanly (no preStart race)"):
          for bridge in ${builtins.toJSON bridges}:
              machine.succeed(f"systemctl restart --no-block mautrix-{bridge}-registration mautrix-{bridge}")
          for bridge in ${builtins.toJSON bridges}:
              machine.wait_for_unit(f"mautrix-{bridge}.service")
              skipped = machine.succeed(f"systemctl show mautrix-{bridge}-registration -p ConditionResult --value").strip()
              assert skipped == "no", f"{bridge}: registration unit ran again ({skipped})"
              machine.succeed(f"yq -e '.appservice.as_token | length > 0' /var/lib/mautrix-{bridge}/config.yaml")
              machine.wait_until_succeeds(
                  f"curl -fsS ${synapse}/_matrix/client/v3/profile/@{bridge}bot:${domain}", timeout=120
              )
          machine.sleep(5)
          for bridge in ${builtins.toJSON bridges}:
              restarts = machine.succeed(f"systemctl show mautrix-{bridge} -p NRestarts --value").strip()
              assert restarts == "0", f"mautrix-{bridge} crashed after restart ({restarts}x)"

      with subtest("isolation: federation and key APIs are not served"):
          for path in ["/_matrix/federation/v1/version", "/_matrix/key/v2/server"]:
              code = http_code(f"${synapse}{path}")
              assert code == "404", f"{path} -> {code}"
          machine.fail("ss -ltnH | awk '{print $4}' | grep -E ':${toString ports.synapse}$' | grep -vE '^(127\\.0\\.0\\.1|\\[::1\\]):'")

      with subtest("isolation: synapse and postgres cgroups have no egress"):
          machine.wait_for_unit("egress-target.service")
          target = "http://${eth1}:${toString targetPort}/"
          machine.wait_until_succeeds(f"curl -fsS --max-time 5 -o /dev/null {target}")  # positive control
          machine.succeed(in_cgroup("matrix-synapse", "curl -fsS --max-time 5 -o /dev/null ${synapse}/_matrix/client/versions"))
          for unit in ["matrix-synapse", "postgresql"]:
              machine.fail(in_cgroup(unit, f"curl -sS --noproxy \\* --max-time 5 -o /dev/null {target}"))

      with subtest("isolation: push proxy only lets allowlisted hosts through"):
          machine.wait_for_unit("tinyproxy.service")
          connect = lambda host: machine.succeed(
              f"curl -s -o /dev/null -w '%{{http_connect}}' --max-time 10 -x ${proxy} https://{host}/ || true"
          ).strip()
          assert connect("example.com") == "403", "non-allowlisted host was not filtered"
          # matrix.org passes the filter; with no internet the proxy then fails upstream (5xx, not 403).
          code = connect("matrix.org")
          assert code not in ("403", "000"), f"allowlisted host got {code}"
    '';
}
