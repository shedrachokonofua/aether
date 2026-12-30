#!/bin/sh
# Verifies the eight AWS, GCP, and OCI security alert rules in
# tofu/k8s-platform/grafana_assets/alerting/rules/cloud-audit.yml unchanged
# against the real Vigil arrival migration file on ClickHouse 26.8.
# Uses POSIX sh + yq + clickhouse + git + coreutils (no Python; AGENTS.md rule 8).
set -eu

RULE_FILE="${RULE_FILE:-tofu/k8s-platform/grafana_assets/alerting/rules/cloud-audit.yml}"
MIGRATION_GLOB="${MIGRATION_GLOB:-clickhouse/migrations/*_vigil_audit_arrivals.sql}"

for tool in clickhouse yq git sha256sum awk sed grep; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "FAIL: missing required tool: $tool" >&2
    exit 1
  fi
done

if [ ! -f "$RULE_FILE" ]; then
  echo "FAIL: rule file not found: $RULE_FILE" >&2
  exit 1
fi

MIGRATION_FILE=""
migration_count=0
for candidate in $MIGRATION_GLOB; do
  if [ -f "$candidate" ]; then
    MIGRATION_FILE="$candidate"
    migration_count=$((migration_count + 1))
  fi
done
if [ "$migration_count" -ne 1 ]; then
  echo "FAIL: expected exactly 1 migration matching ${MIGRATION_GLOB}, found ${migration_count}" >&2
  exit 1
fi

TESTED_SHA="$(git rev-parse HEAD)"
CH_VERSION="$(clickhouse local --query "SELECT version()")"
echo "tested_sha=${TESTED_SHA}"
echo "clickhouse_version=${CH_VERSION}"
echo "migration_file=${MIGRATION_FILE}"

case "$CH_VERSION" in
  26.8.*)
    ;;
  *)
    echo "FAIL: expected ClickHouse 26.8.*, got ${CH_VERSION}" >&2
    exit 1
    ;;
esac

MIGRATION_SQL="$(cat "$MIGRATION_FILE")"

# Minimal otel.otel_logs table matching the columns used by the arrival view
# (clickhouse/20-otel-schema.sql).
OTEL_SCHEMA_SQL="
CREATE DATABASE IF NOT EXISTS otel;
CREATE DATABASE IF NOT EXISTS aether;
CREATE TABLE otel.otel_logs (
  Timestamp DateTime64(9),
  ServiceName LowCardinality(String),
  Body String,
  ResourceAttributes Map(LowCardinality(String), String)
) ENGINE = MergeTree
ORDER BY Timestamp;
"

TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_WORK"' EXIT INT TERM

extract_sql() {
  _uid="$1"
  _yq=".groups[].rules[] | select(.uid == \"${_uid}\") | .data[] | select(.refId == \"A\") | .model.rawSql"
  _out="$(yq -r "$_yq" "$RULE_FILE")"
  if [ -z "$_out" ] || [ "$_out" = "null" ]; then
    echo "FAIL: empty rawSql for ${_uid} in ${RULE_FILE}" >&2
    exit 1
  fi
  printf '%s' "$_out"
}

# Escape single quotes for ClickHouse SQL string literals.
sql_quote() {
  printf '%s' "$1" | sed "s/'/''/g"
}

insert_otel_log() {
  _provider="$1"
  _collector="$2"
  _ts_expr="$3"
  _body="$4"
  _qbody="$(sql_quote "$_body")"
  printf "INSERT INTO otel.otel_logs (Timestamp, ServiceName, Body, ResourceAttributes) VALUES (%s, 'vigil', '%s', map('provider', '%s', 'collector', '%s'));\n" \
    "$_ts_expr" "$_qbody" "$_provider" "$_collector"
}

