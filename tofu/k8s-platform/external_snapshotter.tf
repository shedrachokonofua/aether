# =============================================================================
# CSI Volume Snapshots
# =============================================================================
# External snapshotter CRDs/controller plus a small label-driven scheduler for
# crash-consistent RBD snapshots. CNPG instance PVCs are intentionally excluded;
# PostgreSQL restores must use Barman bootstrap.recovery.
#
# The scheduler job runs a Ceph-safety preflight (Jul 3-4 2026: the first full
# snapshot pass stalled neo's NVMe controllers and aborted both of its OSDs)
# and verifies each created snapshot reaches readyToUse, so a wedged storage
# pipeline fails the job loudly instead of silently piling on load.

locals {
  external_snapshotter_version     = "v8.7.1"
  volume_snapshot_scheduler_script = <<-EOT
    #!/bin/sh
    set -eu

    tier="$${SNAPSHOT_TIER:?SNAPSHOT_TIER is required}"
    class="$${SNAPSHOT_CLASS:-ceph-rbd}"
    keep="$${SNAPSHOT_KEEP:?SNAPSHOT_KEEP is required}"
    # The Job's controller UID names this run: every pod of one Job reuses the
    # same snapshot names, and no other Job can produce them.
    job="$${SNAPSHOT_JOB_UID:?SNAPSHOT_JOB_UID is required}"
    case "$${job}" in
      -*|*-|*[!a-z0-9-]*) echo "SNAPSHOT_JOB_UID is not a Job UID: $${job}" >&2; exit 1 ;;
    esac
    [ "$${#job}" -le 63 ] || { echo "Job UID exceeds label length" >&2; exit 1; }
    work="$(mktemp -d)"
    : > "$${work}/created"

    # ---- API access ------------------------------------------------------------
    # Every kubectl call goes through api: 7 attempts of at most 15 s each, with
    # 62 s of backoff between them. Any failed attempt is retried, and an object
    # that a create finds under this Job's name counts as created. When the last
    # attempt fails, api exits; callers add "|| exit 1" because it usually runs in
    # a command substitution. An API that stays down therefore ends the pod within
    # 167 s, and both pods of the Job well inside its 1800 s deadline.
    api() {
      for delay in 2 4 8 16 16 16 0; do
        if timeout -s KILL 15 kubectl "$@" < /dev/null > "$${work}/out" 2> "$${work}/err"; then
          cat "$${work}/out" || exit 1
          return 0
        fi
        cat "$${work}/err" >&2
        if [ "$1" = create ] && grep -q '(AlreadyExists)' "$${work}/err"; then return 0; fi
        [ "$${delay}" -eq 0 ] || sleep "$${delay}"
      done
      echo "API ERROR: still failing after all retries: kubectl $*" >&2
      exit 1
    }

    # wait_ready SECONDS WANT GET_ARGS...: poll until "kubectl get" prints WANT;
    # Check the deadline only after a successful read confirms non-readiness.
    wait_ready() {
      limit="$1"
      want="$2"
      shift 2
      deadline=$(( $(date +%s) + limit ))
      while :; do
        state="$(api get "$@")" || exit 1
        [ "$${state}" != "$${want}" ] || return 0
        remaining=$((deadline - $(date +%s)))
        [ "$${remaining}" -gt 0 ] || return 1
        [ "$${remaining}" -le 5 ] || remaining=5
        sleep "$${remaining}"
      done
    }

    # ---- Preflight -------------------------------------------------------------
    # Refuse to add snapshot load to an unhealthy storage pipeline; a failing
    # job here is the canary.

    # 1. Snapshot controller must be available.
    if ! wait_ready 120 True deployment/snapshot-controller -n kube-system \
        -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'; then
      echo "PREFLIGHT FAILED: snapshot-controller is not Available after 120 s" >&2
      exit 1
    fi

    # 2. Any scheduled snapshot of ANOTHER Job still not ready means the CSI/Ceph
    #    pipeline is wedged. The selector also matches objects with no Job label;
    #    this Job's own snapshots are left to the verify step.
    stuck="$(api get volumesnapshot -A -l "aether.shdr.ch/snapshot-schedule,aether.shdr.ch/snapshot-job!=$${job}" \
      -o go-template='{{range .items}}{{if not .status}}{{.metadata.namespace}}/{{.metadata.name}}{{"\n"}}{{else if not .status.readyToUse}}{{.metadata.namespace}}/{{.metadata.name}}{{"\n"}}{{end}}{{end}}')" || exit 1
    if [ -n "$${stuck}" ]; then
      echo "PREFLIGHT FAILED: snapshots from previous runs are not ready:" >&2
      echo "$${stuck}" >&2
      echo "Storage pipeline may be unhealthy (check 'ceph -s' and OSD/kernel logs on the PVE hosts); aborting." >&2
      exit 1
    fi

    # ---- Create ----------------------------------------------------------------
    # Bound PVCs only: a snapshot of an unprovisioned PVC never becomes ready,
    # and the preflight above then blocks every later run (2026-10-04..07, a
    # tenant RWX claim on ceph-rbd that can never bind).
    # Mounted PVCs only: a claim no pod uses does not change, and the
    # pre-CNPG *-postgres-data rollback claims had piled up 88 identical
    # copies each by 2026-10-14. Their last retained snapshots stay.
    namespaces="$(api get ns -l "aether.shdr.ch/backup=$${tier}" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')" || exit 1
    for ns in $${namespaces}; do
      mounted="$(api get pods -n "$${ns}" -o jsonpath='{range .items[*]}{range .spec.volumes[*]}{.persistentVolumeClaim.claimName}{"\n"}{end}{end}')" || exit 1
      pvcs="$(api get pvc -n "$${ns}" -l '!cnpg.io/cluster' -o go-template='{{range .items}}{{if and (eq .spec.storageClassName "ceph-rbd") (eq .status.phase "Bound")}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}')" || exit 1
      for pvc in $${pvcs}; do
        printf '%s\n' "$${mounted}" | grep -qxF "$${pvc}" || continue
        # Preserve the retention key for existing claims. Longer PVC names
        # cannot be label values, so use a separate, bounded key for those.
        source="$${pvc}"
        snapshot="$${pvc}.$${tier}.$${job}"
        if [ "$${#pvc}" -gt 63 ]; then
          digest="$(printf '%s' "$${pvc}" | sha256sum)"
          source="$(printf '%s' "$${digest}" | cut -c1-60)_id"
          snapshot="long.$${source%_id}.$${tier}.$${job}"
        fi
        cat > "$${work}/snapshot.yaml" <<EOF
    apiVersion: snapshot.storage.k8s.io/v1
    kind: VolumeSnapshot
    metadata:
      name: $${snapshot}
      labels:
        aether.shdr.ch/snapshot-schedule: $${tier}
        aether.shdr.ch/snapshot-job: "$${job}"
        aether.shdr.ch/source-pvc: "$${source}"
    spec:
      volumeSnapshotClassName: $${class}
      source:
        persistentVolumeClaimName: "$${pvc}"
    EOF
        api create -n "$${ns}" -f "$${work}/snapshot.yaml" || exit 1
        echo "$${ns} $${snapshot}" >> "$${work}/created"
      done
    done

    # ---- Verify ----------------------------------------------------------------
    # RBD snapshots become ready in seconds when Ceph is healthy. Waiting with a
    # timeout makes this job FAIL loudly instead of leaving wedged snapshots for
    # the next run's preflight to trip over. The list adds snapshots that an
    # earlier pod of this Job created for claims this pod no longer selects.
    listed="$(api get volumesnapshot -A -l "aether.shdr.ch/snapshot-job=$${job}" \
      -o go-template='{{range .items}}{{.metadata.namespace}} {{.metadata.name}}{{"\n"}}{{end}}')" || exit 1
    printf '%s\n' "$${listed}" > "$${work}/verify"
    awk 'FILENAME == ARGV[1] { seen[$0]=1; next }
         !($0 in seen) { print "Missing snapshot:", $0; exit 1 }' \
      "$${work}/verify" "$${work}/created" >&2
    while read -r ns name; do
      [ -n "$${ns}" ] || continue
      if ! wait_ready 180 true "volumesnapshot/$${name}" -n "$${ns}" -o jsonpath='{.status.readyToUse}'; then
        echo "TIMEOUT waiting for $${ns}/$${name} to become ready" >&2
        exit 1
      fi
    done < "$${work}/verify"

    # ---- Prune -----------------------------------------------------------------
    # Keep the newest $SNAPSHOT_KEEP snapshots per source PVC in this tier.
    # Runs only after every new snapshot verified, so a wedged pipeline never
    # deletes the last good copies. Deletion is async (deletionPolicy Delete
    # removes the RBD clone and frees its trashed parent snapshot).
    snapshots="$(api get volumesnapshot -A -l "aether.shdr.ch/snapshot-schedule=$${tier}" \
      -o go-template='{{range .items}}{{.metadata.namespace}} {{index .metadata.labels "aether.shdr.ch/source-pvc"}} {{.metadata.creationTimestamp}} {{.metadata.name}}{{"\n"}}{{end}}')" || exit 1
    printf '%s\n' "$${snapshots}" |
      sort -k1,1 -k2,2 -k3,3r |
      awk -v keep="$${keep}" 'NF { k = $1 " " $2; if (++n[k] > keep) print $1, $4 }' > "$${work}/prune"
    while read -r ns name; do
      api delete volumesnapshot "$${name}" -n "$${ns}" --wait=false --ignore-not-found || exit 1
    done < "$${work}/prune"
  EOT
}

