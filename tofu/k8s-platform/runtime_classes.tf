# =============================================================================
# RuntimeClasses
# =============================================================================
# Platform-owned runtime handlers registered by Talos system extensions.

# Only amd64 Talos VM nodes carry kata-containers; Pi schematics ship no kata
# extension, and Pi 5 kata remains unvalidated. aether.sh/kata is set by
# kubernetes_labels.talos_node_kata (talos_cluster.tf); talos-neo opts out.

resource "kubernetes_manifest" "kata_runtime_class" {
  manifest = {
    apiVersion = "node.k8s.io/v1"
    kind       = "RuntimeClass"
    metadata = {
      name = "kata"
    }
    handler = "kata"
    scheduling = {
      nodeSelector = {
        "kubernetes.io/arch" = "amd64"
        "aether.sh/kata"     = "true"
      }
    }
  }
}

# Kata with guest memory reclaim (tofu/home/kata/configuration-reclaim.toml):
# the same Kata, but a VM returns memory to the node. Daimyo's task pods and
# sandboxes run on it (daimyo.tf launcher.runtimeClass) since Kata VMs filled
# talos-trinity on 2026-11-18. aether.sh/kata-reclaim is set by
# kubernetes_labels.talos_node_kata_reclaim on every node carrying the handler.
resource "kubernetes_manifest" "kata_reclaim_runtime_class" {
  manifest = {
    apiVersion = "node.k8s.io/v1"
    kind       = "RuntimeClass"
    metadata = {
      name = "kata-reclaim"
    }
    handler = "kata-reclaim"
    scheduling = {
      nodeSelector = {
        "kubernetes.io/arch"     = "amd64"
        "aether.sh/kata-reclaim" = "true"
      }
    }
  }
}

# Kata with static sizing for one VM shared by many containers
# (tofu/home/kata/configuration-swarm.toml): a Daimyo swarm's hands. The VM is
# sized once from the pod-level resources (default_memory 1Gi + the pod's memory
# limit) and the whole VM is charged to the pod (sandbox_cgroup_only), so
# podFixed covers default_memory plus about 350Mi of hypervisor and virtiofsd:
# the pod's host limit is then never below the guest's RAM.
resource "kubernetes_manifest" "kata_swarm_runtime_class" {
  manifest = {
    apiVersion = "node.k8s.io/v1"
    kind       = "RuntimeClass"
    metadata = {
      name = "kata-swarm"
    }
    handler = "kata-swarm"
    overhead = {
      podFixed = {
        cpu    = "250m"
        memory = "1400Mi"
      }
    }
    scheduling = {
      nodeSelector = {
        "kubernetes.io/arch"   = "amd64"
        "aether.sh/kata-swarm" = "true"
      }
    }
  }
}

# The kata-swarm RuntimeClass was created by hand on 2026-12-19 while the
# state backend's credentials were expired; adopt it instead of re-creating.
# A no-op once it is in state.
import {
  to = kubernetes_manifest.kata_swarm_runtime_class
  id = "apiVersion=node.k8s.io/v1,kind=RuntimeClass,name=kata-swarm"
}
