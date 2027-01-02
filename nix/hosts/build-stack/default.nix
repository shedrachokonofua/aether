# Always-on NixOS 26.11 Build VM (VM 1048, 10.0.2.18) on neo.
# Replaces nix-builder (VM 1033, 10.0.2.12) side-by-side during Workstream A/B/C
# cutover. No nix-builder-idle-shutdown timer: builds and Dagger caches
# stay warm around the clock while lower Proxmox cpuunits (512 < talos-neo declared 1024)
# and systemd CPUWeight/IOWeight/MemoryMax protect Talos etcd and GPU workloads.
{ config, facts, lib, ... }:

let
  budget = config.aether.buildStack.diskBudget;
  giB = n: n * 1024 * 1024 * 1024;
in
{
  imports = [
    ../../modules/vm-hardware.nix
    ../../modules/vm-common.nix
    ../../modules/base.nix
    ../../modules/step-ca-cert.nix
    ../../modules/openbao-agent.nix
    ../nix-builder/metatron-sbomnix.nix
    ./build-daemons.nix
  ];

  networking.hostName = facts.vm.build_stack.name;

  # VLAN 2 has no IPv6 route (only fe80::). Disabling IPv6 avoids futile AAAA
  # timeouts against cache.nixos.org (see docs/todos.md:373; the 2026-12-05
  # TLS alert itself coincided with the VM 1045 DNS VIP clash).
  networking.enableIPv6 = false;

  # Installed at 25.11; runs NixOS 26.11 via nixos.lib.nixosSystem in flake.nix.
  system.stateVersion = "25.11";

  # Preserve binfmt_misc emulation for aarch64-linux OCI vantage (`morpheus`) builds.
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  # Return freed blocks to Proxmox thin pool (paired with discard="on" in Tofu).
  # build-stack churns hundreds of GiB of Docker/CI/cargo data daily on a thin
  # pool shared with talos-neo's etcd NVMe; weekly TRIM leaves deleted blocks
  # allocated (99.94% thin allocation) and raises NVMe write amplification.
  services.fstrim = {
    enable = true;
    # Run after the 00:02-00:28 UTC cargo/CI cache cleanups so freed blocks
    # return to pve-data-tpool promptly instead of waiting for Monday.
    interval = "01:30";
  };

  systemd.timers.fstrim.timerConfig.RandomizedDelaySec = "15m";

  # Skip ext4 atime metadata writes across heavy Nix/Cargo/Docker reads.
  fileSystems."/".options = lib.mkAfter [ "noatime" ];

  # Each container teardown syncs the whole shared ext4 filesystem, so every job
  # waits for all dirty data. Cap it in bytes (256 MiB / 1 GiB) instead of the
  # default 10% / 20% of RAM.
  boot.kernel.sysctl = {
    "vm.dirty_background_bytes" = 268435456;
    "vm.dirty_bytes" = 1073741824;
  };

  # 50% zramSwap cushions bursty Rust/Nix link spikes on 24 GiB RAM.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  nix = {
    settings = {
      max-jobs = 8;
      cores = 0;
      auto-optimise-store = true;
      # Tunable Nix store GC bounds (integer bytes; default 80 GiB / 140 GiB).
      min-free = giB budget.nixMinFreeGiB;
      max-free = giB budget.nixMaxFreeGiB;
      connect-timeout = 10;
      stalled-download-timeout = 60;
      fallback = true;
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
    };
  };

  systemd.services.nix-daemon.serviceConfig = {
    Slice = "aether-build.slice";
    CPUWeight = 25;
    IOWeight = 25;
  };

  systemd.services.metatron-sbomnix.serviceConfig = {
    Slice = "aether-build.slice";
  };

  aether.step-ca-cert = {
    enable = true;
    onRenew = [ "vault-agent.service" ];
  };

  aether.openbao-agent = {
    enable = true;
    authRole = "build-stack";
    templates."build-stack-metrics-reader-clickhouse.pw" = {
      contents = ''{{ with secret "kv/data/aether/hosts/build-stack/metrics-reader" }}{{ .Data.data.clickhouse_password }}{{ end }}'';
      perms = "0400";
      user = "build-mr";
      group = "build-mr";
      noNewline = true;
      restartServices = [ "build-budget-controller.service" ];
    };
  };

  aether.metatron-sbomnix = {
    enable = true;
    secretPath = "kv/data/aether/hosts/build-stack/sbomnix";
  };

  aether.buildStack = {
    enable = true;
    dagger.mrPilot.enable = true;
    # Preserve live !433 lane/cargo/slice tuning (system-7-link) so enabling the
    # dry-run controller does not regress neo CPU/etcd pressure protections.
    lanes = {
      lightConcurrency = 6;
      mediumConcurrency = 6;
      # Adaptive ceiling: controller starts at failSafeHeavy = 2, steps 2 -> 3 -> 4
      # (+1 per 60s calm when saturated and disk full PSI <= 20%). Two bad samples
      # in a row (neo CPU PSI > 35% or etcd fsync p99 > 40ms) lower it by 1 per new
      # sample. Low memory (< 6 GiB) or disk (< 80 GiB) drops it 4 -> 2 -> 1 at once.
      heavyConcurrency = 4;
      protectedConcurrency = 2;
      protectedRequestConcurrency = 2;
      cargoBuildJobs = 8;
    };
    slice = {
      cpuWeight = 20;
      ioWeight = 20;
      # VM MemTotal is 23.46 GiB. Live slice hit MemoryHigh=18G 1.67M times
      # (376M workingset_refault_file pages). Non-build OS RSS is ~0.44 GiB
      # (system.slice peak 0.75 GiB + machine.slice peak 0.35 GiB = 1.11 GiB),
      # and zram0 peak backing RAM was 3.36 GiB under heavy swap. 20G / 22016M
      # (21.5 GiB, integer MiB for systemd) cuts page-cache churn while keeping
      # ~1.96 GiB strictly outside the build slice for OS daemons and zram.
      memoryHigh = "20G";
      memoryMax = "22016M";
    };
    adaptiveBudget = {
      enable = true;
      dryRun = false;
      # Empirical talos-neo etcd WAL fsync p99 (n=485 ticks, excl. fstrim):
      # p50=20.5ms, p75=28.9ms, p90=38.0ms, p95=50.2ms (avg 22.7ms at 3 heavy
      # vs 22.9ms at 6 heavy). The 25ms default sits on the idle noise floor
      # (42.3% false-positive ticks); 40ms catches the top ~8% tail spikes
      # while staying 2.5x below etcd's 100ms warning.
      etcdFsyncP99MaxMs = 40.0;
      metrics = {
        clickhouseUrl = "http://10.0.2.3:8123";
        clickhouseUser = "build_stack_metrics_reader";
        clickhousePasswordFile = "/run/secrets/build-stack-metrics-reader-clickhouse.pw";
        timeoutMs = 8000;
      };
    };
  };
}