data "http" "external_snapshotter_crd_volumesnapshotclasses" {
  url = "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${local.external_snapshotter_version}/client/config/crd/snapshot.storage.k8s.io_volumesnapshotclasses.yaml"
}

data "http" "external_snapshotter_crd_volumesnapshotcontents" {
  url = "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${local.external_snapshotter_version}/client/config/crd/snapshot.storage.k8s.io_volumesnapshotcontents.yaml"
}

data "http" "external_snapshotter_crd_volumesnapshots" {
  url = "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${local.external_snapshotter_version}/client/config/crd/snapshot.storage.k8s.io_volumesnapshots.yaml"
}

data "http" "external_snapshotter_controller_rbac" {
  url = "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${local.external_snapshotter_version}/deploy/kubernetes/snapshot-controller/rbac-snapshot-controller.yaml"
}

data "http" "external_snapshotter_controller_setup" {
  url = "https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${local.external_snapshotter_version}/deploy/kubernetes/snapshot-controller/setup-snapshot-controller.yaml"
}

data "kubectl_file_documents" "external_snapshotter_crds" {
  content = join("\n---\n", [
    data.http.external_snapshotter_crd_volumesnapshotclasses.response_body,
    data.http.external_snapshotter_crd_volumesnapshotcontents.response_body,
    data.http.external_snapshotter_crd_volumesnapshots.response_body,
  ])
}

