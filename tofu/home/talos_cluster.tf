# =============================================================================
# Talos Kubernetes Cluster
# =============================================================================
# 3-node control plane with additional worker-only nodes
# Cilium CNI with L2 announcements for LoadBalancer VIP
#
# Architecture:
#   - talos-trinity (10.0.3.16) - Control plane + Worker
#   - talos-neo     (10.0.3.17) - Control plane + Worker + GPU (RTX Pro 6000)
#   - talos-niobe   (10.0.3.18) - Control plane + Worker
#   - talos-smith   (10.0.3.22) - Worker + GPU (GTX 1660 Super)
#   - talos-mouse   (10.0.3.25) - ARM Worker (Raspberry Pi 4)
#   - talos-dozer   (10.0.3.24) - ARM Worker (Raspberry Pi 5)
#   - talos-tank    (10.0.3.23) - ARM Worker (Raspberry Pi 5)
#   - talos-sparks  (10.0.3.26) - ARM Worker (Raspberry Pi 4)
#   - API VIP       (10.0.3.20) - Talos native VIP for kubectl/API server
#   - Workload VIP  (10.0.3.19) - Cilium L2 announced LoadBalancer IP

variable "talos_ebpf_profiling_ready" {
  type        = bool
  default     = false
  description = "Enable cluster-wide kernel.kptr_restrict=1 across all Talos nodes for otelcol-ebpf-profiler once the central mTLS profiles receiver and privileged-reader review are complete. No per-node rollout."
}

locals {
  # Talos roles are explicit so worker-only nodes do not accidentally join etcd.
  talos_nodes = { for k, v in local.vm : k => v if startswith(k, "talos_") }
  talos_vm_nodes = {
    for k, v in local.talos_nodes : k => v
    if try(v.platform, "proxmox") == "proxmox"
  }
  talos_baremetal_nodes = {
    for k, v in local.talos_nodes : k => v
    if try(v.platform, "proxmox") == "baremetal"
  }
  talos_controlplane_nodes = {
    for k, v in local.talos_nodes : k => v
    if try(v.role, "controlplane") == "controlplane"
  }
  talos_worker_nodes = {
    for k, v in local.talos_nodes : k => v
    if try(v.role, "controlplane") == "worker"
  }

  # Cluster configuration
  talos_cluster_name    = "aether-k8s"
  talos_api_vip         = "10.0.3.20" # Talos native VIP for API server (kubectl)
  talos_workload_vip    = "10.0.3.19" # Cilium L2 VIP for workload traffic (Gateway)
  talos_vcluster_vip    = "10.0.3.21" # Cilium L2 VIP for Seven30 vcluster API
  talos_config_contract = "v1.12"
  # Upgrades go through `talosctl upgrade-k8s --to <version>` first (staged
  # control-plane/kubelet rollout); then this pin follows so applies don't
  # revert component images.
  kubernetes_version = "v1.38.0"

  # Cluster endpoint uses the API VIP for HA kubectl access
  talos_cluster_endpoint = "https://${local.talos_api_vip}:6443"

  # Keycloak OIDC configuration for kubectl access
  oidc_issuer_url = "https://auth.shdr.ch/realms/aether"
  oidc_client_id  = "kubernetes"

  # Kubernetes service account issuer (for workload identity / IRSA-style STS)
  k8s_serviceaccount_issuer = "https://oidc.k8s.home.shdr.ch"

  # Gateway API version (experimental channel; Cilium 1.20 requires >= v1.6.1).
  # The v1.6.1 bundle installs the safe-upgrades ValidatingAdmissionPolicy,
  # which rejects Gateway API CRDs older than v1.5.
  gateway_api_version = "v1.6.1"

  # The lldpd extension declares `configuration: true`; without this sibling
  # document Talos waits for ext-lldpd until boot times out and reboots.
  talos_lldpd_extension_service_config = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "ExtensionServiceConfig"
    name       = "lldpd"
    configFiles = [{
      mountPath = "/usr/local/etc/lldpd/lldpd.conf"
      content   = "configure lldp portidsubtype ifname\n"
    }]
  })

  # Stream every node's kernel log (kmsg) off-node to the monitoring-stack
  # collector. Talos keeps no kernel log across reboots, so this is the only
  # record of the lead-up to a guest crash; shipping off-node means lines sent
  # before a panic survive it. KmsgLogConfig applies to a running node.
  talos_kmsg_log_config = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "KmsgLogConfig"
    name       = "monitoring-stack"
    url        = "tcp://${local.vm.monitoring_stack.ip}:${local.vm.monitoring_stack.ports.talos_kmsg}/"
  })

  # Keep the 4GB Raspberry Pi worker pool from being packed to the edge. These
  # values reduce pod-request allocatable memory to roughly 2.4-2.6Gi per node,
  # which is about 75% of the current ARM node allocatable capacity.
  talos_arm_kubelet_extra_config = {
    systemReserved = {
      cpu                 = "100m"
      memory              = "1Gi"
      "ephemeral-storage" = "1Gi"
      pid                 = "100"
    }
    evictionHard = {
      "memory.available"   = "256Mi"
      "nodefs.available"   = "10%"
      "nodefs.inodesFree"  = "5%"
      "imagefs.available"  = "15%"
      "imagefs.inodesFree" = "5%"
    }
  }
}

