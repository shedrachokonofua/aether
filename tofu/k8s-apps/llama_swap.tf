# =============================================================================
# llama-swap — LLM Model Serving
# =============================================================================
# Manages llama-server processes with on-demand model loading/unloading.
# Replaces Ollama + vLLM on the GPU Workstation.
#
# Architecture: llama-swap (Go proxy) spawns llama-server child processes
# per model request, with TTL-based unloading to free VRAM.

locals {
  # unified-cuda13 bundles llama-server, sd-server (sd.cpp image models below)
  # and audiocpp_server (/usr/local/share/audiocpp). Pinned by digest: the tag
  # is a rolling date build. 2026-12-15 carries llama.cpp's Qwen4 + WeMM +
  # Qwen3-VL-Reranker support and stable-diffusion.cpp's FLUX 3 Klein,
  # Qwen-Image-2.1, and MiniMax-H3-Image support.
  llama_swap_image   = "ghcr.io/mostlygeek/llama-swap:unified-cuda13-2026-12-15@sha256:199d7e7019e6a092ba330eef6085fef99849080103cc76d3d1ecd5cf3fa0591a"
  llama_swap_host    = "llama-swap.home.shdr.ch"
  llama_swap_port    = 8080
  llama_swap_ns      = local.namespaces["ai-serving"]
  llama_swap_subpath = "llama-swap/models"
  # audio.cpp provides audiocpp_server for the speech models below; the
  # install-audiocpp init container copies its /app onto the PV. Digest of
  # ghcr tag full-cuda13-20261215-43a0bee.
  audiocpp_image_tag = "full-cuda13-20261215-43a0bee"
  audiocpp_image     = "ghcr.io/0xshug0/audio.cpp@sha256:5ea4f147a6a11c1c46cb5401112fd60dc27b29522db0be43ebff7c2e7ad53a3a"
  # HuggingFace Text Embeddings Inference (Blackwell sm_120 build) for fast
  # dense text embeddings (Qwen3-Embedding-0.6B, native 1024-d, ~2-3 GiB VRAM).
  tei_image_tag     = "120-1.10"
  tei_image         = "ghcr.io/huggingface/text-embeddings-inference:120-1.10@sha256:c5336282ecbe204387cdc9f869caf9484f7949efb10ba17671ee80abc7022f0c"
  llama_swap_labels = { app = "llama-swap" }
}

# =============================================================================
# ConfigMap — llama-swap config
# =============================================================================

# Check at apply, before changing either the watched configuration or the pod.
resource "terraform_data" "llama_idle" {
  triggers_replace = [
    filesha256("${path.module}/llama_swap.tf"),
    filesha256("${path.module}/llama-idle.sh"),
    sha256(jsonencode(local.llama_config_data)),
  ]

  provisioner "local-exec" {
    command = "bash \"${path.module}/llama-idle.sh\""
    environment = {
      API         = local.kubernetes_provider_host
      NAMESPACE   = local.llama_swap_ns
      CLIENT_CERT = base64decode(local.core_sec.kubernetes_client_certificate)
      CLIENT_KEY  = base64decode(local.core_sec.kubernetes_client_key)
      CLUSTER_CA  = base64decode(local.kubernetes_ca_certificate)
    }
  }
}

resource "kubernetes_config_map_v1" "llama_swap_config" {
  metadata {
    name      = "llama-swap-config"
    namespace = local.llama_swap_ns
  }

  depends_on = [terraform_data.llama_idle]
  data       = local.llama_config_data
}

