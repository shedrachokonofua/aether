# Build VM persistent daemons: isolated MR vs protected Dagger engines,
# separate rootless dockerd instances (no shared rootful /var/run/docker.sock),
# thin GitLab Runner executors, shared systemd slice RAM protection, and
# cargo-cache / ci-tmp / Docker prune timers.
{ config, lib, pkgs, ... }:

let
  cfg = config.aether.buildStack;
  mrPilot = import ./dagger-mr-v1.nix {
    inherit lib pkgs;
    podman = config.virtualisation.podman.package;
    inherit (cfg.diskBudget) minFreeSpace;
  };
  # RootlessKit copies up /run. The daemon and the controller share /var/lib.
  # Share just the worker count with jobs, keeping host pressure metrics local.
  workerBudget = "/var/lib/build-budget";

  extraHosts = [
    "gitlab.home.shdr.ch:10.0.2.2"
    "registry.gitlab.home.shdr.ch:10.0.2.2"
    "otel.home.shdr.ch:10.0.2.2"
  ];

  # Do NOT set a low oci max-parallelism here: nested Dagger module calls
  # deadlock when the worker pool is artificially capped.
  # The engine reads two files: legacy BuildKit TOML (--config, engine.toml) for
  # the registry CA, and engine.json for garbage collection. engine.json wins
  # where both set a value, so GC limits live only there.
  daggerEngineToml = pkgs.writeText "dagger-engine.toml" ''
    [registry."registry.gitlab.home.shdr.ch"]
      ca = [ "/etc/dagger/certs/step-ca-root.crt" ]
  '';

  # Unknown keys stop the engine from starting. Schema:
  # https://docs.dagger.io/reference/engine.schema.json
  mkDaggerEngineJson = { maxUsedSpace, reservedSpace, minFreeSpace }:
    pkgs.writeText "dagger-engine.json" (builtins.toJSON {
      gc = {
        enabled = true;
        inherit maxUsedSpace reservedSpace minFreeSpace;
      };
    });

  mrEngineJson = mkDaggerEngineJson {
    maxUsedSpace = cfg.diskBudget.daggerMrMaxUsed;
    reservedSpace = cfg.diskBudget.daggerMrReserved;
    minFreeSpace = cfg.diskBudget.minFreeSpace;
  };

  protectedEngineJson = mkDaggerEngineJson {
    maxUsedSpace = cfg.diskBudget.daggerProtectedMaxUsed;
    reservedSpace = cfg.diskBudget.daggerProtectedReserved;
    minFreeSpace = cfg.diskBudget.minFreeSpace;
  };

  mkDockerDaemonConfig = dataRoot:
    pkgs.writeText "docker-daemon.json" (builtins.toJSON {
      "data-root" = dataRoot;
      # System users build-mr/build-protected run directly inside aether-build.slice
      # (no user@.service / user-<uid>.slice); cgroupfs uses the delegated service cgroup.
      "exec-opts" = [ "native.cgroupdriver=cgroupfs" ];
      # Avoid host/container log growth eating into the 500 GB budget.
      "log-driver" = "json-file";
      "log-opts" = {
        "max-size" = "25m";
        "max-file" = "3";
      };
    });

  mrDockerConfig = mkDockerDaemonConfig "/var/lib/docker-mr";
  protectedDockerConfig = mkDockerDaemonConfig "/var/lib/docker-protected";

  mrVolumes = [
    "/run/dagger-mr/buildkitd.sock:/run/dagger/buildkitd.sock"
    "/run/build-stack/ca-bundle.crt:/etc/ssl/certs/aether-ca-bundle.crt:ro"
    "/etc/ssl/certs/step-ca-root.crt:/etc/ssl/certs/step-ca-root.crt:ro"
    "/var/cache/cargo-mr:/var/cache/cargo"
    # Shared slot root for so/ci-templates .aether-rust-cache (MR lanes only).
    # Do NOT set TMPDIR=/ci/tmp (breaks non-root job images). Slots are keyed
    # by project/protected/job, guarded by non-blocking flock, reaped after
    # 24h idle below, and self-limited to max(25% of fs, 16 GiB) + (n+1)*8 GiB
    # free space (131 GiB on the 492 GiB root disk).
    "/var/cache/ci-tmp-mr:/ci/tmp"
    # Shared MR-only caches for OpenTofu providers and Nix flake tarballs/evals.
    # Avoids nesting host bind mounts inside GitLab's per-slot anonymous /cache volume.
    "/var/cache/tofu-plugins-mr:/var/cache/tofu-plugins"
    "/var/cache/ci-xdg-mr:/var/cache/ci-xdg"
    # GitLab's cache volume, held by the MR daemon only. `gitlab-runner register`
    # adds it for the protected lane; the controller renders config.toml itself.
    "/cache"
  ] ++ lib.optional (cfg.adaptiveBudget.enable && !cfg.adaptiveBudget.dryRun) "${workerBudget}:/run/build-budget:ro"
    ++ lib.optional cfg.dagger.mrPilot.enable "${mrPilot.socketDir}:/run/dagger-mr-v1:ro";

  protectedVolumes = [
    "/run/dagger-protected/buildkitd.sock:/run/dagger/buildkitd.sock"
    "/run/build-stack/ca-bundle.crt:/etc/ssl/certs/aether-ca-bundle.crt:ro"
    "/etc/ssl/certs/step-ca-root.crt:/etc/ssl/certs/step-ca-root.crt:ro"
    "/var/cache/cargo-protected:/var/cache/cargo"
  ];

  sharedJobEnv = {
    _EXPERIMENTAL_DAGGER_RUNNER_HOST = "unix:///run/dagger/buildkitd.sock";
    CARGO_BUILD_JOBS = toString cfg.lanes.cargoBuildJobs;
    CARGO_HOME = "/var/cache/cargo";
    SSL_CERT_FILE = "/etc/ssl/certs/aether-ca-bundle.crt";
    GIT_SSL_CAINFO = "/etc/ssl/certs/aether-ca-bundle.crt";
    NODE_EXTRA_CA_CERTS = "/etc/ssl/certs/step-ca-root.crt";
    REQUESTS_CA_BUNDLE = "/etc/ssl/certs/aether-ca-bundle.crt";
    OTEL_EXPORTER_OTLP_ENDPOINT = "https://otel.home.shdr.ch";
    OTEL_EXPORTER_OTLP_PROTOCOL = "http/protobuf";
    OTEL_RESOURCE_ATTRIBUTES = "deployment.environment=build-stack,host.name=build-stack";
  };

  mrJobEnv = sharedJobEnv // { OTEL_SERVICE_NAME = "dagger-ci-mr"; };
  protectedJobEnv = sharedJobEnv // { OTEL_SERVICE_NAME = "dagger-ci-protected"; };

  buildBudgetController = pkgs.writers.writeBabashkaBin "build-budget-controller" {
    # Skip clj-kondo in the guest build; unit tests run locally via bb.
    check = "";
  } (builtins.readFile ./build-budget-controller.bb);

  buildBudgetConfigJson = pkgs.writeText "build-budget-config.json" (builtins.toJSON {
    dry_run = cfg.adaptiveBudget.dryRun;
    config_toml_path = "/var/lib/gitlab-runner/.gitlab-runner/config.toml";
    cargo_jobs_path = "${workerBudget}/cargo_jobs";
    status_path = "/run/build-budget/status.json";
    disk_path = "/";
    # Load reporting only. Never hand this user the protected Docker socket.
    protected_cgroup_path = "/sys/fs/cgroup/aether.slice/aether-build.slice/docker-protected.service";
    check_interval = 3;
    docker = {
      socket_path = "/run/docker-mr/docker.sock";
      host = "unix:///run/docker-mr/docker.sock";
      image = cfg.lanes.jobImage;
      pull_policy = "if-not-present";
      privileged = false;
      volumes = mrVolumes;
      extra_hosts = extraHosts;
      env_list = lib.mapAttrsToList (k: v: "${k}=${v}") mrJobEnv;
    };
    # MR lanes only (never build-protected / build-stack-protected).
    lanes = {
      light = {
        name = "build-stack-light";
        token_env_file = "/run/secrets/gitlab-runner-build-stack-light.env";
        request_concurrency = 4;
        runner_id = cfg.adaptiveBudget.runnerIds.light;
      };
      medium = {
        name = "build-stack-medium";
        token_env_file = "/run/secrets/gitlab-runner-build-stack-medium.env";
        request_concurrency = 2;
        runner_id = cfg.adaptiveBudget.runnerIds.medium;
      };
      heavy = {
        name = "build-stack-heavy";
        token_env_file = "/run/secrets/gitlab-runner-build-stack-heavy.env";
        request_concurrency = 2;
        runner_id = cfg.adaptiveBudget.runnerIds.heavy;
      };
    };
    metrics = {
      clickhouse_url = cfg.adaptiveBudget.metrics.clickhouseUrl;
      clickhouse_user = cfg.adaptiveBudget.metrics.clickhouseUser;
      clickhouse_password_file = cfg.adaptiveBudget.metrics.clickhousePasswordFile;
      neo_instance = cfg.adaptiveBudget.metrics.neoInstance;
      talos_neo_node = cfg.adaptiveBudget.metrics.talosNeoNode;
      max_age_seconds = cfg.adaptiveBudget.metrics.maxAgeSeconds;
      timeout_ms = cfg.adaptiveBudget.metrics.timeoutMs;
    };
    policy = {
      light_floor = cfg.adaptiveBudget.lightFloor;
      light_limit = cfg.lanes.lightConcurrency;
      medium_limit = cfg.lanes.mediumConcurrency;
      medium_pressure_limit = cfg.adaptiveBudget.mediumPressureLimit;
      min_heavy = cfg.adaptiveBudget.minHeavy;
      max_heavy = cfg.lanes.heavyConcurrency;
      fail_safe_heavy = cfg.adaptiveBudget.failSafeHeavy;
      fail_safe_cargo_jobs = cfg.adaptiveBudget.failSafeCargoJobs;
      cargo_jobs_min = cfg.adaptiveBudget.cargoJobsMin;
      cargo_jobs_max = cfg.adaptiveBudget.cargoJobsMax;
      neo_psi_max_pct = cfg.adaptiveBudget.neoPsiMaxPct;
      etcd_fsync_p99_max_ms = cfg.adaptiveBudget.etcdFsyncP99MaxMs;
      mem_available_min_gib = cfg.adaptiveBudget.memAvailableMinGiB;
      disk_free_min_gib = cfg.adaptiveBudget.diskFreeMinGiB;
      io_full_max_pct = cfg.adaptiveBudget.ioFullMaxPct;
      brake_samples = cfg.adaptiveBudget.brakeSamples;
      scale_up_cooldown_ms = cfg.adaptiveBudget.scaleUpCooldownSeconds * 1000;
      interval_seconds = cfg.adaptiveBudget.intervalSeconds;
      enable_borrowing = cfg.adaptiveBudget.enableBorrowing;
      weight_light = 1;
      weight_medium = 2;
      weight_heavy = 4;
      borrow_medium_max = cfg.adaptiveBudget.borrowMediumMax;
      borrow_heavy_max = cfg.adaptiveBudget.borrowHeavyMax;
    };
  });

  mkDockerService = { name, user, daemonConfig, stateDir, rootlessCidr }: {
    description = "Rootless Docker daemon (${name}) for isolated thin runner + persistent Dagger engine";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    # newuidmap/newgidmap wrappers live under /run/wrappers.
    path = [
      "/run/wrappers"
      pkgs.shadow
      pkgs.iptables
      pkgs.iproute2
      pkgs.slirp4netns
      pkgs.fuse-overlayfs
      pkgs.util-linux
      pkgs.coreutils
      pkgs.procps
    ];
    environment = {
      HOME = "/var/lib/${user}";
      XDG_RUNTIME_DIR = "/run/docker-${name}";
      # slirp4netns defaults to 10.0.2.0/24, which collides with VLAN 2
      # (10.0.2.1 DNS and 10.0.2.2 GitLab). Move each rootless daemon onto its
      # own non-colliding RFC1918 CIDR.
      DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS = "--cidr=${rootlessCidr}";
    };
    serviceConfig = {
      Type = "notify";
      User = user;
      Group = user;
      Slice = "aether-build.slice";
      RuntimeDirectory = "docker-${name}";
      RuntimeDirectoryMode = "0700";
      StateDirectory = stateDir;
      StateDirectoryMode = "0700";
      Delegate = true;
      NotifyAccess = "all";
      KillMode = "mixed";
      TimeoutSec = 0;
      Restart = "always";
      RestartSec = 2;
      LimitNOFILE = "infinity";
      LimitNPROC = "infinity";
      LimitCORE = "infinity";
      ExecStart = "${pkgs.docker}/bin/dockerd-rootless --config-file=${daemonConfig}";
      ExecReload = "${pkgs.procps}/bin/kill -s HUP $MAINPID";
    };
  };

  mkDaggerEngineService = { name, user, engineJson }:
    let
      dockerHost = "unix:///run/docker-${name}/docker.sock";
      sockDir = "/run/dagger-${name}";
      sockPath = "${sockDir}/buildkitd.sock";
      stateDir = "/var/lib/dagger-${name}";
      containerName = "dagger-engine-${name}";
      waitAndLockSock = pkgs.writeShellScript "dagger-${name}-socket-perms" ''
        set -euo pipefail
        for _ in $(${pkgs.coreutils}/bin/seq 1 60); do
          if [ -S ${sockPath} ]; then
            ${pkgs.coreutils}/bin/chmod 0600 ${sockPath}
            exit 0
          fi
          ${pkgs.coreutils}/bin/sleep 0.5
        done
        echo "${sockPath} did not appear within 30s" >&2
        exit 1
      '';
    in
    {
      description = "Persistent Dagger engine (${name}) — isolated user, 0600 Unix socket";
      after = [ "docker-${name}.service" "build-stack-ca-bundle.service" "network-online.target" ];
      requires = [ "docker-${name}.service" ];
      wants = [ "build-stack-ca-bundle.service" "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        DOCKER_HOST = dockerHost;
        HOME = "/var/lib/${user}";
      };
      serviceConfig = {
        Type = "simple";
        User = user;
        Group = user;
        Slice = "aether-build.slice";
        Restart = "always";
        RestartSec = 5;
        TimeoutStopSec = 45;
        ExecStartPre = [
          "-${pkgs.docker}/bin/docker rm -f ${containerName}"
          "${pkgs.coreutils}/bin/chmod 0700 ${sockDir} ${stateDir}"
        ];
        # Inside rootless dockerd, --privileged grants capabilities only inside
        # this OS user's unprivileged user namespace (NOT host root, NOT DinD).
        # Do NOT pass --oci-max-parallelism (nested module deadlock risk).
        ExecStart = lib.concatStringsSep " " [
          "${pkgs.docker}/bin/docker run --rm"
          "--name ${containerName}"
          "--privileged"
          "--security-opt seccomp=unconfined"
          "--add-host gitlab.home.shdr.ch:10.0.2.2"
          "--add-host registry.gitlab.home.shdr.ch:10.0.2.2"
          "--add-host otel.home.shdr.ch:10.0.2.2"
          "-v ${stateDir}:/var/lib/dagger"
          "-v ${sockDir}:/run/dagger"
          "-v ${daggerEngineToml}:/etc/dagger/engine.toml:ro"
          "-v ${engineJson}:/etc/dagger/engine.json:ro"
          "-v /etc/ssl/certs/step-ca-root.crt:/etc/dagger/certs/step-ca-root.crt:ro"
          (lib.escapeShellArg cfg.dagger.engineImage)
          "--addr unix:///run/dagger/buildkitd.sock"
        ];
        ExecStartPost = "+${waitAndLockSock}";
        ExecStop = "${pkgs.docker}/bin/docker stop -t 30 ${containerName}";
      };
    };

  dockerPruneScript = pkgs.writeShellApplication {
    name = "build-stack-docker-prune";
    runtimeInputs = with pkgs; [
      coreutils
      docker
      findutils
      gnugrep
      jq
    ];
    text = ''
      # Keep dangling-only prune for third-party base images:
      # `docker image prune -a --filter until=48h` filters by CreatedAt rather
      # than last-used, which would evict warm base images (alpine:3.21,
      # gitlab-runner-helper, nixos/nix at epoch 0).
      docker image prune -f

      # Per-repo GC for registry.gitlab.home.shdr.ch/* images: digest-pinned
      # and SHA-tagged CI images (pop/ci ~5 GB, daimyo/ci ~3.8 GB, cicada/ci)
      # are never dangling and piled up >150 GB. Keep the newest 2 per repo
      # (1 when free disk < 120 GiB), never touching active container images.
      keep_per_repo=2
      avail_bytes="$(df -B1 --output=avail / | tail -n 1 | tr -d '[:space:]')"
      if [ "$avail_bytes" -lt 128849018880 ]; then
        keep_per_repo=1
      fi
      ps_ids="$(docker ps -aq)"
      if [ -n "$ps_ids" ]; then
        # shellcheck disable=SC2086
        in_use_json="$(docker inspect --format '{{.Image}}' $ps_ids | sort -u | jq -R . | jq -s .)"
      else
        in_use_json='[]'
      fi
      img_ids="$(docker image ls --no-trunc -q | sort -u)"
      reg_removed=0
      reg_skipped=0
      if [ -n "$img_ids" ]; then
        # shellcheck disable=SC2086
        rm_refs="$(docker image inspect --format '{{json .}}' $img_ids | jq -r -s --argjson in_use "$in_use_json" --argjson keep "$keep_per_repo" '
          def repo_of:
            if contains("@") then split("@")[0]
            else (split(":")[:-1] | join(":"))
            end;
          map(
            . as $img
            | (($img.RepoTags // []) + ($img.RepoDigests // []))
            | map(select(startswith("registry.gitlab.home.shdr.ch/")))
            | select(length > 0)
            | {
                id: $img.Id,
                created: ($img.Created // ""),
                active: (($in_use | index($img.Id)) != null),
                repo: (map(repo_of) | sort | .[0]),
                refs: (sort | unique)
              }
          )
          | group_by(.repo)
          | .[]
          | sort_by(.created) | reverse
          | reduce .[] as $it ({kept: 0, drop: []};
              if $it.active or (.kept < $keep) then
                .kept += 1
              else
                .drop += $it.refs
              end
            )
          | .drop[]
        ')"
        while IFS= read -r ref; do
          [ -n "$ref" ] || continue
          if docker image rm "$ref" >/dev/null 2>&1; then
            reg_removed=$((reg_removed + 1))
          else
            reg_skipped=$((reg_skipped + 1))
          fi
        done <<< "$rm_refs"
      fi
      echo "pruned registry images (keep=$keep_per_repo/repo): removed=$reg_removed skipped=$reg_skipped"

      # Safety net if BuildKit cache ever grows (currently ~84 KiB on docker-mr).
      docker builder prune -f --reserved-space 20GB

      # Sweep orphaned GitLab Runner service containers (and their exited
      # build/predefined siblings) left behind past job timeout + 15m grace.
      # Without this, dead CI jobs keep pgvector/rustfs running indefinitely,
      # pinning named runner cache volumes and inflating controller heavy counts.
      now_epoch="$(date -u +%s)"
      inspect_err="$(mktemp)"
      trap 'rm -f "$inspect_err"' EXIT

      all_containers="$(docker ps -aq)"
      orphan_removed=0
      orphan_skipped=0
      if [ -n "$all_containers" ]; then
        orphan_ids="$(
          printf '%s\n' "$all_containers" \
            | xargs docker inspect 2>"$inspect_err" \
            | jq -r --argjson now "$now_epoch" '
                def parse_epoch:
                  try (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) catch null;
                def parse_timeout:
                  try (
                    capture("^((?<h>[0-9]+)h)?((?<m>[0-9]+)m)?((?<s>[0-9]+)s)$")
                    | ((.h // "0" | tonumber) * 3600 + (.m // "0" | tonumber) * 60 + (.s // "0" | tonumber))
                    | select(. > 0)
                  ) catch null;
                [ .[]
                  | select(.Name | contains("dagger-engine") | not)
                  | . as $c
                  | ($c.Config.Labels["com.gitlab.gitlab-runner.job.id"] // "") as $jid
                  | select($jid | test("^[1-9][0-9]*$"))
                  | ($c.Config.Labels["com.gitlab.gitlab-runner.type"] // "") as $rtype
                  | ($c.Config.Labels["com.gitlab.gitlab-runner.job.timeout"] // "" | parse_timeout) as $tmo
                  | ($c.Created // "" | parse_epoch) as $cr
                  | {id: $c.Id, jid: $jid, rtype: $rtype, state: $c.State.Status, expired: ($tmo != null and $cr != null and $cr > 0 and ($cr + $tmo + 900) < $now)}
                ]
                | group_by(.jid)
                | .[]
                | select(any(.[]; .rtype == "service" and (.state == "running" or .state == "created" or .state == "paused")))
                | select(any(.[]; .rtype == "build" or .rtype == "predefined"))
                | select(all(.[]; .rtype == "service" or (.state == "exited" or .state == "dead" or .state == "created")))
                | select(all(.[]; .expired))
                | .[].id
              ' || true
        )"
        if [ -s "$inspect_err" ] && grep -viq 'no such object' "$inspect_err"; then
          cat "$inspect_err" >&2
          exit 1
        fi
        : > "$inspect_err"
        while IFS= read -r cid; do
          [ -n "$cid" ] || continue
          if err="$(docker rm -f "$cid" 2>&1)"; then
            orphan_removed=$((orphan_removed + 1))
          else
            case "$err" in
              *"no such container"* | *"No such container"*)
                orphan_skipped=$((orphan_skipped + 1))
                ;;
              *)
                echo "error removing orphan container $cid: $err" >&2
                exit 1
                ;;
            esac
          fi
        done <<< "$orphan_ids"
      fi
      echo "reaped orphan runner service containers: removed=$orphan_removed skipped=$orphan_skipped"

      # Sweep stale GitLab Runner cache volumes (^runner-.*-cache-). Persistent
      # Cargo/Dagger caches use host bind mounts, never named runner
      # volumes. Read .CreatedAt via the Docker API instead of traversing the
      # data-root directly; note GitLab Runner reuses these volumes without
      # updating .CreatedAt (or _data mtime on subdir writes), so in_use from
      # `docker ps -aq` plus non-forced `docker volume rm` guard active mounts.
      cutoff_epoch="$(date -u -d '6 hours ago' +%s)"

      all_containers="$(docker ps -aq)"
      in_use=""
      if [ -n "$all_containers" ]; then
        in_use_raw="$(
          printf '%s\n' "$all_containers" \
            | xargs docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' 2>"$inspect_err" || true
        )"
        if [ -s "$inspect_err" ] && grep -viq 'no such object' "$inspect_err"; then
          cat "$inspect_err" >&2
          exit 1
        fi
        in_use="$(printf '%s\n' "$in_use_raw" | { grep -v '^$' || true; } | sort -u)"
      fi

      all_vols="$(docker volume ls -q)"
      runner_vols="$(printf '%s\n' "$all_vols" | { grep -E '^runner-.*-cache-' || true; })"
      stale_candidates=""
      if [ -n "$runner_vols" ]; then
        stale_candidates="$(
          printf '%s\n' "$runner_vols" \
            | xargs docker volume inspect \
            | jq -r --argjson cutoff "$cutoff_epoch" '
                .[]
                | select((.Name | test("^runner-.*-cache-")) and (.CreatedAt != null))
                | select((.CreatedAt | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) < $cutoff)
                | .Name
              ' \
            | sort -u
        )"
      fi

      removed=0
      skipped=0
      failed=0
      while IFS= read -r vol; do
        [ -n "$vol" ] || continue
        if err="$(docker volume rm "$vol" 2>&1)"; then
          removed=$((removed + 1))
        else
          case "$err" in
            *"volume is in use"* | *"no such volume"* | *"No such volume"*)
              echo "skip: $vol ($err)"
              skipped=$((skipped + 1))
              ;;
            *)
              echo "error removing $vol: $err" >&2
              failed=$((failed + 1))
              ;;
          esac
        fi
      done < <(comm -23 <(printf '%s\n' "$stale_candidates") <(printf '%s\n' "$in_use"))

      echo "pruned runner cache volumes: removed=$removed skipped=$skipped failed=$failed"
      [ "$failed" -eq 0 ]
    '';
  };

  # Only the metadata hooks need access to both private lanes. No shell,
  # lane PATH, Python site hooks or user modules. '-' isolates hook failures.
  # StopPost also runs after a failed oneshot and gets SERVICE_RESULT.
  allocationHooks = cleanup:
    let
      measure = "-+${pkgs.util-linux}/bin/ionice -c3 ${pkgs.python3}/bin/python3 -I -S ${./measure-allocation.py} ${cleanup}";
    in {
      ExecStartPre = "${measure} before";
      ExecStopPost = "${measure} after";
    };

  mkDockerPruneService = { name, user }: {
    description = "Prune untagged Docker images and stale runner cache volumes on docker-${name}";
    after = [ "docker-${name}.service" ];
    requires = [ "docker-${name}.service" ];
    environment.DOCKER_HOST = "unix:///run/docker-${name}/docker.sock";
    serviceConfig = allocationHooks "build-stack-docker-prune-${name}" // {
      Type = "oneshot";
      User = user;
      Group = user;
      Slice = "aether-build.slice";
      ExecStart = "${dockerPruneScript}/bin/build-stack-docker-prune";
    };
  };

  protectedRunnerConfigure = pkgs.writeShellApplication {
    name = "gitlab-runner-protected-configure";
    runtimeInputs = with pkgs; [
      bash
      coreutils
      gawk
      gitlab-runner
      jq
      moreutils
      remarshal
      util-linux
    ];
    text = ''
      set -euo pipefail
      CONFIG_FILE="/var/lib/gitlab-runner-protected/.gitlab-runner/config.toml"
      TOKEN_ENV="/run/secrets/gitlab-runner-build-stack-protected.env"
      export CONFIG_FILE

      mkdir -p "$(dirname "$CONFIG_FILE")"
      chmod 0700 "$(dirname "$CONFIG_FILE")"
      touch "$CONFIG_FILE"

      GLOBAL_JSON='${builtins.toJSON {
        concurrent = cfg.lanes.protectedConcurrency;
        check_interval = 3;
      }}'
      remarshal --if toml --of json --stringify "$CONFIG_FILE" \
        | jq -cM 'with_entries(select([.key] | inside(["runners"])))' \
        | jq -scM '.[0] + .[1]' - <(printf '%s\n' "$GLOBAL_JSON") \
        | remarshal --if json --of toml \
        | sponge "$CONFIG_FILE"

      gitlab-runner verify --delete || true

      DESIRED_NAME="build-stack-protected"
      if ! gitlab-runner --log-format json list 2>&1 | grep -q "\"msg\":\"$DESIRED_NAME\""; then
        # Token file contains CI_SERVER_URL and CI_SERVER_TOKEN (glrt-...).
        # Tags (["build-stack-protected"]), access_level=ref_protected, locked=true,
        # and run_untagged=false are enforced server-side in GitLab.
        set -a
        # shellcheck disable=SC1090
        source "$TOKEN_ENV"
        set +a
        gitlab-runner register \
          --non-interactive \
          --name "$DESIRED_NAME" \
          --executor docker \
          --limit ${toString cfg.lanes.protectedConcurrency} \
          --request-concurrency ${toString cfg.lanes.protectedRequestConcurrency} \
          --docker-host unix:///run/docker-protected/docker.sock \
          --docker-image ${lib.escapeShellArg cfg.lanes.jobImage} \
          --docker-pull-policy if-not-present \
          ${lib.concatMapStringsSep " \\\n          " (v: "--docker-volumes ${lib.escapeShellArg v}") protectedVolumes} \
          ${lib.concatMapStringsSep " \\\n          " (h: "--docker-extra-hosts ${lib.escapeShellArg h}") extraHosts} \
          ${lib.concatStringsSep " \\\n          " (lib.mapAttrsToList (k: v: "--env ${lib.escapeShellArg "${k}=${v}"}") protectedJobEnv)}
      fi

      chown -R build-protected:build-protected "$(dirname "$CONFIG_FILE")"
      chmod 0600 "$CONFIG_FILE"
    '';
  };
