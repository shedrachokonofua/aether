# One-shot test of pg_lattice 0.2.0 on a copy of Pop's data, before pop's image changes. It restores the backup of
# 2026-12-27 onto a disk of its own and runs the image in production, the image under test and the first one again.
# It only reads the backup store, never archives, listens on no port, and loads no extension that runs jobs or calls out.
# The log holds counts, no data. The Job, its pod and its disk remove themselves an hour after it ends.
# Take this file out after that: there is then nothing left to destroy.
locals {
  pop_lattice_test_old   = local.aether_postgres_images["pop"]
  pop_lattice_test_new   = "${local.gitlab_registry_host}/so/aether-postgres@sha256:8225426f026bff97a6742e4c8df4ddfabfda92f55382995a0c4fc4e63e70204a"
  pop_lattice_test_store = ["--cloud-provider", "aws-s3", "--endpoint-url", local.db_backup_s3_endpoint, "s3://${local.db_backup_bucket}/cnpg/${local.pop_namespace}/${local.pop_database_cluster}", "${local.pop_database_cluster}-pg19"]
  # The container common to all: Kubernetes reads "$$" in these fields as "$", so neither file may hold one.
  pop_lattice_test_step = {
    securityContext = { allowPrivilegeEscalation = false, capabilities = { drop = ["ALL"] } }
    resources       = { requests = { cpu = "500m", memory = "1Gi" }, limits = { cpu = "4", memory = "4Gi" } }
    volumeMounts    = [{ name = "work", mountPath = "/work" }]
  }
  pop_lattice_test_fetch = merge(local.pop_lattice_test_step, {
    image = "ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar:v0.15.1@sha256:2287a793a804db751edd0d07d44cd549e357677e98a800eb12e2cf7c0d53f9b0"
    env = [
      for key in ["AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_DEFAULT_REGION"] :
      { name = key, valueFrom = { secretKeyRef = { name = local.db_backup_s3_secret_names[local.pop_namespace], key = key } } }
    ]
  })
  pop_lattice_test_run = merge(local.pop_lattice_test_step, {
    env = [{ name = "ROLLBACK", value = file("${path.module}/files/pop-lattice-test-rollback.sql") }]
  })
  pop_lattice_test_script = file("${path.module}/files/pop-lattice-test.sh")
}

resource "kubectl_manifest" "pop_lattice_test" {
  yaml_body = yamlencode({
    apiVersion = "batch/v1"
    kind       = "Job"
    metadata   = { name = "pop-lattice-test", namespace = local.pop_namespace }
    spec = {
      activeDeadlineSeconds   = 3600
      backoffLimit            = 0
      ttlSecondsAfterFinished = 3600
      template = {
        spec = {
          restartPolicy                = "Never"
          automountServiceAccountToken = false
          enableServiceLinks           = false
          imagePullSecrets             = [{ name = kubernetes_secret_v1.pop_gitlab_registry.metadata[0].name }]
          nodeSelector                 = { "kubernetes.io/arch" = "amd64" }
          securityContext              = { runAsNonRoot = true, runAsUser = 26, runAsGroup = 26, fsGroup = 26, seccompProfile = { type = "RuntimeDefault" } }
          volumes = [{ name = "work", ephemeral = { volumeClaimTemplate = { spec = {
            accessModes      = ["ReadWriteOnce"]
            storageClassName = local.cnpg_storage_class
            resources        = { requests = { storage = "100Gi" } }
          } } } }]
          initContainers = concat(
            [merge(local.pop_lattice_test_fetch, { name = "backup", command = concat(["barman-cloud-restore"], local.pop_lattice_test_store, ["20261227T025701", "/work/pgdata"]) })],
            [for i, wal in ["000000010000000D000000DB", "000000010000000D000000DC"] :
            merge(local.pop_lattice_test_fetch, { name = "wal-${i}", command = concat(["barman-cloud-wal-restore"], local.pop_lattice_test_store, [wal, "/work/${wal}"]) })],
            [
              merge(local.pop_lattice_test_run, { name = "old", image = local.pop_lattice_test_old, command = ["bash", "-c", local.pop_lattice_test_script, "test", "old"] }),
              merge(local.pop_lattice_test_run, { name = "new", image = local.pop_lattice_test_new, command = ["bash", "-c", local.pop_lattice_test_script, "test", "new"] }),
            ]
          )
          containers = [merge(local.pop_lattice_test_run, { name = "back", image = local.pop_lattice_test_old, command = ["bash", "-c", local.pop_lattice_test_script, "test", "back"] })]
        }
      }
    }
  })
  lifecycle {
    precondition {
      condition     = !strcontains("${local.pop_lattice_test_script}${local.pop_lattice_test_run.env[0].value}", "$$")
      error_message = "Kubernetes would change \"$$\" in the test's files."
    }
  }
}

# The first run stopped before testing anything: Pop's databases need pgaudit loaded. This is the same Job with it.
resource "kubectl_manifest" "pop_lattice_test_2" {
  yaml_body = replace(replace(kubectl_manifest.pop_lattice_test.yaml_body, "\"name\": \"pop-lattice-test\"", "\"name\": \"pop-lattice-test-2\""), "PRELOAD-pg_trickle", "PRELOAD-pgaudit,pg_trickle")
}
