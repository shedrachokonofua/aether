# pg_upgrade preserves BM25 pages containing PG18 text search configuration
# OIDs. Keep Delphi stopped until the PG19 rebuild and query check complete.
locals {
  delphi_pg19_paused  = false
  delphi_pg19_reindex = true
  # Historical migration Jobs have immutable templates. Retain the image they ran.
  delphi_pg19_reindex_image = "${local.gitlab_registry_host}/so/aether-postgres/bm25:19.0@sha256:a0e1cb25e8a8c2cc60acb7eed18036b78192a9c9a95a5bf9e789a58b57413777"
}

resource "kubectl_manifest" "delphi_pg19_reindex" {
  # Job 0 is immutable. Kubernetes collapsed its $$ delimiter before psql
  # could execute the guard. Job 1 uses a named quote and retains the failed run.
  count = local.delphi_pg19_reindex ? 2 : 0
  yaml_body = yamlencode({
    apiVersion = "batch/v1"
    kind       = "Job"
    metadata   = { name = count.index == 0 ? "delphi-pg19-reindex" : "delphi-pg19-reindex-v2", namespace = local.delphi_namespace }
    spec = {
      activeDeadlineSeconds = 7200
      backoffLimit          = 0
      template = {
        spec = {
          restartPolicy                = "Never"
          automountServiceAccountToken = false
          imagePullSecrets             = [{ name = kubernetes_secret_v1.delphi_registry.metadata[0].name }]
          securityContext              = { runAsNonRoot = true, runAsUser = 26, seccompProfile = { type = "RuntimeDefault" } }
          containers = [{
            name            = "reindex"
            image           = local.delphi_pg19_reindex_image
            securityContext = { allowPrivilegeEscalation = false, capabilities = { drop = ["ALL"] } }
            resources       = { requests = { cpu = "50m", memory = "64Mi" }, limits = { cpu = "1", memory = "256Mi" } }
            env = [
              { name = "PGPASSWORD", valueFrom = { secretKeyRef = { name = kubernetes_secret_v1.delphi_cnpg_app.metadata[0].name, key = "password" } } },
              { name = "PGHOST", value = "${local.delphi_cnpg}-rw" },
              { name = "PGUSER", value = local.delphi_database_user },
              { name = "PGDATABASE", value = local.delphi_database },
              { name = "PGSSLMODE", value = "require" }
            ]
            command = ["sh", "-ec", <<-SH
              psql -X -v ON_ERROR_STOP=1 <<'SQL'
              DO ${count.index == 0 ? "$$" : "$guard$"}
              BEGIN
                IF current_setting('server_version_num')::int / 10000 <> 19 OR pg_is_in_recovery() THEN
                  RAISE EXCEPTION 'Expected a PG19 primary';
                END IF;
              END ${count.index == 0 ? "$$" : "$guard$"};
              SET lock_timeout = '30s';
              SET statement_timeout = '90min';
              SELECT format('REINDEX INDEX %s', c.oid::regclass)
              FROM pg_class c JOIN pg_am am ON am.oid = c.relam
              WHERE am.amname = 'bm25' AND c.relkind = 'i'
              ORDER BY pg_relation_size(c.oid) DESC
              \gexec
              SET enable_seqscan = off;
              SELECT format('SELECT 1 FROM %s ORDER BY %I <@> %L LIMIT 1', i.indrelid::regclass, a.attname, 'storage')
              FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
              JOIN pg_am am ON am.oid = c.relam
              JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
              WHERE am.amname = 'bm25' AND c.relkind = 'i'
              \gexec
              SQL
            SH
            ]
          }]
        }
      }
    }
  })
}
