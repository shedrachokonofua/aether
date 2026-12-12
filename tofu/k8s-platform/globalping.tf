# Globalping Probe namespace with Privileged Pod Security Standard
# Host network access (hostNetwork=true) requires privileged namespace policies

# Globalping Probe - self-hosted network diagnostics probe
# Earns testing credits for the homelab by contributing outbound network measurements
resource "kubernetes_deployment_v1" "globalping_probe" {
  metadata {
    name      = "globalping-probe"
    namespace = module.namespace["globalping"].name
    labels = {
      app = "globalping-probe"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        app = "globalping-probe"
      }
    }

    template {
      metadata {
        labels = {
          app = "globalping-probe"
        }
      }

      spec {
        host_network = true # Runs on the host network for accurate network latency tests

        container {
          name  = "globalping-probe"
          image = "globalping/globalping-probe:latest"

          env {
            name  = "GP_ADOPTION_TOKEN"
            value = local.secrets["globalping_adoption_token"]
          }

          # 30d p95 184Mi +20% (was 64Mi).
          resources {
            limits = {
              cpu    = "200m"
              memory = "256Mi"
            }
            requests = {
              cpu    = "50m"
              memory = "224Mi"
            }
          }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}
