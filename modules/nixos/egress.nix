# Audited egress for services that otherwise have none, via `homelab.egress.proxies.<name>`: one
# domain-allowlisting HTTPS proxy per client service (tinyproxy, CONNECT to 443 only). A service unit
# keeps IPAddressDeny=any + loopback and reaches exactly the listed names through its own proxy.
# Packaging: nixpkgs package (policy rule 1); the units are ours because the nixpkgs module runs a
# single instance, and all clients connect from 127.0.0.1, so one shared allowlist could not tell
# them apart (Synapse would reach GitHub, Forgejo matrix.org).
# Synapse's push proxy (matrix/isolation.nix, unit `tinyproxy`) is the older instance of the same
# pattern; moving it here renames its unit (justfile `units`, smoke), a separate change.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.egress;
  listenAddress = "127.0.0.1";

  # A proxy needs the internet, never the LAN, tailnet or link-local ranges (as in matrix/isolation.nix).
  privateRanges = [
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "100.64.0.0/10"
    "169.254.0.0/16"
    "fc00::/7"
    "fe80::/10"
  ];

  # Anchored EREs matched against the CONNECT host, one per allowed name.
  allowlist =
    name: proxy:
    pkgs.writeText "egress-${name}-allowlist" (
      lib.concatMapStrings (host: "^${lib.escapeRegex host}$\n") proxy.allow
    );

  configFile =
    name: proxy:
    pkgs.writeText "egress-${name}.conf" ''
      Listen ${listenAddress}
      Port ${toString proxy.port}
      Allow ${listenAddress}
      ConnectPort 443
      Filter "${allowlist name proxy}"
      FilterType ere
      FilterDefaultDeny yes
      FilterCaseSensitive yes
      MaxClients 20
      Timeout 600
      LogLevel Notice
    '';
in
{
  options.homelab.egress.proxies = lib.mkOption {
    description = "Per-service HTTPS egress proxies, keyed by the client service's name.";
    default = { };
    example = lib.literalExpression ''
      {
        forgejo = {
          port = 8889;
          allow = [ "github.com" ];
        };
      }
    '';
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          options = {
            port = lib.mkOption {
              type = lib.types.port;
              description = "Loopback port of this proxy (unique per host).";
            };
            allow = lib.mkOption {
              type = lib.types.nonEmptyListOf lib.types.str;
              example = [ "github.com" ];
              description = "Exact host names (no subdomains) the client may CONNECT to on port 443.";
            };
            url = lib.mkOption {
              type = lib.types.str;
              readOnly = true;
              default = "http://${listenAddress}:${toString config.port}";
              defaultText = lib.literalExpression ''"http://127.0.0.1:''${toString port}"'';
              description = "Proxy URL for the client's HTTPS_PROXY.";
            };
            unit = lib.mkOption {
              type = lib.types.str;
              readOnly = true;
              default = "egress-${name}.service";
              description = "The proxy's systemd unit.";
            };
          };
        }
      )
    );
  };

  config = lib.mkIf (cfg.proxies != { }) {
    assertions = [
      {
        assertion =
          let
            ports = lib.mapAttrsToList (_: p: p.port) cfg.proxies;
          in
          lib.length ports == lib.length (lib.unique ports);
        message = "homelab.egress.proxies: every proxy needs its own port";
      }
    ];

    systemd.services = lib.mapAttrs' (
      name: proxy:
      lib.nameValuePair "egress-${name}" {
        description = "HTTPS egress proxy for ${name} (allowlist: ${lib.concatStringsSep ", " proxy.allow})";
        after = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.tinyproxy} -d -c ${configFile name proxy}";
          ExecReload = "${pkgs.coreutils}/bin/kill -SIGHUP $MAINPID";
          KillSignal = "SIGINT";
          Restart = "on-failure";
          DynamicUser = true;
          IPAddressDeny = privateRanges;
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
          SystemCallArchitectures = "native";
          SystemCallFilter = [ "@system-service" ];
        };
      }
    ) cfg.proxies;
  };
}
