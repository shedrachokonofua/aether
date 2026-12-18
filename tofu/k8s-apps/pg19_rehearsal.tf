# One-shot import rehearsals run before the shared-database writers stop.
# Only the Job record survives. No source data leaves the namespace's pod storage.
locals {
  pg19_rehearsal_image = "${local.gitlab_registry_host}/so/aether-postgres:19.0@sha256:76047a7eea42196dc6a872ed14b83a29ca5ace1ffd2c9753ee09ca42c12d4bce"
  pg19_rehearsals = {
    metatron = {
      ns       = local.metatron_ns
      registry = kubernetes_secret_v1.metatron_registry.metadata[0].name
      source   = local.metatron_source_host
      secret   = kubernetes_secret_v1.metatron_pg19_credentials["source"].metadata[0].name
      locale   = "C"
    }
    moira = {
      ns       = local.moira_ns
      registry = kubernetes_secret_v1.moira_registry.metadata[0].name
      source   = local.litellm_db_host
      secret   = kubernetes_secret_v1.moira_db_credentials.metadata[0].name
      locale   = "en_US.utf8"
    }
  }
}

resource "kubectl_manifest" "pg19_rehearsal" {
  for_each = local.pg19_rehearsals
  yaml_body = yamlencode({
    apiVersion = "batch/v1"
    kind       = "Job"
    metadata   = { name = "${each.key}-pg19-rehearsal", namespace = each.value.ns }
    spec = {
      activeDeadlineSeconds = 900
      backoffLimit          = 1
      template = {
        spec = {
          restartPolicy                = "Never"
          automountServiceAccountToken = false
          imagePullSecrets             = [{ name = each.value.registry }]
          securityContext              = { runAsNonRoot = true, runAsUser = 26, fsGroup = 26, seccompProfile = { type = "RuntimeDefault" } }
          volumes                      = [{ name = "work", emptyDir = { sizeLimit = "2Gi" } }]
          containers = [{
            name            = "restore"
            image           = local.pg19_rehearsal_image
            securityContext = { allowPrivilegeEscalation = false, capabilities = { drop = ["ALL"] } }
            resources       = { requests = { cpu = "200m", memory = "512Mi" }, limits = { cpu = "2", memory = "2Gi" } }
            volumeMounts    = [{ name = "work", mountPath = "/work" }]
            env = [
              { name = "PGPASSWORD", valueFrom = { secretKeyRef = { name = each.value.secret, key = "password" } } },
              { name = "PGDATA", value = "/work/pgdata" },
              { name = "PGHOST", value = "/work" }
            ]
            command = ["sh", "-ec", <<-SH
              umask 077
              PGCONNECT_TIMEOUT=12 PGSSLMODE=require PGOPTIONS='-c default_transaction_read_only=on' pg_dump -h ${each.value.source} -U ${each.key} -d ${each.key} --lock-wait-timeout=10s -Fc -f /work/source.dump
              unset PGPASSWORD
              initdb -U postgres --locale=${each.value.locale} -E UTF8 >/dev/null
              pg_ctl -l /work/log -o "-k /work -c listen_addresses=''" -w start
              trap 'pg_ctl -m fast -w stop' EXIT
              createuser -U postgres ${each.key}
              createdb -U postgres -O ${each.key} ${each.key}
              pg_restore --exit-on-error --no-owner --no-acl -U ${each.key} -d ${each.key} /work/source.dump 2>/work/restore.log || { echo 'restore failed'; exit 1; }
              psql -XAt -U ${each.key} -d ${each.key} -v ON_ERROR_STOP=1 -c "SELECT version(), count(*) AS tables FROM pg_tables WHERE schemaname='public' AND tableowner=current_user"
              pg_amcheck -U postgres --install-missing ${each.key}
              echo 'PG19 restore and consistency checks passed'
            SH
            ]
          }]
        }
      }
    }
  })
}
