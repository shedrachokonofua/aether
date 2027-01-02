# =============================================================================
# CiliumNetworkPolicy: Seven30 vcluster egress boundary
# =============================================================================
# Restricts pods in the Seven30 vcluster from directly accessing Aether
# infrastructure IPs. Allowed Aether services are explicitly allowlisted
# using L7 SNI filtering for Caddy-proxied HTTPS, and L4 IP filtering
# for non-HTTP protocols (SSH, SMTP).
#
# SNI filtering inspects the TLS ClientHello to distinguish hostnames on
# the same Caddy IP (10.0.2.2), so bao.home.shdr.ch is allowed while
# other home services are denied — even though they resolve to 10.0.2.2.
#
# Split into two policies because Cilium 1.19+ does not allow mixing
# toEntities/toEndpoints with toCIDR/toCIDRSet in the same policy.
#
# Internet access (Discord, OpenRouter, etc.) is unrestricted.
# Intra-cluster communication is unrestricted.

# Policy 1: Entity + endpoint rules (cluster-internal, DNS)
resource "kubernetes_manifest" "seven30_egress_internal" {
  depends_on = [helm_release.cilium]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seven30-egress-internal"
      namespace = local.vcluster_namespace
    }
    spec = {
      endpointSelector = {}

      egress = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "kube-system"
              "k8s-app"                     = "kube-dns"
            }
          }]
          toPorts = [{
            ports = [
              { port = "53", protocol = "ANY" },
            ]
          }]
        },

        # Intra-vcluster pod-to-pod ONLY (strictly scoped to vc-seven30; NEVER host cluster
        # namespaces such as daimyo-system / daimyo-pg-rw:5432, metatron, cicada, etc.).
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.vcluster_namespace
            }
          }]
        },
      ]

      # Explicit defense-in-depth deny against host-cluster CNPG Postgres (`daimyo-pg`).
      egressDeny = [
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.daimyo_ns
              "cnpg.io/cluster"             = "daimyo-pg"
            }
          }]
          toPorts = [{
            ports = [
              { port = "5432", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}

# Policy 1b: Allow ONLY the vcluster control-plane pod (`seven30-0`) to reach the host
# kube-apiserver (6443/TCP) for pod syncing; tenant workloads have zero host-API egress.
resource "kubernetes_manifest" "seven30_vcluster_apiserver_egress" {
  depends_on = [helm_release.cilium]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seven30-vcluster-apiserver-egress"
      namespace = local.vcluster_namespace
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          app     = "vcluster"
          release = "seven30"
        }
      }
      egress = [
        {
          toEntities = ["kube-apiserver"]
          toPorts = [{
            ports = [
              { port = "6443", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}

# Policy 1c: Allow ONLY the vc-seven30 CoreDNS pod to reach Talos HostDNS
# (169.254.116.108:53 on node lo, which Cilium classifies as `reserved:host`,
# not a CIDR/world identity — `toCIDR` never matches `reserved:host`).
resource "kubernetes_manifest" "seven30_coredns_host_dns_egress" {
  depends_on = [helm_release.cilium]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seven30-coredns-host-dns-egress"
      namespace = local.vcluster_namespace
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "k8s-app"                     = "vcluster-kube-dns"
          "vcluster.loft.sh/managed-by" = "seven30"
          "vcluster.loft.sh/namespace"  = "kube-system"
        }
      }
      egress = [
        {
          toEntities = ["host"]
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

# Policy 2: CIDR rules (Aether services, internet)
resource "kubernetes_manifest" "seven30_egress_external" {
  depends_on = [helm_release.cilium]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seven30-egress-external"
      namespace = local.vcluster_namespace
    }
    spec = {
      endpointSelector = {}

      egress = [
        # Allowlisted Aether services — L7 SNI filtering on Caddy IP
        {
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            serverNames = [
              "bao.home.shdr.ch",
              "litellm.home.shdr.ch",
              "gitlab.home.shdr.ch",
              "auth.shdr.ch",
              "s3.home.shdr.ch",
              "otel.home.shdr.ch",
              "grafana.home.shdr.ch",
              "daimyo.home.shdr.ch",
              "pop.home.shdr.ch",
              "cicada.home.shdr.ch",
              "**.seven30.xyz",
            ]
            ports = [
              { port = "443", protocol = "TCP" },
            ]
          }]
        },

        # Rotating SOCKS5 proxy (same VM as Caddy, plain TCP)
        {
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            ports = [
              { port = "1080", protocol = "TCP" },
            ]
          }]
        },

        # GitLab SSH (10.0.3.7 = ssh.gitlab.home.shdr.ch)
        {
          toCIDR = ["10.0.3.7/32"]
          toPorts = [{
            ports = [
              { port = "2222", protocol = "TCP" },
            ]
          }]
        },

        # Vaultwarden SMTP (10.0.3.4 = smtp.home.shdr.ch)
        {
          toCIDR = ["10.0.3.4/32"]
          toPorts = [{
            ports = [
              { port = "25", protocol = "TCP" },
            ]
          }]
        },

        # Internet — all public IPs except Aether private ranges and link-local/IMDS
        {
          toCIDRSet = [{
            cidr   = "0.0.0.0/0"
            except = ["10.0.0.0/16", "192.168.2.0/24", "169.254.0.0/16"]
          }]
        },
      ]
    }
  }
}

# Policy 2b: Allow ONLY the Seven30 Meridian gateway pod (`meridian` in vcluster
# namespace `seven30`) to reach the shared Sourcegull MCP endpoint over Caddy
# SNI (`sourcegull.home.shdr.ch:443`). Other vc-seven30 pods (tenant workloads,
# sandboxes, assumed-breach probes) stay blocked from Sourcegull. Sourcegull
# enforces GitLab repo-centric permissions (`tofu/k8s-apps/sourcegull.tf`), so
# Seven30's non-admin service account sees private `seven30/*` and public repos
# only, never private/internal `so/*` repos.
resource "kubernetes_manifest" "seven30_meridian_sourcegull_egress" {
  depends_on = [helm_release.cilium]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "seven30-meridian-sourcegull-egress"
      namespace = local.vcluster_namespace
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "app.kubernetes.io/name"      = "meridian"
          "app.kubernetes.io/instance"  = "meridian"
          "vcluster.loft.sh/managed-by" = "seven30"
          "vcluster.loft.sh/namespace"  = "seven30"
        }
      }
      egress = [
        {
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            serverNames = ["sourcegull.home.shdr.ch"]
            ports = [
              { port = "443", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}