# =============================================================================
# Talos Machine Secrets
# =============================================================================

resource "talos_machine_secrets" "this" {}

# =============================================================================
# Talos Machine Configuration
# =============================================================================

data "talos_machine_configuration" "controlplane" {
  for_each = local.talos_controlplane_nodes

  cluster_name       = local.talos_cluster_name
  cluster_endpoint   = local.talos_cluster_endpoint
  talos_version      = local.talos_config_contract
  kubernetes_version = local.kubernetes_version
  machine_type       = "controlplane"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
}

data "talos_machine_configuration" "worker" {
  for_each = local.talos_worker_nodes

  cluster_name       = local.talos_cluster_name
  cluster_endpoint   = local.talos_cluster_endpoint
  talos_version      = local.talos_config_contract
  kubernetes_version = local.kubernetes_version
  machine_type       = "worker"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
}

data "talos_client_configuration" "this" {
  cluster_name         = local.talos_cluster_name
  client_configuration = talos_machine_secrets.this.client_configuration
  endpoints            = [for node in local.talos_controlplane_nodes : node.ip]
  nodes                = [for node in local.talos_nodes : node.ip]
}

# =============================================================================
# Proxmox VM Configuration
# =============================================================================

resource "proxmox_virtual_environment_vm" "talos" {
  for_each = local.talos_vm_nodes

  vm_id       = each.value.id
  name        = each.value.name
  node_name   = each.value.node
  description = "Talos Kubernetes Node - ${local.talos_cluster_name}"
  tags        = ["kubernetes", "talos"]
  started     = true

  # Default true matches bpg/proxmox; nodes opt out in config/vm.yml when
  # restart-requiring changes must wait for a manual restart or fail apply.
  reboot_after_update = try(each.value.reboot_after_update, true)

  # PVE "Shutdown timeout": at host shutdown, wait 90s for the guest then
  # force-stop. Without it, a dead qga channel wedges the whole host shutdown
  # queue indefinitely — 2026-08-16 host-niobe reboot hung on guest-ping
  # retries until talos-niobe was stopped by hand. Talos tolerates hard stop.
  startup {
    down_delay = 90
  }

  # GPU nodes require q35 + OVMF for PCIe passthrough
  machine = try(each.value.gpu, false) ? "q35" : null
  bios    = try(each.value.gpu, false) ? "ovmf" : "seabios"

  cpu {
    cores = each.value.cores
    type  = "host"
    units = try(each.value.cpu_units, null)
  }

  memory {
    dedicated = each.value.memory
  }

  network_device {
    bridge  = "vmbr0"
    vlan_id = 3
  }

  # backup=false: the system disk holds Talos EPHEMERAL (etcd, containerd,
  # images). A live vzdump of it stalls etcd fsyncs via copy-before-write
  # (2026-07-31 outage: 108 GiB dirty -> 47 min backup -> etcd timeouts ->
  # multi-node NotReady). A node-image restore is never the correct recovery
  # path for these nodes anyway; cluster state is protected by the daily
  # talosctl etcd snapshot on backup-stack (02:20).
  #
  # aio: QEMU's io_uring backend leaks host kernel memory (unfreed iovec
  # arrays) on vectored reads through host block devices; verified on
  # 6.17.4-2-pve and 6.17.13-21-pve, while native AIO does not leak. A read
  # storm on talos-trinity's root disk leaked ~20 GiB and the host OOM-killed
  # the VM (2026-09-21). Nodes opt in via local_disk_aio in config/vm.yml so
  # the VM-restarting change rolls out one control-plane node at a time; flip
  # the default once every node is migrated. Only ceph-vm-disks uses librbd
  # (krbd 0), which bypasses host io_uring; every other datastore is host-local.
  disk {
    datastore_id = try(each.value.disk_datastore, "ceph-vm-disks")
    size         = each.value.disk_gb
    interface    = "virtio0"
    iothread     = true
    aio          = try(each.value.disk_datastore, "ceph-vm-disks") != "ceph-vm-disks" ? try(each.value.local_disk_aio, "io_uring") : "io_uring"
    discard      = "on"
    file_format  = "raw"
    backup       = false
  }

  # Optional dedicated local-NVMe disk for etcd dataDir (per-node).
  # New CI nodes should keep etcd on the local Talos root disk instead; this
  # remains only for existing/manual rollback compatibility.
  dynamic "disk" {
    for_each = try(each.value.etcd_disk_gb, null) != null ? [1] : []
    content {
      datastore_id = try(each.value.etcd_disk_datastore, "local-lvm")
      size         = each.value.etcd_disk_gb
      interface    = "virtio1"
      iothread     = true
      aio          = try(each.value.etcd_disk_datastore, "local-lvm") != "ceph-vm-disks" ? try(each.value.local_disk_aio, "io_uring") : "io_uring"
      discard      = "on"
      file_format  = "raw"
    }
  }

  # Legacy etcd disk kept attached during migration back to root-disk etcd.
  # Talos does not mount this disk; it remains only to avoid mutating/deleting
  # the previous virtio1 etcd volume in the same operation that changes root.
  dynamic "disk" {
    for_each = try(each.value.legacy_etcd_disk_gb, null) != null ? [1] : []
    content {
      datastore_id = try(each.value.legacy_etcd_disk_datastore, try(each.value.etcd_disk_datastore, "local-lvm"))
      size         = each.value.legacy_etcd_disk_gb
      interface    = "virtio1"
      iothread     = true
      aio          = try(each.value.legacy_etcd_disk_datastore, try(each.value.etcd_disk_datastore, "local-lvm")) != "ceph-vm-disks" ? try(each.value.local_disk_aio, "io_uring") : "io_uring"
      discard      = "on"
      file_format  = "raw"
    }
  }

  # Optional GPU model/state storage disk (neo-only). Mounted on the node at
  # /var/mnt/gpu-storage and exposed to k8s via a static local PV so ComfyUI
  # and llama-swap can co-locate their large weights with the GPU instead of
  # paying Ceph RBD round-trip latency on every model load.
  dynamic "disk" {
    for_each = try(each.value.gpu_storage_disk_gb, null) != null ? [1] : []
    content {
      datastore_id = "local-lvm"
      size         = each.value.gpu_storage_disk_gb
      interface    = "virtio2"
      iothread     = true
      aio          = try(each.value.local_disk_aio, "io_uring")
      discard      = "on"
      file_format  = "raw"
    }
  }

  # Optional CI disk. Mounted on the node at /var/mnt/ci and consumed by GitLab
  # Runner hostPath mounts for build/cache/container scratch. Uses virtio3
  # deliberately so it cannot collide with legacy virtio1 etcd disks or neo's
  # virtio2 GPU storage during rolling migration. Talos device names are
  # compacted by the guest, so a virtio3 disk appears after the attached lower
  # numbered virtio disks: /dev/vdb with root+CI only, /dev/vdc with a legacy
  # etcd disk or GPU storage disk, and /dev/vdd when both are present.
  dynamic "disk" {
    for_each = try(each.value.ci_disk_gb, null) != null ? [1] : []
    content {
      datastore_id = try(each.value.ci_disk_datastore, try(each.value.disk_datastore, "local-lvm"))
      size         = each.value.ci_disk_gb
      interface    = "virtio3"
      iothread     = true
      aio          = try(each.value.ci_disk_datastore, try(each.value.disk_datastore, "local-lvm")) != "ceph-vm-disks" ? try(each.value.local_disk_aio, "io_uring") : "io_uring"
      discard      = "on"
      file_format  = "raw"
    }
  }

  dynamic "hostpci" {
    for_each = try(each.value.gpu, false) ? [1] : []
    content {
      device   = "hostpci0"
      id       = each.value.gpu_hostpci_id
      xvga     = try(each.value.gpu_xvga, true)
      pcie     = try(each.value.gpu_pcie, true)
      rom_file = try(each.value.gpu_rom_file, null)
    }
  }

  # VM serial port for serial_console nodes; the kernel console is on ttyS0 and
  # ansible role vm_serial_console records the socket to the host journal.
  dynamic "serial_device" {
    for_each = try(each.value.serial_console, false) ? [1] : []
    content {
      device = "socket"
    }
  }

  dynamic "efi_disk" {
    for_each = try(each.value.gpu, false) ? [1] : []
    content {
      datastore_id      = "local-lvm"
      file_format       = "raw"
      type              = "4m"
      pre_enrolled_keys = false
    }
  }

  cdrom {
    file_id   = proxmox_virtual_environment_download_file.talos_iso["${each.value.node}/${try(each.value.gpu, false) ? "nvidia" : "base"}"].id
    interface = "ide2"
  }

  boot_order = ["virtio0", "ide2"]

  operating_system {
    type = "l26"
  }

  agent {
    enabled = true
    timeout = "180s"
  }

  lifecycle {
    ignore_changes = [disk[0].file_id]
  }
}