data "kubectl_file_documents" "external_snapshotter_controller" {
  content = join("\n---\n", [
    data.http.external_snapshotter_controller_rbac.response_body,
    data.http.external_snapshotter_controller_setup.response_body,
  ])
}

locals {
  external_snapshotter_controller_manifests = {
    for id, manifest in data.kubectl_file_documents.external_snapshotter_controller.manifests :
    id => try(yamldecode(manifest).kind, "") == "Deployment" ? yamlencode(merge(
      yamldecode(manifest),
      {
        spec = merge(yamldecode(manifest).spec, {
          template = merge(yamldecode(manifest).spec.template, {
            spec = merge(yamldecode(manifest).spec.template.spec, {
              containers = [
                for container in yamldecode(manifest).spec.template.spec.containers :
                merge(container, {
                  for k, v in {
                    # Upstream ships --v=5, which logs every object on each 15m resync
                    # (82k lines/h at 582 snapshots). Errors log at any level.
                    args = [for arg in try(container.args, []) : startswith(arg, "--v=") ? "--v=2" : arg]
                    # 30d: ARM-pool p95 35Mi, fleet max 46Mi, ARM-pool CPU p50 3m.
                    # Overlay upstream manifests to add snapshot-controller resources without replacing other fields.
                    resources = merge(try(container.resources, {}), {
                      requests = merge(try(container.resources.requests, {}), {
                        cpu    = "10m"
                        memory = "48Mi"
                      })
                    })
                  } : k => v if container.name == "snapshot-controller"
                })
              ]
            })
          })
        })
      }
    )) : manifest
  }
}

