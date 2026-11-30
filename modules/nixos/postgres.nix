# Shared PostgreSQL server for every service on a host: pinned major, loopback only, no egress.
# Packaging: nixpkgs module + package (policy rule 1). Services register a database with
# `homelab.postgres.databases.<name>`; backups (S10) read the `dumps` list.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.postgres;
in
{
  options.homelab.postgres = {
    enable = lib.mkEnableOption "the shared PostgreSQL server";
    package = lib.mkOption {
      type = lib.types.package;
      # A versioned attribute, never nixpkgs' choice (stateVersion-derived, or `postgresql`, which
      # moves with nixpkgs): the major only changes on purpose. The default is for new hosts, which
      # start on the newest major; a host with data pins its own and migrates (pg_upgrade or
      # dump/restore) before raising it. Raise this default when nixpkgs adds a major.
      default = pkgs.postgresql_18;
      defaultText = lib.literalExpression "pkgs.postgresql_18";
      description = "PostgreSQL server package; changing the major of a host with data needs a migration.";
    };
    databases = lib.mkOption {
      description = "Databases on the shared server, each owned by a role of the same purpose.";
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              owner = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Role that owns the database (created, no password: peer auth).";
              };
              create = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = ''
                  Create the database with default settings (`ensureDatabases`). false: the service
                  creates it itself, after `postgresql-setup.service` (Synapse needs C collation).
                '';
              };
            };
          }
        )
      );
    };
    dumps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = lib.attrNames cfg.databases;
      defaultText = lib.literalExpression "attrNames config.homelab.postgres.databases";
      description = "Databases a backup must dump (consumed by the backup module, S10).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = lib.mapAttrsToList (name: db: {
      assertion = db.create -> db.owner == name;
      message = "homelab.postgres.databases.${name}: create = true needs owner = \"${name}\" (ensureDBOwnership)";
    }) cfg.databases;

    services.postgresql = {
      enable = true;
      inherit (cfg) package;
      enableTCPIP = false; # unix socket + localhost only; services connect locally
      ensureDatabases = lib.attrNames (lib.filterAttrs (_: db: db.create) cfg.databases);
      ensureUsers = lib.mapAttrsToList (
        _: db:
        {
          name = db.owner;
        }
        // lib.optionalAttrs db.create { ensureDBOwnership = true; }
      ) cfg.databases;
    };

    # Kernel-enforced: the server never talks to anything but loopback (also a layer of the Matrix
    # isolation policy, matrix/isolation.nix).
    systemd.services.postgresql.serviceConfig = {
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
      RestrictNetworkInterfaces = "lo";
    };
  };
}
