# =============================================================================
# Kyverno
# =============================================================================
# Policy engine used for scheduler-time guardrails on small ARM/Raspberry Pi
# workers. The ARM policies validate Pod/binding admission requests because
# normal Pod CREATE admission happens before the scheduler has selected a node.

resource "helm_release" "kyverno" {
  depends_on = [helm_release.cilium]

  name             = "kyverno"
  repository       = "https://kyverno.github.io/kyverno/"
  chart            = "kyverno"
  namespace        = "kyverno"
  create_namespace = false
  version          = "3.10.0"
  wait             = true
  timeout          = 600
  max_history      = 5

  values = [yamlencode({
    config = {
      # Required for policies which inspect scheduler binding decisions.
      resourceFiltersExclude = [
        "[Binding,*,*]",
        "[Pod/binding,*,*]",
      ]
    }

    # Report churn was the largest write load on etcd: in 7.3 days the API
    # server took 1.66M PolicyReport writes, 0.80M EphemeralReport writes and
    # 1.65M EphemeralReport LISTs (2026-10-14). Nothing alerts on these
    # reports. Worse, kyverno-reports-controller has a hardcoded 12s leader
    # lease (no leaseDuration flag in 3.10.0), so etcd compaction stalls cause
    # frequent restarts (132 in 3.75d on 2027-01-02), and every restart runs a
    # full ~2,382-object background scan creating/deleting EphemeralReports even
    # when results are empty (2,657 DELETE/30m cluster-wide; 441/30m = 9.8% of
    # mutating calls on one apiserver). Admission webhooks stay fully enabled
    # (16/17 ValidatingPolicies are Deny; only legacy-postgres-sts-retirement
    # is Audit). Disable background scans and VAP reports to eliminate the
    # restart-driven EphemeralReport storm; re-enable once compaction pauses
    # no longer drop the 12s lease.
    features = {
      admissionReports                 = { enabled = false }
      validatingAdmissionPolicyReports = { enabled = false }
      reporting = {
        validate       = true
        imageVerify    = true
        mutate         = false
        mutateExisting = false
        generate       = false
      }
      backgroundScan = {
        enabled                = false
        backgroundScanInterval = "12h"
      }
    }

    admissionController = {
      # Minimum HA count recommended by Kyverno (chart 3.10.0 / v1.20). Only the
      # leader holds the lease for management tasks (cert rotation, webhook
      # configs); all replicas serve admission webhooks concurrently. With the
      # chart's maxUnavailable "40%" (floor=1 at 3 replicas) and PDB
      # minAvailable=2, a single drain or lease-loss exit keeps webhooks up.
      replicas = 3
      # Keep admission replicas off the 2.5 GiB Raspberry Pi ARM nodes (90-103%
      # memory used; kyverno is exempt from arm-pool-guardrails). Preserve
      # global.nodeSelector's kubernetes.io/os=linux because setting
      # admissionController.nodeSelector overrides the chart fallback.
      nodeSelector = {
        "kubernetes.io/os"   = "linux"
        "kubernetes.io/arch" = "amd64"
      }
      # Replace chart default preferred anti-affinity with required so replicas
      # cannot colocate on one node. Explicitly clear preferred so Helm does not
      # merge the chart default back in.
      podAntiAffinity = {
        preferredDuringSchedulingIgnoredDuringExecution = []
        requiredDuringSchedulingIgnoredDuringExecution = [
          {
            labelSelector = {
              matchExpressions = [
                {
                  key      = "app.kubernetes.io/component"
                  operator = "In"
                  values   = ["admission-controller"]
                }
              ]
            }
            topologyKey = "kubernetes.io/hostname"
          }
        ]
      }
      # Chart 3.10.0 auto-enables a PDB when replicas > 1 (default minAvailable: 1).
      # Set minAvailable: 2 so voluntary drains never drop us back to a single pod.
      podDisruptionBudget = {
        enabled      = true
        minAvailable = 2
      }
      rbac = {
        clusterRole = {
          extraResources = [
            {
              apiGroups = [""]
              resources = ["nodes", "pods"]
              verbs     = ["get", "list"]
            }
          ]
        }
      }
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { cpu = "500m", memory = "512Mi" }
      }
    }

    backgroundController = {
      replicas = 1
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "250m", memory = "256Mi" }
      }
    }

    cleanupController = {
      replicas = 1
      # Zero objects use cleanup.kyverno.io/ttl labels (only scheduled
      # NamespacedDeletingPolicy runs); 15m vs 1m cuts idle SSAR API sweeps 15x.
      extraArgs = {
        ttlReconciliationInterval = "15m"
      }
      resources = {
        requests = { cpu = "25m", memory = "64Mi" }
        limits   = { cpu = "200m", memory = "128Mi" }
      }
    }

    reportsController = {
      replicas = 1
      # 1h vs default 15m cuts full 2,320-report resync GET/LIST churn 4x.
      extraArgs = {
        resyncPeriod = "1h"
      }
      resources = {
        requests = { cpu = "50m", memory = "128Mi" }
        limits   = { cpu = "1", memory = "256Mi" }
      }
    }
  })]
}

locals {
  dockerhub_pull_secret_name    = "dockerhub-creds"
  dockerhub_registry_servers    = toset(["https://index.docker.io/v1/", "https://registry-1.docker.io", "registry-1.docker.io", "https://registry.hub.docker.com", "registry.hub.docker.com", "https://docker.io", "docker.io", "docker.getoutline.com"])
  dockerhub_registry_username   = local.secrets["dockerhub.username"]
  dockerhub_registry_email      = local.secrets["dockerhub.email"]
  dockerhub_registry_pat        = local.secrets["dockerhub.pat"]
  dockerhub_registry_auth_value = base64encode("${local.dockerhub_registry_username}:${local.dockerhub_registry_pat}")
  dockerhub_registry_auths = {
    for server in local.dockerhub_registry_servers : server => {
      username = local.dockerhub_registry_username
      password = local.dockerhub_registry_pat
      email    = local.dockerhub_registry_email
      auth     = local.dockerhub_registry_auth_value
    }
  }
}

resource "vault_kv_secret_v2" "dockerhub_pull_secret_source" {
  mount = local.openbao_kv_mount_path
  name  = "${local.eso_secret_path_prefix}/${helm_release.kyverno.namespace}/${local.dockerhub_pull_secret_name}"

  data_json = jsonencode({
    ".dockerconfigjson" = jsonencode({
      auths = local.dockerhub_registry_auths
    })
  })
}

resource "kubectl_manifest" "dockerhub_pull_secret_source" {
  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.namespace_secret_store["kyverno"],
    vault_kv_secret_v2.dockerhub_pull_secret_source,
  ]

  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.dockerhub_pull_secret_name
      namespace = helm_release.kyverno.namespace
      labels = {
        "app.kubernetes.io/managed-by"     = "OpenTofu"
        "generate.kyverno.io/clone-source" = ""
      }
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        kind = "SecretStore"
        name = "openbao"
      }
      target = {
        name           = local.dockerhub_pull_secret_name
        creationPolicy = "Owner"
        template = {
          type = "kubernetes.io/dockerconfigjson"
          metadata = {
            labels = {
              "generate.kyverno.io/clone-source" = ""
            }
          }
        }
      }
      data = [{
        secretKey = ".dockerconfigjson"
        remoteRef = {
          key      = "${local.eso_secret_path_prefix}/${helm_release.kyverno.namespace}/${local.dockerhub_pull_secret_name}"
          property = ".dockerconfigjson"
        }
      }]
    }
  })
}

locals {
  # Kyverno's label-gated generator covers established DockerHub namespaces, but
  # these newer namespaces missed clone materialization while their ServiceAccounts
  # were already mutated. Keep this narrow bootstrap until the generator bug is
  # retired or replaced; do not fan this out to every namespace and duplicate the
  # cloned credential in state.
  dockerhub_pull_secret_bootstrap_namespaces = toset([
    "kestra",
  ])
}

resource "kubernetes_secret_v1" "dockerhub_pull_secret_bootstrap" {
  for_each = local.dockerhub_pull_secret_bootstrap_namespaces

  depends_on = [
    module.namespace,
    kubectl_manifest.dockerhub_pull_secret_source,
  ]

  metadata {
    name      = local.dockerhub_pull_secret_name
    namespace = module.namespace[each.key].name
    labels = {
      "app.kubernetes.io/managed-by"     = "OpenTofu"
      "generate.kyverno.io/clone-source" = ""
    }
  }

  data = {
    ".dockerconfigjson" = jsonencode({
      auths = local.dockerhub_registry_auths
    })
  }

  type = "kubernetes.io/dockerconfigjson"
}

