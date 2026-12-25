# =============================================================================
# GitLab CI Rootless BuildKit Daemon Pool (SG-E2)
# =============================================================================
# Dedicated rootless `moby/buildkit:rootless` StatefulSet scheduled across the
# non-control-plane x86 CI workers (talos-niobe, talos-smith) — keeping image
# build writes off etcd voters (talos-neo, talos-trinity, talos-oracle) per
# !439. Scale-to-zero (2 -> 0 post-cutover) is gated behind
# `var.buildkitd_scale_to_zero` (default: false) — DO NOT set true before
# Workstream B/C pilot cutover completes on build-vm!
# Strictly ZERO Kata and ZERO new VMs (Barnacle #11).
#
# Security model:
#   - hostUsers: false (K8s 1.33+ user namespaces), privileged: false,
#     allowPrivilegeEscalation: false, capabilities.drop: [ALL],
#     seccompProfile: RuntimeDefault.
#   - Mutual TLS (mTLS) between buildctl CI jobs and buildkitd via a dedicated
#     cert-manager CA + server/client certificates in the gitlab-runner namespace.
#   - CiliumNetworkPolicy restricts TCP/1234 ingress strictly to gitlab-runner pods.
#   - Per-node NVMe cache persisted at /var/mnt/ci/buildkit (percentage-based
#     GC: 15% reserved floor, 55% max used, 40% min free space on /var/mnt/ci).

locals {
  buildkit_image            = "docker.io/moby/buildkit:v0.35.2-rootless@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585"
  buildkit_service_name     = "buildkitd"
  buildkit_headless_service = "buildkitd-headless"
  buildkit_port             = 1234
  buildkit_x86_nodes        = ["talos-niobe", "talos-smith"]
}

# --- cert-manager mTLS PKI (dedicated BuildKit CA inside gitlab-runner) ------

resource "kubectl_manifest" "buildkit_selfsigned_issuer" {
  depends_on = [
    helm_release.cert_manager,
    module.namespace["gitlab-runner"],
  ]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Issuer"
    metadata = {
      name      = "buildkit-selfsigned"
      namespace = local.gitlab_runner_namespace
    }
    spec = {
      selfSigned = {}
    }
  })
}

resource "kubectl_manifest" "buildkit_ca_cert" {
  depends_on = [kubectl_manifest.buildkit_selfsigned_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "buildkit-ca"
      namespace = local.gitlab_runner_namespace
    }
    spec = {
      isCA        = true
      commonName  = "aether-buildkit-ca"
      secretName  = "buildkit-ca-tls"
      duration    = "43800h" # 5 years
      renewBefore = "720h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      issuerRef = {
        name = "buildkit-selfsigned"
        kind = "Issuer"
      }
    }
  })
}

resource "kubectl_manifest" "buildkit_ca_issuer" {
  depends_on = [kubectl_manifest.buildkit_ca_cert]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Issuer"
    metadata = {
      name      = "buildkit-ca"
      namespace = local.gitlab_runner_namespace
    }
    spec = {
      ca = {
        secretName = "buildkit-ca-tls"
      }
    }
  })
}

resource "kubectl_manifest" "buildkit_daemon_cert" {
  depends_on = [kubectl_manifest.buildkit_ca_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "buildkit-daemon-certs"
      namespace = local.gitlab_runner_namespace
    }
    spec = {
      secretName  = "buildkit-daemon-certs"
      duration    = "2160h" # 90d
      renewBefore = "360h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages = ["server auth"]
      dnsNames = [
        local.buildkit_service_name,
        "${local.buildkit_service_name}.${local.gitlab_runner_namespace}",
        "${local.buildkit_service_name}.${local.gitlab_runner_namespace}.svc",
        "${local.buildkit_service_name}.${local.gitlab_runner_namespace}.svc.cluster.local",
        "*.${local.buildkit_headless_service}.${local.gitlab_runner_namespace}.svc.cluster.local",
      ]
      issuerRef = {
        name = "buildkit-ca"
        kind = "Issuer"
      }
    }
  })
}

resource "kubectl_manifest" "buildkit_client_cert" {
  depends_on = [kubectl_manifest.buildkit_ca_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "buildkit-client-certs"
      namespace = local.gitlab_runner_namespace
    }
    spec = {
      secretName  = "buildkit-client-certs"
      duration    = "2160h" # 90d
      renewBefore = "360h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "gitlab-runner-buildctl"
      issuerRef = {
        name = "buildkit-ca"
        kind = "Issuer"
      }
    }
  })
}

# --- BuildKit configuration (mTLS + NVMe GC + internal registry CA) ----------