locals {
  llama_config_data = {
    "config.yaml" = <<-YAML
      healthCheckTimeout: 900
      logLevel: info
      logToStdout: both
      globalTTL: 300

      # Warm the always-on models at boot; all are members of the llm matrix
      # set (nano & emb & emb06 & qrr & asr), so they co-reside
      # instead of swapping each other out.
      hooks:
        on_startup:
          preload:
            - "mistral-5-nano"
            - "wemm-embedding-omni-9b"
            - "qwen3-embedding-0.6b"
            - "qwen3-vl-reranker-8b"
            - "qwen3-asr-1.7b"

      models:
        # OpenUncensored Nano, text-only. Dedicated SM120 binary leaves Qwen's
        # runtime untouched. Two concurrent 262K slots (512K shared KV pool,
        # ~6.5-7 GiB free VRAM with emb/qrr/asr resident for on-demand tts/diar).
        "mistral-5-nano":
          cmd: >
            /models/nano-ebe02149-80ca635e/llama-server
            --port $${PORT}
            -m /models/nano-ebe02149-80ca635e/nano.gguf
            --chat-template-file /models/nano-ebe02149-80ca635e/source/models/templates/mistralai-NemoChonk.jinja
            --jinja --parallel 2 --ctx-size 524288
            -ngl 99 --batch-size 512 --ubatch-size 256
            --temp 1.0 --top-p 1.0 --min-p 0.005
          ttl: 0
          filters:
            setParamsByID:
              "mistral-5-nano":
                chat_template_kwargs:
                  reasoning_effort: low
              "mistral-5-nano:think":
                chat_template_kwargs:
                  reasoning_effort: high

        "qwen4-35b-a3b":
          # On-demand vision model: 35B total / 3B active MoE +
          # 20.5B per-layer n-gram table (engram) + built-in MTP layer + vision.
          # UD-Q6_K_XL bundles the Q8_0 engram table as split 2 of 2 (21.76 GB),
          # kept off VRAM via `-ot per_layer_token_embd=CPU` and paged on demand
          # via `--load-mode mmap --lazy-mode on`. Core weights + mmproj + 262k
          # q8_0 KV + built-in MTP fit in ~38-40 GiB VRAM.
          # Supported reasoning_effort levels: off / low / high / xhigh.
          # Sampling per unsloth/Qwen4-35B-A3B-GGUF README.
          cmd: >
            llama-server
            --port $${PORT}
            -hf unsloth/Qwen4-35B-A3B-GGUF:UD-Q6_K_XL
            -ngl 99
            -ot per_layer_token_embd=CPU
            --load-mode mmap
            --lazy-mode on
            --cache-type-k q8_0
            --cache-type-v q8_0
            --ctx-size 262144
            --spec-type draft-mtp
            --spec-draft-n-max 2
          ttl: 300
          filters:
            setParamsByID:
              "qwen4-35b-a3b":
                chat_template_kwargs:
                  enable_thinking: false
                  reasoning_effort: off
                temperature: 0.7
                top_p: 0.8
                top_k: 20
                min_p: 0.0
                presence_penalty: 1.5
              "qwen4-35b-a3b:code":
                chat_template_kwargs:
                  enable_thinking: true
                  reasoning_effort: high
                temperature: 1.0
                top_p: 0.95
                top_k: 20
                min_p: 0.0
                presence_penalty: 0.0
              "qwen4-35b-a3b:think":
                chat_template_kwargs:
                  enable_thinking: true
                  reasoning_effort: high
                temperature: 1.0
                top_p: 0.95
                top_k: 20
                min_p: 0.0
                presence_penalty: 0.0
              "qwen4-35b-a3b:xhigh":
                chat_template_kwargs:
                  enable_thinking: true
                  reasoning_effort: xhigh
                temperature: 1.0
                top_p: 0.95
                top_k: 20
                min_p: 0.0
                presence_penalty: 0.0

        # WeMM-Embedding-Omni-9B (Xylolabs Q8_0: 8.45 GB + 0.92 GB mmproj-F16,
        # mean cosine 0.99963 vs BF16 text and 0.99774 vs BF16 images). LAST
        # pooling and the `<embedding>` token (ID 248077) are baked into the
        # GGUF header so llama-server appends `<embedding>` automatically.
        # Outputs 4096-d natively; LiteLLM's embedding_mrl_truncator slices +
        # L2-renormalizes to 1024-d for `aether/wemm-embedding-omni-9b`.
        # LLAMA_MEDIA_MARKER fixes the image placeholder for multimodal /embedding calls.
        "wemm-embedding-omni-9b":
          cmd: >-
            sh -c "LLAMA_MEDIA_MARKER='<__media__>' OMP_WAIT_POLICY=PASSIVE exec llama-server
            --port $${PORT}
            -hf Xylolabs/WeMM-Embedding-Omni-9B-GGUF:Q8_0
            -hff WeMM-Embedding-Omni-9B-Q8_0.gguf
            -ngl 99
            --embeddings
            --pooling last
            --flash-attn on
            --ctx-size 32768
            --parallel 4
            --batch-size 8192
            --ubatch-size 4096"
          ttl: 0

        # Qwen3-Embedding-0.6B via HuggingFace TEI (Blackwell sm_120, Rust
        # dynamic batching + FlashAttention, native 1024-d, ~2-3 GiB VRAM).
        # Used for high-throughput bulk text collections like osprey.docs while
        # wemm-embedding-omni-9b handles multimodal/personal collections.
        "qwen3-embedding-0.6b":
          cmd: >-
            sh -c "LD_LIBRARY_PATH=/models/tei/lib HF_HOME=/models/tei/hf
            exec /models/tei/bin/text-embeddings-router
            --model-id Qwen/Qwen3-Embedding-0.6B
            --hostname 127.0.0.1
            --port $${PORT}
            --max-batch-tokens 32768
            --max-concurrent-requests 512
            --auto-truncate"
          ttl: 0

        # Qwen3-VL-Reranker-8B: official convert_hf_to_gguf.py conversion
        # (cls.output.weight + RANK pooling + named rerank chat template +
        # mmproj-Qwen3-VL-Reranker-8B-Q8_0.gguf auto-loaded by -hf). Handles
        # both text-only and multimodal (text + image) /v1/rerank (~8.8 GiB VRAM).
        "qwen3-vl-reranker-8b":
          cmd: >
            llama-server
            --port $${PORT}
            -hf GTrush/Qwen3-VL-Reranker-8B-Q8_0-GGUF-llama_cpp:Q8_0
            -ngl 99
            --reranking
            --pooling rank
            --ctx-size 8192
            --batch-size 2048
            --ubatch-size 2048
          ttl: 0

        # Speech via audio.cpp, bundled in the unified image.
        # audiocpp_server serves /v1/audio/speech, /v1/audio/transcriptions, and
        # diarization, taking --port so llama-swap manages it like llama-server.
        # Must run FROM its install dir: the server resolves model_specs/
        # against CWD (the model_spec_override config key does not take effect).
        "qwen3-asr-1.7b":
          cmd: >-
            sh -c "cd /usr/local/share/audiocpp && exec audiocpp_server
            --config /config/audiocpp-asr.json --host 127.0.0.1 --port $${PORT}"
          # Always on: Orion voice input must not pay a cold load (~3.5 GiB VRAM).
          ttl: 0

        "qwen3-tts-1.7b":
          cmd: >-
            sh -c "cd /usr/local/share/audiocpp && exec audiocpp_server
            --config /config/audiocpp-tts.json --host 127.0.0.1 --port $${PORT}"
          ttl: 600

        "sortformer-diar-4spk":
          cmd: >-
            sh -c "cd /usr/local/share/audiocpp && exec audiocpp_server
            --config /config/audiocpp-diar.json --host 127.0.0.1 --port $${PORT}"
          ttl: 600

        # sd.cpp image models (sd-server, bundled in the unified image), reading
        # checkpoints/encoders/VAEs from the shared PV mounted at /comfy-models.
        # Running any image model evicts the active chat model (img matrix set) while
        # keeping embeddings, reranker, and speech resident (~74 GiB VRAM free).
        "flux-3-klein":
          cmd: >-
            sd-server --listen-ip 127.0.0.1 --listen-port $${PORT} --seed -1
            --cors-origins "http://llama-swap.ai-serving.svc.cluster.local:8080,https://llama-swap.home.shdr.ch"
            --diffusion-model /comfy-models/diffusion_models/flux-3-image-klein-Q8_0.gguf
            --llm /comfy-models/text_encoders/Qwen3VL-4B-Instruct-Q8_0.gguf
            --vae /comfy-models/vae/flux2-vae.safetensors
            --cfg-scale 1.0 --steps 16 --sampling-method euler
          ttl: 600
          checkEndpoint: /

        # Qwen-Image-2.1 Turbo (8-step distilled) paired with the Heretic
        # abliterated Qwen3-VL-8B text encoder + mmproj for both T2I and editing.
        "qwen-image-2.1":
          cmd: >-
            sd-server --listen-ip 127.0.0.1 --listen-port $${PORT} --seed -1
            --cors-origins "http://llama-swap.ai-serving.svc.cluster.local:8080,https://llama-swap.home.shdr.ch"
            --diffusion-model /comfy-models/diffusion_models/qwen_image_2.1_turbo_int8_convrot.safetensors
            --vae /comfy-models/vae/qwen_image_2.1_vae_bf16.safetensors
            --llm /comfy-models/text_encoders/qwen3vl_8b_heretic-Q8_0.gguf
            --llm_vision /comfy-models/text_encoders/mmproj-qwen3vl_8b_heretic-f16.gguf
            --sigmas qwen-image-2.1-turbo --steps 8 --cfg-scale 1.0 --sampling-method euler
          ttl: 600
          checkEndpoint: /

        # MiniMax-H3-Image pruned INT8 ConvRot + P-H3 4B INT8 text encoder
        # (5.1 GB; bundles Qwen3-VL-4B vision tower + text connector for both
        # T2I and reference-image editing). Runs fully in VRAM (no --offload-to-cpu:
        # 74 GiB VRAM free when Qwen4 evicts, avoiding host-RAM pressure on talos-neo).
        "minimax-h3-image":
          cmd: >-
            sd-server --listen-ip 127.0.0.1 --listen-port $${PORT} --seed -1
            --cors-origins "http://llama-swap.ai-serving.svc.cluster.local:8080,https://llama-swap.home.shdr.ch"
            --diffusion-model /comfy-models/diffusion_models/minimax_h3_image_pruned_int8_convrot.safetensors
            --vae /comfy-models/vae/minimax_h3_image_vae_fp16.safetensors
            --llm /comfy-models/text_encoders/p-h3-image_text_encoder_int8_convrot.safetensors
            --cfg-scale 1.0 --steps 6 --sampling-method euler --sigmas minimax-h3-image
            --diffusion-fa --vae-tiling --max-ram 16
          ttl: 600
          checkEndpoint: /

      matrix:
        vars:
          nano: "mistral-5-nano"
          q4: "qwen4-35b-a3b"
          emb: "wemm-embedding-omni-9b"
          emb06: "qwen3-embedding-0.6b"
          qrr: "qwen3-vl-reranker-8b"
          asr: "qwen3-asr-1.7b"
          tts: "qwen3-tts-1.7b"
          diar: "sortformer-diar-4spk"
          f3k: "flux-3-klein"
          qi21: "qwen-image-2.1"
          mmh3: "minimax-h3-image"
        evict_costs:
          nano: 20
          q4: 25
          emb: 8
          emb06: 2
          qrr: 8
          asr: 3
          tts: 3
          diar: 1
          f3k: 10
          qi21: 12
          mmh3: 20
        sets:
          # Always-on chat + omni embedding + VL reranker + ASR, with on-demand
          # TTS and diarization co-resident so RAG/speech calls never evict the chat model.
          llm: "(q4 | nano) & emb & emb06 & qrr & asr & tts & diar"
          # One image model instead of the active chat model, keeping embedding, reranker, and
          # speech resident (~74 GiB free for the active image model).
          img: "(f3k | qi21 | mmh3) & emb & emb06 & qrr & asr & tts & diar"
    YAML

    "audiocpp-asr.json" = jsonencode({
      host      = "127.0.0.1"
      port      = 9200 # overridden by --port
      backend   = "cuda"
      device    = 0
      lazy_load = false
      models = [{
        id     = "qwen3-asr-1.7b"
        family = "qwen3_asr"
        path   = "/models/audiocpp/models/Qwen3-ASR-1.7B-GGUF"
        task   = "asr"
        mode   = "offline"
      }]
    })

    "audiocpp-tts.json" = jsonencode({
      host      = "127.0.0.1"
      port      = 9201 # overridden by --port
      backend   = "cuda"
      device    = 0
      lazy_load = false
      # Drop <name>.wav + a prompt_text mapping into voices/ to add voices;
      # requests select them via the OpenAI `voice` field.
      voice_dir = "/models/audiocpp/voices"
      models = [{
        id     = "qwen3-tts-1.7b"
        family = "qwen3_tts"
        path   = "/models/audiocpp/models/Qwen3-TTS-12Hz-1.7B-Base-GGUF"
        task   = "tts"
        mode   = "offline"
      }]
    })

    "audiocpp-diar.json" = jsonencode({
      host      = "127.0.0.1"
      port      = 9202 # overridden by --port
      backend   = "cuda"
      device    = 0
      lazy_load = false
      models = [{
        id     = "sortformer-diar-4spk"
        family = "sortformer_diar"
        path   = "/models/audiocpp/models/Sortformer-Diar-4spk-v1-GGUF"
        task   = "diar"
        mode   = "offline"
      }]
    })
  }
}

