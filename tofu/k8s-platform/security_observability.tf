# =============================================================================
# Security and Efficiency Observability
# =============================================================================
# These components are report/observe-only. They do not mutate workloads, block
# admission, or enforce runtime policy.

locals {
  tetragon_namespace        = "tetragon"
  trivy_operator_namespace  = "trivy-system"
  node_agent_priority_class = "aether-node-agent"

  trivy_scan_job_container_security_context = {
    allowPrivilegeEscalation = false
    capabilities = {
      drop = ["ALL"]
    }
    privileged             = false
    readOnlyRootFilesystem = false
  }

  trivy_node_collector_volumes = [
    {
      name = "var-lib-kubelet"
      hostPath = {
        path = "/var/lib/kubelet"
      }
    },
    {
      name = "etc-kubernetes"
      hostPath = {
        path = "/etc/kubernetes"
      }
    },
    {
      name = "etc-cni-netd"
      hostPath = {
        path = "/etc/cni/net.d/"
      }
    },
  ]

  trivy_node_collector_volume_mounts = [
    {
      name      = "var-lib-kubelet"
      mountPath = "/var/lib/kubelet"
      readOnly  = true
    },
    {
      name      = "etc-kubernetes"
      mountPath = "/etc/kubernetes"
      readOnly  = true
    },
    {
      name      = "etc-cni-netd"
      mountPath = "/etc/cni/net.d/"
      readOnly  = true
    },
  ]

  # Read images from their registry only. Without this, Trivy first tries the
  # local container runtime sockets, which trips the Tetragon escape warning.
  trivy_config_file = {
    image = {
      source = ["remote"]
    }
  }

  trivy_scan_job_config_sha = sha256(jsonencode({
    containerSecurityContext    = local.trivy_scan_job_container_security_context
    nodeCollectorVolumeMounts   = local.trivy_node_collector_volume_mounts
    nodeCollectorVolumes        = local.trivy_node_collector_volumes
    scanJobPodPriorityClassName = local.aether_priority_classes.batch
    trivyMode                   = "ClientServer"
    trivyScanPodTmpSubpaths     = true
    trivyScannerResourceHints   = "25m-640Mi"
    trivyConfigFile             = local.trivy_config_file
  }))
}

resource "kubernetes_priority_class_v1" "node_agent" {
  metadata {
    name = local.node_agent_priority_class
  }

  value             = 100000000
  global_default    = false
  preemption_policy = "PreemptLowerPriority"
  description       = "Node-level observability agents that must land before ordinary workloads."
}

# Tetragon needs privileged host access for eBPF runtime visibility.