resource "kubectl_manifest" "external_snapshotter_crds" {
  for_each = data.kubectl_file_documents.external_snapshotter_crds.manifests

  yaml_body         = each.value
  server_side_apply = true
}

resource "kubectl_manifest" "external_snapshotter_controller" {
  for_each = data.kubectl_file_documents.external_snapshotter_controller.manifests

  depends_on = [kubectl_manifest.external_snapshotter_crds]

  yaml_body         = local.external_snapshotter_controller_manifests[each.key]
  server_side_apply = true
}

resource "kubectl_manifest" "ceph_rbd_volume_snapshot_class" {
  depends_on = [
    kubectl_manifest.external_snapshotter_crds,
    helm_release.ceph_csi_rbd,
    kubernetes_secret_v1.ceph_csi,
  ]

  yaml_body = yamlencode({
    apiVersion = "snapshot.storage.k8s.io/v1"
    kind       = "VolumeSnapshotClass"
    metadata = {
      name = "ceph-rbd"
      labels = {
        "app.kubernetes.io/managed-by" = "tofu"
      }
    }
    driver         = kubernetes_storage_class_v1.ceph_rbd.storage_provisioner
    deletionPolicy = "Delete"
    parameters = {
      clusterID                                         = local.ceph_fsid
      "csi.storage.k8s.io/snapshotter-secret-name"      = kubernetes_secret_v1.ceph_csi.metadata[0].name
      "csi.storage.k8s.io/snapshotter-secret-namespace" = module.namespace["system"].name
    }
  })
}

resource "kubernetes_service_account_v1" "volume_snapshot_scheduler" {
  depends_on = [module.namespace["kube-system"]]

  metadata {
    name      = "volume-snapshot-scheduler"
    namespace = module.namespace["kube-system"].name
    labels = {
      "app.kubernetes.io/name"       = "volume-snapshot-scheduler"
      "app.kubernetes.io/managed-by" = "tofu"
    }
  }
}

resource "kubernetes_config_map_v1" "volume_snapshot_scheduler" {
  depends_on = [module.namespace["kube-system"]]

  metadata {
    name      = "volume-snapshot-scheduler"
    namespace = module.namespace["kube-system"].name
    labels = {
      "app.kubernetes.io/name"       = "volume-snapshot-scheduler"
      "app.kubernetes.io/managed-by" = "tofu"
    }
  }

  data = {
    "snapshot.sh" = local.volume_snapshot_scheduler_script
  }
}

