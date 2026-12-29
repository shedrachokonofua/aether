# =============================================================================
# Interim Database Backups
# =============================================================================
# Logical dumps land in SeaweedFS first. Backup-stack syncs the SeaweedFS dump
# bucket into /mnt/hdd/data so Backrest can carry it offsite without giving
# Kubernetes AWS credentials.

locals {
  # Historical Thanos blocks and their scoped read/write identity remain until
  # destructive archive removal is explicitly approved.
  thanos_metrics_bucket = "thanos-metrics"
  db_backup_aws_image   = "amazon/aws-cli:2.22.35"

  db_backup_postgres_targets = {
    coder = {
      namespace = "coder"
      name      = "coder-postgres"
      service   = "${local.coder_cnpg_cluster}-rw"
      user      = local.coder_postgres_user
      database  = local.coder_postgres_db
      port      = local.coder_postgres_port
      schedule  = "08 1 * * *"
    }
    dawarich = {
      namespace = "dawarich"
      name      = "dawarich-postgres"
      service   = "dawarich-postgres"
      user      = "postgres"
      database  = "dawarich_production"
      port      = 5432
      schedule  = "13 1 * * *"
    }
    immich = {
      namespace = "immich"
      name      = "immich-postgres"
      service   = "${local.immich_cnpg_cluster}-rw"
      user      = local.immich_db_user
      database  = local.immich_db_name
      port      = local.immich_postgres_port
      schedule  = "28 1 * * *"
    }
    litellm = {
      namespace = local.litellm_ns
      name      = "litellm-postgres"
      service   = "${local.litellm_cnpg_cluster}-rw"
      user      = "litellm"
      database  = "litellm"
      port      = local.litellm_postgres_port
      schedule  = "33 1 * * *"
    }
    matrix = {
      namespace = "matrix"
      name      = "matrix-postgres"
      service   = "${local.matrix_cnpg_cluster}-rw"
      user      = local.matrix_pg_user
      database  = local.matrix_pg_user
      port      = local.matrix_pg_port
      schedule  = "38 1 * * *"
    }
    miniflux = {
      namespace = "miniflux"
      name      = "miniflux-postgres"
      service   = "${local.miniflux_cnpg_cluster}-rw"
      user      = "miniflux"
      database  = "miniflux"
      port      = local.miniflux_pg_port
      schedule  = "43 1 * * *"
    }
    nextcloud = {
      namespace = "nextcloud"
      name      = "nextcloud-postgres"
      service   = "${local.nextcloud_cnpg_cluster}-rw"
      user      = local.nextcloud_cnpg_user
      database  = local.nextcloud_db_name
      port      = local.nextcloud_postgres_port
      schedule  = "48 1 * * *"
    }
    openwebui = {
      namespace = local.openwebui_namespace
      name      = "openwebui-postgres"
      service   = "${local.openwebui_cnpg_cluster}-rw"
      user      = local.postgres_user
      database  = local.postgres_db
      port      = local.postgres_port
      schedule  = "53 1 * * *"
    }
    temporal = {
      namespace = "temporal"
      name      = "temporal-postgres"
      service   = "${local.temporal_cnpg_cluster}-rw"
      user      = local.temporal_pg_user
      database  = local.temporal_pg_db
      port      = local.temporal_pg_port
      schedule  = "58 1 * * *"
    }
  }

  db_backup_postgres_users = {
    litellm = local.secrets["litellm.database_user"]
  }

  db_backup_postgres_passwords = {
    coder     = random_password.coder_postgres_password.result
    dawarich  = random_password.dawarich_postgres_password.result
    immich    = random_password.immich_postgres_password.result
    litellm   = local.secrets["litellm.database_password"]
    matrix    = local.secrets["matrix.database_password"]
    miniflux  = random_password.miniflux_postgres_password.result
    nextcloud = random_password.nextcloud_postgres_password.result
    openwebui = random_password.openwebui_postgres_password.result
    temporal  = local.platform_sec.temporal_postgres_password
  }

  db_backup_sidecar_postgres_services = {
    litellm = {
      namespace         = local.litellm_ns
      service           = "litellm-postgres-backup"
      labels            = { app = "litellm-postgres-backup" }
      selector          = local.litellm_labels
      publish_not_ready = true
    }
  }

  db_backup_mongo_targets = {
    yourspotify = {
      namespace = "yourspotify"
      name      = "yourspotify-mongo"
      service   = "yourspotify-mongo"
      database  = "your_spotify"
      port      = 27017
      schedule  = "07 2 * * *"
    }
  }


  # Daily prune of the dump bucket (db_backup_prune_cronjob below). The bucket
  # has S3 versioning enabled, so a delete (barman retention, or the dump
  # expiry here) only adds a delete marker; the prune removes the versions.
  # It runs in the litellm namespace under its own "db-backup-pruner"
  # identity (Secret db-backup-pruner-s3), which may list and delete under
  # the prefixes below and nothing else: no object reads, no other bucket.
  db_backup_prune_namespace = "litellm"
  db_backup_prune_prefixes  = ["cnpg", "postgres", "mongo"]
  db_backup_retention_days  = 7

  # Each "<namespace>-backup" identity reaches only
  # aether-db-dumps/{postgres,mongo,cnpg}/<namespace>/*. SeaweedFS legacy
  # actions (weed/s3api/auth_credentials.go, Identity.CanDo, 4.55):
  #   - a bare "List" matches every listing and ListBuckets entry, and an
  #     exact "Read:<bucket>" / "Write:<bucket>" matches every key in the
  #     bucket, so neither may be granted here;
  #   - a listing promotes ?prefix= into the object path before the check,
  #     so "List:<bucket>/cnpg/<ns>/*" allows ListObjectsV2/ListObjectVersions
  #     with a prefix under cnpg/<ns>/ and denies a listing with no prefix;
  #   - HeadBucket is ACTION_READ with an empty object, checked as
  #     "Read:<bucket>". barman-cloud calls HeadBucket before every command
  #     and the dump jobs call it before uploading. A pattern action is
  #     matched against "Read:<bucket>/<key>" for object reads, so
  #     "Read:aether-db-dump?" (one wildcard character standing for the final
  #     "s") matches the bucket-level target and no object key.
  db_backup_bucket_level_read = "Read:${substr(local.db_backup_bucket, 0, length(local.db_backup_bucket) - 1)}?"
  db_backup_engine_prefixes   = ["postgres", "mongo", "cnpg"]
}

