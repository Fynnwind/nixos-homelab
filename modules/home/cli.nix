# General command-line tools for interactive use on any machine.
{ pkgs, ... }:

{
  home.packages = with pkgs; [
    micro
    git
    vim
    tree
    pay-respects
    tldr
    jq
    yq
  ];
}
