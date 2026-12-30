# Host eBPF Continuous CPU Profiler Module (NixOS KVM VMs only)
#
# Runs the pinned upstream otelcol-ebpf-profiler container on independent-kernel
# NixOS KVM VMs (19 Hz / 15s CPU samples) and exports over TLS 1.3 mTLS to the
# private central profiles receiver on monitoring-stack:14319.
#
# Hard invariant (Track F — no double sampling):
# Shared-kernel Proxmox LXCs (detected via boot.isContainer or proxmoxLXC)
# default to enable = false AND are blocked by a NixOS assertion if forced on.
# All Proxmox LXCs are profiled once from their parent Proxmox hypervisor.
args@{ config, lib, pkgs, options, ... }:

let
  cfg = config.aether.otel-profiler;
  facts = args.facts or null;

  isLxc = (config.boot.isContainer or false) || (options ? proxmoxLXC);
  hasStepCaOption = (options ? aether) && (options.aether ? step-ca-cert);
  hasStepCaCert = hasStepCaOption && (config.aether.step-ca-cert.enable or false);

  defaultReceiverHost =
    if facts != null && (facts ? vm) && (facts.vm ? monitoring_stack) && (facts.vm.monitoring_stack ? ip)
    then facts.vm.monitoring_stack.ip
    else "10.0.2.3";

  defaultReceiverPort =
    if facts != null && (facts ? vm) && (facts.vm ? monitoring_stack)
      && (facts.vm.monitoring_stack ? ports) && (facts.vm.monitoring_stack.ports ? otel_profiles)
    then facts.vm.monitoring_stack.ports.otel_profiles
    else 14319;

  defaultReceiverName =
    if facts != null && (facts ? vm) && (facts.vm ? monitoring_stack) && (facts.vm.monitoring_stack ? name)
    then "${facts.vm.monitoring_stack.name}.home.shdr.ch"
    else "monitoring-stack.home.shdr.ch";

  podman = "${config.virtualisation.podman.package}/bin/podman";

  profilerSettings = {
    extensions = {
      health_check = {
        endpoint = "127.0.0.1:${toString cfg.healthPort}";
      };
    };

    receivers = {
      profiling = {
        samples_per_second = cfg.samplesPerSecond;
        reporter_interval = cfg.reporterInterval;
      };
    };

    processors = {
      memory_limiter = {
        check_interval = "5s";
        limit_mib = cfg.memoryLimitMib;
        spike_limit_mib = cfg.memorySpikeLimitMib;
      };

      resource = {
        attributes = [
          { key = "host.name"; value = config.networking.hostName; action = "upsert"; }
          { key = "service.namespace"; value = "host"; action = "upsert"; }
          { key = "service.name"; value = config.networking.hostName; action = "insert"; }
          { key = "deployment.environment.name"; value = cfg.environmentName; action = "upsert"; }
          { key = "aether.profile.scope"; value = "host"; action = "upsert"; }
          { key = "aether.host.role"; value = cfg.hostRole; action = "upsert"; }
          { key = "os.type"; value = "linux"; action = "insert"; }
        ];
      };
    };

    exporters = {
      "otlp_http/profiles" = {
        endpoint = "https://${cfg.receiverName}:${toString cfg.receiverPort}";
        compression = "gzip";
        timeout = "15s";
        tls = {
          ca_file = "/etc/otel-profiler/ca/step-ca-root.crt";
          cert_file = "/etc/otel-profiler/tls/machine.crt";
          key_file = "/etc/otel-profiler/tls/machine.key";
          min_version = "1.3";
          reload_interval = "15m";
        };
        keepalive = {
          enabled = true;
          idle_conn_timeout = "90s";
          max_idle_conns = 4;
          max_idle_conns_per_host = 4;
        };
        retry_on_failure = {
          enabled = true;
          initial_interval = "5s";
          max_interval = "30s";
          max_elapsed_time = "120s";
        };
        sending_queue = {
          enabled = true;
          num_consumers = 2;
          queue_size = 64;
        };
      };
    };

    service = {
      extensions = [ "health_check" ];
      telemetry = {
        logs = {
          level = "warn";
        };
        metrics = {
          level = "none";
        };
      };
      pipelines = {
        profiles = {
          receivers = [ "profiling" ];
          processors = [ "memory_limiter" "resource" ];
          exporters = [ "otlp_http/profiles" ];
        };
      };
    };
  };

  configFile = (pkgs.formats.yaml { }).generate "otel-profiler.yaml" profilerSettings;

  # Six least-privilege Linux capabilities verified across amd64 and arm64
  # (matching tofu/k8s-platform/otel_profiling.tf). Never privileged, no CAP_SYS_ADMIN.
  requiredCapabilities = [
    "BPF"
    "PERFMON"
    "SYSLOG"
    "SYS_RESOURCE"
    "SYS_PTRACE"
    "CHECKPOINT_RESTORE"
  ];
