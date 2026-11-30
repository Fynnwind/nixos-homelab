# Photos and videos, via `homelab.immich`: Immich at `photos.<zone>`, logins through `homelab.identity`
# only, machine learning (search, faces, OCR) on the CPU with models fetched at build time.
# Packaging: OCI containers (policy rule 3): nixpkgs has immich 2.7.5, upstream 3.4.1, and the current
# iPhone app needs a 3.x server. The official images are pinned by tag and digest and loaded from the
# store (`dockerTools.pullImage`), so the host never pulls at runtime. Move back to the nixpkgs module
# once it ships a 3.x (a planned `chore`).
#
# Platform: the database on the shared `homelab.postgres` (VectorChord 1.1.1 + pgvector 0.8.2 from
# nixpkgs, within 3.4.1's ranges; the server preloads `vchord`), peer auth over the mounted socket as
# the host's `immich` uid; the job queue in its own Redis (Unix socket only); the media under
# /var/lib/immich (`/data` in the container) in `homelab.backup.paths` without the regenerable
# thumbnails and transcodes; the site on `homelab.ingress`.
#
# Network: both containers share the host network and listen on 127.0.0.1 only. A podman bridge would
# not do: the server must reach Pocket ID at `id.<zone>`, which resolves to 127.0.0.1 on the host
# (through Caddy), and an internal network reaches nothing. `--cgroups=split` keeps the container
# payload inside its unit's cgroup (the oci-containers default puts it in machine.slice), so the unit's
# loopback-only filter (IPAddressDeny=any) applies to the container itself (vm-immich proves it).
#
# Accounts: OIDC only (password login and the admin sign-up page off), auto-registered on first login
# with `quotaGiB`. Admins: Immich reads the `immich_role` claim at every login, and Pocket ID adds a
# group's custom claims under the `profile` scope: members of a Pocket ID group with the custom claim
# `immich_role = admin` are admins. Break-glass: `immich-admin` (the server's CLI, on the host).
#
# Isolation: no egress for server, ML and Redis. Off in the config: the version check, the map
# (tiles.immich.cloud), Immich's own database backups (homelab.backup dumps it). Reverse geocoding is
# local (data in the image). The ML service downloads a model only when its files are missing: they
# come from fixed-output fetches pinned by commit and hash, copied into its writable cache (it writes
# prepared graphs next to them) before it starts, and HF_HUB_OFFLINE stops any attempt.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.homelab.immich;
  version = "v3.4.1";
  port = 2283;
  mlPort = 3003;
  user = "immich";
  mlUser = "immich-ml";
  # Fixed ids: the containers run as these numbers (no passwd entry inside). 328-399 is free in
  # NixOS's ids.nix and below the dynamic range (400-999).
  uid = 380;
  mlUid = 381;
  redisGid = 382;
  database = "immich";
  stateDir = "/var/lib/immich";
  mlCache = "/var/cache/immich-ml";
  redis = config.services.redis.servers.immich;
  vhost = config.homelab.ingress.virtualHosts.photos;
  url = "https://${vhost.hostName}";
  idHost = config.homelab.ingress.virtualHosts.id.hostName;
  client = config.homelab.identity.clients.immich;
  configFile = "/run/immich-server/config.json"; # RuntimeDirectory of the container unit
  caBundle = "/etc/ssl/certs/ca-certificates.crt";

  # Regenerable media folders: not backed up; their mount markers are recreated after a restore.
  regenerable = [
    "thumbs"
    "encoded-video"
  ];

  # Pinned by tag and index digest. The local tag carries the digest too (`v3.4.1-<12 hex>`), so a
  # re-pin under the same version is a new image name and gets loaded.
  mkImage =
    name: digest: hash:
    let
      repository = "ghcr.io/immich-app/${name}";
    in
    {
      inherit repository;
      ref = "${repository}:${version}-${builtins.substring 7 12 digest}";
      file = pkgs.dockerTools.pullImage {
        imageName = repository;
        imageDigest = digest;
        finalImageTag = version;
        inherit hash;
      };
    };
  images = {
    server =
      mkImage "immich-server" "sha256:7c489add298fc2f92cda4c777de6462aa206877e04087b815f62c7664af0b53b"
        "sha256-uo+is4n+7l8tocOegrSggvz2CAK8EG84Bi67OeDjeDQ=";
    ml =
      mkImage "immich-machine-learning"
        "sha256:8adebf414256f6e4f837bfbb66fa94f14f4da7260e3a1d65cbba49e4e35d8764"
        "sha256-MT1JYUMt64AmiBQEh9DT/PC7bLiNL1rYHUXg3JDURy4=";
  };

  # oci-containers' `imageFile` runs `podman load` at every start: 2.2 GB RAM peak, 1.5 GB written to
  # the disk and ~15 s per start in vm-immich. Loaded here once per pinned image instead; older tags
  # of the repository go, so an upgrade does not keep the previous ~2 GB.
  podman = lib.getExe config.virtualisation.podman.package;
  loadImage = image: ''
    if ! ${podman} image exists ${image.ref}; then
      ${podman} load -i ${image.file}
      ${podman} tag ${image.repository}:${version} ${image.ref}
      ${podman} untag ${image.ref} ${image.repository}:${version}
      for old in $(${podman} images --format '{{.Repository}}:{{.Tag}}' ${image.repository}); do
        [[ $old == ${image.ref} ]] || ${podman} rmi "$old" || true
      done
    fi
  '';

  # The 3.4 default models at Hugging Face (`immich-app/<name>`, revision v2 as upstream's compose sets
  # it), pinned by commit. ONNX graph + safetensors weights (+ tokenizer); armnn/rknn variants left out,
  # as the ML service itself ignores them on x86. Hashes: sha256 of each file (LFS oid or prefetched).
  modelRevision = "v2";
  models = {
    clip = {
      name = "ViT-B-32__openai";
      commit = "8552324565fe68d87c85067f131dfa0711576de0";
      files = {
        "config.json" = "028456cg8r84fj9dsa6r2sas52ynb0vxfwix7wqfpbg0vjk858ar";
        "textual/merges.txt" = "06h5k7i5vqmzfh0qp633kg820n66cra8c5gdzkh114h3r3vr3mlz";
        "textual/model.onnx" = "0x5r6xg4xw1w8xahm4w42adx33km7a8675g6g20ksj346gcaqkvs";
        "textual/model.safetensors" = "08b1j37dclsknp4zm37xbdv3w78cl8k08h9h77a8a45d7awcrj4v";
        "textual/special_tokens_map.json" = "03jka807haynrkf5y9sib8y2klhzssgkx8am3vy94356661kpnrc";
        "textual/tokenizer.json" = "0dgvf40zr8hccqlxfp3qw43wiizcdb1ywyd3jk5g6xw9hg60k4bd";
        "textual/tokenizer_config.json" = "1140varhyc1zbr3cqdlpcjrm3g8jss5p8svrdgcrv3086hhq9ssv";
        "textual/vocab.json" = "0qs35ms5pnh74hprraydmjj1wf9dqp7zqgrbl9mazk46rrbbaish";
        "visual/model.onnx" = "0sc5s5vh6f72zh05k5x9ax77adzh1rqnz1r2xa9s5vibayzpqx15";
        "visual/model.safetensors" = "1a49ivsnw7wg46ycgzz9vnj1abyysjlfspz6f8p8mcklja23v5yg";
        "visual/preprocess_cfg.json" = "0gv7qz1laldllicxs531pskfl4w9r6x9kc07w67qmibps6601zf4";
      };
    };
    facial-recognition = {
      name = "buffalo_l";
      commit = "20f4da7f3cf5f630a46e8971b95e09faaa2e474d";
      files = {
        "detection/model.onnx" = "0ls0x8gzzmwwqy0i7ry34rbr34y65jh0s0m3rmskv1hfpw9qmb81";
        "detection/model.safetensors" = "1sg6by54f07k6lxapx8m8ykn1i4zckyg7svd14kqhmgbj5b84rzv";
        "recognition/model.onnx" = "0h6blkbh8sp1scs3vxb1lm7y2dr2dj5vh9vd5caazlqslwv9dbva";
        "recognition/model.safetensors" = "1h7d0mqz77sk5qfhqykjn7mjh3y0n2kqb1p0b1v8nzwqagk97w73";
      };
    };
    ocr = {
      name = "PP-OCRv5_mobile";
      commit = "6af87ddd44d5a7cda911b589641965fdcfc1cd44";
      files = {
        "detection/model.onnx" = "1n6firixv0qr1j630dz26w0kh124vvl1ryl3cxvianb36dmllp5s";
        "detection/model.safetensors" = "1wwgl13lmg2ws9rcw1y22n08sy15m1rafcs4fylj59a7piz6qhs4";
        "recognition/charset.txt" = "06xg8a1xz30m2hgygh24qsfqx5yx2kzafw0b5q6lqijcg6grx5yi";
        "recognition/model.onnx" = "1ncmyjk63pv53nsni5wq0ljrfb9imga23nnb4fzfa8mciknkap2a";
        "recognition/model.safetensors" = "0gbxl1qi7kyq7c1j8wlxv437p73bbi1y4rflls0pcqbv7kg6mnjp";
      };
    };
  };

  # One store directory `<task>/<name>/<file>`, built from per-file fetches.
  modelStore = pkgs.runCommand "immich-ml-models-${version}" { } (
    lib.concatStrings (
      lib.mapAttrsToList (
        task: m:
        lib.concatStrings (
          lib.mapAttrsToList (path: sha256: ''
            install -D -m 0444 ${
              pkgs.fetchurl {
                url = "https://huggingface.co/immich-app/${m.name}/resolve/${m.commit}/${path}";
                inherit sha256;
              }
            } $out/${task}/${m.name}/${path}
          '') m.files
        )
      ) models
    )
  );

  # The cache the ML service expects (`<cache>/<task>/<name>/<revision>/<file>`), in directories it
  # may write its prepared graphs and lock files to. Copies, not symlinks into the store: its ONNX
  # loader refuses external weights that resolve outside the model's directory (vm-immich). Copied
  # again only when the pinned model changes (the stamp names its store path); prepared graphs of
  # the old model go with it.
  copyModels = lib.concatStrings (
    lib.mapAttrsToList (
      task: m:
      let
        src = "${modelStore}/${task}/${m.name}";
        dst = "${mlCache}/${task}/${m.name}/${modelRevision}";
      in
      ''
        if [[ $(cat ${dst}/.source 2>/dev/null) != ${src} ]]; then
          rm -rf ${dst}
          install -d -o ${mlUser} -g ${mlUser} -m 0750 ${mlCache}/${task} ${mlCache}/${task}/${m.name} ${dst}
          cp -r --no-preserve=mode,ownership ${src}/. ${dst}/
          echo ${src} >${dst}/.source
          chown -R ${mlUser}:${mlUser} ${dst}
          echo "immich-ml: ${task} model ${m.name} copied from the store"
        fi
      ''
    ) models
  );

  # Immich's system config (partial; the rest keeps upstream's defaults). With a config file the admin
  # UI shows these settings read-only. The client secret is filled in at start (preStart).
  settings = {
    server.externalDomain = url;
    newVersionCheck.enabled = false;
    map.enabled = false;
    reverseGeocoding.enabled = true;
    backup.database.enabled = false;
    passwordLogin.enabled = false;
    notifications.smtp.enabled = false;
    # Human-readable paths (library/<user>/<year>/…): the files stay usable without Immich.
    storageTemplate.enabled = true;
    oauth = {
      enabled = true;
      issuerUrl = config.homelab.identity.issuer;
      clientId = client.id;
      clientSecret = "";
      scope = "openid email profile";
      tokenEndpointAuthMethod = "client_secret_post";
      buttonText = "Log in with Pocket ID";
      autoRegister = true;
      autoLaunch = false;
      defaultStorageQuota = cfg.quotaGiB;
      roleClaim = "immich_role";
      mobileOverrideEnabled = false;
    };
    machineLearning = {
      enabled = true;
      urls = [ "http://127.0.0.1:${toString mlPort}" ];
      clip.modelName = models.clip.name;
      facialRecognition.modelName = models.facial-recognition.name;
      ocr.modelName = models.ocr.name;
    };
    # Two cores: background work stays at one or two jobs per kind, so the host stays usable.
    job = {
      thumbnailGeneration.concurrency = 2;
      metadataExtraction.concurrency = 2;
      videoConversion.concurrency = 1;
      faceDetection.concurrency = 1;
      smartSearch.concurrency = 1;
      ocr.concurrency = 1;
    };
    ffmpeg = {
      threads = 2;
      accel = "disabled"; # software; VAAPI on the iGPU is untested (S15a Log)
    };
    # After the nightly backup (03:15), not during it: the checksum check reads every file.
    integrityChecks = lib.genAttrs [ "missingFiles" "untrackedFiles" "checksumFiles" ] (_: {
      cronExpression = "30 4 * * *";
    });
    library.scan.enabled = false; # no external libraries
  };
  settingsTemplate = pkgs.writeText "immich-config.json" (builtins.toJSON cfg.settings);

  loopbackOnly = {
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictNetworkInterfaces = "lo";
  };

  # Both containers: host network (loopback listeners), payload in the unit's cgroup (the filter above
  # applies to it), no capabilities, no healthcheck timers (a failing transient healthcheck unit would
  # post to #alerts), never a registry.
  containerOptions = [
    "--network=host"
    "--cgroups=split"
    "--cap-drop=all"
    "--security-opt=no-new-privileges"
    "--no-healthcheck"
  ];

  # Pocket ID's psql-style init: extensions need a superuser; the role owns the database already.
  psql = "${config.services.postgresql.package}/bin/psql";
  dbInitSql = pkgs.writeText "immich-db-init.sql" ''
    SELECT COALESCE(installed_version, ''') AS vchord_before FROM pg_available_extensions WHERE name = 'vchord' \gset
    ${lib.concatMapStrings
      (ext: ''
        CREATE EXTENSION IF NOT EXISTS "${ext}";
        ALTER EXTENSION "${ext}" UPDATE;
      '')
      [
        "unaccent"
        "uuid-ossp"
        "cube"
        "earthdistance"
        "pg_trgm"
        "vector"
        "vchord"
      ]
    }
    ALTER SCHEMA public OWNER TO "${user}";
    -- A new VectorChord needs its indexes rebuilt (docs.immich.app, postgres-standalone).
    SELECT COALESCE(installed_version, ''') AS vchord_after FROM pg_available_extensions WHERE name = 'vchord' \gset
    SELECT (:'vchord_before' <> ''' AND :'vchord_before' <> :'vchord_after') AS vchord_updated \gset
    \if :vchord_updated
      SELECT format('REINDEX INDEX %I.%I', n.nspname, c.relname)
        FROM pg_class c JOIN pg_am a ON a.oid = c.relam JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE a.amname = 'vchordrq' \gexec
    \endif
  '';

  # The server's CLI (grant-admin, enable-password-login, list-users, …) in the running container.
  immichAdmin = pkgs.writeShellApplication {
    name = "immich-admin";
    runtimeInputs = [ config.virtualisation.podman.package ];
    text = ''
      exec podman exec -i immich-server immich-admin "$@"
    '';
  };
in
{
  imports = [
    # Shared platform modules; a host may import them too (same path, imported once).
    ./containers.nix
    ./postgres.nix
    ./ingress.nix
    ./backup.nix
    ./identity.nix
  ];

  options.homelab.immich = {
    enable = lib.mkEnableOption "Immich, photos and videos at photos.<zone> (OIDC logins, CPU machine learning)";
    quotaGiB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 20;
      description = ''
        Storage quota (GiB) of every user Immich registers at first login, so a full-phone backup
        cannot fill the disk. Existing users keep theirs (the admin changes it per user).
      '';
    };
    settings = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      default = settings;
      defaultText = lib.literalMD "generated in the module";
      description = "Immich's system config as written to its config file (secret left out); for tests and reference.";
    };
  };

  config = lib.mkIf cfg.enable {
    homelab = {
      containers.enable = true;

      postgres = {
        enable = true;
        databases.${database} = { };
      };

      # Originals, uploads in progress and profile pictures; the database is dumped via
      # homelab.postgres.dumps. Thumbnails and transcodes are regenerated; Immich's own dumps are off.
      backup = {
        paths = [ stateDir ];
        exclude = map (d: "${stateDir}/${d}") (regenerable ++ [ "backups" ]);
      };

      ingress = {
        enable = true;
        virtualHosts.photos.upstream = "127.0.0.1:${toString port}";
      };

      identity = {
        enable = true;
        clients.immich = {
          displayName = "Immich";
          # Web login, account linking in the user settings, and the iPhone/Android app.
          redirectUris = [
            "${url}/auth/login"
            "${url}/user-settings"
            "app.immich:///oauth-callback"
          ];
          pkce = true; # Immich 3.x sends a code challenge
          owner = user;
        };
      };
    };

    services = {
      postgresql = {
        extensions = ps: [
          ps.pgvector
          ps.vectorchord
        ];
        settings.shared_preload_libraries = [ "vchord.so" ];
      };

      # The job queue; Unix socket only. Its state is the queue (not backed up: Immich's nightly
      # jobs pick up what is missing).
      redis.servers.immich = {
        enable = true;
        port = 0;
        unixSocketPerm = 660;
      };
    };

    virtualisation.oci-containers.containers = {
      immich-server = {
        serviceName = "immich-server";
        image = images.server.ref;
        pull = "never"; # loaded from the store in preStart
        user = "${toString uid}:${toString uid}";
        volumes = [
          "${stateDir}:/data"
          "/run/postgresql:/run/postgresql"
          "${dirOf redis.unixSocket}:${dirOf redis.unixSocket}"
          "${configFile}:/config/immich.json:ro"
          # The host's trust store: the issuer's certificate is whatever the host trusts.
          "${caBundle}:/etc/homelab/ca-certificates.crt:ro"
        ];
        environment = {
          IMMICH_HOST = "127.0.0.1";
          IMMICH_PORT = toString port;
          IMMICH_MEDIA_LOCATION = "/data";
          IMMICH_CONFIG_FILE = "/config/immich.json";
          IMMICH_MACHINE_LEARNING_URL = "http://127.0.0.1:${toString mlPort}";
          IMMICH_TRUSTED_PROXIES = "127.0.0.1"; # Caddy; client IPs from X-Forwarded-For
          IMMICH_ALLOW_SETUP = "false"; # no password admin sign-up: admins come from Pocket ID
          DB_URL = "postgresql://${user}@/${database}?host=/run/postgresql";
          REDIS_SOCKET = redis.unixSocket;
          NODE_EXTRA_CA_CERTS = "/etc/homelab/ca-certificates.crt";
          # Dates of photos without a zone; not /etc/localtime, which a host without a zone lacks.
          TZ = if config.time.timeZone != null then config.time.timeZone else "UTC";
          HOME = "/tmp";
          NO_COLOR = "1";
        };
        extraOptions = containerOptions ++ [
          "--group-add=${toString redisGid}"
          # Pocket ID through Caddy on loopback, as on the host (homelab.ingress).
          "--add-host=${idHost}:127.0.0.1"
        ];
      };

      immich-machine-learning = {
        serviceName = "immich-machine-learning";
        image = images.ml.ref;
        pull = "never"; # loaded from the store in preStart
        user = "${toString mlUid}:${toString mlUid}";
        volumes = [
          "${mlCache}:/cache"
        ];
        environment = {
          IMMICH_HOST = "127.0.0.1";
          IMMICH_PORT = toString mlPort;
          MACHINE_LEARNING_CACHE_FOLDER = "/cache";
          MACHINE_LEARNING_MODEL_REVISION = modelRevision;
          HF_HUB_OFFLINE = "1";
          # One worker, two threads per model run: the import must not starve the host.
          MACHINE_LEARNING_WORKERS = "1";
          MACHINE_LEARNING_REQUEST_THREADS = "2";
          MACHINE_LEARNING_MODEL_INTRA_OP_THREADS = "2";
          MACHINE_LEARNING_MODEL_INTER_OP_THREADS = "1";
          HOME = "/cache";
          MPLCONFIGDIR = "/cache/.matplotlib";
          XDG_CACHE_HOME = "/cache/.xdg";
          NO_COLOR = "1";
        };
        extraOptions = containerOptions;
      };
    };

    users = {
      users = {
        ${user} = {
          inherit uid;
          group = user;
          extraGroups = [ "redis-immich" ];
          home = stateDir;
          isSystemUser = true;
        };
        ${mlUser} = {
          uid = mlUid;
          group = mlUser;
          isSystemUser = true;
        };
      };
      groups = {
        ${user}.gid = uid;
        ${mlUser}.gid = mlUid;
        redis-immich.gid = redisGid;
      };
    };

    environment.systemPackages = [ immichAdmin ];

    systemd = {
      services = {
        immich-db-init = {
          description = "Immich's Postgres extensions (VectorChord, pgvector, earthdistance)";
          wantedBy = [ "immich-server.service" ];
          before = [ "immich-server.service" ];
          # postgresql-setup creates the role and the database (ensureDatabases).
          after = [ "postgresql-setup.service" ];
          requires = [ "postgresql-setup.service" ];
          serviceConfig = loopbackOnly // {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "postgres";
            ExecStart = "${psql} -v ON_ERROR_STOP=1 -d ${database} -f ${dbInitSql}";
          };
        };

        immich-server = {
          after = [
            "immich-db-init.service"
            "redis-immich.service"
            "identity-clients.service"
            "caddy.service"
          ];
          requires = [
            "immich-db-init.service"
            "redis-immich.service"
          ];
          # The secret file comes from identity-clients; Immich starts without it (login fails).
          wants = [ "identity-clients.service" ];
          # Runs as root before `podman run`: the image, the config with the client secret (never in
          # the store), and the mount markers of the folders the backup leaves out (Immich refuses to
          # start without them after a restore).
          preStart = loadImage images.server + ''
            umask 077
            secret=${lib.escapeShellArg client.secretFile}
            if [[ -r $secret ]]; then
              ${lib.getExe pkgs.jq} --rawfile s "$secret" '.oauth.clientSecret = $s' ${settingsTemplate} >${configFile}
            else
              echo "immich: $secret missing (identity-clients not run yet?): OIDC login will fail"
              cp ${settingsTemplate} ${configFile}
            fi
            chown ${user}:${user} ${configFile}
            chmod 0400 ${configFile}
            ${lib.concatMapStrings (d: ''
              install -d -o ${user} -g ${user} -m 0750 ${stateDir}/${d}
              [[ -e ${stateDir}/${d}/.immich ]] || install -o ${user} -g ${user} -m 0640 /dev/null ${stateDir}/${d}/.immich
            '') regenerable}
          '';
          serviceConfig = loopbackOnly // {
            CPUWeight = 20; # Synapse, Postgres, Caddy first under contention
          };
        };

        immich-machine-learning = {
          preStart = loadImage images.ml + copyModels;
          serviceConfig = loopbackOnly // {
            CPUWeight = 20;
          };
        };

        redis-immich.serviceConfig = loopbackOnly;
      };

      tmpfiles.rules = [
        "d ${stateDir} 0750 ${user} ${user} -"
        "d ${mlCache} 0750 ${mlUser} ${mlUser} -"
      ];
    };
  };
}
