# =============================================================================
# NFS CSI Driver for Kubernetes
# =============================================================================
# Enables dynamic and static NFS volume provisioning.
# Used for media storage (hdd data from NFS LXC on smith).

resource "helm_release" "csi_driver_nfs" {
  depends_on = [module.namespace["system"]]

  name       = "csi-driver-nfs"
  repository = "https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts"
  chart      = "csi-driver-nfs"
  # Pinned: the repo is the master-branch index, so an unpinned release takes whatever is newest on every apply.
  version    = "4.13.4"
  namespace  = module.namespace["system"].name
  wait       = true
  # 900s, not chart default 300s: 8-node DaemonSet rollout takes ~50s per node, so 300s can expire mid-rollout and mark Helm failed despite converged pods.
  timeout = 900

  values = [yamlencode({
    node = {
      # nfsplugin RSS is a steady 8-12 MiB on every node (14d, Nov 2026); CPU p50 10m.
      # The 300Mi limit is the chart default, stated here so it is visible. Raising it
      # only delays a leak: on 2026-11-26 trinity's plugin leaked ~13 MiB/h for 21.5h,
      # was OOM-killed and wedged un-killable. Leak detection is the Grafana alert
      # nfs-csi-plugin-memory-growth (> 64 MiB for 30m), not this limit.
      resources = {
        nfs = {
          requests = {
            cpu    = "10m"
            memory = "48Mi"
          }
          limits = {
            memory = "300Mi"
          }
        }
      }
    }
  })]
}

# =============================================================================
# StorageClass — NFS HDD (smith NFS LXC)
# =============================================================================
# Points at the existing /mnt/hdd/data export. 10.0.3.0/24 already allow-listed.

resource "kubernetes_storage_class_v1" "nfs_hdd" {
  depends_on = [helm_release.csi_driver_nfs]

  metadata {
    name = "nfs-hdd"
  }

  storage_provisioner = "nfs.csi.k8s.io"
  reclaim_policy      = "Retain"
  volume_binding_mode = "Immediate"

  mount_options = ["nfsvers=4.1", "hard", "nointr"]

  parameters = {
    server = local.nfs_server_ip
    share  = "/mnt/hdd/data"
  }
}
