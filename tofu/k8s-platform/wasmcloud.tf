# =============================================================================
# wasmCloud v2 Runtime Operator
# =============================================================================
# K8s-native WebAssembly runtime. The chart installs:
#   - operator         (CRD reconciler for WorkloadDeployment / Artifact / Host)
#   - hostGroup-*      (Deployment per hostGroup, one wasmCloud host per replica)
#
# NATS coordination is consolidated onto the shared `aether-nats` cluster in
# `events` (`nats.enabled = false`) with auto-rotated 24h `step-ca` mTLS client
# certificates (`WASMCLOUD` account for operator/schedulers/default data plane,
# isolated `POP_DATA` account for `pop`'s untrusted function data plane).
#
# CRDs installed (group: runtime.wasmcloud.dev / v1alpha1):
#   Artifact, Host, Workload, WorkloadDaemonSet, WorkloadReplicaSet, WorkloadDeployment
#
# Notes:
#   - The deprecated runtime-gateway is disabled (operator now manages
#     EndpointSlices for WorkloadDeployments via spec.kubernetes.service).
#   - Pi-only host placement is NOT enforced here. The chart doesn't expose
#     nodeSelector/affinity on hostGroups, so once the Pi nodes join we add a
#     Kyverno mutate policy (see kyverno.tf) targeting Deployments named
#     `hostgroup-*` in `wasmcloud-system`. Until then, hosts schedule freely.

locals {
  wasmcloud_chart_version = "2.13.1"
  wasmcloud_ns            = "wasmcloud-system"
  wasmcloud_labels = {
    "app.kubernetes.io/managed-by" = "opentofu"
    "app.kubernetes.io/part-of"    = "wasmcloud"
  }
  wasmcloud_nats_certs = {
    "wasmcloud-operator-tls"      = local.events_nats_wasmcloud_operator_uri
    "wasmcloud-runtime-tls"       = local.events_nats_wasmcloud_runtime_uri
    "wasmcloud-data-tls"          = local.events_nats_wasmcloud_data_uri
    "wasmcloud-ops-events-ro-tls" = local.events_nats_wasmcloud_ops_ro_uri
    "wasmcloud-ops-events-rw-tls" = local.events_nats_wasmcloud_ops_rw_uri
  }
  pop_wasmcloud_nats_certs = {
    "wasmcloud-runtime-tls" = local.events_nats_wasmcloud_pop_runtime_uri
    "wasmcloud-data-tls"    = local.events_nats_wasmcloud_pop_data_uri
  }

  # --- pop function data (so/pop decisions §42–§45) ------------------------
  # pop's own wash build (so/pop host/, CI job package:host) adds the native
  # `pop:postgres` host plugin. null keeps the stock host image: pop-api
  # (fnData.enabled in pop.tf) must stay off until this is set, because a
  # workload importing pop:postgres cannot bind on the stock host.
  # so/pop main a302698 (pipeline #29281).
  pop_host_image = {
    registry   = "registry.gitlab.home.shdr.ch"
    repository = "so/pop/pop-host"
    tag        = "a3026982914e0f377bec9c5a9e367393b846f0e0@sha256:787f535da1460405f212a45f8bf387e4708da5a37368a98f9452d077028baa30"
  }
  # Extra NATS grants for pop apps, beyond each app's own `pop.<org>.<project>.>`.
  # Keyed "<org>/<project>"; production deploys only. Every subject here must
  # also be imported into the POP_DATA account (events_nats.tf), read-only
  # unless the export says otherwise, e.g.
  #   "aether/sessions" = { subjects = ["daimyo.personal.sessionlog.>"], streams = [] }
  pop_fn_nats_grants = {}
  pop_fn_nats_subject_ceiling = join(",", distinct(concat(
    ["pop.>", "pop-preview.>"], flatten([for g in values(local.pop_fn_nats_grants) : g.subjects]),
  )))
  pop_fn_nats_stream_ceiling = join(",", distinct(concat(
    ["POP", "POP_PREVIEW"], flatten([for g in values(local.pop_fn_nats_grants) : g.streams]),
  )))
}

# Key the pop:postgres role passwords derive from (HMAC per role): pop-api
# sets them, the pop host group connects with them, nothing stores them.
resource "random_password" "pop_fn_db_key" {
  length  = 64
  special = false
}

resource "kubernetes_secret_v1" "pop_fn_db_key" {
  depends_on = [module.namespace["pop"]]
  metadata {
    name      = "pop-fn-db-key"
    namespace = local.pop_namespace
    labels    = local.wasmcloud_labels
  }
  type = "Opaque"
  data = { key = random_password.pop_fn_db_key.result }
}

