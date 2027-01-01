locals {
  litellm_drill          = "litellm-restore-drill"
  litellm_drill_s3       = "s3.seaweed.home.shdr.ch"
  litellm_drill_verifier = { "app.kubernetes.io/name" = "${local.litellm_drill}-verify" }
  litellm_drill_affinity = {
    nodeAffinity = {
      requiredDuringSchedulingIgnoredDuringExecution = {
        nodeSelectorTerms = [{
          matchExpressions = [
            { key = "aether.sh/node-pool", operator = "NotIn", values = ["arm"] },
            { key = "kubernetes.io/hostname", operator = "NotIn", values = ["talos-neo"] },
          ]
        }]
      }
    }
  }
}

resource "kubectl_manifest" "litellm_restore_drill_isolation" {
  yaml_body = yamlencode({
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata   = { name = local.litellm_drill, namespace = local.litellm_ns }
    spec = {
      endpointSelector  = { matchLabels = { "cnpg.io/cluster" = local.litellm_drill } }
      enableDefaultDeny = { ingress = true, egress = true }
      ingress = [
        {
          fromEndpoints = [{ matchLabels = {
            "io.kubernetes.pod.namespace" = local.cnpg_namespace
            "app.kubernetes.io/instance"  = "cnpg"
            "app.kubernetes.io/name"      = "cloudnative-pg"
          } }]
          toPorts = [{ ports = [{ port = "8000", protocol = "TCP" }] }]
        },
        {
          fromEndpoints = [{ matchLabels = local.litellm_drill_verifier }]
          toPorts       = [{ ports = [{ port = "5432", protocol = "TCP" }] }]
        },
      ]
      # The cluster baseline also allows DNS and kube-apiserver. Intercept
      # DNS here so Cilium learns the addresses for the exact S3 name.
      egress = [
        {
          toEndpoints = [{ matchLabels = { "io.kubernetes.pod.namespace" = "kube-system", "k8s-app" = "kube-dns" } }]
          toPorts = [{
            ports = [{ port = "53", protocol = "ANY" }]
            rules = { dns = [{ matchPattern = "*" }] }
          }]
        },
        {
          toEntities = ["kube-apiserver"]
          toPorts    = [{ ports = [{ port = "443", protocol = "TCP" }, { port = "6443", protocol = "TCP" }] }]
        },
        {
          toFQDNs = [{ matchName = local.litellm_drill_s3 }]
          toPorts = [{ serverNames = [local.litellm_drill_s3], ports = [{ port = "443", protocol = "TCP" }] }]
        },
      ]
    }
  })
}

resource "kubectl_manifest" "litellm_restore_drill" {
  depends_on = [kubectl_manifest.litellm_restore_drill_isolation, kubectl_manifest.cnpg_barman_object_store["litellm"]]
  yaml_body = yamlencode({
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "Cluster"
    metadata = {
      name      = local.litellm_drill
      namespace = local.litellm_ns
      annotations = {
        # Hibernate the temporary cluster after the 2027-01-01 drill passed.
        # This stops the instance and keeps the retained recovery volume.
        "cnpg.io/hibernation" = "on"
      }
    }
    spec = {
      instances            = 1
      enablePDB            = false
      smartShutdownTimeout = local.cnpg_smart_shutdown_timeout
      imageName            = "ghcr.io/cloudnative-pg/postgresql:18.4"
      affinity             = local.litellm_drill_affinity
      storage              = { size = "80Gi", storageClass = local.cnpg_storage_class }
      resources = {
        requests = { cpu = "250m", memory = "1Gi" }
        limits   = { cpu = "2", memory = "4Gi" }
      }
      postgresql = { parameters = { wal_compression = "on", max_wal_size = "4GB", checkpoint_timeout = "15min" } }
      # Physical recovery preserves both databases and their roles. Configure
      # Barman only as a reader, never as the drill's WAL archiver.
      bootstrap = { recovery = { source = local.litellm_cnpg_cluster } }
      externalClusters = [{
        name = local.litellm_cnpg_cluster
        plugin = {
          name = local.cnpg_barman_plugin_name
          parameters = {
            barmanObjectName = local.cnpg_barman_object_store_names["litellm"]
            serverName       = local.litellm_cnpg_cluster
          }
        }
      }]
    }
  })
}