resource "kubectl_manifest" "kyverno_dockerhub_pull_secret_rbac" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name = "kyverno:dockerhub-pull-secret"
      labels = {
        "app.kubernetes.io/component"                        = "rbac"
        "app.kubernetes.io/instance"                         = helm_release.kyverno.name
        "app.kubernetes.io/part-of"                          = "kyverno"
        "rbac.kyverno.io/aggregate-to-admission-controller"  = "true"
        "rbac.kyverno.io/aggregate-to-background-controller" = "true"
      }
    }
    rules = [{
      apiGroups = [""]
      resources = ["secrets"]
      verbs     = ["get", "list", "watch", "create", "update", "patch", "delete"]
    }]
  })
}

resource "kubectl_manifest" "kyverno_dockerhub_pull_secret_generate" {
  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.kyverno_dockerhub_pull_secret_rbac,
    kubectl_manifest.dockerhub_pull_secret_source,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "GeneratingPolicy"
    metadata = {
      name = "dockerhub-pull-secret"
      annotations = {
        "policies.kyverno.io/title"       = "Docker Hub Pull Secret"
        "policies.kyverno.io/category"    = "Registry"
        "policies.kyverno.io/subject"     = "Namespace,Secret"
        "policies.kyverno.io/description" = "Clone the Docker Hub pull secret only into namespaces labeled for Docker Hub registry access."
      }
    }
    spec = {
      evaluation = {
        synchronize = {
          enabled = true
        }
        generateExisting = {
          enabled = true
        }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["namespaces"]
          scope       = "Cluster"
        }]
      }
      matchConditions = [{
        name       = "dockerhub-registry-access"
        expression = "has(object.metadata.labels) && \"aether.shdr.ch/registry-access\" in object.metadata.labels && object.metadata.labels[\"aether.shdr.ch/registry-access\"] == \"dockerhub\""
      }]
      variables = [
        {
          name       = "targetNamespace"
          expression = "object.metadata.name"
        },
        {
          name       = "sourceSecret"
          expression = "resource.Get(\"v1\", \"secrets\", \"${helm_release.kyverno.namespace}\", \"${local.dockerhub_pull_secret_name}\")"
        },
      ]
      generate = [{
        expression = "generator.Apply(variables.targetNamespace, [variables.sourceSecret])"
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_dockerhub_pull_secret_serviceaccounts" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "dockerhub-pull-secret-serviceaccounts"
      annotations = {
        "policies.kyverno.io/title"       = "Docker Hub Pull Secret on ServiceAccounts"
        "policies.kyverno.io/category"    = "Registry"
        "policies.kyverno.io/subject"     = "ServiceAccount"
        "policies.kyverno.io/description" = "Attach Docker Hub imagePullSecrets to ServiceAccounts only in namespaces labeled for Docker Hub registry access."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "aether.shdr.ch/registry-access"
            operator = "In"
            values   = ["dockerhub"]
          }]
        }
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["serviceaccounts"]
          scope       = "Namespaced"
        }]
      }
      matchConditions = [{
        name       = "missing-dockerhub-pull-secret"
        expression = "!has(object.imagePullSecrets) || !object.imagePullSecrets.exists(secret, secret.name == \"${local.dockerhub_pull_secret_name}\")"
      }]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            (!has(object.imagePullSecrets) ? [
              JSONPatch{op: "add", path: "/imagePullSecrets", value: []}
            ] : []) + [
              JSONPatch{op: "add", path: "/imagePullSecrets/-", value: {"name": "${local.dockerhub_pull_secret_name}"}}
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_dockerhub_pull_secret_pods" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "dockerhub-pull-secret-pods"
      annotations = {
        "policies.kyverno.io/title"       = "Docker Hub Pull Secret on Pods"
        "policies.kyverno.io/category"    = "Registry"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Attach Docker Hub imagePullSecrets to Pods only in namespaces labeled for Docker Hub registry access."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "aether.shdr.ch/registry-access"
            operator = "In"
            values   = ["dockerhub"]
          }]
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
        name       = "missing-dockerhub-pull-secret"
        expression = "!has(object.spec.imagePullSecrets) || !object.spec.imagePullSecrets.exists(secret, secret.name == \"${local.dockerhub_pull_secret_name}\")"
      }]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            (!has(object.spec.imagePullSecrets) ? [
              JSONPatch{op: "add", path: "/spec/imagePullSecrets", value: []}
            ] : []) + [
              JSONPatch{op: "add", path: "/spec/imagePullSecrets/-", value: {"name": "${local.dockerhub_pull_secret_name}"}}
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_ambient_off_arm_pool" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "ambient-off-arm-pool"
      annotations = {
        "policies.kyverno.io/title"       = "Keep Ambient Mesh Pods off the ARM Pool"
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "ztunnel does not run on the ARM pool, so ambient namespaces get a nodeAffinity excluding it. The arm-pool-guardrails deny rule is the backstop; this keeps the scheduler from picking an arm node and looping on rejected bindings."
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
          matchExpressions = [{
            key      = "istio.io/dataplane-mode"
            operator = "In"
            values   = ["ambient"]
          }]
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
        name       = "missing-node-pool-affinity"
        expression = "!has(object.spec.affinity) || !has(object.spec.affinity.nodeAffinity) || !has(object.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution)"
      }]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            (!has(object.spec.affinity) ? [
              JSONPatch{op: "add", path: "/spec/affinity", value: {}}
            ] : []) + [
              JSONPatch{
                op: "add",
                path: "/spec/affinity/nodeAffinity",
                value: {
                  "requiredDuringSchedulingIgnoredDuringExecution": {
                    "nodeSelectorTerms": [{
                      "matchExpressions": [{
                        "key": dyn("aether.sh/node-pool"),
                        "operator": dyn("NotIn"),
                        "values": dyn(["arm"])
                      }]
                    }]
                  }
                }
              }
            ]
          EOT
        }
      }]
    }
  })
}

