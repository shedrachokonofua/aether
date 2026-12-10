# =============================================================================
# Keycloak Explicit Client Role Scope Mappings (SG-E6)
# =============================================================================
# Every non-system OIDC client in `aether` and `seven30` sets
# `full_scope_allowed = false` so tokens carry ONLY the minimum realm roles
# that each application actually evaluates. Without explicit scope mappings
# below, `full_scope_allowed = false` strips realm roles from protocol mappers
# (`roles` / `groups` / `realm_access.roles`) and breaks app authorization.
#
# Note: `meridian_exchange` already manages its own `keycloak_generic_role_mapper`
# (`meridian_exchange_pop_roles` in keycloak.tf) and is deliberately excluded
# here so there are no duplicate scope mappings.

locals {
  aether_realm_role_ids = {
    "admin"             = keycloak_role.admin.id
    "grafana-editor"    = keycloak_role.grafana_editor.id
    "grafana-viewer"    = keycloak_role.grafana_viewer.id
    "openwebui-user"    = keycloak_role.openwebui_user.id
    "immich-user"       = keycloak_role.immich_user.id
    "nextcloud-user"    = keycloak_role.nextcloud_user.id
    "gitlab-user"       = keycloak_role.gitlab_user.id
    "jellyfin-user"     = keycloak_role.jellyfin_user.id
    "dns_admin"         = keycloak_role.dns_admin.id
    "seven30-developer" = keycloak_role.seven30_developer.id
    "seven30-member"    = keycloak_role.seven30_member.id
    "memos-user"        = keycloak_role.memos_user.id
    "pop:deploy"        = keycloak_role.pop_deploy["aether"].id
    "pop:admin"         = keycloak_role.pop_admin["aether"].id
    "pop:create"        = keycloak_role.pop_create["aether"].id
  }

  # Explicit per-client allowed realm roles in the `aether` realm.
  aether_client_role_scopes = {
    "grafana" = {
      client_id = keycloak_openid_client.grafana.id
      roles     = ["admin", "grafana-editor", "grafana-viewer"]
    }
    "assay-cockpit" = {
      client_id = keycloak_openid_client.assay_cockpit.id
      roles     = ["admin"]
    }
    "openwebui" = {
      client_id = keycloak_openid_client.openwebui.id
      # OpenWebUI checks admin/openwebui-user AND delegates tokens to Pop and Daimyo.
      roles = ["admin", "openwebui-user", "pop:admin", "pop:deploy", "pop:create", "seven30-developer"]
    }
    "immich" = {
      client_id = keycloak_openid_client.immich.id
      roles     = ["admin", "immich-user"]
    }
    "nextcloud" = {
      client_id = keycloak_openid_client.nextcloud.id
      roles     = ["admin", "nextcloud-user"]
    }
    "step-ca" = {
      client_id = keycloak_openid_client.step_ca.id
      roles     = ["admin"]
    }
    "gitlab" = {
      client_id = keycloak_openid_client.gitlab.id
      roles     = ["admin", "gitlab-user"]
    }
    "jellyfin" = {
      client_id = keycloak_openid_client.jellyfin.id
      roles     = ["admin", "jellyfin-user"]
    }
    "openbao" = {
      client_id = keycloak_openid_client.openbao.id
      roles     = ["admin", "seven30-developer"]
    }
    "ceph-rgw" = {
      client_id = keycloak_openid_client.ceph_rgw.id
      roles     = ["admin"]
    }
    "toolbox" = {
      client_id = keycloak_openid_client.toolbox.id
      # Toolbox tokens authenticate to OpenBao JWT, AWS STS, and Orion token login.
      roles = ["admin", "seven30-developer", "pop:admin", "pop:deploy", "pop:create"]
    }
    "oauth2-proxy" = {
      client_id = keycloak_openid_client.oauth2_proxy.id
      roles     = ["admin"]
    }
    "technitium-dns" = {
      client_id = keycloak_openid_client.technitium_dns.id
      roles     = ["admin", "dns_admin"]
    }
    "kubernetes" = {
      client_id = keycloak_openid_client.kubernetes.id
      roles     = ["admin", "seven30-developer"]
    }
    "coder" = {
      client_id = keycloak_openid_client.coder.id
      roles     = ["admin"]
    }
    "sourcegull" = {
      client_id = keycloak_openid_client.sourcegull.id
      roles     = ["admin"]
    }
    "orion" = {
      client_id = keycloak_openid_client.orion.id
      # Orion exchanges tokens for Daimyo (groups) and Pop (roles).
      roles = ["admin", "seven30-developer", "pop:admin", "pop:deploy", "pop:create"]
    }
    "deskplane" = {
      client_id = keycloak_openid_client.deskplane.id
      roles     = ["admin"]
    }
    "karakeep" = {
      client_id = keycloak_openid_client.karakeep.id
      roles     = ["admin"]
    }
    "memos" = {
      client_id = keycloak_openid_client.memos.id
      roles     = ["admin", "memos-user"]
    }
    "snapotter" = {
      client_id = keycloak_openid_client.snapotter.id
      roles     = ["admin"]
    }
    "nextexplorer" = {
      client_id = keycloak_openid_client.nextexplorer.id
      roles     = ["admin"]
    }
    "seven30-kubernetes" = {
      client_id = keycloak_openid_client.seven30_kubernetes.id
      roles     = ["admin", "seven30-developer", "seven30-member"]
    }
    "colony" = {
      client_id = keycloak_openid_client.colony.id
      roles     = ["admin"]
    }
    "colony-operator" = {
      client_id = keycloak_openid_client.colony_operator.id
      roles     = ["admin"]
    }
    "colony-cli" = {
      client_id = keycloak_openid_client.colony_cli.id
      roles     = ["admin"]
    }
    "colony-mcp" = {
      client_id = keycloak_openid_client.colony_mcp.id
      roles     = ["admin"]
    }
    "colony-litellm" = {
      client_id = keycloak_openid_client.colony_litellm.id
      roles     = ["admin"]
    }
    "daimyo" = {
      client_id = keycloak_openid_client.daimyo.id
      roles     = ["admin", "seven30-developer"]
    }
    "cicada-operator" = {
      client_id = keycloak_openid_client.cicada_operator.id
      roles     = ["admin", "seven30-developer"]
    }
    "litellm-mcp-exchange" = {
      client_id = keycloak_openid_client.litellm_mcp_exchange.id
      roles     = ["admin", "seven30-developer"]
    }
    "meridian-mcp" = {
      client_id = keycloak_openid_client.meridian_mcp.id
      # Exchanges through meridian_exchange for Pop (deploy/create) and Daimyo.
      roles = ["admin", "seven30-developer", "pop:deploy", "pop:create"]
    }
    "pop-cli-aether" = {
      client_id = keycloak_openid_client.pop_cli["aether"].id
      roles     = ["pop:admin", "pop:deploy", "pop:create"]
    }
    "pop-visitor-aether" = {
      client_id = keycloak_openid_client.pop_visitor["aether"].id
      roles     = ["pop:admin", "pop:deploy", "pop:create"]
    }
    "pop-mcp-aether" = {
      client_id = keycloak_openid_client.pop_mcp["aether"].id
      roles     = ["pop:admin", "pop:deploy", "pop:create"]
    }
    "pop-agent-aether" = {
      client_id = keycloak_openid_client.pop_agent["aether"].id
      roles     = ["pop:deploy"]
    }
    "turmeric" = {
      client_id = keycloak_openid_client.turmeric.id
      roles     = ["admin"]
    }
    "metatron-operator" = {
      client_id = keycloak_openid_client.metatron_operator.id
      roles     = ["admin", "seven30-developer"]
    }
    "seshi" = {
      client_id = keycloak_openid_client.seshi.id
      roles     = ["admin"]
    }
    "seven30-broker" = {
      client_id = keycloak_openid_client.seven30_broker.id
      roles     = ["admin", "seven30-developer", "seven30-member"]
    }
  }

  aether_client_role_scope_pairs = merge([
    for client_key, spec in local.aether_client_role_scopes : {
      for role_name in spec.roles : "${client_key}:${role_name}" => {
        client_id = spec.client_id
        role_id   = local.aether_realm_role_ids[role_name]
      }
    }
  ]...)
}

