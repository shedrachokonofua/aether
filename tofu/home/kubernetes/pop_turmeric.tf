# pop as turmeric's edge (so/pop crates/pop-api/src/turmeric.rs,
# crates/pop-origin/src/turmeric): pop-api provisions one turmeric project +
# edge credential per pop project in turmeric org `pop`, and pop-origin injects
# the SDK and proxies /_turmeric/* to ingest.
#
# Turmeric side (bootstrapped 2026-12-05 with `turmeric bootstrap`, not IaC):
# org `pop` (7ed512b5-eb0c-48dc-bb88-82e3a1a5038e) and a non-human member
# `pop-api` (subject service:pop-api, 8db3cf51-2c90-4934-b986-a46ff7f4c0e3,
# role admin). A member, not a service account: turmeric caps service accounts
# at role member, and creating projects needs admin. Its API token
# f2f3200a-4827-446d-a36a-cc7eca355515 (scopes projects:read,projects:write,
# confined to org `pop`, no expiry) is in sops as turmeric.pop_org_token.
# Rotate: `bootstrap api-token create --actor member:<id>`, sops set, apply,
# restart pop-api, then `bootstrap api-token revoke` the old one.

locals {
  pop_turmeric_api    = "http://turmeric-turmeric-api.${local.turmeric_namespace}.svc.cluster.local:8082"
  pop_turmeric_ingest = "http://turmeric-turmeric-ingest.${local.turmeric_namespace}.svc.cluster.local:8081"
}

# 32-byte XChaCha20-Poly1305 key sealing each project's edge credential in
# pop's database (pop-api seals, pop-origin opens). Replacing it makes every
# stored credential unopenable; pop then reprovisions on the next finalize.
resource "random_bytes" "pop_turmeric_key" {
  length = 32
}

resource "vault_kv_secret_v2" "pop_turmeric_key" {
  mount     = var.openbao_kv_mount_path
  name      = "pop/turmeric-key"
  data_json = jsonencode({ key = random_bytes.pop_turmeric_key.base64 })
}

resource "kubectl_manifest" "pop_turmeric_key" {
  depends_on = [kubectl_manifest.namespace_secret_store["pop"], vault_kv_secret_v2.pop_turmeric_key]
  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata   = { name = "pop-turmeric-key", namespace = local.pop_namespace }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { kind = "SecretStore", name = "openbao" }
      target          = { name = "pop-turmeric-key", creationPolicy = "Owner" }
      data = [
        # Unlike pop-session-key, TURMERIC_KEY_FILE must hold exactly 32 raw
        # bytes (pop_auth::keybox::AeadKey::from_file), so decode the base64.
        { secretKey = "key", remoteRef = { key = "pop/turmeric-key", property = "key", decodingStrategy = "Base64" } }
      ]
    }
  })
}

resource "vault_kv_secret_v2" "pop_turmeric_token" {
  mount     = var.openbao_kv_mount_path
  name      = "pop/turmeric-token"
  data_json = jsonencode({ token = var.secrets["turmeric.pop_org_token"] })
}

resource "kubectl_manifest" "pop_turmeric_token" {
  depends_on = [kubectl_manifest.namespace_secret_store["pop"], vault_kv_secret_v2.pop_turmeric_token]
  yaml_body = yamlencode({
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata   = { name = "pop-turmeric-token", namespace = local.pop_namespace }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { kind = "SecretStore", name = "openbao" }
      target          = { name = "pop-turmeric-token", creationPolicy = "Owner" }
      data = [
        { secretKey = "token", remoteRef = { key = "pop/turmeric-token", property = "token" } }
      ]
    }
  })
}

# pop-api -> turmeric API (provisioning) and pop-origin -> turmeric ingest
# (/_turmeric/* proxy) in-cluster. Cilium unions this with pop-egress.
resource "kubernetes_manifest" "pop_turmeric_egress" {
  depends_on = [helm_release.pop]
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = "pop-turmeric-egress", namespace = local.pop_namespace }
    spec = {
      endpointSelector = {
        matchExpressions = [
          { key = "k8s:app.kubernetes.io/component", operator = "In", values = ["api", "origin"] },
        ]
      }
      egress = [
        {
          toEndpoints = [{ matchLabels = {
            "k8s:io.kubernetes.pod.namespace" = local.turmeric_namespace
            "k8s:app.kubernetes.io/instance"  = "turmeric"
            "k8s:app.kubernetes.io/component" = "api"
          } }]
          toPorts = [{ ports = [{ port = "8082", protocol = "TCP" }] }]
        },
        {
          toEndpoints = [{ matchLabels = {
            "k8s:io.kubernetes.pod.namespace" = local.turmeric_namespace
            "k8s:app.kubernetes.io/instance"  = "turmeric"
            "k8s:app.kubernetes.io/component" = "ingest"
          } }]
          toPorts = [{ ports = [{ port = "8081", protocol = "TCP" }] }]
        },
      ]
    }
  }
}
