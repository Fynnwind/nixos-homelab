# Eval tests for homelab.matrix: the tailnet-only isolation layers (isolation.nix) as generated config.
# Pins what the VM test and smoke check at runtime, in seconds and on every host that runs Matrix.
{ self, lib }:

let
  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };
  filterOf =
    unit: config:
    lib.getAttrs (lib.attrNames loopbackOnly) config.systemd.services.${unit}.serviceConfig;

  # Interfaces (plus "*" for all of them) on which the firewall opens `port`.
  openOn =
    proto: port: fw:
    lib.optional (lib.elem port fw."allowed${proto}Ports") "*"
    ++ lib.attrNames (lib.filterAttrs (_: i: lib.elem port i."allowed${proto}Ports") fw.interfaces);
in
{
  module = {
    imports = [ self.nixosModules.matrix ];
    homelab.matrix = {
      enable = true;
      domain = "matrix.test";
      synapseSecretFile = "/run/test/synapse-secrets.yaml";
    };
    services.tailscale.enable = true; # the udev restart of Caddy only exists with tailscaled
  };

  appliesTo = config: config.homelab.matrix.enable;

  tests =
    config:
    let
      synapse = config.services.matrix-synapse.settings;
      caddy = config.services.caddy;
      fw = config.networking.firewall;
    in
    {
      # Layer 1: Synapse config
      testFederationNobody = {
        expr = synapse.federation_domain_whitelist;
        expected = [ ];
      };
      testNoKeyServers = {
        expr = synapse.trusted_key_servers;
        expected = [ ];
      };
      testNoPublicRoomsOverFederation = {
        expr = synapse.allow_public_rooms_over_federation;
        expected = false;
      };
      testNoUrlPreviews = {
        expr = synapse.url_preview_enabled;
        expected = false;
      };
      testPushWithoutContent = {
        expr = synapse.push.include_content;
        expected = false;
      };

      # Layer 2: listeners
      testSynapseListensOnLoopbackOnly = {
        expr = lib.unique (lib.concatMap (l: l.bind_addresses) synapse.listeners);
        expected = [ "127.0.0.1" ];
      };
      testSynapseServesClientApiOnly = {
        expr = lib.unique (lib.concatMap (l: lib.concatMap (r: r.names) l.resources) synapse.listeners);
        expected = [ "client" ];
      };
      testPostgresNoTcp = {
        expr = config.services.postgresql.settings.listen_addresses;
        expected = "localhost";
      };
      testProxyOnLoopback = {
        expr = config.services.tinyproxy.settings.Listen;
        expected = "127.0.0.1";
      };
      testProxyDenyByDefault = {
        expr = lib.toList config.services.tinyproxy.settings.FilterDefaultDeny;
        expected = [ true ];
      };
      testSynapsePushViaProxy = {
        expr = config.systemd.services.matrix-synapse.environment.HTTPS_PROXY;
        expected = "http://127.0.0.1:8888";
      };
      testCaddyHttpsOnlyNoQuic = {
        expr = map (s: lib.hasInfix s caddy.globalConfig) [
          "auto_https off"
          "protocols h1 h2"
        ];
        expected = [
          true
          true
        ];
      };
      testCaddyNoPlainHttpSites = {
        expr = lib.filter (n: lib.hasPrefix "http://" n || lib.hasSuffix ":80" n) (
          lib.attrNames caddy.virtualHosts
        );
        expected = [ ];
      };
      testMatrixVhostUsesTailscaleCert = {
        expr =
          lib.hasInfix "get_certificate tailscale"
            caddy.virtualHosts.${config.homelab.matrix.domain}.extraConfig;
        expected = true;
      };

      # Layer 3: systemd egress filters
      testSynapseNoEgress = {
        expr = filterOf "matrix-synapse" config;
        expected = loopbackOnly;
      };
      testPostgresNoEgress = {
        expr = filterOf "postgresql" config;
        expected = loopbackOnly;
      };
      testCaddyTailnetAndLoopbackOnly = {
        expr = filterOf "caddy" config;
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
      testProxyNoPrivateRanges = {
        expr = lib.all (r: lib.elem r config.systemd.services.tinyproxy.serviceConfig.IPAddressDeny) [
          "10.0.0.0/8"
          "172.16.0.0/12"
          "192.168.0.0/16"
          "100.64.0.0/10"
        ];
        expected = true;
      };
      # The filter resolves tailscale0 once per start: udev restarts Caddy when tailscaled recreates it.
      testCaddyFollowsTailscale0 = {
        expr = lib.hasInfix "try-restart caddy.service" config.services.udev.extraRules;
        expected = config.services.tailscale.enable;
      };

      # Layer 4: firewall
      testHttpsOnTailnetOnly = {
        expr = openOn "TCP" 443 fw;
        expected = [ "tailscale0" ];
      };
      testNoQuic = {
        expr = openOn "UDP" 443 fw;
        expected = [ ];
      };
      testNoPlainHttp = {
        expr = openOn "TCP" 80 fw;
        expected = [ ];
      };
    };
}
