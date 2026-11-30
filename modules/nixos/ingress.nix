# Tailnet-only HTTPS ingress: Caddy is the one tailnet-facing socket for every web service.
# Packaging: nixpkgs module + package (policy rule 1). Services register a site with
# `homelab.ingress.virtualHosts.<name>`; certificates come from tailscaled (the host's MagicDNS name)
# or from one ACME wildcard `*.<zone>` via DNS-01 (`security.acme`, lego), not Caddy's own ACME:
#   - Caddy never needs the internet (IPAddressDeny=any stays). The egress exception is the
#     short-lived `acme-order-renew-<zone>` oneshot (Let's Encrypt and the DNS provider's API).
#   - No custom Caddy build: DNS plugins would mean `caddy.withPlugins` and hash maintenance.
#   - Only the wildcard reaches the public certificate logs, never the service names.
# TLS on :443/TCP only: no :80 redirects, no HTTP/3.
#
# OIDC gate (S15b): `virtualHosts.<name>.oidcGate` puts a Pocket ID login in front of a whole site,
# for apps without OIDC of their own. Pocket ID has no forward-auth endpoint, so each gated site gets
# its own oauth2-proxy (nixpkgs, rule 1) as unit `oidc-gate-<name>` on a loopback port, with:
#   - its own OIDC client `gate-<name>` (homelab.identity.clients, PKCE S256),
#   - its own cookie secret and a host-only cookie: one site's session is never sent to another,
#   - authorization by Pocket ID group (`allowedGroups`, the `groups` claim),
#   - a session cookie of 30 days, refreshed hourly with Pocket ID's refresh token (30 days, rotated on
#     use): a blocked user is out within the hour, an app used monthly stays logged in.
# Caddy routes /oauth2/* to it and asks it (`forward_auth /oauth2/auth`) before every other request;
# 401 redirects to /oauth2/start, 403 (outside the groups) is passed on. `publicPaths` skip the gate,
# for what browsers fetch without cookies (an iOS PWA's manifest and icons). The unit reaches loopback
# only: Pocket ID's discovery and token endpoints via id.<zone> → 127.0.0.1 → Caddy (S12).
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.ingress;
  httpsPort = 443;
  letsEncryptStaging = "https://acme-staging-v02.api.letsencrypt.org/directory";

  zoneOr =
    what:
    if cfg.zone != null then cfg.zone else throw "homelab.ingress: ${what} needs homelab.ingress.zone";

  tlsBlock =
    vhost:
    {
      tailscale = ''
        tls {
          get_certificate tailscale
        }
      '';
      acme = ""; # the caddy module writes `tls <cert> <key>` for useACMEHost
    }
    .${vhost.certificate};

  # What a site serves: its own directives, then the upstream.
  routes =
    vhost:
    vhost.extraConfig + lib.optionalString (vhost.upstream != null) "reverse_proxy ${vhost.upstream}\n";

  # The same routes behind the site's gate. `rd` is the requested path, so the gate only ever
  # redirects back into the site.
  gateAddress = gate: "127.0.0.1:${toString gate.port}";
  gatedRoutes =
    vhost:
    let
      gate = vhost.oidcGate;
    in
    ''
      handle /oauth2/* {
      reverse_proxy ${gateAddress gate}
      }
    ''
    + lib.optionalString (gate.publicPaths != [ ]) ''
      @oidcGatePublic path ${lib.concatStringsSep " " gate.publicPaths}
      handle @oidcGatePublic {
      ${routes vhost}}
    ''
    + ''
      handle {
      forward_auth ${gateAddress gate} {
      uri /oauth2/auth
      @unauthenticated status 401
      handle_response @unauthenticated {
      redir * /oauth2/start?rd={uri} 302
      }
      }
      ${routes vhost}}
    '';

  # `acme` sites use the wildcard via useACMEHost; the caddy module then also sets the cert group,
  # orders Caddy after acme-<zone> and reloads it on renewal.
  site = vhost: {
    useACMEHost = if vhost.certificate == "acme" then zoneOr ''certificate = "acme"'' else null;
    extraConfig = tlsBlock vhost + (if vhost.oidcGate.enable then gatedRoutes vhost else routes vhost);
  };

  gated = lib.filterAttrs (_: vhost: vhost.oidcGate.enable) cfg.virtualHosts;
  gateUnit = name: "oidc-gate-${name}";
  gateClient = name: "gate-${name}";
  forEachGate =
    f: lib.mapAttrs' (name: vhost: lib.nameValuePair (gateUnit name) (f name vhost)) gated;

  # Generated once per site; losing it only logs everyone out of that site.
  gateCookieSecret = pkgs.writeShellScript "oidc-gate-cookie-secret" ''
    set -eu
    f=$STATE_DIRECTORY/cookie-secret
    if [ ! -s "$f" ]; then
      umask 077
      ${pkgs.coreutils}/bin/head -c 16 /dev/urandom | ${pkgs.coreutils}/bin/od -An -tx1 | ${pkgs.coreutils}/bin/tr -d ' \n' >"$f"
    fi
  '';

  gateArgs =
    name: vhost:
    let
      gate = vhost.oidcGate;
      client = config.homelab.identity.clients.${gateClient name};
    in
    [
      "--provider=oidc"
      "--provider-display-name=Pocket ID"
      "--oidc-issuer-url=${config.homelab.identity.issuer}"
      "--client-id=${client.id}"
      "--client-secret-file=${client.secretFile}"
      "--code-challenge-method=S256"
      # offline_access: a refresh token, so the hourly refresh works; groups: the claim checked below.
      "--scope=openid email profile groups offline_access"
      "--oidc-groups-claim=groups"
      "--email-domain=*"
      # Pocket ID cannot verify addresses (no SMTP); the gate authorizes by group, never by address.
      "--insecure-oidc-allow-unverified-email=true"
      "--redirect-url=https://${vhost.hostName}/oauth2/callback"
      "--whitelist-domain=${vhost.hostName}"
      "--skip-provider-button=true"
      "--http-address=${gateAddress gate}"
      "--reverse-proxy=true"
      "--trusted-proxy-ip=127.0.0.1"
      "--real-client-ip-header=X-Forwarded-For"
      "--upstream=static://202"
      "--cookie-name=_oidc_gate"
      "--cookie-secret-file=/var/lib/${gateUnit name}/cookie-secret"
      "--cookie-secure=true"
      "--cookie-samesite=lax"
      "--cookie-expire=720h"
      "--cookie-refresh=1h"
      "--silence-ping-logging=true"
    ]
    ++ map (group: "--allowed-group=${group}") gate.allowedGroups;

  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };
in
{
  options.homelab.ingress = {
    enable = lib.mkEnableOption "the tailnet-only HTTPS ingress (Caddy)";
    zone = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "home.example.org";
      description = ''
        DNS zone of the service names (`<name>.<zone>`) and of the ACME wildcard. Never contains the
        host, so clients keep their URLs when the services move. null: no ACME, tailscale sites only.
      '';
    };
    acme = {
      dnsProvider = lib.mkOption {
        type = lib.types.str;
        example = "desec";
        description = "lego DNS provider that hosts the zone (<https://go-acme.github.io/lego/dns/>).";
      };
      dnsResolver = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "ns1.desec.io:53";
        description = ''
          Where lego looks up the zone and waits for the TXT record: the provider's authoritative
          server, so a local caching resolver's negative cache cannot stall issuance.
        '';
      };
      environmentFile = lib.mkOption {
        type = lib.types.path;
        description = "Env file with the provider's API token (agenix `acme-dns.env.age` on hosts).";
      };
      environment = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          DESEC_PROPAGATION_TIMEOUT = "900";
        };
        description = "Non-secret provider settings for lego (timeouts, polling), set on the order unit.";
      };
      staging = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Use Let's Encrypt's staging CA (untrusted certificates, no rate limits) while iterating.";
      };
    };
    hello = lib.mkEnableOption "`hello.<zone>`, a static site as the end-to-end check of name, certificate and routing";
    virtualHosts = lib.mkOption {
      description = "Sites served on the tailnet, keyed by service name.";
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              hostName = lib.mkOption {
                type = lib.types.str;
                default = "${name}.${zoneOr "virtualHosts.${name} without hostName"}";
                defaultText = lib.literalExpression ''"''${name}.''${config.homelab.ingress.zone}"'';
                description = "Name the site answers to.";
              };
              certificate = lib.mkOption {
                type = lib.types.enum [
                  "acme"
                  "tailscale"
                ];
                default = "acme";
                description = ''
                  `acme`: the zone's wildcard certificate. `tailscale`: fetched from tailscaled, only
                  for the host's own MagicDNS name (hostName = that name).
                '';
              };
              upstream = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "127.0.0.1:3000";
                description = "Loopback address the whole site is proxied to; null: extraConfig routes.";
              };
              extraConfig = lib.mkOption {
                type = lib.types.lines;
                default = "";
                description = "Caddyfile directives of the site (matchers, handle blocks, headers).";
              };
              oidcGate = {
                enable = lib.mkEnableOption ''
                  a Pocket ID login in front of the whole site (oauth2-proxy via forward_auth; needs
                  homelab.identity). For apps without OIDC of their own
                '';
                port = lib.mkOption {
                  type = lib.types.port;
                  description = "Loopback port of this site's gate (oauth2-proxy).";
                };
                allowedGroups = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  example = [ "tasktrove" ];
                  description = "Pocket ID groups let through (any of them); empty: every Pocket ID user.";
                };
                publicPaths = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  example = [ "/manifest.webmanifest" ];
                  description = ''
                    Caddy path patterns served without login: only what is public anyway and fetched
                    without cookies (an iOS PWA's manifest and icons).
                  '';
                };
                displayName = lib.mkOption {
                  type = lib.types.str;
                  default = name;
                  description = "The site's name in Pocket ID's app list.";
                };
              };
            };
          }
        )
      );
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set acme.environmentFile inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets.acme-dns = lib.mkIf (cfg.zone != null) {
          file = config.homelab.secrets.dir + "/acme-dns.env.age";
        };
        homelab.ingress.acme.environmentFile = lib.mkIf (cfg.zone != null) (
          lib.mkDefault config.age.secrets.acme-dns.path
        );
      })
      # Each gated site's OIDC client; only where homelab.identity is imported (the assertion below
      # catches a gate without it).
      (lib.optionalAttrs (options.homelab ? identity) {
        homelab.identity.clients = lib.mapAttrs' (
          name: vhost:
          lib.nameValuePair (gateClient name) {
            inherit (vhost.oidcGate) displayName;
            redirectUris = [ "https://${vhost.hostName}/oauth2/callback" ];
            pkce = true;
            owner = gateUnit name;
          }
        ) gated;
      })
      {
        assertions = lib.mapAttrsToList (name: _: {
          assertion = config.homelab.identity.enable or false;
          message = "homelab.ingress.virtualHosts.${name}.oidcGate needs homelab.identity (Pocket ID)";
        }) gated;

        users = {
          users = forEachGate (
            name: _: {
              isSystemUser = true;
              group = gateUnit name;
            }
          );
          groups = forEachGate (_: _: { });
        };

        homelab.ingress.virtualHosts.hello = lib.mkIf cfg.hello {
          extraConfig = ''
            respond "hello from ${cfg.zone}" 200
          '';
        };

        services = {
          caddy = {
            enable = true;
            # Certificates are files or come from tailscaled: Caddy manages none and redirects nothing.
            globalConfig = ''
              auto_https off
              servers {
                protocols h1 h2
              }
            '';
            virtualHosts =
              lib.mapAttrs' (_: vhost: lib.nameValuePair vhost.hostName (site vhost)) cfg.virtualHosts
              # Any other name in the zone: the wildcard matches, so answer 404 instead of an empty 200.
              // lib.optionalAttrs (cfg.zone != null) {
                "*.${cfg.zone}" = {
                  useACMEHost = cfg.zone;
                  extraConfig = ''
                    respond 404
                  '';
                };
              };
          };

          # tailscaled hands the MagicDNS certificate only to this user.
          tailscale.permitCertUid = lib.mkIf (lib.any (vhost: vhost.certificate == "tailscale") (
            lib.attrValues cfg.virtualHosts
          )) "caddy";

          # See the Caddy unit below: restart a running Caddy whenever tailscaled (re)creates tailscale0.
          udev.extraRules = lib.mkIf config.services.tailscale.enable ''
            ACTION=="add", SUBSYSTEM=="net", KERNEL=="tailscale0", RUN+="${config.systemd.package}/bin/systemctl --no-block try-restart caddy.service"
          '';
        };

        # One certificate for the zone and everything below it, ordered by lego over DNS-01. Until the
        # first success, acme-<zone>.service serves a self-signed placeholder so Caddy can start.
        # Group, reload on renewal and Caddy's ordering come from the caddy module (useACMEHost).
        security.acme = lib.mkIf (cfg.zone != null) {
          acceptTerms = true;
          certs.${cfg.zone} = {
            domain = cfg.zone;
            extraDomainNames = [ "*.${cfg.zone}" ];
            inherit (cfg.acme) dnsProvider dnsResolver environmentFile;
            server = lib.mkIf cfg.acme.staging letsEncryptStaging;
          };
        };

        systemd.services = {
          # Reachable from the tailnet (clients, Hermes via its own tailnet address) and loopback only;
          # upstreams are on loopback, so Caddy needs no other egress (ACME runs in its own unit).
          caddy = {
            serviceConfig = {
              IPAddressDeny = "any";
              IPAddressAllow = [
                "localhost"
                "100.64.0.0/10"
                "fd7a:115c:a1e0::/48"
              ];
              RestrictNetworkInterfaces = "lo tailscale0";
            };
          }
          # systemd resolves RestrictNetworkInterfaces names to ifindexes once, at unit start, and drops
          # names that do not exist yet; tailscaled recreates tailscale0 (new ifindex) on every start.
          # 2026-11-16: Caddy started 0.2 s before tailscale0 existed, allowed only `lo`, and dropped all
          # tailnet clients while every local check passed. The guarantee is the udev rule above: each
          # time tailscale0 appears, a running (or starting) Caddy is restarted and resolves it. Ordering
          # after tailscaled only makes the early start rarer. Tried and rejected (tests/caddy-tailnet.nix):
          # Wants=+After= on the .device (systemd drops the job as unnecessary, nothing waits); BindsTo=
          # (its stop raced the re-appearance and left Caddy down); Requires= would wait forever.
          // lib.optionalAttrs config.services.tailscale.enable {
            after = [ "tailscaled.service" ];
          };
        }
        // lib.optionalAttrs (cfg.zone != null) {
          "acme-order-renew-${cfg.zone}" = { inherit (cfg.acme) environment; };
        }
        // forEachGate (
          name: vhost: {
            description = "Pocket ID login in front of ${vhost.hostName} (oauth2-proxy)";
            wantedBy = [ "multi-user.target" ];
            # The client secret comes from identity-clients; discovery goes through Caddy. If Pocket ID is
            # down the gate exits; ten tries in five minutes, then it fails (and alerts).
            after = [
              "identity-clients.service"
              "caddy.service"
            ];
            wants = [ "identity-clients.service" ];
            startLimitIntervalSec = 300;
            startLimitBurst = 10;
            serviceConfig = loopbackOnly // {
              User = gateUnit name;
              Group = gateUnit name;
              StateDirectory = gateUnit name;
              StateDirectoryMode = "0700";
              ExecStartPre = gateCookieSecret;
              ExecStart = "${lib.getExe pkgs.oauth2-proxy} ${lib.escapeShellArgs (gateArgs name vhost)}";
              Restart = "on-failure";
              RestartSec = 5;
              CapabilityBoundingSet = "";
              LockPersonality = true;
              MemoryDenyWriteExecute = true;
              NoNewPrivileges = true;
              PrivateDevices = true;
              PrivateTmp = true;
              ProtectClock = true;
              ProtectControlGroups = true;
              ProtectHome = true;
              ProtectHostname = true;
              ProtectKernelLogs = true;
              ProtectKernelModules = true;
              ProtectKernelTunables = true;
              ProtectSystem = "strict";
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
              RestrictNamespaces = true;
              RestrictRealtime = true;
              RestrictSUIDSGID = true;
              SystemCallArchitectures = "native";
              SystemCallFilter = [ "@system-service" ];
              UMask = "0077";
            };
          }
        );

        networking = {
          # Server-side callers on this host (an app fetching the OIDC issuer's discovery) reach a
          # zone site by its name over loopback, through Caddy with the same certificate. Public DNS
          # points at the tailnet IP, which loopback-only unit filters drop (S12). Only zone names:
          # the MagicDNS name keeps its own entry. Containers on a bridge network would inherit these
          # entries and reach their own loopback; Hermes shares the host network.
          hosts."127.0.0.1" = lib.mapAttrsToList (_: vhost: vhost.hostName) (
            lib.filterAttrs (_: vhost: vhost.certificate == "acme") cfg.virtualHosts
          );

          # HTTPS is open on the tailnet interface only (SSH stays in the networking module).
          firewall.interfaces.tailscale0.allowedTCPPorts = [ httpsPort ];
        };
      }
    ]
  );
}
