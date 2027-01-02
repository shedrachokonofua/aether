# =============================================================================
# NVIDIA GPU Platform
# =============================================================================
# Device plugin (with time-slicing), dcgm-exporter, and RuntimeClass
# for Talos GPU nodes.

locals {
  nvidia_device_plugin_version = "v0.19.0"
  dcgm_exporter_version        = "4.8.1"
  nvidia_gpu_exporter_image    = "docker.io/utkuozdemir/nvidia_gpu_exporter:2.2.0"
  nvidia_gpu_exporter_port     = 9835

  # nodeSelector must NOT pin the Talos extension version label: the value
  # embeds driver+toolkit versions and changes on every Talos upgrade —
  # after neo's 1.12.1 -> 1.13.2 upgrade (2026-08-05) it left every GPU pod
  # Pending. Hostname is the stable identity; the DaemonSets that need
  # "any GPU node" use an Exists matchExpression on the extension label key.
  gpu_node_selector = {}
  gpu_neo_node_selector = merge(local.gpu_node_selector, {
    "kubernetes.io/hostname" = "talos-neo"
  })

  gpu_device_plugin_config_label = "nvidia.com/device-plugin.config"
  gpu_device_plugin_configs = {
    # Neo's Blackwell card has enough VRAM for broad opportunistic sharing.
    blackwell = 12
    # Smith's GTX 1660 Super is a 6GB Turing card. 3 slices so the game-server
    # Sunshine session can coexist with jellyfin transcode + immich-ml if they
    # reschedule onto smith. VRAM is tight at 6GB — fine for the actual library
    # (Football Manager + PS2/PS3 emulation), watch for OOM with heavier titles.
    turing = 3
  }
  gpu_node_device_plugin_configs = {
    talos-neo   = "blackwell"
    talos-smith = "turing"
  }
}

# =============================================================================
# RuntimeClass — nvidia
# =============================================================================
# Talos nvidia-container-toolkit extension registers the "nvidia" handler
# in containerd. Workloads requesting GPU resources reference this class.

resource "kubernetes_manifest" "nvidia_runtime_class" {
  manifest = {
    apiVersion = "node.k8s.io/v1"
    kind       = "RuntimeClass"
    metadata = {
      name = "nvidia"
    }
    handler = "nvidia"
  }
}

# =============================================================================
# NVIDIA Device Plugin
# =============================================================================
# Advertises nvidia.com/gpu resources. Time-slicing is selected per node by
# nvidia.com/device-plugin.config so smaller GPUs do not get overpacked.

resource "kubernetes_labels" "gpu_device_plugin_config" {
  for_each = local.gpu_node_device_plugin_configs

  api_version = "v1"
  kind        = "Node"

  metadata {
    name = each.key
  }

  labels = {
    (local.gpu_device_plugin_config_label) = each.value
  }
}

# Every container, including init, needs a memory limit before the pod cgroup
# has one. Talos kills pods without a limit first under memory pressure
# (docs/worklogs/talos-oom-sweeps-2026-08.md). Chart v0.19.0 applies
# .Values.resources only to nvidia-device-plugin-ctr, leaving
# nvidia-device-plugin-init and nvidia-device-plugin-sidecar with none.
# These memory-only Container defaults cover those containers. They also apply
# to any future gpu-system container without a memory limit.
resource "kubernetes_limit_range_v1" "gpu_system" {
  metadata {
    name      = "gpu-system-limits"
    namespace = module.namespace["gpu-system"].name
  }

  spec {
    limit {
      type = "Container"

      default = {
        memory = "256Mi"
      }

      default_request = {
        memory = "32Mi"
      }
    }
  }
}