# Insert directly into aether.vigil_audit_arrivals only when simulating an
# earlier arrival whose ArrivedAt has already left the 20-minute window.
insert_past_arrival() {
  _provider="$1"
  _collector="$2"
  _event_id="$3"
  _ts_expr="$4"
  _arrived_expr="$5"
  _body="$6"
  _qbody="$(sql_quote "$_body")"
  printf "INSERT INTO aether.vigil_audit_arrivals (Timestamp, ArrivedAt, Provider, Collector, EventId, Body) VALUES (%s, %s, '%s', '%s', '%s', '%s');\n" \
    "$_ts_expr" "$_arrived_expr" "$_provider" "$_collector" "$_event_id" "$_qbody"
}

emit_case() {
  _label="$1"
  _uid="$2"
  _case_name="$3"
  _expected="$4"
  _setup_sql="$5"
  _query="$6"
  printf "TRUNCATE TABLE otel.otel_logs;\n"
  printf "TRUNCATE TABLE aether.vigil_audit_arrivals;\n"
  if [ -n "$_setup_sql" ]; then
    printf "%s\n" "$_setup_sql"
  fi
  printf "SELECT '__CASE__%s|%s|%s|%s' AS __cicada_case_marker;\n" "$_label" "$_uid" "$_case_name" "$_expected"
  printf "%s;\n" "$_query"
  printf "SELECT '__END__' AS __cicada_end_marker;\n"
}

emit_rule_matrix() {
  _label="$1"
  _uid="$2"
  _provider="$3"
  _collector="$4"
  _match_body="$5"
  _nonmatch_body="$6"
  _query="$7"
  _event_id="evt-1"

  # 1. Qualifying record 20 minutes late arriving now via the MV: must count 1.
  _s1="$(
    insert_otel_log "$_provider" "$_collector" "now() - INTERVAL 20 MINUTE" "$_match_body"
    printf "SELECT throwIf(count() != 1, 'late-20m fixture did not enter arrivals table') FROM aether.vigil_audit_arrivals;\n"
  )"
  emit_case "$_label" "$_uid" "late-20m" "1" "$_s1" "$_query"

  # 2. Two recent copies of the same (Provider, Collector, EventId): must count 1.
  _s2="$(
    insert_otel_log "$_provider" "$_collector" "now() - INTERVAL 1 MINUTE" "$_match_body"
    insert_otel_log "$_provider" "$_collector" "now() - INTERVAL 1 MINUTE" "$_match_body"
    printf "SELECT throwIf(count() != 2, 'two-recent-copies fixture did not enter arrivals table') FROM aether.vigil_audit_arrivals;\n"
  )"
  emit_case "$_label" "$_uid" "two-recent-copies" "1" "$_s2" "$_query"

  # 3. Copy arriving now after the first arrival left the 20m window: must count 0.
  _s3="$(
    insert_past_arrival "$_provider" "$_collector" "$_event_id" "now() - INTERVAL 30 MINUTE" "now() - INTERVAL 25 MINUTE" "$_match_body"
    insert_otel_log "$_provider" "$_collector" "now() - INTERVAL 30 MINUTE" "$_match_body"
    printf "SELECT throwIf(count() != 2, 'expired-first-arrival fixture did not enter arrivals table') FROM aether.vigil_audit_arrivals;\n"
  )"
  emit_case "$_label" "$_uid" "copy-after-expired-first-arrival" "0" "$_s3" "$_query"

  # 4. Newly arrived 30-day-old event: must count 0.
  _s4="$(
    insert_otel_log "$_provider" "$_collector" "now() - INTERVAL 30 DAY" "$_match_body"
    printf "SELECT throwIf(count() != 1, 'stale-30d fixture did not enter arrivals table') FROM aether.vigil_audit_arrivals;\n"
  )"
  emit_case "$_label" "$_uid" "stale-30d" "0" "$_s4" "$_query"

  # 5. Nonmatching event that still enters aether.vigil_audit_arrivals: must count 0.
  _s5="$(
    insert_otel_log "$_provider" "$_collector" "now() - INTERVAL 1 MINUTE" "$_nonmatch_body"
    printf "SELECT throwIf(count() != 1, 'nonmatching fixture did not enter arrivals table') FROM aether.vigil_audit_arrivals;\n"
  )"
  emit_case "$_label" "$_uid" "nonmatching" "0" "$_s5" "$_query"

  # 6. Empty input: must return 0.
  emit_case "$_label" "$_uid" "empty" "0" "" "$_query"
}

