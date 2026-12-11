# =============================================================================
# Cilium CNI
# =============================================================================
# CNI with kube-proxy replacement, L2 announcements, and Gateway API support

locals {
  # Also stamped by the chart on the cilium-secrets namespace (helm.sh/chart),
  # which namespace_contracts.tf mirrors.
  cilium_version = "1.20.2"
}

resource "helm_release" "cilium" {
  name             = "cilium"
  repository       = "https://helm.cilium.io/"
  chart            = "cilium"
  namespace        = "kube-system"
  create_namespace = false
  version          = local.cilium_version
  wait             = true
  timeout          = 600

  values = [yamlencode({
    # Keep defaults of the first-installed minor (1.17) where later charts
    # changed them; upstream's documented upgrade knob. On 1.20.2 its only
    # effect is keeping envoy-xds-mode on the pre-1.20 protocol.
    upgradeCompatibility = "1.17"

    # Talos-specific: kube-proxy replacement. The agents reach the API through
    # KubePrism, Talos's per-node load balancer over every control-plane
    # apiserver, not the API VIP: on 2026-10-06 a restart of the VIP holder's
    # apiserver cut every agent off the API, the L2 leases lapsed, and the
    # gateway VIP went unannounced for ~40s.
    kubeProxyReplacement = true
    k8sServiceHost       = "127.0.0.1"
    k8sServicePort       = 7445

    # L2 announcements for LoadBalancer services. Shorter leases (defaults
    # 15s/5s/2s) cut VIP failover when the holder node reboots to ~5s, at ~3x
    # the lease API traffic (3 VIPs x 8 nodes, 1 request/s per contender).
    l2announcements = {
      enabled            = true
      leaseDuration      = "5s"
      leaseRenewDeadline = "3s"
      leaseRetryPeriod   = "1s"
    }
    externalIPs = { enabled = true }

    # Hubble observability — Prom-scrapeable L4 + L7 metrics with
    # source/destination workload labels. Lets us answer "is service X
    # active right now?" without per-app instrumentation.
    #
    # `httpV2` is the modern HTTP metric set; workload-name labels give us
    # `destination_workload="docling"` etc. `flow` covers L4.
    # `serviceMonitor` is off because the cluster scrapes via the in-cluster
    # OTel collector (see otel_collector.tf), not Prometheus Operator CRDs.
    hubble = {
      enabled = true
      relay = {
        enabled = true
        # 30d: ARM-pool p95 25Mi, fleet max 27Mi, ARM-pool CPU p50 1m.
        resources = {
          requests = {
            memory = "32Mi"
            cpu    = "10m"
          }
        }
      }
      ui = { enabled = true }
      metrics = {
        enableOpenMetrics = true
        enabled = [
          "drop:sourceContext=workload-name|reserved-identity;destinationContext=workload-name|reserved-identity;labelsContext=source_namespace,destination_namespace",
          "tcp",
          "flow",
          "port-distribution",
          "icmp",
          "httpV2:exemplars=true;sourceContext=workload-name|reserved-identity;destinationContext=workload-name|reserved-identity;labelsContext=source_namespace,destination_namespace",
        ]
        serviceMonitor = { enabled = false }
      }

      # Flow export for "who talks to what" (aether.k8s_flows in ClickHouse).
      # Dynamic exporter: once it is on, a change to the filters below is
      # hot-reloaded from the cilium-flowlog-config ConfigMap without
      # restarting an agent. It writes one JSON line per event to
      # /var/run/cilium/hubble/k8s-flows.log on each node (tmpfs; at most
      # 3 x 10 MB); the node OTel collector tails the file (otel_collector.tf)
      # and the monitoring stack aggregates per minute
      # (ansible/playbooks/monitoring_stack/clickhouse/29-k8s-flows.sql).
      # Recording only: nothing here allows or denies traffic.
      #
      # Kept: new TCP connections (SYN, not a reply), non-reply UDP flow
      # events and every drop. Dropped: kubelet probes (host identity 1),
      # Cilium health probes (9) and the ztunnel probe SNAT address.
      # Hubble's trace events repeat at every observation point; the ClickHouse
      # view keeps one per connection, so the duplicates are filtered there.
      # Hubble marks a pod-to-pod connection inside an ambient namespace as
      # port 15008 (HBONE); the real port comes from the ztunnel access logs.
      export = {
        dynamic = {
          enabled = true
          config = {
            content = [{
              name     = "k8s-flows"
              filePath = "/var/run/cilium/hubble/k8s-flows.log"
              fieldMask = [
                "time", "verdict", "drop_reason_desc", "event_type", "is_reply", "trace_observation_point",
                "IP.source", "IP.destination", "l4",
                "source.identity", "source.namespace", "source.pod_name", "source.workloads",
                "destination.identity", "destination.namespace", "destination.pod_name", "destination.workloads",
                "destination_names",
              ]
              includeFilters = [
                { event_type = [{ type = 4 }], reply = [false], tcp_flags = [{ SYN = true }] },
                { event_type = [{ type = 4 }], reply = [false], protocol = ["udp"] },
                { verdict = ["DROPPED"] },
              ]
              excludeFilters = [
                { source_identity = [1, 9] },
                { source_ip = ["169.254.7.127"] },
              ]
              fileMaxSizeMb  = 10
              fileMaxBackups = 2
              fileCompress   = false
            }]
          }
        }
      }
    }

    # Gateway API support
    gatewayAPI = { enabled = true }

    # IPAM mode
    ipam = { mode = "kubernetes" }

    # Allow Istio CNI to chain (required for Istio Ambient)
    cni = { exclusive = false }
    # 30d: ARM-pool p95 411Mi, fleet max 862Mi, ARM-pool CPU p50 368m.
    # No memory limit: an OOM-killed CNI is a cluster-wide dataplane outage.
    resources = {
      requests = {
        memory = "416Mi"
        cpu    = "370m"
      }
    }

    envoy = {
      # 30d: ARM-pool p95 95Mi, fleet max 173Mi, ARM-pool CPU p50 46m.
      resources = {
        requests = {
          memory = "96Mi"
          cpu    = "50m"
        }
      }
      # Chart default 300s cut LLM streams that stay silent while the model
      # reasons: Muse sends nothing through LiteLLM until content, and 12
      # marrow calls died at exactly 300s (2026-10-07/08). 1800s matches the
      # longest client call budget (marrow call_timeout_s).
      streamIdleTimeoutDurationSeconds = 1800
    }

    # Operator replicas (single replica for small cluster)
    operator = {
      replicas = 1
      # 30d: ARM-pool p95 201Mi, fleet max 201Mi, ARM-pool CPU p50 16m.
      resources = {
        requests = {
          memory = "208Mi"
          cpu    = "20m"
        }
      }
    }

    # Talos-specific: cgroup settings
    cgroup = {
      autoMount = { enabled = false }
      hostRoot  = "/sys/fs/cgroup"
    }

    # Talos-specific: explicit capabilities
    securityContext = {
      capabilities = {
        ciliumAgent      = ["CHOWN", "KILL", "NET_ADMIN", "NET_RAW", "IPC_LOCK", "SYS_ADMIN", "SYS_RESOURCE", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"]
        cleanCiliumState = ["NET_ADMIN", "SYS_ADMIN", "SYS_RESOURCE"]
      }
    }
  })]
}

# L2 Announcement Policy - enables ARP responses for LoadBalancer IPs
resource "kubernetes_manifest" "cilium_l2_policy" {
  depends_on = [helm_release.cilium]

  manifest = {
    apiVersion = "cilium.io/v2alpha1"
    kind       = "CiliumL2AnnouncementPolicy"
    metadata = {
      name = "cluster-ingress"
    }
    spec = {
      interfaces      = ["^ens[0-9]+", "^end[0-9]+"]
      externalIPs     = true
      loadBalancerIPs = true
    }
  }
}

# LoadBalancer IP Pool - single VIP for all LoadBalancer services
resource "kubernetes_manifest" "cilium_ip_pool" {
  depends_on = [helm_release.cilium]

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumLoadBalancerIPPool"
    metadata = {
      name = "ingress-pool"
    }
    spec = {
      blocks = [
        {
          start = var.workload_vip
          stop  = var.workload_vip
        },
        {
          start = var.vcluster_vip
          stop  = var.vcluster_vip
        },
        # game-server Moonlight VIP (reuses the decommissioned VM 1014 IP)
        {
          start = local.game_server_vip
          stop  = local.game_server_vip
        },
        # Metatron self-hosted Interactsh OAST DNS VIP (oast.home.shdr.ch -> 10.0.3.29:53)
        {
          start = local.metatron_oast_vip
          stop  = local.metatron_oast_vip
        },
        # Shared Aether NATS JetStream event fabric VIP (nats.home.shdr.ch -> 10.0.3.30:4222)
        {
          start = local.events_nats_vip
          stop  = local.events_nats_vip
        },
      ]
    }
  }
}

