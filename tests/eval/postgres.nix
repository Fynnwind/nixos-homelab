# Eval tests for homelab.postgres: pinned major, loopback only, and what `databases` generates.
{ self, lib }:

{
  module = {
    imports = [ self.nixosModules.postgres ];
    homelab.postgres = {
      enable = true;
      databases = {
        app = { }; # the common case: created by the module, owned by the role of the same name
        custom.create = false; # created by its service (like Synapse's C-collation database)
      };
    };
  };

  appliesTo = config: config.homelab.postgres.enable;

  tests =
    config:
    let
      pg = config.services.postgresql;
      fixture = config.homelab.postgres.databases ? app; # true on the `module` target only (its fixture)
    in
    {
      # New hosts start on the newest major; testnixos's data stays on 15 until a migration.
      testMajorPinned = {
        expr = lib.versions.major pg.package.version;
        expected = if fixture then "18" else { testnixos = "15"; }.${config.networking.hostName};
      };
      testNoTcp = {
        expr = [
          pg.enableTCPIP
          pg.settings.listen_addresses
        ];
        expected = [
          false
          "localhost"
        ];
      };
      testNoEgress = {
        expr = lib.getAttrs [
          "IPAddressDeny"
          "IPAddressAllow"
          "RestrictNetworkInterfaces"
        ] config.systemd.services.postgresql.serviceConfig;
        expected = {
          IPAddressDeny = "any";
          IPAddressAllow = "localhost";
          RestrictNetworkInterfaces = "lo";
        };
      };
      testEveryDatabaseIsDumped = {
        expr = config.homelab.postgres.dumps;
        expected = lib.attrNames config.homelab.postgres.databases;
      };
    }
    // lib.optionalAttrs fixture {
      testCreatedDatabases = {
        expr = pg.ensureDatabases;
        expected = [ "app" ];
      };
      testRolesAndOwnership = {
        expr = map (u: { inherit (u) name ensureDBOwnership; }) pg.ensureUsers;
        expected = [
          {
            name = "app";
            ensureDBOwnership = true;
          }
          {
            name = "custom";
            ensureDBOwnership = false;
          }
        ];
      };
    };
}