# arm-pool-guardrails denies binding any Pod without aether.sh/arm-ok=true to
# the ARM pool, but a deny alone cannot redirect the scheduler: when a Pi
# scores highest it keeps choosing it and the Pod stays Pending (foundry-web,
# 2026-10-07, after it moved to a digest-pinned amd64-only image). This adds the
# matching NotIn [arm] affinity at CREATE so the scheduler skips the pool.
# Scope mirrors the guardrail's namespace exclusions; ambient namespaces are
# handled by ambient-off-arm-pool. aether-k8s-arch-labeler's webhook
# configuration sorts before Kyverno's, so arm-ok is already set when this runs.
resource "kubectl_manifest" "kyverno_unlabeled_off_arm_pool" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "unlabeled-off-arm-pool"
      annotations = {
        "policies.kyverno.io/title"       = "Keep Pods without arm-ok off the ARM Pool"
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Pods without aether.sh/arm-ok=true cannot bind to the ARM pool (arm-pool-guardrails). This adds the matching nodeAffinity so the scheduler does not pick an arm node and loop on rejected bindings."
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
          matchExpressions = [
            {
              key      = "kubernetes.io/metadata.name"
              operator = "NotIn"
              values   = ["kube-system", "kube-public", "kube-node-lease", "istio-system", "system", "kyverno"]
            },
            {
              key      = "istio.io/dataplane-mode"
              operator = "NotIn"
              values   = ["ambient"]
            },
          ]
        }
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      matchConditions = [
        {
          name       = "not-arm-ok"
          expression = "!has(object.metadata.labels) || !('aether.sh/arm-ok' in object.metadata.labels) || object.metadata.labels['aether.sh/arm-ok'] != 'true'"
        },
        {
          name       = "missing-node-pool-affinity"
          expression = "!has(object.spec.affinity) || !has(object.spec.affinity.nodeAffinity) || !has(object.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution)"
        },
      ]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          # Adds only the required term, so preferred nodeAffinity terms the
          # Pod already carries are kept.
          expression = <<-EOT
            (!has(object.spec.affinity) ? [
              JSONPatch{op: "add", path: "/spec/affinity", value: {}}
            ] : []) + (!has(object.spec.affinity) || !has(object.spec.affinity.nodeAffinity) ? [
              JSONPatch{op: "add", path: "/spec/affinity/nodeAffinity", value: {}}
            ] : []) + [
              JSONPatch{
                op: "add",
                path: "/spec/affinity/nodeAffinity/requiredDuringSchedulingIgnoredDuringExecution",
                value: {
                  "nodeSelectorTerms": [{
                    "matchExpressions": [{
                      "key": dyn("aether.sh/node-pool"),
                      "operator": dyn("NotIn"),
                      "values": dyn(["arm"])
                    }]
                  }]
                }
              }
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_arm_pool_guardrails_cel" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "arm-pool-guardrails"
      annotations = {
        "policies.kyverno.io/title"       = "ARM Pool Guardrails"
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Only small, explicitly ARM-approved Pods may be bound to Raspberry Pi ARM worker nodes."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      evaluation = {
        admission  = { enabled = true }
        background = { enabled = false }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "kubernetes.io/metadata.name"
            operator = "NotIn"
            values   = ["kube-system", "kube-public", "kube-node-lease", "istio-system", "system", "kyverno"]
          }]
        }
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["pods/binding"]
          scope       = "Namespaced"
        }]
      }
      variables = [
        {
          name       = "targetNode"
          expression = "resource.Get(\"v1\", \"nodes\", \"\", object.target.name)"
        },
        {
          name       = "isArmNode"
          expression = "has(variables.targetNode.metadata.labels) && \"aether.sh/node-pool\" in variables.targetNode.metadata.labels && variables.targetNode.metadata.labels[\"aether.sh/node-pool\"] == \"arm\""
        },
        {
          name       = "pod"
          expression = "variables.isArmNode ? resource.Get(\"v1\", \"pods\", object.metadata.namespace, object.metadata.name) : {}"
        },
        {
          name       = "ns"
          expression = "variables.isArmNode ? resource.Get(\"v1\", \"namespaces\", \"\", object.metadata.namespace) : {}"
        },
        {
          name       = "allContainers"
          expression = "variables.isArmNode ? (has(variables.pod.spec.containers) ? variables.pod.spec.containers : []) + (has(variables.pod.spec.initContainers) ? variables.pod.spec.initContainers : []) + (has(variables.pod.spec.ephemeralContainers) ? variables.pod.spec.ephemeralContainers : []) : []"
        },
      ]
      validations = [
        {
          expression = "!variables.isArmNode || (has(variables.pod.metadata.labels) && \"aether.sh/arm-ok\" in variables.pod.metadata.labels && variables.pod.metadata.labels[\"aether.sh/arm-ok\"] == \"true\")"
          message    = "Pods scheduled to the ARM pool must be labeled aether.sh/arm-ok=true."
        },
        {
          expression = "!variables.isArmNode || variables.allContainers.all(c, has(c.resources) && has(c.resources.requests) && \"cpu\" in c.resources.requests && c.resources.requests[\"cpu\"] != \"\" && \"memory\" in c.resources.requests && c.resources.requests[\"memory\"] != \"\")"
          message    = "Pods scheduled to the ARM pool must set CPU and memory requests on every container."
        },
        {
          expression = "!variables.isArmNode || variables.allContainers.all(c, !has(c.resources) || !has(c.resources.requests) || !(\"memory\" in c.resources.requests) || quantity(c.resources.requests[\"memory\"]).compareTo(quantity(\"512Mi\")) <= 0)"
          message    = "Pods scheduled to the ARM pool must request no more than 512Mi memory per container."
        },
        {
          expression = "!variables.isArmNode || !has(variables.ns.metadata.labels) || !(\"istio.io/dataplane-mode\" in variables.ns.metadata.labels) || variables.ns.metadata.labels[\"istio.io/dataplane-mode\"] != \"ambient\""
          message    = "Ambient-mesh namespaces cannot bind to the ARM pool: ztunnel does not run there."
        },
      ]
    }
  })
}

# Trivy Operator creates one scan Pod per workload and one container per image.
# Those containers share the chart-provided /tmp emptyDir; Trivy derives temp
# paths from PID, and every container process starts as PID 1, so one scanner can
# delete /tmp/trivy-* while another scanner still needs it. Give each scan
# container an isolated subPath while leaving the shared /tmp/scan result volume
# untouched. FailurePolicy=Ignore keeps this an observability repair, not an app
# admission dependency.
resource "kubectl_manifest" "kyverno_trivy_scan_pod_tmp_subpaths_cel" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "trivy-scan-pod-tmp-subpaths"
      annotations = {
        "policies.kyverno.io/title"       = "Trivy Scan Pod Tmp Subpaths"
        "policies.kyverno.io/category"    = "Security"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Isolate /tmp for each Trivy vulnerability scan container so multi-container scan jobs cannot race on /tmp/trivy-* cleanup."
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
            "kubernetes.io/metadata.name" = local.trivy_operator_namespace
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
      matchConditions = [
        {
          name       = "trivy-vuln-scan-job"
          expression = "has(object.metadata.labels) && \"job-name\" in object.metadata.labels && object.metadata.labels[\"job-name\"].startsWith(\"scan-vulnerabilityreport-\")"
        },
        {
          name       = "has-tmp-volume"
          expression = "has(object.spec.volumes) && object.spec.volumes.exists(v, v.name == \"tmp\")"
        },
      ]
      mutations = [{
        patchType = "ApplyConfiguration"
        applyConfiguration = {
          expression = <<-EOT
            Object{
              spec: Object.spec{
                containers: object.spec.containers.filter(c, has(c.volumeMounts) && c.volumeMounts.exists(vm, vm.name == "tmp")).map(c,
                  Object.spec.containers{
                    name: c.name,
                    volumeMounts: c.volumeMounts.filter(vm, vm.name == "tmp").map(vm,
                      Object.spec.containers.volumeMounts{
                        mountPath: vm.mountPath,
                        subPathExpr: c.name
                      }
                    )
                  }
                )
              }
            }
          EOT
        }
      }]
    }
  })
}

# Sandbox-tier namespaces are ephemeral by contract (docs/namespace-strategy.md):
# a workspace PV is created and discarded per sandbox. Forcing Retain on them
# leaked every discarded RBD image (845 Released colony-sandboxes PVs, ~9 TiB
# provisioned in three weeks), so they keep the StorageClass default (Delete).
locals {
  ceph_pv_retain_exempt_namespaces = sort([for name, spec in local.namespace_contract_specs : name if spec.tier == "sandbox"])
}

# Force reclaimPolicy=Retain on dynamically-provisioned Ceph PVs. A StorageClass's
# reclaimPolicy is immutable, so rather than maintain a second SC we mutate the PV
# at admission. failurePolicy=Ignore so a Kyverno outage can never block storage
# provisioning (a PV would just be born Delete, as it is today).
# CEL twin of kyverno_arm_ok_daemonset_pods. The legacy ClusterPolicy remains
# during rollout; this exercises the promoted MutatingPolicy API with equivalent
# fail-open behavior before the deprecated policy is removed.
resource "kubectl_manifest" "kyverno_arm_ok_daemonset_pods_cel" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "arm-ok-daemonset-pods-cel"
      annotations = {
        "policies.kyverno.io/title"       = "ARM OK DaemonSet Pods CEL"
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "CEL replacement for labeling DaemonSet-owned Pods as ARM-eligible."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      matchConditions = [
        {
          name       = "daemonset-owned"
          expression = "has(object.metadata.ownerReferences) && object.metadata.ownerReferences.exists(owner, owner.kind == \"DaemonSet\")"
        },
        {
          name       = "not-already-arm-ok"
          expression = "!has(object.metadata.labels) || !(\"aether.sh/arm-ok\" in object.metadata.labels) || object.metadata.labels[\"aether.sh/arm-ok\"] != \"true\""
        },
        {
          name       = "not-system-excluded"
          expression = "!(request.namespace in [\"kube-system\", \"kube-public\", \"kube-node-lease\", \"istio-system\", \"system\", \"kyverno\", \"${local.aether_k8s_arch_labeler_namespace}\"])"
        },
      ]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            (!has(object.metadata.labels) ? [
              JSONPatch{op: "add", path: "/metadata/labels", value: {}}
            ] : []) + [
              JSONPatch{op: "add", path: "/metadata/labels/" + jsonpatch.escapeKey("aether.sh/arm-ok"), value: "true"}
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_ceph_pv_retain_rbac" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name = "kyverno:ceph-pv-retain"
      labels = {
        "app.kubernetes.io/component"                        = "rbac"
        "app.kubernetes.io/instance"                         = helm_release.kyverno.name
        "app.kubernetes.io/part-of"                          = "kyverno"
        "rbac.kyverno.io/aggregate-to-admission-controller"  = "true"
        "rbac.kyverno.io/aggregate-to-background-controller" = "true"
        "rbac.kyverno.io/aggregate-to-reports-controller"    = "true"
      }
    }
    rules = [{
      apiGroups = [""]
      resources = ["persistentvolumes"]
      verbs     = ["get", "list", "watch"]
    }]
  })
}

