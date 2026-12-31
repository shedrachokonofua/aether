#!/usr/bin/env bash
# Project every Grafana alert rule YAML file under
# tofu/k8s-platform/grafana_assets/alerting/rules/ into
# rules.alerting.grafana.app/v1beta1 AlertRule manifests and run
# `gcx dev lint run` offline.
#
# Fails on any fatal/error violation (syntax-error, reader-error,
# duplicated-resource, alert-summary) or missing rule files. Warnings such as
# alert-runbook-link are printed without failing the build.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RULES_DIR="${RULES_DIR:-$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/rules}"
GCX_RULES_DIR="${GCX_RULES_DIR:-$REPO_ROOT/tofu/k8s-platform/grafana_assets/alerting/gcx-rules}"
GCX_BIN="${GCX_BIN:-gcx}"

command -v "$GCX_BIN" >/dev/null || { echo "FAIL: $GCX_BIN not found on PATH" >&2; exit 1; }
command -v yq >/dev/null || { echo "FAIL: yq not found on PATH" >&2; exit 1; }
command -v jq >/dev/null || { echo "FAIL: jq not found on PATH" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

count=0
shopt -s nullglob
files=("$RULES_DIR"/*.yml)
[ "${#files[@]}" -gt 0 ] || { echo "FAIL: no rule files found in $RULES_DIR" >&2; exit 1; }

for f in "${files[@]}"; do
  base="$(basename "$f" .yml)"
  # Validate raw YAML syntax first (catches legacy-file errors before projection).
  yq -o=json '.' "$f" > "$TMP/${base}.json"
  n_rules="$(jq '[.groups[]?.rules[]?] | length' "$TMP/${base}.json")"
  if [ "$n_rules" -eq 0 ]; then
    # Empty/delete-only provisioning files (e.g. colony.yml, deletions.yml) are valid.
    continue
  fi

  # Project each legacy rule into rules.alerting.grafana.app/v1beta1 AlertRule.
  jq -c '
    .groups[]? as $g |
    $g.rules[]? |
    {
      apiVersion: "rules.alerting.grafana.app/v1beta1",
      kind: "AlertRule",
      metadata: {
        name: .uid,
        namespace: "default",
        annotations: {
          "grafana.app/folder": ($g.folder // "Alerts")
        }
      },
      spec: ({
        title: .title,
        condition: .condition,
        data: .data,
        noDataState: .noDataState,
        execErrState: .execErrState,
        for: (.for // "0s"),
        labels: (.labels // {}),
        annotations: (.annotations // {}),
        notificationSettings: {
          type: "SimplifiedRouting"
        }
      } + (if .missing_series_evals_to_resolve != null then {missingSeriesEvalsToResolve: .missing_series_evals_to_resolve} else {} end))
    }
  ' "$TMP/${base}.json" | while IFS= read -r line; do
    uid="$(printf '%s' "$line" | jq -r '.metadata.name')"
    if [ -z "$uid" ] || [ "$uid" = "null" ]; then
      echo "FAIL: rule in $f is missing uid" >&2
      exit 1
    fi
    if [ -e "$TMP/out/${uid}.json" ]; then
      echo "FAIL: duplicate rule uid '$uid' (seen again in $f)" >&2
      exit 1
    fi
    mkdir -p "$TMP/out"
    printf '%s\n' "$line" > "$TMP/out/${uid}.json"
  done
  count=$((count + n_rules))
done

echo "Projected $count rules from ${#files[@]} files into rules.alerting.grafana.app/v1beta1"

rules_args=()
if [ -d "$GCX_RULES_DIR" ]; then
  GCX_TELEMETRY=disabled "$GCX_BIN" dev lint test "$GCX_RULES_DIR/rules"
  echo "gcx custom Rego rule tests passed ($GCX_RULES_DIR)"
  rules_args=(--rules "$GCX_RULES_DIR/rules")
fi

# Run gcx dev lint offline; fail only on error/fatal severities.
set +e
GCX_TELEMETRY=disabled "$GCX_BIN" dev lint run "${rules_args[@]}" --output json "$TMP/out" > "$TMP/lint.json" 2> "$TMP/lint.err"
lint_rc=$?
set -e

if [ ! -s "$TMP/lint.json" ]; then
  cat "$TMP/lint.err" >&2
  exit 1
fi

if ! jq -e '.' "$TMP/lint.json" >/dev/null 2>&1; then
  cat "$TMP/lint.json" "$TMP/lint.err" >&2
  exit 1
fi

errors="$(jq '[.violations[]? | select(.severity == "error" or .severity == "fatal")] | length' "$TMP/lint.json")"
warnings="$(jq '[.violations[]? | select(.severity == "warning")] | length' "$TMP/lint.json")"
scanned="$(jq '.summary.files_scanned // 0' "$TMP/lint.json")"
echo "gcx lint result: scanned=$scanned exit=$lint_rc errors=$errors warnings=$warnings"
[ "$scanned" -eq "$count" ] || { echo "FAIL: expected $count scanned files, got $scanned" >&2; exit 1; }
if [ "$errors" -gt 0 ]; then
  jq '.violations[]? | select(.severity == "error" or .severity == "fatal") | {rule, severity, location, description, details}' "$TMP/lint.json" >&2
  exit 1
fi