# pop-api reads the declared extra grants (POP_FN_NATS_GRANTS_FILE, chart
# fnData.natsGrants.configMap).
resource "kubernetes_config_map_v1" "pop_fn_nats_grants" {
  depends_on = [module.namespace["pop"]]
  metadata {
    name      = "pop-fn-nats-grants"
    namespace = local.pop_namespace
    labels    = local.wasmcloud_labels
  }
  data = { "grants.json" = jsonencode(local.pop_fn_nats_grants) }
}

# --- step-ca issuers & 24h auto-rotated NATS mTLS client certificates --------

resource "kubernetes_secret_v1" "wasmcloud_step_ca_provisioner" {
  depends_on = [module.namespace["wasmcloud-system"]]

  metadata {
    name      = "step-ca-provisioner"
    namespace = local.wasmcloud_ns
    labels    = local.wasmcloud_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "wasmcloud_step_issuer" {
  depends_on = [
    helm_release.step_issuer,
    kubernetes_secret_v1.wasmcloud_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.wasmcloud_ns
      labels    = local.wasmcloud_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.wasmcloud_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.wasmcloud_ns
        }
      }
    }
  })
}

resource "kubectl_manifest" "wasmcloud_nats_certs" {
  for_each   = local.wasmcloud_nats_certs
  depends_on = [kubectl_manifest.wasmcloud_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = each.key
      namespace = local.wasmcloud_ns
      labels    = local.wasmcloud_labels
    }
    spec = {
      secretName  = each.key
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = each.key
      uris       = [each.value]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

resource "kubernetes_secret_v1" "pop_step_ca_provisioner" {
  depends_on = [module.namespace["pop"]]

  metadata {
    name      = "step-ca-provisioner"
    namespace = local.pop_namespace
    labels    = local.wasmcloud_labels
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

resource "kubectl_manifest" "pop_step_issuer" {
  depends_on = [
    helm_release.step_issuer,
    kubernetes_secret_v1.pop_step_ca_provisioner,
  ]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = local.pop_namespace
      labels    = local.wasmcloud_labels
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.pop_step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = local.pop_namespace
        }
      }
    }
  })
}

resource "kubectl_manifest" "pop_wasmcloud_nats_certs" {
  for_each   = local.pop_wasmcloud_nats_certs
  depends_on = [kubectl_manifest.pop_step_issuer]

  yaml_body = yamlencode({
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = each.key
      namespace = local.pop_namespace
      labels    = local.wasmcloud_labels
    }
    spec = {
      secretName  = each.key
      duration    = "24h"
      renewBefore = "8h"
      privateKey = {
        algorithm = "ECDSA"
        size      = 256
      }
      usages     = ["client auth"]
      commonName = "pop-${each.key}"
      uris       = [each.value]
      issuerRef = {
        name  = "step-ca"
        kind  = "StepIssuer"
        group = "certmanager.step.sm"
      }
    }
  })
}

# Helm never updates CRDs on `helm upgrade`; keep the chart's CRDs synced to
# `wasmcloud_chart_version` via server-side apply before upgrading the release.
resource "terraform_data" "wasmcloud_crds" {
  triggers_replace = [local.wasmcloud_chart_version]

  provisioner "local-exec" {
    command = <<-EOT
      set -euo pipefail
      TMP_DIR=$(mktemp -d)
      trap 'rm -rf "$TMP_DIR"' EXIT
      umask 077
      printf '%s' "$KUBECONFIG_RAW" > "$TMP_DIR/kubeconfig"
      helm pull oci://ghcr.io/wasmcloud/charts/runtime-operator \
        --version "${local.wasmcloud_chart_version}" \
        --untar --untardir "$TMP_DIR" >/dev/null
      KUBECONFIG="$TMP_DIR/kubeconfig" kubectl apply --server-side --force-conflicts \
        -f "$TMP_DIR/runtime-operator/crds/"
    EOT
    environment = {
      KUBECONFIG_RAW = local.kubeconfig_raw
    }
  }
}