in
{
  options.aether.otel-profiler = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = !isLxc;
      defaultText = lib.literalExpression "!((config.boot.isContainer or false) || (options ? proxmoxLXC))";
      description = ''
        Enable the host eBPF continuous CPU profiler on independent-kernel
        NixOS KVM VMs. Defaults to false on Proxmox LXCs and is blocked by an
        assertion if forced true inside an LXC.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "docker.io/otel/opentelemetry-collector-ebpf-profiler:0.167.0@sha256:03ac5a8e7efb99236b110e52327d5c3c43b789f3e67d7505fb7c0c68f15bc7d1";
      description = "Pinned otelcol-ebpf-profiler container image reference (tag@digest).";
    };

    receiverHost = lib.mkOption {
      type = lib.types.str;
      default = defaultReceiverHost;
      description = "Direct IPv4 address of the monitoring-stack private mTLS profiles receiver.";
    };

    receiverPort = lib.mkOption {
      type = lib.types.port;
      default = defaultReceiverPort;
      description = "TCP port of the monitoring-stack private mTLS profiles receiver.";
    };

    receiverName = lib.mkOption {
      type = lib.types.str;
      default = defaultReceiverName;
      description = "TLS SNI / HTTP authority hostname for the private profiles receiver.";
    };

    healthPort = lib.mkOption {
      type = lib.types.port;
      default = 13133;
      description = "Loopback-only health_check extension port inside the host profiler.";
    };

    certFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/ssl/certs/machine.crt";
      description = "Path to the step-ca client certificate for mTLS authentication.";
    };

    keyFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/ssl/private/machine.key";
      description = "Path to the step-ca client private key for mTLS authentication.";
    };

    caFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/ssl/certs/step-ca-root.crt";
      description = "Path to the step-ca root CA certificate bundle.";
    };

    samplesPerSecond = lib.mkOption {
      type = lib.types.int;
      default = 19;
      description = "CPU eBPF sampling frequency in Hz.";
    };

    reporterInterval = lib.mkOption {
      type = lib.types.str;
      default = "15s";
      description = "Reporting interval for aggregated eBPF profile batches.";
    };

    memoryLimitMib = lib.mkOption {
      type = lib.types.int;
      default = 256;
      description = "Collector memory_limiter hard limit in MiB.";
    };

    memorySpikeLimitMib = lib.mkOption {
      type = lib.types.int;
      default = 64;
      description = "Collector memory_limiter spike allowance in MiB.";
    };

    goMemLimit = lib.mkOption {
      type = lib.types.str;
      default = "200MiB";
      description = "Go runtime GOMEMLIMIT soft ceiling for the profiler container.";
    };

    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = "512M";
      description = ''
        Memory ceiling for the profiler. It applies separately to
        otel-profiler.service (MemoryMax) and to the Podman container
        (--memory).
      '';
    };

    cpuQuota = lib.mkOption {
      type = lib.types.str;
      default = "25%";
      description = ''
        CPU cap as a whole percentage of one CPU, such as "25%". It applies
        separately to otel-profiler.service (CPUQuota) and to the Podman
        container (--cpu-quota).
      '';
    };

    environmentName = lib.mkOption {
      type = lib.types.str;
      default = "home";
      description = "Canonical deployment.environment.name resource attribute.";
    };

    hostRole = lib.mkOption {
      type = lib.types.str;
      default = "vm";
      description = "Canonical aether.host.role resource attribute.";
    };

    kptrRestrict = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Set kernel.kptr_restrict=1 so kernel stacks resolve symbol names (matches Talos nodes).";
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = profilerSettings;
      readOnly = true;
      description = "Rendered collector configuration attrset (exposed for offline evaluation checks).";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = !(cfg.enable && isLxc);
          message = "aether.otel-profiler cannot be enabled inside a shared-kernel Proxmox LXC; profile exclusively on the parent Proxmox hypervisor to avoid double-sampling.";
        }
      ];
    }

    (lib.mkIf cfg.enable {
      virtualisation.podman.enable = lib.mkDefault true;

      # Allow CAP_SYSLOG-holding profiler to read /proc/kallsyms without exposing
      # kernel addresses to unprivileged users (identical to Talos talos_cluster.tf).
      # Priority 900 beats nixpkgs's mkDefault (1000) without blocking explicit host overrides (100).
      boot.kernel.sysctl."kernel.kptr_restrict" = lib.mkIf cfg.kptrRestrict (lib.mkOverride 900 1);

      environment.etc."otel-profiler/config.yaml".source = configFile;

      # Native Podman systemd unit (works across all 7 NixOS KVM VMs including
      # nix-builder and management-stack, which do not import quadlet-nix).
      systemd.services.otel-profiler = {
        description = "Aether Host eBPF Continuous CPU Profiler";
        wantedBy = [ "multi-user.target" ];
        after =
          [ "network-online.target" ]
          ++ lib.optional config.services.cloud-init.enable "cloud-init-hostname.service"
          ++ lib.optional hasStepCaCert "step-ca-bootstrap.service";
        wants = [ "network-online.target" ];

        unitConfig = {
          # Skip cleanly on base images or unbootstrapped hosts lacking mTLS material.
          ConditionPathExists = [
            cfg.caFile
            cfg.certFile
            cfg.keyFile
          ];
        };

        serviceConfig = {
          Type = "simple";
          Restart = "on-failure";
          RestartSec = "15s";
          MemoryMax = cfg.memoryMax;
          CPUQuota = cfg.cpuQuota;
          ExecStartPre = "-${podman} rm -f otel-profiler";
          ExecStart = lib.concatStringsSep " " (
            [
              podman
              "run"
              "--rm"
              "--replace"
              "--name=otel-profiler"
              "--pid=host"
              "--network=host"
              "--read-only"
              "--security-opt=no-new-privileges:true"
              "--cap-drop=ALL"
              # Podman can place the container outside the service cgroup, so
              # the container needs its own limits. --cpu-quota is in
              # microseconds per 100000 us period: 1% is 1000.
              "--memory=${cfg.memoryMax}"
              "--cpu-quota=${toString (lib.toInt (lib.removeSuffix "%" cfg.cpuQuota) * 1000)}"
            ]
            ++ (map (cap: "--cap-add=${cap}") requiredCapabilities)
            ++ [
              "--add-host=${cfg.receiverName}:${cfg.receiverHost}"
              "-e" "GOMEMLIMIT=${cfg.goMemLimit}"
              "-v" "/sys/kernel/tracing:/sys/kernel/tracing:ro"
              "-v" "${configFile}:/etc/otel-profiler/config/config.yaml:ro"
              "-v" "${cfg.caFile}:/etc/otel-profiler/ca/step-ca-root.crt:ro"
              "-v" "${cfg.certFile}:/etc/otel-profiler/tls/machine.crt:ro"
              "-v" "${cfg.keyFile}:/etc/otel-profiler/tls/machine.key:ro"
              cfg.image
              "--config=/etc/otel-profiler/config/config.yaml"
              "--feature-gates=+service.profilesSupport"
            ]
          );
          ExecStop = "-${podman} stop -t 15 otel-profiler";
          ExecStopPost = "-${podman} rm -f otel-profiler";
        };
      };
    })

    (lib.optionalAttrs hasStepCaOption {
      aether.step-ca-cert.onRenew = lib.mkIf (cfg.enable && hasStepCaCert) [ "otel-profiler.service" ];
    })
  ];
}
