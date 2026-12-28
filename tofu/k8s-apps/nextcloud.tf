# =============================================================================
# Nextcloud — Self-hosted Drive (NFS-backed)
# =============================================================================
# Stack:
#   - nextcloud-server   (Apache + PHP-FPM, Apache image)
#   - nextcloud-cron     (background job runner; cron.sh every 5m)
#   - postgres           (StatefulSet, RBD-backed)
#   - redis              (Deployment, no persistence; file lock + cache)
# Storage:
#   - user files       -> NFS (/mnt/hdd/data/nextcloud on smith) — real filenames
#   - postgres data    -> ceph-rbd (20Gi)
#   - app dir (/var/www/html: php code, custom_apps, skeleton)
#                      -> ceph-rbd (5Gi)
#
# Required out-of-band setup:
#   1. Create /mnt/hdd/data/nextcloud on the smith NFS host and export it
#      (same pattern as /mnt/hdd/data/immich)
#   2. After first deploy: the nextcloud-oidc-bootstrap Job registers Keycloak
#      as a user_oidc provider automatically
#
# Logs: errorlog stream -> stdout, captured by Loki via the OTel collector
# pattern that already runs on the cluster.

locals {
  nextcloud_namespace     = "nextcloud"
  nextcloud_host          = "nextcloud.shdr.ch"
  nextcloud_internal_host = "nextcloud.home.shdr.ch"
  nextcloud_hosts         = [local.nextcloud_host, local.nextcloud_internal_host]
  nextcloud_config = templatefile("${path.module}/nextcloud_config.php.tftpl", {
    host          = local.nextcloud_host
    internal_host = local.nextcloud_internal_host
    service_host  = "nextcloud-server.${local.nextcloud_namespace}.svc.cluster.local"
  })
  nextcloud_config_hash    = substr(sha256(local.nextcloud_config), 0, 12)
  nextcloud_opcache_config = <<-INI
    opcache.enable=1
    opcache.enable_cli=0
    opcache.memory_consumption=256
    opcache.interned_strings_buffer=32
    opcache.max_accelerated_files=20000
    opcache.validate_timestamps=0
    opcache.save_comments=1
    opcache.jit=0
    opcache.jit_buffer_size=0
  INI
  nextcloud_opcache_hash   = substr(sha256(local.nextcloud_opcache_config), 0, 12)

  # Envoy keeps its upstream connections open, and each idle keep-alive
  # connection pins one prefork worker for KeepAliveTimeout (5 s). A page load
  # opens about 60 at once, so with the stock 5 spare workers requests queued
  # behind the one-step-per-second spawn ramp for up to 6 s. 60 parallel
  # keep-alive requests against this image: p50 4.8 s stock, 29 ms with this.
  nextcloud_apache_config = <<-CONF
    KeepAlive Off
    <IfModule mpm_prefork_module>
        StartServers 16
        MinSpareServers 16
        MaxSpareServers 32
    </IfModule>
  CONF
  nextcloud_apache_hash   = substr(sha256(local.nextcloud_apache_config), 0, 12)

  # 34.0.7 includes the Debian Brotli fix for CVE-2026-111497.
  nextcloud_server_image   = "nextcloud:34.0.7-apache@sha256:1c9c5168f00386ed5f80952630e7d5dccffa5e4f4f1005ffca1fc8f43ef2f911"
  nextcloud_postgres_image = "postgres:16-alpine"
  nextcloud_redis_image    = "redis:7-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe" # digest of the running pod (status imageID), pinned 2026-12-04; move tag and digest together

  # Must track the version baked into nextcloud_server_image. The install-state
  # Secret writes this into /var/www/html/config/install-state.config.php; if it
  # drifts behind the image, nextcloud goes into upgrade-required mode on every
  # pod start and the bootstrap Jobs error with "Nextcloud or one of the apps
  # require upgrade". Bump in lockstep with nextcloud_server_image.
  nextcloud_installed_version = "34.0.7.2"

  nextcloud_server_port   = 80
  nextcloud_postgres_port = 5432
  nextcloud_redis_port    = 6379

  nextcloud_db_name      = "nextcloud"
  nextcloud_db_user      = "nextcloud"
  nextcloud_cnpg_cluster = "nextcloud-cnpg"
  nextcloud_cnpg_user    = "oc_admin"
  nextcloud_db_host      = "${local.nextcloud_cnpg_cluster}-rw.${local.nextcloud_namespace}.svc.cluster.local"
  # Shell prelude for the server and the task worker. The shell is PID 1. It runs
  # each command in the background, so a stop signal reaches its trap at once.
  # WINCH is the stop signal of the Apache image.
  nextcloud_prepare_script = <<-EOT
    set -eu
    child=
    stop() {
      trap '' TERM WINCH
      if [ -n "$child" ]; then
        kill -TERM "$child" 2>/dev/null || true
        wait "$child" || true
      fi
      exit 0
    }
    trap stop TERM WINCH
    run() {
      "$@" &
      child=$!
      status=0
      wait "$child" || status=$?
      child=
      return "$status"
    }
    # Excludes match the mount points; /config is NOT excluded because
    # the image-stock config dir (CAN_INSTALL, .htaccess, .sample.php)
    # ensures /var/www/html/config is www-data-writable. Our secret
    # subPath mount of nextcloud-k8s.config.php overlays cleanly.
    run rsync -rlDog --chown=www-data:www-data \
      --exclude=/data/ \
      --exclude=/custom_apps/ --exclude=/themes/ \
      /usr/src/nextcloud/ /var/www/html/
    run install -d -o www-data -g www-data /var/www/html/themes
  EOT

  # Exits 0 on a successful PostgreSQL login. Exits 3 when the libpq error
  # matches a transient outage class: DNS failure, connection refusal, timeout,
  # unreachable host or unreachable network, connection reset or unexpected
  # close, or server startup, shutdown, not accepting connections, or recovery
  # mode. Exits 1 on authentication rejection and any other reached-server or
  # runtime error. SQLSTATE 08006 covers both classes, so the libpq message of
  # this connection decides. It never prints the message.
  nextcloud_db_probe = <<-EOT
    try {
      $merged = [];
      $files = glob("/var/www/html/config/*.config.php");
      if (is_file("/var/www/html/config/config.php")) {
        array_unshift($files, "/var/www/html/config/config.php");
      }
      foreach ($files as $file) {
        $CONFIG = [];
        require $file;
        $merged = array_merge($merged, $CONFIG);
      }
      [$host, $port] = array_pad(explode(":", $merged["dbhost"], 2), 2, $merged["dbport"] ?? "");
      $port = $port ?: "5432";
      new PDO(
        "pgsql:host=$host;port=$port;dbname=" . $merged["dbname"],
        $merged["dbuser"],
        $merged["dbpassword"],
        [PDO::ATTR_TIMEOUT => 5]
      );
    } catch (PDOException $e) {
      $unreachable = "/could not translate host name|Connection refused|Connection timed out|timeout expired"
        . "|No route to host|Host is unreachable|Network is unreachable|Connection reset by peer"
        . "|server closed the connection unexpectedly"
        . "|the database system is (starting up|shutting down|(not yet |not )accepting connections|in recovery mode)/";
      exit(preg_match($unreachable, $e->getMessage()) ? 3 : 1);
    } catch (Throwable $e) {
      exit(1);
    }
  EOT

  nextcloud_install_state_config = templatefile("${path.module}/nextcloud_install_state.config.php.tftpl", {
    passwordsalt = local.secrets["nextcloud.passwordsalt"]
    secret       = local.secrets["nextcloud.secret"]
    instanceid   = local.secrets["nextcloud.instanceid"]
    dbname       = local.nextcloud_db_name
    # Trailing dot: an absolute name skips the ndots:5 search-list lookups
    # that precede every connection (connect + select 1: 13.7 ms -> 10.0 ms).
    dbhost     = "${local.nextcloud_db_host}."
    dbuser     = local.nextcloud_cnpg_user
    dbpassword = random_password.nextcloud_postgres_password.result
    version    = local.nextcloud_installed_version
  })
  nextcloud_install_state_hash = substr(sha256(local.nextcloud_install_state_config), 0, 12)

  nextcloud_nfs_share = "/mnt/hdd/data/nextcloud"

  nextcloud_oidc_provider_id = "keycloak"
  nextcloud_oidc_scope       = "openid email profile roles"
  # 8.11.0 resolves existing users by (provider_id, sub), preserving their
  # account IDs when unique-uid is disabled to keep group IDs literal.
  nextcloud_oidc_min_version = "8.11.0"
  nextcloud_oidc_bootstrap_hash = nonsensitive(substr(sha256(join("|", [
    local.nextcloud_oidc_provider_id,
    local.oidc_issuer_url,
    "nextcloud",
    local.nextcloud_oauth_client_secret,
    local.nextcloud_oidc_scope,
    "preferred_username",
    "roles",
    "^(admin|nextcloud-user)$",
    "0",
    local.nextcloud_oidc_min_version,
    "literal-groups-bootstrap-v2",
  ])), 0, 12))

  nextcloud_ai_litellm_url   = "http://litellm.litellm.svc.cluster.local:4000/v1"
  nextcloud_ai_default_model = "aether/mistral-5-nano"
  nextcloud_ai_bootstrap_hash = nonsensitive(substr(sha256(join("|", [
    local.nextcloud_ai_litellm_url,
    local.nextcloud_ai_default_model,
    local.secrets["litellm.virtual_keys.nextcloud"],
    "assistant=1",
    "free_prompt_picker=1",
    "text_to_image_picker=0",
    "speech_to_text_picker=0",
    "context_chat=2", # no longer installed; kept so this edit does not replace the finished Job
  ])), 0, 12))

  # The nextcloud-mcp sidecar in the LiteLLM pod (litellm.tf) signs in as
  # Shedrach's own account with an app password, so Orion sees everything he
  # does. The account predates `--unique-uid=0`, so its id is the hashed one.
  nextcloud_mcp_uid        = "f843d136dcb36f7fbf3699c26ae9dfaa12d8d0637ca9ee4335f1da1c1264b02a"
  nextcloud_mcp_token_name = "orion-mcp (litellm nextcloud-mcp)"
  # Calendar and Contacts give the DAV data a web UI; Tasks shows the todos
  # the MCP calendar tools write.
  nextcloud_mcp_apps = ["calendar", "contacts", "tasks"]
  nextcloud_mcp_bootstrap_hash = nonsensitive(substr(sha256(join("|", [
    local.nextcloud_mcp_uid,
    local.nextcloud_mcp_token_name,
    random_password.nextcloud_mcp_app_password.result,
    join(",", local.nextcloud_mcp_apps),
  ])), 0, 12))

  # Custom CSS (theming_customcss app). The upstream stylesheet is vendored
  # verbatim; local changes go in overrides.css, which loads after it.
  # lionfish2/Nextcloud-CSS-Redesign @ 2125fdc1 (MIT, unmaintained upstream).
  nextcloud_theme_css = join("\n", [
    file("${path.module}/nextcloud_theme/lionfish2-v2.min.css"),
    file("${path.module}/nextcloud_theme/overrides.css"),
  ])
  # The stylesheet is drawn for these two theming colours and no background image.
  nextcloud_theme_primary_color    = "#0071E3"
  nextcloud_theme_background_color = "#000000"
  nextcloud_theme_hash = substr(sha256(join("|", [
    local.nextcloud_theme_css,
    local.nextcloud_theme_primary_color,
    local.nextcloud_theme_background_color,
  ])), 0, 12)

  nextcloud_server_labels = { app = "nextcloud-server" }
  nextcloud_cron_labels   = { app = "nextcloud-cron" }
  nextcloud_task_worker_labels = {
    app = "nextcloud-task-worker"
  }
  nextcloud_postgres_labels = { app = "nextcloud-postgres" }
  nextcloud_redis_labels    = { app = "nextcloud-redis" }
}