resource "random_password" "db_backup_pruner_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "db_backup_pruner_s3_secret_key" {
  length  = 40
  special = false
}

# Retained only for access to the historical, inactive Thanos archive.
resource "random_password" "thanos_s3_access_key" {
  length  = 20
  special = false
}

resource "random_password" "thanos_s3_secret_key" {
  length  = 40
  special = false
}

# Stop generating archive credentials; existing generated secrets remain on disk.
removed {
  from = random_password.greptime_s3_access_key
  lifecycle {
    destroy = false
  }
}

removed {
  from = random_password.greptime_s3_secret_key
  lifecycle {
    destroy = false
  }
}

removed {
  from = random_password.greptime_ingest_password
  lifecycle {
    destroy = false
  }
}

removed {
  from = random_password.greptime_grafana_password
  lifecycle {
    destroy = false
  }
}

locals {
  seaweedfs_s3_config_json = jsonencode({
    identities = concat(
      [
        {
          name = "admin"
          credentials = [{
            accessKey = local.secrets["seaweedfs.s3_admin_access_key"]
            secretKey = local.secrets["seaweedfs.s3_admin_secret_key"]
          }]
          actions = ["Admin", "Read", "Write", "List", "Tagging"]
        }
      ],
      [
        for namespace in sort(tolist(local.db_backup_namespaces)) : {
          name = "${namespace}-backup"
          credentials = [{
            accessKey = local.platform_sec.db_backup_s3_access_keys[namespace]
            secretKey = local.platform_sec.db_backup_s3_secret_keys[namespace]
          }]
          # Scoping rules: see db_backup_bucket_level_read in locals.
          actions = concat(
            [local.db_backup_bucket_level_read],
            flatten([
              for engine in local.db_backup_engine_prefixes : [
                for verb in ["Read", "Write", "List", "Tagging"] :
                "${verb}:${local.db_backup_bucket}/${engine}/${namespace}/*"
              ]
            ]),
            # mnemo restores from the archive its cluster wrote under the old
            # infra namespace (mnemo_recovery_object_store in cnpg_backups.tf).
            namespace == "mnemo" ? [
              "Read:${local.db_backup_bucket}/cnpg/infra/${local.mnemo_cnpg}/*",
              "List:${local.db_backup_bucket}/cnpg/infra/${local.mnemo_cnpg}/*",
            ] : [],
          )
        }
      ],
      [
        {
          # db_backup_prune_cronjob: list-objects-v2 with a prefix per top
          # level, list-object-versions per namespace folder, and
          # delete-objects with version ids (authorized per key as Write).
          name = "db-backup-pruner"
          credentials = [{
            accessKey = random_password.db_backup_pruner_s3_access_key.result
            secretKey = random_password.db_backup_pruner_s3_secret_key.result
          }]
          actions = flatten([
            for prefix in local.db_backup_prune_prefixes : [
              "List:${local.db_backup_bucket}/${prefix}/*",
              "Write:${local.db_backup_bucket}/${prefix}/*",
            ]
          ])
        }
      ],
      [
        {
          name = "assay-artifacts"
          credentials = [{
            accessKey = random_password.assay_artifact_s3_access_key.result
            secretKey = random_password.assay_artifact_s3_secret_key.result
          }]
          actions = [
            "Read:${local.assay_artifact_bucket}",
            "Write:${local.assay_artifact_bucket}",
            "List:${local.assay_artifact_bucket}",
            "Tagging:${local.assay_artifact_bucket}",
            "Read:${local.assay_artifact_bucket}/${local.assay_artifact_prefix}/*",
            "Write:${local.assay_artifact_bucket}/${local.assay_artifact_prefix}/*",
            "List:${local.assay_artifact_bucket}/${local.assay_artifact_prefix}/*",
            "Tagging:${local.assay_artifact_bucket}/${local.assay_artifact_prefix}/*",
          ]
        }
      ],
      [
        {
          name = "siren"
          credentials = [{
            accessKey = random_password.siren_s3_access_key.result
            secretKey = random_password.siren_s3_secret_key.result
          }]
          actions = flatten([
            for bucket in local.siren_buckets : [
              "Read:${bucket}",
              "Write:${bucket}",
              "List:${bucket}",
              "Tagging:${bucket}",
              "Read:${bucket}/*",
              "Write:${bucket}/*",
              "List:${bucket}/*",
              "Tagging:${bucket}/*",
            ]
          ])
        }
      ],
      [
        {
          name = "seshi"
          credentials = [{
            accessKey = random_password.seshi_s3_access_key.result
            secretKey = random_password.seshi_s3_secret_key.result
          }]
          actions = [
            "Read:${local.seshi_bucket}",
            "Write:${local.seshi_bucket}",
            "List:${local.seshi_bucket}",
            "Read:${local.seshi_bucket}/*",
            "Write:${local.seshi_bucket}/*",
            "List:${local.seshi_bucket}/*",
          ]
        }
      ],
      [
        {
          name = "mingus"
          credentials = [{
            accessKey = random_password.mingus_s3_access_key.result
            secretKey = random_password.mingus_s3_secret_key.result
          }]
          actions = [
            "Read:${local.mingus_clips_bucket}",
            "Write:${local.mingus_clips_bucket}",
            "List:${local.mingus_clips_bucket}",
            "Read:${local.mingus_clips_bucket}/*",
            "Write:${local.mingus_clips_bucket}/*",
            "List:${local.mingus_clips_bucket}/*",
            "Read:${local.mingus_vecs_bucket}",
            "Write:${local.mingus_vecs_bucket}",
            "List:${local.mingus_vecs_bucket}",
            "Read:${local.mingus_vecs_bucket}/*",
            "Write:${local.mingus_vecs_bucket}/*",
            "List:${local.mingus_vecs_bucket}/*",
          ]
        }
      ],
      [
        {
          name = "helios"
          credentials = [{
            accessKey = random_password.helios_s3_access_key.result
            secretKey = random_password.helios_s3_secret_key.result
          }]
          actions = [
            "Read:${local.helios_photo_bucket}",
            "Write:${local.helios_photo_bucket}",
            "List:${local.helios_photo_bucket}",
            "Tagging:${local.helios_photo_bucket}",
            "Read:${local.helios_photo_bucket}/*",
            "Write:${local.helios_photo_bucket}/*",
            "List:${local.helios_photo_bucket}/*",
            "Tagging:${local.helios_photo_bucket}/*",
          ]
        }
      ],
      [
        {
          name = "orion"
          credentials = [{
            accessKey = random_password.orion_s3_access_key.result
            secretKey = random_password.orion_s3_secret_key.result
          }]
          actions = [
            "Read:${local.orion_s3_bucket}",
            "Write:${local.orion_s3_bucket}",
            "List:${local.orion_s3_bucket}",
            "Tagging:${local.orion_s3_bucket}",
            "Read:${local.orion_s3_bucket}/*",
            "Write:${local.orion_s3_bucket}/*",
            "List:${local.orion_s3_bucket}/*",
            "Tagging:${local.orion_s3_bucket}/*",
          ]
        }
      ],
      [
        {
          name = "augur"
          credentials = [{
            accessKey = random_password.augur_s3_access_key.result
            secretKey = random_password.augur_s3_secret_key.result
          }]
          # Read/Write/List only, no Tagging: same action set as x-bridge.
          actions = [
            "Read:${local.augur_s3_bucket}",
            "Write:${local.augur_s3_bucket}",
            "List:${local.augur_s3_bucket}",
            "Read:${local.augur_s3_bucket}/*",
            "Write:${local.augur_s3_bucket}/*",
            "List:${local.augur_s3_bucket}/*",
          ]
        }
      ],
      [
        {
          name = "x-bridge"
          credentials = [{
            accessKey = random_password.x_bridge_s3_access_key.result
            secretKey = random_password.x_bridge_s3_secret_key.result
          }]
          actions = [
            "Read:${local.x_bridge_s3_bucket}",
            "Write:${local.x_bridge_s3_bucket}",
            "List:${local.x_bridge_s3_bucket}",
            "Read:${local.x_bridge_s3_bucket}/*",
            "Write:${local.x_bridge_s3_bucket}/*",
            "List:${local.x_bridge_s3_bucket}/*",
          ]
        }
      ],
      [
        {
          name = "turmeric"
          credentials = [{
            accessKey = random_password.turmeric_s3_access_key.result
            secretKey = random_password.turmeric_s3_secret_key.result
          }]
          actions = [
            "Read:${local.turmeric_s3_bucket}",
            "Write:${local.turmeric_s3_bucket}",
            "List:${local.turmeric_s3_bucket}",
            "Tagging:${local.turmeric_s3_bucket}",
            "Read:${local.turmeric_s3_bucket}/*",
            "Write:${local.turmeric_s3_bucket}/*",
            "List:${local.turmeric_s3_bucket}/*",
            "Tagging:${local.turmeric_s3_bucket}/*",
          ]
        }
      ],
      [
        {
          name = "thanos-metrics"
          credentials = [{
            accessKey = random_password.thanos_s3_access_key.result
            secretKey = random_password.thanos_s3_secret_key.result
          }]
          actions = [
            "Read:${local.thanos_metrics_bucket}",
            "Write:${local.thanos_metrics_bucket}",
            "List:${local.thanos_metrics_bucket}",
            "Tagging:${local.thanos_metrics_bucket}",
            "Read:${local.thanos_metrics_bucket}/*",
            "Write:${local.thanos_metrics_bucket}/*",
            "List:${local.thanos_metrics_bucket}/*",
            "Tagging:${local.thanos_metrics_bucket}/*",
          ]
        }
      ],
      [
        {
          name = "daimyo"
          credentials = [{
            accessKey = random_password.daimyo_s3_access_key.result
            secretKey = random_password.daimyo_s3_secret_key.result
          }]
          actions = flatten([
            for bucket in ["daimyo-personal", "daimyo-seven30", "daimyo-qa", "daimyo-cicada", "daimyo-backups"] : [
              "Read:${bucket}",
              "Write:${bucket}",
              "List:${bucket}",
              "Tagging:${bucket}",
              "Read:${bucket}/*",
              "Write:${bucket}/*",
              "List:${bucket}/*",
              "Tagging:${bucket}/*",
            ]
          ])
        }
      ],
      [
        {
          name = "nix-cache"
          credentials = [{
            accessKey = local.platform_sec.nix_cache_s3_access_key
            secretKey = local.platform_sec.nix_cache_s3_secret_key
          }]
          actions = flatten([
            for bucket in [local.ncps_bucket, local.attic_bucket] : [
              "Read:${bucket}",
              "Write:${bucket}",
              "List:${bucket}",
              "Tagging:${bucket}",
              "Read:${bucket}/*",
              "Write:${bucket}/*",
              "List:${bucket}/*",
              "Tagging:${bucket}/*",
            ]
          ])
        }
      ],
      [
        {
          name = "metatron"
          credentials = [{
            accessKey = random_password.metatron_s3_access_key.result
            secretKey = random_password.metatron_s3_secret_key.result
          }]
          actions = [
            "Read:${local.metatron_s3_bucket}",
            "Write:${local.metatron_s3_bucket}",
            "List:${local.metatron_s3_bucket}",
            "Tagging:${local.metatron_s3_bucket}",
            "Read:${local.metatron_s3_bucket}/*",
            "Write:${local.metatron_s3_bucket}/*",
            "List:${local.metatron_s3_bucket}/*",
            "Tagging:${local.metatron_s3_bucket}/*",
          ]
        }
      ],
    )
  })
}
# ---------------------------------------------------------------------------
# SeaweedFS advanced IAM: exchange a Kubernetes ServiceAccount token for
# short-lived S3 credentials, so a workload never holds a static key.
#
# The cluster already publishes an OIDC issuer whose JWKS is reachable from
# the SeaweedFS LXC, and audience-scoped projected tokens already mint, so
# only the gateway side is missing. Requires SeaweedFS >= 4.05 for the
# AssumeRoleWithWebIdentity endpoint; the host runs 4.38.
#
# This file sits beside seaweedfs-s3.json and is pushed by the same playbook.
# Legacy static identities in that file keep working: the gateway only takes
# the session-token path when a request carries X-Amz-Security-Token.
# ---------------------------------------------------------------------------

