# Synapse homeserver on PostgreSQL (homelab.postgres), exposed to the tailnet by homelab.ingress.
{
  config,
  lib,
  options,
  ...
}:

let
  cfg = config.homelab.matrix;
  synapsePort = (import ./ports.nix).synapse;
  # The server's own client: pkgs.postgresql can be a different major than the running server.
  psql = "${config.services.postgresql.package}/bin/psql";
in
{
  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # agenix only where it is loaded (hosts, via base); VM tests set synapseSecretFile inline.
      (lib.optionalAttrs (options ? age) {
        age.secrets.synapse-secrets = {
          file = config.homelab.secrets.dir + "/matrix/synapse-secrets.yaml.age";
          owner = "matrix-synapse";
        };
        homelab.matrix.synapseSecretFile = lib.mkDefault config.age.secrets.synapse-secrets.path;
      })
      {
        homelab = {
          # The role only: init-synapse-db below creates the database (Synapse needs C collation).
          postgres = {
            enable = true;
            databases.matrix-synapse.create = false;
          };

          # Signing key and media; the database is dumped via homelab.postgres.dumps.
          backup.paths = [ config.services.matrix-synapse.dataDir ];

          # The client API on the tailnet over HTTPS; every path outside it answers 404. The
          # certificate is the host's MagicDNS one while server_name is that name (D1b in the S09 brief).
          ingress = {
            enable = true;
            virtualHosts.matrix = {
              hostName = cfg.domain;
              certificate = "tailscale";
              extraConfig = ''
                @matrix path /_matrix/client/* /_matrix/media/* /_synapse/client/*
                handle @matrix {
                  reverse_proxy localhost:${toString synapsePort}
                }
                handle {
                  respond 404
                }
              '';
            };
          };
        };

        services = {
          matrix-synapse = {
            enable = true;
            settings = {
              server_name = cfg.domain;
              public_baseurl = "https://${cfg.domain}";
              listeners = [
                {
                  port = synapsePort;
                  bind_addresses = [ "127.0.0.1" ];
                  type = "http";
                  tls = false;
                  x_forwarded = true;
                  resources = [
                    {
                      names = [ "client" ]; # no "federation": tailnet-only hub (see isolation.nix)
                      compress = false;
                    }
                  ];
                }
              ];
            };
            extraConfigFiles = [ cfg.synapseSecretFile ];
          };
        };

        systemd.services.init-synapse-db = {
          description = "Initialize Synapse Database with C Collation";
          wantedBy = [ "matrix-synapse.service" ];
          before = [ "matrix-synapse.service" ];
          # postgresql-setup creates the matrix-synapse role (ensureUsers) the DB is owned by.
          after = [ "postgresql-setup.service" ];
          requires = [ "postgresql-setup.service" ];
          serviceConfig = {
            Type = "oneshot";
            User = "postgres";
          };
          script = ''
            # Check if the database exists
            if ! ${psql} -tAc "SELECT 1 FROM pg_database WHERE datname = 'matrix-synapse'" | grep -q 1; then
              # Create it with the exact strict collation required by Synapse
              ${psql} -c "CREATE DATABASE \"matrix-synapse\" WITH LC_COLLATE='C' LC_CTYPE='C' TEMPLATE=template0 OWNER=\"matrix-synapse\";"
            fi
          '';
        };
      }
    ]
  );
}