resource "keycloak_generic_role_mapper" "aether_client_role_scope" {
  for_each = local.aether_client_role_scope_pairs

  realm_id  = keycloak_realm.aether.id
  client_id = each.value.client_id
  role_id   = each.value.role_id
}

# =============================================================================
# Seven30 Realm Explicit Client Role Scope Mappings
# =============================================================================
# `admin`, `developer`, and `member` in the `seven30` realm are provisioned by
# Crossplane (keycloak_seven30.tf); look them up via data sources so setting
# `full_scope_allowed = false` on seven30 clients preserves their claims.

data "keycloak_role" "seven30_realm_roles" {
  for_each = toset(["admin", "developer", "member"])

  realm_id = keycloak_realm.seven30.id
  name     = each.key
}

locals {
  seven30_realm_role_ids = {
    "admin"      = data.keycloak_role.seven30_realm_roles["admin"].id
    "developer"  = data.keycloak_role.seven30_realm_roles["developer"].id
    "member"     = data.keycloak_role.seven30_realm_roles["member"].id
    "pop:deploy" = keycloak_role.pop_deploy["seven30"].id
    "pop:admin"  = keycloak_role.pop_admin["seven30"].id
    "pop:create" = keycloak_role.pop_create["seven30"].id
  }

  seven30_client_role_scopes = {
    "seven30-cli" = {
      client_id = keycloak_openid_client.seven30_cli.id
      roles     = ["admin", "developer", "member"]
    }
    "seven30-kubernetes" = {
      client_id = keycloak_openid_client.seven30_kubernetes_runtime.id
      roles     = ["admin", "developer", "member"]
    }
    "seven30-daimyo" = {
      client_id = keycloak_openid_client.seven30_daimyo.id
      roles     = ["admin", "developer", "member"]
    }
    "pop-cli-seven30" = {
      client_id = keycloak_openid_client.pop_cli["seven30"].id
      roles     = ["pop:admin", "pop:deploy", "pop:create"]
    }
    "pop-visitor-seven30" = {
      client_id = keycloak_openid_client.pop_visitor["seven30"].id
      roles     = ["pop:admin", "pop:deploy", "pop:create"]
    }
    "pop-mcp-seven30" = {
      client_id = keycloak_openid_client.pop_mcp["seven30"].id
      roles     = ["pop:admin", "pop:deploy", "pop:create"]
    }
    "pop-agent-seven30" = {
      client_id = keycloak_openid_client.pop_agent["seven30"].id
      roles     = ["pop:deploy"]
    }
  }

  seven30_client_role_scope_pairs = merge([
    for client_key, spec in local.seven30_client_role_scopes : {
      for role_name in spec.roles : "${client_key}:${role_name}" => {
        client_id = spec.client_id
        role_id   = local.seven30_realm_role_ids[role_name]
      }
    }
  ]...)
}

resource "keycloak_generic_role_mapper" "seven30_client_role_scope" {
  for_each = local.seven30_client_role_scope_pairs

  realm_id  = keycloak_realm.seven30.id
  client_id = each.value.client_id
  role_id   = each.value.role_id
}
