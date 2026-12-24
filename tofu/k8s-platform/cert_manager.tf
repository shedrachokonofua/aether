# =============================================================================
# cert-manager + step-ca Integration
# =============================================================================
# Manages certificate lifecycle for Istio Ambient mesh via:
#   cert-manager  → certificate lifecycle manager
#   step-issuer   → fulfills CertificateRequests via step-ca API
#   istio-csr     → replaces istiod's built-in CA, serves SPIFFE certs to ztunnel
#
# All workload mTLS certs chain back to the step-ca root (ca.shdr.ch),
# making step-ca the single root of trust for the entire infrastructure.

# =============================================================================
# step-ca Data Sources
# =============================================================================

data "http" "step_ca_root" {
  url      = "https://ca.shdr.ch/roots.pem"
  insecure = true
}

data "http" "step_ca_provisioners" {
  url      = "https://ca.shdr.ch/provisioners"
  insecure = true
}

locals {
  step_ca_url = "https://ca.shdr.ch"

  step_ca_root_pem = data.http.step_ca_root.response_body

  machine_bootstrap_kid = [
    for p in jsondecode(data.http.step_ca_provisioners.response_body).provisioners :
    p.key.kid if p.name == "machine-bootstrap"
  ][0]

  istio_csr_service = "cert-manager-istio-csr.cert-manager.svc:443"
}

# =============================================================================
# cert-manager
# =============================================================================

resource "helm_release" "cert_manager" {
  depends_on = [helm_release.cilium]

  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  namespace        = "cert-manager"
  create_namespace = false
  version          = "v1.21.3"
  wait             = true
  timeout          = 300

  # Every container needs a memory limit. Talos's OOM controller kills pods
  # without one first when a node is under memory pressure, whatever they use
  # (docs/worklogs/talos-oom-sweeps-2026-08.md). From 2026-12-22 14:26 these
  # pods ran on talos-neo with none and were killed over and over. No new pod
  # in the mesh could get a certificate, and a WordPress rollout on 2026-12-23
  # could not reach its database. Limits are at least three times the 3-day peak.
  # No CPU limit: see step-issuer below.
  values = [yamlencode({
    crds = { enabled = true }
    resources = {
      requests = { cpu = "20m", memory = "96Mi" }
      limits   = { memory = "512Mi" }
    }
    webhook = {
      resources = {
        requests = { cpu = "20m", memory = "64Mi" }
        limits   = { memory = "256Mi" }
      }
    }
    cainjector = {
      resources = {
        requests = { cpu = "20m", memory = "96Mi" }
        limits   = { memory = "512Mi" }
      }
    }
    startupapicheck = {
      resources = {
        requests = { cpu = "10m", memory = "32Mi" }
        limits   = { memory = "128Mi" }
      }
    }
  })]
}

# =============================================================================
# step-issuer
# =============================================================================

resource "helm_release" "step_issuer" {
  depends_on = [helm_release.cert_manager]

  name             = "step-issuer"
  repository       = "https://smallstep.github.io/helm-charts"
  chart            = "step-issuer"
  namespace        = "cert-manager"
  version          = "1.11.0"
  create_namespace = false
  wait             = true
  timeout          = 300

  values = [yamlencode({
    serviceAccount = {
      create = true
      name   = "step-issuer"
    }
    # Chart default is a 100m CPU limit. CFS throttling starved the
    # leader-election renewal goroutine during reconcile bursts -> "leader
    # election lost" -> exit(1); 16 restarts over 35h, and the 2026-07-07
    # mesh CA outage rode one of those gaps. No CPU limit for controllers
    # that self-terminate on lease loss; memory limit retained.
    resources = {
      requests = { cpu = "50m", memory = "64Mi" }
      # cpu = null strips the chart-default 100m limit (helm merge semantics).
      # Raised from 256Mi: the 7-day peak of 268 MB reached the 256Mi limit
      # (source analysis, not measured again). Previously OOM-killed at 192Mi
      # on control-plane disruptions (2026-09-23, 09-30, 10-03, 10-06).
      limits = { cpu = null, memory = "512Mi" }
    }
  })]
}

# Provisioner password for step-issuer to authenticate to step-ca
resource "kubernetes_secret_v1" "step_ca_provisioner" {
  depends_on = [module.namespace["istio-system"]]

  metadata {
    name      = "step-ca-provisioner"
    namespace = "istio-system"
  }

  data = {
    password = local.secrets["step_ca.provisioner_password"]
  }
}

# StepIssuer in istio-system (where istio-csr creates CertificateRequests)
# Uses kubectl_manifest to avoid CRD validation at plan time (CRD installed by step-issuer chart)
resource "kubectl_manifest" "step_issuer" {
  depends_on = [helm_release.step_issuer, kubernetes_secret_v1.step_ca_provisioner]

  yaml_body = yamlencode({
    apiVersion = "certmanager.step.sm/v1beta1"
    kind       = "StepIssuer"
    metadata = {
      name      = "step-ca"
      namespace = "istio-system"
    }
    spec = {
      url      = local.step_ca_url
      caBundle = base64encode(local.step_ca_root_pem)
      provisioner = {
        name = "machine-bootstrap"
        kid  = local.machine_bootstrap_kid
        passwordRef = {
          name      = kubernetes_secret_v1.step_ca_provisioner.metadata[0].name
          key       = "password"
          namespace = "istio-system"
        }
      }
    }
  })
}

# =============================================================================
# istio-csr
# =============================================================================

# Root CA secret for istio-csr to distribute to workloads
resource "kubernetes_secret_v1" "istio_root_ca" {
  depends_on = [helm_release.cert_manager]

  metadata {
    name      = "istio-root-ca"
    namespace = "cert-manager"
  }

  data = {
    "ca.pem" = local.step_ca_root_pem
  }
}

resource "helm_release" "istio_csr" {
  depends_on = [
    kubectl_manifest.step_issuer,
    kubernetes_secret_v1.istio_root_ca,
  ]

  name             = "cert-manager-istio-csr"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager-istio-csr"
  namespace        = "cert-manager"
  create_namespace = false
  version          = "v0.20.0"
  wait             = true
  timeout          = 300

  values = [yamlencode({
    app = {
      certmanager = {
        issuer = {
          name  = "step-ca"
          kind  = "StepIssuer"
          group = "certmanager.step.sm"
        }
      }
      server = {
        caTrustedNodeAccounts = "istio-system/ztunnel"
      }
      tls = {
        rootCAFile = "/var/run/secrets/istio-csr/ca.pem"
      }
    }
    # Signs the certificate of every pod in the mesh. The limit keeps Talos's
    # OOM controller from killing it first (see cert-manager above).
    resources = {
      requests = { cpu = "20m", memory = "96Mi" }
      limits   = { memory = "512Mi" }
    }
    volumeMounts = [{
      name      = "root-ca"
      mountPath = "/var/run/secrets/istio-csr"
    }]
    volumes = [{
      name = "root-ca"
      secret = {
        secretName = kubernetes_secret_v1.istio_root_ca.metadata[0].name
      }
    }]
  })]
}
