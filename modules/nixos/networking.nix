# Network baseline: NetworkManager, firewall, SSH and Tailscale (the only remote entry point).
{
  config,
  lib,
  options,
  ...
}:

let
  cfg = config.homelab.networking;
in
{
  options.homelab.networking = {
    enable = lib.mkEnableOption "the network baseline (NetworkManager, firewall, SSH, Tailscale)";
    tailnetDomain = lib.mkOption {
      type = lib.types.str;
      example = "tailnet-name.ts.net";
      description = ''
        MagicDNS suffix of the tailnet. Becomes `networking.domain`, so `networking.fqdn` is the
        host's MagicDNS name (`<hostName>.<tailnetDomain>`).
      '';
    };
    tailscaleAuthKeyFile = lib.mkOption {
      type = lib.types.path;
      description = "Tailscale auth key used on first login (agenix on hosts).";
    };
    tailscaleSsh = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Tailscale SSH (tailscaled answers port 22 on the tailnet under the tailnet ACL). Off: the
        host's OpenSSH (keys only) serves admin logins and git (homelab.forgejo) on every interface.
        Declared either way, so a `tailscale set --ssh` by hand does not survive the next start.
      '';
    };
    resolvers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "9.9.9.9#dns.quad9.net" ];
      description = ''
        Upstream DNS for public names, `ip#tls-name` (DNS-over-TLS, strict). Replaces whatever DHCP
        offers on the LAN; tailnet names still go to MagicDNS on tailscale0. Empty: DHCP's servers.
      '';
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set tailscaleAuthKeyFile inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets.tailscale-auth.file = config.homelab.secrets.dir + "/tailscale-auth.age";
        homelab.networking.tailscaleAuthKeyFile = lib.mkDefault config.age.secrets.tailscale-auth.path;
      })
      {
        networking = {
          networkmanager = {
            enable = true;
            # Pinned resolvers: NetworkManager hands no DHCP DNS to resolved (tailscaled sets tailscale0's
            # itself). 2026-11-17: the ISP's resolvers served a day-old delegation of the lab's zone.
            # Forced: nixpkgs' resolved module sets "systemd-resolved", which forwards DHCP's servers.
            dns = lib.mkIf (cfg.resolvers != [ ]) (lib.mkForce "none");
            # A separate switch, on by default: NM pushes each link's DNS to resolved even with
            # dns = none (seen 2026-11-17: the ISP servers came back after a NetworkManager restart).
            settings.main.systemd-resolved = lib.mkIf (cfg.resolvers != [ ]) false;
          };
          domain = cfg.tailnetDomain;

          firewall = {
            enable = true;
            allowedTCPPorts = [ ];
            allowedUDPPorts = [ ];

            interfaces.tailscale0.allowedTCPPorts = [ 22 ]; # SSH; services open their own ports
          };
        };

        services = {
          # No LLMNR/mDNS (they announce and answer the hostname on every LAN). The fallback resolver
          # replaces systemd's compiled-in public ones (Cloudflare/Google/Quad9) with MagicDNS; an empty
          # list is dropped by the module and would keep those defaults.
          resolved = {
            enable = true;
            settings.Resolve = {
              LLMNR = false;
              MulticastDNS = false;
              FallbackDNS = [ "100.100.100.100" ];
            }
            // lib.optionalAttrs (cfg.resolvers != [ ]) {
              DNS = cfg.resolvers;
              DNSOverTLS = true; # strict: no plaintext fallback to the LAN or ISP
              Domains = [ "~." ]; # default route for every name without a more specific link
            };
          };

          openssh = {
            enable = true;
            # Keys only: users carry openssh.authorizedKeys; a password prompt is just brute-force surface.
            settings = {
              PasswordAuthentication = false;
              KbdInteractiveAuthentication = false;
              PermitRootLogin = "no";
            };
          };

          tailscale = {
            enable = true;
            authKeyFile = cfg.tailscaleAuthKeyFile;
            extraSetFlags = [ "--ssh=${lib.boolToString cfg.tailscaleSsh}" ];
          };
        };
      }
    ]
  );
}
