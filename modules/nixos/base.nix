# Baseline for every host: nix settings, locale, admin CLI tools, secrets backend.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:

{
  # Always imported: other modules detect agenix via `options ? age`, whether or not base is enabled.
  imports = [ inputs.agenix.nixosModules.default ];

  options.homelab = {
    base.enable = lib.mkEnableOption "the homelab baseline (nix, locale, admin tools, journald cap)";

    # Declared next to the agenix import: wherever `options ? age` holds, this option exists too.
    secrets.dir = lib.mkOption {
      type = lib.types.path;
      example = lib.literalExpression "../../secrets";
      description = ''
        Directory with the host's agenix files. Modules read their secrets from fixed names below it
        (e.g. `tailscale-auth.age`, `matrix/synapse-secrets.yaml.age`), only where agenix is loaded.
        No default: the secrets live in the host's (private) flake, never in this repository. Set it
        to a path literal, so each file is copied to the store as before. VM tests do not load agenix
        and pass their secrets inline, so they never read it.
      '';
    };
  };

  config = lib.mkIf config.homelab.base.enable {
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];
    nixpkgs.config.allowUnfree = true;

    # Base System Packages
    environment = {
      systemPackages = with pkgs; [
        git
        micro
        openssl
        inputs.agenix.packages."${pkgs.stdenv.hostPlatform.system}".default
      ];

      variables = {
        EDITOR = "micro";
        VISUAL = "micro";
      };
    };

    # Time & Locales
    time.timeZone = "Europe/Berlin";
    i18n = {
      defaultLocale = "en_US.UTF-8";
      extraLocaleSettings = {
        LC_ADDRESS = "de_DE.UTF-8";
        LC_IDENTIFICATION = "de_DE.UTF-8";
        LC_MEASUREMENT = "de_DE.UTF-8";
        LC_MONETARY = "de_DE.UTF-8";
        LC_NAME = "de_DE.UTF-8";
        LC_NUMERIC = "de_DE.UTF-8";
        LC_PAPER = "de_DE.UTF-8";
        LC_TELEPHONE = "de_DE.UTF-8";
        LC_TIME = "de_DE.UTF-8";
      };
    };
    console.keyMap = "de";

    # journald's default cap is 10% of the filesystem (grew to 4 GB on testnixos); 1 GB is weeks of logs.
    services.journald.extraConfig = "SystemMaxUse=1G";

    programs.zsh.enable = true; # Needed system-wide for user shell
  };
}
