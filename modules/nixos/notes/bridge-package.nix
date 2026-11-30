# livesync-bridge (vrtmrz, the LiveSync author) pinned by commit: upstream publishes no releases.
# Packaging rule 3, Nix-built: `deno install --frozen --vendor` in a fixed-output derivation, made
# reproducible by dropping Deno's per-run setup cache and cutting the JSR package metadata (every
# published version, so it drifts) down to the locked version. The result runs offline from the
# store (`--cached-only`), with a writable DENO_DIR only for the bridge's localStorage.
#
# Also ships `livesync-setup-uri`: upstream's Setup URI generator (obsidian-livesync tag 1.0.50) on
# the same pinned commonlib, so the server can hand its vault settings to new devices.
{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
  fetchurl,
  deno,
  jq,
  runtimeShell,
  writeText,
}:

let
  version = "0-unstable-2026-11-04";

  src = fetchFromGitHub {
    owner = "vrtmrz";
    repo = "livesync-bridge";
    rev = "1c252305bbddcacd200b8560d3bb786afe0906e9";
    hash = "sha256-YbenBjZd0WfPQ9Djtd7D460JmJzXiWeyBf2rYc4YE6A=";
  };

  # Same tag as the CLI image the VM test uses as a device (ghcr.io/vrtmrz/livesync-cli:1.0.50-cli).
  setupUriGenerator = fetchurl {
    url = "https://raw.githubusercontent.com/vrtmrz/obsidian-livesync/53281c5fe5f0b1d4da789e622cc2aac2b1994420/utils/setup/generate_setup_uri.ts";
    hash = "sha256-LQHolilrhP3VXbHsjCMwIDXB1WECDj5BrbE9Ntb/Afk=";
  };

  # Upstream's shim imports commonlib 0.2.0; the bridge's 0.3.1 exports the same names. One change:
  # upstream's URI selects the plugin's periodic preset (every 60 s); ours selects its "LiveSync" preset
  # (a continuous changes feed, the real-time sync S14 is for), applied where the generator finishes
  # the settings (upsertRemoteConfigurationInPlace). Values: the plugin's PaneSyncSettings presets.
  setupUriImports = writeText "livesync-commonlib.ts" ''
    export {
      decodeSettingsFromSetupURI,
      encodeTimeBoundSetupURI,
      isTimeBoundSetupURIUsableNow,
    } from "npm:@vrtmrz/livesync-commonlib@0.3.1/setup-uri";
    export type { TimeBoundSetupURIMode } from "npm:@vrtmrz/livesync-commonlib@0.3.1/setup-uri";
    export { generateP2PRoomId } from "npm:@vrtmrz/livesync-commonlib@0.3.1/compat/common/utils";
    import { upsertRemoteConfigurationInPlace as upsertRemote } from "npm:@vrtmrz/livesync-commonlib@0.3.1/remote-configurations";
    export function upsertRemoteConfigurationInPlace(settings: any, ...rest: any[]) {
      Object.assign(settings, {
        batchSave: false,
        liveSync: true,
        periodicReplication: false,
        syncOnSave: false,
        syncOnEditorSave: false,
        syncOnStart: false,
        syncOnFileOpen: false,
        syncAfterMerge: false,
      });
      return (upsertRemote as any)(settings, ...rest);
    }
    export {
      createNewVaultSettings,
      DEFAULT_SETTINGS,
      P2P_DEFAULT_SETTINGS,
      PREFERRED_BASE,
      PREFERRED_JOURNAL_SYNC,
      PREFERRED_SETTING_SELF_HOSTED,
    } from "npm:@vrtmrz/livesync-commonlib@0.3.1/settings";
    export type { ObsidianLiveSyncSettings } from "npm:@vrtmrz/livesync-commonlib@0.3.1/settings";
  '';

  deps = stdenvNoCC.mkDerivation {
    pname = "livesync-bridge-deps";
    inherit version src;
    nativeBuildInputs = [
      deno
      jq
    ];
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      export HOME=$TMPDIR DENO_DIR=$TMPDIR/deno DENO_NO_UPDATE_CHECK=1
      deno install --frozen --vendor
      rm -f node_modules/.deno/.setup-cache.bin
      for meta in vendor/jsr.io/*/*/meta.json; do
        locked=$(basename "$(echo "$(dirname "$meta")"/*_meta.json)" _meta.json)
        jq -c --arg v "$locked" '.latest = $v | .versions = {($v): .versions[$v]}' "$meta" >"$meta.new"
        mv "$meta.new" "$meta"
      done
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir $out
      cp -r node_modules vendor $out/
      runHook postInstall
    '';
    dontFixup = true; # no patchShebangs: the output must not reference the store
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = "sha256-YhpScYzjFoyWuY+u6fSJTYTm/zp4GnVDTO8h69pFQcs=";
  };
in
stdenvNoCC.mkDerivation {
  pname = "livesync-bridge";
  inherit version src;
  dontConfigure = true;
  dontBuild = true;

  # Callers add the permission flags (`--allow-*`) before the script; everything else is fixed.
  installPhase = ''
    runHook preInstall
    lib=$out/lib/livesync-bridge
    mkdir -p $lib/setup $out/bin
    cp *.ts deno.jsonc deno.lock $lib/
    cp -r ${deps}/node_modules ${deps}/vendor $lib/
    cp ${setupUriGenerator} $lib/setup/generate_setup_uri.ts
    cp ${setupUriImports} $lib/setup/livesync-commonlib.ts

    run="${lib.getExe deno} run --config $lib/deno.jsonc --vendor --frozen --cached-only --no-prompt"
    cat >$out/bin/livesync-bridge <<EOF
    #!${runtimeShell}
    # The bridge's localStorage (resume positions) is keyed by --location, so a new store path keeps it.
    exec $run --location=http://livesync-bridge.invalid/ "\$@" $lib/main.ts
    EOF
    cat >$out/bin/livesync-setup-uri <<EOF
    #!${runtimeShell}
    # Reads LIVESYNC_HOST/USER/PASS/DB/PASSPHRASE, id_recovery_code, uri_mode from the environment.
    exec $run --allow-env "\$@" $lib/setup/generate_setup_uri.ts
    EOF
    chmod +x $out/bin/*
    runHook postInstall
  '';

  passthru = { inherit deps; };

  meta = {
    description = "Replicator between Self-hosted LiveSync vaults (CouchDB) and folders";
    homepage = "https://github.com/vrtmrz/livesync-bridge";
    license = lib.licenses.mit;
    mainProgram = "livesync-bridge";
    inherit (deno.meta) platforms;
  };
}