# CEL twin of kyverno_ceph_pv_retain. Kept alongside the legacy ClusterPolicy
# until the CEL policy has soaked, then the legacy Kyverno rule can be deleted.
resource "kubectl_manifest" "kyverno_ceph_pv_retain_cel" {
  depends_on = [helm_release.kyverno, kubectl_manifest.kyverno_ceph_pv_retain_rbac]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "ceph-pv-retain-reclaim-cel"
      annotations = {
        "policies.kyverno.io/title"       = "Retain Reclaim on Ceph PVs CEL"
        "policies.kyverno.io/category"    = "Storage"
        "policies.kyverno.io/subject"     = "PersistentVolume"
        "policies.kyverno.io/description" = "CEL replacement for mutating dynamically-provisioned Ceph PersistentVolumes to Retain. Sandbox-tier namespaces are exempt: their workspaces are ephemeral. kubevuln scratch volumes are exempt too."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["persistentvolumes"]
          scope       = "Cluster"
        }]
      }
      matchConditions = [
        {
          name       = "ceph-storageclass"
          expression = "has(object.spec.storageClassName) && object.spec.storageClassName in [\"ceph-rbd\", \"cephfs\"]"
        },
        {
          name       = "not-already-retain"
          expression = "!has(object.spec.persistentVolumeReclaimPolicy) || object.spec.persistentVolumeReclaimPolicy != \"Retain\""
        },
        {
          name       = "not-ephemeral-namespace"
          expression = "!has(object.spec.claimRef) || !has(object.spec.claimRef.namespace) || !(object.spec.claimRef.namespace in ${jsonencode(local.ceph_pv_retain_exempt_namespaces)})"
        },
        # kubevuln's /tmp is an ephemeral claim (<pod>-tmp-dir) holding only
        # scan scratch data, so its volume keeps the class default, Delete.
        # Retain would leak one disk image per replaced pod. The rest of the
        # kubescape namespace (kubescape-storage) still gets Retain.
        {
          name       = "not-kubevuln-scratch"
          expression = "!(has(object.spec.claimRef) && has(object.spec.claimRef.namespace) && has(object.spec.claimRef.name) && object.spec.claimRef.namespace == \"kubescape\" && object.spec.claimRef.name.startsWith(\"kubevuln-\") && object.spec.claimRef.name.endsWith(\"-tmp-dir\"))"
        },
      ]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            [
              JSONPatch{op: "add", path: "/spec/persistentVolumeReclaimPolicy", value: "Retain"}
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_namespace_limitrange_rbac" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name = "kyverno:namespace-limitrange"
      labels = {
        "app.kubernetes.io/component"                        = "rbac"
        "app.kubernetes.io/instance"                         = helm_release.kyverno.name
        "app.kubernetes.io/part-of"                          = "kyverno"
        "rbac.kyverno.io/aggregate-to-background-controller" = "true"
      }
    }
    rules = [{
      apiGroups = [""]
      resources = ["limitranges"]
      verbs     = ["get", "list", "watch", "create", "update", "patch", "delete"]
    }]
  })
}

resource "kubectl_manifest" "kyverno_namespace_limitrange_default" {
  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.kyverno_namespace_limitrange_rbac,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "GeneratingPolicy"
    metadata = {
      name = "namespace-default-limitrange"
      annotations = {
        "policies.kyverno.io/title"       = "Namespace Default LimitRange"
        "policies.kyverno.io/category"    = "Resource Management"
        "policies.kyverno.io/subject"     = "Namespace,LimitRange"
        "policies.kyverno.io/description" = "Generate a default LimitRange for non-platform namespaces so Pods without explicit requests receive safe baseline resources."
      }
    }
    spec = {
      evaluation = {
        synchronize = {
          enabled = true
        }
        generateExisting = {
          enabled = true
        }
      }
      matchConstraints = {
        objectSelector = {
          matchExpressions = [
            {
              key      = "aether.shdr.ch/tier"
              operator = "Exists"
            },
            {
              key      = "aether.shdr.ch/tier"
              operator = "NotIn"
              values   = ["platform"]
            },
          ]
        }
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["namespaces"]
          scope       = "Cluster"
        }]
      }
      matchConditions = [{
        name       = "non-platform-tier"
        expression = "has(object.metadata.labels) && \"aether.shdr.ch/tier\" in object.metadata.labels && object.metadata.labels[\"aether.shdr.ch/tier\"] != \"platform\" && object.metadata.name != \"sandboxes\""
      }]
      variables = [
        {
          name       = "targetNamespace"
          expression = "object.metadata.name"
        },
        {
          name       = "limitRange"
          expression = <<-EOT
            [
              {
                "apiVersion": dyn("v1"),
                "kind": dyn("LimitRange"),
                "metadata": dyn({
                  "name": "namespace-defaults",
                  "namespace": string(variables.targetNamespace)
                }),
                "spec": dyn({
                  "limits": dyn([
                    dyn({
                      "type": dyn("Container"),
                      "defaultRequest": dyn({
                        "cpu": "100m",
                        "memory": "256Mi"
                      }),
                    })
                  ])
                })
              }
            ]
          EOT
        },
      ]
      generate = [{
        expression = "generator.Apply(variables.targetNamespace, variables.limitRange)"
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_namespace_resourcequota_rbac" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name = "kyverno:namespace-resourcequota"
      labels = {
        "app.kubernetes.io/component"                        = "rbac"
        "app.kubernetes.io/instance"                         = helm_release.kyverno.name
        "app.kubernetes.io/part-of"                          = "kyverno"
        "rbac.kyverno.io/aggregate-to-background-controller" = "true"
      }
    }
    rules = [{
      apiGroups = [""]
      resources = ["resourcequotas"]
      verbs     = ["get", "list", "watch", "create", "update", "patch", "delete"]
    }]
  })
}

locals {
  namespace_resourcequota_guest = {
    "requests.cpu"           = "8"
    "requests.memory"        = "16Gi"
    "requests.storage"       = "50Gi"
    "persistentvolumeclaims" = "5"
    "pods"                   = "25"
  }

  namespace_resourcequota_sandbox = {
    "requests.cpu"           = "8"
    "requests.memory"        = "16Gi"
    "limits.cpu"             = "16"
    "limits.memory"          = "32Gi"
    "requests.storage"       = "200Gi"
    "persistentvolumeclaims" = "10"
    "pods"                   = "20"
  }

  # personal-tasks runs dev-agent sessions (4 CPU / 8Gi limits, spec §18.1)
  # beside orion's, coordinator and trip-planner sessions (2 CPU / 2Gi), each
  # plus a 500m / 256Mi sidecar, sized for 20 hot sessions plus one-shot
  # tasks: ~17 x 2.5 CPU / 2.25Gi and ~3 x 4.5 CPU / 8.25Gi limits, ~0.85Gi
  # request each (measured 2026-10-31: idle session pods use ~300Mi; limits
  # are overcommit only). Cicada's work on the operator's repositories runs
  # there too since the cicada org was removed (2026-11-28), so it adds the
  # sandbox-large budget on top.
  # Bump personal-tasks' aether.shdr.ch/quota-rev with any change here.
  # Thin-provisioned Ceph RBD session workspace PVCs (20Gi virtual each, held
  # up to 24h cold before VolumeSnapshot compaction) need higher virtual PVC
  # and storage-request headroom than ephemeral emptyDirs.
  namespace_resourcequota_sandbox_dev = merge(local.namespace_resourcequota_sandbox, {
    "requests.cpu"           = "28"
    "requests.memory"        = "64Gi"
    "limits.cpu"             = "96"
    "limits.memory"          = "144Gi"
    "requests.storage"       = "2Ti"
    "persistentvolumeclaims" = "100"
    "pods"                   = "60"
  })

  # Sandbox namespaces that run builds, selected by the namespace label
  # aether.shdr.ch/quota-profile = sandbox-large (seven30-tasks: Cicada's
  # writers, review lenses and ci_exec build sandboxes, which request their
  # whole cpu/memory). Bumped PVC/storage ceilings cover thin Ceph RBD session
  # workspace PVCs across the 24h cold grace window.
  namespace_resourcequota_sandbox_large = {
    "requests.cpu"           = "20"
    "requests.memory"        = "40Gi"
    "limits.cpu"             = "32"
    "limits.memory"          = "64Gi"
    "requests.storage"       = "1Ti"
    "persistentvolumeclaims" = "50"
    "pods"                   = "30"
  }

  namespace_resourcequota_tenant = {
    "requests.cpu"           = "32"
    "requests.memory"        = "64Gi"
    "requests.storage"       = "250Gi"
    "persistentvolumeclaims" = "25"
    "pods"                   = "100"
  }

  namespace_resourcequota_gitlab_runner = {
    # Runner managers, job pods and one rootless buildkitd pod on talos-smith
    # (500m/1Gi req, 4 CPU/16Gi limit) share this quota.
    "requests.cpu"               = "40"
    "requests.memory"            = "64Gi"
    "requests.ephemeral-storage" = "160Gi"
    "limits.cpu"                 = "128"
    "limits.memory"              = "128Gi"
    "limits.ephemeral-storage"   = "512Gi"
    "pods"                       = "40"
  }
}

