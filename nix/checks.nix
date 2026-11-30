# `nix flake check` = the full test pyramid (static -> eval/build -> VM tests).
# Results are cached by derivation hash, so unchanged layers do not re-run.
# Shared by this flake (modules, no hosts) and a host flake via `lib.checks` (its hosts and homes,
# without the VM tests, which exercise modules only and run here).
{
  self, # this flake: the modules and the test suites
  lib,
  pkgs,
  tooling,
  src ? self, # the tree L1 formats and lints: the calling flake's own source
  nixosConfigurations ? { },
  homeConfigurations ? { },
  withVmTests ? true,
  withLeakScan ? true, # gitleaks over the tree: for the public flake (a host flake holds ciphertext)
}:

let
  # Layer 1: static. A flake source only contains git-tracked files.
  static = {
    formatting = tooling.treefmt.check src;
    lint = pkgs.runCommandLocal "lint" { nativeBuildInputs = [ tooling.lint ]; } ''
      lint ${src}
      touch $out
    '';
  }
  // lib.optionalAttrs withLeakScan {
    leaks = pkgs.runCommandLocal "leaks" { nativeBuildInputs = [ pkgs.gitleaks ]; } ''
      gitleaks dir --no-banner --redact ${src}
      touch $out
    '';
  };

  # Layer 2: every host must evaluate and build.
  hosts = lib.mapAttrs' (
    name: host: lib.nameValuePair "toplevel-${name}" host.config.system.build.toplevel
  ) nixosConfigurations;

  # Layer 2: every home config must evaluate and build (its activation package).
  homes = lib.mapAttrs' (
    name: home: lib.nameValuePair "home-${name}" home.activationPackage
  ) homeConfigurations;

  # The .nix files of a test directory, as { <name> = path; }.
  testFiles =
    dir:
    lib.optionalAttrs (builtins.pathExists dir) (
      lib.mapAttrs' (file: _: lib.nameValuePair (lib.removeSuffix ".nix" file) (dir + "/${file}")) (
        lib.filterAttrs (file: type: type == "regular" && lib.hasSuffix ".nix" file) (builtins.readDir dir)
      )
    );

  # Layer 2: eval tests ("unit"), one suite per file in tests/eval/<name>.nix -> check `eval-<name>`.
  # A suite is { module; appliesTo; tests; }: `tests config` is a lib.runTests set of
  # { expr; expected; }. It runs against `module` evaluated on its own (what the module promises) and
  # against every host where `appliesTo config` holds (the host does not weaken it). Nothing is built:
  # the check only carries the verdict, so it re-runs only when a result changes.
  evalTests = lib.mapAttrs' (
    name: file:
    let
      suite = import file { inherit self lib; };
      targets = {
        module =
          (lib.nixosSystem {
            modules = [
              {
                nixpkgs.hostPlatform = pkgs.stdenv.hostPlatform.system;
                system.stateVersion = lib.trivial.release; # a fresh host; silences the default warning
              }
              suite.module
            ];
          }).config;
      }
      // lib.mapAttrs' (host: sys: lib.nameValuePair "host-${host}" sys.config) (
        lib.filterAttrs (_: sys: suite.appliesTo sys.config) nixosConfigurations
      );
      failures = lib.concatLists (
        lib.mapAttrsToList (
          target: config: map (f: f // { inherit target; }) (lib.runTests (suite.tests config))
        ) targets
      );
      count = lib.length (lib.attrNames (suite.tests targets.module));
      # Context-free: a failing value that names a store path must not pull that path into the build.
      report = builtins.unsafeDiscardStringContext (lib.generators.toPretty { } failures);
    in
    lib.nameValuePair "eval-${name}" (
      pkgs.runCommandLocal "eval-${name}"
        {
          passAsFile = [ "report" ];
          report = lib.optionalString (failures != [ ]) report;
          summary = "eval-${name}: ${toString count} tests on ${lib.concatStringsSep ", " (lib.attrNames targets)}";
        }
        ''
          if [ -s "$reportPath" ]; then
            echo "$summary: ${toString (lib.length failures)} FAILED (name, expected, result, target):"
            cat "$reportPath"
            exit 1
          fi
          echo "$summary: ok" | tee $out
        ''
    )
  ) (testFiles ../tests/eval);

  # Layer 3: NixOS VM tests, one file per test in tests/<name>.nix -> check `vm-<name>`.
  vmTests = lib.mapAttrs' (
    name: file:
    lib.nameValuePair "vm-${name}" (pkgs.testers.runNixOSTest (import file { inherit self; }))
  ) (testFiles ../tests);
in
static // hosts // homes // evalTests // lib.optionalAttrs withVmTests vmTests