# =============================================================================
# Cluster Bootstrap
# =============================================================================

resource "talos_machine_configuration_apply" "this" {
  for_each = local.talos_nodes

  depends_on = [proxmox_virtual_environment_vm.talos]

  client_configuration = talos_machine_secrets.this.client_configuration
  # Strip the HostnameConfig sibling doc that the data source emits by
  # default (auto: stable). It conflicts with our static network.hostname
  # below, and the talos provider's strategic merge can't remove fields,
  # only add them. Leaves the rest of the baseline untouched.
  machine_configuration_input = join("\n---\n", [
    trimspace(replace(
      try(
        data.talos_machine_configuration.controlplane[each.key].machine_configuration,
        data.talos_machine_configuration.worker[each.key].machine_configuration,
      ),
      "/\n---\napiVersion: v1alpha1\nkind: HostnameConfig\nauto: stable\\s*\n*/",
      "\n"
    )),
    local.talos_lldpd_extension_service_config,
    local.talos_kmsg_log_config,
  ])
  endpoint = try(each.value.bootstrap_ip, each.value.ip)
  node     = try(each.value.bootstrap_ip, each.value.ip)

  config_patches = concat(
    [
      contains(keys(local.talos_controlplane_nodes), each.key) ? yamlencode({
        cluster = {
          allowSchedulingOnControlPlanes = true
          network                        = { cni = { name = "none" } }
          proxy                          = { disabled = true }
          apiServer = {
            extraArgs = {
              "oidc-issuer-url"          = local.oidc_issuer_url
              "oidc-client-id"           = local.oidc_client_id
              "oidc-username-claim"      = "preferred_username"
              "oidc-groups-claim"        = "groups"
              "service-account-issuer"   = local.k8s_serviceaccount_issuer
              "service-account-jwks-uri" = "${local.k8s_serviceaccount_issuer}/openid/v1/jwks"
              # Enables IRSA-style flows: lets external verifiers (RGW STS)
              # fetch /.well-known/openid-configuration + /openid/v1/jwks
              # without an Authorization header. RBAC still gates everything
              # else; the `oidc-discovery-public` ClusterRoleBinding scopes
              # what unauthenticated callers can actually read.
              "anonymous-auth" = "true"
              # Periodically send HTTP/2 GOAWAY frames (~0.1% of requests) so
              # long-lived watches/clients rebalance across all three control-plane
              # apiservers after any node restart instead of concentrating 90% of
              # cluster API traffic and GC pressure on a single apiserver.
              "goaway-chance" = "0.001"
            }
            # Live heap is 1.2-3 GB, but Go's default GC target (2x live)
            # let the busy API servers sit at 7-10 GB RSS for the 30 days to
            # 2026-10-15. A 5 GiB target was too low: both trinity (5.06 GiB)
            # and neo (4.93 GiB) hit the Go GC limiter wall and trinity burned
            # 7-10.8 cores in GC thrash. 7 GiB, paired with goaway-chance=0.001,
            # stayed out of thrash.
            # Do not set env.GOMEMLIMIT here. Talos derives GOMEMLIMIT from the
            # memory limit (95%, about 7.6 GiB) and appends it, so a repo entry
            # would duplicate it. A pod with a full memory limit is not a target
            # of the default Talos kill rule.
            resources = {
              requests = {
                cpu    = "200m"
                memory = "3Gi"
              }
              limits = { memory = "8Gi" }
            }
          }
          etcd = {
            extraArgs = {
              # Bind loopback + this node's static VLAN 3 IP (never the shared
              # API VIP) so otel-cluster can scrape per-member etcd /metrics
              # (WAL fsync, backend commit, Raft leader changes, MVCC size).
              # Port 2381 serves /metrics and /health only; client RPC stays
              # mTLS-only on :2379.
              "listen-metrics-urls" = "http://127.0.0.1:2381,http://${each.value.ip}:2381"
            }
          }
        }
        }) : yamlencode({
        cluster = {
          network = { cni = { name = "none" } }
          proxy   = { disabled = true }
        }
      }),
      yamlencode({
        machine = merge(
          {
            install = {
              disk = try(each.value.install_disk, "/dev/vda")
              image = try(
                each.value.install_image,
                try(each.value.hardware, "") == "rpi" ? "factory.talos.dev/metal-installer/${try(each.value.model, "") == "raspberry-pi-5" ? local.talos_rpi5_schematic : local.talos_rpi_schematic}:${try(each.value.model, "") == "raspberry-pi-5" ? local.talos_rpi5_version : local.talos_rpi_version}" : try(each.value.gpu, false) ? "factory.talos.dev/metal-installer/${try(each.value.serial_console, false) ? local.talos_nvidia_serial_schematic : try(each.value.gpu_input, false) ? local.talos_nvidia_schematic : local.talos_nvidia_base_schematic}:${local.talos_version}" : "factory.talos.dev/metal-installer/${local.talos_schematic}:${local.talos_version}"
              )
            }
            # Pin a stable, human-readable hostname instead of Talos's default
            # machine-id-derived name (talos-4d9-xcj etc.). Required setup:
            #   1) features.stableHostname = false  (don't auto-generate one)
            #   2) Manually strip the existing HostnameConfig sibling doc that
            #      was already materialized at bootstrap (one-time, via
            #      talosctl apply-config — see runbook). Step 1 alone doesn't
            #      remove the persisted sibling doc.
            #   3) Set network.hostname here (the legacy v1alpha1 way).
            features = {
              stableHostname = false
            }
            network = {
              hostname = each.value.name
              interfaces = [
                merge(
                  {
                    interface = try(each.value.network_interface, "ens18")
                    addresses = ["${each.value.ip}/24"]
                    routes    = [{ network = "0.0.0.0/0", gateway = each.value.gateway }]
                  },
                  contains(keys(local.talos_controlplane_nodes), each.key) ? {
                    vip = { ip = local.talos_api_vip }
                  } : {}
                )
              ]
              nameservers = try(each.value.nameservers, ["10.0.0.1"])
            }
            time = { servers = ["time.cloudflare.com"] }
            # Stream Talos system service & controller logs (controller-runtime /
            # OOMController, etcd, kubelet, containerd, cri, machined, apid) off-node
            # as json_lines over TCP to monitoring-stack; Talos only keeps an
            # in-memory ring buffer that is lost on reboot.
            logging = {
              destinations = [{
                endpoint = "tcp://${local.vm.monitoring_stack.ip}:${local.vm.monitoring_stack.ports.talos_service}/"
                format   = "json_lines"
              }]
            }
            sysctls = merge({
              "net.core.bpf_jit_enable"         = "1"
              "net.ipv4.conf.all.forwarding"    = "1"
              "net.ipv6.conf.all.forwarding"    = "1"
              "net.ipv4.conf.all.rp_filter"     = "0"
              "net.ipv4.conf.default.rp_filter" = "0"
              }, try(each.value.gpu_input, false) || try(each.value.ci_disk_gb, null) != null ? {
              # User namespaces (>=100) are required by Steam/bubblewrap on GPU
              # nodes and by rootless BuildKit (`hostUsers: false` + rootlesskit)
              # on the 4 x86 CI nodes (`ci_disk_gb != null`). Talos disables them
              # by default; ARM nodes remain strictly at 0.
              "user.max_user_namespaces" = "15000"
              } : {}, try(each.value.gpu_input, false) ? {
              # FM26's BepInEx (Il2CppInterop InjectorHelpers) enumerates process
              # modules through Wine, which needs ptrace-mode access; Talos' Yama
              # default (2) makes it fail with "Access denied" and the FM bridge
              # never loads. 1 = parent/descendant only (Oct 2026 node reboot).
              "kernel.yama.ptrace_scope" = "1"
              } : {}, var.talos_ebpf_profiling_ready ? {
              # Cluster-wide eBPF continuous CPU profiling (otel-profiles.md):
              # Talos defaults kernel.kptr_restrict to 2, which hides /proc/kallsyms
              # even from CAP_SYSLOG readers and blocks otelcol-ebpf-profiler startup.
              # Setting 1 gates /proc/kallsyms on CAP_SYSLOG in the initial user
              # namespace (affecting all qualifying privileged readers on the node)
              # while leaving perf_event_paranoid, unprivileged_bpf_disabled, Yama
              # and SELinux at Talos defaults. Roll back by removing the profiler
              # DaemonSet in k8s-platform first, then setting this switch to false.
              "kernel.kptr_restrict" = "1"
            } : {})
          },
          try(each.value.pool, null) != null || try(each.value.hardware, null) != null ? {
            kubelet = merge(
              {
                extraArgs = {
                  "node-labels" = join(",", compact([
                    try(each.value.pool, null) != null ? "aether.sh/node-pool=${each.value.pool}" : "",
                    try(each.value.hardware, null) != null ? "aether.sh/hardware=${each.value.hardware}" : "",
                    try(each.value.model, null) != null ? "aether.sh/hardware-model=${each.value.model}" : "",
                  ]))
                }
              },
              try(each.value.pool, "") == "arm" ? {
                extraConfig = local.talos_arm_kubelet_extra_config
              } : {}
            )
          } : {}
        )
      }),
    ],

    # extraKernelArgs for nodes that declare them (data-driven via config/vm.yml).
    # talos-smith pins `tsc=reliable`: as the busiest host its TSC watchdog
    # false-trips on CPU-busy boots and demotes the invariant Zen2 TSC, falling
    # to non-vDSO acpi_pm — every guest clock_gettime then becomes a port-0x608
    # PIO vmexit (~300k/s, ~60% of KVM exits on smith). Strategic-merges into the
    # base machine.install above; takes effect on `talosctl upgrade` (boot rewrite).
    try(each.value.extra_kernel_args, null) != null ? [yamlencode({
      machine = {
        install = {
          extraKernelArgs = each.value.extra_kernel_args
        }
      }
    })] : [],
    # CI disk: partition and mount at /var/mnt/ci. Linux compacts virtio names
    # by enumeration order, so virtio3's guest device depends on the lower
    # numbered disks attached to the VM.
    try(each.value.ci_disk_gb, null) != null ? [yamlencode({
      machine = {
        disks = [{
          device = (
            try(each.value.gpu_storage_disk_gb, null) != null && try(each.value.legacy_etcd_disk_gb, null) != null ? "/dev/vdd" :
            try(each.value.gpu_storage_disk_gb, null) != null || try(each.value.legacy_etcd_disk_gb, null) != null ? "/dev/vdc" :
            "/dev/vdb"
          )
          partitions = [{
            mountpoint = "/var/mnt/ci"
          }]
        }]
      }
    })] : [],

    # Kubelet pod-slot ceiling override (data-driven via config/vm.yml).
    # kubelet extraConfig; Talos applies it with a kubelet restart, no reboot.
    try(each.value.kubelet_max_pods, null) != null ? [yamlencode({
      machine = {
        kubelet = {
          extraConfig = {
            maxPods = each.value.kubelet_max_pods
          }
        }
      }
    })] : [],

    # Memory eviction floor override (data-driven via config/vm.yml). Setting
    # evictionHard replaces the kubelet's defaults, so the other signals are
    # restated at their default values. kubelet extraConfig; Talos applies it
    # with a kubelet restart, no reboot.
    try(each.value.kubelet_eviction_memory_available, null) != null ? [yamlencode({
      machine = {
        kubelet = {
          extraConfig = {
            evictionHard = {
              "memory.available"   = each.value.kubelet_eviction_memory_available
              "nodefs.available"   = "10%"
              "nodefs.inodesFree"  = "5%"
              "imagefs.available"  = "15%"
              "imagefs.inodesFree" = "5%"
            }
          }
        }
      }
    })] : [],

    # Second Kata handler, `kata-reclaim` (data-driven via kata_reclaim in
    # config/vm.yml): the extension's cloud-hypervisor configuration with guest
    # memory reclaim on (tofu/home/kata/configuration-reclaim.toml). The
    # extension's own file is read-only, so the copy lives under /var and a CRI
    # fragment registers a handler that points at it. Talos regenerates the CRI
    # configuration and restarts CRI without a reboot, but writes a /var file
    # only at boot: on a running node the file appears after its next reboot.
    # (An EtcFileConfig document would be written at once; talos provider
    # 0.11.0 does not know that kind.)
    #
    # Third Kata handler, `kata-swarm` (kata_swarm in config/vm.yml, requires
    # kata_reclaim): one fixed-size VM sized from the pod's aggregate resources
    # and shared by many unlimited containers (tofu/home/kata/
    # configuration-swarm.toml says why). Talos merges only
    # 20-customization.part into the CRI config (a 21-*.part was ignored on
    # smith, 2026-12-19), so both handlers share that fragment.
    try(each.value.kata_reclaim, false) ? [yamlencode({
      machine = {
        files = concat([
          {
            path        = "/var/lib/kata-reclaim/configuration.toml"
            op          = "create"
            permissions = 420 # 0644
            content     = file("${path.module}/kata/configuration-reclaim.toml")
          },
          {
            path = "/etc/cri/conf.d/20-customization.part"
            op   = "create"
            content = join("", [
              # containerd 2.3.6 stats collection, slower than its defaults (10 s
              # and 1 s). Two settings share one name but not one type.
              # images: whole seconds. Every pass stats each file in the writable
              # layer of every running container (3.48 cores on the five x86
              # nodes, 2026-12-30). Per-container writable-layer usage, and
              # eviction on its limit, lag by up to about this period.
              # runtime: a duration string. It feeds only the instantaneous CPU
              # rate, not the cumulative counters.
              <<-EOT
              [plugins."io.containerd.cri.v1.images"]
                stats_collect_period = 120
              [plugins."io.containerd.cri.v1.runtime"]
                stats_collect_period = "10s"
            EOT
              , <<-EOT
              [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata-reclaim]
                runtime_type = "io.containerd.kata.v2"
                privileged_without_host_devices = true
                pod_annotations = ["io.katacontainers.*"]
              [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata-reclaim.options]
                ConfigPath = "/var/lib/kata-reclaim/configuration.toml"
            EOT
              , try(each.value.kata_swarm, false) ? <<-EOT
              [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata-swarm]
                runtime_type = "io.containerd.kata.v2"
                privileged_without_host_devices = true
                pod_annotations = ["io.katacontainers.*"]
              [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata-swarm.options]
                ConfigPath = "/var/lib/kata-swarm/configuration.toml"
            EOT
            : ""])
          },
          ], try(each.value.kata_swarm, false) ? [
          {
            path        = "/var/lib/kata-swarm/configuration.toml"
            op          = "create"
            permissions = 420 # 0644
            content     = file("${path.module}/kata/configuration-swarm.toml")
          },
        ] : [])
      }
    })] : [],

    # GPU-storage disk: partition and mount at /var/mnt/gpu-storage. virtio2 is
    # /dev/vdc while the legacy virtio1 etcd disk exists, otherwise /dev/vdb.
    try(each.value.gpu_storage_disk_gb, null) != null ? [yamlencode({
      machine = {
        disks = [{
          device = try(each.value.legacy_etcd_disk_gb, null) != null ? "/dev/vdc" : "/dev/vdb"
          partitions = [{
            mountpoint = "/var/mnt/gpu-storage"
          }]
        }]
      }
    })] : [],

    # Recursively bind-mount /var/mnt into kubelet's namespace so submounts
    # like /var/mnt/ci and /var/mnt/gpu-storage are visible to hostPath
    # and static local-PV mounted Pods. `rbind` is critical; a non-recursive bind
    # only captures the top-level /var/mnt and misses submounts.
    try(each.value.ci_disk_gb, null) != null || try(each.value.gpu_storage_disk_gb, null) != null ? [yamlencode({
      machine = {
        kubelet = {
          extraMounts = [{
            destination = "/var/mnt"
            type        = "bind"
            source      = "/var/mnt"
            options     = ["rbind", "rshared", "rw"]
          }]
        }
      }
    })] : [],
    # Pi 5 silent ethernet wedge workaround. macb/RP1 driver in kernel 6.18.x
    # locks up under TSO/SG load — link stays "up" but no packets flow, only
    # power-cycle recovers. Ubuntu LP #2133877 + Cilium #43198. Disabling
    # tx-tcp-segmentation + tx-scatter-gather is the most-cited mitigation
    # until the netdev patch series lands in a released kernel.
    try(each.value.model, "") == "raspberry-pi-5" ? [yamlencode({
      apiVersion = "v1alpha1"
      kind       = "EthernetConfig"
      name       = "end0"
      features = {
        "tx-tcp-segmentation" = false
        "tx-scatter-gather"   = false
      }
    })] : [],

    # Dedicated etcd disk: partition /dev/vdb and mount it at /var/lib/etcd
    # so Talos's etcd service writes there transparently (etcd's data dir is
    # hardcoded to /var/lib/etcd, so we shadow that path with the new disk
    # rather than reconfiguring etcd). Talos formats on first boot; existing
    # /var/lib/etcd contents on EPHEMERAL are shadowed (the member is removed
    # via `talosctl etcd remove-member` before each rolling apply, and the
    # node rejoins as a fresh learner from peers).
    try(each.value.etcd_disk_gb, null) != null ? [yamlencode({
      machine = {
        disks = [{
          device = "/dev/vdb"
          partitions = [{
            mountpoint = "/var/lib/etcd"
          }]
        }]
      }
    })] : [],

    # NVIDIA kernel modules for GPU nodes. uinput is added only for gpu_input
    # nodes (running the Sunshine game-server): the siderolabs/uinput extension
    # ships uinput.ko and this loads it so /dev/uinput exists for virtual
    # keyboard/mouse/gamepad injection. Loaded on config apply (no reboot).
    try(each.value.gpu, false) ? [yamlencode({
      machine = {
        kernel = {
          modules = concat(
            [
              { name = "nvidia" },
              { name = "nvidia_uvm" },
              { name = "nvidia_drm" },
              { name = "nvidia_modeset" },
            ],
            try(each.value.gpu_input, false) ? [{ name = "uinput" }] : []
          )
        }
      }
    })] : [],

    # On the four CI nodes the repo emptyDir shares the image filesystem.
    # Default GC (85% used) starts at the 15% free eviction threshold.
    # On a 125.8 GiB filesystem, 70% leaves ~19 GiB before eviction
    # (one heavy build), and 60% leaves ~31 GiB (two) if reclaimable.
    # talos-neo has a larger system disk (384 GB) because images held by pods
    # fill much of it.
    try(each.value.ci_disk_gb, null) != null ? [yamlencode({
      machine = {
        kubelet = {
          extraConfig = {
            imageGCHighThresholdPercent = 70
            imageGCLowThresholdPercent  = 60
          }
        }
      }
    })] : [],
  )
}

