# =============================================================================
# Renovate — Self-Hosted Dependency Update Bot (Nix, OpenTofu, Helm, k8s)
# =============================================================================
# Runs as a Kubernetes CronJob scanning all GitLab `so/*` repositories
# (`requireConfig = "optional"`). Holds a Maintainer-scoped GitLab group access
# token so minor/patch/pin/digest MRs automerge via GitLab MWPS once CI passes;
# major bumps stay manual, and `so/aether` pins `automerge = false` in its own
# `renovate.json` so live infrastructure changes always get human review.
#
# Secret prerequisite in OpenBao:
#   kv/aether/kubernetes/renovate/gitlab  ->  { token = "<glpat-...>" }

locals {
  renovate_ns         = local.namespaces["renovate"]
  renovate_image      = "ghcr.io/renovatebot/renovate:45.30.9-full"
  renovate_tofu_image = "ghcr.io/opentofu/opentofu:1.12.3"
  renovate_labels = {
    "app.kubernetes.io/name"       = "renovate"
    "app.kubernetes.io/managed-by" = "OpenTofu"
  }
}

resource "kubectl_manifest" "renovate_gitlab_secret" {
  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "renovate-gitlab"
      namespace = local.renovate_ns
      labels    = local.renovate_labels
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        kind = "SecretStore"
        name = "openbao"
      }
      target = {
        name           = "renovate-gitlab"
        creationPolicy = "Owner"
      }
      data = [
        {
          secretKey = "RENOVATE_TOKEN"
          remoteRef = {
            key      = "${local.eso_secret_path_prefix}/${local.renovate_ns}/gitlab"
            property = "token"
          }
        },
      ]
    }
  })
}

resource "kubernetes_secret_v1" "renovate_registry" {
  metadata {
    name      = "renovate-registry"
    namespace = local.renovate_ns
    labels    = local.renovate_labels
  }

  data = {
    GITLAB_REGISTRY_USER  = local.secrets["gitlab.registry_pull_user"]
    GITLAB_REGISTRY_TOKEN = local.secrets["gitlab.registry_pull_token"]
  }
}

resource "kubernetes_config_map_v1" "renovate_step_ca_root" {
  metadata {
    name      = "renovate-step-ca-root"
    namespace = local.renovate_ns
    labels    = local.renovate_labels
  }

  data = {
    "ca.crt" = local.step_ca_root_pem
  }
}

resource "kubernetes_config_map_v1" "renovate_config" {
  metadata {
    name      = "renovate-config"
    namespace = local.renovate_ns
    labels    = local.renovate_labels
  }

  data = {
    "config.js" = <<-JS
      module.exports = {
        platform: 'gitlab',
        endpoint: 'https://gitlab.home.shdr.ch/api/v4',
        autodiscover: true,
        autodiscoverFilter: ['so/*'],
        onboarding: false,
        requireConfig: 'optional',
        extends: ['config:recommended', ':dependencyDashboard', ':semanticCommits'],
        labels: ['dependencies', 'renovate'],
        nix: { enabled: true },
        prConcurrentLimit: 10,
        prHourlyLimit: 20,
        binarySource: 'global',
        allowPostUpgradeCommandTemplating: true,
        allowedPostUpgradeCommands: [
          '^tofu -chdir=(?:tofu|tofu/identity|tofu/k8s-platform|tofu/k8s-apps|tofu/home/kestra-flows) providers lock -platform=darwin_arm64 -platform=linux_amd64$',
        ],
        gitAuthor: 'Renovate Bot <renovate@home.shdr.ch>',
        persistRepoData: false,
        hostRules: [
          {
            matchHost: 'registry.gitlab.home.shdr.ch',
            username: process.env.GITLAB_REGISTRY_USER,
            password: process.env.GITLAB_REGISTRY_TOKEN,
          },
        ],
        packageRules: [
          {
            description: 'Automerge minor, patch, pin, and digest updates across so/* once CI passes (so/aether overrides to manual in renovate.json)',
            matchUpdateTypes: ['minor', 'patch', 'pin', 'digest'],
            automerge: true,
            automergeType: 'pr',
            platformAutomerge: true,
          },
          {
            description: 'Keep major updates manual across all so/* repos',
            matchUpdateTypes: ['major'],
            automerge: false,
          },
        ],
      };
    JS
    "nix.conf"  = <<-CONF
      experimental-features = nix-command flakes
    CONF
  }
}