resource "kubectl_manifest" "litellm_restore_drill_verify" {
  depends_on = [kubectl_manifest.litellm_restore_drill]
  yaml_body = yamlencode({
    apiVersion = "batch/v1"
    kind       = "Job"
    metadata   = { name = "${local.litellm_drill}-verify", namespace = local.litellm_ns }
    spec = {
      activeDeadlineSeconds = 14400
      backoffLimit          = 0
      template = {
        metadata = { labels = local.litellm_drill_verifier }
        spec = {
          restartPolicy                = "Never"
          automountServiceAccountToken = false
          affinity                     = local.litellm_drill_affinity
          securityContext              = { runAsNonRoot = true, runAsUser = 70, seccompProfile = { type = "RuntimeDefault" } }
          containers = [{
            name            = "verify"
            image           = local.db_backup_pg_image
            securityContext = { allowPrivilegeEscalation = false, capabilities = { drop = ["ALL"] } }
            resources       = { requests = { cpu = "50m", memory = "64Mi" }, limits = { cpu = "1", memory = "256Mi" } }
            env = [
              { name = "SOURCE", value = local.litellm_db_host },
              { name = "RESTORED", value = "${local.litellm_drill}-rw.${local.litellm_ns}.svc.cluster.local" },
              { name = "L_USER", valueFrom = { secretKeyRef = { name = kubernetes_secret_v1.litellm_cnpg_app.metadata[0].name, key = "username" } } },
              { name = "L_PASSWORD", valueFrom = { secretKeyRef = { name = kubernetes_secret_v1.litellm_cnpg_app.metadata[0].name, key = "password" } } },
              { name = "M_USER", valueFrom = { secretKeyRef = { name = kubernetes_secret_v1.moira_db_credentials.metadata[0].name, key = "username" } } },
              { name = "M_PASSWORD", valueFrom = { secretKeyRef = { name = kubernetes_secret_v1.moira_db_credentials.metadata[0].name, key = "password" } } },
            ]
            command = ["sh", "-eu", "-c", <<-SH
              exec 2>/dev/null
              fail() {
                printf '{"check":"%s","result":"fail"}\n' "$1"
                exit 1
              }
              export PGCONNECT_TIMEOUT=5 PGSSLMODE=require PGTZ=UTC
              export PGOPTIONS='-c default_transaction_read_only=on -c statement_timeout=120s -c lock_timeout=5s -c search_path=pg_catalog'
              export PGUSER="$L_USER" PGPASSWORD="$L_PASSWORD" PGDATABASE=litellm
              sql() {
                psql -XqAtw -v ON_ERROR_STOP=1 -h "$1" -f -
              }
              deadline=$(($(date +%s) + 12600))
              until [ "$(echo 'SELECT NOT pg_is_in_recovery()' | sql "$RESTORED")" = t ]; do
                [ "$(date +%s)" -lt "$deadline" ] || fail readiness_timeout
                sleep 15
              done

              # Use the later verification time as a conservative freshness bound.
              latest=$(sql "$RESTORED" <<'SQL'
              SELECT to_char(t, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
                     t BETWEEN now() - interval '26 hours' AND now()
              FROM (SELECT max("startTime") AS t FROM public."LiteLLM_SpendLogs") s;
              SQL
              ) || fail spend_query
              case "$latest" in
                *'|t') newest=$${latest%|t} ;;
                *) fail recent_record ;;
              esac
              printf '{"check":"recent_record","newest_record_utc":"%s","result":"pass"}\n' "$newest"

              for table in LiteLLM_SpendLogs LiteLLM_VerificationToken LiteLLM_TeamTable LiteLLM_UserTable; do
                query="SELECT count(*) FROM public.\"$table\""
                if [ "$table" = LiteLLM_SpendLogs ]; then
                  query="$query WHERE \"startTime\" BETWEEN '$newest'::timestamptz - interval '25 hours' AND '$newest'::timestamptz - interval '1 hour'"
                fi
                source_rows=$(echo "$query;" | sql "$SOURCE") || fail source_count_query
                restored_rows=$(echo "$query;" | sql "$RESTORED") || fail restored_count_query
                delta=$((restored_rows - source_rows))
                delta=$${delta#-}
                result=pass
                if [ "$table" = LiteLLM_SpendLogs ]; then
                  [ "$source_rows" -gt 0 ] && [ "$restored_rows" -gt 0 ] && [ "$((100 * delta))" -le "$source_rows" ] || result=fail
                elif [ "$delta" -gt 5 ] && [ "$((20 * delta))" -gt "$source_rows" ]; then
                  result=fail
                fi
                printf '{"check":"row_count","database":"litellm","table":"%s","exists":true,"restored_rows":%s,"source_rows":%s,"result":"%s"}\n' "$table" "$restored_rows" "$source_rows" "$result"
                [ "$result" = pass ] || exit 1
              done

              # Compare canonical lists, including schema names. Do not log raw
              # identifiers or partial output if a generated query fails.
              export PGUSER="$M_USER" PGPASSWORD="$M_PASSWORD" PGDATABASE=moira
              inventory() {
                sql "$1" <<'SQL'
              BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
              SELECT format('SELECT json_build_array(%L, %L, count(*)) FROM %I.%I',
                            schemaname, tablename, schemaname, tablename)
              FROM pg_tables
              WHERE schemaname !~ '^pg_' AND schemaname <> 'information_schema'
              ORDER BY schemaname COLLATE "C", tablename COLLATE "C"
              \gexec
              COMMIT;
              SQL
              }
              source_tables=$(inventory "$SOURCE") || fail moira_source_query
              restored_tables=$(inventory "$RESTORED") || fail moira_restored_query
              [ -n "$source_tables" ] && [ "$source_tables" = "$restored_tables" ] || fail moira_tables_and_counts
              echo '{"check":"moira_tables_and_counts","database":"moira","result":"pass"}'
              echo '{"check":"summary","result":"pass"}'
            SH
            ]
          }]
        }
      }
    }
  })
}
