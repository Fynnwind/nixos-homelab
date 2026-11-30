# Eval tests for homelab.ingress: Caddy tailnet-only on :443/TCP, and what `virtualHosts` generates.
# ACME: one wildcard certificate per zone, used by every `acme` site and a 404 catch-all.
# OIDC gate: every gated site asks its own loopback-only oauth2-proxy first, with its own Pocket ID client.
{ self, lib }:

let
  tailnetName = "host.example.ts.net";
in
{
  module = {
    imports = [
      self.nixosModules.ingress
      self.nixosModules.identity # the OIDC gate's provider
    ];
    homelab = {
      ingress = {
        enable = true;
        zone = "home.test";
        virtualHosts = {
          # A site on the host's MagicDNS name (like Matrix today), proxied as a whole.
          tailnet = {
            hostName = tailnetName;
            certificate = "tailscale";
            upstream = "127.0.0.1:3000";
          };
          app = { }; # defaults: <name>.<zone>, the zone's ACME certificate
          # An app without OIDC behind the Pocket ID gate, its PWA manifest public.
          gated = {
            upstream = "127.0.0.1:3001";
            extraConfig = ''
              header X-Test gated
            '';
            oidcGate = {
              enable = true;
              port = 4181;
              allowedGroups = [
                "staff"
                "admins"
              ];
              publicPaths = [ "/manifest.webmanifest" ];
            };
          };
        };
        acme = {
          dnsProvider = "desec";
          dnsResolver = "ns1.example:53";
          environmentFile = "/run/test/acme-dns.env";
        };
        hello = true;
      };
      identity = {
        enable = true;
        environmentFile = "/run/test/pocket-id.env";
        apiKeyFile = "/run/test/pocket-id-api.env";
      };
    };
    services.tailscale.enable = true;
  };

  appliesTo = config: config.homelab.ingress.enable;

  tests =
    config:
    let
      ingress = config.homelab.ingress;
      caddy = config.services.caddy;
      fw = config.networking.firewall;
      openOn =
        proto: port:
        lib.optional (lib.elem port fw."allowed${proto}Ports") "*"
        ++ lib.attrNames (lib.filterAttrs (_: i: lib.elem port i."allowed${proto}Ports") fw.interfaces);
      fixture = ingress.virtualHosts ? app; # true on the `module` target only

      # The OIDC gate, on every gated site of every target.
      gates = lib.filterAttrs (_: v: v.oidcGate.enable) ingress.virtualHosts;
      forGates = f: lib.mapAttrs f gates;
      gateExec = name: config.systemd.services."oidc-gate-${name}".serviceConfig.ExecStart;
    in
    {
      testHttpsOnTailnetOnly = {
        expr = openOn "TCP" 443;
        expected = [ "tailscale0" ];
      };
      testNoQuicNoPlainHttp = {
        expr = openOn "UDP" 443 ++ openOn "TCP" 80;
        expected = [ ];
      };
      testCaddyManagesNoCertsAndNoQuic = {
        expr = map (s: lib.hasInfix s caddy.globalConfig) [
          "auto_https off"
          "protocols h1 h2"
        ];
        expected = [
          true
          true
        ];
      };
      testCaddyTailnetAndLoopbackOnly = {
        expr = lib.getAttrs [
          "IPAddressDeny"
          "IPAddressAllow"
          "RestrictNetworkInterfaces"
        ] config.systemd.services.caddy.serviceConfig;
        expected = {
          IPAddressDeny = "any";
          IPAddressAllow = [
            "localhost"
            "100.64.0.0/10"
            "fd7a:115c:a1e0::/48"
          ];
          RestrictNetworkInterfaces = "lo tailscale0";
        };
      };
      testCaddyFollowsTailscale0 = {
        expr = [
          (lib.hasInfix "try-restart caddy.service" config.services.udev.extraRules)
          (lib.elem "tailscaled.service" config.systemd.services.caddy.after)
        ];
        expected = [
          config.services.tailscale.enable
          config.services.tailscale.enable
        ];
      };
      testOneCaddySitePerVhostPlusZoneCatchAll = {
        expr = lib.sort lib.lessThan (lib.attrNames caddy.virtualHosts);
        expected = lib.sort lib.lessThan (
          lib.mapAttrsToList (_: v: v.hostName) ingress.virtualHosts
          ++ lib.optional (ingress.zone != null) "*.${ingress.zone}"
        );
      };
      # Server-side callers on the host stay on loopback (unit filters), every zone site included.
      testZoneNamesResolveToLoopbackOnHost = {
        expr = lib.subtractLists (config.networking.hosts."127.0.0.1" or [ ]) (
          lib.mapAttrsToList (_: v: v.hostName) (
            lib.filterAttrs (_: v: v.certificate == "acme") ingress.virtualHosts
          )
        );
        expected = [ ];
      };
      testMagicDnsNameNotOnLoopback = {
        expr = lib.intersectLists (config.networking.hosts."127.0.0.1" or [ ]) (
          lib.mapAttrsToList (_: v: v.hostName) (
            lib.filterAttrs (_: v: v.certificate == "tailscale") ingress.virtualHosts
          )
        );
        expected = [ ];
      };
      testTailscaleCertOnlyWhenUsed = {
        expr = config.services.tailscale.permitCertUid == "caddy";
        expected = lib.any (v: v.certificate == "tailscale") (lib.attrValues ingress.virtualHosts);
      };
      # The gate's own paths go to it; every other request asks it first. Without public paths,
      # nothing but the gate is proxied before forward_auth.
      testGatedSitesAskTheGateFirst = {
        expr = forGates (
          _: v:
          let
            site = caddy.virtualHosts.${v.hostName}.extraConfig;
            gate = "127.0.0.1:${toString v.oidcGate.port}";
            beforeAuth = lib.head (lib.splitString "handle {\nforward_auth" site);
          in
          {
            gateRoutes = lib.hasPrefix "handle /oauth2/* {\nreverse_proxy ${gate}\n}\n" site;
            forwardAuth = lib.hasInfix "handle {\nforward_auth ${gate} {\nuri /oauth2/auth\n" site;
            onlyGateBeforeAuth =
              v.oidcGate.publicPaths != [ ] || lib.length (lib.splitString "reverse_proxy" beforeAuth) == 2;
          }
        );
        expected = forGates (
          _: _: {
            gateRoutes = true;
            forwardAuth = true;
            onlyGateBeforeAuth = true;
          }
        );
      };
      testGateClientPerSite = {
        expr = forGates (
          name: _: {
            inherit (config.homelab.identity.clients."gate-${name}")
              redirectUris
              pkce
              public
              owner
              ;
          }
        );
        expected = forGates (
          name: v: {
            redirectUris = [ "https://${v.hostName}/oauth2/callback" ];
            pkce = true;
            public = false;
            owner = "oidc-gate-${name}";
          }
        );
      };
      testGateUnitsLoopbackOnly = {
        expr = forGates (
          name: _:
          lib.getAttrs [
            "IPAddressDeny"
            "IPAddressAllow"
            "RestrictNetworkInterfaces"
          ] config.systemd.services."oidc-gate-${name}".serviceConfig
        );
        expected = forGates (
          _: _: {
            IPAddressDeny = "any";
            IPAddressAllow = "localhost";
            RestrictNetworkInterfaces = "lo";
          }
        );
      };
      # Loopback listener, secure host-only cookie, PKCE, a refresh token, the groups enforced.
      testGateArgs = {
        expr = forGates (
          name: v: {
            present = lib.filter (arg: !lib.hasInfix "'${arg}'" (gateExec name)) (
              [
                "--http-address=127.0.0.1:${toString v.oidcGate.port}"
                "--oidc-issuer-url=${config.homelab.identity.issuer}"
                "--redirect-url=https://${v.hostName}/oauth2/callback"
                "--code-challenge-method=S256"
                "--cookie-secure=true"
                "--scope=openid email profile groups offline_access"
                "--upstream=static://202"
              ]
              ++ map (g: "--allowed-group=${g}") v.oidcGate.allowedGroups
            );
            cookieDomain = lib.hasInfix "--cookie-domain" (gateExec name);
          }
        );
        expected = forGates (
          _: _: {
            present = [ ]; # missing arguments
            cookieDomain = false;
          }
        );
      };
    }
    // lib.optionalAttrs fixture {
      testGatedSiteWithPublicPaths = {
        expr = caddy.virtualHosts."gated.home.test".extraConfig;
        expected = ''
          handle /oauth2/* {
          reverse_proxy 127.0.0.1:4181
          }
          @oidcGatePublic path /manifest.webmanifest
          handle @oidcGatePublic {
          header X-Test gated
          reverse_proxy 127.0.0.1:3001
          }
          handle {
          forward_auth 127.0.0.1:4181 {
          uri /oauth2/auth
          @unauthenticated status 401
          handle_response @unauthenticated {
          redir * /oauth2/start?rd={uri} 302
          }
          }
          header X-Test gated
          reverse_proxy 127.0.0.1:3001
          }
        '';
      };
      testGateAllowsAnyListedGroup = {
        expr = lib.filter (lib.hasPrefix "'--allowed-group=") (lib.splitString " " (gateExec "gated"));
        expected = [
          "'--allowed-group=staff'"
          "'--allowed-group=admins'"
        ];
      };
      testHostNameFromZone = {
        expr = ingress.virtualHosts.app.hostName;
        expected = "app.home.test";
      };
      testTailscaleSiteWithUpstream = {
        expr = caddy.virtualHosts.${tailnetName}.extraConfig;
        expected = ''
          tls {
            get_certificate tailscale
          }
          reverse_proxy 127.0.0.1:3000
        '';
      };
      testHelloSite = {
        expr = caddy.virtualHosts."hello.home.test".extraConfig;
        expected = ''
          respond "hello from home.test" 200
        '';
      };
    }
    // lib.optionalAttrs (ingress.zone != null) (
      let
        inherit (ingress) zone;
        cert = config.security.acme.certs.${zone};
      in
      {
        testWildcardCertificate = {
          expr = {
            inherit (cert)
              domain
              extraDomainNames
              group
              reloadServices
              ;
          };
          expected = {
            domain = zone;
            extraDomainNames = [ "*.${zone}" ];
            group = "caddy";
            reloadServices = [ "caddy.service" ];
          };
        };
        testAcmeSitesUseTheWildcard = {
          expr = lib.sort lib.lessThan (
            lib.attrNames (lib.filterAttrs (_: s: s.useACMEHost == zone) caddy.virtualHosts)
          );
          expected = lib.sort lib.lessThan (
            [ "*.${zone}" ]
            ++ lib.mapAttrsToList (_: v: v.hostName) (
              lib.filterAttrs (_: v: v.certificate == "acme") ingress.virtualHosts
            )
          );
        };
        testUnknownNamesInZoneAnswer404 = {
          expr = caddy.virtualHosts."*.${zone}".extraConfig;
          expected = "respond 404\n";
        };
        # The placeholder from acme-<zone>.service exists before Caddy starts.
        testCaddyStartsAfterCertificate = {
          expr = lib.elem "acme-${zone}.service" config.systemd.services.caddy.after;
          expected = true;
        };
        testLegoUsesTheConfiguredDns = {
          expr = {
            inherit (cert) dnsProvider dnsResolver environmentFile;
          };
          expected = {
            inherit (ingress.acme) dnsProvider dnsResolver environmentFile;
          };
        };
        testStagingOnlyWhenAsked = {
          expr = lib.hasInfix "acme-staging" cert.server;
          expected = ingress.acme.staging;
        };
      }
    );
}
