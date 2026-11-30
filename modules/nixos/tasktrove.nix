# Tasks and projects (TaskTrove: Todoist-like, natural-language dates, recurrence, Kanban, calendar) at
# `tasks.<zone>`, via `homelab.tasktrove`. Single-user web app + PWA, data in one JSON file.
# Packaging: not in nixpkgs, so policy rule 3: the upstream image pinned by tag and digest, loaded from
# the store (dockerTools.pullImage, same digest), so nothing pulls at runtime. License: "Sustainable Use
# License" (source-available, personal use allowed); upstream quiet since 2026-01-09. Both accepted by
# the user for S15b; the data stays portable (one JSON file, REST API).
#
# Login: Pocket ID in front of everything (the ingress OIDC gate, members of `allowedGroups` only:
# every member sees the same tasks), the app's own password behind it. Only the PWA manifest and
# icons pass without login (iOS fetches them without cookies). The gate covers the API too, so a
# script or agent uses the loopback port with the app's API token instead.
# TaskTrove's auth is on only with AUTH_SECRET; its password is set once through /api/initial-setup,
# which stays open until a password exists, so `tasktrove-setup` sets it from agenix right after the
# first start. Changing TASKTROVE_PASSWORD later changes nothing (the hash lives in data.json).
#
# Outbound calls (S15b Log): the browser fetches GitHub's latest-release API hourly (no setting), blocked
# by this vhost's Content-Security-Policy (`connect-src 'self'`); fonts ship in the image; the server
# makes none. The container has no network anyway: it runs in its own network namespace
# (/run/netns/tasktrove) that holds only `lo`, so there is no interface, route, DNS or host to reach,
# and the app listens on that namespace's 127.0.0.1. The one way in is `tasktrove-proxy`
# (systemd-socket-proxyd): systemd opens its socket on the host's 127.0.0.1:3180 and starts the proxy
# inside the namespace, where it connects to the app. (A podman `--internal` network was tried first:
# netavark gives an internal bridge no host address, so the host cannot reach the container at all.)
#
# Container: runs as `tasktrove` (not the image's root, not uid 1000 = the admin), read-only root,
# no capabilities, writes only `data/` and `backups/` (its own zip backups, off by default).
#
# Backup: TaskTrove rewrites data.json in place (truncate + write, no rename), so a copy taken mid-write
# can be torn. The backup's pre hook copies it to `snapshot/data.json` once two reads agree and parse;
# the live file is excluded. Restore: extract var/lib/tasktrove, then
#   install -o tasktrove -g tasktrove -m 0640 /var/lib/tasktrove/snapshot/data.json /var/lib/tasktrove/data/data.json
# and start podman-tasktrove.service.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.tasktrove;
  port = 3180; # loopback forward into the container: Caddy's upstream, smoke, a future API client
  gatePort = 4180; # the site's Pocket ID gate (oauth2-proxy)
  appPort = 3000; # on the namespace's loopback

  # Served without login: the PWA manifest and the icons the pages link (public anyway).
  publicPaths = [
    "/manifest.webmanifest"
    "/web-app-manifest-*"
    "/apple-icon.png"
    "/icon0.svg"
    "/icon1.png"
    "/favicon.ico"
  ];
  stateDir = "/var/lib/tasktrove";
  dataFile = "${stateDir}/data/data.json";
  snapshotDir = "${stateDir}/snapshot";
  netns = "/run/netns/tasktrove"; # `ip netns` name tasktrove
  ip = "${pkgs.iproute2}/bin/ip";
  containerUnit = "podman-tasktrove"; # from virtualisation.oci-containers.containers.tasktrove
  container = "${containerUnit}.service";
  ids = "${toString cfg.uid}:${toString cfg.uid}";

  image = pkgs.dockerTools.pullImage {
    imageName = "ghcr.io/dohsimpson/tasktrove";
    imageDigest = "sha256:ecfda986ed36909cde78cbdec8b3b39eb60e39be41df3e42afdb102baba9850b";
    hash = "sha256-WhiJSW5DmN8U6yHGjilv5aSQfzyqxCI+v5+Yrsq+HYA=";
    finalImageName = "ghcr.io/dohsimpson/tasktrove";
    finalImageTag = "v0.12.4";
    os = "linux";
    arch = "amd64";
  };

  # Browsers load nothing from elsewhere: blocks the hourly GitHub release check (connect-src) and any
  # third-party script, style, font or image. Next.js needs inline scripts and styles.
  csp = lib.concatStringsSep "; " [
    "default-src 'self'"
    "script-src 'self' 'unsafe-inline'"
    "style-src 'self' 'unsafe-inline'"
    "img-src 'self' data: blob:"
    "font-src 'self' data:"
    "connect-src 'self'"
    "worker-src 'self'"
    "manifest-src 'self'"
    "object-src 'none'"
    "base-uri 'self'"
    "frame-ancestors 'none'"
  ];

  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };

  hardening = {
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
  };

  # Sets the app password once (409 = one exists). The body goes over stdin and is built from the
  # environment, so the password is never an argument.
  setup = pkgs.writeShellApplication {
    name = "tasktrove-setup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      base=http://127.0.0.1:${toString port}
      for _ in $(seq 180); do
        [[ $(curl -s --max-time 5 -o /dev/null -w '%{http_code}' "$base/api/health") != 000 ]] && break
        sleep 1
      done
      code=$(jq -n '{password: env.TASKTROVE_PASSWORD}' |
        curl -sS --max-time 30 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
          --data @- "$base/api/initial-setup")
      case $code in
        200) echo "password set" ;;
        409) echo "password already set" ;;
        *)
          echo "initial setup failed: HTTP $code" >&2
          exit 1
          ;;
      esac
    '';
  };

  # A consistent copy of data.json for the archive: two reads that agree and parse as an object.
  snapshot = pkgs.writeShellApplication {
    name = "tasktrove-snapshot";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.jq
    ];
    text = ''
      install -d -m 0700 ${snapshotDir}
      if [[ ! -e ${dataFile} ]]; then
        rm -f ${snapshotDir}/data.json # not initialized yet
        exit 0
      fi
      tmp=$(mktemp -d)
      trap 'rm -rf "$tmp"' EXIT
      for _ in $(seq 30); do
        cp ${dataFile} "$tmp/a"
        sleep 0.2
        cp ${dataFile} "$tmp/b"
        if cmp -s "$tmp/a" "$tmp/b" && jq -e 'type == "object"' "$tmp/a" >/dev/null 2>&1; then
          install -m 0400 "$tmp/a" ${snapshotDir}/data.json
          exit 0
        fi
        sleep 1
      done
      echo "tasktrove: no consistent copy of ${dataFile} after 30 tries" >&2
      exit 1
    '';
  };
