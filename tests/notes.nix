# VM test for homelab.notes: two LiveSync "devices" (the official LiveSync CLI 1.0.50, as a container)
# share an E2EE vault through CouchDB; the bridge mirrors only Inbox/Agents into the agent inbox
# (scope), both ways (round trip), CouchDB holds neither plaintext nor paths (encryption), an agent
# user reads and writes the inbox through ACLs, every change lands in the git history, the Setup URI
# command works for root only, and nothing reaches beyond loopback. Node `peer` is the egress target.
_:

let
  zone = "home.test";
  idKey = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
  passphrase = "vm-test-e2ee-passphrase";
  vaultPassword = "vm-test-vault-password";
  adminPassword = "vm-test-admin-password";
  uriPassphrase = "vm-test-uri-passphrase";
  # Strings that must never appear in CouchDB: note contents and every path component.
  secretText = "alpha-plaintext-from-device-a";
  privateText = "private-plaintext-never-on-the-server";
  editText = "edited-on-device-b";
  agentText = "written-by-the-agent";

  cliImage =
    pkgs:
    pkgs.dockerTools.pullImage {
      imageName = "ghcr.io/vrtmrz/livesync-cli";
      imageDigest = "sha256:37ce467ea3b909d60935bc14c0f8c8dafb0941b899f6b6fca4be71ea86337363";
      hash = "sha256-xVGp8sep4KwJ2r0aN1A6qVqS8EgL6U9uDeIb2Ao+t3o=";
      finalImageName = "ghcr.io/vrtmrz/livesync-cli";
      finalImageTag = "1.0.50-cli";
    };