run_batch() {
  _batch_file="$1"
  _out_file="$2"
  _err_file="$3"
  {
    printf '%s\n' "$OTEL_SCHEMA_SQL"
    printf '%s\n' "$MIGRATION_SQL"
    cat "$_batch_file"
  } | clickhouse local --multiquery --output-format TabSeparatedWithNames >"$_out_file" 2>"$_err_file"
}

# Evaluates a batch output stream. Prints each case result.
# Returns 0 if every case returned one numeric 'value' matching expected,
# 1 if any case had a value mismatch (with valid numeric 'value' shape),
# 2 if any case had a missing marker, wrong header, wrong row count, or non-numeric value.
evaluate_batch_output() {
  _out_file="$1"
  _expected_cases="$2"
  _mode="$3"
  awk -v expected_cases="$_expected_cases" -v mode="$_mode" '
    BEGIN {
      in_case = 0
      nlines = 0
      seen = 0
      mismatches = 0
      shape_errors = 0
    }
    /^__CASE__/ {
      meta = substr($0, 9)
      split(meta, parts, "|")
      label = parts[1]
      uid = parts[2]
      cname = parts[3]
      expected = parts[4]
      in_case = 1
      nlines = 0
      next
    }
    /^__END__$/ {
      if (!in_case) {
        printf "FAIL: stray __END__ marker\n" > "/dev/stderr"
        shape_errors++
        next
      }
      in_case = 0
      seen++
      if (nlines < 1 || lines[nlines] != "__cicada_end_marker") {
        printf "FAIL: [%s] uid=%s case=%s missing end marker header\n", label, uid, cname > "/dev/stderr"
        shape_errors++
        next
      }
      nlines--
      if (nlines != 2 || lines[1] != "value") {
        printf "FAIL: [%s] uid=%s case=%s expected header \"value\" and 1 row, got lines=%d header=\"%s\"\n", label, uid, cname, nlines, lines[1] > "/dev/stderr"
        shape_errors++
        next
      }
      val = lines[2]
      if (val !~ /^[0-9]+$/) {
        printf "FAIL: [%s] uid=%s case=%s non-numeric value=\"%s\"\n", label, uid, cname, val > "/dev/stderr"
        shape_errors++
        next
      }
      if (mode == "rule") {
        printf "case=%s uid=%s expected=%s actual=%s\n", cname, uid, expected, val
      } else {
        printf "control=%s case=%s uid=%s expected=%s actual=%s\n", label, cname, uid, expected, val
      }
      if (val != expected) {
        if (mode == "rule") {
          printf "FAIL: uid=%s case=%s expected=%s actual=%s\n", uid, cname, expected, val > "/dev/stderr"
        }
        mismatches++
      }
      next
    }
    in_case {
      nlines++
      lines[nlines] = $0
    }
    END {
      if (in_case) {
        printf "FAIL: unterminated case %s/%s\n", uid, cname > "/dev/stderr"
        shape_errors++
      }
      if (seen != expected_cases) {
        printf "FAIL: expected %d cases in batch, observed %d\n", expected_cases, seen > "/dev/stderr"
        shape_errors++
      }
      if (shape_errors > 0) exit 2
      if (mismatches > 0) exit 1
      exit 0
    }
  ' "$_out_file"
}