resource "random_password" "seaweedfs_sts_signing_key" {
  length  = 48
  special = false
}

locals {
  seaweedfs_oidc_issuer = "https://oidc.k8s.home.shdr.ch"
  # The audience a workload must request on its projected token. Enforced by
  # the provider's clientId, NOT by an oidc:aud trust condition: SeaweedFS
  # only populates that condition when the JWT aud is a string, and
  # Kubernetes always emits an array, so such a condition silently fails.
  seaweedfs_oidc_audience = "seaweedfs"
  deskplane_traces_bucket = "deskplane-traces"

  seaweedfs_iam_config_json = jsonencode({
    sts = {
      tokenDuration    = "1h"
      maxSessionLength = "12h"
      issuer           = "seaweedfs-home-sts"
      signingKey       = base64encode(random_password.seaweedfs_sts_signing_key.result)
    }

    providers = [
      {
        name    = "k8s"
        type    = "oidc"
        enabled = true
        config = {
          issuer   = local.seaweedfs_oidc_issuer
          clientId = local.seaweedfs_oidc_audience
        }
        roleMapping = {
          rules = [
            {
              claim = "sub"
              value = "system:serviceaccount:deskplane:deskplane-mcp"
              role  = "DeskplaneTraceWriter"
            },
            {
              claim = "sub"
              value = "system:serviceaccount:siren:siren-publisher"
              role  = "SirenWebPublisher"
            },
          ]
        }
      },
    ]

    policies = [
      {
        name = "DeskplaneTraceWrite"
        document = {
          Version = "2012-10-17"
          Statement = [
            {
              Effect = "Allow"
              # DeleteObject: task deletion removes a trace's every object.
              Action = ["s3:PutObject", "s3:GetObject", "s3:ListBucket", "s3:DeleteObject"]
              Resource = [
                "arn:aws:s3:::${local.deskplane_traces_bucket}",
                "arn:aws:s3:::${local.deskplane_traces_bucket}/*",
              ]
            },
          ]
        }
      },
      {
        name = "SirenWebPublish"
        document = {
          Version = "2012-10-17"
          Statement = [
            {
              Effect = "Allow"
              # DeleteObject: publish syncs with --delete to drop stale assets.
              Action = ["s3:PutObject", "s3:GetObject", "s3:ListBucket", "s3:DeleteObject"]
              Resource = [
                "arn:aws:s3:::${local.siren_web_bucket}",
                "arn:aws:s3:::${local.siren_web_bucket}/*",
              ]
            },
          ]
        }
      },
    ]

    roles = [
      {
        # RoleDefinition unmarshals this as "roleName"; a plain "name" here
        # loads as an empty role and the gateway logs "role name cannot be
        # empty". Note policies[] really do use "name" -- the two differ.
        roleName = "DeskplaneTraceWriter"
        # Must be the AWS ARN shape: SeaweedFS parses the role name out of
        # the segment after "role/", and a seaweed-flavoured ARN yields an
        # empty name and "role not found".
        roleArn          = "arn:aws:iam::000000000000:role/DeskplaneTraceWriter"
        attachedPolicies = ["DeskplaneTraceWrite"]
        trustPolicy = {
          Version = "2012-10-17"
          Statement = [
            {
              Effect    = "Allow"
              Principal = { Federated = "k8s" }
              Action    = ["sts:AssumeRoleWithWebIdentity"]
              # Without this the role is assumable by ANY ServiceAccount in
              # the cluster that can mint a seaweedfs-audience token --
              # verified by successfully assuming it as kube-system:default.
              # oidc:sub is safe to condition on because the sub claim is a
              # string; oidc:aud is not, because Kubernetes emits aud as an
              # array and SeaweedFS only populates that key for string
              # audiences (iam_manager.go:1373-1380).
              Condition = {
                StringEquals = {
                  "oidc:sub" = "system:serviceaccount:deskplane:deskplane-mcp"
                }
              }
            },
          ]
        }
      },
      {
        roleName         = "SirenWebPublisher"
        roleArn          = "arn:aws:iam::000000000000:role/SirenWebPublisher"
        attachedPolicies = ["SirenWebPublish"]
        trustPolicy = {
          Version = "2012-10-17"
          Statement = [
            {
              Effect    = "Allow"
              Principal = { Federated = "k8s" }
              Action    = ["sts:AssumeRoleWithWebIdentity"]
              Condition = {
                StringEquals = {
                  "oidc:sub" = "system:serviceaccount:siren:siren-publisher"
                }
              }
            },
          ]
        }
      },
    ]
  })

  # Retained only for access to the historical, inactive Thanos archive.
  thanos_objstore_config_yml = yamlencode({
    type = "S3"
    config = {
      bucket             = local.thanos_metrics_bucket
      endpoint           = "s3.seaweed.home.shdr.ch"
      region             = "us-east-1"
      access_key         = random_password.thanos_s3_access_key.result
      secret_key         = random_password.thanos_s3_secret_key.result
      insecure           = false
      signature_version2 = false
      bucket_lookup_type = "path"
    }
  })
}

