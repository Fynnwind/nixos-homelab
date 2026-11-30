# The user's environment: every home concern plus the home directory; homes/<name> adds
# username and stateVersion.
{ config, ... }:

{
  imports = [
    ./shell.nix
    ./cli.nix
    ./dev.nix
    ./ssh.nix
  ];

  # Standalone home-manager has no OS user record to read this from.
  home.homeDirectory = "/home/${config.home.username}";

  programs.home-manager.enable = true;
}
