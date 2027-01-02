# =============================================================================
# Talos cgroup readers
# =============================================================================
# Memory pressure (PSI) on talos-smith, and per-group memory counters on
# talos-neo (second half of this file).
#
# talos-smith reader:
# Unprivileged, read-only Telegraf DaemonSet reading Linux cgroup v2 PSI
# (memory.pressure) for the five Talos service cgroups on talos-smith.
# Scraped every 2s by the existing single-replica otel-cluster collector
# (job_name = "node-cgroup-pressure" in otel_collector.tf).
#
# Uses official docker.io/library/telegraf 1.41.0 (inputs.cgroup natively
# parses *.pressure PSI lines; see plugins/inputs/cgroup/cgroup_linux.go).
# Digest is the multi-arch index digest for 1.41.0 from Docker Hub.

locals {
  node_cgroup_pressure_name  = "node-cgroup-pressure"
  node_cgroup_pressure_ns    = module.namespace["observability"].name
  node_cgroup_pressure_port  = 9273
  node_cgroup_pressure_nodes = ["talos-smith"]
  node_cgroup_pressure_image = "docker.io/library/telegraf:1.41.0@sha256:ee9a722c3624091e0cd106ebcd3197924d5f54c329f9011c3a392abf96790c6e"

  node_cgroup_pressure_labels = {
    "app.kubernetes.io/name" = local.node_cgroup_pressure_name
  }

  node_cgroup_pressure_telegraf_conf = <<-EOT
    [agent]
      interval = "1s"
      round_interval = true
      precision = "1ms"
      collection_jitter = "0s"
      flush_interval = "1s"
      flush_jitter = "0s"
      omit_hostname = true
      metric_batch_size = 1000
      metric_buffer_limit = 10000
      quiet = false
      debug = false

    [[inputs.cgroup]]
      paths = [
        "/sys/fs/cgroup/init",
        "/sys/fs/cgroup/system",
        "/sys/fs/cgroup/podruntime",
        "/sys/fs/cgroup/podruntime/runtime",
        "/sys/fs/cgroup/podruntime/kubelet",
      ]
      files = ["memory.pressure"]
      fieldinclude = [
        "memory.pressure.some.total",
        "memory.pressure.full.total",
        "memory.pressure.full.avg10",
      ]

    [[outputs.prometheus_client]]
      listen = ":${local.node_cgroup_pressure_port}"
      path = "/metrics"
      metric_version = 1
      expiration_interval = "5s"
      collectors_exclude = ["gocollector", "process"]
      string_as_label = false
      export_timestamp = true

      [outputs.prometheus_client.metric_types]
        counter = [
          "cgroup_memory_pressure_some_total",
          "cgroup_memory_pressure_full_total",
        ]
        gauge = [
          "cgroup_memory_pressure_full_avg10",
        ]
  EOT
}

resource "kubernetes_config_map_v1" "node_cgroup_pressure_config" {
  depends_on = [module.namespace["observability"]]

  metadata {
    name      = "${local.node_cgroup_pressure_name}-config"
    namespace = local.node_cgroup_pressure_ns
    labels    = local.node_cgroup_pressure_labels
  }

  data = {
    "telegraf.conf" = local.node_cgroup_pressure_telegraf_conf
  }
}