resource "helm_release" "nvidia_device_plugin" {
  depends_on = [
    helm_release.cilium,
    kubernetes_labels.gpu_device_plugin_config,
    kubernetes_limit_range_v1.gpu_system,
    kubernetes_manifest.nvidia_runtime_class,
  ]

  name        = "nvidia-device-plugin"
  repository  = "https://nvidia.github.io/k8s-device-plugin"
  chart       = "nvidia-device-plugin"
  namespace   = module.namespace["gpu-system"].name
  version     = local.nvidia_device_plugin_version
  wait        = true
  timeout     = 300
  max_history = 5

  values = [yamlencode({
    config = {
      default = "blackwell"
      map = {
        for name, replicas in local.gpu_device_plugin_configs : name => yamlencode({
          version = "v1"
          sharing = {
            timeSlicing = {
              resources = [{
                name     = "nvidia.com/gpu"
                replicas = replicas
              }]
            }
          }
        })
      }
    }

    runtimeClassName = "nvidia"

    gfd = { enabled = false }
    nfd = { enabled = false }

    # Memory request and limit for nvidia-device-plugin-ctr, with no CPU limit.
    # Chart v0.19.0 ignores .Values.resources for init and sidecar, so
    # kubernetes_limit_range_v1.gpu_system covers those containers.
    resources = {
      requests = { memory = "96Mi" }
      limits   = { memory = "512Mi" }
    }

    affinity = {
      nodeAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = {
          nodeSelectorTerms = [{
            matchExpressions = [{
              key      = "extensions.talos.dev/nvidia-container-toolkit-lts"
              operator = "Exists"
            }]
          }]
        }
      }
    }
  })]
}

# =============================================================================
# Kyverno: disable the NVIDIA device-plugin XID health-check loop
# =============================================================================
# talos-smith's GPU is a GeForce GTX 1660 SUPER on the open kernel modules, which
# lack NVML XID event support. The device plugin's health-check goroutine then
# busy-spins on eventSet.Wait() (returns immediately, no sleep) and burns ~1.5 CPU
# cores continuously — while the datacenter Blackwell node (talos-neo) blocks
# properly and stays idle. The nvidia-device-plugin chart (v0.19.0) has no env
# passthrough, so inject DP_DISABLE_HEALTHCHECKS=xids into the plugin container at
# admission. Applies to all plugin pods: DaemonSet pods carry no spec.nodeName at
# CREATE (the scheduler binds the node later), so per-node scoping is not possible
# at the admission webhook. On talos-neo this trades XID auto-unhealthy detection
# for DCGM/dmesg-based GPU fault alerting, which is acceptable for this cluster.
resource "kubectl_manifest" "kyverno_nvidia_dp_disable_healthcheck_geforce_cel" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "nvidia-dp-disable-healthcheck-geforce"
      annotations = {
        "policies.kyverno.io/title"       = "Disable NVIDIA device-plugin XID health check on GeForce node"
        "policies.kyverno.io/category"    = "GPU"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "GeForce GTX 1660 SUPER + open kernel modules on talos-smith lack NVML XID event support, so the device-plugin health-check loop busy-spins (~1.5 cores). Injects DP_DISABLE_HEALTHCHECKS=xids into all nvidia-device-plugin pods; talos-neo relies on DCGM/dmesg for XID fault detection instead."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission  = { enabled = true }
        background = { enabled = false }
      }
      matchConstraints = {
        namespaceSelector = {
          matchLabels = {
            "kubernetes.io/metadata.name" = "gpu-system"
          }
        }
        objectSelector = {
          matchLabels = {
            "app.kubernetes.io/name" = "nvidia-device-plugin"
          }
        }
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      matchConditions = [{
        name       = "has-nvidia-device-plugin-container"
        expression = "object.spec.containers.exists(c, c.name == \"nvidia-device-plugin-ctr\")"
      }]
      mutations = [{
        patchType = "ApplyConfiguration"
        applyConfiguration = {
          expression = <<-EOT
            Object{
              spec: Object.spec{
                containers: [
                  Object.spec.containers{
                    name: "nvidia-device-plugin-ctr",
                    env: [
                      Object.spec.containers.env{
                        name: "DP_DISABLE_HEALTHCHECKS",
                        value: "xids"
                      }
                    ]
                  }
                ]
              }
            }
          EOT
        }
      }]
    }
  })
}

