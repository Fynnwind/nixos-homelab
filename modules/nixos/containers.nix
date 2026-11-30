# Container runtime for OCI workloads: podman is the one runtime per host (CLAUDE.md packaging policy).
{ config, lib, ... }:

{
  # Enabled by the modules that need it (hermes), so importing one without enabling it adds no runtime.
  options.homelab.containers.enable = lib.mkEnableOption "podman as the host's container runtime";

  config = lib.mkIf config.homelab.containers.enable {
    virtualisation = {
      podman.enable = true;
      oci-containers.backend = "podman";
      # A plain `false` (not mkDefault) makes any module that turns docker on fail evaluation
      # with a conflict instead of silently running a second runtime.
      docker.enable = false;
    };
  };
}