in
{
  name = "notes";

  nodes = {
    lab =
      { pkgs, ... }:
      {
        imports = [ ../modules/nixos/notes ];

        virtualisation = {
          memorySize = 3072;
          cores = 2;
          diskSize = 4096;
          podman.enable = true;
        };

        homelab = {
          ingress = {
            inherit zone;
            acme = {
              dnsProvider = "desec";
              environmentFile = pkgs.writeText "acme-dns.env" "DESEC_TOKEN=vm-test"; # never used: no network
            };
          };
          notes = {
            enable = true;
            adminEnvironmentFile = pkgs.writeText "notes-couchdb.env" "COUCHDB_ADMIN_PASSWORD=${adminPassword}\n";
            vaultEnvironmentFile = pkgs.writeText "notes-vault.env" ''
              VAULT_PASSWORD=${vaultPassword}
              LIVESYNC_PASSPHRASE=${passphrase}
              LIVESYNC_ID_KEY=sls-id-v1:${idKey}
            '';
            agents.writers = [ "agent" ];
          };
        };

        users = {
          users = {
            agent = {
              isSystemUser = true;
              group = "agent";
            };
            outsider = {
              isNormalUser = true;
            };
          };
          groups.agent = { };
        };

        environment.systemPackages = [
          pkgs.jq
          pkgs.acl
          (pkgs.callPackage ../modules/nixos/notes/bridge-package.nix { })
        ];
      };

    # Something to (not) reach: answers HTTP on its LAN address.
    peer = {
      services.nginx = {
        enable = true;
        virtualHosts.default.locations."/".return = "200 peer";
      };
      networking.firewall.allowedTCPPorts = [ 80 ];
    };
  };

  testScript =
    { nodes, ... }:
    let
      image = cliImage nodes.lab.nixpkgs.pkgs;
    in
    ''
      import json

      couch = "http://127.0.0.1:5984"
      inbox = "/var/lib/notes/agents"
      plaintexts = ["${secretText}", "${privateText}", "${editText}", "${agentText}",
                    "Inbox", "Agents", "Private", "a.md", "b.md", "c.md"]

      def device(name, args, stdin=None, settings=True):
          """The LiveSync CLI as a device: its local database, vault folder and settings under /root/<name>."""
          feed = f"printf '%s\\n' '{stdin}' | " if stdin is not None else ""
          interactive = "-i " if stdin is not None else ""  # else podman would read the driver's channel
          opts = "--settings /data/settings.json " if settings else ""
          return lab.succeed(
              f"{feed}podman run --rm {interactive}--network host"
              f" -v /root/{name}/db:/data -v /root/{name}/vault:/vault"
              f" ghcr.io/vrtmrz/livesync-cli:1.0.50-cli {opts}{args} 2>&1"
          )

      def in_cgroup(unit, cmd):
          cg = lab.succeed(f"systemctl show {unit} -p ControlGroup --value").strip()
          return f"sh -c 'echo $$ > /sys/fs/cgroup{cg}/cgroup.procs && exec {cmd}'"

      start_all()
      lab.wait_for_unit("notes-couchdb-setup.service")
      lab.wait_for_unit("notes-bridge.service")
      peer.wait_for_unit("nginx.service")
      lab.succeed("podman load < ${image}")

      # The device-side Setup URI points at CouchDB directly (the test has no trusted certificate).
      setup = lab.succeed(
          "env LIVESYNC_HOST=http://127.0.0.1:5984 LIVESYNC_USER=vault LIVESYNC_PASS='${vaultPassword}'"
          " LIVESYNC_DB=vault LIVESYNC_PASSPHRASE='${passphrase}' id_recovery_code='sls-id-v1:${idKey}'"
          " uri_passphrase='${uriPassphrase}' DENO_DIR=/tmp/deno livesync-setup-uri"
      )
      uri = next(line for line in setup.splitlines() if line.startswith("obsidian://setuplivesync?"))

      for name in ["deva", "devb"]:
          lab.succeed(f"mkdir -p /root/{name}/db /root/{name}/vault")
          device(name, "init-settings /data/settings.json", settings=False)
          device(name, f"setup '{uri}'", stdin="${uriPassphrase}")

      with subtest("setup: CouchDB answers only with a login; the vault user reaches its database only"):
          assert lab.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {couch}/") == "401"
          lab.succeed(f"curl -fsS -u 'vault:${vaultPassword}' {couch}/vault")
          code = lab.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -u 'vault:${vaultPassword}' {couch}/_users/_all_docs")
          assert code in ("401", "403"), code

      with subtest("first device: joins the empty vault (fetch), as the wizard's 'Join this device' does"):
          # "Initialise or overwrite the remote" deletes the database: a member may not (401). The server
          # created the database, so the first device joins it like any other and then uploads.
          print(device("deva", "fetch --force --vault /vault"))
          # The join initialises the vault: the bridge starts with the vault's settings checked.
          lab.wait_until_succeeds("journalctl -u notes-bridge -b -o cat | grep -q 'LiveSync Bridge is now starting'", timeout=60)

      with subtest("scope: device A's vault reaches the inbox with Inbox/Agents only"):
          lab.succeed(
              "mkdir -p /root/deva/vault/Inbox/Agents /root/deva/vault/Private"
              " && echo '${secretText}' > /root/deva/vault/Inbox/Agents/a.md"
              " && echo '${privateText}' > /root/deva/vault/Private/b.md"
          )
          print(device("deva", "mirror /vault"))
          print(device("deva", "sync"))
          lab.wait_until_succeeds(f"grep -qx '${secretText}' {inbox}/a.md", timeout=180)
          files = lab.succeed(f"cd {inbox} && find . -mindepth 1 | sort").split()
          assert files == ["./a.md"], files
          lab.fail("grep -r '${privateText}' /var/lib/notes /var/lib/notes-bridge /run/notes-bridge")

      with subtest("round trip: an agent's file reaches device B; device B's edit reaches the inbox"):
          lab.succeed(f"runuser -u agent -- sh -c \"echo '${agentText}' > {inbox}/c.md\"")
          lab.wait_until_succeeds(
              "podman run --rm --network host -v /root/devb/db:/data -v /root/devb/vault:/vault"
              " ghcr.io/vrtmrz/livesync-cli:1.0.50-cli --settings /data/settings.json fetch --force --vault /vault"
              " && grep -qx '${agentText}' /root/devb/vault/Inbox/Agents/c.md",
              timeout=180,
          )
          assert lab.succeed("cat /root/devb/vault/Private/b.md").strip() == "${privateText}"
          device("devb", "put Inbox/Agents/a.md", stdin="${editText}")
          device("devb", "sync")
          lab.wait_until_succeeds(f"grep -qx '${editText}' {inbox}/a.md", timeout=180)

      with subtest("encryption: CouchDB holds neither note text nor paths"):
          docs = lab.succeed(f"curl -fsS -u 'admin:${adminPassword}' '{couch}/vault/_all_docs?include_docs=true'")
          assert len(json.loads(docs)["rows"]) > 3, docs[:500]
          # What smoke checks on the live host: obfuscated IDs carry no path separator.
          ids = [r["id"] for r in json.loads(docs)["rows"] if not r["id"].startswith("_")]
          print(ids)
          assert not [i for i in ids if "/" in i], ids
          leaks = [p for p in plaintexts if p in docs]
          assert not leaks, f"found in CouchDB: {leaks}"
          lab.fail("grep -rlaF -e '${secretText}' -e '${privateText}' -e 'Private/b.md' /var/lib/couchdb")

      with subtest("vault settings: the vault has every setting the bridge is pinned to, with the same value"):
          milestone = json.loads(lab.succeed(
              f"curl -fsS -u 'admin:${adminPassword}' {couch}/vault/_local/obsydian_livesync_milestone"))
          tweaks = milestone["tweak_values"].get("PREFERRED") or next(iter(milestone["tweak_values"].values()))
          pinned = json.loads('${builtins.toJSON nodes.lab.homelab.notes.vaultSettings}')
          differ = {k: (tweaks.get(k), v) for k, v in pinned.items() if tweaks.get(k) != v}
          assert not differ, f"vault vs pinned: {differ}"
          assert tweaks.get("encrypt") is True and tweaks.get("usePathObfuscation") is True, tweaks

      with subtest("ACLs: the agent reads and writes, the history user reads, others nothing"):
          lab.succeed(f"runuser -u agent -- sh -c 'cat {inbox}/a.md && echo more >> {inbox}/a.md && mkdir {inbox}/sub && echo x > {inbox}/sub/d.md'")
          lab.succeed(f"runuser -u notes-bridge -- sh -c 'cat {inbox}/sub/d.md && echo y >> {inbox}/sub/d.md'")
          lab.succeed(f"runuser -u notes-history -- cat {inbox}/a.md {inbox}/sub/d.md")
          lab.fail(f"runuser -u notes-history -- touch {inbox}/x.md")
          lab.fail(f"runuser -u outsider -- ls {inbox}")
          lab.fail("runuser -u agent -- ls /var/lib/notes/history.git")
          lab.fail("runuser -u agent -- ls /var/lib/notes-bridge")
          lab.fail("runuser -u notes-bridge -- ls /var/lib/notes/history.git")

      with subtest("history: a commit per change, none (and no failure) without one"):
          lab.succeed("systemctl start notes-history.service")
          commits = lab.succeed("notes-inbox-history log --format=%s")
          assert len(commits.splitlines()) == 1, commits
          assert "${agentText}" in lab.succeed("notes-inbox-history show HEAD:c.md")
          lab.succeed("systemctl start notes-history.service")
          assert len(lab.succeed("notes-inbox-history log --format=%s").splitlines()) == 1
          lab.succeed(f"runuser -u agent -- rm {inbox}/c.md")
          lab.succeed("systemctl start notes-history.service")
          assert len(lab.succeed("notes-inbox-history log --format=%s").splitlines()) == 2
          assert "${agentText}" in lab.succeed("notes-inbox-history show HEAD~1:c.md")
          lab.succeed("systemctl list-timers notes-history.timer | grep -q notes-history")

      with subtest("setup URI: root gets a URI and its passphrase; others nothing"):
          out = lab.succeed("notes-setup-uri")
          assert "obsidian://setuplivesync?settings=" in out, out
          lab.fail("runuser -u outsider -- notes-setup-uri")

      with subtest("isolation: loopback listeners only; no unit reaches the LAN"):
          listeners = lab.succeed("ss -ltnpH | grep -E 'beam|epmd' | awk '{print $4}'").split()
          assert listeners and all(l.startswith(("127.0.0.1:", "[::1]:")) for l in listeners), listeners
          target = "http://${nodes.peer.networking.primaryIPAddress}/"
          lab.succeed(f"curl -fsS --max-time 5 {target}")  # positive control: the host reaches it
          for unit in ["couchdb", "notes-bridge"]:
              lab.succeed(in_cgroup(unit, f"curl -fsS --max-time 5 -o /dev/null -u admin:${adminPassword} {couch}/_up"))
              lab.fail(in_cgroup(unit, f"curl -sS --max-time 5 -o /dev/null {target}"))
          for unit in ["couchdb", "notes-couchdb-setup", "notes-bridge", "notes-history"]:
              deny = lab.succeed(f"systemctl show {unit} -p IPAddressDeny --value").strip()
              assert deny != "", f"{unit}: no IPAddressDeny"

      with subtest("restart: the bridge resumes and the vault user's password stays"):
          lab.succeed("systemctl restart couchdb.service")
          lab.wait_for_unit("notes-couchdb-setup.service")
          lab.succeed("systemctl restart notes-bridge.service")
          lab.succeed("echo restart-check > /root/deva/vault/Inbox/Agents/e.md")
          device("deva", "mirror /vault")
          device("deva", "sync")
          lab.wait_until_succeeds(f"grep -qx restart-check {inbox}/e.md", timeout=180)
          sets = lab.succeed("journalctl -u notes-couchdb-setup -b | grep -c 'password set' || true").strip()
          assert sets == "1", f"vault password set {sets} times"

      with subtest("reset by the host admin: database recreated, device A uploads again, device B joins, bridge follows"):
          # The Log's procedure in place of a device's "overwrite the remote", which needs the admin.
          lab.succeed("systemctl stop notes-bridge.service")
          lab.succeed(f"curl -fsS -X DELETE -u 'admin:${adminPassword}' {couch}/vault")
          lab.succeed("systemctl restart notes-couchdb-setup.service")
          lab.succeed("systemctl start notes-bridge.service")
          # The device that holds the authoritative notes drops its sync database (the notes stay) and joins
          # the new, empty vault like a new device, then uploads. Joining an empty vault deletes nothing.
          lab.succeed("find /root/deva/db -mindepth 1 -not -name settings.json -delete")
          print(device("deva", "fetch --force --vault /vault"))
          assert lab.succeed("cat /root/deva/vault/Private/b.md").strip() == "${privateText}"
          lab.succeed("echo after-reset > /root/deva/vault/Inbox/Agents/f.md")
          device("deva", "mirror /vault")
          print(device("deva", "sync"))
          lab.wait_until_succeeds(f"grep -qx after-reset {inbox}/f.md", timeout=180)
          lab.succeed("rm -rf /root/devb/db/* /root/devb/vault/*")
          device("devb", "init-settings /data/settings.json", settings=False)
          device("devb", f"setup '{uri}'", stdin="${uriPassphrase}")
          print(device("devb", "fetch --force --vault /vault"))
          lab.succeed("grep -qx after-reset /root/devb/vault/Inbox/Agents/f.md")
          assert lab.succeed("cat /root/devb/vault/Private/b.md").strip() == "${privateText}"

      with subtest("live sync: the Setup URI selects LiveSync mode; running devices exchange edits by themselves"):
          settings = json.loads(lab.succeed("cat /root/deva/db/settings.json"))
          mode = {k: settings.get(k) for k in ("liveSync", "periodicReplication", "syncOnStart", "batchSave")}
          assert mode == {"liveSync": True, "periodicReplication": False, "syncOnStart": False, "batchSave": False}, mode
          for name in ["deva", "devb"]:
              lab.succeed(
                  f"podman run -d --name {name}-daemon --network host -v /root/{name}/db:/data -v /root/{name}/vault:/vault"
                  " ghcr.io/vrtmrz/livesync-cli:1.0.50-cli --settings /data/settings.json daemon --vault /vault"
              )
          lab.succeed("mkdir -p /root/deva/vault/Notes && echo live-from-a > /root/deva/vault/Notes/live.md")
          lab.wait_until_succeeds("grep -qx live-from-a /root/devb/vault/Notes/live.md", timeout=120)
          lab.succeed("echo live-from-b > /root/devb/vault/Inbox/Agents/live.md")
          lab.wait_until_succeeds("grep -qx live-from-b /root/deva/vault/Inbox/Agents/live.md", timeout=120)
          lab.wait_until_succeeds(f"grep -qx live-from-b {inbox}/live.md", timeout=120)
          lab.succeed(f"runuser -u agent -- sh -c 'echo live-from-agent > {inbox}/agent-live.md'")
          lab.wait_until_succeeds("grep -qx live-from-agent /root/deva/vault/Inbox/Agents/agent-live.md", timeout=120)
          lab.wait_until_succeeds("grep -qx live-from-agent /root/devb/vault/Inbox/Agents/agent-live.md", timeout=120)
          lab.fail(f"test -e {inbox}/Notes")
          lab.succeed("podman stop -t 10 deva-daemon devb-daemon")
    '';
}
