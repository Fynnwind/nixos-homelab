# VM test for homelab.ingress with the zone's file-based certificate: routing by name, 404 for unknown
# names in the zone, no certificate outside it, no :80/QUIC, no egress from Caddy, and a renewed
# certificate served after the reload that the ACME unit triggers. Let's Encrypt is unreachable here:
# Caddy runs on the self-signed placeholder that acme-<zone>.service writes before the first order,
# the same file path a real certificate later replaces.
_:

let
  zone = "home.test";
  upstreamPort = 3000;
  targetPort = 9999; # plain HTTP listener on eth1: something non-loopback to try to reach
in
{
  name = "ingress";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ../modules/nixos/ingress.nix ];

      homelab.ingress = {
        enable = true;
        inherit zone;
        hello = true;
        acme = {
          dnsProvider = "desec";
          environmentFile = pkgs.writeText "acme-dns.env" "DESEC_TOKEN=vm-test"; # never used: no network
        };
        virtualHosts.app.upstream = "127.0.0.1:${toString upstreamPort}";
      };

      environment.systemPackages = [ pkgs.openssl ];

      systemd.services = {
        upstream = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString upstreamPort} --bind 127.0.0.1 --directory ${pkgs.writeTextDir "index.html" "app upstream"}";
        };
        egress-target = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString targetPort}";
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      eth1 = (builtins.head nodes.machine.networking.interfaces.eth1.ipv4.addresses).address;
      certDir = nodes.machine.security.acme.certs.${zone}.directory;
    in
    ''
      def curl(name, *args):
          """HTTPS to Caddy on loopback with SNI `name` (the placeholder is self-signed: -k)."""
          return f"curl -sk --max-time 10 --resolve {name}:443:127.0.0.1 {' '.join(args)} https://{name}/"

      def status(name):
          return machine.succeed(curl(name, "-o /dev/null -w '%{http_code}'")).strip()

      def served(name, field):
          return machine.succeed(
              f"openssl s_client -connect 127.0.0.1:443 -servername {name} </dev/null 2>/dev/null"
              f" | openssl x509 -noout {field}"
          ).strip()

      def in_cgroup(unit, cmd):
          cg = machine.succeed(f"systemctl show {unit} -p ControlGroup --value").strip()
          return f"sh -c 'echo $$ > /sys/fs/cgroup{cg}/cgroup.procs && exec {cmd}'"

      machine.wait_for_unit("acme-${zone}.service")
      machine.wait_for_unit("caddy.service")
      machine.wait_for_open_port(443)
      machine.wait_for_unit("upstream.service")
      machine.wait_for_open_port(${toString upstreamPort})

      with subtest("routing: each name reaches its site"):
          body = machine.succeed(curl("hello.${zone}", "-f")).strip()
          assert body == "hello from ${zone}", body
          body = machine.succeed(curl("app.${zone}", "-f")).strip()
          assert body == "app upstream", body

      with subtest("on the host, zone sites resolve to loopback (server-side callers stay on lo)"):
          for name in ["hello.${zone}", "app.${zone}"]:
              addr = machine.succeed(f"getent ahostsv4 {name} | head -1 | cut -d' ' -f1").strip()
              assert addr == "127.0.0.1", f"{name} -> {addr}"
          body = machine.succeed("curl -sk --max-time 10 -f https://app.${zone}/").strip()
          assert body == "app upstream", body

      with subtest("one wildcard certificate for the zone, from the ACME directory"):
          san = served("hello.${zone}", "-ext subjectAltName")
          assert "DNS:*.${zone}" in san and "DNS:${zone}" in san, san
          on_disk = machine.succeed("openssl x509 -noout -fingerprint -in ${certDir}/cert.pem").strip()
          assert served("app.${zone}", "-fingerprint") == on_disk

      with subtest("unknown names: 404 inside the zone, no certificate outside it"):
          code = status("nope.${zone}")
          assert code == "404", f"nope.${zone} -> {code}"
          machine.fail(curl("other.example", "-o /dev/null"))

      with subtest("HTTPS over TCP only: nothing on :80, no QUIC"):
          machine.succeed("test -z \"$(ss -ltnH 'sport = :80')\"")
          machine.succeed("test -z \"$(ss -lunH 'sport = :443')\"")

      with subtest("caddy cgroup: upstreams on loopback, no egress"):
          machine.wait_for_unit("egress-target.service")
          target = "http://${eth1}:${toString targetPort}/"
          machine.wait_until_succeeds(f"curl -fsS --max-time 5 -o /dev/null {target}")  # positive control
          machine.succeed(in_cgroup("caddy", "curl -fsS --max-time 5 -o /dev/null http://127.0.0.1:${toString upstreamPort}/"))
          machine.fail(in_cgroup("caddy", f"curl -sS --max-time 5 -o /dev/null {target}"))

      with subtest("renewal: a new certificate is served after the reload the ACME unit triggers"):
          old = served("hello.${zone}", "-fingerprint")
          machine.succeed(
              "cd ${certDir}"
              " && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30"
              " -subj /CN=${zone} -addext 'subjectAltName=DNS:${zone},DNS:*.${zone}'"
              " -keyout key.pem -out cert.pem"
              " && chgrp caddy key.pem cert.pem && chmod 640 key.pem cert.pem"
          )
          # What acme-order-renew's ExecStartPost runs for reloadServices after a renewal.
          machine.succeed("systemctl try-reload-or-restart caddy.service")
          machine.wait_until_succeeds(
              "test \"$(openssl s_client -connect 127.0.0.1:443 -servername hello.${zone} </dev/null 2>/dev/null"
              " | openssl x509 -noout -fingerprint)\" != '" + old + "'",
              timeout=30,
          )
          assert served("hello.${zone}", "-fingerprint") != old
          code = status("hello.${zone}")
          assert code == "200", f"after reload: {code}"
    '';
}