# =============================================================================
# Cilium NetworkPolicy baseline
# =============================================================================
# Cluster-wide allow rules used by later namespace default-deny flips. These
# rules deliberately do not enable default-deny by themselves; per-namespace
# CNPs opt endpoints into default-deny after canary observation.

resource "kubernetes_manifest" "cilium_cluster_baseline_network" {
  depends_on = [helm_release.cilium]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumClusterwideNetworkPolicy"
    metadata = {
      name = "aether-cluster-baseline"
    }
    spec = {
      # Every pod except Daimyo's task and conformance namespaces: their own
      # default-deny policies (daimyo_tasks_egress, daimyo_conformance_policy)
      # restrict DNS and deny kube-apiserver, and this blanket port-53 allow
      # would otherwise widen that DNS list back to every name.
      endpointSelector = {
        matchExpressions = [{
          key      = "k8s:io.kubernetes.pod.namespace"
          operator = "NotIn"
          values   = concat([for org in local.daimyo_orgs : "${org}-tasks"], ["daimyo-conformance"])
        }]
      }
      enableDefaultDeny = {
        ingress = false
        egress  = false
      }
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "ANY" },
            ]
          }]
        },
        {
          toEntities = ["kube-apiserver"]
          toPorts = [{
            ports = [
              { port = "443", protocol = "TCP" },
              { port = "6443", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}

# First default-deny canary. Miniflux is small, health-checked, and has a
# same-namespace CNPG backend; egress stays intentionally broad during the
# observation window so this step validates gateway/same-namespace ingress
# before tightening feed-fetch egress.
resource "kubernetes_manifest" "miniflux_cilium_network_canary" {
  depends_on = [
    helm_release.cilium,
    kubernetes_deployment_v1.miniflux,
    kubernetes_manifest.cilium_cluster_baseline_network,
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "namespace-canary"
      namespace = local.miniflux_ns
    }
    spec = {
      endpointSelector = {}
      ingress = [
        {
          fromEntities = ["ingress"]
          toPorts = [{
            ports = [
              { port = tostring(local.miniflux_port), protocol = "TCP" },
            ]
          }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.miniflux_ns
            }
          }]
        },
        {
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "system"
            }
          }]
        },
        {
          # Collector metrics scrape grant.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
              "app.kubernetes.io/instance"  = "otel-cluster"
              "component"                   = "standalone-collector"
            }
          }]
          toPorts = [{
            ports = [
              { port = "9187", protocol = "TCP" },
            ]
          }]
        },
        {
          # CloudNativePG operator polls each instance manager on :8000; without
          # this, the default-deny canary leaves clusters healthy but unreconciled.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.cnpg_namespace
            }
          }]
          toPorts = [{
            ports = [
              { port = "8000", protocol = "TCP" },
            ]
          }]
        },
      ]
      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.miniflux_ns
            }
          }]
        },
        {
          toEntities = ["world"]
        },
        {
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            ports = [
              { port = "443", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}

# =============================================================================
# RBAC
# =============================================================================

# Map Keycloak 'admin' group to cluster-admin
resource "kubernetes_cluster_role_binding_v1" "oidc_admin" {
  metadata {
    name = "oidc-admin"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin"
  }

  subject {
    kind      = "Group"
    name      = "admin"
    api_group = "rbac.authorization.k8s.io"
  }
}
