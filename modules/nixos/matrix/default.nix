# Matrix homeserver (Synapse behind Caddy) plus mautrix bridges, configured via `homelab.matrix`.
{ lib, ... }:

{
  imports = [
    # Shared platform modules; a host may import them too (same path, imported once).
    ../postgres.nix
    ../ingress.nix
    ../backup.nix
    ./synapse.nix
    ./isolation.nix
    ./bridges/whatsapp.nix
    ./bridges/signal.nix
    ./bridges/telegram.nix
  ];

  options.homelab.matrix = {
    enable = lib.mkEnableOption "the Matrix stack (Synapse, PostgreSQL, Caddy, isolation policy)";
    domain = lib.mkOption {
      type = lib.types.str;
      example = "host.tailnet-name.ts.net";
      description = "server_name and public host name; a MagicDNS name keeps it tailnet-only.";
    };
    admins = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "@alice:host.tailnet-name.ts.net" ];
      description = "Matrix IDs granted admin on every bridge.";
    };
    synapseSecretFile = lib.mkOption {
      type = lib.types.path;
      description = "Synapse YAML with secrets (registration_shared_secret, macaroon/form keys).";
    };
  };
}