# =============================================================================
# DCGM Exporter — GPU Metrics
# =============================================================================
# DaemonSet on GPU nodes, exposes Prometheus metrics on port 9400.
# Scraped by the OTEL Deployment collector.
#
# Chart 4.8.1 (image tag 4.5.2-4.8.1-distroless, DCGM 4.5.2) passes
# arguments: ["-f", "/etc/dcgm-exporter/default-counters.csv"] (values.yaml:24,
# daemonset.yaml:120-123) and mounts ConfigMap exporter-metrics-config-map
# key "metrics" at /etc/dcgm-exporter/default-counters.csv via subPath
# (values.yaml:163-174, daemonset.yaml:97-99,180-181). customMetrics replaces
# the full list (metrics-configmap.yaml:9-11), so this starts from the chart
# 4.8.1 default list (metrics-configmap.yaml:14-95) verbatim and adds four
# thermal slowdown fields verified in DCGM v4.5.2 dcgm_fields.h (and vendored
# go-dcgm@6cbb0463ce9f pkg/dcgm/const_fields.go):
#   - DCGM_FI_DEV_GPU_MAX_OP_TEMP (152): dcgm_fields.h:629 (unit C, gauge)
#   - DCGM_FI_DEV_SLOWDOWN_TEMP (158): dcgm_fields.h:654 (unit C, gauge)
#   - DCGM_FI_DEV_CLOCKS_EVENT_REASONS (112): dcgm_fields.h:579 (bitmask, gauge;
#     SW thermal 0x20 at line 139, HW thermal 0x40 at line 145)
#   - DCGM_FI_DEV_THERMAL_VIOLATION (241): dcgm_fields.h:823-825 (unit ns, counter)

