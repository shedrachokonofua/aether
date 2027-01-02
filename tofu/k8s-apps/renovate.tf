# =============================================================================
# Renovate — Self-Hosted Dependency Update Bot (Nix, OpenTofu, Helm, k8s)
# =============================================================================
# Runs as a Kubernetes CronJob scanning all GitLab `so/*` repositories
# (`requireConfig = "optional"`). Holds a Maintainer-scoped GitLab group access
# token so minor/patch/pin/digest MRs automerge once Renovate sees passing CI
# (`platformAutomerge = false` avoids GitLab MWPS merging before CI starts on
# repos without `only_allow_merge_if_pipeline_succeeds = true`, e.g.
# `so/molecule!55`); major bumps stay manual, and `so/aether` pins
# `automerge = false` in its own `renovate.json` so live infrastructure changes
# always get human review.
#
# Secret prerequisites:
#   kv/aether/kubernetes/renovate/gitlab  ->  { token = "<glpat-...>" } (manual in OpenBao)
#   kv/aether/kubernetes/renovate/github  ->  managed below from SOPS secrets.yml (renovate.github_token)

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

resource "vault_kv_secret_v2" "renovate_github" {
  mount = local.openbao_kv_mount_path
  name  = "${local.eso_secret_path_prefix}/${local.renovate_ns}/github"
  data_json = jsonencode({
    token = local.secrets["renovate.github_token"]
  })
}

resource "kubectl_manifest" "renovate_github_secret" {
  depends_on = [vault_kv_secret_v2.renovate_github]

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "renovate-github"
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
        name           = "renovate-github"
        creationPolicy = "Owner"
      }
      data = [
        {
          secretKey = "GITHUB_COM_TOKEN"
          remoteRef = {
            key      = "${local.eso_secret_path_prefix}/${local.renovate_ns}/github"
            property = "token"
          }
        },
      ]
    }
  })
}

