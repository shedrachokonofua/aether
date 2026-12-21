variables {
  database = "notes"
}

run "fresh_cluster" {
  command = plan
  assert {
    condition = (output.postgresql.parameters["pg_jetstream.enabled"] == "off" &&
      !contains(keys(output.postgresql.parameters), "pg_jetstream.nats_urls") &&
      output.postgresql.parameters["cron.database_name"] == "notes" &&
      output.postgresql.parameters["otel.export_traces"] == "on" &&
      output.postgresql.parameters["pgsentinel_pgssh.enable"] == "on" &&
      output.postgresql.parameters["pgsentinel.db_name"] == "notes" &&
      output.postgresql.parameters["lattice.worker_database"] == "notes" &&
      index(output.extensions[*].name, "pg_jetstream") < index(output.extensions[*].name, "pg_delphi") &&
      index(output.postgresql.shared_preload_libraries, "pg_stat_statements") < index(output.postgresql.shared_preload_libraries, "pg_stat_kcache") &&
    alltrue([for e in output.extensions : e.ensure == "present" && e.version != ""]))
    error_message = "Default dependency order, worker target or idle delivery changed."
  }
}

run "legacy" {
  command = plan
  variables {
    stage          = "legacy"
    extra_preloads = ["gnomon_c"]
  }
  assert {
    condition     = length(output.extensions) == 0 && length(output.postgresql.parameters) == 0 && join(",", output.postgresql.shared_preload_libraries) == "gnomon_c"
    error_message = "A legacy cluster would restart or install extensions."
  }
}

run "roll_preloads" {
  command = plan
  variables {
    stage    = "preload"
    delivery = { cluster = "pilot", urls = "tls://example.invalid", stream = "INGEST" }
  }
  assert {
    condition = (join(",", output.extensions[*].name) == "pg_jetstream,pg_delphi" &&
      output.postgresql.parameters["pg_jetstream.enabled"] == "on" &&
      output.postgresql.parameters["pg_jetstream.databases"] == "notes" &&
      output.postgresql.parameters["pg_jetstream.failover_slot"] == "on" &&
    length([for l in output.postgresql.shared_preload_libraries : l if l == "pg_jetstream"]) == 1)
    error_message = "Keep delivery online and defer new installations until after restart."
  }
}

run "deferred_telemetry" {
  command = plan
  variables {
    defer_telemetry = true
  }
  assert {
    condition = (output.postgresql.parameters["pgsentinel.db_name"] == "notes" &&
      !contains(keys(output.postgresql.parameters), "pgsentinel_pgssh.enable") &&
      !contains(keys(output.postgresql.parameters), "otel.export_traces") &&
    !contains(keys(output.postgresql.parameters), "otel.otlp_endpoint"))
    error_message = "Deferred clusters must retain their previous telemetry settings."
  }
}