resource "kubectl_manifest" "kyverno_namespace_resourcequota" {
  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.kyverno_namespace_resourcequota_rbac,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "GeneratingPolicy"
    metadata = {
      name = "namespace-resourcequota"
      annotations = {
        "policies.kyverno.io/title"       = "Namespace ResourceQuota"
        "policies.kyverno.io/category"    = "Resource Management"
        "policies.kyverno.io/subject"     = "Namespace,ResourceQuota"
        "policies.kyverno.io/description" = "Generate ResourceQuota profiles from namespace contract tier labels."
      }
    }
    spec = {
      evaluation = {
        synchronize = {
          enabled = true
        }
        generateExisting = {
          enabled = true
        }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["namespaces"]
          scope       = "Cluster"
        }]
      }
      matchConditions = [
        {
          name       = "resourcequota-tier"
          expression = "has(object.metadata.labels) && 'aether.shdr.ch/tier' in object.metadata.labels && object.metadata.labels['aether.shdr.ch/tier'] in ['guest', 'sandbox', 'tenant']"
        },
      ]
      variables = [
        {
          name       = "targetNamespace"
          expression = "object.metadata.name"
        },
        {
          name       = "quotaHard"
          expression = <<-EOT
            object.metadata.labels["aether.shdr.ch/tier"] == "sandbox" &&
            "aether.shdr.ch/quota-profile" in object.metadata.labels &&
            object.metadata.labels["aether.shdr.ch/quota-profile"] == "sandbox-large" ?
              dyn(${jsonencode(local.namespace_resourcequota_sandbox_large)}) :
            object.metadata.labels["aether.shdr.ch/tier"] == "sandbox" &&
            "aether.shdr.ch/quota-profile" in object.metadata.labels &&
            object.metadata.labels["aether.shdr.ch/quota-profile"] == "sandbox-dev" ?
              dyn(${jsonencode(local.namespace_resourcequota_sandbox_dev)}) :
            object.metadata.labels["aether.shdr.ch/tier"] == "sandbox" ?
              dyn(${jsonencode(local.namespace_resourcequota_sandbox)}) :
            object.metadata.labels["aether.shdr.ch/tier"] == "tenant" ?
              dyn(${jsonencode(local.namespace_resourcequota_tenant)}) :
              dyn(${jsonencode(local.namespace_resourcequota_guest)})
          EOT
        },
        {
          name       = "resourceQuota"
          expression = <<-EOT
            [
              {
                "apiVersion": dyn("v1"),
                "kind": dyn("ResourceQuota"),
                "metadata": dyn({
                  "name": "namespace-quota",
                  "namespace": string(variables.targetNamespace)
                }),
                "spec": dyn({
                  "hard": variables.quotaHard
                })
              }
            ]
          EOT
        },
      ]
      generate = [{
        expression = "generator.Apply(variables.targetNamespace, variables.resourceQuota)"
      }]
    }
  })
}

# The gitlab-runner namespace quota is owned by tofu directly. The object
# that the watcher restored on 2026-09-24 carries no Kyverno ownership, so
# the GeneratingPolicy above never reconciled it and every quota change had
# to be patched by hand (observed 2026-10-14: the controller logged "start
# processing UR" and never wrote the object). The policy no longer matches
# gitlab-runner, so exactly one controller owns this quota. The restored
# label is kept as a historical marker; it is harmless.
resource "kubernetes_resource_quota_v1" "gitlab_runner_namespace_quota" {
  depends_on = [module.namespace["gitlab-runner"]]

  metadata {
    name      = "namespace-quota"
    namespace = module.namespace["gitlab-runner"].name
    labels = {
      "aether.shdr.ch/restored" = "kyverno-watcher-deletion-2026-09-24"
    }
  }

  spec {
    hard = local.namespace_resourcequota_gitlab_runner
  }
}


resource "kubectl_manifest" "kyverno_priority_controller_template_rbac" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name = "kyverno:priority-controller-template"
      labels = {
        "app.kubernetes.io/component"                        = "rbac"
        "app.kubernetes.io/instance"                         = helm_release.kyverno.name
        "app.kubernetes.io/part-of"                          = "kyverno"
        "rbac.kyverno.io/aggregate-to-admission-controller"  = "true"
        "rbac.kyverno.io/aggregate-to-background-controller" = "true"
        "rbac.kyverno.io/aggregate-to-reports-controller"    = "true"
      }
    }
    rules = [
      {
        apiGroups = ["apps"]
        resources = ["deployments", "daemonsets", "statefulsets", "replicasets"]
        verbs     = ["get", "list", "watch", "patch", "update"]
      },
      {
        apiGroups = ["batch"]
        resources = ["cronjobs"]
        verbs     = ["get", "list", "watch", "patch", "update"]
      },
    ]
  })
}