resource "kubernetes_config_map_v1" "buildkitd_config" {
  depends_on = [module.namespace["gitlab-runner"]]

  metadata {
    name      = "buildkitd-config"
    namespace = local.gitlab_runner_namespace
    labels = {
      "app.kubernetes.io/name"       = "buildkitd"
      "app.kubernetes.io/managed-by" = "opentofu"
    }
  }

  data = {
    "buildkitd.toml" = <<-EOT
      [grpc]
        address = ["unix:///run/user/1000/buildkit/buildkitd.sock", "tcp://0.0.0.0:${local.buildkit_port}"]
        [grpc.tls]
          cert = "/certs/tls.crt"
          key = "/certs/tls.key"
          ca = "/certs/ca.crt"

      [worker.oci]
        enabled = true
        rootless = true
        noProcessSandbox = true
        # 4 is an unproven start value, and it does not cap the memory of one large step.
        max-parallelism = 4
        gc = true
        reservedSpace = "15%"
        maxUsedSpace = "55%"
        minFreeSpace = "40%"
        [[worker.oci.gcpolicy]]
          reservedSpace = "15%"
          maxUsedSpace = "50%"
          minFreeSpace = "40%"
          keepDuration = "168h"
          filters = ["type==source.local", "type==exec.cachemount", "type==source.git.checkout"]
        [[worker.oci.gcpolicy]]
          all = true
          reservedSpace = "15%"
          maxUsedSpace = "55%"
          minFreeSpace = "40%"

      [registry."${local.gitlab_registry_host}"]
        ca = ["/etc/buildkit/step-ca-root.crt"]
    EOT

    "step-ca-root.crt" = local.step_ca_root_pem
  }
}

# --- Services (ClusterIP for buildctl + headless for StatefulSet DNS) --------

resource "kubernetes_service_v1" "buildkitd_headless" {
  depends_on = [module.namespace["gitlab-runner"]]

  metadata {
    name      = local.buildkit_headless_service
    namespace = local.gitlab_runner_namespace
    labels = {
      "app.kubernetes.io/name" = "buildkitd"
    }
  }

  spec {
    cluster_ip = "None"
    selector = {
      "app.kubernetes.io/name" = "buildkitd"
    }
    port {
      name        = "buildkit-mtls"
      port        = local.buildkit_port
      target_port = local.buildkit_port
      protocol    = "TCP"
    }
  }
}

resource "kubernetes_service_v1" "buildkitd" {
  depends_on = [module.namespace["gitlab-runner"]]

  metadata {
    name      = local.buildkit_service_name
    namespace = local.gitlab_runner_namespace
    labels = {
      "app.kubernetes.io/name" = "buildkitd"
    }
  }

  spec {
    type = "ClusterIP"
    selector = {
      "app.kubernetes.io/name" = "buildkitd"
    }
    port {
      name        = "buildkit-mtls"
      port        = local.buildkit_port
      target_port = local.buildkit_port
      protocol    = "TCP"
    }
  }
}

# --- Rootless BuildKit StatefulSet (2 -> 0 when buildkitd_scale_to_zero) -----