# Rendered SeaweedFS S3 identities, OIDC->STS IAM config, and historical Thanos
# objstore config stored in OpenBao KV (replaces local_sensitive_file so
# k8s-apps runs cleanly on management-stack with zero laptop filesystem writes).
# Consumed by ansible/playbooks/seaweedfs/{deploy_s3_config,provision_lxc}.yml.
resource "vault_kv_secret_v2" "seaweedfs_config" {
  mount = local.openbao_kv_mount_path
  name  = "aether/seaweedfs-config"

  data_json = jsonencode({
    s3_json             = local.seaweedfs_s3_config_json
    iam_json            = local.seaweedfs_iam_config_json
    thanos_objstore_yml = local.thanos_objstore_config_yml
  })
}

# Forget legacy local_sensitive_file resources without removing any existing
# copies on disk; OpenBao kv/aether/seaweedfs-config is now authoritative.
removed {
  from = local_sensitive_file.seaweedfs_s3_config
  lifecycle {
    destroy = false
  }
}

removed {
  from = local_sensitive_file.seaweedfs_iam_config
  lifecycle {
    destroy = false
  }
}

removed {
  from = local_sensitive_file.thanos_objstore_config
  lifecycle {
    destroy = false
  }
}

# Leave generated secrets on disk for recovery; stop managing their generation.
removed {
  from = local_sensitive_file.greptime_config
  lifecycle {
    destroy = false
  }
}