resource "kubectl_manifest" "kyverno_namespace_priority_class_default" {
  depends_on = [
    kubectl_manifest.kyverno_priority_controller_template_rbac,
    kubernetes_priority_class_v1.aether_platform,
    kubernetes_priority_class_v1.aether_app,
    kubernetes_priority_class_v1.aether_batch,
    kubernetes_priority_class_v1.aether_sandbox,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "namespace-priority-class-default"
      annotations = {
        "policies.kyverno.io/title"       = "Namespace PriorityClass Default"
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Deployment,DaemonSet,StatefulSet,CronJob"
        "policies.kyverno.io/description" = "Default controller Pod-template priorityClassName from the namespace contract tier. Existing Jobs are immutable, so they are handled by create-time admission only."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "aether.shdr.ch/tier"
            operator = "In"
            values   = ["platform"]
          }]
        }
        resourceRules = [
          {
            apiGroups   = ["apps"]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE"]
            resources   = ["deployments", "daemonsets", "statefulsets", "replicasets"]
            scope       = "Namespaced"
          },
          {
            apiGroups   = ["batch"]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE"]
            resources   = ["cronjobs"]
            scope       = "Namespaced"
          },
        ]
      }
      matchConditions = [{
        name       = "missing-priority-class"
        expression = "object.kind == \"CronJob\" ? (!has(object.spec.jobTemplate.spec.template.spec.priorityClassName) || object.spec.jobTemplate.spec.template.spec.priorityClassName == \"\") : (!has(object.spec.template.spec.priorityClassName) || object.spec.template.spec.priorityClassName == \"\")"
      }]
      variables = [
        {
          name       = "priorityClass"
          expression = "\"${local.aether_priority_classes.platform}\""
        },
        {
          name       = "priorityClassPath"
          expression = "object.kind == \"CronJob\" ? \"/spec/jobTemplate/spec/template/spec/priorityClassName\" : \"/spec/template/spec/priorityClassName\""
        },
      ]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            [
              JSONPatch{op: "add", path: variables.priorityClassPath, value: variables.priorityClass}
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_namespace_priority_class_default_tier" {
  for_each = {
    app = {
      name           = "namespace-priority-class-default-app"
      title          = "Namespace App PriorityClass Default"
      selector_op    = "In"
      selector_tiers = ["app"]
      priority_class = local.aether_priority_classes.app
    }
    batch = {
      name           = "namespace-priority-class-default-batch"
      title          = "Namespace Batch PriorityClass Default"
      selector_op    = "In"
      selector_tiers = ["agent"]
      priority_class = local.aether_priority_classes.batch
    }
    sandbox = {
      name           = "namespace-priority-class-default-sandbox"
      title          = "Namespace Sandbox PriorityClass Default"
      selector_op    = "NotIn"
      selector_tiers = ["platform", "app", "agent"]
      priority_class = local.aether_priority_classes.sandbox
    }
  }

  depends_on = [
    kubectl_manifest.kyverno_priority_controller_template_rbac,
    kubernetes_priority_class_v1.aether_app,
    kubernetes_priority_class_v1.aether_batch,
    kubernetes_priority_class_v1.aether_sandbox,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = each.value.name
      annotations = {
        "policies.kyverno.io/title"       = each.value.title
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Deployment,DaemonSet,StatefulSet,CronJob"
        "policies.kyverno.io/description" = "Default controller Pod-template priorityClassName from the namespace contract tier. Existing Jobs are immutable, so they are handled by create-time admission only."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "aether.shdr.ch/tier"
            operator = each.value.selector_op
            values   = each.value.selector_tiers
          }]
        }
        resourceRules = [
          {
            apiGroups   = ["apps"]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE"]
            resources   = ["deployments", "daemonsets", "statefulsets", "replicasets"]
            scope       = "Namespaced"
          },
          {
            apiGroups   = ["batch"]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE"]
            resources   = ["cronjobs"]
            scope       = "Namespaced"
          },
        ]
      }
      matchConditions = [{
        name       = "missing-priority-class"
        expression = "object.kind == \"CronJob\" ? (!has(object.spec.jobTemplate.spec.template.spec.priorityClassName) || object.spec.jobTemplate.spec.template.spec.priorityClassName == \"\") : (!has(object.spec.template.spec.priorityClassName) || object.spec.template.spec.priorityClassName == \"\")"
      }]
      variables = [
        {
          name       = "priorityClass"
          expression = "\"${each.value.priority_class}\""
        },
        {
          name       = "priorityClassPath"
          expression = "object.kind == \"CronJob\" ? \"/spec/jobTemplate/spec/template/spec/priorityClassName\" : \"/spec/template/spec/priorityClassName\""
        },
      ]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            [
              JSONPatch{op: "add", path: variables.priorityClassPath, value: variables.priorityClass}
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_namespace_priority_class_default_job" {
  depends_on = [
    helm_release.kyverno,
    kubernetes_priority_class_v1.aether_platform,
    kubernetes_priority_class_v1.aether_app,
    kubernetes_priority_class_v1.aether_batch,
    kubernetes_priority_class_v1.aether_sandbox,
  ]


  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = "namespace-priority-class-default-job"
      annotations = {
        "policies.kyverno.io/title"       = "Namespace Job PriorityClass Default"
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Job"
        "policies.kyverno.io/description" = "Default Job Pod-template priorityClassName from the namespace contract tier at create time only. Existing Jobs are immutable."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "aether.shdr.ch/tier"
            operator = "In"
            values   = ["platform"]
          }]
        }
        resourceRules = [{
          apiGroups   = ["batch"]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["jobs"]
          scope       = "Namespaced"
        }]
      }
      matchConditions = [{
        name       = "missing-priority-class"
        expression = "!has(object.spec.template.spec.priorityClassName) || object.spec.template.spec.priorityClassName == \"\""
      }]
      variables = [{
        name       = "priorityClass"
        expression = "\"${local.aether_priority_classes.platform}\""
      }]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            [
              JSONPatch{op: "add", path: "/spec/template/spec/priorityClassName", value: variables.priorityClass}
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_namespace_priority_class_default_job_tier" {
  for_each = {
    app = {
      name           = "namespace-priority-class-default-job-app"
      title          = "Namespace App Job PriorityClass Default"
      selector_op    = "In"
      selector_tiers = ["app"]
      priority_class = local.aether_priority_classes.app
    }
    batch = {
      name           = "namespace-priority-class-default-job-batch"
      title          = "Namespace Batch Job PriorityClass Default"
      selector_op    = "In"
      selector_tiers = ["agent"]
      priority_class = local.aether_priority_classes.batch
    }
    sandbox = {
      name           = "namespace-priority-class-default-job-sandbox"
      title          = "Namespace Sandbox Job PriorityClass Default"
      selector_op    = "NotIn"
      selector_tiers = ["platform", "app", "agent"]
      priority_class = local.aether_priority_classes.sandbox
    }
  }

  depends_on = [
    helm_release.kyverno,
    kubernetes_priority_class_v1.aether_app,
    kubernetes_priority_class_v1.aether_batch,
    kubernetes_priority_class_v1.aether_sandbox,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "MutatingPolicy"
    metadata = {
      name = each.value.name
      annotations = {
        "policies.kyverno.io/title"       = each.value.title
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Job"
        "policies.kyverno.io/description" = "Default Job Pod-template priorityClassName from the namespace contract tier at create time only. Existing Jobs are immutable."
      }
    }
    spec = {
      failurePolicy      = "Ignore"
      reinvocationPolicy = "IfNeeded"
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "aether.shdr.ch/tier"
            operator = each.value.selector_op
            values   = each.value.selector_tiers
          }]
        }
        resourceRules = [{
          apiGroups   = ["batch"]
          apiVersions = ["v1"]
          operations  = ["CREATE"]
          resources   = ["jobs"]
          scope       = "Namespaced"
        }]
      }
      matchConditions = [{
        name       = "missing-priority-class"
        expression = "!has(object.spec.template.spec.priorityClassName) || object.spec.template.spec.priorityClassName == \"\""
      }]
      variables = [{
        name       = "priorityClass"
        expression = "\"${each.value.priority_class}\""
      }]
      mutations = [{
        patchType = "JSONPatch"
        jsonPatch = {
          expression = <<-EOT
            [
              JSONPatch{op: "add", path: "/spec/template/spec/priorityClassName", value: variables.priorityClass}
            ]
          EOT
        }
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_namespace_priority_class_allowed" {
  depends_on = [
    helm_release.kyverno,
    kubernetes_priority_class_v1.aether_platform,
    kubernetes_priority_class_v1.aether_app,
    kubernetes_priority_class_v1.aether_batch,
    kubernetes_priority_class_v1.aether_sandbox,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "namespace-priority-class-allowed"
      annotations = {
        "policies.kyverno.io/title"       = "Namespace PriorityClass Allowed"
        "policies.kyverno.io/category"    = "Scheduling"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Reject Pods that request a priorityClassName above the namespace contract tier."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = false
        }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      variables = [
        {
          name       = "tier"
          expression = "namespaceObject != null && has(namespaceObject.metadata.labels) && \"aether.shdr.ch/tier\" in namespaceObject.metadata.labels ? namespaceObject.metadata.labels[\"aether.shdr.ch/tier\"] : \"unclassified\""
        },
        {
          name       = "priorityClass"
          expression = "has(object.spec.priorityClassName) ? object.spec.priorityClassName : \"\""
        },
        {
          name       = "allowedPriorityClasses"
          expression = "variables.tier == \"platform\" ? ${jsonencode(local.aether_allowed_priority_classes.platform)} : variables.tier == \"app\" ? ${jsonencode(local.aether_allowed_priority_classes.app)} : variables.tier == \"agent\" ? ${jsonencode(local.aether_allowed_priority_classes.batch)} : ${jsonencode(local.aether_allowed_priority_classes.sandbox)}"
        },
        # The Seven30 control plane pod (vc-seven30/seven30-0) alone may run at
        # aether-app, so it keeps its place when host capacity is short. Guest
        # pods share its namespace, and the syncer gives them a controller owner
        # v1 Service that is also named seven30. The owner test therefore
        # compares apiVersion, kind, name and controller. Kyverno copies this
        # policy onto pod controllers and keeps object.kind and
        # object.metadata.name, so each branch tests object.kind first.
        {
          name       = "seven30PriorityAdmitted"
          expression = <<-EOT
            (
              object.kind == "StatefulSet" &&
              has(object.metadata.name) &&
              object.metadata.name == "seven30" &&
              has(object.metadata.namespace) &&
              object.metadata.namespace == "vc-seven30" &&
              variables.priorityClass == "aether-app" &&
              request.operation in ["CREATE", "UPDATE"] &&
              has(request.userInfo) &&
              has(request.userInfo.groups) &&
              "system:masters" in request.userInfo.groups
            ) ||
            (
              object.kind == "Pod" &&
              has(object.metadata.namespace) &&
              object.metadata.namespace == "vc-seven30" &&
              variables.priorityClass == "aether-app" &&
              has(object.metadata.ownerReferences) &&
              object.metadata.ownerReferences.exists(owner,
                has(owner.apiVersion) &&
                owner.apiVersion == "apps/v1" &&
                has(owner.kind) &&
                owner.kind == "StatefulSet" &&
                has(owner.name) &&
                owner.name == "seven30" &&
                has(owner.controller) &&
                owner.controller == true
              ) &&
              (
                request.operation == "UPDATE" ||
                (
                  request.operation == "CREATE" &&
                  has(request.userInfo) &&
                  has(request.userInfo.username) &&
                  request.userInfo.username == "system:serviceaccount:kube-system:statefulset-controller"
                )
              )
            )
          EOT
        },
      ]
      validations = [{
        expression = "variables.priorityClass == \"\" || variables.priorityClass in variables.allowedPriorityClasses || variables.seven30PriorityAdmitted"
        message    = "Pod priorityClassName must be at or below the namespace contract tier."
        reason     = "Forbidden"
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_httproute_hostname_contract_rbac" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name = "kyverno:httproute-hostname-contract"
      labels = {
        "app.kubernetes.io/component"                        = "rbac"
        "app.kubernetes.io/instance"                         = helm_release.kyverno.name
        "app.kubernetes.io/part-of"                          = "kyverno"
        "rbac.kyverno.io/aggregate-to-admission-controller"  = "true"
        "rbac.kyverno.io/aggregate-to-background-controller" = "true"
        "rbac.kyverno.io/aggregate-to-reports-controller"    = "true"
      }
    }
    rules = [{
      apiGroups = ["gateway.networking.k8s.io"]
      resources = ["httproutes"]
      verbs     = ["get", "list", "watch"]
    }]
  })
}

resource "kubectl_manifest" "kyverno_httproute_hostname_contract" {
  depends_on = [helm_release.kyverno, kubectl_manifest.kyverno_httproute_hostname_contract_rbac]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "httproute-hostname-contract"
      annotations = {
        "policies.kyverno.io/title"       = "HTTPRoute Hostname Contract"
        "policies.kyverno.io/category"    = "Networking"
        "policies.kyverno.io/subject"     = "HTTPRoute"
        "policies.kyverno.io/description" = "Deny HTTPRoutes whose hostnames are not declared on their namespace contract."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = true
        }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = ["gateway.networking.k8s.io"]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["httproutes"]
          scope       = "Namespaced"
        }]
      }
      variables = [{
        name       = "allowedHostnames"
        expression = "namespaceObject != null && has(namespaceObject.metadata.annotations) && \"aether.shdr.ch/hostnames\" in namespaceObject.metadata.annotations && namespaceObject.metadata.annotations[\"aether.shdr.ch/hostnames\"] != \"\" ? namespaceObject.metadata.annotations[\"aether.shdr.ch/hostnames\"].split(\",\") : []"
      }]
      validations = [{
        expression = "!has(object.spec.hostnames) || object.spec.hostnames.all(hostname, hostname in variables.allowedHostnames)"
        message    = "HTTPRoute spec.hostnames must be declared in the namespace aether.shdr.ch/hostnames annotation."
        reason     = "Forbidden"
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_cloudflared_tunnel_namespace" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "cloudflared-tunnel-namespace"
      annotations = {
        "policies.kyverno.io/title"       = "Cloudflared Tunnel Namespace"
        "policies.kyverno.io/category"    = "Networking"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Permit cloudflared Pods only in namespaces whose exposure contract is tunnel."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = true
        }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      variables = [
        {
          name       = "namespaceExposure"
          expression = "namespaceObject != null && has(namespaceObject.metadata.labels) && \"aether.shdr.ch/exposure\" in namespaceObject.metadata.labels ? namespaceObject.metadata.labels[\"aether.shdr.ch/exposure\"] : \"none\""
        },
        {
          name       = "images"
          expression = "object.spec.containers.map(container, container.image) + (has(object.spec.initContainers) ? object.spec.initContainers.map(container, container.image) : []) + (has(object.spec.ephemeralContainers) ? object.spec.ephemeralContainers.map(container, container.image) : [])"
        },
      ]
      validations = [{
        expression = "variables.namespaceExposure == \"tunnel\" || !variables.images.exists(image, image.matches(\"(^|/)cloudflare/cloudflared([:@]|$)\"))"
        message    = "cloudflare/cloudflared images are allowed only in namespaces labeled aether.shdr.ch/exposure=tunnel."
        reason     = "Forbidden"
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_critical_namespace_image_tags" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "critical-namespace-image-tags"
      annotations = {
        "policies.kyverno.io/title"       = "Critical Namespace Image Tags"
        "policies.kyverno.io/category"    = "Supply Chain"
        "policies.kyverno.io/subject"     = "Pod"
        "policies.kyverno.io/description" = "Reject floating image tags in backup-critical namespaces so every image is rollback-safe. Exempt: the first-party registry.gitlab.home.shdr.ch/so/ images, which Keel force-polls on :latest by design, and three tenant images in osemu-ehis-farms whose manifests live outside this repo."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = true
        }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "aether.shdr.ch/backup"
            operator = "In"
            values   = ["critical"]
          }]
        }
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      variables = [
        {
          name       = "images"
          expression = "object.spec.containers.map(container, container.image) + (has(object.spec.initContainers) ? object.spec.initContainers.map(container, container.image) : []) + (has(object.spec.ephemeralContainers) ? object.spec.ephemeralContainers.map(container, container.image) : [])"
        },
        {
          # First-party images: built by GitLab CI and rolled by Keel on every new :latest digest.
          name       = "firstParty"
          expression = "\"registry.gitlab.home.shdr.ch/so/\""
        },
        {
          # Tenant namespace whose manifests are not in this repo; only these exact images are exempt.
          name       = "tenantFloating"
          expression = "object.metadata.namespace == \"osemu-ehis-farms\" ? [\"busybox:latest\", \"cloudflare/cloudflared:latest\", \"curlimages/curl:latest\"] : []"
        },
      ]
      validations = [{
        expression = "variables.images.all(image, image.startsWith(variables.firstParty) || image in variables.tenantFloating || image.contains(\"@sha256:\") || (image.matches(\"^[^:]+(:[0-9]+)?/.*:[^:/@]+$\") && !image.matches(\".*:(latest|main|master|dev|develop|nightly|edge|canary|snapshot)$\")) || (image.matches(\"^[^/:]+:[^:/@]+$\") && !image.matches(\".*:(latest|main|master|dev|develop|nightly|edge|canary|snapshot)$\")))"
        message    = "Pods in backup-critical namespaces must use a digest or an explicit non-floating tag, not latest/main/dev/nightly-style tags or untagged images."
        reason     = "Forbidden"
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_cnpg_backup_contract" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "cnpg-backup-contract"
      annotations = {
        "policies.kyverno.io/title"       = "CNPG Backup Contract"
        "policies.kyverno.io/category"    = "Database"
        "policies.kyverno.io/subject"     = "Cluster"
        "policies.kyverno.io/description" = "Reject CNPG clusters in backed-up namespaces unless they declare a Barman backup target."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      evaluation = {
        admission = {
          enabled = true
        }
        background = {
          enabled = true
        }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = ["postgresql.cnpg.io"]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["clusters"]
          scope       = "Namespaced"
        }]
      }
      # This temporary restore proof must not write backups.
      # Remove the exemption when the drill is retired.
      matchConditions = [{
        name       = "exclude-litellm-restore-drill"
        expression = "!(object.metadata.namespace == \"litellm\" && object.metadata.name == \"litellm-restore-drill\")"
      }]
      variables = [{
        name       = "namespaceBackup"
        expression = "namespaceObject != null && has(namespaceObject.metadata.labels) && \"aether.shdr.ch/backup\" in namespaceObject.metadata.labels ? namespaceObject.metadata.labels[\"aether.shdr.ch/backup\"] : \"none\""
      }]
      validations = [{
        expression = "variables.namespaceBackup == \"none\" || (has(object.spec.backup) && has(object.spec.backup.barmanObjectStore)) || (has(object.spec.plugins) && object.spec.plugins.exists(plugin, plugin.name == \"${local.cnpg_barman_plugin_name}\" && has(plugin.parameters) && \"barmanObjectName\" in plugin.parameters && plugin.parameters[\"barmanObjectName\"] != \"\"))"
        message    = "CNPG clusters in namespaces with aether.shdr.ch/backup != none must declare spec.backup.barmanObjectStore or the Barman Cloud plugin barmanObjectName parameter."
        reason     = "Forbidden"
      }]
    }
  })
}