in
{
  options.aether.buildStack = {
    enable = lib.mkEnableOption "Build VM persistent Dagger engines and isolated GitLab runners";

    dagger.engineImage = lib.mkOption {
      type = lib.types.str;
      # Matches so/ci-templates templates-v2/_base.yml (SDK v0.21.12).
      default = "registry.dagger.io/engine:v0.21.12@sha256:b4a1a7b7b663e0da98d7f4c675762d40d78d7e507a5756c4f1015a0e1dd6380a";
      description = "Container image for the two isolated persistent Dagger engines (digest-pinned to match so/ci-templates @2 SDK).";
    };

    dagger.mrPilot.enable = lib.mkEnableOption "the resource-limited Dagger 1 MR pilot";

    lanes = {
      lightConcurrency = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8;
        description = "Concurrent jobs on build-stack-light (Bun/Python/lint/fmt/validate).";
      };
      mediumConcurrency = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "Concurrent jobs on build-stack-medium (Go/frontend/small builds).";
      };
      heavyConcurrency = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "Concurrent jobs on build-stack-heavy (Rust workspaces/Nix/large OCI).";
      };
      protectedConcurrency = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "Concurrent jobs on build-stack-protected (protected main/signing/publish).";
      };
      protectedRequestConcurrency = lib.mkOption {
        type = lib.types.ints.positive;
        default = 3;
        description = "GitLab Runner request_concurrency for build-stack-protected.";
      };
      cargoBuildJobs = lib.mkOption {
        type = lib.types.ints.positive;
        default = 16;
        description = "Initial/protected CARGO_BUILD_JOBS default; build-budget-controller overrides CARGO_BUILD_JOBS dynamically on MR lanes.";
      };
      jobImage = lib.mkOption {
        type = lib.types.str;
        default = "alpine:3.21";
        description = "Default thin job container image for GitLab Runner docker executors.";
      };
    };

    slice = {
      cpuWeight = lib.mkOption {
        type = lib.types.ints.between 1 10000;
        default = 25;
        description = "systemd CPUWeight on aether-build.slice.";
      };
      ioWeight = lib.mkOption {
        type = lib.types.ints.between 1 10000;
        default = 25;
        description = "systemd IOWeight on aether-build.slice.";
      };
      memoryHigh = lib.mkOption {
        type = lib.types.str;
        default = "18G";
        description = "Shared MemoryHigh throttle across all MR/protected runners, engines, and nix-daemon.";
      };
      memoryMax = lib.mkOption {
        type = lib.types.str;
        default = "20G";
        description = "Shared hard MemoryMax across all build daemons on the 24 GiB VM.";
      };
    };

    # Tunable 500 GB disk budget (alert fires at 80% / 400 GB used):
    #   75 GB Dagger MR + 25 GB Dagger protected
    # + 140 GB Nix max-free target (triggers GC below 80 GB free)
    # + 100 GB free-space reserve
    # + 48 GB optional MR pilot
    # = 388 GB budgeted with pilot (112 GB for OS, runner images, cargo, /cache,
    # /ci/tmp, tofu-plugins-mr, ci-xdg-mr). Host sccache daemons (previously 45 + 15 GB) were removed after
    # recording 0 requests / 4 KiB used; ci-templates @2 runs its own sccache
    # inside the Dagger engine.
    diskBudget = {
      daggerMrMaxUsed = lib.mkOption {
        type = lib.types.str;
        default = "75GB";
        description = "GC maxUsedSpace for the untrusted/MR Dagger engine.";
      };
      daggerMrReserved = lib.mkOption {
        type = lib.types.str;
        default = "10GB";
        description = "GC reservedSpace floor for the untrusted/MR Dagger engine.";
      };
      daggerProtectedMaxUsed = lib.mkOption {
        type = lib.types.str;
        default = "25GB";
        description = "GC maxUsedSpace for the protected main Dagger engine.";
      };
      daggerProtectedReserved = lib.mkOption {
        type = lib.types.str;
        default = "5GB";
        description = "GC reservedSpace floor for the protected main Dagger engine.";
      };
      minFreeSpace = lib.mkOption {
        type = lib.types.str;
        default = "100GB";
        description = "GC minFreeSpace floor passed to both Dagger engines to preserve the 100 GB reserve.";
      };
      nixMinFreeGiB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 80;
        description = "Nix store min-free threshold in GiB (triggers emergency GC during builds).";
      };
      nixMaxFreeGiB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 140;
        description = "Nix store max-free target in GiB after GC completes.";
      };
      reserveFreeGiB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 100;
        description = "Target free-space reserve in GiB on the 500 GB disk (alert fires at 80% / 400 GB used).";
      };
    };

    adaptiveBudget = {
      enable = lib.mkEnableOption "Persistent pure-Babashka adaptive slot controller for build-stack MR lanes";

      dryRun = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "When true (default for soak), log decisions and write /run/build-budget/status.json without modifying config.toml or cargo_jobs.";
      };

      intervalSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 15;
        description = "Loop interval in seconds for the persistent Babashka controller.";
      };

      scaleUpCooldownSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = "Continuous calm window required before incrementing heavy concurrency by +1 (only when heavy is saturated).";
      };

      lightFloor = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "Reserved minimum concurrency floor on build-stack-light so fast jobs never starve.";
      };

      mediumPressureLimit = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "Medium lane cap used during pressure spikes or fail-safe clamp.";
      };

      minHeavy = lib.mkOption {
        type = lib.types.ints.positive;
        default = 1;
        description = "Minimum concurrency for build-stack-heavy under sustained pressure.";
      };

      failSafeHeavy = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "Conservative heavy concurrency clamp when metrics or Docker socket are unreachable/stale.";
      };

      failSafeCargoJobs = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8;
        description = "Conservative CARGO_BUILD_JOBS clamp during pressure spikes or unreachable/stale metrics.";
      };

      cargoJobsMin = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4;
        description = "Lower bound for adaptive /run/build-budget/cargo_jobs.";
      };

      cargoJobsMax = lib.mkOption {
        type = lib.types.ints.positive;
        default = 16;
        description = "Upper bound for adaptive /run/build-budget/cargo_jobs.";
      };

      neoPsiMaxPct = lib.mkOption {
        type = lib.types.float;
        default = 35.0;
        description = "Brake threshold for neo CPU PSI (some waiting %), confirmed over brakeSamples samples.";
      };

      etcdFsyncP99MaxMs = lib.mkOption {
        type = lib.types.float;
        default = 25.0;
        description = "Brake threshold for talos-neo etcd WAL fsync p99 (ms), confirmed over brakeSamples samples. This is the guard that protects etcd.";
      };

      brakeSamples = lib.mkOption {
        type = lib.types.ints.positive;
        default = 2;
        description = "Consecutive bad samples of one remote signal needed before each new bad sample lowers heavy by 1.";
      };

      ioFullMaxPct = lib.mkOption {
        type = lib.types.float;
        default = 20.0;
        description = "Block scale-up while /proc/pressure/io full avg60 is above this percentage. Never lowers a limit.";
      };

      memAvailableMinGiB = lib.mkOption {
        type = lib.types.float;
        default = 6.0;
        description = "Immediate scale-down threshold for local build-stack MemAvailable (GiB).";
      };

      diskFreeMinGiB = lib.mkOption {
        type = lib.types.float;
        default = 80.0;
        description = "Immediate scale-down threshold for local build-stack free space on / (GiB).";
      };

      enableBorrowing = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Allow saturated medium/heavy lanes to borrow idle weighted budget (light=1, medium=2, heavy=4) while preserving lane floors and total weight. Keep false until /builds moves off the shared root disk.";
      };

      borrowMediumMax = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8;
        description = "Hard upper bound for build-stack-medium when weighted borrowing is enabled.";
      };

      borrowHeavyMax = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Optional hard upper bound for build-stack-heavy when weighted borrowing is enabled (null defaults to lanes.heavyConcurrency so borrowing never raises heavy above its cap).";
      };

      runnerIds = {
        light = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = "Optional GitLab runner ID fallback for attributing pre-label build-stack-light containers.";
        };
        medium = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = "Optional GitLab runner ID fallback for attributing pre-label build-stack-medium containers.";
        };
        heavy = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = "Optional GitLab runner ID fallback for attributing pre-label build-stack-heavy containers.";
        };
      };

      metrics = {
        clickhouseUrl = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "http://10.0.2.3:8123";
          description = "ClickHouse HTTP endpoint for neo CPU PSI and talos-neo etcd WAL fsync p99. Null triggers explicit fail-safe clamp (metrics_unconfigured). Provision the scoped read-only build_stack_metrics_reader user in nix/hosts/monitoring-stack/clickhouse.nix (with Tofu OpenBao secrets) before enabling ClickHouse queries or flipping dryRun = false.";
        };
        clickhouseUser = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "ClickHouse read-only username for metrics queries (sent via X-ClickHouse-User header).";
        };
        clickhousePasswordFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Path to file containing ClickHouse password (sent via X-ClickHouse-Key header; never baked into Nix store).";
        };
        neoInstance = lib.mkOption {
          type = lib.types.str;
          default = "192.168.2.205:9100";
          description = "service.instance.id for physical neo node_exporter series in otel.otel_metrics_sum.";
        };
        talosNeoNode = lib.mkOption {
          type = lib.types.str;
          default = "talos-neo";
          description = "Attributes['node'] value for talos-neo etcd series in otel.otel_metrics_histogram.";
        };
        maxAgeSeconds = lib.mkOption {
          type = lib.types.ints.positive;
          default = 120;
          description = "Maximum allowed sample age before metrics are treated as stale and fail-safe clamped.";
        };
        timeoutMs = lib.mkOption {
          type = lib.types.ints.positive;
          default = 3000;
          description = "Timeout in milliseconds for ClickHouse and Docker Unix socket queries.";
        };
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.dagger.mrPilot.enable || config.virtualisation.podman.enable;
        message = "The Dagger MR pilot requires rootless Podman.";
      }
      {
        assertion = cfg.diskBudget.nixMaxFreeGiB > cfg.diskBudget.nixMinFreeGiB;
        message = "aether.buildStack.diskBudget.nixMaxFreeGiB must exceed nixMinFreeGiB.";
      }
      {
        assertion = cfg.diskBudget.reserveFreeGiB >= 50;
        message = "aether.buildStack.diskBudget.reserveFreeGiB should remain >= 50 GiB.";
      }
      {
        assertion = cfg.adaptiveBudget.lightFloor >= 4;
        message = "aether.buildStack.adaptiveBudget.lightFloor must remain >= 4 so fast jobs never starve.";
      }
      {
        assertion = cfg.adaptiveBudget.minHeavy <= cfg.lanes.heavyConcurrency;
        message = "aether.buildStack.adaptiveBudget.minHeavy must not exceed lanes.heavyConcurrency.";
      }
      {
        assertion = cfg.adaptiveBudget.cargoJobsMin <= cfg.adaptiveBudget.cargoJobsMax;
        message = "aether.buildStack.adaptiveBudget.cargoJobsMin must not exceed cargoJobsMax.";
      }
    ];

    # Two strictly isolated non-root OS users with disjoint subuid/subgid ranges.
    # Neither user belongs to the root-equivalent `docker` group.
    users.groups.build-mr = { };
    users.users.build-mr = {
      isSystemUser = true;
      group = "build-mr";
      home = "/var/lib/build-mr";
      createHome = true;
      subUidRanges = [ { startUid = 100000; count = 65536; } ];
      subGidRanges = [ { startGid = 100000; count = 65536; } ];
    };

    users.groups.build-protected = { };
    users.users.build-protected = {
      isSystemUser = true;
      group = "build-protected";
      home = "/var/lib/build-protected";
      createHome = true;
      subUidRanges = [ { startUid = 200000; count = 65536; } ];
      subGidRanges = [ { startGid = 200000; count = 65536; } ];
    };

    # Disable shared rootful Docker daemon; each trust domain runs its own
    # isolated rootless dockerd socket (0600 inside a 0700 RuntimeDirectory).
    virtualisation.docker.enable = false;

    # Shared systemd slice enforces aggregate RAM/CPU/IO ceilings across
    # Both independent gitlab-runner processes, all Dagger engines, both
    # rootless dockerd daemons, nix-daemon, and sbomnix.
    systemd.slices.aether-build = {
      description = "Aggregate resource ceiling for Build VM daemons and runners";
      sliceConfig = {
        CPUWeight = cfg.slice.cpuWeight;
        IOWeight = cfg.slice.ioWeight;
        MemoryHigh = cfg.slice.memoryHigh;
        MemoryMax = cfg.slice.memoryMax;
      };
    };

    systemd.tmpfiles.rules = [
      "d /run/build-stack 0755 root root -"
      "d /run/build-stack/allocation 0700 root root -"
      "d /run/dagger-mr 0700 build-mr build-mr -"
      "d /run/dagger-protected 0700 build-protected build-protected -"
      "d /var/lib/dagger-mr 0700 build-mr build-mr -"
      "d /var/lib/dagger-protected 0700 build-protected build-protected -"
      "d /var/cache/cargo-mr 0700 build-mr build-mr -"
      "d /var/cache/cargo-protected 0700 build-protected build-protected -"
      "d /var/cache/ci-tmp-mr 0700 build-mr build-mr -"
      "d /var/cache/tofu-plugins-mr 0700 build-mr build-mr -"
      "d /var/cache/ci-xdg-mr 0700 build-mr build-mr -"
      "d /var/lib/gitlab-runner 0700 build-mr build-mr -"
      "d /var/lib/gitlab-runner-protected 0700 build-protected build-protected -"
    ] ++ lib.optionals cfg.adaptiveBudget.enable [
      "d /run/build-budget 0755 build-mr build-mr -"
      "d ${workerBudget} 0755 build-mr build-mr -"
      "d /var/lib/gitlab-runner/.gitlab-runner 0700 build-mr build-mr -"
    ] ++ lib.optional (cfg.adaptiveBudget.enable && !cfg.adaptiveBudget.dryRun)
      "L+ /run/build-budget/cargo_jobs - - - - ${workerBudget}/cargo_jobs"
    ++ lib.optionals cfg.dagger.mrPilot.enable [
      "d /var/lib/dagger-mr-v1 0700 build-mr build-mr -"
      "d ${mrPilot.socketDir} 0700 build-mr build-mr -"
    ];

    # Combine system public CAs with the runtime step-ca root so job containers
    # trust both public registries/caches and gitlab.home.shdr.ch.
    systemd.services.build-stack-ca-bundle = {
      description = "Build combined public + step-ca root certificate bundle for Build VM jobs";
      after = [ "local-fs.target" ];
      before = [
        "dagger-engine-mr.service"
        "dagger-engine-protected.service"
        "gitlab-runner.service"
        "gitlab-runner-protected.service"
      ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "/etc/ssl/certs/step-ca-root.crt";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${pkgs.coreutils}/bin/mkdir -p -m 0755 /run/build-stack
        ${pkgs.coreutils}/bin/cat \
          ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt \
          /etc/ssl/certs/step-ca-root.crt \
          > /run/build-stack/ca-bundle.crt
        ${pkgs.coreutils}/bin/chmod 0644 /run/build-stack/ca-bundle.crt
      '';
    };

    # --- OpenBao secret templates (separate KV paths per trust domain) -------
    aether.openbao-agent.templates = {
      "gitlab-runner-build-stack-light.env" = {
        contents = ''
          CI_SERVER_URL=https://gitlab.home.shdr.ch
          CI_SERVER_TOKEN={{ with secret "kv/data/aether/hosts/build-stack/runner-mr" }}{{ .Data.data.light_token }}{{ end }}
        '';
        perms = "0400";
        user = "build-mr";
        group = "build-mr";
        restartServices = [ "gitlab-runner.service" ];
      };
      "gitlab-runner-build-stack-medium.env" = {
        contents = ''
          CI_SERVER_URL=https://gitlab.home.shdr.ch
          CI_SERVER_TOKEN={{ with secret "kv/data/aether/hosts/build-stack/runner-mr" }}{{ .Data.data.medium_token }}{{ end }}
        '';
        perms = "0400";
        user = "build-mr";
        group = "build-mr";
        restartServices = [ "gitlab-runner.service" ];
      };
      "gitlab-runner-build-stack-heavy.env" = {
        contents = ''
          CI_SERVER_URL=https://gitlab.home.shdr.ch
          CI_SERVER_TOKEN={{ with secret "kv/data/aether/hosts/build-stack/runner-mr" }}{{ .Data.data.heavy_token }}{{ end }}
        '';
        perms = "0400";
        user = "build-mr";
        group = "build-mr";
        restartServices = [ "gitlab-runner.service" ];
      };
      "gitlab-runner-build-stack-protected.env" = {
        contents = ''
          CI_SERVER_URL=https://gitlab.home.shdr.ch
          CI_SERVER_TOKEN={{ with secret "kv/data/aether/hosts/build-stack/runner-protected" }}{{ .Data.data.token }}{{ end }}
        '';
        perms = "0400";
        user = "build-protected";
        group = "build-protected";
        restartServices = [ "gitlab-runner-protected.service" ];
      };
    };

    # --- Two isolated rootless dockerd + persistent Dagger engines -----------
    systemd.services.docker-mr = mkDockerService {
      name = "mr";
      user = "build-mr";
      daemonConfig = mrDockerConfig;
      stateDir = "docker-mr";
      rootlessCidr = "10.200.2.0/24";
    };
    systemd.services.docker-protected = mkDockerService {
      name = "protected";
      user = "build-protected";
      daemonConfig = protectedDockerConfig;
      stateDir = "docker-protected";
      rootlessCidr = "10.200.3.0/24";
    };

    systemd.services.dagger-engine-mr = mkDaggerEngineService {
      name = "mr";
      user = "build-mr";
      engineJson = mrEngineJson;
    };
    systemd.services.dagger-engine-protected = mkDaggerEngineService {
      name = "protected";
      user = "build-protected";
      engineJson = protectedEngineJson;
    };
    systemd.services.dagger-engine-mr-v1 = lib.mkIf cfg.dagger.mrPilot.enable mrPilot.service;

    # --- MR / untrusted GitLab Runner (services.gitlab-runner, build-mr) -----
    # Tags, access_level=not_protected, and run_untagged=false live server-side
    # in GitLab on each glrt-... token object (never set tagList/protected here).
    services.gitlab-runner = {
      enable = true;
      # Explicit per-daemon untagged prune timers below replace the rootful default.
      clear-docker-cache.enable = false;
      settings = {
        concurrent =
          cfg.lanes.lightConcurrency
          + cfg.lanes.mediumConcurrency
          + cfg.lanes.heavyConcurrency;
        check_interval = 3;
      };
      services = {
        build-stack-light = {
          authenticationTokenConfigFile = "/run/secrets/gitlab-runner-build-stack-light.env";
          executor = "docker";
          limit = cfg.lanes.lightConcurrency;
          requestConcurrency = 4;
          dockerImage = cfg.lanes.jobImage;
          dockerPullPolicy = "if-not-present";
          dockerPrivileged = false;
          dockerVolumes = mrVolumes;
          dockerExtraHosts = extraHosts;
          registrationFlags = [ "--docker-host" "unix:///run/docker-mr/docker.sock" ];
          environmentVariables = mrJobEnv;
        };
        build-stack-medium = {
          authenticationTokenConfigFile = "/run/secrets/gitlab-runner-build-stack-medium.env";
          executor = "docker";
          limit = cfg.lanes.mediumConcurrency;
          requestConcurrency = 2;
          dockerImage = cfg.lanes.jobImage;
          dockerPullPolicy = "if-not-present";
          dockerPrivileged = false;
          dockerVolumes = mrVolumes;
          dockerExtraHosts = extraHosts;
          registrationFlags = [ "--docker-host" "unix:///run/docker-mr/docker.sock" ];
          environmentVariables = mrJobEnv;
        };
        build-stack-heavy = {
          authenticationTokenConfigFile = "/run/secrets/gitlab-runner-build-stack-heavy.env";
          executor = "docker";
          limit = cfg.lanes.heavyConcurrency;
          requestConcurrency = 2;
          dockerImage = cfg.lanes.jobImage;
          dockerPullPolicy = "if-not-present";
          dockerPrivileged = false;
          dockerVolumes = mrVolumes;
          dockerExtraHosts = extraHosts;
          registrationFlags = [ "--docker-host" "unix:///run/docker-mr/docker.sock" ];
          environmentVariables = mrJobEnv;
        };
      };
    };

    systemd.services.gitlab-runner = {
      after = [
        "docker-mr.service"
        "dagger-engine-mr.service"
        "build-stack-ca-bundle.service"
        "vault-agent.service"
        "network-online.target"
      ];
      requires = [
        "docker-mr.service"
        "dagger-engine-mr.service"
      ];
      wants = [
        "build-stack-ca-bundle.service"
        "vault-agent.service"
        "network-online.target"
      ];
      unitConfig.ConditionPathExists = [
        "/run/secrets/gitlab-runner-build-stack-light.env"
        "/run/secrets/gitlab-runner-build-stack-medium.env"
        "/run/secrets/gitlab-runner-build-stack-heavy.env"
      ];
      environment.DOCKER_HOST = "unix:///run/docker-mr/docker.sock";
      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "build-mr";
        Group = "build-mr";
        Slice = "aether-build.slice";
        # Match gitlab-runner-protected: recover immediately from crashes such as
        # GitLab Runner #40763 / !8098 (healthHelper.getHealth nil-map panic on
        # config.toml hot-reload triggered by build-budget-controller).
        Restart = "always";
        RestartSec = 5;
      } // lib.optionalAttrs (cfg.adaptiveBudget.enable && !cfg.adaptiveBudget.dryRun) {
        # Single writer invariant: in live mode, build-budget-controller owns
        # /var/lib/gitlab-runner/.gitlab-runner/config.toml directly from the
        # 0400 OpenBao env files (no remarshal/jq/gitlab-runner register race).
        ExecStartPre = lib.mkForce "${buildBudgetController}/bin/build-budget-controller --config ${buildBudgetConfigJson} --seed-once";
        ExecReload = lib.mkForce "${buildBudgetController}/bin/build-budget-controller --config ${buildBudgetConfigJson} --seed-once";
      };
    };

    # --- Persistent adaptive slot controller (MR lanes only; build-mr user) --
    systemd.services.build-budget-controller = lib.mkIf cfg.adaptiveBudget.enable {
      description = "Adaptive MR slot controller for build-stack (pure Babashka)";
      after = [
        "docker-mr.service"
        "gitlab-runner.service"
        "vault-agent.service"
        "network-online.target"
      ];
      wants = [
        "docker-mr.service"
        "gitlab-runner.service"
        "vault-agent.service"
        "network-online.target"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        User = "build-mr";
        Group = "build-mr";
        Slice = "aether-build.slice";
        Restart = "always";
        RestartSec = 5;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ReadWritePaths =
          [ "/run/build-budget" workerBudget ]
          ++ lib.optional (!cfg.adaptiveBudget.dryRun) "/var/lib/gitlab-runner/.gitlab-runner";
        ExecStart = "${buildBudgetController}/bin/build-budget-controller --config ${buildBudgetConfigJson}";
      };
    };

    # --- Protected main / signing / publish GitLab Runner (build-protected) --
    systemd.services.gitlab-runner-protected = {
      description = "GitLab Runner (protected main / signing / publish) — isolated build-protected user";
      after = [
        "docker-protected.service"
        "dagger-engine-protected.service"
        "build-stack-ca-bundle.service"
        "vault-agent.service"
        "network-online.target"
      ];
      requires = [
        "docker-protected.service"
        "dagger-engine-protected.service"
      ];
      wants = [
        "build-stack-ca-bundle.service"
        "vault-agent.service"
        "network-online.target"
      ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "/run/secrets/gitlab-runner-build-stack-protected.env";
      environment = {
        HOME = "/var/lib/gitlab-runner-protected";
        DOCKER_HOST = "unix:///run/docker-protected/docker.sock";
      };
      path = with pkgs; [ bash coreutils gawk gitlab-runner jq moreutils remarshal util-linux ];
      serviceConfig = {
        User = "build-protected";
        Group = "build-protected";
        StateDirectory = "gitlab-runner-protected";
        StateDirectoryMode = "0700";
        Slice = "aether-build.slice";
        Restart = "always";
        RestartSec = 5;
        ExecStartPre = "${protectedRunnerConfigure}/bin/gitlab-runner-protected-configure";
        ExecStart = "${pkgs.gitlab-runner}/bin/gitlab-runner run --config /var/lib/gitlab-runner-protected/.gitlab-runner/config.toml --working-directory /var/lib/gitlab-runner-protected";
        ExecReload = "${protectedRunnerConfigure}/bin/gitlab-runner-protected-configure";
      };
    };

    # --- Daily cache & untagged Docker image hygiene timers ------------------
    systemd.services.build-stack-cargo-cache-clean-mr = {
      description = "Run cargo-cache --autoclean on MR Cargo cache";
      serviceConfig = allocationHooks "build-stack-cargo-cache-clean-mr" // {
        Type = "oneshot";
        User = "build-mr";
        Group = "build-mr";
        Slice = "aether-build.slice";
        Environment = "CARGO_HOME=/var/cache/cargo-mr";
      };
      script = ''
        if [ -d /var/cache/cargo-mr ]; then
          ${pkgs.cargo-cache}/bin/cargo-cache --autoclean
        fi
      '';
    };
    systemd.services.build-stack-cargo-cache-clean-protected = {
      description = "Run cargo-cache --autoclean on protected Cargo cache";
      serviceConfig = allocationHooks "build-stack-cargo-cache-clean-protected" // {
        Type = "oneshot";
        User = "build-protected";
        Group = "build-protected";
        Slice = "aether-build.slice";
        Environment = "CARGO_HOME=/var/cache/cargo-protected";
      };
      script = ''
        if [ -d /var/cache/cargo-protected ]; then
          ${pkgs.cargo-cache}/bin/cargo-cache --autoclean
        fi
      '';
    };
    systemd.timers.build-stack-cargo-cache-clean-mr = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
    };
    systemd.timers.build-stack-cargo-cache-clean-protected = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
    };

    systemd.services.build-stack-docker-prune-mr = mkDockerPruneService {
      name = "mr";
      user = "build-mr";
    };
    systemd.services.build-stack-docker-prune-protected = mkDockerPruneService {
      name = "protected";
      user = "build-protected";
    };
    systemd.timers.build-stack-docker-prune-mr = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        RandomizedDelaySec = "10m";
        Persistent = true;
      };
    };
    systemd.timers.build-stack-docker-prune-protected = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        RandomizedDelaySec = "10m";
        Persistent = true;
      };
    };

    systemd.services.build-stack-ci-tmp-clean-mr = {
      description = "Reap idle (>24h, or oldest unlocked under <120 GiB free) .aether-rust-cache slots under /var/cache/ci-tmp-mr";
      path = with pkgs; [ coreutils findutils util-linux ];
      serviceConfig = allocationHooks "build-stack-ci-tmp-clean-mr" // {
        Type = "oneshot";
        User = "build-mr";
        Group = "build-mr";
        Slice = "aether-build.slice";
      };
      script = ''
        set -euo pipefail
        root="/var/cache/ci-tmp-mr"
        [ -d "$root" ] || exit 0

        # Finish any interrupted deletions from a previous sweep.
        for leftover in "$root"/.reap-*; do
          [ -e "$leftover" ] || continue
          rm -rf -- "$leftover"
        done

        # First sweep any slot idle >24h under the shared root+slot flock protocol.
        reaped=()
        {
          exec 8<"$root"
          if ! flock -n 8; then
            echo "ci-tmp admission lock busy; skipping sweep"
            exit 0
          fi
          for slot in "$root"/rust-v1-* "$root"/daimyo-*; do
            [ -d "$slot" ] && [ ! -L "$slot" ] || continue
            exec 9<"$slot"
            if flock -n 9; then
              if [ -n "$(find "$slot" -maxdepth 0 -mmin +1440)" ]; then
                trash="$root/.reap-$$-$(basename "$slot")"
                mv -- "$slot" "$trash"
                reaped+=("$trash")
              fi
            fi
            exec 9<&-
          done
          exec 8<&-
        }

        for trash in "''${reaped[@]}"; do
          rm -rf -- "$trash"
        done
        removed="''${#reaped[@]}"

        # Under root disk pressure (<120 GiB free), reclaim oldest-mtime idle unlocked
        # slots one at a time until headroom returns to 120 GiB (restoring the full
        # medium/heavy budget above build-budget-controller's 80 GiB floor). Active
        # slots stay locked and untouched; deletion always runs outside lock 8.
        target_bytes=$((120 * 1024 * 1024 * 1024))
        pressure_removed=0
        for _ in $(seq 1 32); do
          avail_bytes="$(df -B1 --output=avail / | tail -n 1 | tr -d ' ')"
          if [ "$avail_bytes" -ge "$target_bytes" ]; then
            break
          fi
          trash=""
          {
            exec 8<"$root"
            if ! flock -n 8; then
              echo "ci-tmp admission lock busy during pressure reclaim; stopping"
              break
            fi
            while IFS= read -r line; do
              [ -n "$line" ] || continue
              slot="''${line#* }"
              [ -d "$slot" ] && [ ! -L "$slot" ] || continue
              exec 9<"$slot"
              if flock -n 9; then
                trash="$root/.reap-$$-$(basename "$slot")"
                mv -- "$slot" "$trash"
                exec 9<&-
                break
              fi
              exec 9<&-
            done < <(find "$root" -maxdepth 1 -mindepth 1 -type d \( -name 'rust-v1-*' -o -name 'daimyo-*' \) -printf '%T@ %p\n' | sort -n)
            exec 8<&-
          }
          [ -n "$trash" ] || break
          rm -rf -- "$trash"
          pressure_removed=$((pressure_removed + 1))
        done

        final_gib="$(df -BG --output=avail / | tail -n 1 | tr -d ' G')"
        echo "ci-tmp sweep complete: idle_removed=$removed pressure_removed=$pressure_removed avail_gib=$final_gib"
      '';
    };
    systemd.timers.build-stack-ci-tmp-clean-mr = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        RandomizedDelaySec = "5m";
        Persistent = true;
      };
    };

    systemd.services.build-stack-ci-cache-clean-mr = {
      description = "Prune stale MR OpenTofu provider and Nix eval caches";
      path = with pkgs; [ coreutils findutils util-linux ];
      serviceConfig = allocationHooks "build-stack-ci-cache-clean-mr" // {
        Type = "oneshot";
        User = "build-mr";
        Group = "build-mr";
        Slice = "aether-build.slice";
      };
      script = ''
        set -euo pipefail

        # OpenTofu provider cache: share the same .lock file as .gitlab/ci/tofu.yml
        # (never unlink .lock) and require both atime and mtime > 30d so actively
        # pinned providers remain cached even if written > 30d ago.
        tofu_dir="/var/cache/tofu-plugins-mr"
        if [ -d "$tofu_dir" ] && [ -e "$tofu_dir/.lock" ]; then
          exec 9<"$tofu_dir/.lock"
          if flock -n 9; then
            find "$tofu_dir" -type f ! -name '.lock' -atime +30 -mtime +30 -delete
            find "$tofu_dir" -mindepth 1 -type d -empty -delete
          else
            echo "tofu-plugins lock busy; skipping sweep"
          fi
          exec 9<&-
        fi

        # Nix XDG cache: prune only eval-cache entries older than 14d; leave
        # tarball-cache and fetcher-cache SQLite files intact so metadata stays consistent.
        xdg_dir="/var/cache/ci-xdg-mr"
        if [ -d "$xdg_dir/nix" ]; then
          find "$xdg_dir/nix" -mindepth 2 -maxdepth 2 -path "$xdg_dir/nix/eval-cache-*/*" -type f -atime +14 -mtime +14 -delete
          find "$xdg_dir/nix" -maxdepth 1 -name 'eval-cache-*' -type d -empty -delete
        fi
      '';
    };
    systemd.timers.build-stack-ci-cache-clean-mr = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        RandomizedDelaySec = "30m";
        Persistent = true;
      };
    };

    environment.systemPackages = (with pkgs; [
      cargo-cache
      docker
      gitlab-runner
    ]) ++ lib.optional cfg.adaptiveBudget.enable buildBudgetController;
  };
}