resource "kubernetes_persistent_volume_claim_v1" "renovate_cache" {
  metadata {
    name      = "renovate-cache"
    namespace = local.renovate_ns
    labels    = local.renovate_labels
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd
    resources {
      requests = {
        storage = "40Gi"
      }
    }
  }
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
        includeForks: false,
        onboarding: false,
        requireConfig: 'optional',

        // Performance & persistent PVC caching
        persistRepoData: true,
        repositoryCache: 'enabled',
        optimizeForDisabled: true,
        executionTimeout: 10,
        binarySource: 'global',

        // Baseline & UX
        extends: [
          'config:recommended',
          ':dependencyDashboard',
          ':semanticCommits',
          ':configMigration',
          'abandonments:recommended',
          'helpers:pinGitHubActionDigests',
          'docker:pinDigests',
        ],
        timezone: 'America/Toronto',
        labels: ['dependencies', 'renovate'],
        dependencyDashboardAutoclose: true,
        dependencyDashboardOSVVulnerabilitySummary: 'all',
        gitAuthor: 'Renovate Bot <renovate@home.shdr.ch>',

        // Supply-chain cooldown + immediate OSV security fast-lane
        osvVulnerabilityAlerts: true,
        minimumReleaseAge: '3 days',
        minimumReleaseAgeBehaviour: 'timestamp-optional',
        vulnerabilityAlerts: {
          enabled: true,
          schedule: ['at any time'],
          updateNotScheduled: true,
          minimumReleaseAge: null,
          labels: ['security'],
          prPriority: 10,
        },

        // Noise, concurrency & rebase controls
        prConcurrentLimit: 6,
        branchConcurrentLimit: 8,
        prHourlyLimit: 2,
        commitHourlyLimit: 2,
        rebaseWhen: 'conflicted',
        stopUpdatingLabel: 'stop-updating',
        // Never delegate automerge to GitLab MWPS: on repos where
        // only_allow_merge_if_pipeline_succeeds is false, GitLab merges right
        // after a rebase push before the new pipeline exists (so/molecule!55).
        // With platformAutomerge: false (and default ignoreTests: false),
        // Renovate verifies green CI on the exact head SHA before merging.
        platformAutomerge: false,

        // Ecosystems
        nix: { enabled: true },
        lockFileMaintenance: {
          enabled: true,
          schedule: ['before 6am on monday'],
          updateNotScheduled: false,
          automerge: true,
          automergeType: 'pr',
          platformAutomerge: false,
        },
        gitlabci: {
          registryAliases: {
            '$CI_SERVER_FQDN': 'gitlab.home.shdr.ch',
            'https://$CI_SERVER_FQDN': 'https://gitlab.home.shdr.ch',
          },
        },
        'gitlabci-include': {
          registryAliases: {
            '$CI_SERVER_FQDN': 'gitlab.home.shdr.ch',
            'https://$CI_SERVER_FQDN': 'https://gitlab.home.shdr.ch',
          },
        },

        allowPostUpgradeCommandTemplating: true,
        allowedPostUpgradeCommands: [
          '^tofu -chdir=(?:tofu|tofu/identity|tofu/k8s-platform|tofu/k8s-apps|tofu/home/kestra-flows) providers lock -platform=darwin_arm64 -platform=linux_amd64$',
        ],

        hostRules: [
          {
            matchHost: 'registry.gitlab.home.shdr.ch',
            username: process.env.GITLAB_REGISTRY_USER,
            password: process.env.GITLAB_REGISTRY_TOKEN,
          },
          {
            matchHost: 'gitlab.home.shdr.ch',
            hostType: 'gitlab-tags',
            token: process.env.RENOVATE_TOKEN,
          },
          {
            matchHost: 'api.github.com',
            maxRequestsPerSecond: 3,
          },
        ],

        packageRules: [
          {
            description: 'Enforce strict publish timestamps on public package registries',
            matchDatasources: ['npm', 'crate', 'pypi', 'go'],
            minimumReleaseAgeBehaviour: 'timestamp-required',
          },
          {
            description: 'Group & automerge non-major updates per manager on a quiet twice-weekly window (never via GitLab MWPS; so/aether overrides automerge to false)',
            matchUpdateTypes: ['minor', 'patch', 'pin', 'digest', 'pinDigest'],
            groupName: 'all non-major ({{manager}}) updates',
            groupSlug: 'all-minor-patch-{{manager}}',
            schedule: ['before 6am on monday', 'before 6am on thursday'],
            updateNotScheduled: false,
            automerge: true,
            automergeType: 'pr',
            platformAutomerge: false,
            prPriority: 5,
          },
          {
            description: 'Batch weekly Nix flake input updates strictly inside the Monday window so moving nixpkgs HEAD does not re-trigger CI every 4h (yuba overrides to at any time in so/aether; digest automerge inherits from the non-major rule without enabling automerge on synthetic lockFileMaintenance)',
            matchManagers: ['nix'],
            schedule: ['before 6am on monday'],
            updateNotScheduled: false,
            groupName: 'nix flake inputs',
            groupSlug: 'nix-flake-inputs',
          },
          {
            description: 'Keep first-party internal registry artifacts immediate in their own group so they never inherit external batch schedules',
            matchPackageNames: ['/^registry\\.gitlab\\.home\\.shdr\\.ch\\//'],
            minimumReleaseAge: null,
            schedule: ['at any time'],
            updateNotScheduled: true,
            groupName: 'internal ({{manager}}) artifacts',
            groupSlug: 'internal-{{manager}}',
          },
          {
            description: 'Keep yuba flake input immediate (Renovate Nix extractor sets depName=yuba, packageName=https://github.com/shedrachokonofua/yuba)',
            matchManagers: ['nix'],
            matchDepNames: ['yuba'],
            minimumReleaseAge: null,
            schedule: ['at any time'],
            updateNotScheduled: true,
            groupName: 'yuba',
            groupSlug: 'yuba',
          },
          {
            description: 'Do not digest-pin mutable internal registry tags in Helm values.yaml (avoids self-triggering CI loops on chart default :latest/:main)',
            matchManagers: ['helm-values'],
            matchDatasources: ['docker'],
            matchPackageNames: ['/^registry\\.gitlab\\.home\\.shdr\\.ch\\//'],
            pinDigests: false,
          },
          {
            description: 'Do not update these self images in Helm values.yaml (a self digest merge can start another image build)',
            matchManagers: ['helm-values'],
            matchDatasources: ['docker'],
            matchPackageNames: [
              'registry.gitlab.home.shdr.ch/so/delphi/delphi',
              'registry.gitlab.home.shdr.ch/so/meridian/main',
              'registry.gitlab.home.shdr.ch/so/frame-gallery',
            ],
            enabled: false,
          },
          {
            description: 'Keep major updates manual across all so/* repos at lower priority than automerged groups',
            matchUpdateTypes: ['major'],
            automerge: false,
            prPriority: -5,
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
    kubectl_manifest.renovate_github_secret,
    kubernetes_secret_v1.renovate_registry,
    kubernetes_persistent_volume_claim_v1.renovate_cache,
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
              run_as_user            = 1000
              run_as_group           = 1000
              run_as_non_root        = true
              fs_group               = 1000
              fs_group_change_policy = "OnRootMismatch"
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
                  mkdir -p /tmp/home/.config/nix /cache/base /cache/renovate /tmp/ca
                  # Reclaim legacy persisted HOME (moved to ephemeral /tmp/home); u+w handles read-only caches (e.g. Go modules).
                  if [ -d /cache/home ]; then
                    echo "Reclaiming legacy /cache/home"
                    du -sh /cache/home 2>/dev/null || true
                    chmod -R u+w /cache/home 2>/dev/null || true
                    rm -rf /cache/home
                  fi
                  # Prune repo clones not fetched in >14 days (deleted/renamed/archived repos).
                  if [ -d /cache/base/repos ]; then
                    find /cache/base/repos -type d -name .git -prune | while IFS= read -r gitdir; do
                      marker="$gitdir/FETCH_HEAD"
                      [ -e "$marker" ] || marker="$gitdir/HEAD"
                      if [ -e "$marker" ] && [ -n "$(find "$marker" -maxdepth 0 -mtime +14 2>/dev/null)" ]; then
                        repo_dir="$${gitdir%/.git}"
                        case "$repo_dir" in
                          /cache/base/repos/*)
                            echo "Pruning stale repo clone: $repo_dir"
                            chmod -R u+w "$repo_dir" 2>/dev/null || true
                            rm -rf "$repo_dir"
                            ;;
                        esac
                      fi
                    done
                  fi
                  # Keep >=30% PVC headroom even if repo clones or cacache grow past TTL.
                  cache_pct="$(df -Pk /cache | awk 'NR==2 {sub(/%$/, "", $5); print $5}')"
                  echo "renovate-cache before run: $${cache_pct}% used"
                  if [ "$${cache_pct:-0}" -ge 70 ]; then
                    echo "renovate-cache >= 70% ($${cache_pct}%); resetting /cache/base"
                    chmod -R u+w /cache/base 2>/dev/null || true
                    rm -rf /cache/base
                    mkdir -p /cache/base
                    cache_pct="$(df -Pk /cache | awk 'NR==2 {sub(/%$/, "", $5); print $5}')"
                    echo "renovate-cache after /cache/base reset: $${cache_pct}% used"
                  fi
                  if [ "$${cache_pct:-0}" -ge 70 ]; then
                    echo "renovate-cache still >= 70% ($${cache_pct}%); resetting /cache/renovate"
                    chmod -R u+w /cache/renovate 2>/dev/null || true
                    rm -rf /cache/renovate
                    mkdir -p /cache/renovate
                    cache_pct="$(df -Pk /cache | awk 'NR==2 {sub(/%$/, "", $5); print $5}')"
                    echo "renovate-cache after /cache/renovate reset: $${cache_pct}% used"
                  fi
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
                value = "/cache/base"
              }
              env {
                name  = "RENOVATE_CACHE_DIR"
                value = "/cache/renovate"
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
                  name = "renovate-github"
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
                name       = "cache"
                mount_path = "/cache"
              }
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }

              resources {
                requests = {
                  cpu               = "250m"
                  memory            = "512Mi"
                  ephemeral-storage = "4Gi"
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
              name = "cache"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim_v1.renovate_cache.metadata[0].name
              }
            }
            volume {
              name = "tmp"
              # /tmp holds ephemeral HOME toolchain caches (npm/go/cargo/nix) for one full ~60-repo pass; sized with headroom after 4Gi filled on 2026-12-13 (so/incidents#825).
              empty_dir {
                size_limit = "12Gi"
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
