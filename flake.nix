{
  description = "Homelab NixOS modules: self-hosted services behind a tailnet, with tests";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    hermes-agent.url = "github:NousResearch/hermes-agent";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      ...
    }:
    let
      system = "x86_64-linux"; # build/tooling platform; hosts set theirs in hardware-configuration

      inherit (nixpkgs) lib;
      pkgs = nixpkgs.legacyPackages.${system};
      tooling = import ./nix/tooling.nix { inherit pkgs; };
    in
    {
      # Hosts live in a separate (private) flake that takes this one as input `homelab`, makes its
      # nixpkgs, agenix, home-manager and hermes-agent follow it, passes its `inputs` as specialArgs and
      # sets `homelab.secrets.dir`. See README.md.

      # Reusable building blocks, one per concern. External flake modules are imported inside them.
      nixosModules = {
        base = ./modules/nixos/base.nix;
        networking = ./modules/nixos/networking.nix;
        users = ./modules/nixos/users.nix;
        postgres = ./modules/nixos/postgres.nix; # shared server, homelab.postgres.databases.<name>
        ingress = ./modules/nixos/ingress.nix; # tailnet-only Caddy, homelab.ingress.virtualHosts.<name>
        backup = ./modules/nixos/backup.nix; # borg, homelab.backup.{paths,sqlite}; Postgres dumps automatic
        alerts = ./modules/nixos/alerts.nix; # failed services post to a Matrix room, homelab.alerts.room
        identity = ./modules/nixos/identity.nix; # Pocket ID (OIDC, passkeys), homelab.identity.clients.<name>
        nextcloud = ./modules/nixos/nextcloud.nix; # files, CalDAV/CardDAV, tasks at cloud.<zone>, OIDC login
        forgejo = ./modules/nixos/forgejo.nix; # Forgejo LTS at git.<zone>, git on port 22, homelab.forgejo.pushMirrors
        egress = ./modules/nixos/egress.nix; # per-service HTTPS allowlist proxies, homelab.egress.proxies.<name>
        notes = ./modules/nixos/notes; # Obsidian LiveSync (CouchDB) at notes.<zone> + agent inbox (livesync-bridge, git history)
        immich = ./modules/nixos/immich.nix; # photos and videos at photos.<zone> (containers, OIDC, CPU machine learning)
        tasktrove = ./modules/nixos/tasktrove.nix; # TaskTrove (pinned container, no egress) at tasks.<zone> behind Pocket ID
        matrix = ./modules/nixos/matrix;
        hermes = ./modules/nixos/hermes.nix;
        containers = ./modules/nixos/containers.nix; # podman, the one runtime per host
      };

      # The user environment, same conventions as nixosModules; `default` imports all of them.
      homeModules = {
        default = ./modules/home;
        shell = ./modules/home/shell.nix;
        cli = ./modules/home/cli.nix;
        dev = ./modules/home/dev.nix;
      };

      # Tooling: `nix fmt`, `nix run .#lint`, `nix develop`, `nix flake check`
      formatter.${system} = tooling.treefmt;
      packages.${system}.lint = tooling.lint;
      devShells.${system}.default = tooling.shell;
      checks.${system} = import ./nix/checks.nix {
        inherit
          self
          lib
          pkgs
          tooling
          ;
      };

      # For a host flake: the same pyramid over its own tree, hosts and homes. The eval suites from
      # tests/eval also run against every host they apply to; VM tests stay here.
      lib.checks =
        {
          src,
          nixosConfigurations ? { },
          homeConfigurations ? { },
        }:
        import ./nix/checks.nix {
          inherit
            self
            lib
            pkgs
            tooling
            src
            nixosConfigurations
            homeConfigurations
            ;
          withVmTests = false;
          withLeakScan = false;
        };
    };
}