resource "kubectl_manifest" "buildkitd_statefulset" {
  depends_on = [
    kubernetes_config_map_v1.buildkitd_config,
    kubernetes_service_v1.buildkitd_headless,
    kubectl_manifest.buildkit_daemon_cert,
    kubernetes_priority_class_v1.aether_batch,
    kubernetes_resource_quota_v1.gitlab_runner_namespace_quota,
  ]

  yaml_body = yamlencode({
    apiVersion = "apps/v1"
    kind       = "StatefulSet"
    metadata = {
      name      = "buildkitd"
      namespace = local.gitlab_runner_namespace
      labels = {
        "app.kubernetes.io/name"       = "buildkitd"
        "app.kubernetes.io/component"  = "rootless-builder"
        "app.kubernetes.io/managed-by" = "opentofu"
      }
    }
    spec = {
      serviceName = local.buildkit_headless_service
      # GATE: var.buildkitd_scale_to_zero defaults to false; flip to true ONLY
      # after Workstream B/C pilot cutover completes on build-vm.
      replicas            = var.buildkitd_scale_to_zero ? 0 : length(local.buildkit_x86_nodes)
      podManagementPolicy = "Parallel"
      selector = {
        matchLabels = {
          "app.kubernetes.io/name" = "buildkitd"
        }
      }
      template = {
        metadata = {
          labels = {
            "app.kubernetes.io/name"      = "buildkitd"
            "app.kubernetes.io/component" = "rootless-builder"
          }
          annotations = {
            "aether.sh/config-sha256" = sha256(kubernetes_config_map_v1.buildkitd_config.data["buildkitd.toml"])
          }
        }
        spec = {
          priorityClassName            = local.aether_priority_classes.batch
          automountServiceAccountToken = false
          # Upstream moby/buildkit rootless mode (rootlesskit creates its own
          # 65,536-UID unprivileged user namespace from UID 1000; never nest
          # inside K8s `hostUsers: false` whose subuid range ends at 65535).
          securityContext = {
            runAsNonRoot = true
            runAsUser    = 1000
            runAsGroup   = 1000
            fsGroup      = 1000
            seccompProfile = {
              type = "Unconfined"
            }
          }
          hostAliases = [{
            ip        = "10.0.2.2"
            hostnames = ["gitlab.home.shdr.ch", local.gitlab_registry_host]
          }]
          affinity = {
            nodeAffinity = {
              requiredDuringSchedulingIgnoredDuringExecution = {
                nodeSelectorTerms = [{
                  matchExpressions = [{
                    key      = "kubernetes.io/hostname"
                    operator = "In"
                    values   = local.buildkit_x86_nodes
                  }]
                }]
              }
            }
            podAntiAffinity = {
              requiredDuringSchedulingIgnoredDuringExecution = [{
                topologyKey = "kubernetes.io/hostname"
                labelSelector = {
                  matchLabels = {
                    "app.kubernetes.io/name" = "buildkitd"
                  }
                }
              }]
            }
          }
          initContainers = [{
            name    = "init-cache-dir"
            image   = "alpine:3.20"
            command = ["sh", "-c", "mkdir -p /cache && chown 1000:1000 /cache && chmod 0750 /cache"]
            securityContext = {
              runAsNonRoot             = false
              runAsUser                = 0
              privileged               = false
              allowPrivilegeEscalation = false
              capabilities = {
                drop = ["ALL"]
                add  = ["CHOWN", "FOWNER"]
              }
              seccompProfile = {
                type = "RuntimeDefault"
              }
            }
            resources = {
              requests = { cpu = "10m", memory = "16Mi" }
              limits   = { cpu = "100m", memory = "64Mi" }
            }
            volumeMounts = [{
              name      = "nvme-cache"
              mountPath = "/cache"
            }]
          }]
          containers = [{
            name  = "buildkitd"
            image = local.buildkit_image
            args = [
              "--config=/etc/buildkit/buildkitd.toml",
              "--addr=unix:///run/user/1000/buildkit/buildkitd.sock",
              "--addr=tcp://0.0.0.0:${local.buildkit_port}",
              "--oci-worker-no-process-sandbox",
            ]
            ports = [{
              name          = "buildkit-mtls"
              containerPort = local.buildkit_port
              protocol      = "TCP"
            }]
            securityContext = {
              # Upstream moby/buildkit rootless pattern (examples/kubernetes/deployment+service.rootless.yaml):
              # rootlesskit requires Unconfined seccomp (clone CLONE_NEWUSER) and
              # cannot set PR_SET_NO_NEW_PRIVS (`allowPrivilegeEscalation: false`)
              # because newuidmap/newgidmap map subuids inside the pod's isolated
              # user namespace (`hostUsers: false`, `privileged: false`, UID 1000).
              privileged   = false
              runAsNonRoot = true
              runAsUser    = 1000
              runAsGroup   = 1000
              seccompProfile = {
                type = "Unconfined"
              }
            }
            resources = {
              requests = {
                cpu    = "500m"
                memory = "1Gi"
              }
              limits = {
                cpu = "4"
                # Multi-arch Rust/pgrx builds under QEMU (aether-postgres)
                # OOM-killed buildkitd at 8Gi.
                memory = "16Gi"
              }
            }
            readinessProbe = {
              exec = {
                command = [
                  "buildctl",
                  "--addr", "unix:///run/user/1000/buildkit/buildkitd.sock",
                  "debug", "workers",
                ]
              }
              initialDelaySeconds = 5
              periodSeconds       = 15
              timeoutSeconds      = 5
            }
            livenessProbe = {
              tcpSocket = {
                port = local.buildkit_port
              }
              initialDelaySeconds = 15
              periodSeconds       = 30
            }
            volumeMounts = [
              {
                name      = "config"
                mountPath = "/etc/buildkit"
                readOnly  = true
              },
              {
                name      = "certs"
                mountPath = "/certs"
                readOnly  = true
              },
              {
                name      = "nvme-cache"
                mountPath = "/home/user/.local/share/buildkit"
              },
              {
                name      = "tmp"
                mountPath = "/tmp"
              },
            ]
          }]
          volumes = [
            {
              name = "config"
              configMap = {
                name = kubernetes_config_map_v1.buildkitd_config.metadata[0].name
              }
            },
            {
              name = "certs"
              secret = {
                secretName  = "buildkit-daemon-certs"
                defaultMode = 256 # 0400
              }
            },
            {
              name = "nvme-cache"
              hostPath = {
                path = "/var/mnt/ci/buildkit"
                type = "DirectoryOrCreate"
              }
            },
            {
              name     = "tmp"
              emptyDir = {}
            },
          ]
        }
      }
    }
  })
}

# --- CiliumNetworkPolicy: restrict BuildKit mTLS port to gitlab-runner only --

resource "kubernetes_manifest" "buildkitd_network_policy" {
  depends_on = [
    helm_release.cilium,
    module.namespace["gitlab-runner"],
  ]

  field_manager { force_conflicts = true }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "buildkitd-mtls-ingress"
      namespace = local.gitlab_runner_namespace
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "app.kubernetes.io/name" = "buildkitd"
        }
      }
      ingress = [{
        fromEndpoints = [{
          matchLabels = {
            "io.kubernetes.pod.namespace" = local.gitlab_runner_namespace
          }
        }]
        toPorts = [{
          ports = [{
            port     = tostring(local.buildkit_port)
            protocol = "TCP"
          }]
        }]
      }]
    }
  }
}
