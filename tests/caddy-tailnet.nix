# VM test: Caddy's interface filter keeps tailscale0 across boot, tailscaled restarts and crashes.
# Regression for 2026-11-16: systemd resolved RestrictNetworkInterfaces before tailscale0 existed and
# Caddy silently dropped every tailnet client. tailscaled creates tailscale0 even when logged out, so
# no tailnet is needed; the allowlist is read from the kernel (scripts/unit-allowed-ifaces.sh).
{ self }:

{
  name = "caddy-tailnet";

  # The matrix module permits the insecure olm (mautrix bridges), which needs a node-local nixpkgs.
  node.pkgsReadOnly = false;

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.matrix ];

      homelab.matrix = {
        enable = true;
        domain = "matrix.test";
        synapseSecretFile = pkgs.writeText "synapse-secrets.yaml" ''
          registration_shared_secret: vm-test-registration
          macaroon_secret_key: vm-test-macaroon
          form_secret: vm-test-form
        '';
      };

      services.tailscale.enable = true; # logged out: no auth key, no control server reachable

      # The major testnixos runs (its data is on 15), not the module default for new hosts.
      homelab.postgres.package = pkgs.postgresql_15;

      environment.systemPackages = [ pkgs.bpftools ];
    };

  # The path literal copies just this script into the store; `${self}/scripts/…` would make the test
  # depend on the whole source tree and re-run on every commit, docs included.
  testScript = ''
    allowed = "bash ${../scripts/unit-allowed-ifaces.sh} caddy.service"

    def ifindex():
        return machine.succeed("cat /sys/class/net/tailscale0/ifindex").strip()

    def caddy_allows(idx):
        """Caddy is running and its kernel allowlist holds this ifindex (and lo)."""
        machine.wait_for_unit("caddy.service")
        machine.wait_until_succeeds(f"{allowed} | grep -qx {idx}", timeout=30)
        machine.succeed(f"{allowed} | grep -qx 1")

    def new_tailscale0(old):
        machine.wait_until_succeeds(
            f"test -e /sys/class/net/tailscale0 && test $(cat /sys/class/net/tailscale0/ifindex) != {old}",
            timeout=60,
        )
        return ifindex()

    machine.wait_for_unit("tailscaled.service")
    machine.wait_until_succeeds("test -e /sys/class/net/tailscale0", timeout=60)

    with subtest("boot: Caddy's filter holds tailscale0"):
        # Sanity only: the VM does not reproduce the host's boot race by itself (there both units
        # waited for network-online and started in the same millisecond). The next subtest does.
        caddy_allows(ifindex())

    with subtest("boot race: Caddy started before tailscale0 picks it up when it appears"):
        machine.succeed("systemctl stop tailscaled.service")
        machine.wait_until_fails("test -e /sys/class/net/tailscale0")
        machine.succeed("systemctl restart caddy.service")
        # The host's failure state: running, but the kernel allows only lo.
        machine.succeed(f"test \"$({allowed} | xargs)\" = 1")
        machine.succeed("systemctl start tailscaled.service")
        machine.wait_until_succeeds("test -e /sys/class/net/tailscale0", timeout=60)
        caddy_allows(ifindex())

    with subtest("tailscaled restart: Caddy follows the recreated tailscale0"):
        old = ifindex()
        machine.succeed("systemctl restart tailscaled.service")
        caddy_allows(new_tailscale0(old))

    with subtest("tailscaled crash: Caddy follows after the automatic restart"):
        old = ifindex()
        machine.succeed("systemctl kill --signal=KILL tailscaled.service")
        caddy_allows(new_tailscale0(old))
  '';
}