# =============================================================================
# Namespace
# =============================================================================


# =============================================================================
# Secrets
# =============================================================================

resource "random_password" "nextcloud_postgres_password" {
  length  = 32
  special = false
}

resource "random_password" "nextcloud_admin_password" {
  length  = 24
  special = false
}

# Nextcloud rejects app passwords shorter than 22 characters.
resource "random_password" "nextcloud_mcp_app_password" {
  length  = 40
  special = false
}

# The same app password as an HTTP Basic value, for the `orion` agent's
# internal `nextcloud_files` http grant (Orion chart values; egress in
# daimyo.tf): the Daimyo sidecar sends it to Nextcloud's WebDAV when a
# nextcloud tool call carries a workspace file, so whole files move as bytes.
# No new credential: it is the account and app password the nextcloud-mcp
# sidecar already signs in with, so rotating that password rotates this too.
resource "vault_kv_secret_v2" "daimyo_orion_nextcloud_files" {
  mount = "kv"
  name  = "orgs/personal/nextcloud-files"

  data_json = jsonencode({
    basic = base64encode("${local.nextcloud_mcp_uid}:${random_password.nextcloud_mcp_app_password.result}")
  })
}

resource "kubernetes_secret_v1" "nextcloud_postgres" {

  metadata {
    name      = "nextcloud-postgres"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    POSTGRES_DB          = local.nextcloud_db_name
    POSTGRES_USER        = local.nextcloud_db_user
    POSTGRES_PASSWORD    = random_password.nextcloud_postgres_password.result
    POSTGRES_INITDB_ARGS = "--data-checksums"
  }

  type = "Opaque"
}

# Bootstrap admin — Nextcloud's installer reads NEXTCLOUD_ADMIN_USER/PASSWORD
# on first run only. After install, this secret is unused; rotate by changing
# the admin password inside the Nextcloud UI (not by re-applying tofu).
resource "kubernetes_secret_v1" "nextcloud_admin" {

  metadata {
    name      = "nextcloud-admin"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    NEXTCLOUD_ADMIN_USER     = "admin"
    NEXTCLOUD_ADMIN_PASSWORD = random_password.nextcloud_admin_password.result
  }

  type = "Opaque"

  lifecycle {
    ignore_changes = [data]
  }
}

# Supplemental Nextcloud config — merged at runtime as nextcloud-k8s.config.php.

# auto-generated config so settings stay declarative across image upgrades.
resource "kubernetes_secret_v1" "nextcloud_config" {
  depends_on = [
    random_password.nextcloud_postgres_password,
  ]

  metadata {
    name      = "nextcloud-config"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    "nextcloud-k8s.config.php" = local.nextcloud_config
  }

  type = "Opaque"
}

# Install-state Secret — values that nextcloud's installer wrote to config.php
# at first install (instanceid, secret, passwordsalt) plus the DB credentials
# the running instance actually uses. Kept separate from nextcloud-config so
# rotation of the supplemental config never touches these values. Mounted as
# /var/www/html/config/install-state.config.php in every nextcloud pod.
resource "kubernetes_secret_v1" "nextcloud_install_state" {

  metadata {
    name      = "nextcloud-install-state"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    "install-state.config.php" = local.nextcloud_install_state_config
  }

  type = "Opaque"
}

# OIDC provider config consumed by the post-install Job.
# Re-runs upsert the existing provider without changing its ID or UID claim.
resource "kubernetes_secret_v1" "nextcloud_oidc" {

  metadata {
    name      = "nextcloud-oidc"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    PROVIDER_ID     = local.nextcloud_oidc_provider_id
    DISPLAY_NAME    = "Aether"
    CLIENT_ID       = "nextcloud"
    CLIENT_SECRET   = local.nextcloud_oauth_client_secret
    DISCOVERY_URL   = "${local.oidc_issuer_url}/.well-known/openid-configuration"
    SCOPE           = local.nextcloud_oidc_scope
    UNIQUE_UID_ATTR = "preferred_username"
  }

  type = "Opaque"
}

# LiteLLM virtual key used by Nextcloud Assistant's OpenAI-compatible provider.
resource "kubernetes_secret_v1" "nextcloud_ai" {

  metadata {
    name      = "nextcloud-ai"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    LITELLM_API_KEY = local.secrets["litellm.virtual_keys.nextcloud"]
  }

  type = "Opaque"
}

resource "kubernetes_secret_v1" "nextcloud_mcp" {

  metadata {
    name      = "nextcloud-mcp"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    MCP_APP_PASSWORD = random_password.nextcloud_mcp_app_password.result
  }

  type = "Opaque"
}

resource "kubernetes_config_map_v1" "nextcloud_theme" {

  metadata {
    name      = "nextcloud-theme"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    "custom.css" = local.nextcloud_theme_css
  }
}

# =============================================================================
# PVCs
# =============================================================================