RULES_BATCH="$TMPDIR_WORK/rules.sql"
RULES_OUT="$TMPDIR_WORK/rules.out"
RULES_ERR="$TMPDIR_WORK/rules.err"
: > "$RULES_BATCH"

add_rule() {
  _uid="$1"
  _provider="$2"
  _collector="$3"
  _match_body="$4"
  _nonmatch_body="$5"
  _sql="$(extract_sql "$_uid")"
  _hash="$(printf '%s' "$_sql" | sha256sum | awk '{print $1}')"
  echo "sha256[${_uid}]=${_hash}"
  emit_rule_matrix "rule" "$_uid" "$_provider" "$_collector" "$_match_body" "$_nonmatch_body" "$_sql" >> "$RULES_BATCH"
}

add_rule \
  "cloud-audit-aws-root-or-console-login" \
  "aws" \
  "aws.cloudtrail" \
  '{"event_id":"evt-1","event_name":"ConsoleLogin","raw":{"userIdentity":{"type":"Root"},"additionalEventData":{"MFAUsed":"Yes"}}}' \
  '{"event_id":"evt-1","event_name":"ConsoleLogin","raw":{"userIdentity":{"type":"IAMUser"},"additionalEventData":{"MFAUsed":"Yes"}}}'

add_rule \
  "cloud-audit-aws-iam-mutation" \
  "aws" \
  "aws.cloudtrail" \
  '{"event_id":"evt-1","event_source":"iam.amazonaws.com","event_name":"CreateRole"}' \
  '{"event_id":"evt-1","event_source":"iam.amazonaws.com","event_name":"ListRoles"}'

add_rule \
  "cloud-audit-aws-kms-unseal-key-tamper" \
  "aws" \
  "aws.cloudtrail" \
  '{"event_id":"evt-1","event_name":"DisableKey","resource":"3ab7209d-870a-42b4-a201-8fca65538c6a"}' \
  '{"event_id":"evt-1","event_name":"Decrypt","outcome":"success","resource":"3ab7209d-870a-42b4-a201-8fca65538c6a"}'

add_rule \
  "cloud-audit-aws-backup-bucket-tamper" \
  "aws" \
  "aws.cloudtrail" \
  '{"event_id":"evt-1","event_name":"PutBucketPolicy","bucket":"aether-home-offsite-backup"}' \
  '{"event_id":"evt-1","event_name":"GetBucketVersioning","bucket":"aether-home-offsite-backup"}'

add_rule \
  "cloud-audit-aws-rolesanywhere-mutation" \
  "aws" \
  "aws.cloudtrail" \
  '{"event_id":"evt-1","event_source":"rolesanywhere.amazonaws.com","event_name":"UpdateTrustAnchor"}' \
  '{"event_id":"evt-1","event_source":"rolesanywhere.amazonaws.com","event_name":"ListTrustAnchors"}'

add_rule \
  "cloud-audit-gcp-wif-or-iam-mutation" \
  "gcp" \
  "gcp.audit" \
  '{"event_id":"evt-1","event_name":"google.iam.workloadidentity.v1.UpdateWorkloadIdentityPoolProvider"}' \
  '{"event_id":"evt-1","event_name":"google.iam.admin.v1.ListServiceAccounts"}'

add_rule \
  "cloud-audit-oci-trust-or-iam-mutation" \
  "oci" \
  "oci.audit" \
  '{"event_id":"evt-1","event_name":"UpdateIdentityPropagationTrust"}' \
  '{"event_id":"evt-1","event_name":"GetPolicy"}'

add_rule \
  "cloud-audit-oci-instance-network-change" \
  "oci" \
  "oci.audit" \
  '{"event_id":"evt-1","event_name":"UpdateSecurityList"}' \
  '{"event_id":"evt-1","event_name":"GetInstance"}'

failures=0

if ! run_batch "$RULES_BATCH" "$RULES_OUT" "$RULES_ERR"; then
  cat "$RULES_ERR" >&2
  echo "FAIL: rules batch execution failed" >&2
  failures=$((failures + 1))
