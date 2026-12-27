# One-time proof that stored logs hold no login from a URL. The Job prints fake
# lines for the node and central collectors, then sends fake logins through the
# home gateway so its Caddy access log gets real rows. The rows in
# otel.otel_logs are the proof: a completed Job proves nothing. There is no TTL,
# so an apply does not recreate the Job and send the probes again.
resource "kubernetes_job_v1" "log_redaction_canary" {
  depends_on = [helm_release.otel_collector_daemonset]

  metadata {
    name      = "log-redaction-canary"
    namespace = module.namespace["observability"].name
  }

  spec {
    backoff_limit = 0

    template {
      metadata {
        labels = {
          app = "log-redaction-canary"
        }
      }

      spec {
        restart_policy                  = "Never"
        automount_service_account_token = false
        enable_service_links            = false

        container {
          name = "canary"
          # curlimages/curl 8.24.0
          image = "docker.io/curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c"

          # Each probe is sent once. The gateway's answer does not matter, and
          # curl stays silent so that stdout holds only the fake lines.
          command = ["/bin/sh", "-c", <<-EOT
            cat <<'LINES'
            redaction-canary query http://example.test/xmltv.php?username=u&password=FAKE-not-real
            redaction-canary movie http://example.test/movie/FAKE-user/FAKE-not-real/123.mkv
            redaction-canary timeshift http://example.test/timeshift/FAKE-user/FAKE-not-real/60/start/1.ts
            redaction-canary m3u http://example.test/m3u-stream/live/FAKE-user/FAKE-not-real/7
            redaction-canary tuliprox https://tuliprox.home.shdr.ch/FAKE-user/FAKE-not-real/456
            redaction-canary logo https://tuliprox.home.shdr.ch/resource/m3u/FAKE-user/FAKE-not-real/7/logo
            redaction-canary xtream-resource https://tuliprox.home.shdr.ch/resource/live/FAKE-user/FAKE-not-real/7/logo
            redaction-canary epg-resource https://tuliprox.home.shdr.ch/resource/epg/FAKE-user/FAKE-not-real/xFAKEICON
            redaction-canary hls https://tuliprox.home.shdr.ch/hls/FAKE-user/FAKE-not-real/1/2/7/xFAKEPART
            {"canary":"redaction-canary gw-m3u","request":{"host":"tuliprox.home.shdr.ch","uri":"/m3u-stream/FAKE-user/FAKE-not-real/7.ts"}}
            {"canary":"redaction-canary gw-live","request":{"host":"tuliprox.home.shdr.ch","uri":"/live/FAKE-user/FAKE-not-real/7"}}
            {"canary":"redaction-canary gw-bare","request":{"host":"tuliprox.home.shdr.ch","uri":"/FAKE-user/FAKE-not-real/7"}}
            {"canary":"redaction-canary gw-logo","request":{"host":"tuliprox.home.shdr.ch","uri":"/resource/m3u/1FAKE-user/FAKE-not-real/7/logo"}}
            {"canary":"redaction-canary gw-hls","request":{"host":"tuliprox.home.shdr.ch","uri":"/hls/FAKE-user/FAKE-not-real/1/2/7/xFAKEPART"}}
            redaction-canary control https://example.test/3/movie/550/images/1 get.php?type=m3u_plus pwd=/home/x
            {"canary":"redaction-canary gw-control","request":{"host":"example.test","uri":"/live/FAKE-user/FAKE-visible/7"}}
            LINES

            for path in \
              "/xmltv.php?username=FAKE-user&password=FAKE-not-real&redaction_canary=$POD_NAME" \
              "/live/FAKE-user/FAKE-not-real/7?redaction_canary=$POD_NAME" \
              "/FAKE-user/FAKE-not-real/456?redaction_canary=$POD_NAME" \
              "/resource/m3u/1FAKE-user/FAKE-not-real/7/logo?redaction_canary=$POD_NAME"
            do
              curl -q -s -o /dev/null --max-time 30 "https://tuliprox.home.shdr.ch$path" || true
            done
          EOT
          ]

          env {
            name = "POD_NAME"
            value_from {
              field_ref {
                field_path = "metadata.name"
              }
            }
          }

          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { cpu = "200m", memory = "128Mi" }
          }

          # The image's curl_user, numeric so that run_as_non_root can check it.
          security_context {
            allow_privilege_escalation = false
            run_as_non_root            = true
            run_as_user                = 100
            run_as_group               = 101
            capabilities {
              drop = ["ALL"]
            }
          }
        }
      }
    }
  }

  timeouts {
    create = "10m"
  }

  lifecycle {
    # Kyverno owns priorityClassName via namespace-tier defaulting; ignoring only this field prevents perpetual Terraform rollouts and immutable Job replacements.
    ignore_changes = [spec[0].template[0].spec[0].priority_class_name]
  }
}