resource "kubernetes_persistent_volume_claim_v1" "nextcloud_postgres_data" {

  metadata {
    name      = "nextcloud-postgres-data"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

    resources {
      requests = { storage = "20Gi" }
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

# Small persistent volume for App Store installs only. Bundled apps live in
# the container image at /var/www/html/apps and are read-only; user-installed
# apps land here and are referenced via apps_paths in nextcloud_config.
resource "kubernetes_persistent_volume_claim_v1" "nextcloud_custom_apps" {

  metadata {
    name      = "nextcloud-custom-apps"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

    resources {
      requests = { storage = "5Gi" }
    }
  }
}

# NFS-backed data directory — user files stored at real paths so the share is
# browsable directly from any NFS client (same pattern as immich_library).
# Create /mnt/hdd/data/nextcloud on smith before first apply.
resource "kubernetes_persistent_volume_v1" "nextcloud_data" {

  metadata {
    name = "nextcloud-data"
  }

  spec {
    capacity = { storage = "2Ti" }

    access_modes                     = ["ReadWriteMany"]
    persistent_volume_reclaim_policy = "Retain"
    storage_class_name               = local.platform_cfg.storage_class_nfs_hdd

    persistent_volume_source {
      csi {
        driver        = "nfs.csi.k8s.io"
        volume_handle = "nextcloud-data"
        read_only     = false
        volume_attributes = {
          server = local.nfs_server_ip
          share  = local.nextcloud_nfs_share
        }
      }
    }

    mount_options = ["nfsvers=4.1", "hard", "nointr"]
  }
}

resource "kubernetes_persistent_volume_claim_v1" "nextcloud_data" {
  depends_on = [kubernetes_persistent_volume_v1.nextcloud_data]

  metadata {
    name      = "nextcloud-data"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    access_modes       = ["ReadWriteMany"]
    storage_class_name = local.platform_cfg.storage_class_nfs_hdd
    volume_name        = kubernetes_persistent_volume_v1.nextcloud_data.metadata[0].name

    resources {
      requests = { storage = "2Ti" }
    }
  }
}

# =============================================================================
# Postgres
# =============================================================================

resource "kubernetes_service_v1" "nextcloud_postgres" {

  metadata {
    name      = "nextcloud-postgres"
    namespace = local.namespaces["nextcloud"]
    labels    = local.nextcloud_postgres_labels
  }

  spec {
    selector = local.nextcloud_postgres_labels

    port {
      port        = local.nextcloud_postgres_port
      target_port = local.nextcloud_postgres_port
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }
}

# =============================================================================
# Redis (cache + distributed lock; no persistence required)
# =============================================================================

resource "kubernetes_deployment_v1" "nextcloud_redis" {

  metadata {
    name      = "nextcloud-redis"
    namespace = local.namespaces["nextcloud"]
    labels    = local.nextcloud_redis_labels
  }

  spec {
    replicas = 1

    selector {
      match_labels = local.nextcloud_redis_labels
    }

    template {
      metadata {
        labels = local.nextcloud_redis_labels
      }

      spec {
        # No container here calls the Kubernetes API; do not mount a token.
        automount_service_account_token = false

        container {
          name  = "redis"
          image = local.nextcloud_redis_image

          args = ["--save", "", "--appendonly", "no"]

          port {
            container_port = local.nextcloud_redis_port
          }

          readiness_probe {
            exec {
              command = ["redis-cli", "ping"]
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          liveness_probe {
            exec {
              command = ["redis-cli", "ping"]
            }
            initial_delay_seconds = 15
            period_seconds        = 20
          }

          resources {
            requests = {
              cpu    = "30m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "300m"
              memory = "256Mi"
            }
          }
        }
      }
    }
  }


  lifecycle {
    ignore_changes = [
      # Kyverno owns priorityClassName via namespace-tier defaulting.
      spec[0].template[0].spec[0].priority_class_name,
      # Preserve operator-requested restarts without causing a second rollout.
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],
    ]
  }
}

resource "kubernetes_service_v1" "nextcloud_redis" {
  depends_on = [kubernetes_deployment_v1.nextcloud_redis]

  metadata {
    name      = "nextcloud-redis"
    namespace = local.namespaces["nextcloud"]
    labels    = local.nextcloud_redis_labels
  }

  spec {
    selector = local.nextcloud_redis_labels

    port {
      port        = local.nextcloud_redis_port
      target_port = local.nextcloud_redis_port
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }
}

# =============================================================================
# Server (Apache + PHP-FPM)
# =============================================================================

resource "kubernetes_deployment_v1" "nextcloud_server" {
  depends_on = [
    kubernetes_service_v1.nextcloud_postgres,
    kubernetes_service_v1.nextcloud_redis,
    kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps,
    kubernetes_secret_v1.nextcloud_admin,
    kubernetes_secret_v1.nextcloud_config,
  ]

  metadata {
    name      = "nextcloud-server"
    namespace = local.namespaces["nextcloud"]
    labels    = local.nextcloud_server_labels
  }

  spec {
    replicas = 1

    # PHP-FPM + Apache image cannot be safely run with multiple replicas
    # against the same RBD PVC; rolling updates also confuse the installer.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.nextcloud_server_labels
    }

    template {
      metadata {
        labels = local.nextcloud_server_labels
        annotations = {
          "aether.shdr.ch/config-hash"        = local.nextcloud_config_hash
          "aether.shdr.ch/install-state-hash" = local.nextcloud_install_state_hash
          "aether.shdr.ch/opcache-hash"       = local.nextcloud_opcache_hash
          "aether.shdr.ch/apache-hash"        = local.nextcloud_apache_hash
        }
      }

      spec {
        # No container here calls the Kubernetes API; do not mount a token.
        automount_service_account_token = false

        termination_grace_period_seconds = 120

        container {
          name  = "nextcloud"
          image = local.nextcloud_server_image

          # /var/www/html is no longer a PVC mount — the container's overlay
          # FS gets a fresh copy of the PHP code from /usr/src/nextcloud on
          # every pod start. Mount points (data, config, custom_apps, themes)
          # are excluded so the rsync doesn't stomp our persistent volumes.
          command = ["/bin/sh", "-c", <<-EOT
            ${local.nextcloud_prepare_script}
            occ() { run runuser -u www-data -- php /var/www/html/occ "$@"; }
            database_unreachable() {
              probe=0
              run timeout -k 5 10 runuser -u www-data -- php -d display_errors=0 -r "$NEXTCLOUD_DB_PROBE" || probe=$?
              # 3: the probe found no database. 124 and 137: the probe hung.
              case "$probe" in 3 | 124 | 137) return 0 ;; *) return 1 ;; esac
            }
            # Bundled apps can require migrations even when the core version matches.
            # This single Recreate server owns upgrades. The command is a no-op when current.
            # occ writes straight to the container log, so its errors stay there.
            while true; do
              failed=0
              occ upgrade --no-interaction || failed=$?
              if [ "$failed" -eq 0 ]; then occ status --exit-code || failed=$?; fi
              if [ "$failed" -eq 0 ]; then break; fi
              if ! database_unreachable; then
                echo "startup: occ exited $failed and this is not a database outage; stopping" >&2
                exit "$failed"
              fi
              echo "startup: occ exited $failed and the database is unreachable; waiting" >&2
              run sleep 5
              while database_unreachable; do
                echo "startup: database still unreachable; waiting" >&2
                run sleep 5
              done
              echo "startup: database answers again; retrying" >&2
            done
            exec apache2-foreground
          EOT
          ]

          env {
            name  = "NEXTCLOUD_DB_PROBE"
            value = local.nextcloud_db_probe
          }

          port {
            container_port = local.nextcloud_server_port
            name           = "http"
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.nextcloud_postgres.metadata[0].name
            }
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.nextcloud_admin.metadata[0].name
            }
          }

          # NEXTCLOUD_TRUSTED_DOMAINS is also enforced via config.php; we set
          # it here so the installer's first-run autoconfig has the value.
          env {
            name  = "NEXTCLOUD_TRUSTED_DOMAINS"
            value = join(" ", local.nextcloud_hosts)
          }

          env {
            name  = "POSTGRES_HOST"
            value = local.nextcloud_db_host
          }

          # The image's redis.config.php sets redis.host from this variable
          # and loads after nextcloud-k8s.config.php, so this value is the
          # host PHP uses. Trailing dot: see nextcloud_config.php.tftpl.
          env {
            name  = "REDIS_HOST"
            value = "nextcloud-redis.${local.nextcloud_namespace}.svc.cluster.local."
          }

          env {
            name  = "OVERWRITEPROTOCOL"
            value = "https"
          }

          env {
            name  = "PHP_MEMORY_LIMIT"
            value = "1024M"
          }

          env {
            name  = "PHP_UPLOAD_LIMIT"
            value = "16G"
          }

          volume_mount {
            name       = "custom-apps"
            mount_path = "/var/www/html/custom_apps"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/www/html/data"
          }

          volume_mount {
            name       = "config"
            mount_path = "/var/www/html/config/nextcloud-k8s.config.php"
            sub_path   = "nextcloud-k8s.config.php"
          }

          # Hand-managed Secret with the pre-existing install state
          # (passwordsalt, secret, instanceid, dbpassword) recovered from
          # the legacy app PVC. TODO codify into tofu (see task #9).
          volume_mount {
            name       = "install-state"
            mount_path = "/var/www/html/config/install-state.config.php"
            sub_path   = "install-state.config.php"
            read_only  = true
          }

          readiness_probe {
            http_get {
              path = "/status.php"
              port = local.nextcloud_server_port
              http_header {
                name  = "Host"
                value = local.nextcloud_host
              }
            }
            initial_delay_seconds = 60
            period_seconds        = 15
            failure_threshold     = 6
            timeout_seconds       = 5
          }

          # status.php answers 500 while the database is down, so only readiness
          # uses it. TCP proves a listener, not a healthy application.
          startup_probe {
            tcp_socket {
              port = local.nextcloud_server_port
            }
            period_seconds    = 10
            failure_threshold = 60
            timeout_seconds   = 5
          }

          liveness_probe {
            tcp_socket {
              port = local.nextcloud_server_port
            }
            initial_delay_seconds = 120
            period_seconds        = 30
            failure_threshold     = 5
            timeout_seconds       = 5
          }

          # CephFS via ceph-fuse pays a metadata roundtrip per stat/open, which
          # is the worst case for PHP's `require_once` fan-out. OPcache caches
          # compiled bytecode in shared memory and (with validate_timestamps=0)
          # stops touching the filesystem after warmup. To pick up code changes
          # after a Nextcloud upgrade you have to restart the pod.
          volume_mount {
            name       = "opcache"
            mount_path = "/usr/local/etc/php/conf.d/zz-nextcloud-opcache.ini"
            sub_path   = "zz-nextcloud-opcache.ini"
          }

          volume_mount {
            name       = "apache"
            mount_path = "/etc/apache2/conf-enabled/zz-aether-tuning.conf"
            sub_path   = "zz-aether-tuning.conf"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "768Mi"
            }
            limits = {
              cpu    = "2"
              memory = "4Gi"
            }
          }
        }

        volume {
          name = "custom-apps"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps.metadata[0].name
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_data.metadata[0].name
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_config.metadata[0].name
            items {
              key  = "nextcloud-k8s.config.php"
              path = "nextcloud-k8s.config.php"
            }
          }
        }

        volume {
          name = "install-state"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_install_state.metadata[0].name
            items {
              key  = "install-state.config.php"
              path = "install-state.config.php"
            }
          }
        }

        volume {
          name = "opcache"
          config_map {
            name = kubernetes_config_map_v1.nextcloud_opcache.metadata[0].name
          }
        }

        volume {
          name = "apache"
          config_map {
            name = kubernetes_config_map_v1.nextcloud_apache.metadata[0].name
          }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_config_map_v1" "nextcloud_opcache" {

  metadata {
    name      = "nextcloud-opcache"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    "zz-nextcloud-opcache.ini" = local.nextcloud_opcache_config
  }
}

resource "kubernetes_config_map_v1" "nextcloud_apache" {

  metadata {
    name      = "nextcloud-apache"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    "zz-aether-tuning.conf" = local.nextcloud_apache_config
  }
}

resource "kubernetes_service_v1" "nextcloud_server" {
  depends_on = [kubernetes_deployment_v1.nextcloud_server]

  metadata {
    name      = "nextcloud-server"
    namespace = local.namespaces["nextcloud"]
    labels    = local.nextcloud_server_labels
  }

  spec {
    selector = local.nextcloud_server_labels

    port {
      port        = local.nextcloud_server_port
      target_port = local.nextcloud_server_port
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }
}

# =============================================================================
# Cron (Nextcloud background jobs)
# =============================================================================
# Runs cron.sh every 5 minutes inside the same image as the server, sharing
# the app PVC. Nextcloud admin > Basic Settings should be set to "Cron"
# (default, but worth knowing) so that scheduled tasks run via this loop.

resource "kubernetes_deployment_v1" "nextcloud_cron" {
  depends_on = [kubernetes_deployment_v1.nextcloud_server]

  metadata {
    name      = "nextcloud-cron"
    namespace = local.namespaces["nextcloud"]
    labels    = local.nextcloud_cron_labels
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.nextcloud_cron_labels
    }

    template {
      metadata {
        labels = local.nextcloud_cron_labels
        annotations = {
          "aether.shdr.ch/config-hash"        = local.nextcloud_config_hash
          "aether.shdr.ch/install-state-hash" = local.nextcloud_install_state_hash
        }
      }

      spec {
        # No container here calls the Kubernetes API; do not mount a token.
        automount_service_account_token = false

        # Co-locate with the server pod so we can share the RWO custom-apps
        # PVC. RWO mounts a single node; pod affinity keeps us there.
        affinity {
          pod_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "app"
                  operator = "In"
                  values   = [local.nextcloud_server_labels.app]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }

        container {
          name  = "cron"
          image = local.nextcloud_server_image

          # Override the Apache entrypoint to populate /var/www/html with PHP
          # code (no longer on a PVC) and then run the built-in cron loop.
          command = ["/bin/sh", "-c", <<-EOT
            set -eu
            # Excludes match the mount points; /config is NOT excluded because
            # the image-stock config dir (CAN_INSTALL, .htaccess, .sample.php)
            # ensures /var/www/html/config is www-data-writable. Our secret
            # subPath mount of nextcloud-k8s.config.php overlays cleanly.
            rsync -rlDog --chown=www-data:www-data \
              --exclude=/data/ \
              --exclude=/custom_apps/ --exclude=/themes/ \
              /usr/src/nextcloud/ /var/www/html/
            install -d -o www-data -g www-data /var/www/html/themes
            # The OnlyOffice connector stores the first failed availability
            # check as settings_error and hides the editors; its own cron job
            # skips while that is set, so the error never clears. Re-run the
            # check so the editors come back after a Caddy or Document Server
            # blip.
            echo '*/15 * * * * php /var/www/html/occ onlyoffice:documentserver --check >/dev/null 2>&1' \
              >> /var/spool/cron/crontabs/www-data
            exec /cron.sh
          EOT
          ]

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.nextcloud_postgres.metadata[0].name
            }
          }

          env {
            name  = "POSTGRES_HOST"
            value = local.nextcloud_db_host
          }

          env {
            name  = "REDIS_HOST"
            value = "nextcloud-redis.${local.nextcloud_namespace}.svc.cluster.local."
          }

          volume_mount {
            name       = "custom-apps"
            mount_path = "/var/www/html/custom_apps"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/www/html/data"
          }

          volume_mount {
            name       = "config"
            mount_path = "/var/www/html/config/nextcloud-k8s.config.php"
            sub_path   = "nextcloud-k8s.config.php"
          }

          # Hand-managed Secret with the pre-existing install state
          # (passwordsalt, secret, instanceid, dbpassword) recovered from
          # the legacy app PVC. TODO codify into tofu (see task #9).
          volume_mount {
            name       = "install-state"
            mount_path = "/var/www/html/config/install-state.config.php"
            sub_path   = "install-state.config.php"
            read_only  = true
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }
        }

        volume {
          name = "custom-apps"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps.metadata[0].name
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_data.metadata[0].name
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_config.metadata[0].name
            items {
              key  = "nextcloud-k8s.config.php"
              path = "nextcloud-k8s.config.php"
            }
          }
        }

        volume {
          name = "install-state"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_install_state.metadata[0].name
            items {
              key  = "install-state.config.php"
              path = "install-state.config.php"
            }
          }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

# Dedicated worker for synchronous TaskProcessing providers, including
# Nextcloud Assistant. Without this, chat tasks can sit scheduled until a
# generic background job happens to execute the queue.
resource "kubernetes_deployment_v1" "nextcloud_task_worker" {
  depends_on = [kubernetes_deployment_v1.nextcloud_server]

  metadata {
    name      = "nextcloud-task-worker"
    namespace = local.namespaces["nextcloud"]
    labels    = local.nextcloud_task_worker_labels
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.nextcloud_task_worker_labels
    }

    template {
      metadata {
        labels = local.nextcloud_task_worker_labels
        annotations = {
          "aether.shdr.ch/config-hash"        = local.nextcloud_config_hash
          "aether.shdr.ch/install-state-hash" = local.nextcloud_install_state_hash
        }
      }

      spec {
        # No container here calls the Kubernetes API; do not mount a token.
        automount_service_account_token = false

        # Co-locate with the server pod for RWO custom-apps PVC sharing.
        affinity {
          pod_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "app"
                  operator = "In"
                  values   = [local.nextcloud_server_labels.app]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }

        container {
          name  = "worker"
          image = local.nextcloud_server_image

          command = ["/bin/sh", "-c", <<-EOT
            ${local.nextcloud_prepare_script}
            cd /var/www/html
            while true; do
              failed=0
              run runuser -u www-data -- php occ taskprocessing:worker --timeout=300 --interval=1 || failed=$?
              if [ "$failed" -ne 0 ]; then
                echo "task worker: occ exited $failed; retrying in 5 s" >&2
                run sleep 5
              else
                run sleep 1
              fi
            done
          EOT
          ]

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }

          volume_mount {
            name       = "custom-apps"
            mount_path = "/var/www/html/custom_apps"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/www/html/data"
          }

          volume_mount {
            name       = "config"
            mount_path = "/var/www/html/config/nextcloud-k8s.config.php"
            sub_path   = "nextcloud-k8s.config.php"
          }

          # Hand-managed Secret with the pre-existing install state
          # (passwordsalt, secret, instanceid, dbpassword) recovered from
          # the legacy app PVC. TODO codify into tofu (see task #9).
          volume_mount {
            name       = "install-state"
            mount_path = "/var/www/html/config/install-state.config.php"
            sub_path   = "install-state.config.php"
            read_only  = true
          }
        }

        volume {
          name = "custom-apps"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps.metadata[0].name
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_data.metadata[0].name
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_config.metadata[0].name
            items {
              key  = "nextcloud-k8s.config.php"
              path = "nextcloud-k8s.config.php"
            }
          }
        }

        volume {
          name = "install-state"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_install_state.metadata[0].name
            items {
              key  = "install-state.config.php"
              path = "install-state.config.php"
            }
          }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

# =============================================================================
# Post-install OIDC bootstrap
# =============================================================================
# Idempotent Job: enables the `user_oidc` app and upserts the Keycloak provider.
# Runs after server is healthy. Re-running is safe; the provider command updates
# existing provider settings when the identifier is already present.

resource "kubernetes_job_v1" "nextcloud_oidc_bootstrap" {
  timeouts {
    create = "15m"
  }

  depends_on = [
    kubernetes_deployment_v1.nextcloud_server,
    kubernetes_service_v1.nextcloud_server,
    kubernetes_secret_v1.nextcloud_oidc,
  ]

  metadata {
    name      = "nextcloud-oidc-bootstrap-${local.nextcloud_oidc_bootstrap_hash}"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    backoff_limit = 6

    template {
      metadata {
        labels = { app = "nextcloud-oidc-bootstrap" }
      }

      spec {
        restart_policy = "OnFailure"

        # Co-locate with the server pod for RWO custom-apps PVC sharing.
        affinity {
          pod_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "app"
                  operator = "In"
                  values   = [local.nextcloud_server_labels.app]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }

        container {
          name  = "occ"
          image = local.nextcloud_server_image

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }

          # Wait for /status.php to report installed=true, then run the occ
          # commands. Uses the in-cluster Service to avoid host loops.
          command = ["/bin/sh", "-c", <<-EOT
            set -eu
            # Excludes match the mount points; /config is NOT excluded because
            # the image-stock config dir (CAN_INSTALL, .htaccess, .sample.php)
            # ensures /var/www/html/config is www-data-writable. Our secret
            # subPath mount of nextcloud-k8s.config.php overlays cleanly.
            rsync -rlDog --chown=www-data:www-data \
              --exclude=/data/ \
              --exclude=/custom_apps/ --exclude=/themes/ \
              /usr/src/nextcloud/ /var/www/html/
            install -d -o www-data -g www-data /var/www/html/themes
            echo "Waiting for Nextcloud server to be installed..."
            for i in $(seq 1 60); do
              code=$(curl -s -o /tmp/status.json -w '%%{http_code}' \
                -H "Host: $${HOST}" \
                http://nextcloud-server.${local.nextcloud_namespace}.svc.cluster.local/status.php || true)
              if [ "$code" = "200" ] && grep -q '"installed":true' /tmp/status.json; then
                break
              fi
              sleep 5
            done
            cd /var/www/html
            runuser -u www-data -- php occ status

            runuser -u www-data -- php occ app:install user_oidc || runuser -u www-data -- php occ app:enable user_oidc
            # Older user_oidc versions can fork existing accounts when UID
            # generation changes; require the identity-preserving lookup.
            runuser -u www-data -- php -r '
              define("OC_CONSOLE", true);
              require "lib/base.php";
              if (version_compare(\OCP\Server::get(\OCP\App\IAppManager::class)->getAppVersion("user_oidc"), "${local.nextcloud_oidc_min_version}", "<")) {
                fwrite(STDERR, "user_oidc ${local.nextcloud_oidc_min_version}+ is required to preserve existing account IDs\n");
                exit(1);
              }
            '
            runuser -u www-data -- php occ user_oidc:provider \
              --clientid="$${CLIENT_ID}" \
              --clientsecret="$${CLIENT_SECRET}" \
              --discoveryuri="$${DISCOVERY_URL}" \
              --scope="$${SCOPE}" \
              --unique-uid=0 \
              --mapping-display-name=name \
              --mapping-email=email \
              --mapping-uid="$${UNIQUE_UID_ATTR}" \
              --mapping-groups=roles \
              --group-provisioning=1 \
              --group-whitelist-regex="^(admin|nextcloud-user)$" \
              --group-restrict-login-to-whitelist=0 \
              "$${PROVIDER_ID}"
          EOT
          ]

          env {
            name  = "HOST"
            value = local.nextcloud_host
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.nextcloud_oidc.metadata[0].name
            }
          }

          volume_mount {
            name       = "custom-apps"
            mount_path = "/var/www/html/custom_apps"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/www/html/data"
          }

          volume_mount {
            name       = "config"
            mount_path = "/var/www/html/config/nextcloud-k8s.config.php"
            sub_path   = "nextcloud-k8s.config.php"
          }

          # Hand-managed Secret with the pre-existing install state
          # (passwordsalt, secret, instanceid, dbpassword) recovered from
          # the legacy app PVC. TODO codify into tofu (see task #9).
          volume_mount {
            name       = "install-state"
            mount_path = "/var/www/html/config/install-state.config.php"
            sub_path   = "install-state.config.php"
            read_only  = true
          }
        }

        volume {
          name = "custom-apps"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps.metadata[0].name
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_data.metadata[0].name
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_config.metadata[0].name
            items {
              key  = "nextcloud-k8s.config.php"
              path = "nextcloud-k8s.config.php"
            }
          }
        }

        volume {
          name = "install-state"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_install_state.metadata[0].name
            items {
              key  = "install-state.config.php"
              path = "install-state.config.php"
            }
          }
        }
      }
    }
  }

  # Re-running tofu shouldn't try to mutate a completed Job in place.
  # OIDC config changes force a new Job via the hashed name above.
  lifecycle {
    ignore_changes = [spec[0].template]
  }
}

# =============================================================================
# Post-install Assistant + LiteLLM bootstrap
# =============================================================================
# Idempotent Job: installs the Assistant and OpenAI-compatible provider apps,
# then points the provider at the in-cluster LiteLLM API with a scoped key.

resource "kubernetes_job_v1" "nextcloud_ai_bootstrap" {
  timeouts {
    create = "15m"
  }

  depends_on = [
    kubernetes_deployment_v1.nextcloud_server,
    kubernetes_service_v1.nextcloud_server,
    kubernetes_secret_v1.nextcloud_ai,
  ]

  metadata {
    name      = "nextcloud-ai-bootstrap-${local.nextcloud_ai_bootstrap_hash}"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    backoff_limit = 6

    template {
      metadata {
        labels = { app = "nextcloud-ai-bootstrap" }
      }

      spec {
        restart_policy = "OnFailure"

        # Co-locate with the server pod for RWO custom-apps PVC sharing.
        affinity {
          pod_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "app"
                  operator = "In"
                  values   = [local.nextcloud_server_labels.app]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }

        container {
          name  = "occ"
          image = local.nextcloud_server_image

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }

          command = ["/bin/sh", "-c", <<-EOT
            set -eu
            # Excludes match the mount points; /config is NOT excluded because
            # the image-stock config dir (CAN_INSTALL, .htaccess, .sample.php)
            # ensures /var/www/html/config is www-data-writable. Our secret
            # subPath mount of nextcloud-k8s.config.php overlays cleanly.
            rsync -rlDog --chown=www-data:www-data \
              --exclude=/data/ \
              --exclude=/custom_apps/ --exclude=/themes/ \
              /usr/src/nextcloud/ /var/www/html/
            install -d -o www-data -g www-data /var/www/html/themes
            echo "Waiting for Nextcloud server to be installed..."
            for i in $(seq 1 60); do
              code=$(curl -s -o /tmp/status.json -w '%%{http_code}' \
                -H "Host: $${HOST}" \
                http://nextcloud-server.${local.nextcloud_namespace}.svc.cluster.local/status.php || true)
              if [ "$code" = "200" ] && grep -q '"installed":true' /tmp/status.json; then
                break
              fi
              sleep 5
            done

            echo "Checking LiteLLM model endpoint..."
            curl -fsS \
              -H "Authorization: Bearer $${LITELLM_API_KEY}" \
              "$${LITELLM_URL}/models" >/tmp/litellm-models.json
            grep -q "\"$${DEFAULT_MODEL}\"" /tmp/litellm-models.json

            cd /var/www/html
            runuser -u www-data -- php occ status
            runuser -u www-data -- php occ app:install assistant || runuser -u www-data -- php occ app:enable assistant
            runuser -u www-data -- php occ app:install integration_openai || runuser -u www-data -- php occ app:enable integration_openai

            runuser -u www-data -- php occ config:app:set assistant assistant_enabled --value=1 --type=string
            runuser -u www-data -- php occ config:app:set assistant free_prompt_picker_enabled --value=1 --type=string
            runuser -u www-data -- php occ config:app:set assistant text_to_image_picker_enabled --value=0 --type=string
            runuser -u www-data -- php occ config:app:set assistant speech_to_text_picker_enabled --value=0 --type=string

            runuser -u www-data -- php occ config:app:set integration_openai url --value="$${LITELLM_URL}"
            runuser -u www-data -- php occ config:app:set integration_openai service_name --value="LiteLLM" --lazy
            runuser -u www-data -- php occ config:app:set integration_openai api_key --value="$${LITELLM_API_KEY}" --sensitive --lazy
            runuser -u www-data -- php occ config:app:set integration_openai default_completion_model_id --value="$${DEFAULT_MODEL}" --lazy
            runuser -u www-data -- php occ config:app:set integration_openai chat_endpoint_enabled --value=1 --type=string --lazy
            runuser -u www-data -- php occ config:app:set integration_openai llm_provider_enabled --value=1 --type=string --lazy
            runuser -u www-data -- php occ config:app:set integration_openai translation_provider_enabled --value=1 --type=string --lazy
            runuser -u www-data -- php occ config:app:set integration_openai t2i_provider_enabled --value=0 --type=string --lazy
            runuser -u www-data -- php occ config:app:set integration_openai stt_provider_enabled --value=0 --type=string --lazy
            runuser -u www-data -- php occ config:app:set integration_openai tts_provider_enabled --value=0 --type=string --lazy
            runuser -u www-data -- php occ config:app:set integration_openai analyze_image_provider_enabled --value=0 --type=string --lazy
          EOT
          ]

          env {
            name  = "HOST"
            value = local.nextcloud_host
          }

          env {
            name  = "LITELLM_URL"
            value = local.nextcloud_ai_litellm_url
          }

          env {
            name  = "DEFAULT_MODEL"
            value = local.nextcloud_ai_default_model
          }

          env {
            name = "LITELLM_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.nextcloud_ai.metadata[0].name
                key  = "LITELLM_API_KEY"
              }
            }
          }

          volume_mount {
            name       = "custom-apps"
            mount_path = "/var/www/html/custom_apps"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/www/html/data"
          }

          volume_mount {
            name       = "config"
            mount_path = "/var/www/html/config/nextcloud-k8s.config.php"
            sub_path   = "nextcloud-k8s.config.php"
          }

          # Hand-managed Secret with the pre-existing install state
          # (passwordsalt, secret, instanceid, dbpassword) recovered from
          # the legacy app PVC. TODO codify into tofu (see task #9).
          volume_mount {
            name       = "install-state"
            mount_path = "/var/www/html/config/install-state.config.php"
            sub_path   = "install-state.config.php"
            read_only  = true
          }
        }

        volume {
          name = "custom-apps"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps.metadata[0].name
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_data.metadata[0].name
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_config.metadata[0].name
            items {
              key  = "nextcloud-k8s.config.php"
              path = "nextcloud-k8s.config.php"
            }
          }
        }

        volume {
          name = "install-state"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_install_state.metadata[0].name
            items {
              key  = "install-state.config.php"
              path = "install-state.config.php"
            }
          }
        }
      }
    }
  }

  # Re-running tofu shouldn't try to mutate a completed Job in place.
  # Assistant config changes force a new Job via the hashed name above.
  lifecycle {
    ignore_changes = [spec[0].template]
  }
}

