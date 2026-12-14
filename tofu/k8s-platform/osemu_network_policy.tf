# =============================================================================
# CiliumNetworkPolicy: osemu-ehis-farms guest tenant egress boundary
# =============================================================================
# Derived from 90 days of Hubble flows (aether.k8s_flows) and live workload
# manifests (cloudflared, wordpress, wp-db, nextcloud-sync CronJob).
#
# Ingress stays open (enableDefaultDeny.ingress = false) so gateway and Istio
# Ambient mesh traffic are unaffected. Egress flips to default-deny, split into
# entity/endpoint and CIDR policies per Cilium 1.19+ rules (mirroring
# vcluster_network_policy.tf):
#   - Allows kube-dns (:53), intra-namespace pod traffic (cloudflared/cron ->
#     wordpress:80, wordpress -> wp-db:3306, Istio Ambient HBONE :15008), and
#     public internet (cloudflared QUIC/HTTP2 :7844/:443, wordpress HTTPS/HTTP
#     including nextcloud.shdr.ch via Cloudflare public edge).
#   - Denies kube-apiserver explicitly (overriding aether-cluster-baseline) and
#     blocks OpenBao (10.0.2.9:8200), Caddy (10.0.2.2), all RFC1918/private/
#     link-local ranges, and every other cluster namespace.

resource "kubernetes_manifest" "osemu_egress_internal" {
  depends_on = [
    helm_release.cilium,
    module.namespace["osemu-ehis-farms"],
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "osemu-ehis-farms-egress-internal"
      namespace = module.namespace["osemu-ehis-farms"].name
    }
    spec = {
      endpointSelector = {}
      enableDefaultDeny = {
        ingress = false
        egress  = true
      }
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
              { port = "53", protocol = "UDP" },
              { port = "53", protocol = "TCP" },
            ]
          }]
        },
        # Intra-namespace only (cloudflared -> wordpress:80, nextcloud-sync ->
        # wordpress:80, wordpress -> wp-db:3306, Istio Ambient HBONE :15008).
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = module.namespace["osemu-ehis-farms"].name
            }
          }]
        },
      ]
      # Override aether-cluster-baseline: no pod in osemu-ehis-farms calls the
      # Kubernetes API.
      egressDeny = [{
        toEntities = ["kube-apiserver"]
      }]
    }
  }
}

resource "kubernetes_manifest" "osemu_egress_external" {
  depends_on = [
    helm_release.cilium,
    module.namespace["osemu-ehis-farms"],
  ]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "osemu-ehis-farms-egress-external"
      namespace = module.namespace["osemu-ehis-farms"].name
    }
    spec = {
      endpointSelector = {}
      enableDefaultDeny = {
        ingress = false
        egress  = true
      }
      egress = [
        # Public internet only (cloudflared QUIC/HTTP2 on 7844/443, wordpress
        # HTTPS/HTTP including nextcloud.shdr.ch via Cloudflare). Blocks all
        # RFC1918/private/link-local ranges incl. OpenBao 10.0.2.9:8200.
        {
          toCIDRSet = [{
            cidr   = "0.0.0.0/0"
            except = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]
          }]
        },
      ]
    }
  }
}
