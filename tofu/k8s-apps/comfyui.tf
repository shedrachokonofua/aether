# =============================================================================
# ComfyUI — GPU Image Generation Workbench (Fully IaC)
#
# Architecture:
#   - ComfyUI core is immutable and comes directly from `comfyui_image`
#     (`/default-comfyui-bundle/ComfyUI`). Bumping `comfyui_image` upgrades
#     ComfyUI core, Python, PyTorch, frontend, and official templates in lockstep.
#   - Only stateful directories (`models`, `user`, `input`, `output`,
#     `custom_nodes`, `.cache`) are mounted from `gpu-model-storage` PVC,
#     sharing `ComfyUI/models` with `llama-swap`.
#   - Declarative custom nodes (`comfyui_custom_nodes`) and repo-managed
#     workflows (`files/comfyui/workflows/*.json`) are reconciled on startup via
#     ConfigMaps into `custom_nodes/` and `user/default/workflows/aether/`.
# =============================================================================

locals {
  comfyui_image   = "docker.io/yanwk/comfyui-boot:cu130-slim-20261215"
  comfyui_host    = "comfyui.home.shdr.ch"
  comfyui_port    = 8188
  comfyui_ns      = local.namespaces["ai-serving"]
  comfyui_subpath = "comfyui/root"
  comfyui_labels  = { app = "comfyui" }

  # Declarative custom nodes reconciled into /root/ComfyUI/custom_nodes on boot.
  # Any other nodes installed manually in custom_nodes/ are preserved untouched.
  comfyui_custom_nodes = {
    "ComfyUI-GGUF" = {
      repo = "https://github.com/city96/ComfyUI-GGUF.git"
      ref  = "6ea2651e7df66d7585f6ffee804b20e92fb38b8a"
    }
  }

  # Repo-managed workflows synced into /root/ComfyUI/user/default/workflows/aether/.
  comfyui_workflows = {
    for f in fileset("${path.module}/files/comfyui/workflows", "*.json") :
    f => file("${path.module}/files/comfyui/workflows/${f}")
  }

  comfyui_sync_script = <<-EOT
    #!/usr/bin/env bash
    set -euo pipefail

    echo "[iac] Populating immutable ComfyUI core from image bundle..."
    mkdir -p /root/ComfyUI
    shopt -s dotglob nullglob
    for item in /default-comfyui-bundle/ComfyUI/*; do
      name="$(basename "$item")"
      case "$name" in
        models|user|input|output|custom_nodes) continue ;;
      esac
      rm -rf "/root/ComfyUI/$name"
      cp -a "$item" "/root/ComfyUI/$name"
    done
    shopt -u dotglob nullglob

    echo "[iac] Installing runtime dependencies..."
    /usr/bin/python3 -m pip install --no-cache-dir --quiet comfy-kitchen -r /root/ComfyUI/requirements.txt

    echo "[iac] Reconciling declarative custom nodes..."
    mkdir -p /root/ComfyUI/custom_nodes
    %{for name, cfg in local.comfyui_custom_nodes}
    (
      dir="/root/ComfyUI/custom_nodes/${name}"
      if [ ! -d "$dir/.git" ]; then
        rm -rf "$dir"
        git clone --quiet "${cfg.repo}" "$dir"
      fi
      cur="$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)"
      if [ "$cur" != "${cfg.ref}" ]; then
        git -C "$dir" fetch --quiet --all --tags
        git -C "$dir" checkout --quiet "${cfg.ref}"
      fi
      if [ -f "$dir/requirements.txt" ]; then
        /usr/bin/python3 -m pip install --no-cache-dir --quiet -r "$dir/requirements.txt"
      fi
    )
    %{endfor}

    echo "[iac] Syncing managed workflows to user/default/workflows/aether/..."
    wf_dst="/root/ComfyUI/user/default/workflows/aether"
    mkdir -p "$wf_dst"
    for f in /etc/comfyui-workflows/*.json; do
      [ -f "$f" ] || continue
      cp -f "$f" "$wf_dst/$(basename "$f")"
    done
    for existing in "$wf_dst"/*.json; do
      [ -f "$existing" ] || continue
      base="$(basename "$existing")"
      if [ ! -f "/etc/comfyui-workflows/$base" ]; then
        rm -f "$existing"
      fi
    done

    echo "[iac] ComfyUI sync complete."
  EOT
}

# =============================================================================
# ConfigMaps — IaC Sync Script & Managed Workflows
# =============================================================================

resource "kubernetes_config_map_v1" "comfyui_iac" {
  metadata {
    name      = "comfyui-iac"
    namespace = local.comfyui_ns
    labels    = local.comfyui_labels
  }

  data = {
    "sync.sh" = local.comfyui_sync_script
  }
}

resource "kubernetes_config_map_v1" "comfyui_workflows" {
  metadata {
    name      = "comfyui-workflows"
    namespace = local.comfyui_ns
    labels    = local.comfyui_labels
  }

  data = local.comfyui_workflows
}

# =============================================================================
# Deployment
# =============================================================================

resource "kubernetes_deployment_v1" "comfyui" {

  metadata {
    name      = "comfyui"
    namespace = local.comfyui_ns
    labels    = local.comfyui_labels
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.comfyui_labels
    }

    template {
      metadata {
        labels = local.comfyui_labels
        annotations = {
          "aether.sh/comfyui-iac-sha256"       = sha256(local.comfyui_sync_script)
          "aether.sh/comfyui-workflows-sha256" = sha256(jsonencode(local.comfyui_workflows))
        }
      }

      spec {
        runtime_class_name = "nvidia"

        node_selector = local.gpu_neo_node_selector

        init_container {
          name  = "init-storage"
          image = "busybox:latest"
          # Idempotent: only ensures stateful sub-paths exist on the shared PVC.
          # Must NOT run `chmod -R` on the populated tree.
          command = [
            "sh",
            "-c",
            "mkdir -p /gpu-storage/${local.comfyui_subpath}/ComfyUI/models /gpu-storage/${local.comfyui_subpath}/ComfyUI/user /gpu-storage/${local.comfyui_subpath}/ComfyUI/input /gpu-storage/${local.comfyui_subpath}/ComfyUI/output /gpu-storage/${local.comfyui_subpath}/ComfyUI/custom_nodes /gpu-storage/${local.comfyui_subpath}/.cache"
          ]

          # Full-pod memory.max requires limits on every container (init
          # included) or the Talos OOM controller ranks this pod for PSI
          # sweeps (docs/worklogs/talos-oom-sweeps-2026-08.md).
          resources {
            requests = { cpu = "50m", memory = "32Mi" }
            limits   = { cpu = "200m", memory = "128Mi" }
          }

          volume_mount {
            name       = "storage"
            mount_path = "/gpu-storage"
          }
        }

        container {
          name  = "comfyui"
          image = local.comfyui_image

          command = ["bash", "-c"]
          args = [
            "set -e; bash /etc/comfyui-iac/sync.sh; exec bash /runner-scripts/entrypoint.sh"
          ]

          port {
            container_port = local.comfyui_port
            name           = "http"
          }

          env {
            name  = "CLI_ARGS"
            value = "--use-pytorch-cross-attention --fast fp16_accumulation --reserve-vram 1 --fp16-vae --cuda-malloc"
          }

          env {
            name  = "NVIDIA_VISIBLE_DEVICES"
            value = "all"
          }

          env {
            name  = "NVIDIA_DRIVER_CAPABILITIES"
            value = "compute,utility"
          }

          # Mount ONLY stateful directories from the PVC so ComfyUI core stays
          # immutable in the container image and upgrades automatically on tag bumps.
          volume_mount {
            name       = "storage"
            mount_path = "/root/ComfyUI/models"
            sub_path   = "${local.comfyui_subpath}/ComfyUI/models"
          }

          volume_mount {
            name       = "storage"
            mount_path = "/root/ComfyUI/user"
            sub_path   = "${local.comfyui_subpath}/ComfyUI/user"
          }

          volume_mount {
            name       = "storage"
            mount_path = "/root/ComfyUI/input"
            sub_path   = "${local.comfyui_subpath}/ComfyUI/input"
          }

          volume_mount {
            name       = "storage"
            mount_path = "/root/ComfyUI/output"
            sub_path   = "${local.comfyui_subpath}/ComfyUI/output"
          }

          volume_mount {
            name       = "storage"
            mount_path = "/root/ComfyUI/custom_nodes"
            sub_path   = "${local.comfyui_subpath}/ComfyUI/custom_nodes"
          }

          volume_mount {
            name       = "storage"
            mount_path = "/root/.cache"
            sub_path   = "${local.comfyui_subpath}/.cache"
          }

          volume_mount {
            name       = "iac-sync"
            mount_path = "/etc/comfyui-iac"
            read_only  = true
          }

          volume_mount {
            name       = "workflows"
            mount_path = "/etc/comfyui-workflows"
            read_only  = true
          }

          resources {
            requests = {
              cpu              = "250m"
              memory           = "4Gi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              memory           = "32Gi"
              "nvidia.com/gpu" = "1"
            }
          }

          liveness_probe {
            tcp_socket {
              port = local.comfyui_port
            }
            initial_delay_seconds = 120
            period_seconds        = 30
            failure_threshold     = 5
          }

          readiness_probe {
            tcp_socket {
              port = local.comfyui_port
            }
            initial_delay_seconds = 30
            period_seconds        = 10
          }
        }

        volume {
          name = "storage"
          persistent_volume_claim {
            claim_name = local.platform_cfg.gpu_model_storage_pvc_name
          }
        }

        volume {
          name = "iac-sync"
          config_map {
            name = kubernetes_config_map_v1.comfyui_iac.metadata[0].name
          }
        }

        volume {
          name = "workflows"
          config_map {
            name = kubernetes_config_map_v1.comfyui_workflows.metadata[0].name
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
# Service
# =============================================================================

resource "kubernetes_service_v1" "comfyui" {
  metadata {
    name      = "comfyui"
    namespace = local.comfyui_ns
    labels    = local.comfyui_labels
  }

  spec {
    selector = local.comfyui_labels

    port {
      port        = local.comfyui_port
      target_port = local.comfyui_port
      name        = "http"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "comfyui_route" {
  depends_on = [kubernetes_service_v1.comfyui]

  field_manager {
    force_conflicts = true
  }

  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "comfyui"
      namespace = local.comfyui_ns
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.comfyui_host]
      rules = [{
        backendRefs = [{
          name = kubernetes_service_v1.comfyui.metadata[0].name
          port = local.comfyui_port
        }]
      }]
    }
  }
}

# =============================================================================
# ComfyUI MCP Server (`mcp/comfyui`)
# =============================================================================
# Third-party `comfy-mcp` wrapper behind `mcp-proxy`. Stays in the `mcp`
# namespace to reuse its Meridian-only CiliumNetworkPolicy, declared here
# beside ComfyUI itself.

locals {
  # Official Comfy-Org comfy-mcp is stdio-only and needs mcp>=2; mcp-proxy
  # (mcp<2) bridges it to streamable HTTP, so each gets its own venv.
  mcp_comfyui_image    = "docker.io/python:3.15-slim"
  mcp_comfyui_packages = "comfy-mcp==0.10.0 comfy-cli==1.22.0"
}

resource "kubernetes_deployment_v1" "mcp_comfyui" {
  metadata {
    name      = "comfyui"
    namespace = local.mcp_namespace
    labels    = { app = "comfyui" }
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "comfyui" }
    }

    template {
      metadata {
        labels = { app = "comfyui" }
      }

      spec {
        enable_service_links            = false
        automount_service_account_token = false

        container {
          name  = "comfyui"
          image = local.mcp_comfyui_image
          # The tools submit arbitrary ComfyUI workflows.
          #
          # comfy-cli refuses to read /object_info from a non-loopback host in
          # local mode (its SSRF guard), which breaks generate_image,
          # run_template --param, nodes, validate and the slot tools. A TCP
          # forwarder on 127.0.0.1:8188 to the in-cluster ComfyUI makes it the
          # default local target, so no COMFY_LOCAL_URL/COMFYUI_URL is set.
          # COMFY_API_KEY is deliberately unset so partner (paid) nodes cannot
          # spend.
          command = ["sh", "-c", <<-EOT
            set -e
            python -m venv /opt/comfy && /opt/comfy/bin/pip install --no-cache-dir --quiet ${local.mcp_comfyui_packages}
            python -m venv /opt/proxy && /opt/proxy/bin/pip install --no-cache-dir --quiet ${local.mcp_proxy_package}
            cat > /opt/forward.py <<'PY'
            import asyncio

            UPSTREAM = ("comfyui.${local.comfyui_ns}.svc.cluster.local", ${local.comfyui_port})

            async def pipe(reader, writer):
                try:
                    while data := await reader.read(65536):
                        writer.write(data)
                        await writer.drain()
                finally:
                    writer.close()

            async def handle(client_reader, client_writer):
                try:
                    up_reader, up_writer = await asyncio.open_connection(*UPSTREAM)
                except OSError:
                    client_writer.close()
                    return
                await asyncio.gather(pipe(client_reader, up_writer), pipe(up_reader, client_writer), return_exceptions=True)

            async def main():
                server = await asyncio.start_server(handle, "127.0.0.1", ${local.comfyui_port})
                async with server:
                    await server.serve_forever()

            asyncio.run(main())
            PY
            python /opt/forward.py &
            exec /opt/proxy/bin/mcp-proxy --host 0.0.0.0 --port ${local.mcp_port["comfyui"]} --pass-environment -- /opt/comfy/bin/comfy-mcp
          EOT
          ]

          env {
            name  = "COMFY_BIN"
            value = "/opt/comfy/bin/comfy"
          }

          # comfy-cli imports GitPython; the slim image has no git binary.
          env {
            name  = "GIT_PYTHON_REFRESH"
            value = "quiet"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "1"
              memory = "1Gi"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      # Kyverno sets priorityClassName from the namespace's tier.
      spec[0].template[0].spec[0].priority_class_name,
    ]
  }
}