# =============================================================================
# Context Chat removal (2026-12-23)
# =============================================================================
# One-off Job: turns the context_chat app off and unregisters its backend and
# the AppAPI daemon entry that pointed at it, so Nextcloud stops calling it.
# Runs before the backend itself is stopped. Safe to run again.

resource "kubernetes_job_v1" "nextcloud_context_chat_removal" {
  # A failure here must not hold up other changes to this stack.
  wait_for_completion = false

  depends_on = [
    kubernetes_deployment_v1.nextcloud_server,
    kubernetes_service_v1.nextcloud_server,
  ]

  metadata {
    name      = "nextcloud-context-chat-removal"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    backoff_limit = 6

    template {
      metadata {
        labels = { app = "nextcloud-context-chat-removal" }
      }

      spec {
        restart_policy = "OnFailure"

        # Co-locate with the server pod for RWO custom-apps PVC sharing.
        affinity {
          pod_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "app"
                  operator = "In"
                  values   = [local.nextcloud_server_labels.app]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }

        container {
          name  = "occ"
          image = local.nextcloud_server_image

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }

          command = ["/bin/sh", "-c", <<-EOT
            set -eu
            # Excludes match the mount points; /config is NOT excluded because
            # the image-stock config dir (CAN_INSTALL, .htaccess, .sample.php)
            # ensures /var/www/html/config is www-data-writable. Our secret
            # subPath mount of nextcloud-k8s.config.php overlays cleanly.
            rsync -rlDog --chown=www-data:www-data \
              --exclude=/data/ \
              --exclude=/custom_apps/ --exclude=/themes/ \
              /usr/src/nextcloud/ /var/www/html/
            install -d -o www-data -g www-data /var/www/html/themes
            echo "Waiting for Nextcloud server to be installed..."
            for i in $(seq 1 60); do
              code=$(curl -s -o /tmp/status.json -w '%%{http_code}' \
                -H "Host: $${HOST}" \
                http://nextcloud-server.${local.nextcloud_namespace}.svc.cluster.local/status.php || true)
              if [ "$code" = "200" ] && grep -q '"installed":true' /tmp/status.json; then
                break
              fi
              sleep 5
            done

            cd /var/www/html
            runuser -u www-data -- php occ status
            if runuser -u www-data -- php occ app:list --enabled | grep -q ' - context_chat:'; then
              runuser -u www-data -- php occ app:disable context_chat
            fi
            if runuser -u www-data -- php occ app_api:app:list | grep -q context_chat_backend; then
              # Without --rm-data: the backend's index stays on its volume.
              runuser -u www-data -- php occ app_api:app:unregister context_chat_backend
            fi
            # Refuses by itself if another external app uses this daemon.
            if runuser -u www-data -- php occ app_api:daemon:list | grep -q manual_install; then
              runuser -u www-data -- php occ app_api:daemon:unregister manual_install
            fi

            echo "What is left:"
            runuser -u www-data -- php occ app:list --enabled >/tmp/enabled
            runuser -u www-data -- php occ app_api:app:list >/tmp/external
            cat /tmp/external
            if grep -q ' - context_chat:' /tmp/enabled || grep -q context_chat_backend /tmp/external; then
              echo "Context Chat is still registered." >&2
              exit 1
            fi
            echo "Context Chat is disabled and its backend is unregistered."
          EOT
          ]

          env {
            name  = "HOST"
            value = local.nextcloud_host
          }

          volume_mount {
            name       = "custom-apps"
            mount_path = "/var/www/html/custom_apps"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/www/html/data"
          }

          volume_mount {
            name       = "config"
            mount_path = "/var/www/html/config/nextcloud-k8s.config.php"
            sub_path   = "nextcloud-k8s.config.php"
          }

          # Hand-managed Secret with the pre-existing install state
          # (passwordsalt, secret, instanceid, dbpassword) recovered from
          # the legacy app PVC. TODO codify into tofu (see task #9).
          volume_mount {
            name       = "install-state"
            mount_path = "/var/www/html/config/install-state.config.php"
            sub_path   = "install-state.config.php"
            read_only  = true
          }
        }

        volume {
          name = "custom-apps"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps.metadata[0].name
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_data.metadata[0].name
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_config.metadata[0].name
            items {
              key  = "nextcloud-k8s.config.php"
              path = "nextcloud-k8s.config.php"
            }
          }
        }

        volume {
          name = "install-state"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_install_state.metadata[0].name
            items {
              key  = "install-state.config.php"
              path = "install-state.config.php"
            }
          }
        }
      }
    }
  }

  # Re-running tofu shouldn't try to mutate a completed Job in place.
  lifecycle {
    ignore_changes = [spec[0].template]
  }
}

