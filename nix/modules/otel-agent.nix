# OpenTelemetry Collector Agent Module
# Reusable module for VM/LXC monitoring - mirrors ansible/roles/vm_monitoring_agent
{ config, lib, pkgs, options, ... }:

with lib;

let
  cfg = config.aether.otel-agent;

  # A scrape that reads its token from a file rendered at runtime (vault-agent)
  # cannot be validated at build time: the file does not exist there.
  hasRuntimeTokenFile = any (sc: sc.bearer_token_file != null) cfg.prometheusScrapeConfigs;

  featureGateArgs = concatMapStringsSep " " (g: "--feature-gates=+${g}") cfg.featureGates;

  # With feature gates, the collector is started (and validated) here rather
  # than by the module: the module's build-time validation (26.11) cannot be
  # given feature gates, and a receiver that needs one fails it.
  gatedConfig =
    let
      generated = (pkgs.formats.yaml { }).generate "config.yaml" config.services.opentelemetry-collector.settings;
    in
    if hasRuntimeTokenFile then generated
    else pkgs.runCommandLocal "config.yaml" { } ''
      cp ${generated} $out
      ${getExe config.services.opentelemetry-collector.package} validate --config=file:$out ${featureGateArgs}
    '';
in
{
  options.aether.otel-agent = {
    enable = mkEnableOption "Aether OTEL monitoring agent";

    otlpEndpoint = mkOption {
      type = types.str;
      default = "https://otel.home.shdr.ch";
      description = "OTLP HTTP endpoint to export telemetry to";
    };

    # Parameterized scrape configs - like prometheus_scrape_configs in Ansible
    prometheusScrapeConfigs = mkOption {
      type = types.listOf (types.submodule {
        options = {
          job_name = mkOption { type = types.str; };
          scrape_interval = mkOption { type = types.str; default = "15s"; };
          targets = mkOption { type = types.listOf types.str; };
          metrics_path = mkOption { type = types.nullOr types.str; default = null; };
          scrape_timeout = mkOption { type = types.nullOr types.str; default = null; };
          # A file holding a bearer token, readable by the collector.
          bearer_token_file = mkOption { type = types.nullOr types.str; default = null; };
        };
      });
      default = [];
      example = [
        { job_name = "caddy"; scrape_interval = "15s"; targets = [ "localhost:2019" ]; }
        { job_name = "adguard"; scrape_interval = "15s"; targets = [ "localhost:9618" ]; }
      ];
      description = "Prometheus scrape configurations for local services";
    };

    hostMetrics = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable host metrics collection (CPU, memory, disk, etc.)";
      };
      collectionInterval = mkOption {
        type = types.str;
        default = "15s";
        description = "Collection interval for host metrics";
      };
      initialDelay = mkOption {
        type = types.str;
        default = "1s";
        description = "Initial delay before collecting host metrics";
      };
    };

    journald = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable journald log collection";
      };
      units = mkOption {
        type = types.listOf types.str;
        default = [];
        example = [ "sshd" "nginx" ];
        description = "Specific systemd units to monitor (empty = all)";
      };
      matches = mkOption {
        type = types.listOf (types.attrsOf types.str);
        default = [];
        example = [ { _SYSTEMD_UNIT = "caddy.service"; } { SYSLOG_IDENTIFIER = "kernel"; } ];
        description = ''
          Raw journald matches (ORed), added after the ones built from
          `units`. Lets a host select entries by any journal field, such as
          SYSLOG_IDENTIFIER=kernel.
        '';
      };
      flattenEntries = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Ship each entry the way the Fedora agent (ansible role
          vm_monitoring_agent) does: the unit, priority, syslog identifier and
          container name become the log attributes journald.unit.name,
          journald.priority.number, syslog.identifier and container.name, and
          MESSAGE becomes the body. ClickHouse views that read
          LogAttributes['syslog.identifier'] or a plain-text Body need this.
        '';
      };
    };

    podmanStats = {
      endpoint = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "unix:///run/podman/podman.sock";
        description = ''
          Podman API socket to collect container CPU and memory from (null =
          off). The rootful socket (/run/podman/podman.sock) is group
          `podman`; unless runAsRoot is set, the collector joins that group,
          which, as with docker, is equivalent to root on the host.
        '';
      };
      collectionInterval = mkOption {
        type = types.str;
        default = "15s";
        description = "Collection interval for container stats";
      };
    };

    filelog = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable file log collection";
      };
      patterns = mkOption {
        type = types.listOf types.str;
        default = [
          "/var/log/*.log"
        ];
        example = [
          "/var/log/*.log"
          "/var/lib/docker/containers/*/*-json.log"
        ];
        description = "File patterns to collect logs from";
      };
    };

    jsonFilelogs = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          include = mkOption {
            type = types.listOf types.str;
            description = "File patterns to include";
          };
          exclude = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "File patterns to exclude";
          };
          timestampField = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "ts";
            description = "JSON field containing a timestamp (null = use log time)";
          };
          timestampLayoutType = mkOption {
            type = types.enum [ "epoch" "gotime" ];
            default = "epoch";
            description = "Timestamp parser layout type";
          };
          timestampLayout = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Timestamp parser layout (defaults to seconds for epoch)";
          };
          startAt = mkOption {
            type = types.enum [ "beginning" "end" ];
            default = "end";
            description = "Where the filelog receiver starts when no cursor exists";
          };
          resourceAttributes = mkOption {
            type = types.attrsOf types.str;
            default = {};
            example = { "log.source" = "zeek"; };
            description = "Resource attributes to add (useful for routing)";
          };
        };
      });
      default = {};
      example = {
        zeek = {
          include = [ "/var/lib/zeek/logs/*.log" "/var/lib/zeek/logs/**/*.log" ];
          exclude = [ "/var/lib/zeek/logs/stats.log" ];
          timestampField = "ts";
          resourceAttributes = { "log.source" = "zeek"; };
        };
      };
      description = "Named JSON filelog receivers with automatic parsing";
    };

    otlpReceiver = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable OTLP receiver for receiving telemetry from apps";
      };
    };

    storagePath = mkOption {
      type = types.str;
      default = "/var/lib/opentelemetry-collector";
      description = "Path for OTEL collector persistent storage (cursor positions, etc.)";
    };

    # The options below default to off and leave the generated configuration
    # of hosts that do not set them unchanged.

    runAsRoot = mkOption {
      type = types.bool;
      default = false;
      description = "Run the collector as root instead of a dynamic user (to read or delete files of other services).";
    };

    featureGates = mkOption {
      type = types.listOf types.str;
      default = [];
      example = [ "filelog.allowFileDeletion" ];
      description = "Collector feature gates to enable (--feature-gates=+name).";
    };

    selfTelemetryOtlp = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Push the collector's own metrics to otlpEndpoint instead of serving
        them on localhost:8888 (needed where another collector owns 8888).
      '';
    };

    # jsonFilelogs covers JSON files that join the main logs pipeline. This
    # is for a file source that needs receiver settings jsonFilelogs does not
    # expose (delete_after_read, retry_on_failure, its own cursor directory)
    # and a pipeline of its own.
    extraLogPipelines = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          receiver = mkOption {
            type = types.attrsOf types.anything;
            description = "filelog receiver settings (without `storage`, which is set from `storage` below).";
          };
          storage = mkOption {
            type = types.attrsOf types.anything;
            description = "file_storage extension settings holding this receiver's cursor.";
          };
          resourceAttributes = mkOption {
            type = types.attrsOf types.str;
            default = {};
            description = "Resource attributes inserted on this pipeline's logs (e.g. log.source for central routing).";
          };
        };
      });
      default = {};
      description = ''
        Named filelog pipelines with their own cursor storage and resource
        attributes, exported like the main logs pipeline.
      '';
    };
  };

  config = mkIf cfg.enable {
    # NixOS 26.11 validates the collector config at build time. A scrape that
    # reads its token from a file rendered at runtime (vault-agent) cannot
    # pass there: the file does not exist in the build sandbox. With feature
    # gates the validation happens in gatedConfig above instead. The option
    # does not exist on 25.11, hence the guard.
    services.opentelemetry-collector = {
      ${if options.services.opentelemetry-collector ? validateConfigFile then "validateConfigFile" else null} =
        !hasRuntimeTokenFile && cfg.featureGates == [];
      enable = true;
      package = pkgs.opentelemetry-collector-contrib;
      settings = {
        receivers = mkMerge [
          # OTLP receiver for apps to send telemetry
          (mkIf cfg.otlpReceiver.enable {
            otlp = {
              protocols = {
                grpc = { endpoint = "127.0.0.1:4317"; };
                http = { endpoint = "127.0.0.1:4318"; };
              };
            };
          })

          # Prometheus receiver (if scrape configs provided)
          (mkIf (cfg.prometheusScrapeConfigs != []) {
            prometheus = {
              config = {
                scrape_configs = map (sc: {
                  job_name = sc.job_name;
                  scrape_interval = sc.scrape_interval;
                  static_configs = [{ targets = sc.targets; }];
                } // optionalAttrs (sc.metrics_path != null) {
                  metrics_path = sc.metrics_path;
                } // optionalAttrs (sc.scrape_timeout != null) {
                  scrape_timeout = sc.scrape_timeout;
                } // optionalAttrs (sc.bearer_token_file != null) {
                  authorization = {
                    type = "Bearer";
                    credentials_file = sc.bearer_token_file;
                  };
                }) cfg.prometheusScrapeConfigs;
              };
            };
          })

          # Host metrics receiver
          (mkIf cfg.hostMetrics.enable {
            hostmetrics = {
              collection_interval = cfg.hostMetrics.collectionInterval;
              initial_delay = cfg.hostMetrics.initialDelay;
              scrapers = {
                cpu = {};
                disk = {};
                filesystem = {};
                load = {};
                memory = {};
                network = {};
                paging = {};
                processes = {};
                process = {};
                system = {};
              };
            };
          })

          # Journald receiver
          (mkIf cfg.journald.enable {
            journald = {
              directory = "/var/log/journal";
              storage = "file_storage/journald_checkpoint";
            } // (optionalAttrs (cfg.journald.units != [] || cfg.journald.matches != []) {
              matches = (map (unit: { _SYSTEMD_UNIT = unit; }) cfg.journald.units) ++ cfg.journald.matches;
            }) // (optionalAttrs cfg.journald.flattenEntries {
              # Same operators as ansible/roles/vm_monitoring_agent.
              convert_message_bytes = true;
              operators =
                (map (f: {
                  type = "copy";
                  from = "body.${f.from}";
                  to = ''attributes["${f.to}"]'';
                  "if" = "body.${f.from} != nil";
                }) [
                  { from = "_SYSTEMD_UNIT"; to = "journald.unit.name"; }
                  { from = "PRIORITY"; to = "journald.priority.number"; }
                  { from = "SYSLOG_IDENTIFIER"; to = "syslog.identifier"; }
                  { from = "CONTAINER_NAME"; to = "container.name"; }
                ])
                ++ [{
                  type = "move";
                  id = "set-body";
                  from = "body.MESSAGE";
                  to = "body";
                  "if" = "body.MESSAGE != nil";
                }];
            });
          })

          # Podman container stats
          (mkIf (cfg.podmanStats.endpoint != null) {
            podman_stats = {
              endpoint = cfg.podmanStats.endpoint;
              collection_interval = cfg.podmanStats.collectionInterval;
              initial_delay = "1s";
              timeout = "5s";
            };
          })

          # Filelog receiver
          (mkIf cfg.filelog.enable {
            filelog = {
              storage = "file_storage/filelog_checkpoint";
              include = cfg.filelog.patterns;
            };
          })

          # Named filelog pipelines with their own cursor storage
          (mapAttrs' (name: p: nameValuePair "filelog/${name}"
            (p.receiver // { storage = "file_storage/${name}_cursor"; })) cfg.extraLogPipelines)

          # JSON filelog receivers (generic, configurable per-VM)
          (mapAttrs' (name: jfCfg: nameValuePair "filelog/${name}" ({
            storage = "file_storage/${name}_checkpoint";
            include = jfCfg.include;
            exclude = jfCfg.exclude;
            start_at = jfCfg.startAt;
            include_file_name = true;
            operators = [
              ({
                type = "json_parser";
              } // optionalAttrs (jfCfg.timestampField != null) {
                timestamp = {
                  parse_from = "attributes.${jfCfg.timestampField}";
                  layout_type = jfCfg.timestampLayoutType;
                  layout = if jfCfg.timestampLayout != null then jfCfg.timestampLayout else "s";
                };
              })
            ];
          } // optionalAttrs (jfCfg.resourceAttributes != {}) {
            resource = jfCfg.resourceAttributes;
          })) cfg.jsonFilelogs)
        ];

        # Extensions for persistent storage (cursor positions)
        extensions = mkMerge [
          (mkIf cfg.journald.enable {
            "file_storage/journald_checkpoint" = {
              directory = cfg.storagePath;
              create_directory = true;
            };
          })
          (mkIf cfg.filelog.enable {
            "file_storage/filelog_checkpoint" = {
              directory = cfg.storagePath;
              create_directory = true;
            };
          })
          # JSON filelog checkpoints
          (mapAttrs' (name: _: nameValuePair "file_storage/${name}_checkpoint" {
            directory = cfg.storagePath;
            create_directory = true;
          }) cfg.jsonFilelogs)
          (mapAttrs' (name: p: nameValuePair "file_storage/${name}_cursor" p.storage) cfg.extraLogPipelines)
        ];

        processors = {
          batch = {
            send_batch_size = 1000;
            timeout = "10s";
          };
          # Drop otelcol-contrib file discovery spam from journald before export
          "filter/drop_otel_noise" = {
            error_mode = "ignore";  # Skip logs where condition can't be evaluated (e.g., no SYSLOG_IDENTIFIER)
            logs = {
              log_record = [
                ''IsMap(body) and body["SYSLOG_IDENTIFIER"] == "otelcol-contrib"''
              ] ++ optional cfg.journald.flattenEntries
                # The same entries once flattened.
                ''attributes["syslog.identifier"] == "otelcol-contrib"'';
            };
          };
          # Use resourcedetection to auto-detect hostname from OS
          resourcedetection = {
            detectors = [ "system" ];
            system = {
              hostname_sources = [ "os" ];
              resource_attributes = {
                "host.name".enabled = true;
                "os.type".enabled = true;
                "os.description".enabled = true;
              };
            };
          };
          # Set service.name from detected host.name
          transform = {
            log_statements = [{
              context = "resource";
              statements = [
                ''set(attributes["service.name"], attributes["host.name"]) where attributes["service.name"] == nil''
              ];
            }];
            metric_statements = [{
              context = "resource";
              statements = [
                ''set(attributes["service.name"], attributes["host.name"]) where attributes["service.name"] == nil''
              ];
            }];
          };
          # Add static attributes (also gives Metatron Hygiene zero-daemon NixOS
          # version, revision, and kernel visibility via the existing OTel pipeline)
          resource = {
            attributes = [
              { key = "os.type"; value = "NixOS"; action = "insert"; }
              { key = "nixos.version"; value = config.system.nixos.version; action = "upsert"; }
              { key = "nixos.label"; value = config.system.nixos.label; action = "upsert"; }
              { key = "nixos.revision"; value = (config.system.nixos.revision or ""); action = "upsert"; }
              { key = "nixos.kernel"; value = (lib.attrByPath [ "boot" "kernelPackages" "kernel" "version" ] "" config); action = "upsert"; }
            ];
          };
        } // mapAttrs' (name: p: nameValuePair "resource/${name}" {
          attributes = mapAttrsToList (key: value: { inherit key value; action = "insert"; }) p.resourceAttributes;
        }) (filterAttrs (_: p: p.resourceAttributes != {}) cfg.extraLogPipelines);

        exporters = {
          otlphttp = {
            endpoint = cfg.otlpEndpoint;
          };
        };

        service = {
          # Only log warnings/errors - info level logs file discovery spam
          telemetry = {
            logs = {
              level = "WARN";
              encoding = "json";
            };
          } // optionalAttrs cfg.selfTelemetryOtlp {
            metrics.readers = [{
              periodic.exporter.otlp = {
                protocol = "http/protobuf";
                endpoint = cfg.otlpEndpoint;
              };
            }];
          };

          extensions =
            (optional cfg.journald.enable "file_storage/journald_checkpoint") ++
            (optional cfg.filelog.enable "file_storage/filelog_checkpoint") ++
            (map (name: "file_storage/${name}_checkpoint") (attrNames cfg.jsonFilelogs)) ++
            (map (name: "file_storage/${name}_cursor") (attrNames cfg.extraLogPipelines));
          pipelines = {
            metrics = {
              receivers =
                (optional cfg.otlpReceiver.enable "otlp") ++
                (optional (cfg.prometheusScrapeConfigs != []) "prometheus") ++
                (optional cfg.hostMetrics.enable "hostmetrics") ++
                (optional (cfg.podmanStats.endpoint != null) "podman_stats");
              processors = [ "batch" "resourcedetection" "transform" "resource" ];
              exporters = [ "otlphttp" ];
            };
            logs = {
              receivers =
                (optional cfg.otlpReceiver.enable "otlp") ++
                (optional cfg.journald.enable "journald") ++
                (optional cfg.filelog.enable "filelog") ++
                (map (name: "filelog/${name}") (attrNames cfg.jsonFilelogs));
              processors = [ "filter/drop_otel_noise" "batch" "resourcedetection" "transform" "resource" ];
              exporters = [ "otlphttp" ];
            };
            traces = mkIf cfg.otlpReceiver.enable {
              receivers = [ "otlp" ];
              processors = [ "batch" "resourcedetection" "transform" "resource" ];
              exporters = [ "otlphttp" ];
            };
          } // mapAttrs' (name: p: nameValuePair "logs/${name}" {
            receivers = [ "filelog/${name}" ];
            processors = [ "batch" "resourcedetection" "transform" "resource" ]
              ++ optional (p.resourceAttributes != {}) "resource/${name}";
            exporters = [ "otlphttp" ];
          }) cfg.extraLogPipelines;
        };
      };
    };

    # Wait for cloud-init-hostname to complete so hostname is set correctly (VMs only)
    systemd.services.opentelemetry-collector.after =
      optional config.services.cloud-init.enable "cloud-init-hostname.service";

    # Bound the agent (2026-12-06): when ingest stalled for hours, every
    # agent buffered its backlog in memory; on home-gateway-stack (4 GiB)
    # that starved Caddy and froze the VM, taking every site down. At the
    # cap systemd restarts the agent and the backlog is dropped instead.
    # Hosts override as needed (bastion, openbao set their own).
    systemd.services.opentelemetry-collector.environment.GOMEMLIMIT = mkDefault "512MiB";

    systemd.services.opentelemetry-collector.serviceConfig = mkMerge [
      { MemoryMax = mkDefault "768M"; }
      # The module's own command line plus the feature gates, on the same
      # settings rendered the way the module renders them (gatedConfig).
      (mkIf (cfg.featureGates != []) {
        ExecStart = mkForce "${getExe config.services.opentelemetry-collector.package} --config=file:${gatedConfig} ${featureGateArgs}";
      })
      (mkIf cfg.runAsRoot {
        DynamicUser = mkForce false;
        User = "root";
        Group = "root";
      })
      # The rootful podman socket is group podman (0660).
      (mkIf (cfg.podmanStats.endpoint != null && !cfg.runAsRoot) {
        SupplementaryGroups = [ "podman" ];
      })
    ];
  };
}
