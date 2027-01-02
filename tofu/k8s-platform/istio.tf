# =============================================================================
# Istio Ambient Mesh
# =============================================================================
# Sidecar-less L4 mTLS via ztunnel. Cilium remains CNI and Gateway controller.
# CA delegated to cert-manager via istio-csr → step-issuer → step-ca.
# Enrolled namespaces: ai-serving, osemu-ehis-farms (labeled with istio.io/dataplane-mode=ambient)

locals {
  istio_version    = "1.32.2"
  istio_chart_repo = "https://blob.istio.io/istio-release/charts"
}

# Namespace with privileged PodSecurity - required for istio-cni (hostPath, NET_ADMIN) and ztunnel

resource "helm_release" "istio_base" {
  depends_on = [module.namespace["istio-system"]]

  name             = "istio-base"
  repository       = local.istio_chart_repo
  chart            = "base"
  namespace        = "istio-system"
  create_namespace = false
  version          = local.istio_version
  wait             = true
  timeout          = 300
}

resource "helm_release" "istiod" {
  depends_on = [helm_release.istio_base, helm_release.istio_csr]

  name             = "istiod"
  repository       = local.istio_chart_repo
  chart            = "istiod"
  namespace        = "istio-system"
  create_namespace = false
  version          = local.istio_version
  wait             = true
  timeout          = 300

  values = [yamlencode({
    profile = "ambient"
    pilot = {
      env = {
        ENABLE_CA_SERVER = "false"
      }
      # The chart default requests 2Gi. The 7-day peak working set was 247Mi
      # across 4 pods (2026-12-23 to 12-30, ~20s samples).
      resources = {
        requests = { memory = "512Mi" }
      }
      # The Pis carry no taint and Kyverno's pool pinning skips istio-system;
      # only the 2Gi request kept this Pod off them.
      affinity = local.off_arm_pool
    }
    global = {
      hub       = "docker.io/istio"
      caAddress = local.istio_csr_service
    }
  })]
}

resource "helm_release" "istio_cni" {
  depends_on = [helm_release.istiod]

  name             = "istio-cni"
  repository       = local.istio_chart_repo
  chart            = "cni"
  namespace        = "istio-system"
  create_namespace = false
  version          = local.istio_version
  wait             = true
  timeout          = 300

  values = [yamlencode({
    profile    = "ambient"
    hub        = "docker.io/istio"
    cniBinDir  = "/opt/cni/bin"
    cniConfDir = "/etc/cni/net.d"
    # 228Mi/node, 912Mi across the four-Pi pool; Kyverno arm-pool-guardrails
    # blocks ambient-namespace Pods from binding there.
    affinity = local.off_arm_pool
  })]
}

resource "helm_release" "ztunnel" {
  depends_on = [helm_release.istio_cni]

  name             = "ztunnel"
  repository       = local.istio_chart_repo
  chart            = "ztunnel"
  namespace        = "istio-system"
  create_namespace = false
  version          = local.istio_version
  wait             = true
  timeout          = 300

  values = [yamlencode({
    hub       = "docker.io/istio"
    caAddress = local.istio_csr_service
    # Charts 1.29-1.30 render `.Values.affinity` although values.yaml does not document it.
    affinity = local.off_arm_pool
    resources = {
      requests = { cpu = "50m", memory = "128Mi" }
      limits   = { cpu = "1000m", memory = "512Mi" }
    }
  })]
}
