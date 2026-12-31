# =============================================================================
# Namespace contract registry (54 live namespaces)
# =============================================================================
# Single writer for aether.shdr.ch/* contract labels. Per-app namespace
# resources are retired via moved/import blocks in namespace_adoption.tf.

locals {
  namespace_contract_specs = {
    "pop" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "critical"
      exposure                = "public"
      create_s3_backup_secret = false
      description             = "Pop static-site hosting platform"
      source_file             = "tofu/home/kubernetes/pop.tf"
      registry_access         = "gitlab"
      hostnames               = ["pop.home.shdr.ch", "*.pop.home.shdr.ch", "*.home.shdr.ch", "shdr.ch"]
    }

    "aether-k8s-arch-labeler" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Legacy arch-labeler webhook (Phase 2 delete)",
      source_file             = "tofu/home/kubernetes/aether_k8s_arch_labeler.tf"
      extra_labels = {
        "app.kubernetes.io/name" = "aether-k8s-arch-labeler"
      }
    }
    "aether-k8s-node-remediator" = {
      tier                    = "platform",
      owner                   = "node-remediator",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Node remediation controller (adopt split-brain)",
      source_file             = "tofu/home/kubernetes/node_remediation.tf"
      extra_labels = {
        "app.kubernetes.io/name" = "aether-k8s-node-remediator"
      }
    }
    "ai-serving" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "GPU-backed AI serving: ComfyUI and llama-swap"
      egress                  = "internet"
      registry_access         = "github"
      hostnames = [
        "comfyui.home.shdr.ch",
        "llama-swap.home.shdr.ch",
      ]
      extra_labels = {
        "aether.shdr.ch/arch"                = "amd64"
        "goldilocks.fairwinds.com/enabled"   = "true"
        "istio.io/dataplane-mode"            = "ambient"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "assay" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "critical"
      exposure                = "internal"
      create_s3_backup_secret = true
      description             = "Personal finance ingestion and review API"
      source_file             = "tofu/home/kubernetes/assay.tf"
      egress                  = "internet"
      registry_access         = "gitlab"
      hostnames = [
        "assay.home.shdr.ch",
      ]
      extra_labels = {
        "aether.shdr.ch/arch"                = "amd64"
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "frame-gallery" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "none"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/frame_gallery.tf"
      # Restricted egress allowlist covers cluster services and the Pixoo LAN.
      egress          = "allowlist"
      registry_access = "gitlab"
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "pharos" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "critical"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Pharos personal EPUB library (source-grounded local-model reading, MCP)"
      source_file             = "tofu/home/kubernetes/pharos.tf"
      # Cluster LiteLLM, the LAN-resolved Keycloak issuer, and Open Library for book covers
      # (openlibrary.org, covers.openlibrary.org and the *.archive.org hosts they redirect to).
      # Declared intent only: no CiliumNetworkPolicy in pharos.tf enforces this list yet.
      egress          = "allowlist"
      registry_access = "gitlab"
      hostnames = [
        "pharos.home.shdr.ch",
      ]
      extra_labels = {
        "aether.shdr.ch/arch"              = "amd64"
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "delphi" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "critical"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Delphi unified Search, Agent RAG, Associative Graph, Decision-Model Judge, and Personal Recommend platform (so/delphi)"
      source_file             = "tofu/k8s-apps/delphi.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      hostnames = [
        "delphi.home.shdr.ch",
      ]
      extra_labels = {
        "aether.shdr.ch/arch"              = "amd64"
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "helios" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "standard"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Helios car-sales storefront and admin panel (so/helios, built by Cicada)"
      source_file             = "tofu/home/kubernetes/helios.tf"
      # The helios-cnpg cluster and SeaweedFS (s3.seaweed.home.shdr.ch) for
      # photos. Declared intent only: no CiliumNetworkPolicy enforces it yet.
      egress          = "allowlist"
      registry_access = "gitlab"
      # Reached publicly as helios.shdr.ch: the home gateway's :9444 handler
      # authenticates through oauth2-proxy and forwards with this Host.
      hostnames = [
        "helios.home.shdr.ch",
      ]
      extra_labels = {
        "aether.shdr.ch/arch"              = "amd64"
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }

    "mingus" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "standard"
      exposure                = "none"
      create_s3_backup_secret = false
      description             = "Mingus in-cluster music matching API, Postgres catalog, and ingestion queues (so/mingus)"
      source_file             = "tofu/k8s-apps/mingus.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      extra_labels = {
        "aether.shdr.ch/arch"              = "amd64"
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }

    "turmeric" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "standard"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Turmeric self-hosted product analytics and session intelligence (so/turmeric)"
      source_file             = "tofu/home/kubernetes/turmeric.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      hostnames = [
        "turmeric.home.shdr.ch",
      ]
      extra_labels = {
        "aether.shdr.ch/arch"              = "amd64"
        "goldilocks.fairwinds.com/enabled" = "true"
        "istio.io/dataplane-mode"          = "ambient"
      }
    }
    "agent-sandbox-system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Agent Sandbox controller",
      source_file             = "tofu/home/kubernetes/agent_sandbox.tf"
    }
    "ceph-csi-cephfs" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/ceph_csi_fs.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "cert-manager" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/cert_manager.tf"
      extra_labels = {
        "name" = "cert-manager"
      }
    }
    "cilium-secrets" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Cilium structural namespace"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "Helm"
        "app.kubernetes.io/part-of"    = "cilium"
        "helm.sh/chart"                = "cilium-${local.cilium_version}"
      }
      extra_annotations = {
        "meta.helm.sh/release-name"      = "cilium"
        "meta.helm.sh/release-namespace" = "kube-system"
      }
    }
    "cnpg-system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/cnpg.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "restricted"
        "pod-security.kubernetes.io/audit"   = "restricted"
        "pod-security.kubernetes.io/warn"    = "restricted"
      }
    }
    "coder" = {
      tier                    = "agent",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/coder.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "coder.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "sourcegull" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Sourcegull self-hosted code search, indexing the so/ GitLab group",
      source_file             = "tofu/home/kubernetes/sourcegull.tf",
      egress                  = "internet",
      registry_access         = "github",
      hostnames = [
        "sourcegull.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "cloud-audit" = {
      # vigil — cloud control-plane audit forwarder (vigil repo PLAN.md §6).
      # Egress-controlled tier by design; cursor PVC contents are rebuildable.
      tier                    = "agent",
      owner                   = "platform",
      backup                  = "none",
      exposure                = "none",
      criticality             = "normal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/cloud_audit.tf",
      extra_annotations = {
        "aether.shdr.ch/data" = "rebuildable"
      }
    }
    "cicada" = {
      tier                    = "app",
      owner                   = "cicada",
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Cicada v2 software factory (dedicated cicada-cnpg ledger)",
      source_file             = "tofu/k8s-apps/cicada.tf",
      registry_access         = "gitlab",
      hostnames = [
        "cicada.home.shdr.ch",
      ],
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "cicada"
      }
    }

    "colony" = {
      tier  = "guest",
      owner = "colony",
      # critical (daily) not standard (weekly): the colonyd SQLite volume is
      # the factory's entire memory (scopes, tasks, runs, audit ledger), and
      # the 2026-08-17 namespace deletion proved in-namespace snapshots die
      # with the namespace - cadence is the only cheap mitigation until
      # off-cluster backup exists.
      backup                  = "critical",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Retired Colony; SQLite data and daily snapshots retained"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "colony"
      }
    }
    "daimyo-system" = {
      tier                    = "platform",
      owner                   = "daimyo",
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Daimyo agent control plane (spec §18.1)"
      source_file             = "tofu/home/kubernetes/daimyo.tf"
      registry_access         = "gitlab"
      hostnames = [
        "daimyo.home.shdr.ch",
      ]
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
      }
    }
    "daimyo-dev" = {
      tier                    = "sandbox",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Disposable Postgres, NATS and S3 for Daimyo workspace tests"
      source_file             = "tofu/home/kubernetes/daimyo_dev.tf"
      registry_access         = "dockerhub"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
        # The sandbox default is restricted, which the official postgres:17
        # image cannot satisfy (it must start as root to initdb). Baseline is
        # what the other namespaces running stock images enforce.
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "org-personal" = {
      tier                    = "guest",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Daimyo org-personal CRDs (spec §6.1)"
      source_file             = "tofu/home/kubernetes/daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
      }
    }
    "org-seven30" = {
      tier                    = "guest",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Daimyo org-seven30 CRDs (spec §6.1)"
      source_file             = "tofu/home/kubernetes/daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
      }
    }
    "org-qa" = {
      tier                    = "guest",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Daimyo org-qa CRDs (e2e test campaign, spec §6.1)"
      source_file             = "tofu/home/kubernetes/daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
      }
    }
    "daimyo-memory-eval" = {
      tier                    = "app",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Daimyo memory eval: nightly run and the issuer org qa trusts for its throwaway persons"
      source_file             = "tofu/home/kubernetes/daimyo_memory_eval.tf"
      registry_access         = "gitlab"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
      }
    }
    "personal-tasks" = {
      tier                    = "sandbox",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Daimyo personal task pods (Kata, spec §18.1)"
      source_file             = "tofu/home/kubernetes/daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
        # kyverno.tf namespace_resourcequota_sandbox_dev: dev-agent sessions
        # (4 CPU limits) share this namespace with orion's sessions and
        # Cicada's writers, lenses and ci_exec build sandboxes.
        "aether.shdr.ch/quota-profile" = "sandbox-dev"
      }
      extra_annotations = {
        # Mirrors namespace_resourcequota_sandbox_dev (kyverno.tf). The CEL
        # GeneratingPolicy only re-evaluates on namespace CREATE/UPDATE, so
        # bump this alongside any quota change to force the sync.
        "aether.shdr.ch/quota-rev" = "cpu28-96.mem64-144.pods60.pvc100.r3"
      }
    }
    "seven30-tasks" = {
      tier                    = "sandbox",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Daimyo seven30 task pods (Kata, spec §18.1)"
      source_file             = "tofu/home/kubernetes/daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
        # kyverno.tf namespace_resourcequota_sandbox_large: Cicada's build
        # sandboxes for seven30 repositories (daimyo_cicada_orgs).
        "aether.shdr.ch/quota-profile" = "sandbox-large"
      }
      extra_annotations = {
        # Mirrors namespace_resourcequota_sandbox_large (kyverno.tf).
        "aether.shdr.ch/quota-rev" = "cpu20-32.mem40-64.pods30.pvc50.r1"
      }
    }
    "qa-tasks" = {
      tier                    = "sandbox",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Daimyo qa task pods (Kata, e2e test campaign, spec §18.1)"
      source_file             = "tofu/home/kubernetes/daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
      }
    }
    "daimyo-conformance" = {
      tier                    = "sandbox",
      owner                   = "daimyo",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Daimyo agent conformance-kit pods (Kata, unprivileged CI attestation)"
      source_file             = "tofu/home/kubernetes/daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "daimyo"
      }
    }
    "colony-sandboxes" = {
      tier                    = "sandbox",
      owner                   = "colony",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Colony sandboxes"
      extra_labels = {
        "app.kubernetes.io/component"  = "agent-sandbox"
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/name"       = "colony-sandboxes"
        "app.kubernetes.io/part-of"    = "colony"
        "colony.shdr.ch/purpose"       = "agent-sandboxes"
      }
    }
    # Retain legacy namespaces and their PVCs after Colony retirement.
    "colony-dev" = {
      tier                    = "guest",
      owner                   = "colony",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Legacy Colony namespace; pending teardown"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "colony"
      }
    }
    "colony-sandboxes-dev" = {
      tier                    = "sandbox",
      owner                   = "colony",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Legacy Colony sandboxes namespace; pending teardown"
      extra_labels = {
        "app.kubernetes.io/component"  = "agent-sandbox"
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/name"       = "colony-sandboxes"
        "app.kubernetes.io/part-of"    = "colony"
        "colony.shdr.ch/purpose"       = "agent-sandboxes"
      }
    }
    "dawarich" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/dawarich.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "dawarich.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "default" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Gateway residue namespace"
    }
    "descheduler" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/descheduler.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "restricted"
      }
    }
    "deskplane" = {
      tier                    = "agent",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/deskplane.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "desktop.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "external-secrets" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/external_secrets.tf",
      registry_access         = "github",
      extra_labels = {
        "app.kubernetes.io/managed-by"       = "Helm"
        "app.kubernetes.io/name"             = "external-secrets"
        "pod-security.kubernetes.io/enforce" = "restricted"
      }
    }
    "games" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "lan-vip",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/game_server.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      },
      extra_annotations = {
        "aether.shdr.ch/data" = "rebuildable"
      }
    }
    "gitlab-agent" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/gitlab_agent.tf"
      extra_labels = {
        "name" = "gitlab-agent"
      }
    }
    "gitlab-runner" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/gitlab_runner.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
      extra_annotations = {
        # Mirrors namespace_resourcequota_gitlab_runner (kyverno.tf). The CEL
        # GeneratingPolicy only re-evaluates on namespace CREATE/UPDATE, not on
        # policy edits or downstream deletes (confirmed 2026-08-01/03), so bump
        # this alongside any quota change to force the sync.
        "aether.shdr.ch/runner-quota-rev" = "cpu18-34.mem24-40.eph96-264.r3"
      }
    }
    "globalping" = {
      tier                    = "guest",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/globalping.tf",
      egress                  = "internet",
      registry_access         = "dockerhub",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
        "pod-security.kubernetes.io/audit"   = "privileged"
        "pod-security.kubernetes.io/warn"    = "privileged"
        "goldilocks.fairwinds.com/enabled"   = "false"
      }
    }
    "goldilocks" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/goldilocks.tf",
      hostnames = [
        "goldilocks.home.shdr.ch",
      ]
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "restricted"
      }
    }
    "headlamp" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "internal"
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/headlamp.tf",
      hostnames = [
        "headlamp.home.shdr.ch",
      ]
      extra_labels = {
        "name" = "headlamp"
      }
    }
    "immich" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/immich.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "immich.home.shdr.ch",
        "immichframe.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "kestra" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = true,
      description             = "Kestra OSS automation plane (Inquest + platform workflows)",
      source_file             = "tofu/home/kubernetes/kestra.tf",
      egress                  = "allowlist",
      registry_access         = "dockerhub",
      hostnames = [
        "kestra.home.shdr.ch",
      ],
      extra_labels = {
        "aether.shdr.ch/arch"                = "amd64"
        "pod-security.kubernetes.io/enforce" = "baseline"
        "goldilocks.fairwinds.com/enabled"   = "true"
      }
    }
    "mnemo" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = true,
      source_file             = "tofu/home/kubernetes/mnemo.tf",
      egress                  = "allowlist",
      registry_access         = "gitlab"
      hostnames = [
        "mnemo.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "instacart-mcp" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Instacart.ca shopping MCP (nodriver + mnemo OTP)"
      source_file             = "tofu/home/kubernetes/instacart_mcp.tf"
      egress                  = "internet"
      registry_access         = "gitlab"
      hostnames               = ["instacart-mcp.home.shdr.ch"]
      extra_labels = {
        "aether.shdr.ch/arch"                = "amd64"
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "mcp" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Third-party MCP tool servers, each its own Deployment, reached only by Meridian and LiteLLM"
      source_file             = "tofu/home/kubernetes/mcp.tf"
      egress                  = "internet"
      registry_access         = "gitlab"
      hostnames               = ["espn-mcp.home.shdr.ch"]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "minos" = {
      tier  = "guest",
      owner = "minos",
      # critical (daily) not standard (weekly): the waitlist SQLite volume is
      # irreplaceable signup contact data - tiny, but it IS the product's
      # Stage-1 asset.
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Minos sibling repo workloads (pre-send contact QA landing + waitlist)",
      source_file             = "tofu/home/kubernetes/minos.tf",
      hostnames = [
        "minos.home.shdr.ch",
      ],
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "minos"
      }
    }
    "jupyter" = {
      tier                    = "agent",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = true,
      source_file             = "tofu/home/kubernetes/jupyter.tf",
      egress                  = "allowlist"
      registry_access         = "none"
      hostnames = [
        "jupyter.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "istio-system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/istio.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "karakeep" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/karakeep.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "karakeep.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "kube-node-lease" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      registry_access         = ""
      description             = "Kubernetes structural namespace"
    }
    "kube-public" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      registry_access         = ""
      description             = "Kubernetes structural namespace"
    }
    "kube-system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      registry_access         = ""
      description             = "Kubernetes system namespace",
      hostnames = [
        "hubble.home.shdr.ch",
      ],
      extra_labels = {
        "aether.shdr.ch/gateway-access" = "internal"
      }
    }
    "kyverno" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      registry_access         = ""
      source_file             = "tofu/home/kubernetes/kyverno.tf"
      extra_labels = {
        "name" = "kyverno"
      }
    }
    "litellm" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = true,
      source_file             = "tofu/home/kubernetes/litellm.tf",
      egress                  = "allowlist",
      registry_access         = "gitlab"
      hostnames = [
        "litellm.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "openwebui" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "critical"
      exposure                = "internal"
      create_s3_backup_secret = true
      source_file             = "tofu/home/kubernetes/openwebui.tf"
      egress                  = "allowlist"
      registry_access         = "github"
      hostnames = [
        "openwebui.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "matrix" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/matrix.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "matrix.home.shdr.ch",
        "element.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "jellyfin" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "public",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/jellyfin.tf",
      # Enforced by the jellyfin CiliumNetworkPolicy: home gateway and the
      # internet on TCP 443 only.
      egress          = "internet",
      registry_access = "dockerhub",
      hostnames = [
        "jellyfin.home.shdr.ch",
        "tv.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "media" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Shared media automation stack"
      registry_access         = "dockerhub",
      # nextExplorer is stopped. To bring it back, restore files.home.shdr.ch
      # here and set nextexplorer_enabled to true in ../k8s-apps/nextexplorer.tf.
      hostnames = [
        "aiostreams.home.shdr.ch",
        "aiometadata.home.shdr.ch",
        "lidarr.home.shdr.ch",
        "prowlarr.home.shdr.ch",
        "radarr.home.shdr.ch",
        "sabnzbd.home.shdr.ch",
        "sonarr.home.shdr.ch",
        "stremthru.home.shdr.ch",
        "tuliprox.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "remux" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Remux media server; its internet traffic leaves through a ProtonVPN sidecar"
      source_file             = "tofu/home/kubernetes/remux.tf",
      egress                  = "internet",
      registry_access         = "github",
      # Remux is stopped. To bring it back, restore
      # hostnames = ["remux.home.shdr.ch"] here and set remux_enabled to true
      # in ../k8s-apps/remux.tf.
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
        # The VPN sidecar needs NET_ADMIN, which baseline forbids.
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "qbittorrent" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/qbittorrent.tf",
      egress                  = "internet",
      registry_access         = "github",
      hostnames = [
        "qbittorrent.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "seshi" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Seshi coding-agent session store (sessions in SeaweedFS bucket seshi)"
      source_file             = "tofu/home/kubernetes/seshi.tf"
      egress                  = "allowlist"
      registry_access         = "none"
      hostnames               = ["seshi.home.shdr.ch"]
    }
    "siren" = {
      tier                    = "app"
      owner                   = "siren"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Siren - self-deployed from its own repo CI; SQLite backups via in-chart CronJob"
      source_file             = "tofu/home/kubernetes/siren.tf"
      egress                  = "internet"
      registry_access         = "none"
      hostnames = [
        "api.siren.home.shdr.ch",
        "mcp.siren.home.shdr.ch",
      ]
      extra_labels = {
        "aether.shdr.ch/arch"                = "amd64"
        "goldilocks.fairwinds.com/enabled"   = "true"
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "medik8s-leases" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Medik8s operator lease namespace"
    }
    "miniflux" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/miniflux.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "miniflux.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "nextcloud" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "critical",
      exposure                = "public",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/nextcloud.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "nextcloud.home.shdr.ch",
        "nextcloud.shdr.ch",
        "onlyoffice.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "node-healthcheck-operator-system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Node healthcheck operator",
      source_file             = "tofu/home/kubernetes/node_remediation.tf"
      extra_labels = {
        "app.kubernetes.io/component" = "controller-manager"
        "app.kubernetes.io/name"      = "node-healthcheck-operator"
      }
    }
    "open-design" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/open_design.tf",
      hostnames = [
        "open-design.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "osemu-ehis-farms" = {
      tier                    = "guest",
      owner                   = "osemu-ehis-farms",
      backup                  = "critical",
      exposure                = "tunnel",
      create_s3_backup_secret = false,
      description             = "Client WordPress site"
      registry_access         = "dockerhub",
      hostnames = [
        "osemuehisfarms.com",
        "www.osemuehisfarms.com",
        "osemuehisfarms.home.shdr.ch",
      ],
      extra_labels = {
        "aether.shdr.ch/gateway-access"    = "internal"
        "goldilocks.fairwinds.com/enabled" = "true"
        "istio.io/dataplane-mode"          = "ambient"
      }
    }
    "bentopdf" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/bentopdf.tf"
      registry_access         = "dockerhub"
      hostnames = [
        "bentopdf.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "antigravity" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/antigravity.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      hostnames = [
        "antigravity.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "muse" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/muse.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      hostnames = [
        "muse.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "grok" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/grok.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      hostnames = [
        "grok.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "claude" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/claude.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      hostnames = [
        "claude.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "memos" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "standard"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/memos.tf"
      registry_access         = "dockerhub"
      hostnames = [
        "memos.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "orion" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "critical"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/orion.tf"
      registry_access         = "gitlab"
      hostnames = [
        "home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "snapotter" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "standard"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/snapotter.tf"
      registry_access         = "github"
      hostnames = [
        "snapotter.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "searxng" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/searxng.tf"
      registry_access         = "dockerhub"
      hostnames = [
        "searxng.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    # Google Flights MCP server for the trip-planner Daimyo agent. Stateless;
    # reached only from Daimyo task pods (daimyo_tasks_egress).
    "fli" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "none"
      create_s3_backup_secret = false
      source_file             = "tofu/home/kubernetes/trip_planner.tf"
      registry_access         = "github"
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "vaultwarden" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "critical",
      exposure                = "internal",
      create_s3_backup_secret = true,
      source_file             = "tofu/home/kubernetes/vaultwarden.tf",
      egress                  = "internal",
      registry_access         = "dockerhub",
      hostnames = [
        "vaultwarden.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "sandboxes" = {
      tier                    = "sandbox",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/agent_sandbox.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce"         = "restricted"
        "pod-security.kubernetes.io/enforce-version" = "latest"
        "pod-security.kubernetes.io/warn"            = "restricted"
        "pod-security.kubernetes.io/audit"           = "restricted"
      }
    }
    "shdrch" = {
      tier                    = "guest",
      owner                   = "shdrch",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      description             = "Sibling shdrch workloads"
      extra_labels = {
        "app.kubernetes.io/name" = "shdrch"
      }
    }
    "gpu-system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/nvidia.tf",
      registry_access         = "dockerhub",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "observability" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/otel_collector.tf",
      registry_access         = "dockerhub",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "grafana" = {
      tier                    = "platform"
      owner                   = "aether"
      backup                  = "critical"
      exposure                = "internal"
      create_s3_backup_secret = true
      description             = "Grafana dashboards and unified alerting over ClickHouse"
      source_file             = "tofu/home/kubernetes/grafana.tf"
      egress                  = "allowlist"
      registry_access         = "dockerhub"
      hostnames = [
        "grafana.home.shdr.ch",
      ]
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "hyperdx" = {
      tier                    = "platform"
      owner                   = "aether"
      backup                  = "standard"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "HyperDX (ClickStack UI) over the monitoring-stack ClickHouse"
      source_file             = "tofu/home/kubernetes/hyperdx.tf"
      registry_access         = "dockerhub"
      hostnames = [
        "hyperdx.home.shdr.ch",
      ]
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "baseline"
      }
    }
    "system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/ceph_csi.tf",
      registry_access         = "dockerhub",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "temporal" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/temporal.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "temporal.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "tetragon" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/security_observability.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "trivy-system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "none",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/security_observability.tf",
      extra_labels = {
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
    "ups-management" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/ups.tf",
      egress                  = "internal",
      registry_access         = "dockerhub"
      hostnames = [
        "peanut.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "vc-seven30" = {
      tier                    = "tenant",
      owner                   = "seven30",
      backup                  = "standard",
      exposure                = "public",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/vcluster.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "*.seven30.xyz",
        "seven30.xyz",
      ]
    }
    "wasmcloud-system" = {
      tier                    = "platform",
      owner                   = "aether",
      backup                  = "none",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/wasmcloud.tf"
      hostnames = [
        "hello-wasm.home.shdr.ch",
      ]
      extra_labels = {
        "name" = "wasmcloud-system"
      }
    }
    "yourspotify" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      source_file             = "tofu/home/kubernetes/yourspotify.tf",
      registry_access         = "dockerhub",
      hostnames = [
        "your-spotify.home.shdr.ch",
        "your-spotify-api.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "acta" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Personal browser, search, and YouTube history archive with hybrid pgvector search, read-only SQL, and MCP",
      source_file             = "tofu/home/kubernetes/acta.tf",
      registry_access         = "gitlab",
      hostnames = [
        "acta.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "osprey" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "none"
      create_s3_backup_secret = false
      description             = "Upstream package intelligence & version-pinned docs MCP server (Go + aether-postgres:19.0 + Delphi)"
      source_file             = "tofu/k8s-apps/osprey.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "x-bridge" = {
      tier                    = "app",
      owner                   = "aether",
      backup                  = "standard",
      exposure                = "internal",
      create_s3_backup_secret = false,
      description             = "Read-only X/Twitter bridge driving a Deskplane chrome-cdp session",
      source_file             = "tofu/home/kubernetes/x_bridge.tf",
      registry_access         = "gitlab",
      hostnames = [
        "x-bridge.home.shdr.ch",
      ],
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "meridian" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Meridian MCP and skills gateway: one address for many MCP servers and skill sources, with per-caller access"
      source_file             = "tofu/home/kubernetes/meridian.tf"
      # The sources it fronts (Pharos so far), Daimyo's issuer for token keys, and the OTLP
      # collector. Declared intent only: no CiliumNetworkPolicy in meridian.tf enforces it yet.
      egress          = "allowlist"
      registry_access = "gitlab"
      hostnames = [
        "meridian.home.shdr.ch",
      ]
      extra_labels = {
        "aether.shdr.ch/arch"              = "amd64"
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "topaz" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Topaz CI job collector: GitLab job history to OTLP records for CI time budgets"
      source_file             = "tofu/home/kubernetes/topaz.tf"
      registry_access         = "gitlab"
    }
    "renovate" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Self-hosted Renovate bot: automated dependency MRs for Nix, OpenTofu, Helm, and container images across so/*"
      source_file             = "tofu/k8s-apps/renovate.tf"
      registry_access         = "github"
    }
    "nix-cache" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "standard"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Nix binary caches: ncps pull-through proxy and Attic pushable cache backed by SeaweedFS S3"
      source_file             = "tofu/home/kubernetes/nix_cache.tf"
      registry_access         = "github"
      hostnames = [
        "nix-cache.home.shdr.ch",
        "attic.home.shdr.ch",
      ]
      extra_labels = {
        "goldilocks.fairwinds.com/enabled" = "true"
      }
    }
    "augur" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "none" # SQLite on Ceph RBD. No namespace SQL dump job.
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Augur early warning API and learning workers"
      source_file             = "tofu/k8s-apps/augur.tf"
      registry_access         = "gitlab"
      hostnames               = ["augur.home.shdr.ch"]
      extra_labels = {
        "app.kubernetes.io/part-of" = "augur"
        "aether.shdr.ch/arch"       = "amd64"
      }
    }
    "metatron" = {
      tier                    = "app"
      owner                   = "aether"
      backup                  = "critical"
      exposure                = "internal"
      create_s3_backup_secret = false
      description             = "Metatron unified post-quantum security, CBOM, NDR & patching control plane (so/metatron)"
      source_file             = "tofu/home/kubernetes/metatron.tf"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      hostnames = [
        "metatron.home.shdr.ch",
      ]
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "metatron"
        "aether.shdr.ch/arch"          = "amd64"
      }
    }
    "org-metatron" = {
      tier                    = "guest"
      owner                   = "daimyo"
      backup                  = "none"
      exposure                = "none"
      create_s3_backup_secret = false
      description             = "Daimyo org-metatron CRDs (CaMeL P-LLM/Q-LLM agents, SandboxClass, Cedar policies)"
      source_file             = "tofu/home/kubernetes/metatron_daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "metatron"
      }
    }
    "metatron-tasks" = {
      tier                    = "sandbox"
      owner                   = "daimyo"
      backup                  = "none"
      exposure                = "none"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      create_s3_backup_secret = false
      description             = "Daimyo metatron Kata task and metatron-kali sandbox pods (Recording Proxy egress only)"
      source_file             = "tofu/home/kubernetes/metatron_daimyo.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by"       = "opentofu"
        "app.kubernetes.io/part-of"          = "metatron"
        "aether.shdr.ch/quota-profile"       = "sandbox-large"
        "pod-security.kubernetes.io/enforce" = "restricted"
      }
    }
    "metatron-probes" = {
      tier                    = "agent"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "internal"
      egress                  = "allowlist"
      registry_access         = "gitlab"
      create_s3_backup_secret = false
      description             = "Metatron self-hosted Interactsh OAST, Recording Proxy contract, ntfy approval bridge, and assumed-breach probes"
      source_file             = "tofu/home/kubernetes/metatron_probes.tf"
      hostnames = [
        "oast.home.shdr.ch",
        "*.oast.home.shdr.ch",
      ]
      extra_labels = {
        "app.kubernetes.io/managed-by" = "opentofu"
        "app.kubernetes.io/part-of"    = "metatron"
      }
    }
    "events" = {
      tier                    = "platform"
      owner                   = "aether"
      backup                  = "standard"
      exposure                = "internal"
      egress                  = "allowlist"
      registry_access         = "dockerhub"
      create_s3_backup_secret = false
      description             = "Shared Aether NATS JetStream event fabric (step-ca mTLS, per-tenant accounts)"
      source_file             = "tofu/home/kubernetes/events_nats.tf"
      hostnames = [
        "nats.home.shdr.ch",
      ]
      extra_labels = {
        "app.kubernetes.io/managed-by"       = "opentofu"
        "app.kubernetes.io/part-of"          = "events"
        "pod-security.kubernetes.io/enforce" = "restricted"
      }
    }
    "kubescape" = {
      tier                    = "platform"
      owner                   = "aether"
      backup                  = "none"
      exposure                = "none"
      egress                  = "allowlist"
      create_s3_backup_secret = false
      description             = "Kubescape eBPF runtime reachability and OpenVEX CRD generator feeding Trivy --vex"
      source_file             = "tofu/home/kubernetes/metatron_probes.tf"
      extra_labels = {
        "app.kubernetes.io/managed-by"       = "opentofu"
        "app.kubernetes.io/part-of"          = "metatron"
        "pod-security.kubernetes.io/enforce" = "privileged"
      }
    }
  }
}

module "namespace" {
  for_each = local.namespace_contract_specs

  source = "../home/modules/namespace"

  name        = each.key
  tier        = each.value.tier
  owner       = each.value.owner
  backup      = each.value.backup
  exposure    = each.value.exposure
  description = try(each.value.description, "")
  source_file = try(each.value.source_file, "")
  # `null` means "use the contract default"; explicit "" is reserved for pre-owned system namespaces where adding registry labels would create noisy no-op drift.
  registry_access         = try(each.value.registry_access, "none")
  hostnames               = try(each.value.hostnames, [])
  egress                  = try(each.value.egress, null)
  mesh                    = try(each.value.mesh, null)
  extra_labels            = try(each.value.extra_labels, {})
  extra_annotations       = try(each.value.extra_annotations, {})
  create_s3_backup_secret = try(each.value.create_s3_backup_secret, false)
}

# Convenience alias for legacy references during migration
locals {
  ns = { for name, mod in module.namespace : name => mod.name }

  # HTTP synthetic probes for concrete internal/public/tunnel app hostnames —
  # consumed by blackbox-exporter via ansible/playbooks/monitoring_stack/otel_config.yml.j2.
  # Wildcard HTTPRoutes are routing policy, not probeable endpoints.
  synthetic_probe_path_overrides = {
    # GET / is not a route; /ui/config.json is the public sign-in config.
    "cicada.home.shdr.ch"      = "/ui/config.json"
    "metatron.home.shdr.ch"    = "/ui/config.json"
    "antigravity.home.shdr.ch" = "/health"
    "muse.home.shdr.ch"        = "/health"
    "grok.home.shdr.ch"        = "/health"
    "claude.home.shdr.ch"      = "/health"
    "matrix.home.shdr.ch"      = "/_matrix/client/versions"
    "kestra.home.shdr.ch"      = "/ui/"
    "searxng.home.shdr.ch"     = "/healthz"
    "nix-cache.home.shdr.ch"   = "/healthz"
    # API services whose GET / is a 404 (probes failed for weeks on /).
    "daimyo.home.shdr.ch"   = "/healthz"
    "meridian.home.shdr.ch" = "/healthz"
    "pop.home.shdr.ch"      = "/healthz"
    "acta.home.shdr.ch"     = "/healthz"
    "x-bridge.home.shdr.ch" = "/healthz"
    "seshi.home.shdr.ch"    = "/healthz"
  }

  # These endpoints are not meaningful to check with the current GET-based
  # blackbox HTTP module: the MCP endpoints require protocol requests rather
  # than GET /.
  synthetic_probe_excluded_hostnames = toset([
    "espn-mcp.home.shdr.ch",
    "instacart-mcp.home.shdr.ch",
    "mcp.siren.home.shdr.ch",
    # Raw TCP/mTLS NATS listener on :4222 (not an HTTP Gateway route).
    "nats.home.shdr.ch",
  ])

  synthetic_probe_targets = distinct(flatten([
    for namespace, spec in local.namespace_contract_specs : [
      for hostname in try(spec.hostnames, []) : {
        url       = "https://${hostname}${lookup(local.synthetic_probe_path_overrides, hostname, "")}"
        namespace = namespace
        hostname  = hostname
        exposure  = spec.exposure
        criticality = try(spec.criticality, null) != null ? spec.criticality : (
          spec.tier == "platform" ? "high" : contains(["sandbox", "guest"], spec.tier) ? "low" : "normal"
        )
      } if length(regexall("^\\*\\.", hostname)) == 0 && !contains(local.synthetic_probe_excluded_hostnames, hostname)
    ]
    if contains(["internal", "public", "tunnel"], spec.exposure)
  ]))
}
