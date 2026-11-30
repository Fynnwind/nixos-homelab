# Failure alerts to a Matrix room on the local Synapse, via `homelab.alerts`: every system service
# that fails posts its name, result and host. No new egress: the sender reaches Synapse on loopback.
#
# Wiring (option B of the S10 brief): a top-level `service.d` drop-in gives every service
# `OnFailure=alert@%n.service`; alert@ itself is exempt, so a failed alert cannot alert. So are the
# anonymous `systemd-run` units (`run-*`): whoever started one sees its result already (S11: a
# mistyped command posted an alert). Option A
# (modules register their units) misses exactly the unit nobody remembered to register, and an
# unnoticed failure is what this module exists to prevent. Noise is bounded per failing unit by the
# start limit of its alert@ instance.
#
# Known limits: alerts travel through Synapse, so a failed Synapse cannot report itself (alert@ waits
# for a Synapse start in progress and retries). The room is unencrypted (the bot has no crypto
# store): messages carry unit, result and host only, never log lines, which can hold contact names.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  cfg = config.homelab.alerts;
  synapsePort = (import ./matrix/ports.nix).synapse;

  send = pkgs.writeShellApplication {
    name = "homelab-alert";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      config.systemd.package
    ];
    # MONITOR_* come from systemd (OnFailure=); a retry may lack them, then systemctl fills in.
    text = ''
      unit=''${MONITOR_UNIT:-$1}
      result=''${MONITOR_SERVICE_RESULT:-$(systemctl show "$unit" -p Result --value)}
      detail=''${MONITOR_EXIT_CODE:+ (''${MONITOR_EXIT_CODE} ''${MONITOR_EXIT_STATUS:-})}
      body="$unit failed on ${config.networking.hostName}: $result$detail"

      api=${cfg.homeserver}/_matrix/client/v3
      uri() { jq -rn --arg s "$1" '$s | @uri'; }
      # The token goes to curl as config on stdin, never as an argument (visible in ps).
      call() {
        printf 'header = "Authorization: Bearer %s"\n' "$MATRIX_ALERTS_TOKEN" |
          curl -fsS --max-time 20 --config - "$@"
      }

      room=${lib.escapeShellArg cfg.room}
      if [[ $room == "#"* ]]; then
        room=$(call "$api/directory/room/$(uri "$room")" | jq -er .room_id)
      fi
      call -X PUT "$api/rooms/$(uri "$room")/send/m.room.message/alert-$INVOCATION_ID" \
        --data "$(jq -n --arg body "$body" '{msgtype: "m.text", body: $body}')" >/dev/null
      echo "sent: $body"
    '';
  };

  # Top-level drop-in for every service, and its reset for alert@ (an empty OnFailure= clears the
  # list; same file name, so it also masks the top-level one, whichever way systemd orders them).
  dropIns = {
    every = pkgs.writeTextFile {
      name = "homelab-alert-dropin";
      destination = "/lib/systemd/system/service.d/10-homelab-alert.conf";
      text = ''
        [Unit]
        OnFailure=alert@%n.service
      '';
    };
    exempt = pkgs.writeTextFile {
      name = "homelab-alert-exempt";
      destination = "/lib/systemd/system/alert@.service.d/10-homelab-alert.conf";
      text = ''
        [Unit]
        OnFailure=
      '';
    };
    # A prefix drop-in: applies to every unit whose name starts with `run-`.
    interactive = pkgs.writeTextFile {
      name = "homelab-alert-exempt-run";
      destination = "/lib/systemd/system/run-.service.d/10-homelab-alert.conf";
      text = ''
        [Unit]
        OnFailure=
      '';
    };
  };
in
{
  options.homelab.alerts = {
    enable = lib.mkEnableOption "Matrix alerts for every failed system service";
    room = lib.mkOption {
      type = lib.types.str;
      example = "#alerts:host.tailnet-name.ts.net";
      description = "Room ID or alias the alerts are posted to (the alert account must be a member).";
    };
    homeserver = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString synapsePort}";
      description = "Homeserver URL; loopback, since alert@ may reach localhost only.";
    };
    environmentFile = lib.mkOption {
      type = lib.types.path;
      description = "Env file with MATRIX_ALERTS_TOKEN, the access token of the alert account.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set environmentFile at run time.
      (lib.optionalAttrs (options ? age) {
        age.secrets.matrix-alerts-env.file = config.homelab.secrets.dir + "/matrix-alerts.env.age";
        homelab.alerts.environmentFile = lib.mkDefault config.age.secrets.matrix-alerts-env.path;
      })
      {
        systemd = {
          packages = lib.attrValues dropIns;

          services."alert@" = {
            description = "Matrix alert: %i failed";
            # A Synapse start in progress (boot, activation) is waited for, not raced.
            after = lib.optional config.services.matrix-synapse.enable "matrix-synapse.service";
            # Per failing unit: at most 5 starts (retries included) an hour, so a flapping unit
            # cannot flood the room.
            startLimitIntervalSec = 3600;
            startLimitBurst = 5;
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${lib.getExe send} %i";
              EnvironmentFile = cfg.environmentFile;
              Restart = "on-failure"; # Synapse restarting, or not up yet
              RestartSec = "30s";
              DynamicUser = true;
              UMask = "0077";
              # Loopback only: Synapse is the one peer.
              IPAddressDeny = "any";
              IPAddressAllow = "localhost";
              RestrictNetworkInterfaces = "lo";
              RestrictAddressFamilies = [
                "AF_UNIX" # systemctl show, over D-Bus
                "AF_INET"
                "AF_INET6"
              ];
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
              RestrictNamespaces = true;
              RestrictRealtime = true;
              RestrictSUIDSGID = true;
              SystemCallArchitectures = "native";
              SystemCallFilter = [ "@system-service" ];
            };
          };
        };
      }
    ]
  );
}