# =============================================================================
# Post-install MCP access bootstrap
# =============================================================================
# Idempotent Job: installs Calendar, Contacts and Tasks, then creates the app
# password the nextcloud-mcp sidecar uses, from the tofu-generated secret.

resource "kubernetes_job_v1" "nextcloud_mcp_bootstrap" {
  timeouts {
    create = "15m"
  }

  depends_on = [
    kubernetes_deployment_v1.nextcloud_server,
    kubernetes_service_v1.nextcloud_server,
  ]

  metadata {
    name      = "nextcloud-mcp-bootstrap-${local.nextcloud_mcp_bootstrap_hash}"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    backoff_limit = 6

    template {
      metadata {
        labels = { app = "nextcloud-mcp-bootstrap" }
      }

      spec {
        restart_policy = "OnFailure"

        # Co-locate with the server pod for RWO custom-apps PVC sharing.
        affinity {
          pod_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "app"
                  operator = "In"
                  values   = [local.nextcloud_server_labels.app]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }

        container {
          name  = "occ"
          image = local.nextcloud_server_image

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }

          command = ["/bin/sh", "-c", <<-EOT
            set -eu
            # Excludes match the mount points; /config is NOT excluded because
            # the image-stock config dir (CAN_INSTALL, .htaccess, .sample.php)
            # ensures /var/www/html/config is www-data-writable. Our secret
            # subPath mount of nextcloud-k8s.config.php overlays cleanly.
            rsync -rlDog --chown=www-data:www-data \
              --exclude=/data/ \
              --exclude=/custom_apps/ --exclude=/themes/ \
              /usr/src/nextcloud/ /var/www/html/
            install -d -o www-data -g www-data /var/www/html/themes
            echo "Waiting for Nextcloud server to be installed..."
            for i in $(seq 1 60); do
              code=$(curl -s -o /tmp/status.json -w '%%{http_code}' \
                -H "Host: $${HOST}" \
                http://nextcloud-server.${local.nextcloud_namespace}.svc.cluster.local/status.php || true)
              if [ "$code" = "200" ] && grep -q '"installed":true' /tmp/status.json; then
                break
              fi
              sleep 5
            done
            cd /var/www/html
            runuser -u www-data -- php occ status

            for app in $${MCP_APPS}; do
              runuser -u www-data -- php occ app:install "$app" || runuser -u www-data -- php occ app:enable "$app"
            done

            # The app password comes from MCP_APP_PASSWORD, so it never
            # reaches argv. An earlier one of the same name is revoked first,
            # so a rotated value replaces it.
            runuser -u www-data -- php -r '
              define("OC_CONSOLE", true);
              require "lib/base.php";
              $uid = getenv("MCP_UID");
              $token = getenv("MCP_APP_PASSWORD");
              $name = getenv("MCP_TOKEN_NAME");
              if (!\OCP\Server::get(\OCP\IUserManager::class)->userExists($uid)) {
                fwrite(STDERR, "account $uid does not exist\n");
                exit(1);
              }
              $provider = \OCP\Server::get(\OC\Authentication\Token\IProvider::class);
              try {
                $provider->getToken($token);
                echo "app password already present\n";
                exit(0);
              } catch (\OCP\Authentication\Exceptions\InvalidTokenException $e) {
              }
              foreach ($provider->getTokenByUser($uid) as $old) {
                if ($old->getName() === $name) {
                  $provider->invalidateTokenById($uid, $old->getId());
                }
              }
              $provider->generateToken($token, $uid, $uid, null, $name, \OCP\Authentication\Token\IToken::PERMANENT_TOKEN, \OCP\Authentication\Token\IToken::DO_NOT_REMEMBER);
              echo "app password created\n";
            '
          EOT
          ]

          env {
            name  = "HOST"
            value = local.nextcloud_host
          }

          env {
            name  = "MCP_UID"
            value = local.nextcloud_mcp_uid
          }

          env {
            name  = "MCP_TOKEN_NAME"
            value = local.nextcloud_mcp_token_name
          }

          env {
            name  = "MCP_APPS"
            value = join(" ", local.nextcloud_mcp_apps)
          }

          env {
            name = "MCP_APP_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.nextcloud_mcp.metadata[0].name
                key  = "MCP_APP_PASSWORD"
              }
            }
          }

          volume_mount {
            name       = "custom-apps"
            mount_path = "/var/www/html/custom_apps"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/www/html/data"
          }

          volume_mount {
            name       = "config"
            mount_path = "/var/www/html/config/nextcloud-k8s.config.php"
            sub_path   = "nextcloud-k8s.config.php"
          }

          volume_mount {
            name       = "install-state"
            mount_path = "/var/www/html/config/install-state.config.php"
            sub_path   = "install-state.config.php"
            read_only  = true
          }
        }

        volume {
          name = "custom-apps"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps.metadata[0].name
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_data.metadata[0].name
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_config.metadata[0].name
            items {
              key  = "nextcloud-k8s.config.php"
              path = "nextcloud-k8s.config.php"
            }
          }
        }

        volume {
          name = "install-state"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_install_state.metadata[0].name
            items {
              key  = "install-state.config.php"
              path = "install-state.config.php"
            }
          }
        }
      }
    }
  }

  # Re-running tofu shouldn't try to mutate a completed Job in place.
  # Account or app-list changes force a new Job via the hashed name above.
  lifecycle {
    ignore_changes = [spec[0].template]
  }
}