resource "helm_release" "wasmcloud" {
  depends_on = [
    helm_release.cilium,
    helm_release.aether_nats,
    kubernetes_manifest.events_nats_network_policy,
    module.namespace["pop"],
    kubernetes_secret_v1.pop_gitlab_registry,
    kubectl_manifest.wasmcloud_nats_certs,
    kubectl_manifest.pop_wasmcloud_nats_certs,
    kubernetes_secret_v1.pop_fn_db_key,
    terraform_data.wasmcloud_crds,
  ]

  name             = "wasmcloud"
  repository       = "oci://ghcr.io/wasmcloud/charts"
  chart            = "runtime-operator"
  namespace        = local.wasmcloud_ns
  create_namespace = false
  version          = local.wasmcloud_chart_version
  wait             = true
  timeout          = 600
  max_history      = 5

  values = [yamlencode({
    # Authenticate directly to shared `aether-nats` using `step-ca` mTLS certs.
    global = {
      nats = {
        schedulerUrl = local.events_nats_url
        dataUrl      = local.events_nats_url
      }
      tls = { enabled = true }
      certificates = {
        generate               = false
        operatorCertSecretName = "wasmcloud-operator-tls"
        runtimeCertSecretName  = "wasmcloud-runtime-tls"
        dataCertSecretName     = "wasmcloud-data-tls"
      }
      image = {
        pullSecrets = [{ name = "gitlab-registry" }]
      }
    }

    # Consolidated onto shared `aether-nats` in `events`.
    nats = {
      enabled = false
    }

    # Deprecated since 2.0.3 — operator routes via EndpointSlices instead.
    gateway = {
      enabled = false
    }

    # Two host pods for fault tolerance. Host memory is mostly what the
    # components cost: 2.5.2 hosts sat near 400Mi, so a 512Mi limit left ~90Mi
    # and deploying a 13MB jco (StarlingMonkey) component OOM-killed a default
    # host; 2.10.3 hosts idle at 7–32Mi. The limit is also the host's
    # guest-memory ceiling since 2.9 (WASH_HOST_MAX_GUEST_MEMORY).
    # arm-pool preference comes from the existing aether-k8s-arch-labeler +
    # arm-pool-guardrails chain (multi-arch host images qualify automatically).
    runtime = {
      hostGroups = [
        {
          name      = "default"
          namespace = "wasmcloud-system"
          replicas  = 2
          service   = { type = "ClusterIP" }
          http      = { enabled = true, port = 9191, tls = { enabled = false } }
          webgpu    = { enabled = false }
          wasip3    = { enabled = false }
          resources = {
            requests = { cpu = "75m", memory = "128Mi" }
            limits   = { cpu = "500m", memory = "1Gi" }
          }
          extraArgs = ["--wasi-otel"]
          env = [
            { name = "OTEL_EXPORTER_OTLP_ENDPOINT", value = local.pop_otel_grpc_endpoint },
            { name = "OTEL_EXPORTER_OTLP_PROTOCOL", value = "grpc" },
            { name = "OTEL_RESOURCE_ATTRIBUTES", value = "service.namespace=wasmcloud-system,deployment.environment.name=home" },
          ]
        },
        {
          name      = "pop"
          namespace = "pop"
          replicas  = 2
          service   = { type = "ClusterIP" }
          http      = { enabled = true, port = 9191, tls = { enabled = false } }
          webgpu    = { enabled = false }
          wasip3    = { enabled = false }
          resources = {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { cpu = "500m", memory = "2Gi" }
          }
          # No --enable-meters: on wash 2.5.2 its fuel metering made every
          # pop function (wstd Rust and jco TS alike) fail with HTTP 500
          # ("oneshot channel closed but no response was sent"); reproduced
          # locally with `wash dev --enable-meters` against the same component.
          extraArgs = ["--wasi-otel"]
          image     = local.pop_host_image
          # wasmcloud-nats's interfaces are async.
          wasmProposals = ["component-model-async"]
          # Host and wasi-otel plugin telemetry go to the collector's gRPC port
          # (pop-api/pop-origin use OTLP/HTTP on 4318). Since 2.10 the host's
          # OTel init follows the env spec, whose default protocol is
          # http/protobuf, so gRPC is pinned explicitly.
          # POP_FN_PG_*: the pop:postgres plugin (pop host image only). Each
          # workload is bound to the database pop-api named for it; the role
          # password is derived from the mounted key, never configured.
          env = [
            { name = "OTEL_EXPORTER_OTLP_ENDPOINT", value = local.pop_otel_grpc_endpoint },
            { name = "OTEL_EXPORTER_OTLP_PROTOCOL", value = "grpc" },
            { name = "OTEL_RESOURCE_ATTRIBUTES", value = "service.namespace=pop,deployment.environment.name=home" },
            { name = "POP_FN_PG_HOST", value = "pop-rw.${local.pop_namespace}.svc.cluster.local" },
            { name = "POP_FN_PG_PORT", value = "5432" },
            { name = "POP_FN_PG_KEY_FILE", value = "/var/run/pop/fn-db-key/key" },
          ]
          volumes = [{
            name = "pop-fn-db-key"
            secret = {
              secretName  = kubernetes_secret_v1.pop_fn_db_key.metadata[0].name
              defaultMode = 288 # 0440; readable by host fsGroup 65532
            }
          }]
          volumeMounts = [{ name = "pop-fn-db-key", mountPath = "/var/run/pop/fn-db-key", readOnly = true }]
          # Functions' NATS: the host's POP_DATA data-plane connection (servers
          # left out, so the data cert comes with it). These are ceilings;
          # pop-api narrows every workload to its own app's subjects/streams.
          plugins = [
            {
              id                   = "wasmcloud-nats"
              allowedHosts         = ["${local.events_nats_service_fqdn}:4222"]
              allowedIpNameLookups = [local.events_nats_service_fqdn]
              config = {
                subject-allow = local.pop_fn_nats_subject_ceiling
                stream-allow  = local.pop_fn_nats_stream_ceiling
              }
            },
          ]
        },
        # molecule spike: wasm agents with a shell (brush) and files. Kept off
        # `default` so a heavy agent component cannot OOM the aether
        # components' hosts; workloads opt in with hostSelector
        # { hostgroup = "daimyo" } (canary and reaper pin `default`). The
        # workspace volume is what components preopen as their working tree.
        {
          name      = "daimyo"
          namespace = "wasmcloud-system"
          replicas  = 1
          service   = { type = "ClusterIP" }
          http      = { enabled = true, port = 9191, tls = { enabled = false } }
          webgpu    = { enabled = false }
          wasip3    = { enabled = false }
          resources = {
            requests = { cpu = "50m", memory = "256Mi" }
            limits   = { cpu = "2", memory = "2Gi" }
          }
          extraArgs = ["--wasi-otel"]
          env = [
            { name = "OTEL_EXPORTER_OTLP_ENDPOINT", value = local.pop_otel_grpc_endpoint },
            { name = "OTEL_EXPORTER_OTLP_PROTOCOL", value = "grpc" },
            { name = "OTEL_RESOURCE_ATTRIBUTES", value = "service.namespace=daimyo,deployment.environment.name=home" },
          ]
          volumes      = [{ name = "workspace", emptyDir = { sizeLimit = "2Gi" } }]
          volumeMounts = [{ name = "workspace", mountPath = "/var/molecule/workspace" }]
        },
        # Declarative NATS -> Wasm workload platform (`hostgroup-ops`).
        # Hosts cluster automation components deployed via `./modules/wasm_workload`
        # (`aether-k8s-roller`, etc.). Isolated from `default` so only ops
        # components hold the K8s API CA trust bundle and `EVENTS` NATS bindings:
        #   - default / `events-ro`: read-only `EVENTS/GITLAB` (`gitlab.>`)
        #   - `events-rw`: read `GITLAB` + publish derived `deploy.>`/`ops.>`/`aether.>`
        {
          name              = "ops"
          namespace         = "wasmcloud-system"
          replicas          = 1
          service           = { type = "ClusterIP" }
          http              = { enabled = true, port = 9191, tls = { enabled = false } }
          webgpu            = { enabled = false }
          wasmProposals     = ["component-model-async"]
          httpClientCaPaths = ["/k8s-ca/ca.crt"]
          resources = {
            requests = { cpu = "50m", memory = "128Mi" }
            limits   = { cpu = "500m", memory = "512Mi" }
          }
          extraArgs = ["--wasi-otel"]
          env = [
            { name = "OTEL_EXPORTER_OTLP_ENDPOINT", value = local.pop_otel_grpc_endpoint },
            { name = "OTEL_EXPORTER_OTLP_PROTOCOL", value = "grpc" },
            { name = "OTEL_RESOURCE_ATTRIBUTES", value = "service.namespace=wasmcloud-ops,deployment.environment.name=home" },
          ]
          volumes = [
            {
              name      = "k8s-ca"
              configMap = { name = "kube-root-ca.crt" }
            },
            {
              name = "wasmcloud-ops-events-ro-tls"
              secret = {
                secretName  = "wasmcloud-ops-events-ro-tls"
                defaultMode = 288 # 0440; readable by host fsGroup 65532
              }
            },
            {
              name = "wasmcloud-ops-events-rw-tls"
              secret = {
                secretName  = "wasmcloud-ops-events-rw-tls"
                defaultMode = 288 # 0440; readable by host fsGroup 65532
              }
            },
          ]
          volumeMounts = [
            { name = "k8s-ca", mountPath = "/k8s-ca", readOnly = true },
            { name = "wasmcloud-ops-events-ro-tls", mountPath = "/wasmcloud-ops-events-ro-tls", readOnly = true },
            { name = "wasmcloud-ops-events-rw-tls", mountPath = "/wasmcloud-ops-events-rw-tls", readOnly = true },
          ]
          plugins = [
            {
              id                   = "wasmcloud-nats"
              allowedHosts         = ["${local.events_nats_service_fqdn}:4222"]
              allowedIpNameLookups = [local.events_nats_service_fqdn]
              # Default binding for unnamed `wasmcloud:nats@0.1.4` workloads (read-only EVENTS/GITLAB).
              config = {
                servers       = local.events_nats_url
                tls-ca        = "/wasmcloud-ops-events-ro-tls/ca.crt"
                tls-cert      = "/wasmcloud-ops-events-ro-tls/tls.crt"
                tls-key       = "/wasmcloud-ops-events-ro-tls/tls.key"
                subject-allow = "gitlab.>"
                stream-allow  = "GITLAB"
              }
              bindings = {
                "events-ro" = {
                  config = {
                    tls-ca        = "/wasmcloud-ops-events-ro-tls/ca.crt"
                    tls-cert      = "/wasmcloud-ops-events-ro-tls/tls.crt"
                    tls-key       = "/wasmcloud-ops-events-ro-tls/tls.key"
                    subject-allow = "gitlab.>"
                    stream-allow  = "GITLAB"
                  }
                }
                "events-rw" = {
                  config = {
                    tls-ca        = "/wasmcloud-ops-events-rw-tls/ca.crt"
                    tls-cert      = "/wasmcloud-ops-events-rw-tls/tls.crt"
                    tls-key       = "/wasmcloud-ops-events-rw-tls/tls.key"
                    subject-allow = "gitlab.>,deploy.>,ops.>,aether.>"
                    stream-allow  = "GITLAB"
                  }
                }
              }
            },
          ]
        },
      ]
    }

    operator = {
      # The informer cache grows with the cluster. At about 530 pods and 1,200
      # secrets the chart's 192Mi limit OOM-killed the operator 20 s after each
      # start, so workloads stopped starting.
      resources = {
        requests = { cpu = "100m", memory = "192Mi" }
        limits   = { memory = "512Mi" }
      }
      hostNamespaces   = ["wasmcloud-system", "pop"]
      allowSharedHosts = false
    }
  })]
}