resource "helm_release" "tetragon" {
  depends_on = [
    module.namespace["tetragon"],
    kubernetes_priority_class_v1.node_agent,
  ]

  name        = "tetragon"
  repository  = "https://helm.cilium.io"
  chart       = "tetragon"
  namespace   = module.namespace["tetragon"].name
  version     = "1.8.0"
  wait        = true
  timeout     = 600
  max_history = 5

  values = [yamlencode({
    priorityClassName = local.node_agent_priority_class

    tetragon = {
      clusterName = local.cluster_name
      # Tetragon 1.8.0 defaults privileged=false (injecting an un-resourced mount-bpf-fs
      # initContainer that fails arm-pool-guardrails) and allowPrivilegeEscalation=false;
      # set both true so Helm strategic-merge patches override any prior false value.
      securityContext = { privileged = true, allowPrivilegeEscalation = true }
      # Tetragon 1.8.0 added a 30s default startupProbe (3x10s) which kills the agent
      # mid-/procRoot scan on busy nodes; allow up to 5m for initial procfs ingestion.
      startupProbe = {
        grpc = {
          port    = 6789
          service = "startup"
        }
        periodSeconds    = 10
        failureThreshold = 30
        timeoutSeconds   = 60
      }
      enableProcessCred = true
      enableProcessNs   = true
      exportRateLimit   = 1200
      # One filter per line. An event that matches any line is not exported.
      # The first two lines are the chart defaults. The third line drops only
      # the exec and exit records of the shell helpers that the game-server udev
      # script starts in a loop. Policy events from the same processes pass.
      exportDenyList = <<-EOT
        {"health_check":true}
        {"namespace":["", "cilium", "kube-system"]}
        {"event_set":["PROCESS_EXEC","PROCESS_EXIT"],"namespace":["games"],"pod_regex":["^game-server-"],"binary_regex":["^/usr/bin/(sleep|mkdir|dirname|basename|cat)$"],"parent_binary_regex":["^/usr/bin/bash$"],"parent_arguments_regex":["^/usr/bin/start-dumb-udev\\.sh$"]}
      EOT
      # Tetragon masks each captured group before it writes a record.
      # This list covers known credential formats only.
      redactionFilters = jsonencode({
        redact = [
          "((?:glpat|glrt|glcbt|gldt|glptt|glsoat|glft)-[0-9A-Za-z_.\\-]{8,})",
          "(gh[pousr]_[0-9A-Za-z]{20,}|github_pat_[0-9A-Za-z_]{20,})",
          "[a-zA-Z][a-zA-Z0-9+.\\-]*://[^/\\s:@]*:([^/\\s@]+)@",
          "(?:--password|--token|--api-key|--secret)(?:=|\\s+)(\\S+)",
          "(?i)(?:authorization:\\s*(?:bearer|basic|token)\\s+|(?:private|job)-token:\\s*)([^\\s\"']+)",
        ]
      })
      # 30d: ARM-pool p95 268Mi, fleet max 563Mi, ARM-pool CPU p50 18m.
      resources = {
        requests = { cpu = "20m", memory = "272Mi" }
        limits   = { cpu = "1", memory = "1Gi" }
      }
      prometheus = {
        enabled            = true
        metricsLabelFilter = "namespace,workload,pod,binary"
      }
    }

    tetragonOperator = {
      resources = {
        requests = { cpu = "25m", memory = "64Mi" }
        limits   = { cpu = "250m", memory = "256Mi" }
      }
    }

    export = {
      mode = "stdout"
      resources = {
        requests = { cpu = "10m", memory = "32Mi" }
        limits   = { cpu = "200m", memory = "256Mi" }
      }
    }
  })]
}