removed {
  from = local_sensitive_file.greptime_users
  lifecycle {
    destroy = false
  }
}

removed {
  from = local_sensitive_file.greptime_credentials
  lifecycle {
    destroy = false
  }
}

resource "kubernetes_secret_v1" "db_backup_pruner_s3" {
  metadata {
    name      = "db-backup-pruner-s3"
    namespace = local.db_backup_prune_namespace
    labels = {
      "aether.shdr.ch/component" = "db-backup"
    }
  }

  data = {
    AWS_ACCESS_KEY_ID                = random_password.db_backup_pruner_s3_access_key.result
    AWS_SECRET_ACCESS_KEY            = random_password.db_backup_pruner_s3_secret_key.result
    AWS_DEFAULT_REGION               = "us-east-1"
    AWS_EC2_METADATA_DISABLED        = "true"
    AWS_REQUEST_CHECKSUM_CALCULATION = "WHEN_REQUIRED"
    AWS_RESPONSE_CHECKSUM_VALIDATION = "WHEN_REQUIRED"
  }

  type = "Opaque"
}

resource "kubernetes_secret_v1" "db_backup_postgres_credentials" {
  for_each = local.db_backup_postgres_targets

  metadata {
    name      = "db-backup-${each.key}-postgres"
    namespace = each.value.namespace
    labels = {
      "aether.shdr.ch/component" = "db-backup"
    }
  }

  data = {
    PGUSER     = lookup(local.db_backup_postgres_users, each.key, each.value.user)
    PGDATABASE = each.value.database
    PGPASSWORD = local.db_backup_postgres_passwords[each.key]
  }

  type = "Opaque"
}