resource "kubernetes_cluster_role_v1" "volume_snapshot_scheduler" {
  metadata {
    name = "volume-snapshot-scheduler"
    labels = {
      "app.kubernetes.io/name"       = "volume-snapshot-scheduler"
      "app.kubernetes.io/managed-by" = "tofu"
    }
  }

  # pods: the create step snapshots only PVCs a pod mounts.
  rule {
    api_groups = [""]
    resources  = ["namespaces", "persistentvolumeclaims", "pods"]
    verbs      = ["get", "list"]
  }

  # Keep watch permissions for Jobs that started before polling replaced kubectl wait.
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["get", "list", "watch"]
  }

  # Preflight, readiness checks, snapshot creation and retention.
  rule {
    api_groups = ["snapshot.storage.k8s.io"]
    resources  = ["volumesnapshots"]
    verbs      = ["create", "delete", "get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "volume_snapshot_scheduler" {
  metadata {
    name = "volume-snapshot-scheduler"
    labels = {
      "app.kubernetes.io/name"       = "volume-snapshot-scheduler"
      "app.kubernetes.io/managed-by" = "tofu"
    }
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.volume_snapshot_scheduler.metadata[0].name
    namespace = kubernetes_service_account_v1.volume_snapshot_scheduler.metadata[0].namespace
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.volume_snapshot_scheduler.metadata[0].name
  }
}

resource "kubernetes_cron_job_v1" "volume_snapshot_scheduler" {
  # keep = snapshots retained per source PVC: a week of dailies, a month of
  # weeklies.
  for_each = {
    critical = { schedule = "17 3 * * *", keep = 7 }
    standard = { schedule = "43 3 * * 0", keep = 4 }
  }

  depends_on = [
    kubectl_manifest.ceph_rbd_volume_snapshot_class,
    kubectl_manifest.external_snapshotter_controller,
    kubernetes_cluster_role_binding_v1.volume_snapshot_scheduler,
    kubernetes_config_map_v1.volume_snapshot_scheduler,
  ]

  metadata {
    name      = "volume-snapshot-${each.key}"
    namespace = module.namespace["kube-system"].name
    labels = {
      "app.kubernetes.io/name"       = "volume-snapshot-scheduler"
      "app.kubernetes.io/managed-by" = "tofu"
      "aether.shdr.ch/backup"        = each.key
    }
  }

  spec {
    schedule                      = each.value.schedule
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = {
          "app.kubernetes.io/name" = "volume-snapshot-scheduler"
          "aether.shdr.ch/backup"  = each.key
        }
      }

      spec {
        # Bound retries/runtime: a failed preflight or verify must surface as
        # a failed Job (alertable), not retry-spam the storage pipeline.
        backoff_limit           = 1
        active_deadline_seconds = 1800

        template {
          metadata {
            labels = {
              "app.kubernetes.io/name" = "volume-snapshot-scheduler"
              "aether.shdr.ch/backup"  = each.key
            }
          }

          spec {
            service_account_name = kubernetes_service_account_v1.volume_snapshot_scheduler.metadata[0].name
            # A retry is a new pod of the same Job, which reuses the Job's
            # snapshot names.
            restart_policy = "Never"

            container {
              name    = "snapshot"
              image   = "docker.io/alpine/k8s:1.37.3"
              command = ["/bin/sh", "/scripts/snapshot.sh"]

              env {
                name = "SNAPSHOT_JOB_UID"
                value_from {
                  field_ref {
                    field_path = "metadata.labels['batch.kubernetes.io/controller-uid']"
                  }
                }
              }

              env {
                name  = "SNAPSHOT_TIER"
                value = each.key
              }

              env {
                name  = "SNAPSHOT_CLASS"
                value = "ceph-rbd"
              }

              env {
                name  = "SNAPSHOT_KEEP"
                value = tostring(each.value.keep)
              }

              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  cpu    = "100m"
                  memory = "128Mi"
                }
              }

              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
                read_only  = true
              }
            }

            volume {
              name = "scripts"
              config_map {
                name         = kubernetes_config_map_v1.volume_snapshot_scheduler.metadata[0].name
                default_mode = "0555"
              }
            }
          }
        }
      }
    }
  }
}
