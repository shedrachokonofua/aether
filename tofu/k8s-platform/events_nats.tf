# =============================================================================
# Shared Aether NATS JetStream Event Fabric (`namespace: events`)
# =============================================================================
# Multi-tenant, zero-static-secret NATS JetStream cluster serving Aether's
# internal event bus (`EVENTS`), Daimyo's isolated per-org accounts (`DAIMYO`,
# `personal`, `seven30`, `qa`), Turmeric (`TURMERIC`), wasmCloud (`WASMCLOUD` +
# isolated `POP_DATA`), and Daimyo dev tests (`DAIMYO_DEV`).
#
# Trust & identity model:
#   - TLS 1.3 mTLS on both client (:4222, `verify_and_map: true`) and cluster
#     routes (:6222, `verify: true`), rooted in Aether's `step-ca`.
#   - Zero static passwords or NKeys: K8s clients get 24h auto-rotated certs
#     via `cert-manager` -> namespace-scoped `StepIssuer` -> `step-ca`; VMs use
#     24h `step-ca` host/service certs; human operators mint 24h certs via
#     Keycloak OIDC (`step ca certificate shdrch@shdr.ch ... --provisioner=keycloak`).
#   - `nats-server-config-reloader` hot-reloads both rotated certs and account
#     config changes without dropping active connections.
#   - Three replicas pinned to distinct x86 Proxmox hosts (`topologySpreadConstraints`
#     on `kubernetes.io/hostname`, `aether-platform` priority, PDB `maxUnavailable: 1`,
#     `100Gi` Ceph RBD PVCs with `90Gi` JetStream `max_file_size` and `backup = "standard"`).

locals {
  events_ns                 = module.namespace["events"].name
  events_nats_vip           = "10.0.3.30"
  events_nats_hostname      = "nats.home.shdr.ch"
  events_nats_chart_version = "2.15.0"
  events_nats_service_fqdn  = "aether-nats.${local.events_ns}.svc.cluster.local"
  events_nats_url           = "tls://${local.events_nats_service_fqdn}:4222"
  events_nats_labels = {
    "app.kubernetes.io/managed-by" = "opentofu"
    "app.kubernetes.io/part-of"    = "events"
  }

  # JetStream file-store quota units (NATS JSON config requires integer bytes).
  events_nats_mib = 1048576
  events_nats_gib = 1073741824
  events_nats_daimyo_org_max_file = {
    # 24 GiB counts all three replicas, so 8 GiB of each server's 90 GiB. No stream
    # has a size limit of its own. TASKS, SESSIONLOG and AUDIT keep 24 hours and
    # WORKFLOWS keeps 30 days (`streams` in tofu/k8s-apps/daimyo.tf), so the first
    # three follow how busy a day is: they doubled on 2026-12-23. At 6 GiB the account
    # was full from about 20:05Z that day, and NATS refused every new Daimyo and
    # Cicada event.
    personal = 24 * 1073741824
    seven30  = 2 * 1073741824
    qa       = 512 * 1048576
  }

  # SPIFFE-style client certificate URIs mapped by NATS `verify_and_map: true`.
  events_nats_sys_admin_uri             = "spiffe://aether.shdr.ch/nats/sys/admin"
  events_nats_events_admin_uri          = "spiffe://aether.shdr.ch/nats/events/admin"
  events_nats_augur_uri                 = "spiffe://aether.shdr.ch/nats/events/augur"
  events_nats_augur_trainer_uri         = "spiffe://aether.shdr.ch/nats/events/augur-trainer"
  events_nats_gitlab_stream_uri         = "spiffe://aether.shdr.ch/nats/events/gitlab-stream"
  events_nats_s3_jetstream_uri          = "spiffe://aether.shdr.ch/nats/events/s3-jetstream"
  events_nats_wasmcloud_ops_ro_uri      = "spiffe://aether.shdr.ch/nats/events/wasmcloud-ops-ro"
  events_nats_wasmcloud_ops_rw_uri      = "spiffe://aether.shdr.ch/nats/events/wasmcloud-ops-rw"
  events_nats_observer_uri              = "spiffe://aether.shdr.ch/nats/events/observer"
  events_nats_daimyo_default_uri        = "spiffe://aether.shdr.ch/nats/daimyo/default"
  events_nats_wasmcloud_operator_uri    = "spiffe://aether.shdr.ch/nats/wasmcloud/operator"
  events_nats_wasmcloud_runtime_uri     = "spiffe://aether.shdr.ch/nats/wasmcloud/runtime"
  events_nats_wasmcloud_data_uri        = "spiffe://aether.shdr.ch/nats/wasmcloud/data"
  events_nats_wasmcloud_pop_runtime_uri = "spiffe://aether.shdr.ch/nats/wasmcloud/pop-runtime"
  events_nats_wasmcloud_pop_data_uri    = "spiffe://aether.shdr.ch/nats/wasmcloud/pop-data"
  events_nats_turmeric_ingest_uri       = "spiffe://aether.shdr.ch/nats/turmeric/ingest"
  events_nats_turmeric_worker_uri       = "spiffe://aether.shdr.ch/nats/turmeric/worker"
  events_nats_turmeric_api_uri          = "spiffe://aether.shdr.ch/nats/turmeric/api"
  events_nats_delphi_server_uri         = "spiffe://aether.shdr.ch/nats/delphi/server"
  # pg_jetstream worker inside orion-cnpg (pg_delphi syncs `vault_file` into
  # `orion-notes`). Same literal in k8s-apps/orion.tf (its Certificate).
  events_nats_delphi_source_orion_uri  = "spiffe://aether.shdr.ch/nats/delphi/source/orion"
  events_nats_delphi_source_osprey_uri = "spiffe://aether.shdr.ch/nats/delphi/source/osprey"
  events_nats_daimyo_dev_client_uri    = "spiffe://aether.shdr.ch/nats/daimyo-dev/client"
  events_nats_cicada_events_uri        = "spiffe://aether.shdr.ch/nats/events/cicada"
  events_nats_cicada_org_uris = {
    for org in ["personal", "seven30"] : org => "spiffe://aether.shdr.ch/nats/daimyo/org/${org}/cicada"
  }
  events_nats_metatron_personal_uri = "spiffe://aether.shdr.ch/nats/daimyo/org/personal/metatron"
  events_nats_orion_personal_uri    = "spiffe://aether.shdr.ch/nats/daimyo/org/personal/orion"
  # pop-origin live streams (pop decisions §40): read-only browser feeds of
  # Daimyo session logs granted to Pop projects in pop.tf `project_grants`.
  events_nats_pop_live_personal_uri = "spiffe://aether.shdr.ch/nats/daimyo/org/personal/pop-live"
  # pop-api platform event publisher (`POP` stream: `pop.<org>.feedback.submitted`).
  events_nats_pop_api_uri = "spiffe://aether.shdr.ch/nats/events/pop-api"
  # Pop app data in `POP_DATA`, one user per client. Same literals in
  # k8s-apps/pop_messaging.tf (their Certificates).
  events_nats_pop_data_api_uri      = "spiffe://aether.shdr.ch/nats/pop-data/api"
  events_nats_pop_data_origin_uri   = "spiffe://aether.shdr.ch/nats/pop-data/origin"
  events_nats_pop_data_postgres_uri = "spiffe://aether.shdr.ch/nats/pop-data/postgres"
  events_nats_daimyo_org_uris = {
    for org in local.daimyo_orgs : org => "spiffe://aether.shdr.ch/nats/daimyo/org/${org}"
  }

  events_nats_restricted_security_context = {
    allowPrivilegeEscalation = false
    runAsNonRoot             = true
    runAsUser                = 65532
    runAsGroup               = 65532
    capabilities = {
      drop = ["ALL"]
    }
    seccompProfile = {
      type = "RuntimeDefault"
    }
  }
}

