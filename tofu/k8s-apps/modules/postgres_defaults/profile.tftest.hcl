variables {
  database     = "notes"
  service_name = "notes-postgres"
}

run "fresh_cluster" {
  command = plan
  assert {
    condition = (output.postgresql.parameters["pg_jetstream.enabled"] == "off" &&
      !contains(keys(output.postgresql.parameters), "pg_jetstream.nats_urls") &&
      output.postgresql.parameters["cron.database_name"] == "notes" &&
      output.postgresql.parameters["otel.export_traces"] == "on" &&
      output.postgresql.parameters["otel.trace_min_duration"] == "20ms" &&
      output.postgresql.parameters["otel.service_name"] == "notes-postgres" &&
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

run "deferred_traces" {
  command = plan
  variables {
    defer_traces = true
  }
  assert {
    condition = (output.postgresql.parameters["pgsentinel_pgssh.enable"] == "on" &&
    length([for k in keys(output.postgresql.parameters) : k if startswith(k, "otel.")]) == 0)
    error_message = "Holding traces must leave history on and set no trace parameter."
  }
}

run "deferred_history" {
  command = plan
  variables {
    defer_history = true
  }
  assert {
    condition = (output.postgresql.parameters["otel.export_traces"] == "on" &&
      output.postgresql.parameters["pgsentinel.db_name"] == "notes" &&
    !contains(keys(output.postgresql.parameters), "pgsentinel_pgssh.enable"))
    error_message = "Holding history must leave traces on and avoid a restart."
  }
}

run "exclude_preloads" {
  command = plan
  variables {
    exclude_preloads = ["pg_durable"]
  }
  assert {
    condition = (!contains(output.postgresql.shared_preload_libraries, "pg_durable") &&
      length([for k in keys(output.postgresql.parameters) : k if startswith(k, "pg_durable.")]) == 0 &&
    contains(output.postgresql.shared_preload_libraries, "pg_lattice"))
    error_message = "Excluding a preload must omit it and its parameters without touching other libraries."
  }
}