resource "helm_release" "trivy_operator" {
  depends_on = [
    module.namespace["trivy-system"],
    kubernetes_priority_class_v1.aether_batch,
  ]

  name        = "trivy-operator"
  repository  = "https://aquasecurity.github.io/helm-charts/"
  chart       = "trivy-operator"
  namespace   = module.namespace["trivy-system"].name
  version     = "0.39.0"
  wait        = true
  timeout     = 600
  max_history = 5

  values = [yamlencode({
    operator = {
      replicas = 1
      # Finished scan Jobs count toward scanJobsConcurrentLimit (4) until
      # TTLSecondsAfterFinished deletes them. At 1h, starts stalled near ~4/hr
      # and pod delphi-cnpg-2 waited 3h5m (2026-12-21/22); 5m frees slots sooner
      # while keeping VulnerabilityReports (owned by the workload, not the Job).
      scanJobTTL              = "5m"
      scanSecretTTL           = "1h"
      scanJobTimeout          = "10m"
      scanJobsConcurrentLimit = 4
      scanNodeCollectorLimit  = 1
      builtInTrivyServer      = true
      # The 2026-07-31 incident showed that 168h retained a full week of report
      # churn in etcd; 24h is enough because Grafana/Prometheus retain findings
      # history and reports regenerate on the scan schedule.
      scannerReportTTL            = "24h"
      vulnerabilityScannerEnabled = true
      # SBOMReport CRDs are unused in Aether and bloated etcd to 277 MB (880
      # reports, >56% of etcd in-use), causing ~3s range read stalls (2026-12-20).
      sbomGenerationEnabled                        = false
      configAuditScannerEnabled                    = true
      rbacAssessmentScannerEnabled                 = true
      infraAssessmentScannerEnabled                = true
      clusterComplianceEnabled                     = true
      exposedSecretScannerEnabled                  = true
      vulnerabilityScannerScanOnlyCurrentRevisions = true
      configAuditScannerScanOnlyCurrentRevisions   = true
      # Per-CVE metric (trivy_vulnerability_id) with fixed-version label so the
      # critical-vulns alert can count only actionable (fixable) findings.
      # Cardinality cost is bounded: local Prometheus, ~250 reports.
      metricsVulnIdEnabled = true
    }

    podAnnotations = {
      "aether.shdr.ch/scan-job-config-sha" = local.trivy_scan_job_config_sha
    }

    trivyOperator = {
      # Background vulnerability/audit scan Jobs must not inherit trivy-system's
      # `aether-platform` (100000, PreemptLowerPriority) default from Kyverno —
      # on 2026-12-22 a Trivy scan Job preempted live Daimyo swarm sandboxes on
      # talos-neo and talos-trinity, wiping in-flight agent workspaces.
      # `aether-batch` (100, preemptionPolicy: Never) lets scan Jobs queue
      # without ever evicting live pods.
      scanJobPodPriorityClassName                = local.aether_priority_classes.batch
      scanJobPodTemplateContainerSecurityContext = local.trivy_scan_job_container_security_context
    }

    nodeCollector = {
      volumes      = local.trivy_node_collector_volumes
      volumeMounts = local.trivy_node_collector_volume_mounts
    }

    service = {
      headless = false
    }

    # Operator runs 6 scanner types over ~244 reports with 4 concurrent scan
    # jobs; at a 500m CPU limit it throttled hard and its 1s /healthz/ probe
    # stalled, triggering liveness kills (200+ restarts).
    # On 2026-09-14T00:27:45Z it was OOMKilled at the 2Gi limit; cAdvisor's
    # 48h peak was 2,142,879,744 bytes, so 4Gi provides at least 1.5x headroom.
    # Report updates also hit the 2MiB gRPC object limit (2,817,615 bytes at
    # 2026-09-13T23:18:38Z; 2,153,734 bytes at 2026-09-14T00:07:50Z) while
    # all severities were retained.
    resources = {
      requests = { cpu = "100m", memory = "2Gi" }
      limits   = { cpu = "1", memory = "4Gi" }
    }

    trivy = {
      configFile             = local.trivy_config_file
      mode                   = "ClientServer"
      clientServerSkipUpdate = true
      storageClassName       = kubernetes_storage_class_v1.ceph_rbd.metadata[0].name
      storageSize            = "5Gi"
      priorityClassName      = local.node_agent_priority_class
      slow                   = true
      ignoreUnfixed          = false
      timeout                = "10m0s"
      severity               = "CRITICAL,HIGH"
      # Scan containers must request more than the 512Mi ARM-pool cap (aether-k8s-arch-labeler MAX_MEMORY_REQUEST and Kyverno arm-pool-guardrails, kyverno.tf:649) so scan pods are pinned to amd64. With a 1Mi request they were placed on 2.5 GiB Pi nodes, where a jellyfin scan peaked at 732 MiB and drove Talos PSI OOM sweeps that killed cilium-agent, cilium-envoy and ceph-csi (talos-mouse 2026-12-14 11:39 UTC).
      resources = {
        requests = { cpu = "25m", memory = "640Mi" }
        limits   = { cpu = "1", memory = "2Gi" }
      }
      # Built-in trivy-server (StatefulSet/trivy-server) hit its 1Gi chart default
      # memory limit and OOMKilled on 2026-12-24T13:08:10Z (exitCode 137; 7d pod
      # working set peaked at 794.2 MiB between 30s scrapes, avg 61-99 MiB, p95
      # 107-216 MiB). Keep the 200m/512Mi chart default requests explicit.
      server = {
        resources = {
          requests = { cpu = "200m", memory = "512Mi" }
          limits   = { cpu = "1", memory = "2Gi" }
        }
      }
      # Narrow ignore policy for osemu-ehis-farms wp-db-<hash> ReplicaSets only.
      # The final dot becomes a wildcard in Trivy Operator's FindIgnorePolicyKey.
      # If the Rego fails to load, the wp-db scan can fail and expire within 24h.
      "ignorePolicy.osemu-ehis-farms.wp-db-." = <<-EOT
        package trivy

        import rego.v1

        default ignore = false

        # gosu: the flaw is in code that gosu does not use (evidence 225035).
        # Review date: 2027-03-31.
        ignore if {
          input.VulnerabilityID == "CVE-2025-68121"
          input.PkgName == "stdlib"
          input.InstalledVersion == "v1.24.6"
        }

        # certifi: no route to exploitation was observed (evidence 225036).
        # The remaining risk is small but not proven to be zero.
        # MySQL Shell possibly loads certifi [INFERENCE].
        # A new use of MySQL Shell or new outbound traffic from wp-db reopens this decision.
        # Review date: 2027-03-31.
        ignore if {
          input.VulnerabilityID == "CVE-2026-144304"
          input.PkgName == "certifi"
          input.InstalledVersion == "2026.2.25"
        }
      EOT
    }
  })]
}