resource "kubernetes_cron_job_v1" "renovate" {
  depends_on = [
    kubectl_manifest.renovate_gitlab_secret,
    kubernetes_secret_v1.renovate_registry,
    kubernetes_config_map_v1.renovate_config,
    kubernetes_config_map_v1.renovate_step_ca_root,
  ]

  metadata {
    name      = "renovate"
    namespace = local.renovate_ns
    labels    = local.renovate_labels
  }

  spec {
    schedule                      = "0 */4 * * *"
    timezone                      = "UTC"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 2
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = local.renovate_labels
      }

      spec {
        # Full autodiscovered so/* pass (~60 repos, ~50-75 s/repo with lockfile artifact updates) needs >1h; stays below the 4h schedule (concurrency_policy Forbid).
        backoff_limit           = 0
        active_deadline_seconds = 7200

        template {
          metadata {
            labels = local.renovate_labels
          }

          spec {
            restart_policy = "Never"
            node_selector  = { "kubernetes.io/arch" = "amd64" }

            security_context {
              run_as_user     = 1000
              run_as_group    = 1000
              run_as_non_root = true
              fs_group        = 1000
              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            init_container {
              name              = "copy-tofu"
              image             = local.renovate_tofu_image
              image_pull_policy = "IfNotPresent"
              command           = ["/bin/sh", "-ec", "cp \"$(command -v tofu)\" /tools/tofu"]

              volume_mount {
                name       = "tools"
                mount_path = "/tools"
              }

              resources {
                requests = {
                  cpu    = "50m"
                  memory = "32Mi"
                }
                limits = {
                  cpu    = "200m"
                  memory = "128Mi"
                }
              }

              security_context {
                allow_privilege_escalation = false
                run_as_non_root            = true
                read_only_root_filesystem  = true
                capabilities {
                  drop = ["ALL"]
                }
              }
            }

            container {
              name              = "renovate"
              image             = local.renovate_image
              image_pull_policy = "IfNotPresent"

              command = ["/bin/sh", "-eu", "-c"]
              args = [
                <<-SH
                  mkdir -p /tmp/home/.config/nix /tmp/renovate /tmp/ca
                  cp /etc/renovate/nix.conf /tmp/home/.config/nix/nix.conf
                  cat /etc/ssl/certs/ca-certificates.crt /etc/renovate-ca/ca.crt > /tmp/ca/ca-certificates.crt
                  export PATH="/tools:$PATH"
                  export SSL_CERT_FILE=/tmp/ca/ca-certificates.crt
                  export GIT_SSL_CAINFO=/tmp/ca/ca-certificates.crt
                  export NIX_SSL_CERT_FILE=/tmp/ca/ca-certificates.crt
                  export NODE_EXTRA_CA_CERTS=/etc/renovate-ca/ca.crt
                  exec renovate
                SH
              ]

              env {
                name  = "HOME"
                value = "/tmp/home"
              }
              env {
                name  = "RENOVATE_BASE_DIR"
                value = "/tmp/renovate"
              }
              env {
                name  = "RENOVATE_CONFIG_FILE"
                value = "/etc/renovate/config.js"
              }
              env {
                name  = "LOG_LEVEL"
                value = "info"
              }
              env {
                name  = "NIX_CONFIG"
                value = "experimental-features = nix-command flakes"
              }
              env {
                name  = "GIT_CONFIG_COUNT"
                value = "1"
              }
              env {
                name  = "GIT_CONFIG_KEY_0"
                value = "safe.directory"
              }
              env {
                name  = "GIT_CONFIG_VALUE_0"
                value = "*"
              }

              env_from {
                secret_ref {
                  name = "renovate-gitlab"
                }
              }
              env_from {
                secret_ref {
                  name = kubernetes_secret_v1.renovate_registry.metadata[0].name
                }
              }

              volume_mount {
                name       = "config"
                mount_path = "/etc/renovate"
                read_only  = true
              }
              volume_mount {
                name       = "step-ca"
                mount_path = "/etc/renovate-ca"
                read_only  = true
              }
              volume_mount {
                name       = "tools"
                mount_path = "/tools"
                read_only  = true
              }
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }

              resources {
                requests = {
                  cpu               = "250m"
                  memory            = "512Mi"
                  ephemeral-storage = "8Gi"
                }
                limits = {
                  cpu    = "2"
                  memory = "3Gi"
                }
              }

              security_context {
                allow_privilege_escalation = false
                run_as_non_root            = true
                capabilities {
                  drop = ["ALL"]
                }
              }
            }

            volume {
              name = "config"
              config_map {
                name = kubernetes_config_map_v1.renovate_config.metadata[0].name
              }
            }
            volume {
              name = "step-ca"
              config_map {
                name = kubernetes_config_map_v1.renovate_step_ca_root.metadata[0].name
              }
            }
            volume {
              name = "tools"
              empty_dir {
                size_limit = "256Mi"
              }
            }
            volume {
              name = "tmp"
              # /tmp holds HOME and RENOVATE_BASE_DIR (repo clones + package/lockfile caches that persist across the whole run); 4Gi was exhausted at 50/60 repos (4.26 GB) on 2026-12-13, so/incidents#825.
              empty_dir {
                size_limit = "16Gi"
              }
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      metadata[0].annotations["kubernetes.io/change-cause"],
      spec[0].job_template[0].spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}