# =============================================================================
# Post-install theme bootstrap
# =============================================================================
# Idempotent Job: installs the Custom CSS app, sets the theming colours the
# stylesheet is drawn for, and loads nextcloud_theme/*.css into the app.

resource "kubernetes_job_v1" "nextcloud_theme_bootstrap" {
  timeouts {
    create = "15m"
  }

  depends_on = [
    kubernetes_deployment_v1.nextcloud_server,
    kubernetes_service_v1.nextcloud_server,
  ]

  metadata {
    name      = "nextcloud-theme-bootstrap-${local.nextcloud_theme_hash}"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    backoff_limit = 6

    template {
      metadata {
        labels = { app = "nextcloud-theme-bootstrap" }
      }

      spec {
        restart_policy = "OnFailure"

        # Co-locate with the server pod for RWO custom-apps PVC sharing.
        affinity {
          pod_affinity {
            required_during_scheduling_ignored_during_execution {
              label_selector {
                match_expressions {
                  key      = "app"
                  operator = "In"
                  values   = [local.nextcloud_server_labels.app]
                }
              }
              topology_key = "kubernetes.io/hostname"
            }
          }
        }

        container {
          name  = "occ"
          image = local.nextcloud_server_image

          resources {
            requests = {
              cpu    = "50m"
              memory = "128Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }

          command = ["/bin/sh", "-c", <<-EOT
            set -eu
            # Excludes match the mount points; /config is NOT excluded because
            # the image-stock config dir (CAN_INSTALL, .htaccess, .sample.php)
            # ensures /var/www/html/config is www-data-writable. Our secret
            # subPath mount of nextcloud-k8s.config.php overlays cleanly.
            rsync -rlDog --chown=www-data:www-data \
              --exclude=/data/ \
              --exclude=/custom_apps/ --exclude=/themes/ \
              /usr/src/nextcloud/ /var/www/html/
            install -d -o www-data -g www-data /var/www/html/themes
            echo "Waiting for Nextcloud server to be installed..."
            for i in $(seq 1 60); do
              code=$(curl -s -o /tmp/status.json -w '%%{http_code}' \
                -H "Host: $${HOST}" \
                http://nextcloud-server.${local.nextcloud_namespace}.svc.cluster.local/status.php || true)
              if [ "$code" = "200" ] && grep -q '"installed":true' /tmp/status.json; then
                break
              fi
              sleep 5
            done
            cd /var/www/html
            runuser -u www-data -- php occ status

            runuser -u www-data -- php occ app:install theming_customcss || runuser -u www-data -- php occ app:enable theming_customcss
            # The stylesheet sets its own radius scale; unroundedcorners zeroes it.
            runuser -u www-data -- php occ app:disable unroundedcorners

            runuser -u www-data -- php occ theming:config primary_color "$${PRIMARY_COLOR}"
            runuser -u www-data -- php occ theming:config background_color "$${BACKGROUND_COLOR}"
            # "Remove background image" in the Theming settings.
            runuser -u www-data -- php occ config:app:set theming backgroundMime --value=backgroundColor

            # The stylesheet is larger than one argv entry may be (128 KiB),
            # so it is written through the config API, not `occ config:app:set`.
            # The app serves it at /apps/theming_customcss/styles?v=<cachebuster>.
            runuser -u www-data -- php -r '
              define("OC_CONSOLE", true);
              require "lib/base.php";
              $css = file_get_contents("/theme/custom.css");
              if ($css === false || $css === "") {
                fwrite(STDERR, "empty stylesheet\n");
                exit(1);
              }
              $config = \OCP\Server::get(\OCP\IConfig::class);
              $config->setAppValue("theming_customcss", "customcss", $css);
              $config->setAppValue("theming_customcss", "cachebuster", substr(sha1($css), 0, 12));
              echo "custom css: ", strlen($css), " bytes\n";
            '
          EOT
          ]

          env {
            name  = "HOST"
            value = local.nextcloud_host
          }

          env {
            name  = "PRIMARY_COLOR"
            value = local.nextcloud_theme_primary_color
          }

          env {
            name  = "BACKGROUND_COLOR"
            value = local.nextcloud_theme_background_color
          }

          volume_mount {
            name       = "theme"
            mount_path = "/theme"
            read_only  = true
          }

          volume_mount {
            name       = "custom-apps"
            mount_path = "/var/www/html/custom_apps"
          }

          volume_mount {
            name       = "data"
            mount_path = "/var/www/html/data"
          }

          volume_mount {
            name       = "config"
            mount_path = "/var/www/html/config/nextcloud-k8s.config.php"
            sub_path   = "nextcloud-k8s.config.php"
          }

          volume_mount {
            name       = "install-state"
            mount_path = "/var/www/html/config/install-state.config.php"
            sub_path   = "install-state.config.php"
            read_only  = true
          }
        }

        volume {
          name = "theme"
          config_map {
            name = kubernetes_config_map_v1.nextcloud_theme.metadata[0].name
          }
        }

        volume {
          name = "custom-apps"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_custom_apps.metadata[0].name
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_data.metadata[0].name
          }
        }

        volume {
          name = "config"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_config.metadata[0].name
            items {
              key  = "nextcloud-k8s.config.php"
              path = "nextcloud-k8s.config.php"
            }
          }
        }

        volume {
          name = "install-state"
          secret {
            secret_name = kubernetes_secret_v1.nextcloud_install_state.metadata[0].name
            items {
              key  = "install-state.config.php"
              path = "install-state.config.php"
            }
          }
        }
      }
    }
  }

  # Re-running tofu shouldn't try to mutate a completed Job in place.
  # Stylesheet or colour changes force a new Job via the hashed name above.
  lifecycle {
    ignore_changes = [spec[0].template]
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "nextcloud_route" {
  depends_on = [kubernetes_service_v1.nextcloud_server]

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "nextcloud"
      namespace = local.nextcloud_namespace
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = local.nextcloud_hosts
      rules = [
        {
          matches = [{
            path = {
              type  = "PathPrefix"
              value = "/"
            }
          }]
          filters = [{
            type = "RequestHeaderModifier"
            requestHeaderModifier = {
              set = [
                { name = "X-Forwarded-Proto", value = "https" },
                { name = "X-Forwarded-Host", value = local.nextcloud_host },
              ]
            }
          }]
          backendRefs = [{
            kind = "Service"
            name = kubernetes_service_v1.nextcloud_server.metadata[0].name
            port = local.nextcloud_server_port
          }]
        },
      ]
    }
  }
}

# =============================================================================
# Context Chat Backend
# =============================================================================

resource "random_password" "nextcloud_context_chat_backend_secret" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "nextcloud_context_chat_backend" {

  metadata {
    name      = "nextcloud-context-chat-backend"
    namespace = local.namespaces["nextcloud"]
  }

  data = {
    APP_SECRET = random_password.nextcloud_context_chat_backend_secret.result
  }

  type = "Opaque"
}

resource "kubernetes_persistent_volume_claim_v1" "nextcloud_context_chat_backend_data" {

  metadata {
    name      = "nextcloud-context-chat-backend-data"
    namespace = local.namespaces["nextcloud"]
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = local.platform_cfg.storage_class_ceph_rbd

    resources {
      requests = { storage = "10Gi" }
    }
  }
}

resource "kubernetes_deployment_v1" "nextcloud_context_chat_backend" {
  depends_on = [
    kubernetes_persistent_volume_claim_v1.nextcloud_context_chat_backend_data,
    kubernetes_secret_v1.nextcloud_context_chat_backend,
  ]

  metadata {
    name      = "nextcloud-context-chat-backend"
    namespace = local.namespaces["nextcloud"]
    labels    = { app = "nextcloud-context-chat-backend" }
  }

  spec {
    # Stopped on 2026-12-23: the owner is retiring this app. Its data stays until
    # they say otherwise. Set this back to 1 to bring the app back.
    replicas = 0

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = { app = "nextcloud-context-chat-backend" }
    }

    template {
      metadata {
        labels = { app = "nextcloud-context-chat-backend" }
      }

      spec {
        # No container here calls the Kubernetes API; do not mount a token.
        automount_service_account_token = false

        container {
          name  = "backend"
          image = "ghcr.io/nextcloud/context_chat_backend:latest@sha256:0149134488cccbdf526fb83e08fd15618d2944e7c6636dc9c283b8a712d2448c" # digest of the running pod (status imageID), pinned 2026-12-04; move tag and digest together

          port {
            container_port = 10034
            name           = "http"
          }

          env {
            name  = "APP_ID"
            value = "context_chat_backend"
          }

          env {
            name  = "APP_VERSION"
            value = "1.0.0"
          }

          env {
            name  = "APP_DISPLAY_NAME"
            value = "Context Chat Backend"
          }

          env {
            name  = "APP_HOST"
            value = "0.0.0.0"
          }

          env {
            name  = "APP_PORT"
            value = "10034"
          }

          env {
            name = "APP_SECRET"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.nextcloud_context_chat_backend.metadata[0].name
                key  = "APP_SECRET"
              }
            }
          }

          env {
            name  = "NEXTCLOUD_URL"
            value = "http://nextcloud-server.${local.nextcloud_namespace}.svc.cluster.local"
          }

          env {
            name  = "CC_DOWNLOAD_MODELS_FROM_HF"
            value = "true"
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "1.5Gi"
            }
            limits = {
              cpu    = "2"
              memory = "2Gi"
            }
          }

          volume_mount {
            name       = "data"
            mount_path = "/nc_app_context_chat_backend_data"
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.nextcloud_context_chat_backend_data.metadata[0].name
          }
        }
      }
    }
  }


  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}

