# Tailnet-only policy for the Matrix stack: Synapse is a local hub for bridges, Hermes and the
# user's own clients. It never federates and has no direct internet access. Audited egress
# exceptions of the stack, each in its own unit:
#   - push notifications: Synapse via a domain-allowlisting proxy (tinyproxy, below);
#   - certificates: the short-lived `acme-order-renew-<zone>` oneshot (homelab.ingress) reaches
#     Let's Encrypt and the DNS provider (deSEC) for DNS-01; Caddy itself stays offline.
#
# Layers (each holds on its own):
#   1. Synapse config   federation off, no key servers, no URL previews, push without content
#   2. Listeners        Synapse/proxy on loopback, Postgres too (homelab.postgres); Caddy
#                       (homelab.ingress) is the only tailnet-facing socket
#   3. systemd egress   IPAddressDeny/RestrictNetworkInterfaces per unit (kernel-enforced, BPF;
#                       Postgres and Caddy: their modules)
#   4. Firewall         443 only on tailscale0 (opened by homelab.ingress, nowhere else)
#   5. Naming           server_name is a MagicDNS *.ts.net name: not resolvable from the internet
# The bridges and Hermes are out of scope here: they must reach their upstream networks.
{ config, lib, ... }:

let
  proxyAddress = "127.0.0.1";
  proxyPort = (import ./ports.nix).proxy;
  proxyUrl = "http://${proxyAddress}:${toString proxyPort}";

  # Hosts Synapse may reach through the proxy (anchored ERE, matched against the CONNECT host).
  # matrix.org = push gateway used by Element X (see `pushers` table).
  pushGateways = [ "matrix.org" ];

  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };

  # The proxy needs the internet, but never the LAN, tailnet or link-local ranges.
  privateRanges = [
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "fc00::/7"
    "fe80::/10"
  ];
in
{
  config = lib.mkIf config.homelab.matrix.enable {
    services = {
      matrix-synapse.settings = {
        federation_domain_whitelist = [ ]; # empty list = federate with nobody
        trusted_key_servers = [ ]; # default is matrix.org
        suppress_key_server_warning = true;
        allow_public_rooms_over_federation = false;
        allow_public_rooms_without_auth = false;
        url_preview_enabled = false; # previews make Synapse fetch any URL posted in a room
        push.include_content = false; # push gateway only sees event/room IDs
      };

      tinyproxy = {
        enable = true;
        settings = {
          Listen = proxyAddress;
          Port = proxyPort;
          Allow = proxyAddress;
          ConnectPort = 443;
          Filter = toString (
            builtins.toFile "synapse-egress-allowlist" (
              lib.concatMapStrings (host: "^${lib.escapeRegex host}$\n") pushGateways
            )
          );
          FilterType = "ere";
          FilterDefaultDeny = true;
          FilterCaseSensitive = true;
        };
      };
    };

    systemd.services = {
      matrix-synapse = {
        # Synapse sends push (and anything else non-federation) via the proxy; appservices stay direct.
        environment = {
          HTTPS_PROXY = proxyUrl;
          HTTP_PROXY = proxyUrl;
          NO_PROXY = "localhost,127.0.0.1,::1";
        };
        serviceConfig = loopbackOnly;
      };

      tinyproxy.serviceConfig.IPAddressDeny = privateRanges;
    };
  };
}
