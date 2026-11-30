# SSH client: GitHub through this machine's own key at ~/.ssh/github, with GitHub's host key pinned.
{ pkgs, ... }:

let
  # docs.github.com "GitHub's SSH key fingerprints": SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU.
  githubKnownHosts = pkgs.writeText "github-known-hosts" ''
    github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
  '';
in
{
  programs.ssh = {
    enable = true;
    # Upstream defaults are going away; declare only what is needed.
    enableDefaultConfig = false;
    # The key is per machine and registered as a repo deploy key, so a leaked lab key reaches one repo only.
    matchBlocks."github.com" = {
      user = "git";
      identityFile = "~/.ssh/github";
      identitiesOnly = true;
      userKnownHostsFile = "${githubKnownHosts}";
      extraOptions.StrictHostKeyChecking = "yes";
    };
  };
}