resource "kubernetes_service_v1" "nextcloud_context_chat_backend" {
  depends_on = [kubernetes_deployment_v1.nextcloud_context_chat_backend]

  metadata {
    name      = "nextcloud-context-chat-backend"
    namespace = local.namespaces["nextcloud"]
    labels    = { app = "nextcloud-context-chat-backend" }
  }

  spec {
    selector = { app = "nextcloud-context-chat-backend" }

    port {
      port        = 10034
      target_port = 10034
      protocol    = "TCP"
    }

    type = "ClusterIP"
  }
}

# =============================================================================
# CiliumNetworkPolicy — Egress isolation for public-facing Nextcloud namespace
# =============================================================================
# Derived from 90 days of Hubble flows (aether.k8s_flows) + Tofu/PHP configs
# (nextcloud.tf, nextcloud_config.php.tftpl, onlyoffice.tf, db-backup-nextcloud).
#
# Ingress stays open (enableDefaultDeny.ingress = false) so gateway, CNPG
# operator, OTel scrape, Orion internal HTTP grant, and nextcloud-mcp traffic
# are untouched. Egress flips to default-deny, split into entity/endpoint and
# CIDR/SNI policies per Cilium 1.19+ rules (mirroring vcluster_network_policy.tf):
#   - Allows DNS, intra-namespace (CNPG, Redis, Server, OnlyOffice, Context Chat),
#     in-cluster LiteLLM (:4000), OTel DaemonSet (:4317/4318), CNPG kube-apiserver,
#     allowlisted Caddy SNIs on 10.0.2.2:443 (explicitly blocking bao.home.shdr.ch),
#     Postfix SMTP relay (10.0.2.6:25), and public internet HTTP/HTTPS.
#   - Blocks direct access to OpenBao (10.0.2.9:8200), all other INFRA/MGMT/Talos
#     RFC1918 networks, non-dependency cluster namespaces, and kube-apiserver from
#     all non-CNPG pods.