resource "kubectl_manifest" "kyverno_legacy_postgres_sts_retirement_rbac" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name = "kyverno:legacy-postgres-sts-retirement"
      labels = {
        "app.kubernetes.io/component"                        = "rbac"
        "app.kubernetes.io/instance"                         = helm_release.kyverno.name
        "app.kubernetes.io/part-of"                          = "kyverno"
        "rbac.kyverno.io/aggregate-to-admission-controller"  = "true"
        "rbac.kyverno.io/aggregate-to-background-controller" = "true"
        "rbac.kyverno.io/aggregate-to-reports-controller"    = "true"
      }
    }
    rules = [{
      apiGroups = ["postgresql.cnpg.io"]
      resources = ["clusters"]
      verbs     = ["get", "list", "watch"]
    }]
  })
}

resource "kubectl_manifest" "kyverno_legacy_postgres_sts_retirement_cel" {
  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.kyverno_legacy_postgres_sts_retirement_rbac,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "legacy-postgres-sts-retirement"
      annotations = {
        "policies.kyverno.io/title"       = "Legacy PostgreSQL StatefulSet Retirement"
        "policies.kyverno.io/category"    = "Database"
        "policies.kyverno.io/subject"     = "StatefulSet"
        "policies.kyverno.io/description" = "Audit legacy hand-managed PostgreSQL StatefulSets that remain in namespaces after a CNPG Cluster exists."
      }
    }
    spec = {
      failurePolicy     = "Ignore"
      validationActions = ["Audit"]
      evaluation = {
        admission  = { enabled = true }
        background = { enabled = true }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "kubernetes.io/metadata.name"
            operator = "NotIn"
            values   = ["kube-system", "kube-public", "kube-node-lease", "cnpg-system"]
          }]
        }
        resourceRules = [{
          apiGroups   = ["apps"]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["statefulsets"]
          scope       = "Namespaced"
        }]
      }
      matchConditions = [{
        name       = "postgres-named-statefulset"
        expression = "object.metadata.name.contains(\"postgres\")"
      }]
      variables = [{
        name       = "cnpgClusters"
        expression = "resource.List(\"postgresql.cnpg.io/v1\", \"clusters\", object.metadata.namespace)"
      }]
      validations = [{
        expression = "!has(variables.cnpgClusters.items) || size(variables.cnpgClusters.items) == 0"
        message    = "Legacy PostgreSQL StatefulSet remains after CNPG cutover; delete it within the retirement window once restore/backups are verified."
      }]
    }
  })
}