in
{
  imports = [
    # Shared platform modules; a host may import them too (same path, imported once).
    ./ingress.nix
    ./backup.nix
    ./identity.nix
    ./containers.nix
  ];

  options.homelab.tasktrove = {
    enable = lib.mkEnableOption "TaskTrove at tasks.<zone> (single user, behind Pocket ID)";
    environmentFile = lib.mkOption {
      type = lib.types.path;
      description = ''
        Env file with AUTH_SECRET (signs the app's session cookie; set = login required) and
        TASKTROVE_PASSWORD (the app's own password, set once at the first start).
      '';
    };
    allowedGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "tasktrove" ];
      description = ''
        Pocket ID groups let through the gate. TaskTrove has one account: everyone let in shares
        the same tasks.
      '';
    };
    uid = lib.mkOption {
      type = lib.types.int;
      default = 65532;
      description = ''
        uid and gid of `tasktrove`, which the container runs as and which owns the state on the host
        (default: the distroless base image's `nonroot`).
      '';
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set the file inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets.tasktrove-env.file = config.homelab.secrets.dir + "/tasktrove.env.age";
        homelab.tasktrove.environmentFile = lib.mkDefault config.age.secrets.tasktrove-env.path;
      })
      {
        homelab = {
          containers.enable = true;

          backup = {
            paths = [ stateDir ];
            exclude = [ dataFile ];
            hooks.tasktrove = {
              pre = lib.getExe snapshot;
              readWritePaths = [ snapshotDir ];
            };
          };

          ingress = {
            enable = true;
            virtualHosts.tasks = {
              upstream = "127.0.0.1:${toString port}";
              extraConfig = ''
                header Content-Security-Policy "${csp}"
              '';
              oidcGate = {
                enable = true;
                port = gatePort;
                inherit (cfg) allowedGroups;
                inherit publicPaths;
                displayName = "TaskTrove";
              };
            };
          };

          identity.enable = true;
        };

        users = {
          users.tasktrove = {
            isSystemUser = true;
            inherit (cfg) uid;
            group = "tasktrove";
          };
          groups.tasktrove.gid = cfg.uid;
        };

        virtualisation.oci-containers.containers.tasktrove = {
          image = "${image.imageName}:${image.imageTag}";
          imageFile = image;
          pull = "never";
          user = ids;
          environment = {
            HOSTNAME = "127.0.0.1"; # the namespace's loopback, where the forward connects
            # Redirects (to /signin, after login) are built from the request URL, which in the container is
            # http://localhost:3000 whatever Host Caddy sends; NextAuth rewrites it to AUTH_URL only when set.
            AUTH_URL = "https://${config.homelab.ingress.virtualHosts.tasks.hostName}";
            PORT = toString appPort;
            NEXT_TELEMETRY_DISABLED = "1";
            TZ = if config.time.timeZone != null then config.time.timeZone else "UTC";
          };
          environmentFiles = [ cfg.environmentFile ];
          volumes = [
            "${stateDir}/data:/app/data:rw"
            "${stateDir}/backups:/app/backups:rw"
          ];
          networks = [ "ns:${netns}" ];
          capabilities.ALL = false;
          extraOptions = [
            "--read-only"
            "--security-opt=no-new-privileges"
            # Next.js caches optimized images and fetches here; nothing that must survive a restart.
            "--tmpfs=/app/apps/web/.next/cache:rw,size=64m,mode=1777"
            "--memory=1g"
          ];
        };

        systemd = {
          services = {
            # A network namespace with nothing but loopback: the container's whole network. Nothing
            # is ever added to it (no veth, no route), so the container reaches neither the host nor
            # the internet. The container (Requires=) restarts with it.
            tasktrove-netns = {
              description = "TaskTrove's network namespace (loopback only)";
              before = [ container ];
              requiredBy = [ container ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                ExecStartPre = "-${ip} netns delete tasktrove";
                ExecStart = [
                  "${ip} netns add tasktrove"
                  "${ip} -n tasktrove link set lo up"
                ];
                ExecStop = "${ip} netns delete tasktrove";
              };
            };

            ${containerUnit} = {
              after = [ "tasktrove-netns.service" ];
              requires = [ "tasktrove-netns.service" ];
            };

            # systemd listens on the host's loopback (the .socket unit has no namespace) and starts the
            # proxy inside the container's namespace, where 127.0.0.1 is the app.
            tasktrove-proxy = {
              description = "Loopback forward into TaskTrove's network namespace";
              requires = [ "tasktrove-proxy.socket" ];
              bindsTo = [ "tasktrove-netns.service" ];
              after = [
                "tasktrove-proxy.socket"
                "tasktrove-netns.service"
                container
              ];
              wants = [ container ];
              serviceConfig =
                hardening
                // loopbackOnly
                // {
                  ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString appPort}";
                  NetworkNamespacePath = netns;
                  DynamicUser = true;
                };
            };

            tasktrove-setup = {
              description = "TaskTrove's own password, set once";
              # Runs with every (re)start of the container: a restored or lost data.json gets the password again.
              wantedBy = [
                "multi-user.target"
                container
              ];
              after = [
                container
                "tasktrove-proxy.socket"
              ];
              requires = [ container ];
              partOf = [ container ];
              serviceConfig =
                hardening
                // loopbackOnly
                // {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  ExecStart = lib.getExe setup;
                  EnvironmentFile = cfg.environmentFile;
                  DynamicUser = true;
                };
            };
          };

          sockets.tasktrove-proxy = {
            description = "Loopback listener of TaskTrove";
            wantedBy = [ "sockets.target" ];
            listenStreams = [ "127.0.0.1:${toString port}" ];
          };

          tmpfiles.rules = [
            "d ${stateDir} 0750 tasktrove tasktrove -"
            "d ${stateDir}/data 0750 tasktrove tasktrove -"
            "d ${stateDir}/backups 0750 tasktrove tasktrove -"
            "d ${snapshotDir} 0700 root root -"
          ];
        };
      }
    ]
  );
}