resource "kubernetes_manifest" "nextcloud_egress_internal" {
  depends_on = [kubernetes_deployment_v1.nextcloud_server]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "nextcloud-egress-internal"
      namespace = local.nextcloud_namespace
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
        # Intra-namespace: nextcloud-server, cron, task-worker, context-chat,
        # onlyoffice, nextcloud-cnpg, nextcloud-redis, bootstrap/backup jobs.
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.nextcloud_namespace
            }
          }]
        },
        # Nextcloud Assistant AI calls in-cluster LiteLLM (:4000).
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = local.litellm_ns
              "app"                         = "litellm"
            }
          }]
          toPorts = [{
            ports = [{ port = tostring(local.litellm_port), protocol = "TCP" }]
          }]
        },
        # Node OTel collector OTLP ingest.
        {
          toEndpoints = [{
            matchLabels = {
              "io.kubernetes.pod.namespace" = "observability"
              "app.kubernetes.io/instance"  = "otel-daemonset"
              "app.kubernetes.io/name"      = "opentelemetry-collector"
            }
          }]
          toPorts = [{
            ports = [
              { port = "4317", protocol = "TCP" },
              { port = "4318", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}

resource "kubernetes_manifest" "nextcloud_egress_external" {
  depends_on = [kubernetes_deployment_v1.nextcloud_server]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "nextcloud-egress-external"
      namespace = local.nextcloud_namespace
    }
    spec = {
      endpointSelector = {}
      enableDefaultDeny = {
        ingress = false
        egress  = true
      }
      egress = [
        # Allowlisted Caddy home-gateway hostnames only (L7 SNI filter on 10.0.2.2:443).
        # Explicitly excludes bao.home.shdr.ch and all unrelated internal vhosts.
        {
          toCIDR = ["10.0.2.2/32"]
          toPorts = [{
            serverNames = [
              "auth.shdr.ch",
              "s3.home.shdr.ch",
              "s3.seaweed.home.shdr.ch",
              "nextcloud.shdr.ch",
              "nextcloud.home.shdr.ch",
              "onlyoffice.home.shdr.ch",
              "litellm.home.shdr.ch",
            ]
            ports = [{ port = "443", protocol = "TCP" }]
          }]
        },
        # Notifications-stack Postfix SMTP relay (smtp.home.shdr.ch -> 10.0.2.6:25).
        {
          toCIDR = ["10.0.2.6/32"]
          toPorts = [{
            ports = [{ port = "25", protocol = "TCP" }]
          }]
        },
        # Public internet HTTP/HTTPS (App Store, OnlyOffice, OIDC/federation);
        # blocks all RFC1918/private/link-local ranges incl. OpenBao 10.0.2.9:8200.
        {
          toCIDRSet = [{
            cidr   = "0.0.0.0/0"
            except = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]
          }]
          toPorts = [{
            ports = [
              { port = "443", protocol = "TCP" },
              { port = "80", protocol = "TCP" },
            ]
          }]
        },
      ]
    }
  }
}

# CNPG instance pods need kube-apiserver (:6443); all other Nextcloud pods
# (server, cron, task-worker, onlyoffice, redis, context-chat, jobs) never do.
# Explicitly deny kube-apiserver on non-CNPG pods to override aether-cluster-baseline.
resource "kubernetes_manifest" "nextcloud_non_cnpg_deny_apiserver" {
  depends_on = [kubernetes_deployment_v1.nextcloud_server]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "nextcloud-non-cnpg-deny-apiserver"
      namespace = local.nextcloud_namespace
    }
    spec = {
      endpointSelector = {
        matchExpressions = [{
          key      = "cnpg.io/cluster"
          operator = "DoesNotExist"
        }]
      }
      enableDefaultDeny = {
        ingress = false
        egress  = false
      }
      egressDeny = [{
        toEntities = ["kube-apiserver"]
      }]
    }
  }
}

# Allow nextcloud-cnpg instance manager to reach local/remote control-plane
# kube-apiserver (:6443) including when scheduled on a control-plane node (`host`).
resource "kubernetes_manifest" "nextcloud_cnpg_apiserver_egress" {
  depends_on = [kubectl_manifest.nextcloud_cnpg_cluster]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = "nextcloud-cnpg-apiserver-egress"
      namespace = local.nextcloud_namespace
    }
    spec = {
      endpointSelector = {
        matchLabels = {
          "cnpg.io/cluster" = local.nextcloud_cnpg_cluster
        }
      }
      enableDefaultDeny = {
        ingress = false
        egress  = false
      }
      egress = [{
        toEntities = ["kube-apiserver", "host"]
        toPorts = [{
          ports = [{ port = "6443", protocol = "TCP" }]
        }]
      }]
    }
  }
}

# =============================================================================
# Outputs
# =============================================================================
# Surface the bootstrap admin password so the operator can grab it once with
# `tofu output -raw nextcloud_admin_password`. Rotate the admin password
# inside Nextcloud after first login; the Tofu-tracked value becomes stale
# (intentional, see lifecycle on nextcloud_admin secret).

output "nextcloud_admin_password" {
  value     = random_password.nextcloud_admin_password.result
  sensitive = true
}

output "nextcloud_url" {
  value = "https://${local.nextcloud_host}"
}
