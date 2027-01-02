# =============================================================================
# Kubernetes Descheduler
# =============================================================================
# Periodically nudges stateless Pods off over-requested ARM nodes. It does not
# pin workloads; it evicts eligible Pods and lets the default scheduler choose
# the replacement placement.


resource "helm_release" "descheduler" {
  depends_on = [module.namespace["descheduler"]]

  name        = "descheduler"
  repository  = "https://kubernetes-sigs.github.io/descheduler"
  chart       = "descheduler"
  version     = "0.37.0"
  namespace   = module.namespace["descheduler"].name
  wait        = true
  timeout     = 300
  max_history = 5

  values = [yamlencode({
    kind     = "CronJob"
    schedule = "*/15 * * * *"
    # Installed suspended and never ran (94d); safe to enable now that ARM
    # requests are measured.
    suspend = false

    successfulJobsHistoryLimit = 3
    failedJobsHistoryLimit     = 3
    ttlSecondsAfterFinished    = 1800

    resources = {
      requests = {
        cpu    = "100m"
        memory = "128Mi"
      }
      limits = {
        cpu    = "500m"
        memory = "256Mi"
      }
    }

    podSecurityContext = {
      seccompProfile = {
        type = "RuntimeDefault"
      }
    }

    # The evictor must not compete for the ARM pool it relieves.
    affinity = {
      nodeAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = {
          nodeSelectorTerms = [{
            matchExpressions = [{
              key      = "aether.sh/node-pool"
              operator = "NotIn"
              values   = ["arm"]
            }]
          }]
        }
      }
    }

    deschedulerPolicy = {
      # Only evaluate the constrained ARM pool. Evicted Pods are recreated by
      # their controllers and placed by the default scheduler without app pins.
      nodeSelector = "aether.sh/node-pool=arm"

      maxNoOfPodsToEvictPerNode      = 2
      maxNoOfPodsToEvictPerNamespace = 2

      profiles = [{
        name = "arm-pool-balance"
        pluginConfig = [
          {
            name = "DefaultEvictor"
            args = {
              podProtections = {
                extraEnabled = [
                  "PodsWithPVC",
                ]
              }
            }
          },
          {
            name = "LowNodeUtilization"
            args = {
              thresholds = {
                cpu    = 50
                memory = 75
                pods   = 50
              }
              targetThresholds = {
                cpu    = 85
                memory = 85
                pods   = 85
              }
              numberOfNodes = 1
            }
          },
        ]
        plugins = {
          balance = {
            enabled = ["LowNodeUtilization"]
          }
        }
      }]
    }
  })]
}