locals {
  dcgm_exporter_custom_metrics = <<-EOT
    # Format
    # If line starts with a '#' it is considered a comment
    # DCGM FIELD, Prometheus metric type, help message

    # Clocks
    DCGM_FI_DEV_SM_CLOCK,  gauge, SM clock frequency (in MHz).
    DCGM_FI_DEV_MEM_CLOCK, gauge, Memory clock frequency (in MHz).

    # Temperature
    DCGM_FI_DEV_MEMORY_TEMP,     gauge, Memory temperature (in C).
    DCGM_FI_DEV_GPU_TEMP,        gauge, GPU temperature (in C).
    DCGM_FI_DEV_GPU_MAX_OP_TEMP, gauge, GPU maximum operating temperature (DCGM gauge in C).
    DCGM_FI_DEV_SLOWDOWN_TEMP,   gauge, GPU slowdown temperature threshold (DCGM gauge in C).

    # Power
    DCGM_FI_DEV_POWER_USAGE,              gauge, Power draw (in W).
    DCGM_FI_DEV_TOTAL_ENERGY_CONSUMPTION, counter, Total energy consumption since boot (in mJ).

    # PCIE
    # DCGM_FI_PROF_PCIE_TX_BYTES,  counter, Total number of bytes transmitted through PCIe TX via NVML.
    # DCGM_FI_PROF_PCIE_RX_BYTES,  counter, Total number of bytes received through PCIe RX via NVML.
    DCGM_FI_DEV_PCIE_REPLAY_COUNTER, counter, Total number of PCIe retries.

    # Utilization (the sample period varies depending on the product)
    DCGM_FI_DEV_GPU_UTIL,      gauge, GPU utilization (in %).
    DCGM_FI_DEV_MEM_COPY_UTIL, gauge, Memory utilization (in %).
    DCGM_FI_DEV_ENC_UTIL,      gauge, Encoder utilization (in %).
    DCGM_FI_DEV_DEC_UTIL ,     gauge, Decoder utilization (in %).

    # Errors and violations
    DCGM_FI_DEV_XID_ERRORS,            gauge,   Value of the last XID error encountered.
    DCGM_FI_DEV_CLOCKS_EVENT_REASONS,  gauge,   Current clock event reasons bitmask (DCGM gauge unitless bitmask with 0x20 SW thermal and 0x40 HW thermal).
    # DCGM_FI_DEV_POWER_VIOLATION,       counter, Throttling duration due to power constraints (in ns).
    DCGM_FI_DEV_THERMAL_VIOLATION,     counter, Throttling duration due to thermal constraints (DCGM counter in ns).
    # DCGM_FI_DEV_SYNC_BOOST_VIOLATION,  counter, Throttling duration due to sync-boost constraints (in ns).
    # DCGM_FI_DEV_BOARD_LIMIT_VIOLATION, counter, Throttling duration due to board limit constraints (in ns).
    # DCGM_FI_DEV_LOW_UTIL_VIOLATION,    counter, Throttling duration due to low utilization (in ns).
    # DCGM_FI_DEV_RELIABILITY_VIOLATION, counter, Throttling duration due to reliability constraints (in ns).

    # Memory usage
    DCGM_FI_DEV_FB_FREE, gauge, Framebuffer memory free (in MiB).
    DCGM_FI_DEV_FB_USED, gauge, Framebuffer memory used (in MiB).
    DCGM_FI_DEV_FB_RESERVED, gauge, Framebuffer memory reserved (in MiB).

    # ECC
    # DCGM_FI_DEV_ECC_SBE_VOL_TOTAL, counter, Total number of single-bit volatile ECC errors.
    # DCGM_FI_DEV_ECC_DBE_VOL_TOTAL, counter, Total number of double-bit volatile ECC errors.
    # DCGM_FI_DEV_ECC_SBE_AGG_TOTAL, counter, Total number of single-bit persistent ECC errors.
    # DCGM_FI_DEV_ECC_DBE_AGG_TOTAL, counter, Total number of double-bit persistent ECC errors.

    # Retired pages
    # DCGM_FI_DEV_RETIRED_SBE,     counter, Total number of retired pages due to single-bit errors.
    # DCGM_FI_DEV_RETIRED_DBE,     counter, Total number of retired pages due to double-bit errors.
    # DCGM_FI_DEV_RETIRED_PENDING, counter, Total number of pages pending retirement.

    # NVLink
    # DCGM_FI_DEV_NVLINK_CRC_FLIT_ERROR_COUNT_TOTAL, counter, Total number of NVLink flow-control CRC errors.
    # DCGM_FI_DEV_NVLINK_CRC_DATA_ERROR_COUNT_TOTAL, counter, Total number of NVLink data CRC errors.
    # DCGM_FI_DEV_NVLINK_REPLAY_ERROR_COUNT_TOTAL,   counter, Total number of NVLink retries.
    # DCGM_FI_DEV_NVLINK_RECOVERY_ERROR_COUNT_TOTAL, counter, Total number of NVLink recovery errors.
    DCGM_FI_DEV_NVLINK_BANDWIDTH_TOTAL,            counter, Total number of NVLink bandwidth counters for all lanes.
    # DCGM_FI_DEV_NVLINK_BANDWIDTH_L0,               counter, The number of bytes of active NVLink rx or tx data including both header and payload.

    # VGPU License status
    DCGM_FI_DEV_VGPU_LICENSE_STATUS, gauge, vGPU License status

    # Remapped rows
    DCGM_FI_DEV_UNCORRECTABLE_REMAPPED_ROWS, counter, Number of remapped rows for uncorrectable errors
    DCGM_FI_DEV_CORRECTABLE_REMAPPED_ROWS,   counter, Number of remapped rows for correctable errors
    DCGM_FI_DEV_ROW_REMAP_FAILURE,           gauge,   Whether remapping of rows has failed

    # Static configuration information. These appear as labels on the other metrics
    DCGM_FI_DRIVER_VERSION,        label, Driver Version

    # DCP metrics
    DCGM_FI_PROF_GR_ENGINE_ACTIVE,   gauge, Ratio of time the graphics engine is active.
    # DCGM_FI_PROF_SM_ACTIVE,          gauge, The ratio of cycles an SM has at least 1 warp assigned.
    # DCGM_FI_PROF_SM_OCCUPANCY,       gauge, The ratio of number of warps resident on an SM.
    DCGM_FI_PROF_PIPE_TENSOR_ACTIVE, gauge, Ratio of cycles the tensor (HMMA) pipe is active.
    DCGM_FI_PROF_DRAM_ACTIVE,        gauge, Ratio of cycles the device memory interface is active sending or receiving data.
    # DCGM_FI_PROF_PIPE_FP64_ACTIVE,   gauge, Ratio of cycles the fp64 pipes are active.
    # DCGM_FI_PROF_PIPE_FP32_ACTIVE,   gauge, Ratio of cycles the fp32 pipes are active.
    # DCGM_FI_PROF_PIPE_FP16_ACTIVE,   gauge, Ratio of cycles the fp16 pipes are active.
    DCGM_FI_PROF_PCIE_TX_BYTES,      gauge, The rate of data transmitted over the PCIe bus - including both protocol headers and data payloads - in bytes per second.
    DCGM_FI_PROF_PCIE_RX_BYTES,      gauge, The rate of data received over the PCIe bus - including both protocol headers and data payloads - in bytes per second.
  EOT
}