resource "talos_machine_bootstrap" "this" {
  depends_on = [talos_machine_configuration_apply.this]

  client_configuration = talos_machine_secrets.this.client_configuration
  endpoint             = local.vm.talos_trinity.ip
  node                 = local.vm.talos_trinity.ip
}

data "talos_cluster_health" "this" {
  depends_on = [talos_machine_bootstrap.this]

  client_configuration   = talos_machine_secrets.this.client_configuration
  endpoints              = [for node in local.talos_controlplane_nodes : node.ip]
  control_plane_nodes    = [for node in local.talos_controlplane_nodes : node.ip]
  worker_nodes           = [for node in local.talos_worker_nodes : node.ip]
  skip_kubernetes_checks = true

  timeouts = { read = "10m" }
}

resource "talos_cluster_kubeconfig" "this" {
  depends_on = [data.talos_cluster_health.this]

  client_configuration = talos_machine_secrets.this.client_configuration
  endpoint             = local.vm.talos_trinity.ip
  node                 = local.vm.talos_trinity.ip
}

# =============================================================================
# Node labels on already-registered nodes
# =============================================================================
# Kubelet applies --node-labels only at first Node registration, so
# machine-config-only labels never reach existing nodes. An absent label satisfies
# NotIn, making such a constraint match everything.
resource "kubernetes_labels" "talos_node_hardware_model" {
  for_each = {
    for k, v in local.talos_nodes : k => v
    if try(v.model, null) != null
  }

  depends_on = [talos_cluster_kubeconfig.this]

  api_version = "v1"
  kind        = "Node"

  metadata {
    name = each.value.name
  }

  labels = {
    "aether.sh/hardware-model" = each.value.model
  }

  field_manager = "opentofu-aether-node-labels"
}