else
  if ! evaluate_batch_output "$RULES_OUT" 48 "rule"; then
    failures=$((failures + 1))
  fi
fi

# Negative controls: prove the harness rejects queries that use event time
# only or count copies instead of distinct first arrivals.
CTRL_MATCH='{"event_id":"evt-1","event_source":"iam.amazonaws.com","event_name":"CreateRole"}'
CTRL_NONMATCH='{"event_id":"evt-1","event_source":"iam.amazonaws.com","event_name":"ListRoles"}'

CTRL_EVENT_TIME_10M="SELECT count() AS value
FROM aether.vigil_audit_arrivals
WHERE Provider = 'aws'
  AND Timestamp > now() - INTERVAL 10 MINUTE
  AND JSONExtractString(Body, 'event_source') = 'iam.amazonaws.com'
  AND match(JSONExtractString(Body, 'event_name'), '^(Create|Put|Attach|Detach|Update|Delete)[A-Za-z]+\$')"

CTRL_EVENT_TIME_24H="SELECT count() AS value
FROM (
  SELECT Provider, Collector, EventId
  FROM aether.vigil_audit_arrivals
  WHERE Provider = 'aws'
    AND Timestamp > now() - INTERVAL 24 HOUR
    AND JSONExtractString(Body, 'event_source') = 'iam.amazonaws.com'
    AND match(JSONExtractString(Body, 'event_name'), '^(Create|Put|Attach|Detach|Update|Delete)[A-Za-z]+\$')
  GROUP BY Provider, Collector, EventId
)"

CTRL_COUNTS_COPIES="SELECT count() AS value
FROM aether.vigil_audit_arrivals
WHERE Provider = 'aws'
  AND Timestamp > now() - INTERVAL 24 HOUR
  AND ArrivedAt > now() - INTERVAL 20 MINUTE
  AND JSONExtractString(Body, 'event_source') = 'iam.amazonaws.com'
  AND match(JSONExtractString(Body, 'event_name'), '^(Create|Put|Attach|Detach|Update|Delete)[A-Za-z]+\$')"

check_control() {
  _ctrl_name="$1"
  _ctrl_sql="$2"
  _cbatch="$TMPDIR_WORK/ctrl-${_ctrl_name}.sql"
  _cout="$TMPDIR_WORK/ctrl-${_ctrl_name}.out"
  _cerr="$TMPDIR_WORK/ctrl-${_ctrl_name}.err"
  emit_rule_matrix "$_ctrl_name" "control" "aws" "aws.cloudtrail" "$CTRL_MATCH" "$CTRL_NONMATCH" "$_ctrl_sql" > "$_cbatch"
  if ! run_batch "$_cbatch" "$_cout" "$_cerr"; then
    cat "$_cerr" >&2
    echo "FAIL: control=${_ctrl_name} hit a ClickHouse query error" >&2
    failures=$((failures + 1))
    return 0
  fi
  _rc=0
  evaluate_batch_output "$_cout" 6 "control" || _rc=$?
  if [ "$_rc" -eq 1 ]; then
    echo "PASS: control=${_ctrl_name} failed on value mismatch as expected"
  elif [ "$_rc" -eq 0 ]; then
    echo "FAIL: control=${_ctrl_name} unexpectedly passed the matrix" >&2
    failures=$((failures + 1))
  else
    echo "FAIL: control=${_ctrl_name} hit a shape error (rc=${_rc})" >&2
    failures=$((failures + 1))
  fi
}

check_control "event-time-only-10m" "$CTRL_EVENT_TIME_10M"
check_control "event-time-only-24h" "$CTRL_EVENT_TIME_24H"
check_control "counts-copies" "$CTRL_COUNTS_COPIES"

echo "summary: rules_cases=48 controls=3 failures=${failures}"
test "$failures" -eq 0