resource "kubernetes_service_v1" "db_backup_sidecar_postgres" {
  for_each = local.db_backup_sidecar_postgres_services

  metadata {
    name      = each.value.service
    namespace = each.value.namespace
    labels    = each.value.labels
  }

  spec {
    selector                    = each.value.selector
    publish_not_ready_addresses = lookup(each.value, "publish_not_ready", false)

    port {
      port        = 5432
      target_port = 5432
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }
}

resource "kubernetes_manifest" "db_backup_postgres_cronjob" {
  for_each = local.db_backup_postgres_targets

  depends_on = [
    kubernetes_secret_v1.db_backup_postgres_credentials,
    kubernetes_service_v1.db_backup_sidecar_postgres,
  ]

  manifest = {
    apiVersion = "batch/v1"
    kind       = "CronJob"
    metadata = {
      name      = "db-backup-${each.key}"
      namespace = each.value.namespace
      labels = {
        "aether.shdr.ch/component" = "db-backup"
        "aether.shdr.ch/database"  = each.value.name
      }
    }
    spec = {
      schedule                   = each.value.schedule
      concurrencyPolicy          = "Forbid"
      successfulJobsHistoryLimit = 3
      failedJobsHistoryLimit     = 2
      jobTemplate = {
        spec = {
          backoffLimit            = 1
          ttlSecondsAfterFinished = 259200
          template = {
            metadata = {
              labels = {
                "aether.shdr.ch/component" = "db-backup"
                "aether.shdr.ch/database"  = each.value.name
              }
            }
            spec = {
              restartPolicy      = "Never"
              enableServiceLinks = false
              securityContext = {
                runAsNonRoot = true
                runAsUser    = 65532
                runAsGroup   = 65532
                fsGroup      = 65532

                fsGroupChangePolicy = "OnRootMismatch"

                seccompProfile = {
                  type = "RuntimeDefault"
                }
              }
              volumes = [
                {
                  name     = "backup"
                  emptyDir = {}
                }
              ]
              initContainers = [
                {
                  name    = "dump"
                  image   = local.db_backup_pg_image
                  command = ["/bin/sh", "-ec"]
                  args = [<<-EOT
                    ts="$(date -u +%Y%m%dT%H%M%SZ)"
                    out="/backup/$BACKUP_NAME-$ts.dump"
                    attempt=1
                    until pg_isready -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE"; do
                      if [ "$attempt" -ge 30 ]; then
                        echo "database did not become ready within five minutes" >&2
                        exit 1
                      fi
                      attempt=$((attempt + 1))
                      sleep 10
                    done
                    pg_dump -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE" --format=custom --no-owner --file "$out"
                    sha256sum "$out" > "$out.sha256"
                  EOT
                  ]
                  envFrom = [
                    {
                      secretRef = {
                        name = kubernetes_secret_v1.db_backup_postgres_credentials[each.key].metadata[0].name
                      }
                    }
                  ]
                  env = [
                    {
                      name  = "BACKUP_NAME"
                      value = each.value.name
                    },
                    {
                      name  = "PGHOST"
                      value = "${each.value.service}.${each.value.namespace}.svc.cluster.local"
                    },
                    {
                      name  = "PGPORT"
                      value = tostring(each.value.port)
                    }
                  ]
                  volumeMounts = [
                    {
                      name      = "backup"
                      mountPath = "/backup"
                    }
                  ]
                  resources = {
                    requests = { cpu = "100m", memory = "256Mi" }
                    limits   = { cpu = "2", memory = "1Gi" }
                  }
                  securityContext = {
                    allowPrivilegeEscalation = false
                    capabilities = {
                      drop = ["ALL"]
                    }
                  }
                }
              ]
              containers = [
                {
                  name    = "upload"
                  image   = local.db_backup_aws_image
                  command = ["/bin/sh", "-ec"]
                  args = [<<-EOT
                    export HOME=/tmp/aws
                    mkdir -p "$HOME/.aws"
                    printf '%s\n' '[default]' 's3 =' '  addressing_style = path' > "$HOME/.aws/config"
                    aws --endpoint-url "$S3_ENDPOINT" s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || \
                      aws --endpoint-url "$S3_ENDPOINT" s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
                    for f in /backup/*; do
                      [ -f "$f" ] || continue
                      aws --endpoint-url "$S3_ENDPOINT" s3api put-object \
                        --bucket "$S3_BUCKET" \
                        --key "$S3_PREFIX/$(basename "$f")" \
                        --body "$f" >/dev/null
                    done
                  EOT
                  ]
                  envFrom = [
                    {
                      secretRef = {
                        name = local.db_backup_s3_secret_names[each.value.namespace]
                      }
                    }
                  ]
                  env = [
                    {
                      name  = "S3_ENDPOINT"
                      value = local.db_backup_s3_endpoint
                    },
                    {
                      name  = "S3_BUCKET"
                      value = local.db_backup_bucket
                    },
                    {
                      name  = "S3_PREFIX"
                      value = "postgres/${each.value.namespace}/${each.value.name}"
                    }
                  ]
                  volumeMounts = [
                    {
                      name      = "backup"
                      mountPath = "/backup"
                    }
                  ]
                  securityContext = {
                    allowPrivilegeEscalation = false
                    capabilities = {
                      drop = ["ALL"]
                    }
                  }
                }
              ]
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_manifest" "db_backup_mongo_cronjob" {
  for_each = local.db_backup_mongo_targets

  manifest = {
    apiVersion = "batch/v1"
    kind       = "CronJob"
    metadata = {
      name      = "db-backup-${each.key}"
      namespace = each.value.namespace
      labels = {
        "aether.shdr.ch/component" = "db-backup"
        "aether.shdr.ch/database"  = each.value.name
      }
    }
    spec = {
      schedule                   = each.value.schedule
      concurrencyPolicy          = "Forbid"
      successfulJobsHistoryLimit = 3
      failedJobsHistoryLimit     = 2
      jobTemplate = {
        spec = {
          backoffLimit            = 1
          ttlSecondsAfterFinished = 259200
          template = {
            metadata = {
              labels = {
                "aether.shdr.ch/component" = "db-backup"
                "aether.shdr.ch/database"  = each.value.name
              }
            }
            spec = {
              restartPolicy      = "Never"
              enableServiceLinks = false
              securityContext = {
                runAsNonRoot = true
                runAsUser    = 65532
                runAsGroup   = 65532
                fsGroup      = 65532

                fsGroupChangePolicy = "OnRootMismatch"

                seccompProfile = {
                  type = "RuntimeDefault"
                }
              }
              volumes = [
                {
                  name     = "backup"
                  emptyDir = {}
                }
              ]
              initContainers = [
                {
                  name    = "dump"
                  image   = local.yourspotify_mongo_image
                  command = ["/bin/sh", "-ec"]
                  args = [<<-EOT
                    ts="$(date -u +%Y%m%dT%H%M%SZ)"
                    out="/backup/$BACKUP_NAME-$ts.archive.gz"
                    mongodump --host "$MONGO_HOST" --port "$MONGO_PORT" --db "$MONGO_DB" --archive="$out" --gzip
                    sha256sum "$out" > "$out.sha256"
                  EOT
                  ]
                  env = [
                    {
                      name  = "BACKUP_NAME"
                      value = each.value.name
                    },
                    {
                      name  = "MONGO_HOST"
                      value = "${each.value.service}.${each.value.namespace}.svc.cluster.local"
                    },
                    {
                      name  = "MONGO_PORT"
                      value = tostring(each.value.port)
                    },
                    {
                      name  = "MONGO_DB"
                      value = each.value.database
                    }
                  ]
                  volumeMounts = [
                    {
                      name      = "backup"
                      mountPath = "/backup"
                    }
                  ]
                  securityContext = {
                    allowPrivilegeEscalation = false
                    capabilities = {
                      drop = ["ALL"]
                    }
                  }
                }
              ]
              containers = [
                {
                  name    = "upload"
                  image   = local.db_backup_aws_image
                  command = ["/bin/sh", "-ec"]
                  args = [<<-EOT
                    export HOME=/tmp/aws
                    mkdir -p "$HOME/.aws"
                    printf '%s\n' '[default]' 's3 =' '  addressing_style = path' > "$HOME/.aws/config"
                    aws --endpoint-url "$S3_ENDPOINT" s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || \
                      aws --endpoint-url "$S3_ENDPOINT" s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
                    for f in /backup/*; do
                      [ -f "$f" ] || continue
                      aws --endpoint-url "$S3_ENDPOINT" s3api put-object \
                        --bucket "$S3_BUCKET" \
                        --key "$S3_PREFIX/$(basename "$f")" \
                        --body "$f" >/dev/null
                    done
                  EOT
                  ]
                  envFrom = [
                    {
                      secretRef = {
                        name = local.db_backup_s3_secret_names[each.value.namespace]
                      }
                    }
                  ]
                  env = [
                    {
                      name  = "S3_ENDPOINT"
                      value = local.db_backup_s3_endpoint
                    },
                    {
                      name  = "S3_BUCKET"
                      value = local.db_backup_bucket
                    },
                    {
                      name  = "S3_PREFIX"
                      value = "mongo/${each.value.namespace}/${each.value.name}"
                    }
                  ]
                  volumeMounts = [
                    {
                      name      = "backup"
                      mountPath = "/backup"
                    }
                  ]
                  securityContext = {
                    allowPrivilegeEscalation = false
                    capabilities = {
                      drop = ["ALL"]
                    }
                  }
                }
              ]
            }
          }
        }
      }
    }
  }
}

# Frees what retention deletes. On 2026-11-15 the hdd pool filled because
# nothing did: the bucket is versioned, so barman's retention left every
# expired backup behind as a noncurrent version, and the dump jobs never
# deleted anything. Runs after the nightly dumps and CNPG backups. Named
# db-backup-* so the db-backup-job-failed and db-backup-stale alerts cover it.
#
# Only the listed prefixes are touched (capacity-prometheus/ is a one-off
# archive). A current object under cnpg/ is never deleted: barman owns those.
# Dumps are aged by the UTC timestamp in the file name, and the newest dump
# in each directory is kept even when it is older than the retention.
resource "kubernetes_manifest" "db_backup_prune_cronjob" {
  depends_on = [
    kubernetes_secret_v1.db_backup_pruner_s3,
  ]

  manifest = {
    apiVersion = "batch/v1"
    kind       = "CronJob"
    metadata = {
      name      = "db-backup-prune"
      namespace = local.db_backup_prune_namespace
      labels = {
        "aether.shdr.ch/component" = "db-backup"
      }
    }
    spec = {
      schedule                   = "30 5 * * *"
      concurrencyPolicy          = "Forbid"
      successfulJobsHistoryLimit = 3
      failedJobsHistoryLimit     = 2
      jobTemplate = {
        spec = {
          backoffLimit            = 1
          ttlSecondsAfterFinished = 259200
          template = {
            metadata = {
              labels = {
                "aether.shdr.ch/component" = "db-backup"
              }
            }
            spec = {
              restartPolicy      = "Never"
              enableServiceLinks = false
              securityContext = {
                runAsNonRoot = true
                runAsUser    = 65532
                runAsGroup   = 65532
                fsGroup      = 65532

                fsGroupChangePolicy = "OnRootMismatch"

                seccompProfile = {
                  type = "RuntimeDefault"
                }
              }
              containers = [
                {
                  name    = "prune"
                  image   = local.db_backup_aws_image
                  command = ["/bin/sh", "-ec"]
                  args = [<<-EOT
                    export HOME=/tmp/aws AWS_MAX_ATTEMPTS=8 AWS_RETRY_MODE=standard
                    work=/tmp/prune
                    mkdir -p "$HOME/.aws" "$work"
                    printf '%s\n' '[default]' 's3 =' '  addressing_style = path' > "$HOME/.aws/config"
                    cutoff="$(date -u -d "$KEEP_DAYS days ago" +%Y%m%dT%H%M%SZ)"
                    query='[(Versions||`[]`)[?IsLatest==`false`].[`"N"`,VersionId,Key],(DeleteMarkers||`[]`)[].[`"M"`,VersionId,Key],(Versions||`[]`)[?IsLatest==`true`].[`"C"`,VersionId,Key]][]'
                    failed=0
                    # One version listing per <top>/<namespace>/, not per top-level
                    # prefix: the S3 gateway shares a 4 GiB LXC and was OOM-killed on
                    # 2026-11-15 while a single listing of all of cnpg/ ran alongside
                    # the offsite mirror sync.
                    prefixes=""
                    for top in $PRUNE_PREFIXES; do
                      prefixes="$prefixes $(aws --endpoint-url "$S3_ENDPOINT" s3api list-objects-v2 \
                        --bucket "$S3_BUCKET" --prefix "$top" --delimiter / \
                        --output text --query '(CommonPrefixes||`[]`)[].Prefix')"
                    done
                    for prefix in $prefixes; do
                      [ "$prefix" != "None" ] || continue
                      aws --endpoint-url "$S3_ENDPOINT" s3api list-object-versions \
                        --bucket "$S3_BUCKET" --prefix "$prefix" \
                        --output text --query "$query" > "$work/versions.tsv"
                      # N = noncurrent version, M = delete marker, C = current object.
                      awk -v cutoff="$cutoff" -v prefix="$prefix" '
                        BEGIN { FS = "\t"; ts_re = "[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z" }
                        NF != 3 { next }
                        $3 ~ /["\\]/ { unsafe++; next }
                        $1 == "N" { del[++n] = $2 FS $3; noncurrent++; next }
                        $1 == "M" { del[++n] = $2 FS $3; markers++; next }
                        $1 == "C" {
                          current++
                          if ($3 ~ /^cnpg\//) next
                          file = $3; sub(/.*\//, "", file)
                          if (!match(file, ts_re)) next
                          ts = substr(file, RSTART, RLENGTH)
                          dir = $3; sub(/\/[^\/]*$/, "", dir)
                          dump_ts[++m] = ts; dump_dir[m] = dir; dump_row[m] = $2 FS $3
                          if (ts > newest[dir]) newest[dir] = ts
                        }
                        END {
                          for (i = 1; i <= m; i++)
                            if (dump_ts[i] < cutoff && dump_ts[i] != newest[dump_dir[i]]) { del[++n] = dump_row[i]; old_dumps++ }
                          for (i = 1; i <= n; i++) print del[i]
                          printf "%s current=%d noncurrent=%d markers=%d old_dumps=%d unsafe_keys=%d\n", prefix, current, noncurrent, markers, old_dumps, unsafe > "/dev/stderr"
                          if (unsafe > 0) exit 3
                        }
                      ' "$work/versions.tsv" > "$work/delete.tsv" || failed=1
                      rm -f "$work"/batch.*
                      split -l 500 "$work/delete.tsv" "$work/batch."
                      for batch in "$work"/batch.*; do
                        [ -f "$batch" ] || continue
                        awk 'BEGIN { FS = "\t"; printf "{\"Quiet\":true,\"Objects\":[" }
                          { printf "%s{\"Key\":\"%s\",\"VersionId\":\"%s\"}", (NR > 1 ? "," : ""), $2, $1 }
                          END { printf "]}" }' "$batch" > "$work/delete.json"
                        errors="$(aws --endpoint-url "$S3_ENDPOINT" s3api delete-objects \
                          --bucket "$S3_BUCKET" --delete "file://$work/delete.json" \
                          --output text --query 'length(Errors||`[]`)')"
                        if [ "$errors" != "0" ]; then
                          echo "$prefix: $errors deletions failed in one batch" >&2
                          failed=1
                        fi
                      done
                    done
                    exit "$failed"
                  EOT
                  ]
                  envFrom = [
                    {
                      secretRef = {
                        name = kubernetes_secret_v1.db_backup_pruner_s3.metadata[0].name
                      }
                    }
                  ]
                  env = [
                    {
                      name  = "S3_ENDPOINT"
                      value = local.db_backup_s3_endpoint
                    },
                    {
                      name  = "S3_BUCKET"
                      value = local.db_backup_bucket
                    },
                    {
                      name  = "PRUNE_PREFIXES"
                      value = join(" ", [for prefix in local.db_backup_prune_prefixes : "${prefix}/"])
                    },
                    {
                      name  = "KEEP_DAYS"
                      value = tostring(local.db_backup_retention_days)
                    }
                  ]
                  resources = {
                    requests = { cpu = "50m", memory = "256Mi" }
                    limits   = { cpu = "1", memory = "2Gi" }
                  }
                  securityContext = {
                    allowPrivilegeEscalation = false
                    capabilities = {
                      drop = ["ALL"]
                    }
                  }
                }
              ]
            }
          }
        }
      }
    }
  }
}
