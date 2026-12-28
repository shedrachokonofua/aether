#!/usr/bin/env bash
# Render every Grafana alert rule file as tofu/k8s-platform/grafana.tf provisions
# it, into report/alerting/. Needs no credentials and no state.
#
# Fails when a rendered file is not YAML or keeps a __PLACEHOLDER__, and when a
# file renders differently from the merge base although its source and inputs
# did not change.
set -euo pipefail

cd "$(dirname "$0")/.."
BASE_SHA="${CI_MERGE_REQUEST_DIFF_BASE_SHA:?CI_MERGE_REQUEST_DIFF_BASE_SHA is required}"
STACK=tofu/k8s-platform
RULES="$STACK/grafana_assets/alerting/rules"
INPUTS=(config/vm.yml "$STACK/grafana_assets/sql/workload-regressions.sql")
OUT=report/alerting

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Without cmp, the merge-base comparison would read every input as changed.
command -v cmp >/dev/null || fail "cmp is required (package diffutils)"

TMP="$(mktemp -d)"
cleanup() {
  if [ -d "$TMP/base" ]; then git worktree remove --force "$TMP/base"; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# The top-level locals blocks of grafana.tf that declare local.<name regex>.
locals_declaring() {
  awk -v name="^  ($2) *=" '
    /^locals \{/ { inside = 1; block = ""; hit = 0 }
    inside { block = block $0 "\n"; if ($0 ~ name) hit = 1 }
    inside && /^}/ { inside = 0; if (hit) printf "%s", block }
  ' "$1"
}

# A temporary root at the module's depth, so ${path.module}/../../config resolves.
mirror() {
  mkdir -p "$2/config" "$2/$STACK/grafana_assets/alerting"
  cp "$1/config/vm.yml" "$2/config/vm.yml"
  cp -r "$1/$RULES" "$2/$RULES"
  cp -r "$1/$STACK/grafana_assets/sql" "$2/$STACK/grafana_assets/sql"
}

# Evaluate an expression with tofu console. base64 avoids HCL string escaping.
evaluate() {
  printf 'base64encode(jsonencode(%s))\n' "$2" |
    tofu -chdir="$1/$STACK" console -no-color | jq -er . | base64 -d
}

echo "=== Render at head ==="
mirror . "$TMP/head"
locals_declaring "$STACK/grafana.tf" 'grafana_alert_rules|grafana_alert_rule_files' >"$TMP/head/$STACK/locals.tf"
evaluate "$TMP/head" local.grafana_alert_rule_files >"$TMP/head.json"
rm -rf "$OUT"
mkdir -p "$OUT"
jq -r 'keys[]' "$TMP/head.json" >"$TMP/names"
test -s "$TMP/names" || fail "grafana.tf rendered no alert rule file"
while read -r name; do
  jq -j --arg name "$name" '.[$name]' "$TMP/head.json" >"$OUT/$name"
  yq '.' "$OUT/$name" >/dev/null || fail "$name is not valid YAML"
  if grep -nE '__[A-Z0-9_]+__' "$OUT/$name"; then
    fail "$name keeps a placeholder"
  fi
  echo "PASS: $name is YAML without placeholders"
done <"$TMP/names"

echo "=== Compare with merge base $BASE_SHA ==="
if ! git cat-file -e "${BASE_SHA}^{commit}" 2>/dev/null; then
  git fetch --no-tags --depth=1 origin "$BASE_SHA"
fi
git worktree add --quiet --detach "$TMP/base" "$BASE_SHA"
mirror "$TMP/base" "$TMP/merge-base"
# Take the ConfigMap data expression from the merge base itself. A merge base
# that already declares local.grafana_alert_rule_files also needs those locals.
base_locals="$(locals_declaring "$TMP/base/$STACK/grafana.tf" grafana_alert_rule_files)"
data_expression="$(awk '
  /^resource "kubernetes_config_map_v1" "grafana_alert_rule" \{/ { resource = 1; next }
  resource && /^}/ { exit }
  resource && /^  data *=/ { data = 1; sub(/^  data *= */, "") }
  data { print }
' "$TMP/base/$STACK/grafana.tf")"
test -n "$data_expression" || fail "no grafana_alert_rule data expression in the merge-base grafana.tf"

# The change that introduces local.grafana_alert_rule_files must prove that it
# keeps workload-cpu.yml, the file whose rendering it moves.
if [ -z "$base_locals" ] && [ ! -f "$TMP/base/$RULES/workload-cpu.yml" ]; then
  fail "workload-cpu.yml is missing at the merge base"
fi

while read -r name; do
  if [ ! -f "$TMP/base/$RULES/$name" ]; then
    echo "not compared: $name is new"
    continue
  fi
  changed=()
  for input in "$RULES/$name" "${INPUTS[@]}"; do
    cmp -s "$input" "$TMP/base/$input" || changed+=("$input")
  done
  if [ "${#changed[@]}" -gt 0 ]; then
    if [ -z "$base_locals" ] && [ "$name" = workload-cpu.yml ]; then
      fail "workload-cpu.yml cannot be compared, changed: ${changed[*]}"
    fi
    echo "not compared: $name, changed: ${changed[*]}"
    continue
  fi
  printf '%s\nlocals {\n  merge_base_data = %s\n}\n' \
    "$base_locals" "${data_expression//each.value/\"$name\"}" >"$TMP/merge-base/$STACK/locals.tf"
  evaluate "$TMP/merge-base" local.merge_base_data >"$TMP/base.json"
  jq -ej --arg name "$name" '.[$name]' "$TMP/base.json" >"$TMP/base-render"
  cmp "$TMP/base-render" "$OUT/$name" ||
    fail "$name renders differently from the merge base. If this is intended, edit $RULES/$name in the same change."
  echo "PASS: $name renders byte-identical to the merge base"
done <"$TMP/names"

echo "=== node-measurements.yml ==="
file="$OUT/node-measurements.yml"
yq -r '.groups[] | .interval as $interval | .rules[] |
  "uid=\(.uid) interval=\($interval) for=\(.for) noDataState=\(.noDataState) execErrState=\(.execErrState)"' "$file"
for uid in $(yq -r '.groups[].rules[].uid' "$file"); do
  echo "roster of $uid (node measurement mountpoint):"
  RULE_UID="$uid" yq -r '.groups[].rules[] | select(.uid == strenv(RULE_UID)) | .data[] | select(.refId == "A") | .model.rawSql' "$file" |
    sed -n "s/^ *SELECT '\(.*\)' AS node, '\(.*\)' AS measurement, '\(.*\)' AS mountpoint$/\1 \2 \3/p"
done