locals {
  pop_registry_host = "registry.gitlab.home.shdr.ch"
}

# Credential-less: the chart's global.image.pullSecrets names `gitlab-registry`
# for every host group, so the pop host pods expect one in namespace `pop`.
# Function workloads carry no imagePullSecret (so/pop-functions is public, and
# the host would turn even this empty secret into failing Basic auth); the
# push/delete token is pop-api's alone (pop.tf, OpenBao pop/registry-token).
resource "kubernetes_secret_v1" "pop_gitlab_registry" {
  depends_on = [module.namespace["pop"]]
  metadata {
    name      = "gitlab-registry"
    namespace = module.namespace["pop"].name
  }
  type = "kubernetes.io/dockerconfigjson"
  data = {
    ".dockerconfigjson" = jsonencode({ auths = {} })
  }
}

# =============================================================================
# imagePullSecret for the home GitLab Container Registry
# =============================================================================
# WorkloadDeployments reference Wasm components stored in the private home
# GitLab Container Registry; the wasmCloud host pods pull those components
# using this secret. Referenced by name "gitlab-registry" from each
# WorkloadDeployment's spec.template.spec.components[].imagePullSecret, and
# also wired into the chart's global.image.pullSecrets so the operator and
# host images themselves can be pulled from a mirror if ever needed.
#
# Currently uses the GitLab root account. Migrate to a scoped GitLab deploy
# token with `read_registry` scope once one is provisioned.

locals {
  wasmcloud_registry_host     = "registry.gitlab.home.shdr.ch"
  wasmcloud_registry_user     = local.secrets["gitlab.registry_pull_user"]
  wasmcloud_registry_password = local.secrets["gitlab.registry_pull_token"]
}

resource "kubernetes_secret_v1" "wasmcloud_gitlab_registry" {
  depends_on = [helm_release.wasmcloud]

  metadata {
    name      = "gitlab-registry"
    namespace = "wasmcloud-system"
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = {
        (local.wasmcloud_registry_host) = {
          username = local.wasmcloud_registry_user
          password = local.wasmcloud_registry_password
          auth     = base64encode("${local.wasmcloud_registry_user}:${local.wasmcloud_registry_password}")
        }
      }
    })
  }
}