resource "helm_release" "dcgm_exporter" {
  depends_on = [helm_release.nvidia_device_plugin]

  name        = "dcgm-exporter"
  repository  = "https://nvidia.github.io/dcgm-exporter/helm-charts"
  chart       = "dcgm-exporter"
  namespace   = module.namespace["gpu-system"].name
  version     = local.dcgm_exporter_version
  wait        = true
  timeout     = 300
  max_history = 5

  values = [yamlencode({
    runtimeClassName = "nvidia"

    # Restart DaemonSet pods when the custom counters CSV changes: kubelet
    # does not hot-reload subPath ConfigMap mounts, and chart 4.8.1 has no
    # built-in checksum annotation (daemonset.yaml:40-43).
    podAnnotations = {
      "checksum/metrics" = sha256(local.dcgm_exporter_custom_metrics)
    }

    customMetrics = local.dcgm_exporter_custom_metrics

    affinity = {
      nodeAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = {
          nodeSelectorTerms = [{
            matchExpressions = [{
              key      = "extensions.talos.dev/nvidia-container-toolkit-lts"
              operator = "Exists"
            }]
          }]
        }
      }
    }

    serviceMonitor = { enabled = false }

    resources = {
      requests = { cpu = "100m", memory = "256Mi" }
      limits   = { cpu = "500m", memory = "1Gi" }
    }
  })]
}

# =============================================================================
# NVIDIA GPU Exporter (NVML / nvidia-smi) — Per-Process VRAM & Throttle Reasons
# =============================================================================
# Supplements dcgm-exporter (which only reports card-level VRAM on time-sliced
# GPUs) with per-process VRAM attribution (`nvidia_smi_compute_app_used_memory_bytes`
# + `container_id` via `/proc/<pid>/cgroup`) and clock throttle reasons / pstate.
# Scraped per-endpoint by the OTEL Deployment collector.

resource "kubernetes_daemon_set_v1" "nvidia_gpu_exporter" {
  depends_on = [helm_release.nvidia_device_plugin]

  metadata {
    name      = "nvidia-gpu-exporter"
    namespace = module.namespace["gpu-system"].name
    labels = {
      "app.kubernetes.io/name" = "nvidia-gpu-exporter"
    }
  }

  spec {
    selector {
      match_labels = {
        "app.kubernetes.io/name" = "nvidia-gpu-exporter"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "nvidia-gpu-exporter"
        }
      }

      spec {
        runtime_class_name = "nvidia"
        host_pid           = true

        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "extensions.talos.dev/nvidia-container-toolkit-lts"
                  operator = "Exists"
                }
              }
            }
          }
        }

        container {
          name  = "nvidia-gpu-exporter"
          image = local.nvidia_gpu_exporter_image
          args = [
            "--collect.compute-apps",
            "--collect.compute-apps-identity",
            "--web.listen-address=:${local.nvidia_gpu_exporter_port}",
          ]

          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }

          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "utility"
          }

          port {
            name           = "metrics"
            container_port = local.nvidia_gpu_exporter_port
          }

          security_context {
            run_as_user                = 0
            read_only_root_filesystem  = true
            allow_privilege_escalation = false
          }

          liveness_probe {
            http_get {
              path = "/metrics"
              port = "metrics"
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            timeout_seconds       = 5
          }

          readiness_probe {
            http_get {
              path = "/metrics"
              port = "metrics"
            }
            initial_delay_seconds = 5
            period_seconds        = 15
            timeout_seconds       = 5
          }

          resources {
            requests = { cpu = "50m", memory = "64Mi" }
            limits   = { cpu = "250m", memory = "256Mi" }
          }
        }
      }
    }
  }

  lifecycle {
    # Kyverno sets priorityClassName from the namespace's tier.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_service_v1" "nvidia_gpu_exporter" {
  metadata {
    name      = "nvidia-gpu-exporter"
    namespace = module.namespace["gpu-system"].name
    labels = {
      "app.kubernetes.io/name" = "nvidia-gpu-exporter"
    }
  }

  spec {
    cluster_ip = "None"
    selector = {
      "app.kubernetes.io/name" = "nvidia-gpu-exporter"
    }
    port {
      name        = "metrics"
      port        = local.nvidia_gpu_exporter_port
      target_port = "metrics"
    }
  }
}
