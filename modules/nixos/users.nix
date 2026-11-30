# Admin user with SSH key login; convenience shortcuts (passwordless sudo, autologin) are host choices.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.users;
  inherit (cfg.admin) name;
in
{
  options.homelab.users = {
    enable = lib.mkEnableOption "the admin user";
    admin = {
      name = lib.mkOption {
        type = lib.types.str;
        example = "alice";
        description = "Login of the admin user (wheel, NetworkManager, SSH).";
      };
      sshKeys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "Public keys allowed to log in as the admin user.";
      };
    };
    passwordlessSudo = lib.mkEnableOption "sudo without a password for the admin user (dev boxes only)";
    autologin = lib.mkEnableOption "getty autologin of the admin user on the local console";
  };

  config = lib.mkIf cfg.enable {
    # SSH is keys only (networking.nix): without a key the admin could not log in remotely.
    assertions = [
      {
        assertion = cfg.admin.sshKeys != [ ];
        message = "homelab.users.admin.sshKeys is empty: '${name}' could not log in over SSH";
      }
    ];

    users.users.${name} = {
      isNormalUser = true;
      description = "Main Admin User";
      openssh.authorizedKeys.keys = cfg.admin.sshKeys;
      extraGroups = [
        "networkmanager"
        "wheel"
      ];
      shell = pkgs.zsh;
    };

    security.sudo.extraRules = lib.mkIf cfg.passwordlessSudo [
      {
        users = [ name ];
        commands = [
          {
            command = "ALL";
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];

    services.getty.autologinUser = lib.mkIf cfg.autologin name;
  };
}