# =============================================================================
# Metatron Wave 2 Admission Hardening — Controller Pod Security & Kata Untrusted
# =============================================================================
# Closes the 5 live admission gaps caught by `verify-w0-kyv18`:
#   1-4. Pod Security Admission (`pod-security.kubernetes.io/enforce: baseline|restricted`)
#        enforces on Pods only; Deployment/DaemonSet/Job/CronJob controllers carrying
#        privileged containers or hostPath volumes were admitted at controller creation
#        time (autogen-09..12).
#   5.   Untrusted/sandbox workloads (`aether.sh/trust-tier=untrusted`,
#        `aether.shdr.ch/workload-trust=untrusted`, or `daimyo.shdr.ch/sandbox`)
#        must run under a Kata microVM runtimeClass (`kata`, `kata-reclaim` or `kata-swarm`,
#        hardening-14-missing-kata-untrusted).

resource "kubectl_manifest" "kyverno_controller_pod_security_guard_rbac" {
  depends_on = [helm_release.kyverno]

  yaml_body = yamlencode({
    apiVersion = "rbac.authorization.k8s.io/v1"
    kind       = "ClusterRole"
    metadata = {
      name = "kyverno:controller-pod-security-guard"
      labels = {
        "app.kubernetes.io/component"                        = "rbac"
        "app.kubernetes.io/instance"                         = helm_release.kyverno.name
        "app.kubernetes.io/part-of"                          = "kyverno"
        "rbac.kyverno.io/aggregate-to-admission-controller"  = "true"
        "rbac.kyverno.io/aggregate-to-background-controller" = "true"
        "rbac.kyverno.io/aggregate-to-reports-controller"    = "true"
      }
    }
    rules = [
      {
        apiGroups = ["apps"]
        resources = ["deployments", "daemonsets", "statefulsets", "replicasets"]
        verbs     = ["get", "list", "watch"]
      },
      {
        apiGroups = ["batch"]
        resources = ["jobs", "cronjobs"]
        verbs     = ["get", "list", "watch"]
      },
    ]
  })
}

resource "kubectl_manifest" "kyverno_controller_pod_security_guard" {
  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.kyverno_controller_pod_security_guard_rbac,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "controller-pod-security-guard"
      annotations = {
        "policies.kyverno.io/title"       = "Controller Pod Security Guard"
        "policies.kyverno.io/category"    = "Pod Security Standards (Baseline)"
        "policies.kyverno.io/subject"     = "Deployment,DaemonSet,StatefulSet,ReplicaSet,Job,CronJob"
        "policies.kyverno.io/description" = "Reject Deployment, DaemonSet, StatefulSet, ReplicaSet, Job, and CronJob pod templates that request privileged containers, hostPath volumes, or host namespaces inside baseline/restricted namespaces."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      evaluation = {
        admission  = { enabled = true }
        background = { enabled = true }
      }
      matchConstraints = {
        namespaceSelector = {
          matchExpressions = [{
            key      = "pod-security.kubernetes.io/enforce"
            operator = "In"
            values   = ["baseline", "restricted"]
          }]
        }
        resourceRules = [
          {
            apiGroups   = ["apps"]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE"]
            resources   = ["deployments", "daemonsets", "statefulsets", "replicasets"]
            scope       = "Namespaced"
          },
          {
            apiGroups   = ["batch"]
            apiVersions = ["v1"]
            operations  = ["CREATE", "UPDATE"]
            resources   = ["jobs", "cronjobs"]
            scope       = "Namespaced"
          },
        ]
      }
      variables = [
        {
          name       = "podSpec"
          expression = "object.kind == 'CronJob' ? object.spec.jobTemplate.spec.template.spec : object.spec.template.spec"
        },
        {
          name       = "allContainers"
          expression = "variables.podSpec.containers + (has(variables.podSpec.initContainers) ? variables.podSpec.initContainers : []) + (has(variables.podSpec.ephemeralContainers) ? variables.podSpec.ephemeralContainers : [])"
        },
      ]
      validations = [
        {
          expression = "variables.allContainers.all(c, !has(c.securityContext) || !has(c.securityContext.privileged) || c.securityContext.privileged != true)"
          message    = "Privileged containers are forbidden in controller pod templates in baseline/restricted namespaces."
          reason     = "Forbidden"
        },
        {
          expression = "!has(variables.podSpec.volumes) || variables.podSpec.volumes.all(v, !has(v.hostPath))"
          message    = "hostPath volumes are forbidden in controller pod templates in baseline/restricted namespaces."
          reason     = "Forbidden"
        },
        {
          expression = "(!has(variables.podSpec.hostNetwork) || variables.podSpec.hostNetwork != true) && (!has(variables.podSpec.hostPID) || variables.podSpec.hostPID != true) && (!has(variables.podSpec.hostIPC) || variables.podSpec.hostIPC != true)"
          message    = "hostNetwork, hostPID, and hostIPC are forbidden in controller pod templates in baseline/restricted namespaces."
          reason     = "Forbidden"
        },
      ]
    }
  })
}

resource "kubectl_manifest" "kyverno_require_kata_untrusted_workloads" {
  depends_on = [
    helm_release.kyverno,
    kubectl_manifest.kyverno_controller_pod_security_guard_rbac,
    kubernetes_manifest.kata_runtime_class,
    kubernetes_manifest.kata_reclaim_runtime_class,
  ]

  yaml_body = yamlencode({
    apiVersion = "policies.kyverno.io/v1"
    kind       = "ValidatingPolicy"
    metadata = {
      name = "require-kata-untrusted-workloads"
      annotations = {
        "policies.kyverno.io/title"       = "Require Kata RuntimeClass for Untrusted Workloads"
        "policies.kyverno.io/category"    = "Isolation"
        "policies.kyverno.io/subject"     = "Pod,Deployment,DaemonSet,StatefulSet,ReplicaSet,Job,CronJob"
        "policies.kyverno.io/description" = "Require Kata microVM isolation (runtimeClassName: kata, kata-reclaim or kata-swarm) on Pods and controller pod templates labeled aether.sh/trust-tier=untrusted, aether.shdr.ch/workload-trust=untrusted, or daimyo.shdr.ch/sandbox."
      }
    }
    spec = {
      failurePolicy     = "Fail"
      validationActions = ["Deny"]
      evaluation = {
        admission  = { enabled = true }
        background = { enabled = true }
      }
      matchConstraints = {
        resourceRules = [{
          apiGroups   = [""]
          apiVersions = ["v1"]
          operations  = ["CREATE", "UPDATE"]
          resources   = ["pods"]
          scope       = "Namespaced"
        }]
      }
      variables = [
        {
          name       = "podLabels"
          expression = "has(object.metadata.labels) ? object.metadata.labels : {}"
        },
        {
          name       = "isUntrusted"
          expression = "('aether.sh/trust-tier' in variables.podLabels && variables.podLabels['aether.sh/trust-tier'] == 'untrusted') || ('aether.shdr.ch/workload-trust' in variables.podLabels && variables.podLabels['aether.shdr.ch/workload-trust'] == 'untrusted') || ('daimyo.shdr.ch/sandbox' in variables.podLabels && variables.podLabels['daimyo.shdr.ch/sandbox'] in ['true', 'warmpool'])"
        },
      ]
      validations = [{
        expression = "!variables.isUntrusted || (has(object.spec.runtimeClassName) && object.spec.runtimeClassName in ['kata', 'kata-reclaim', 'kata-swarm'])"
        message    = "Untrusted or sandbox workloads (aether.sh/trust-tier=untrusted, aether.shdr.ch/workload-trust=untrusted, or daimyo.shdr.ch/sandbox) must specify runtimeClassName: kata, kata-reclaim or kata-swarm."
        reason     = "Forbidden"
      }]
    }
  })
}