resource "kubernetes_daemon_set_v1" "node_cgroup_pressure" {
  depends_on = [
    helm_release.cilium,
    module.namespace["observability"],
    kubernetes_priority_class_v1.node_agent,
    kubernetes_config_map_v1.node_cgroup_pressure_config,
  ]

  metadata {
    name      = local.node_cgroup_pressure_name
    namespace = local.node_cgroup_pressure_ns
    labels    = local.node_cgroup_pressure_labels
  }

  spec {
    selector {
      match_labels = local.node_cgroup_pressure_labels
    }

    template {
      metadata {
        labels = local.node_cgroup_pressure_labels
        annotations = {
          "aether.sh/config-sha256" = sha256(local.node_cgroup_pressure_telegraf_conf)
        }
      }

      spec {
        automount_service_account_token = false
        priority_class_name             = local.node_agent_priority_class
        host_network                    = false
        host_pid                        = false
        host_ipc                        = false

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "kubernetes.io/hostname"
                  operator = "In"
                  values   = local.node_cgroup_pressure_nodes
                }
              }
            }
          }
        }

        container {
          name  = "telegraf"
          image = local.node_cgroup_pressure_image
          args  = ["telegraf", "--config", "/etc/telegraf/telegraf.conf"]

          port {
            name           = "metrics"
            container_port = local.node_cgroup_pressure_port
            protocol       = "TCP"
          }

          security_context {
            privileged                 = false
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65534
            run_as_group               = 65534
            capabilities {
              drop = ["ALL"]
            }
            seccomp_profile {
              type = "RuntimeDefault"
            }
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

          # Explicit memory limit protects this reader under Talos kill ranking.
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "128Mi" }
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/telegraf"
            read_only  = true
          }

          volume_mount {
            name       = "cgroup"
            mount_path = "/sys/fs/cgroup"
            read_only  = true
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.node_cgroup_pressure_config.metadata[0].name
          }
        }

        volume {
          name = "cgroup"
          host_path {
            path = "/sys/fs/cgroup"
            type = "Directory"
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "node_cgroup_pressure" {
  depends_on = [module.namespace["observability"]]

  metadata {
    name      = local.node_cgroup_pressure_name
    namespace = local.node_cgroup_pressure_ns
    labels    = local.node_cgroup_pressure_labels
  }

  spec {
    selector = local.node_cgroup_pressure_labels
    port {
      name        = "metrics"
      port        = local.node_cgroup_pressure_port
      target_port = "metrics"
      protocol    = "TCP"
    }
  }
}

# =============================================================================
# talos-neo per-group memory counters
# =============================================================================
# Shows which service or pod group re-reads file pages on talos-neo. It has its
# own DaemonSet, Service and scrape job (node-cgroup-memory), so its series and
# its sample limit cannot affect the talos-smith reader above.
#
# The globs take the root, every top-level group, the Talos services and each
# pod group. They do not take container groups or children of /kata_overhead.
# An unlimited memory.max or memory.high reads as MaxInt64 (about 9.22e18).
# See "Talos-neo cgroup memory counters" in docs/monitoring.md.

locals {
  node_cgroup_memory_name  = "node-cgroup-memory"
  node_cgroup_memory_nodes = ["talos-neo"]

  node_cgroup_memory_labels = {
    "app.kubernetes.io/name" = local.node_cgroup_memory_name
  }

  node_cgroup_memory_telegraf_conf = <<-EOT
    [agent]
      interval = "5s"
      round_interval = true
      precision = "1ms"
      collection_jitter = "0s"
      flush_interval = "1s"
      flush_jitter = "0s"
      omit_hostname = true
      metric_batch_size = 1000
      metric_buffer_limit = 10000
      quiet = false
      debug = false

    [[inputs.cgroup]]
      paths = [
        "/sys/fs/cgroup",
        "/sys/fs/cgroup/*",
        "/sys/fs/cgroup/system/*",
        "/sys/fs/cgroup/podruntime/*",
        "/sys/fs/cgroup/kubepods/pod*",
        "/sys/fs/cgroup/kubepods/burstable/pod*",
        "/sys/fs/cgroup/kubepods/besteffort/pod*",
      ]
      files = [
        "memory.pressure",
        "memory.stat",
        "memory.current",
        "memory.max",
        "memory.high",
        "memory.events",
      ]
      fieldinclude = [
        "memory.pressure.some.total",
        "memory.pressure.full.total",
        "memory.pressure.full.avg10",
        "memory.stat.anon",
        "memory.stat.file",
        "memory.stat.shmem",
        "memory.stat.workingset_refault_file",
        "memory.stat.pgscan",
        "memory.stat.pgsteal",
        "memory.current",
        "memory.max",
        "memory.high",
        "memory.events.high",
        "memory.events.max",
        "memory.events.oom",
        "memory.events.oom_kill",
      ]

    [[outputs.prometheus_client]]
      listen = ":${local.node_cgroup_pressure_port}"
      path = "/metrics"
      metric_version = 1
      # Longer than two collection intervals, so one missed interval keeps the series.
      expiration_interval = "12s"
      collectors_exclude = ["gocollector", "process"]
      string_as_label = false
      export_timestamp = true

      [outputs.prometheus_client.metric_types]
        counter = [
          "cgroup_memory_pressure_some_total",
          "cgroup_memory_pressure_full_total",
          "cgroup_memory_stat_workingset_refault_file",
          "cgroup_memory_stat_pgscan",
          "cgroup_memory_stat_pgsteal",
          "cgroup_memory_events_high",
          "cgroup_memory_events_max",
          "cgroup_memory_events_oom",
          "cgroup_memory_events_oom_kill",
        ]
        gauge = [
          "cgroup_memory_pressure_full_avg10",
          "cgroup_memory_stat_anon",
          "cgroup_memory_stat_file",
          "cgroup_memory_stat_shmem",
          "cgroup_memory_current",
          "cgroup_memory_max",
          "cgroup_memory_high",
        ]
  EOT
}

resource "kubernetes_config_map_v1" "node_cgroup_memory_config" {
  depends_on = [module.namespace["observability"]]

  metadata {
    name      = "${local.node_cgroup_memory_name}-config"
    namespace = local.node_cgroup_pressure_ns
    labels    = local.node_cgroup_memory_labels
  }

  data = {
    "telegraf.conf" = local.node_cgroup_memory_telegraf_conf
  }
}

resource "kubernetes_daemon_set_v1" "node_cgroup_memory" {
  depends_on = [
    helm_release.cilium,
    module.namespace["observability"],
    kubernetes_priority_class_v1.node_agent,
    kubernetes_config_map_v1.node_cgroup_memory_config,
  ]

  metadata {
    name      = local.node_cgroup_memory_name
    namespace = local.node_cgroup_pressure_ns
    labels    = local.node_cgroup_memory_labels
  }

  spec {
    selector {
      match_labels = local.node_cgroup_memory_labels
    }

    template {
      metadata {
        labels = local.node_cgroup_memory_labels
        annotations = {
          "aether.sh/config-sha256" = sha256(local.node_cgroup_memory_telegraf_conf)
        }
      }

      spec {
        automount_service_account_token = false
        priority_class_name             = local.node_agent_priority_class
        host_network                    = false
        host_pid                        = false
        host_ipc                        = false

        security_context {
          run_as_non_root = true
          run_as_user     = 65534
          run_as_group    = 65534
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "kubernetes.io/hostname"
                  operator = "In"
                  values   = local.node_cgroup_memory_nodes
                }
              }
            }
          }
        }

        container {
          name  = "telegraf"
          image = local.node_cgroup_pressure_image
          args  = ["telegraf", "--config", "/etc/telegraf/telegraf.conf"]

          port {
            name           = "metrics"
            container_port = local.node_cgroup_pressure_port
            protocol       = "TCP"
          }

          security_context {
            privileged                 = false
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = true
            run_as_user                = 65534
            run_as_group               = 65534
            capabilities {
              drop = ["ALL"]
            }
            seccomp_profile {
              type = "RuntimeDefault"
            }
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

          # Explicit memory limit protects this reader under Talos kill ranking.
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "128Mi" }
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/telegraf"
            read_only  = true
          }

          volume_mount {
            name       = "cgroup"
            mount_path = "/sys/fs/cgroup"
            read_only  = true
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.node_cgroup_memory_config.metadata[0].name
          }
        }

        volume {
          name = "cgroup"
          host_path {
            path = "/sys/fs/cgroup"
            type = "Directory"
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "node_cgroup_memory" {
  depends_on = [module.namespace["observability"]]

  metadata {
    name      = local.node_cgroup_memory_name
    namespace = local.node_cgroup_pressure_ns
    labels    = local.node_cgroup_memory_labels
  }

  spec {
    selector = local.node_cgroup_memory_labels
    port {
      name        = "metrics"
      port        = local.node_cgroup_pressure_port
      target_port = "metrics"
      protocol    = "TCP"
    }
  }
}