# --- step-ca trust root & namespace-scoped StepIssuer ------------------------

resource "kubernetes_config_map_v1" "events_step_ca_root" {
  depends_on = [module.namespace["events"]]

  metadata {
    name      = "step-ca-root"
    namespace = local.events_ns
    labels    = local.events_nats_labels
  }

  data = {
    "ca.crt" = local.step_ca_root_pem
  }
}

resource "kubernetes_secret_v1" "events_step_ca_provisioner" {
  depends_on = [module.namespace["events"]]

  metadata {
    name      = "step-ca-provisioner"
    namespace = local.events_ns
    labels    = local.events_nats_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "events_step_issuer" {
  depends_on = [
    helm_release.step_issuer,
    kubernetes_secret_v1.events_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.events_ns
      labels    = local.events_nats_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.events_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.events_ns
        }
      }
    }
  })
}

# --- Auto-rotated 24h TLS certificates (server :4222, cluster :6222, admin) --

resource "kubectl_manifest" "events_nats_server_cert" {
  depends_on = [kubectl_manifest.events_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "aether-nats-server-tls"
      namespace = local.events_ns
      labels    = local.events_nats_labels
    }
    spec = {
      secretName  = "aether-nats-server-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["server auth"]
      commonName = local.events_nats_hostname
      dnsNames = [
        local.events_nats_hostname,
        "aether-nats",
        "aether-nats.${local.events_ns}",
        "aether-nats.${local.events_ns}.svc",
        local.events_nats_service_fqdn,
        "*.aether-nats-headless.${local.events_ns}.svc.cluster.local",
      ]
      ipAddresses = [local.events_nats_vip]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

resource "kubectl_manifest" "events_nats_cluster_cert" {
  depends_on = [kubectl_manifest.events_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "aether-nats-cluster-tls"
      namespace = local.events_ns
      labels    = local.events_nats_labels
    }
    spec = {
      secretName  = "aether-nats-cluster-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["server auth", "client auth"]
      commonName = "aether-nats-headless.${local.events_ns}.svc.cluster.local"
      dnsNames = [
        "aether-nats-headless.${local.events_ns}.svc.cluster.local",
        "*.aether-nats-headless.${local.events_ns}.svc.cluster.local",
        "aether-nats-0.aether-nats-headless.${local.events_ns}.svc.cluster.local",
        "aether-nats-1.aether-nats-headless.${local.events_ns}.svc.cluster.local",
        "aether-nats-2.aether-nats-headless.${local.events_ns}.svc.cluster.local",
      ]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

resource "kubectl_manifest" "events_nats_admin_client_cert" {
  depends_on = [kubectl_manifest.events_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "aether-nats-events-admin-tls"
      namespace = local.events_ns
      labels    = local.events_nats_labels
    }
    spec = {
      secretName  = "aether-nats-events-admin-tls"
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "aether-nats-events-admin"
      uris       = [local.events_nats_events_admin_uri]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# --- Shared 3-node NATS JetStream cluster ------------------------------------

resource "helm_release" "aether_nats" {
  depends_on = [
    module.namespace["events"],
    kubernetes_config_map_v1.events_step_ca_root,
    kubectl_manifest.events_nats_server_cert,
    kubectl_manifest.events_nats_cluster_cert,
    kubernetes_manifest.cilium_ip_pool,
    kubernetes_storage_class_v1.ceph_rbd,
    kubernetes_priority_class_v1.aether_platform,
  ]

  name             = "aether-nats"
  repository       = "https://nats-io.github.io/k8s/helm/charts/"
  chart            = "nats"
  version          = local.events_nats_chart_version
  namespace        = local.events_ns
  create_namespace = false
  wait             = true
  atomic           = true
  timeout          = 600
  max_history      = 5

  values = [yamlencode({
    tlsCA = {
      enabled       = true
      configMapName = kubernetes_config_map_v1.events_step_ca_root.metadata[0].name
      key           = "ca.crt"
      dir           = "/etc/nats-certs/ca"
    }

    config = {
      nats = {
        port = 4222
        tls = {
          enabled    = true
          secretName = "aether-nats-server-tls"
          dir        = "/etc/nats-certs/nats"
          merge = {
            verify_and_map = true
          }
        }
      }

      cluster = {
        enabled  = true
        replicas = 3
        routeURLs = {
          useFQDN = true
        }
        tls = {
          enabled    = true
          secretName = "aether-nats-cluster-tls"
          dir        = "/etc/nats-certs/cluster"
          merge = {
            verify = true
          }
        }
      }

      jetstream = {
        enabled = true
        memoryStore = {
          enabled = true
          maxSize = "64Mi"
        }
        fileStore = {
          enabled = true
          maxSize = "90Gi"
          pvc = {
            enabled          = true
            size             = "100Gi"
            storageClassName = local.cnpg_storage_class
          }
        }
      }

      monitor = {
        enabled = true
        port    = 8222
      }

      # Multi-tenant accounts authenticated exclusively via `step-ca` mTLS
      # (`verify_and_map: true`): zero passwords, zero NKeys, zero static secrets.
      merge = {
        system_account = "SYS"
        accounts = merge(
          {
            SYS = {
              users = [
                { user = local.events_nats_sys_admin_uri },
              ]
            }
            EVENTS = {
              jetstream = {
                max_mem = 0
                # Admission counts stream limits across all three replicas:
                # GITLAB (4 GiB x 3 = 12 GiB), STORAGE (10 GiB x 3 = 30 GiB),
                # Three Augur feeds (256 MiB each) and AUGUR_TRAINING (16 MiB).
                max_file = 60 * local.events_nats_gib
              }
              exports = [
                {
                  stream   = "gitlab.so.>"
                  accounts = ["personal"]
                },
                {
                  stream   = "gitlab.seven30.>"
                  accounts = ["seven30"]
                },
              ]
              users = [
                # Human operator via Keycloak OIDC `step-ca` client certificate.
                { user = "shdrch@shdr.ch" },
                # Cluster-local admin cert for verification and stream operations.
                { user = local.events_nats_events_admin_uri },
                # Only the API publishes findings, episode transitions and training requests.
                {
                  user = local.events_nats_augur_uri
                  permissions = {
                    publish = {
                      allow = [
                        "augur.episodes.v1",
                        "$JS.API.STREAM.INFO.AUGUR",
                        "$JS.API.STREAM.CREATE.AUGUR",
                        "augur.findings.v1",
                        "$JS.API.STREAM.INFO.AUGUR_FINDINGS",
                        "$JS.API.STREAM.CREATE.AUGUR_FINDINGS",
                        "augur.investigations.v1",
                        "$JS.API.STREAM.INFO.AUGUR_INVESTIGATIONS",
                        "$JS.API.STREAM.CREATE.AUGUR_INVESTIGATIONS",
                        "augur.training.v1",
                        "$JS.API.STREAM.INFO.AUGUR_TRAINING",
                        "$JS.API.STREAM.CREATE.AUGUR_TRAINING",
                      ]
                    }
                    subscribe = { allow = ["_INBOX.>"] }
                  }
                },
                # The trainer pulls only its durable work queue and acknowledges jobs.
                {
                  user = local.events_nats_augur_trainer_uri
                  permissions = {
                    publish = {
                      allow = [
                        "$JS.API.STREAM.INFO.AUGUR_TRAINING",
                        "$JS.API.STREAM.CREATE.AUGUR_TRAINING",
                        "$JS.API.CONSUMER.INFO.AUGUR_TRAINING.AUGUR_TRAINER",
                        "$JS.API.CONSUMER.CREATE.AUGUR_TRAINING.AUGUR_TRAINER.augur.training.v1",
                        "$JS.API.CONSUMER.MSG.NEXT.AUGUR_TRAINING.AUGUR_TRAINER",
                        "$JS.ACK.AUGUR_TRAINING.AUGUR_TRAINER.>",
                      ]
                    }
                    subscribe = { allow = ["_INBOX.>"] }
                  }
                },
                # Least-privilege GitLab CDC + Registry publisher (`so/gitlab-jetstream`).
                {
                  user = local.events_nats_gitlab_stream_uri
                  permissions = {
                    publish = {
                      allow = [
                        "gitlab.>",
                        "$JS.API.STREAM.INFO.GITLAB",
                        "$JS.API.STREAM.CREATE.GITLAB",
                        "$JS.API.STREAM.UPDATE.GITLAB",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
                # Least-privilege Pop control-plane event publisher (`pop-api`: `pop.<org>.feedback.submitted`).
                {
                  user = local.events_nats_pop_api_uri
                  permissions = {
                    publish = {
                      allow = [
                        "pop.>",
                        "$JS.API.INFO",
                        "$JS.API.STREAM.INFO.POP",
                        "$JS.API.STREAM.CREATE.POP",
                        "$JS.API.STREAM.UPDATE.POP",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
                # Least-privilege S3 object event bridge (`so/s3-jetstream`).
                {
                  user = local.events_nats_s3_jetstream_uri
                  permissions = {
                    publish = {
                      allow = [
                        "storage.>",
                        "$JS.API.INFO",
                        "$JS.API.STREAM.INFO.STORAGE",
                        "$JS.API.STREAM.CREATE.STORAGE",
                        "$JS.API.STREAM.UPDATE.STORAGE",
                        "$JS.API.STREAM.INFO.KV_s3_jetstream_state",
                        "$JS.API.STREAM.CREATE.KV_s3_jetstream_state",
                        "$JS.API.STREAM.UPDATE.KV_s3_jetstream_state",
                        "$JS.API.DIRECT.GET.KV_s3_jetstream_state.>",
                        "$JS.API.STREAM.MSG.GET.KV_s3_jetstream_state",
                        "$KV.s3_jetstream_state.>",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
                # Read-only JetStream consumer for `wasmcloud-system` `hostgroup-ops`
                # event functions (default `wasmcloud-nats` binding + named `events-ro`).
                # `wasmcloud-nats` isolates per-workload inboxes as `_INBOX_<workload_id>.<nuid>.*`
                # and enumerates streams via `$JS.API.STREAM.LIST` on bind.
                {
                  user = local.events_nats_wasmcloud_ops_ro_uri
                  permissions = {
                    publish = {
                      allow = [
                        "$JS.API.INFO",
                        "$JS.API.STREAM.LIST",
                        "$JS.API.STREAM.NAMES",
                        "$JS.API.STREAM.INFO.GITLAB",
                        "$JS.API.CONSUMER.LIST.GITLAB",
                        "$JS.API.CONSUMER.NAMES.GITLAB",
                        "$JS.API.CONSUMER.INFO.GITLAB.>",
                        "$JS.API.CONSUMER.CREATE.GITLAB.>",
                        "$JS.API.CONSUMER.DURABLE.CREATE.GITLAB.>",
                        "$JS.API.CONSUMER.MSG.NEXT.GITLAB.>",
                        "$JS.ACK.GITLAB.>",
                      ]
                    }
                    subscribe = {
                      allow = [">"]
                      deny = [
                        "$JS.>",
                        "$SYS.>",
                      ]
                    }
                  }
                },
                # Read/write `EVENTS` binding (`events-rw`) for `hostgroup-ops` event
                # functions that emit derived automation events (`deploy.>`, `ops.>`,
                # `aether.>`) while remaining unable to forge `gitlab.>` or mutate `GITLAB`.
                {
                  user = local.events_nats_wasmcloud_ops_rw_uri
                  permissions = {
                    publish = {
                      allow = [
                        "deploy.>",
                        "ops.>",
                        "aether.>",
                        "$JS.API.INFO",
                        "$JS.API.STREAM.LIST",
                        "$JS.API.STREAM.NAMES",
                        "$JS.API.STREAM.INFO.GITLAB",
                        "$JS.API.CONSUMER.LIST.GITLAB",
                        "$JS.API.CONSUMER.NAMES.GITLAB",
                        "$JS.API.CONSUMER.INFO.GITLAB.>",
                        "$JS.API.CONSUMER.CREATE.GITLAB.>",
                        "$JS.API.CONSUMER.DURABLE.CREATE.GITLAB.>",
                        "$JS.API.CONSUMER.MSG.NEXT.GITLAB.>",
                        "$JS.ACK.GITLAB.>",
                      ]
                    }
                    subscribe = {
                      allow = [">"]
                      deny = [
                        "$JS.>",
                        "$SYS.>",
                      ]
                    }
                  }
                },
                # Read-only event observer (`gitlab-stream tail`).
                {
                  user = local.events_nats_observer_uri
                  permissions = {
                    publish = {
                      allow = [
                        "$JS.API.INFO",
                        "$JS.API.STREAM.INFO.>",
                        "$JS.API.STREAM.LIST",
                        "$JS.API.CONSUMER.>",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
                # Dedicated Cicada durable pull consumer on `GITLAB` (`cicada-v3-gitlab`).
                # NATS wildcards match whole dot-delimited tokens only, so bind explicitly
                # to the `cicada-v3-gitlab` durable name and `.>` for filtered create/acks.
                {
                  user = local.events_nats_cicada_events_uri
                  permissions = {
                    publish = {
                      allow = [
                        "$JS.API.INFO",
                        "$JS.API.STREAM.INFO.AUGUR",
                        "$JS.API.CONSUMER.INFO.AUGUR.cicada-v4-augur",
                        "$JS.API.CONSUMER.CREATE.AUGUR.cicada-v4-augur.augur.episodes.v1",
                        "$JS.API.CONSUMER.MSG.NEXT.AUGUR.cicada-v4-augur",
                        "$JS.ACK.AUGUR.cicada-v4-augur.>",
                        "$JS.API.STREAM.INFO.GITLAB",
                        "$JS.API.CONSUMER.INFO.GITLAB.cicada-v3-gitlab",
                        "$JS.API.CONSUMER.CREATE.GITLAB.cicada-v3-gitlab",
                        "$JS.API.CONSUMER.CREATE.GITLAB.cicada-v3-gitlab.>",
                        "$JS.API.CONSUMER.DURABLE.CREATE.GITLAB.cicada-v3-gitlab",
                        "$JS.API.CONSUMER.DURABLE.CREATE.GITLAB.cicada-v3-gitlab.>",
                        "$JS.API.CONSUMER.MSG.NEXT.GITLAB.cicada-v3-gitlab",
                        "$JS.ACK.GITLAB.cicada-v3-gitlab.>",
                        "$JS.API.STREAM.INFO.POP",
                        "$JS.API.CONSUMER.INFO.POP.cicada-v3-pop",
                        "$JS.API.CONSUMER.CREATE.POP.cicada-v3-pop",
                        "$JS.API.CONSUMER.CREATE.POP.cicada-v3-pop.>",
                        "$JS.API.CONSUMER.DURABLE.CREATE.POP.cicada-v3-pop",
                        "$JS.API.CONSUMER.DURABLE.CREATE.POP.cicada-v3-pop.>",
                        "$JS.API.CONSUMER.MSG.NEXT.POP.cicada-v3-pop",
                        "$JS.ACK.POP.cicada-v3-pop.>",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
              ]
            }
            DAIMYO = {
              jetstream = {
                max_mem  = 0
                max_file = 512 * local.events_nats_mib
              }
              users = [
                { user = local.events_nats_daimyo_default_uri },
              ]
            }
            TURMERIC = {
              jetstream = {
                max_mem = 0
                # TURMERIC_INGEST keeps three days at R3 and has no size limit of its
                # own. At 3 GiB the account was full from 16:20Z on 2026-12-21 to 09:23Z
                # the next day, and NATS refused what browsers and Pop sent. The busiest
                # hours that day ran at about 2.4 GiB a day, or 7.2 GiB over three days.
                max_file = 12 * local.events_nats_gib
              }
              users = [
                { user = local.events_nats_turmeric_ingest_uri },
                { user = local.events_nats_turmeric_worker_uri },
                { user = local.events_nats_turmeric_api_uri },
              ]
            }
            DELPHI = {
              jetstream = {
                # 32 MiB: L2 JetStream KV caches reserve delphi_embed_cache (16 MiB) +
                # delphi_route_cache (4 MiB) = 20 MiB at R1 with headroom. Delphi pins this
                # value in internal/search/cache_nats.go (DelphiAccountMemoryQuota).
                max_mem = 32 * local.events_nats_mib
                # 1.5 GiB: Delphi reserves MaxBytes x R3 for DELPHI_INGEST (256 MiB),
                # DELPHI_CONTROL (64 MiB) and DELPHI_INGEST_DLQ (64 MiB) = 1152 MiB.
                # Ingest/control are interest + DiscardNew work queues, so a full stream
                # back-pressures publishers instead of dropping. Delphi pins this value in
                # internal/ingest/streams.go (DelphiAccountStorageQuota).
                max_file = 1536 * local.events_nats_mib
              }
              # Cross-account JetStream ingest services: Orion publishes upsert/delete
              # requests from `personal` and receives real JetStream `PubAck` replies
              # from `DELPHI_INGEST` without needing a second NATS mTLS identity.
              exports = [
                {
                  service  = "delphi.ingest.orion-notes.>"
                  accounts = ["personal"]
                },
                {
                  service  = "delphi.ingest.orion-threads.>"
                  accounts = ["personal"]
                },
                # pop-api indexes files uploaded to Pop apps, one collection
                # `pop.<org>.<project>._files` per app.
                {
                  service  = "delphi.ingest.pop.>"
                  accounts = ["POP_DATA"]
                },
                {
                  service  = "delphi.control.pop.>"
                  accounts = ["POP_DATA"]
                },
              ]
              users = [
                { user = local.events_nats_delphi_server_uri },
                {
                  # One user per source database: the NATS user is what keeps a
                  # database from writing another app's collections. pg_jetstream
                  # only looks up DELPHI_INGEST on connect (no stream create).
                  user = local.events_nats_delphi_source_orion_uri
                  permissions = {
                    publish = {
                      allow = [
                        "delphi.ingest.orion-notes.>",
                        "delphi.control.orion-notes.>",
                        "$JS.API.STREAM.INFO.DELPHI_INGEST",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
                {
                  # pg_jetstream worker inside osprey-cnpg (pg_delphi syncs
                  # osprey_sources & osprey_doc_chunks into osprey.*).
                  user = local.events_nats_delphi_source_osprey_uri
                  permissions = {
                    publish = {
                      allow = [
                        "delphi.ingest.osprey.>",
                        "delphi.control.osprey.>",
                        "$JS.API.STREAM.INFO.DELPHI_INGEST",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
              ]
            }
            WASMCLOUD = {
              jetstream = {
                max_mem  = 0
                max_file = 1 * local.events_nats_gib
              }
              users = [
                { user = local.events_nats_wasmcloud_operator_uri },
                { user = local.events_nats_wasmcloud_runtime_uri },
                { user = local.events_nats_wasmcloud_data_uri },
                { user = local.events_nats_wasmcloud_pop_runtime_uri },
              ]
            }
            # Pop app data (so/pop docs/db.md) and Pop functions' messages. The
            # pop scheduler identity shares `WASMCLOUD` with `runtime-operator`
            # for workload placement only. Streams POP (`pop.>`) and POP_PREVIEW
            # (`pop-preview.>`) hold every app's messages, and pop-api creates
            # one `KV_pop_*` stream per app environment (256 MiB, R1).
            # The host plugin confines functions to their own
            # `pop.<org>.<project>.>`. An extra grant in wasmcloud.tf
            # `pop_fn_nats_grants` needs its subjects imported here, read-only
            # (a stream export from the source account), e.g.
            #   imports = [{ stream = { account = "DAIMYO", subject = "daimyo.personal.sessionlog.>" } }]
            POP_DATA = {
              jetstream = {
                max_mem = 0
                # A ceiling, not a reservation. Limits count every replica:
                # POP 256 MiB x 3, POP_PREVIEW 64 MiB and 256 MiB per app
                # environment. Pop keeps ten previews per project.
                max_file = 64 * local.events_nats_gib
              }
              imports = [
                { service = { account = "DELPHI", subject = "delphi.ingest.pop.>" } },
                { service = { account = "DELPHI", subject = "delphi.control.pop.>" } },
              ]
              users = [
                {
                  # Host group running user functions, and the job that creates
                  # POP and POP_PREVIEW. App KV, presence and search belong to
                  # pop-api and pop-origin.
                  user = local.events_nats_wasmcloud_pop_data_uri
                  permissions = {
                    publish = {
                      deny = [
                        "$KV.>",
                        "presence.>",
                        "delphi.>",
                        "$JS.API.STREAM.DELETE.>",
                        "$JS.API.STREAM.PURGE.>",
                      ]
                    }
                    subscribe = {
                      deny = ["$KV.>", "presence.>"]
                    }
                  }
                },
                {
                  # Creates and deletes the KV streams, runs job consumers on
                  # POP, announces files and indexes them in Delphi.
                  user = local.events_nats_pop_data_api_uri
                  permissions = {
                    publish = {
                      allow = [
                        "$JS.API.STREAM.INFO.*",
                        "$JS.API.STREAM.CREATE.*",
                        "$JS.API.STREAM.DELETE.*",
                        "$JS.API.CONSUMER.INFO.POP.*",
                        "$JS.API.CONSUMER.CREATE.POP.>",
                        "$JS.API.CONSUMER.DURABLE.CREATE.POP.*",
                        "$JS.API.CONSUMER.MSG.NEXT.POP.*",
                        "$JS.ACK.POP.>",
                        "pop.*.*.files.*",
                        "pop-preview.*.*.*.files.*",
                        "delphi.ingest.pop.>",
                        "delphi.control.pop.>",
                      ]
                      deny = [
                        "$JS.API.STREAM.CREATE.POP",
                        "$JS.API.STREAM.CREATE.POP_PREVIEW",
                        "$JS.API.STREAM.DELETE.POP",
                        "$JS.API.STREAM.DELETE.POP_PREVIEW",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
                {
                  # Reads and writes visitors' KV entries and relays presence.
                  user = local.events_nats_pop_data_origin_uri
                  permissions = {
                    publish = {
                      allow = ["$KV.>", "$JS.API.STREAM.MSG.GET.*", "presence.>"]
                      deny  = ["$JS.API.STREAM.MSG.GET.POP", "$JS.API.STREAM.MSG.GET.POP_PREVIEW"]
                    }
                    subscribe = {
                      allow = ["_INBOX_poplive.>", "presence.>"]
                    }
                  }
                },
                {
                  # pg_jetstream workers inside Pop's CNPG cluster. They wake
                  # jobs, store schedules and purge cancelled ones.
                  user = local.events_nats_pop_data_postgres_uri
                  permissions = {
                    publish = {
                      allow = [
                        "pop.*.*.jobs.>",
                        "$JS.API.STREAM.INFO.POP",
                        "$JS.API.STREAM.PURGE.POP",
                      ]
                    }
                    subscribe = {
                      allow = ["_INBOX.>"]
                    }
                  }
                },
              ]
            }
            DAIMYO_DEV = {
              jetstream = {
                max_mem     = 0
                max_file    = 512 * local.events_nats_mib
                max_streams = 2000
              }
              users = [
                { user = local.events_nats_daimyo_dev_client_uri },
              ]
            }
          },
          {
            for org, uri in local.events_nats_daimyo_org_uris : org => merge(
              {
                jetstream = {
                  max_mem  = 0
                  max_file = lookup(local.events_nats_daimyo_org_max_file, org, 512 * local.events_nats_mib)
                }
                users = concat(
                  [{ user = uri }],
                  contains(keys(local.events_nats_cicada_org_uris), org) ? [{
                    # Least-privilege Cicada bridge publisher to `daimyo.<org>.ext.gitlab`
                    # plus durable pull consumer permissions on `TASKS-<org>`.
                    user = local.events_nats_cicada_org_uris[org]
                    permissions = {
                      publish = {
                        allow = [
                          "$JS.API.INFO",
                          "$JS.API.STREAM.INFO.TASKS-${org}",
                          "$JS.API.CONSUMER.INFO.TASKS-${org}.cicada-*",
                          "$JS.API.CONSUMER.CREATE.TASKS-${org}.cicada-*",
                          "$JS.API.CONSUMER.DURABLE.CREATE.TASKS-${org}.cicada-*",
                          "$JS.API.CONSUMER.MSG.NEXT.TASKS-${org}.cicada-*",
                          "$JS.ACK.TASKS-${org}.cicada-*",
                          "daimyo.${org}.ext.gitlab",
                          "daimyo.${org}.ext.barnacle",
                        ]
                      }
                      subscribe = {
                        allow = ["_INBOX.>"]
                      }
                    }
                  }] : [],
                  org == "personal" ? [{
                    # Least-privilege Metatron durable pull consumer on `TASKS-personal`
                    # (`daimyo.personal.swarms.metatron.>`). NATS wildcards match whole
                    # dot-delimited tokens only (`*` does not glob prefixes), so bind
                    # explicitly to the `metatron-swarms` durable name and `.>` for acks.
                    user = local.events_nats_metatron_personal_uri
                    permissions = {
                      publish = {
                        allow = [
                          "$JS.API.INFO",
                          "$JS.API.STREAM.INFO.TASKS-${org}",
                          "$JS.API.CONSUMER.INFO.TASKS-${org}.metatron-swarms",
                          "$JS.API.CONSUMER.CREATE.TASKS-${org}.metatron-swarms",
                          "$JS.API.CONSUMER.CREATE.TASKS-${org}.metatron-swarms.>",
                          "$JS.API.CONSUMER.DURABLE.CREATE.TASKS-${org}.metatron-swarms",
                          "$JS.API.CONSUMER.DURABLE.CREATE.TASKS-${org}.metatron-swarms.>",
                          "$JS.API.CONSUMER.MSG.NEXT.TASKS-${org}.metatron-swarms",
                          "$JS.ACK.TASKS-${org}.metatron-swarms.>",
                        ]
                      }
                      subscribe = {
                        allow = ["_INBOX.>"]
                      }
                    }
                  }] : [],
                  org == "personal" ? [{
                    # Least-privilege Orion durable pull consumers on `TASKS-personal`
                    # (`orion-schedules` for `daimyo.personal.tasks.personal.*.*.state`),
                    # `WORKFLOWS-personal` (`orion-approvals` for `daimyo.personal.approvals.>`),
                    # and event-driven Delphi JetStream ingest publishes (`delphi.ingest.orion-*`).
                    user = local.events_nats_orion_personal_uri
                    permissions = {
                      publish = {
                        allow = [
                          "$JS.API.INFO",
                          "$JS.API.STREAM.INFO.TASKS-${org}",
                          "$JS.API.CONSUMER.INFO.TASKS-${org}.orion-schedules",
                          "$JS.API.CONSUMER.CREATE.TASKS-${org}.orion-schedules",
                          "$JS.API.CONSUMER.CREATE.TASKS-${org}.orion-schedules.>",
                          "$JS.API.CONSUMER.DURABLE.CREATE.TASKS-${org}.orion-schedules",
                          "$JS.API.CONSUMER.DURABLE.CREATE.TASKS-${org}.orion-schedules.>",
                          "$JS.API.CONSUMER.MSG.NEXT.TASKS-${org}.orion-schedules",
                          "$JS.ACK.TASKS-${org}.orion-schedules.>",
                          "$JS.API.STREAM.INFO.WORKFLOWS-${org}",
                          "$JS.API.CONSUMER.INFO.WORKFLOWS-${org}.orion-approvals",
                          "$JS.API.CONSUMER.CREATE.WORKFLOWS-${org}.orion-approvals",
                          "$JS.API.CONSUMER.CREATE.WORKFLOWS-${org}.orion-approvals.>",
                          "$JS.API.CONSUMER.DURABLE.CREATE.WORKFLOWS-${org}.orion-approvals",
                          "$JS.API.CONSUMER.DURABLE.CREATE.WORKFLOWS-${org}.orion-approvals.>",
                          "$JS.API.CONSUMER.MSG.NEXT.WORKFLOWS-${org}.orion-approvals",
                          "$JS.ACK.WORKFLOWS-${org}.orion-approvals.>",
                          "delphi.ingest.orion-notes.>",
                          "delphi.ingest.orion-threads.>",
                        ]
                      }
                      subscribe = {
                        allow = ["_INBOX.>"]
                      }
                    }
                  }] : [],
                  org == "personal" ? [{
                    # pop-origin live streams (pop decisions §40): ephemeral
                    # push consumers (ack none, inactive_threshold 10s) on
                    # `SESSIONLOG-personal`, created only through the FILTERED
                    # create subject so the server checks the filter, for the
                    # Daimyo per-session log subjects
                    # (`daimyo.personal.sessionlog.<session>`, Daimyo spec
                    # §12.2) pop.tf grants to Pop projects; delivery
                    # and API replies on pop-origin's own `_INBOX_poplive`
                    # prefix. Read-only: no publishes to data subjects, no acks,
                    # no durable consumers, no stream or consumer deletes.
                    user = local.events_nats_pop_live_personal_uri
                    permissions = {
                      publish = {
                        allow = [
                          "$JS.API.CONSUMER.CREATE.SESSIONLOG-${org}.*.daimyo.${org}.sessionlog.>",
                        ]
                      }
                      subscribe = {
                        allow = ["_INBOX_poplive.>"]
                      }
                    }
                  }] : [],
                )
              },
              org == "personal" ? {
                imports = [
                  {
                    service = {
                      account = "DELPHI"
                      subject = "delphi.ingest.orion-notes.>"
                    }
                  },
                  {
                    service = {
                      account = "DELPHI"
                      subject = "delphi.ingest.orion-threads.>"
                    }
                  },
                ]
              } : {},
            )
          }
        )
      }
    }

    service = {
      enabled = true
      merge = {
        metadata = {
          annotations = {
            "io.cilium/lb-ipam-ips" = local.events_nats_vip
          }
        }
        spec = {
          type                  = "LoadBalancer"
          externalTrafficPolicy = "Local"
        }
      }
    }

    podDisruptionBudget = {
      enabled = true
    }

    podTemplate = {
      topologySpreadConstraints = {
        "kubernetes.io/hostname" = {
          maxSkew           = 1
          whenUnsatisfiable = "DoNotSchedule"
        }
      }
      merge = {
        spec = {
          priorityClassName = local.aether_priority_classes.platform
          nodeSelector = {
            "kubernetes.io/arch" = "amd64"
          }
          securityContext = {
            fsGroup = 65532
            seccompProfile = {
              type = "RuntimeDefault"
            }
          }
        }
      }
    }

    container = {
      env = {
        # Go does not read the container limit by itself. Without this the garbage
        # collector lets the heap grow into the limit and the kernel kills the server.
        GOMEMLIMIT = "1800MiB"
      }
      resources = {
        requests = {
          cpu    = "50m"
          memory = "128Mi"
        }
        limits = {
          memory = "2Gi"
        }
      }
      merge = {
        securityContext = local.events_nats_restricted_security_context
      }
    }

    reloader = {
      enabled = true
      merge = {
        resources = {
          requests = {
            cpu    = "10m"
            memory = "16Mi"
          }
          limits = {
            memory = "64Mi"
          }
        }
        securityContext = local.events_nats_restricted_security_context
      }
    }

    promExporter = {
      enabled = true
      port    = 7777
      merge = {
        resources = {
          requests = {
            cpu    = "10m"
            memory = "32Mi"
          }
          limits = {
            memory = "128Mi"
          }
        }
        securityContext = local.events_nats_restricted_security_context
      }
    }

    natsBox = {
      enabled = false
    }
  })]
}

# --- Strict default-deny CiliumNetworkPolicy on `events` ---------------------

resource "kubernetes_manifest" "events_nats_network_policy" {
  depends_on = [
    helm_release.cilium,
    helm_release.aether_nats,
    kubernetes_manifest.cilium_cluster_baseline_network,
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "aether-nats"
      namespace = local.events_ns
      labels    = local.events_nats_labels
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "app.kubernetes.io/name"     = "nats"
          "app.kubernetes.io/instance" = "aether-nats"
        }
      }
      enableDefaultDeny = {
        ingress = true
        egress  = true
      }
      ingress = [
        {
          # Intra-namespace peers: Raft cluster routes (:6222), client/smoke (:4222), monitor (:8222).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.events_ns
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
              { port = "6222", protocol = "TCP" },
              { port = "8222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Daimyo control-plane servers only (never agent task/sandbox pods).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.daimyo_ns
              "app.kubernetes.io/name"      = "daimyo"
              "app.kubernetes.io/component" = "server"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # wasmCloud runtime-operator + hostgroups in `wasmcloud-system` and `pop`.
          fromEndpoints = [
            {
              matchLabels = {
                "io.kubernetes.pod.namespace" = "wasmcloud-system"
                "wasmcloud.com/name"          = "runtime-operator"
              }
            },
            {
              matchLabels = {
                "io.kubernetes.pod.namespace" = "wasmcloud-system"
                "wasmcloud.com/name"          = "hostgroup"
              }
            },
            {
              matchLabels = {
                "io.kubernetes.pod.namespace" = local.pop_namespace
                "wasmcloud.com/name"          = "hostgroup"
                "wasmcloud.com/hostgroup"     = "pop"
              }
            },
            # One-shot creation of pop's shared POP / POP_PREVIEW streams with
            # the pop host group's own POP_DATA identity (k8s-apps pop_fn_data.tf).
            {
              matchLabels = {
                "io.kubernetes.pod.namespace" = local.pop_namespace
                "app"                         = "pop-fn-streams"
              }
            },
          ]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Turmeric runtime roles (`ingest`, `worker`, `api`; never CNPG).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.turmeric_namespace
              "app.kubernetes.io/instance"  = "turmeric"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # The scoring worker uses direct RPC and has no NATS identity.
          fromEndpoints = [for app in ["augur", "augur-trainer"] : {
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["augur"].name
              "app.kubernetes.io/name"      = app
            }
          }]
          toPorts = [{ ports = [{ port = "4222", protocol = "TCP" }] }]
        },
        {
          # Delphi search/RAG server (publishes delphi.record.indexed.<collection>; never CNPG).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["delphi"].name
              "app.kubernetes.io/instance"  = "delphi"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Cicada v2 controller (durable pull consumers on `GITLAB` and `TASKS-<org>`; never CNPG).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["cicada"].name
              "app.kubernetes.io/name"      = "cicada"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Metatron control plane (durable pull consumer on `TASKS-personal` for Daimyo swarms).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["metatron"].name
              "app.kubernetes.io/name"      = "metatron"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # pop-origin live streams (ephemeral push consumers on `SESSIONLOG-personal`),
          # pop-api platform event publisher (`POP` stream: `pop.<org>.feedback.submitted`)
          # and both services' Pop app data in `POP_DATA`.
          fromEndpoints = [
            {
              matchLabels = {
                "io.kubernetes.pod.namespace" = local.pop_namespace
                "app.kubernetes.io/component" = "origin"
              }
            },
            {
              matchLabels = {
                "io.kubernetes.pod.namespace" = local.pop_namespace
                "app.kubernetes.io/component" = "api"
              }
            },
          ]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Orion app (durable pull consumers on `TASKS-personal` and `WORKFLOWS-personal`).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["orion"].name
              "app"                         = "orion"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Orion CNPG: pg_jetstream publishes vault_file changes to DELPHI_INGEST
          # as spiffe://aether.shdr.ch/nats/delphi/source/orion (orion-notes subjects only).
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["orion"].name
              "cnpg.io/cluster"             = "orion-cnpg"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Osprey CNPG: pg_jetstream publishes osprey_sources/osprey_doc_chunks
          # changes to DELPHI_INGEST as spiffe://aether.shdr.ch/nats/delphi/source/osprey.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["osprey"].name
              "cnpg.io/cluster"             = "osprey-cnpg"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Pop CNPG: pg_jetstream wakes jobs and stores schedules on `POP`
          # as spiffe://aether.shdr.ch/nats/pop-data/postgres.
          fromEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.pop_namespace
              "cnpg.io/cluster"             = "pop"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # Daimyo dev test clients (Coder workspaces running under SA `default`,
          # matching the `daimyo-dev-workspace` RoleBinding, plus pods in `daimyo-dev`).
          fromEndpoints = [
            {
              matchLabels = {
                "io.kubernetes.pod.namespace"         = local.coder_namespace
                "io.cilium.k8s.policy.serviceaccount" = "default"
              }
            },
            {
              matchLabels = {
                "io.kubernetes.pod.namespace" = module.namespace["daimyo-dev"].name
              }
            },
          ]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
        {
          # OTel cluster collector scraping `prometheus-nats-exporter` on :7777.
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
              { port = "7777", protocol = "TCP" },
            ]
          }]
        },
        {
          # Authorized off-cluster clients via Cilium L2 VIP 10.0.3.30:4222
          # (`externalTrafficPolicy: Local` preserves client source IPs):
          #   - 10.0.3.7/32    GitLab VM (`so/gitlab-stream` sidecar)
          #   - 10.0.2.3/32    monitoring-stack (ClickHouse change-events sink)
          #   - 10.0.2.0/24    VLAN 2 Infra
          #   - 10.0.4.0/24    VLAN 4 Personal (operator CLI)
          #   - 192.168.2.0/24 Management LAN
          #   - 100.64.0.0/10  Tailscale Admin GW
          fromCIDR = [
            "10.0.3.7/32",
            "10.0.2.3/32",
            "10.0.2.0/24",
            "10.0.4.0/24",
            "192.168.2.0/24",
            "100.64.0.0/10",
          ]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
            ]
          }]
        },
      ]
      egress = [
        {
          # Intra-namespace cluster routes (:6222) and loopback/peer traffic.
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.events_ns
            }
          }]
          toPorts = [{
            ports = [
              { port = "4222", protocol = "TCP" },
              { port = "6222", protocol = "TCP" },
            ]
          }]
        },
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}