# =============================================================================
# Deployment
# =============================================================================

resource "kubernetes_deployment_v1" "llama_swap" {

  metadata {
    name      = "llama-swap"
    namespace = local.llama_swap_ns
    labels    = local.llama_swap_labels
  }

  spec {
    replicas = 1

    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.llama_swap_labels
    }

    template {
      metadata {
        labels = local.llama_swap_labels
        annotations = {
          "aether.shdr.ch/config-sha" = sha256(jsonencode(kubernetes_config_map_v1.llama_swap_config.data))
        }
      }

      spec {
        runtime_class_name = "nvidia"

        node_selector = local.gpu_neo_node_selector

        init_container {
          name  = "init-storage"
          image = "busybox:latest"
          # Idempotent: mount the PVC root (no sub_path) and only ensure the
          # sub-path exists + is world-writable. Must NOT chmod -R the
          # populated tree — it's 170+ GB of GGUFs and would re-walk on every
          # restart.
          command = ["sh", "-c", "mkdir -p /gpu-storage/${local.llama_swap_subpath} && chmod 777 /gpu-storage/${local.llama_swap_subpath}"]

          # Limits on the init container are required for the POD-level
          # cgroup memory.max: kubelet only sets it when every container
          # (init included) has a limit, and Talos's OOM controller only
          # spares cgroups with memory.max set (2026-08-04: 303 PSI-sweep
          # kills against this pod's cgroup).
          resources {
            requests = { cpu = "50m", memory = "32Mi" }
            limits   = { cpu = "200m", memory = "128Mi" }
          }

          volume_mount {
            name       = "models"
            mount_path = "/gpu-storage"
          }
        }

        init_container {
          name  = "install-audiocpp"
          image = local.audiocpp_image
          # Copies audiocpp_server + its libs from the official image onto the
          # PV so llama-swap can spawn it as a child process. Marker-guarded:
          # re-copies only when audiocpp_image_tag changes.
          command = ["bash", "-c", <<-EOT
            set -e
            D=/gpu-storage/${local.llama_swap_subpath}/audiocpp
            if [ "$(cat "$D/.image-marker" 2>/dev/null)" != "${local.audiocpp_image_tag}" ]; then
              rm -rf "$D/bin.tmp" "$D/bin"
              mkdir -p "$D/bin.tmp" "$D/models" "$D/voices"
              cp -r /app/. "$D/bin.tmp/"
              mv "$D/bin.tmp" "$D/bin"
              echo "${local.audiocpp_image_tag}" > "$D/.image-marker"
            fi
          EOT
          ]

          resources {
            requests = { cpu = "50m", memory = "64Mi" }
            limits   = { cpu = "500m", memory = "256Mi" }
          }

          volume_mount {
            name       = "models"
            mount_path = "/gpu-storage"
          }
        }

        init_container {
          name  = "install-tei"
          image = local.tei_image
          # Copies text-embeddings-router + its non-driver shared libs onto the
          # PV so llama-swap can spawn it inside the same nvidia.com/gpu=1 pod.
          # Marker-guarded: re-copies only when tei_image_tag changes.
          command = ["sh", "-c", <<-EOT
            set -e
            D=/gpu-storage/${local.llama_swap_subpath}/tei
            if [ "$(cat "$D/.image-marker" 2>/dev/null)" != "${local.tei_image_tag}" ]; then
              rm -rf "$D/bin.tmp" "$D/lib.tmp" "$D/bin" "$D/lib"
              mkdir -p "$D/bin.tmp" "$D/lib.tmp" "$D/hf"
              BIN="$(command -v text-embeddings-router)"
              cp "$BIN" "$D/bin.tmp/text-embeddings-router"
              chmod 755 "$D/bin.tmp/text-embeddings-router"
              # Copy CUDA runtime libs first with -a so symlinks aren't duplicated on PV.
              find /usr/local/cuda/lib64 -maxdepth 1 \( -type f -o -type l \) -name 'lib*.so*' 2>/dev/null | grep -vE 'libcuda|libnvidia|stubs' | while read -r lib; do
                cp -af "$lib" "$D/lib.tmp/" || true
              done
              # Copy remaining non-driver runtime libs referenced by ldd (never libcuda/nvidia stubs).
              ldd "$BIN" | awk '/=> \// {print $3}' | grep -vE '/(libcuda|libnvidia|libc\.so|libm\.so|libpthread|libdl|librt|ld-linux)' | while read -r lib; do
                base="$(basename "$lib")"
                [ -f "$lib" ] && [ ! -e "$D/lib.tmp/$base" ] && cp -L "$lib" "$D/lib.tmp/$base" || true
              done
              mv "$D/bin.tmp" "$D/bin"
              mv "$D/lib.tmp" "$D/lib"
              echo "${local.tei_image_tag}" > "$D/.image-marker"
            fi
          EOT
          ]

          resources {
            requests = { cpu = "100m", memory = "128Mi" }
            limits   = { cpu = "1000m", memory = "1Gi" }
          }

          volume_mount {
            name       = "models"
            mount_path = "/gpu-storage"
          }
        }

        container {
          name  = "llama-swap"
          image = local.llama_swap_image
          # -watch-config: llama-swap reloads config.yaml when the ConfigMap
          # volume updates.
          args = ["-config", "/config/config.yaml", "-watch-config"]

          port {
            container_port = local.llama_swap_port
            name           = "http"
          }

          # Carried over from the live sd.cpp spike: skips the NVIDIA container
          # toolkit's NVIDIA_REQUIRE_* CUDA version check for the CUDA 13 image.
          env {
            name  = "NVIDIA_DISABLE_REQUIRE"
            value = "true"
          }

          env {
            name  = "LLAMA_CACHE"
            value = "/models"
          }

          # ComfyUI's model tree on the shared PV, for the sd.cpp image models.
          volume_mount {
            name       = "models"
            mount_path = "/comfy-models"
            sub_path   = "comfyui/root/ComfyUI/models"
            read_only  = true
          }

          volume_mount {
            name       = "config"
            mount_path = "/config"
            read_only  = true
          }

          volume_mount {
            name       = "models"
            mount_path = "/models"
            sub_path   = local.llama_swap_subpath
          }

          resources {
            requests = {
              cpu              = "250m"
              memory           = "8Gi"
              "nvidia.com/gpu" = "1"
            }
            limits = {
              # 56Gi (was 40, was 32): sized to the VPA/goldilocks
              # recommendation (56.8G observed need). History: 32Gi +
              # --no-mmap gemma = 48 OOM kills/day (2026-08-03); 40Gi still
              # memcg-OOM-looped on model reloads, and each reload's page-
              # cache churn drove node PSI past the Talos 1.12.1 OOM trigger
              # — this sweep-immune pod's churn got cilium/kube-apiserver
              # killed as collateral (adversarial review, 2026-08-05;
              # docs/worklogs/talos-oom-sweeps-2026-08.md). Weights stay
              # mmap'd/reclaimable; the limit must fit the full co-resident
              # set's host buffers, not just the pinned model.
              memory           = "56Gi"
              "nvidia.com/gpu" = "1"
            }
          }

          liveness_probe {
            http_get {
              path = "/health"
              port = local.llama_swap_port
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            failure_threshold     = 5
          }

          readiness_probe {
            http_get {
              path = "/health"
              port = local.llama_swap_port
            }
            initial_delay_seconds = 10
            period_seconds        = 10
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.llama_swap_config.metadata[0].name
          }
        }

        volume {
          name = "models"
          persistent_volume_claim {
            claim_name = local.platform_cfg.gpu_model_storage_pvc_name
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

resource "kubernetes_service_v1" "llama_swap" {
  metadata {
    name      = "llama-swap"
    namespace = local.llama_swap_ns
    labels    = local.llama_swap_labels
  }

  spec {
    selector = local.llama_swap_labels

    port {
      port        = local.llama_swap_port
      target_port = local.llama_swap_port
      name        = "http"
    }
  }
}

# =============================================================================
# HTTPRoute — Gateway API
# =============================================================================

resource "kubernetes_manifest" "llama_swap_route" {
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "HTTPRoute"
    metadata = {
      name      = "llama-swap"
      namespace = local.llama_swap_ns
    }
    spec = {
      parentRefs = [{
        name      = "main-gateway"
        namespace = "default"
      }]
      hostnames = [local.llama_swap_host]
      rules = [{
        backendRefs = [{
          name = kubernetes_service_v1.llama_swap.metadata[0].name
          port = local.llama_swap_port
        }]
      }]
    }
  }
}