# Nodes that may run Kata (nested VM) pods; the kata RuntimeClass selects on
# this label. Proxmox VMs only (Pi schematics ship no kata); a node opts out
# with kata: false in config/vm.yml.
resource "kubernetes_labels" "talos_node_kata" {
  for_each = {
    for k, v in local.talos_vm_nodes : k => v
    if try(v.kata, true)
  }

  depends_on = [talos_cluster_kubeconfig.this]

  api_version = "v1"
  kind        = "Node"

  metadata {
    name = each.value.name
  }

  labels = {
    "aether.sh/kata" = "true"
  }

  field_manager = "opentofu-aether-node-labels"
}

# Nodes that carry the kata-reclaim handler (kata_reclaim: true in
# config/vm.yml); the kata-reclaim RuntimeClass selects on this label.
resource "kubernetes_labels" "talos_node_kata_reclaim" {
  for_each = {
    for k, v in local.talos_vm_nodes : k => v
    if try(v.kata_reclaim, false)
  }

  depends_on = [talos_cluster_kubeconfig.this, talos_machine_configuration_apply.this]

  api_version = "v1"
  kind        = "Node"

  metadata {
    name = each.value.name
  }

  labels = {
    "aether.sh/kata-reclaim" = "true"
  }

  field_manager = "opentofu-aether-node-labels-kata-reclaim"
}

# Nodes that carry the kata-swarm handler (kata_swarm: true in config/vm.yml);
# the kata-swarm RuntimeClass selects on this label.
resource "kubernetes_labels" "talos_node_kata_swarm" {
  for_each = {
    for k, v in local.talos_vm_nodes : k => v
    if try(v.kata_swarm, false)
  }

  depends_on = [talos_cluster_kubeconfig.this, talos_machine_configuration_apply.this]

  api_version = "v1"
  kind        = "Node"

  metadata {
    name = each.value.name
  }

  labels = {
    "aether.sh/kata-swarm" = "true"
  }

  field_manager = "opentofu-aether-node-labels-kata-swarm"
}

# Kubernetes workloads now live in their own standalone OpenTofu root stack at
# tofu/kubernetes/ (state key: kubernetes.tfstate), consuming core outputs via
# data.terraform_remote_state.core.
