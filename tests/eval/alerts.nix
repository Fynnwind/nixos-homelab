# Eval tests for homelab.alerts: every service is wired to alert@, alert@ cannot recurse, is rate
# limited and reaches loopback only, and its token stays out of the store.
{ self, lib }:

{
  module = {
    imports = [ self.nixosModules.alerts ];
    homelab.alerts = {
      enable = true;
      room = "#alerts:matrix.test";
      environmentFile = "/run/test/alerts.env";
    };
  };

  appliesTo = config: config.homelab.alerts.enable or false; # hosts import the module to use it

  tests =
    config:
    let
      unit = config.systemd.services."alert@";
      # Drop-in files shipped through systemd.packages, as { <path under lib/systemd/system> = text; }.
      dropIns = lib.listToAttrs (
        map (p: lib.nameValuePair (lib.removePrefix "/lib/systemd/system/" p.destination) p.text) (
          lib.filter (p: p ? destination && lib.hasPrefix "homelab-alert" p.name) config.systemd.packages
        )
      );
    in
    {
      testEveryServiceAlerts = {
        expr = dropIns."service.d/10-homelab-alert.conf" or null;
        expected = "[Unit]\nOnFailure=alert@%n.service\n";
      };
      # Same file name as the top-level drop-in: masks it, and the empty value resets it either way.
      testAlertItselfExempt = {
        expr = dropIns."alert@.service.d/10-homelab-alert.conf" or null;
        expected = "[Unit]\nOnFailure=\n";
      };
      testInteractiveRunsExempt = {
        expr = dropIns."run-.service.d/10-homelab-alert.conf" or null;
        expected = "[Unit]\nOnFailure=\n";
      };
      testRateLimited = {
        expr = {
          inherit (unit) startLimitBurst startLimitIntervalSec;
        };
        expected = {
          startLimitBurst = 5;
          startLimitIntervalSec = 3600;
        };
      };
      testLoopbackOnly = {
        expr = lib.getAttrs [
          "IPAddressDeny"
          "IPAddressAllow"
          "RestrictNetworkInterfaces"
        ] unit.serviceConfig;
        expected = {
          IPAddressDeny = "any";
          IPAddressAllow = "localhost";
          RestrictNetworkInterfaces = "lo";
        };
      };
      testHomeserverOnLoopback = {
        expr = lib.hasPrefix "http://127.0.0.1:" config.homelab.alerts.homeserver;
        expected = true;
      };
      testUnprivileged = {
        expr = [
          unit.serviceConfig.DynamicUser
          unit.serviceConfig.CapabilityBoundingSet
        ];
        expected = [
          true
          ""
        ];
      };
      testTokenNotInStore = {
        expr = lib.hasPrefix builtins.storeDir (toString unit.serviceConfig.EnvironmentFile);
        expected = false;
      };
    };
}
