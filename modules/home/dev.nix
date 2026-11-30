# Development tooling: Nix LSP/formatter, just, and direnv to enter a project's dev shell on `cd`.
{ pkgs, ... }:

{
  home.packages = with pkgs; [
    nixd
    nixfmt
    just
  ];

  # nix-direnv caches `use flake` and roots the shell's closure, so cd is instant and GC-safe.
  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
  };
}
