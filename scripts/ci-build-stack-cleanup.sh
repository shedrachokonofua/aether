#!/usr/bin/env bash
# Verify the rendered build-stack cleanup measurement hooks using native Nix
# evaluation, systemd unit syntax validation, and controlled executions of the
# actual rendered store helper against disposable fixture trees.
#
# Needs no credentials, state, secrets, active systemd manager, or privileges:
# 1. Evaluates nixosConfigurations.build-stack from committed HEAD (via git
#    archive, matching scripts/ci-otel-central-config.sh) and verifies all six
#    cleanup services, timers, hook store paths, -+ flags, lane identities,
#    resource slice, and adaptive settings without printing raw env values.
# 2. On a merge request pipeline (or when COMPARE_TARGET_REV is set), evaluates
#    the target branch (main on the integrated release MR) and compares
#    services, timers, adaptive settings, and /run/build-stack tmpfiles rules.
#    Fails on any difference outside the measurement hooks (and the single
#    /run/build-stack/allocation lock directory rule added with them).
# 3. Realizes the pinned util-linux, python3, and systemd packages from the
#    rendered build-stack config and validates unit syntax with systemd-analyze.
# 4. Exercises the exact rendered ExecStartPre/ExecStopPost helper command
#    against disposable trees with supplied SERVICE_RESULT/EXIT_CODE/EXIT_STATUS
#    and INVOCATION_ID variables. Those supplied variables do not simulate
#    systemd or prove that systemd delivers them on an activated host.
set -euo pipefail

cd "$(dirname "$0")/.."

TMP="$(mktemp -d)"
BG_PIDS=()
DENIED_PATHS=()
cleanup() {
  local rc=$?
  for d in "${DENIED_PATHS[@]}"; do
    chmod u+rwx "$d" 2>/dev/null || true
  done
  for pid in "${BG_PIDS[@]}"; do
    kill "$pid" 2>/dev/null || true
  done
  for pid in "${BG_PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP"
  return "$rc"
}
trap cleanup EXIT

EXPECTED_UNITS=(
  build-stack-docker-prune-mr
  build-stack-docker-prune-protected
  build-stack-cargo-cache-clean-mr
  build-stack-cargo-cache-clean-protected
  build-stack-ci-tmp-clean-mr
  build-stack-ci-cache-clean-mr
)
UNITS_JSON="$(printf '%s\n' "${EXPECTED_UNITS[@]}" | jq -R . | jq -s .)"
LOCK_DIR_RULE="d /run/build-stack/allocation 0700 root root -"
CANARY_NAME="canary-fixture-secret-name-9x7q.dat"

# Nix expression applied to nixosConfigurations.build-stack. Evaluates deeply
# enough to resolve commands, scripts, hooks, schedules, tmpfiles, and
# non-sensitive adaptive settings while hashing raw Environment values.
NIX_EXTRACT="$(cat <<'EOF'
cfg:
let
  lib = cfg.pkgs.lib;
  units = [
    "build-stack-docker-prune-mr"
    "build-stack-docker-prune-protected"
    "build-stack-cargo-cache-clean-mr"
    "build-stack-cargo-cache-clean-protected"
    "build-stack-ci-tmp-clean-mr"
    "build-stack-ci-cache-clean-mr"
  ];
  toList = v:
    if v == null then []
    else if builtins.isList v then map toString v
    else [ (toString v) ];
  hashJson = v: builtins.hashString "sha256" (builtins.toJSON v);
  extractEnvSummary = env:
    let
      keys = lib.sort (a: b: a < b) (builtins.attrNames env);
    in {
      inherit keys;
      sha256 = hashJson (builtins.listToAttrs (map (k: { name = k; value = toString env.${k}; }) keys));
    };
  extractService = name:
    let
      s = cfg.config.systemd.services.${name};
      sc = s.serviceConfig or {};
      handled = [ "Type" "User" "Group" "Slice" "ExecStartPre" "ExecStopPost" "ExecStart" "Environment" "EnvironmentFile" ];
      otherKeys = lib.sort (a: b: a < b) (builtins.filter (k: !(builtins.elem k handled)) (builtins.attrNames sc));
      other = builtins.listToAttrs (map (k: { name = k; value = sc.${k}; }) otherKeys);
      scEnv = toList (sc.Environment or null);
      scEnvFile = toList (sc.EnvironmentFile or null);
      unitFile = cfg.config.systemd.units."${name}.service";
    in {
      exists = builtins.hasAttr name cfg.config.systemd.services;
      description = s.description or null;
      after = s.after or [];
      requires = s.requires or [];
      wants = s.wants or [];
      path = map toString (s.path or []);
      script = s.script or "";
      environment = extractEnvSummary (s.environment or {});
      serviceConfig = {
        Type = sc.Type or null;
        User = sc.User or null;
        Group = sc.Group or null;
        Slice = sc.Slice or null;
        ExecStartPre = toList (sc.ExecStartPre or null);
        ExecStopPost = toList (sc.ExecStopPost or null);
        ExecStart = if sc ? ExecStart && sc.ExecStart != null then toString sc.ExecStart else null;
        environmentCount = builtins.length scEnv;
        environmentSha256 = hashJson scEnv;
        environmentFileCount = builtins.length scEnvFile;
        environmentFileSha256 = hashJson scEnvFile;
        otherSha256 = hashJson other;
        otherKeys = otherKeys;
      };
      unitText = unitFile.text;
    };
  extractTimer = name:
    let
      t = cfg.config.systemd.timers.${name};
      unitFile = cfg.config.systemd.units."${name}.timer";
    in {
      exists = builtins.hasAttr name cfg.config.systemd.timers;
      wantedBy = t.wantedBy or [];
      timerConfig = t.timerConfig or {};
      unitText = unitFile.text;
    };
  bs = cfg.config.aether.buildStack;
  ab = bs.adaptiveBudget;
  bbc = cfg.config.systemd.services.build-budget-controller or {};
  bbcSc = bbc.serviceConfig or {};
in {
  services = builtins.listToAttrs (map (n: { name = n; value = extractService n; }) units);
  timers = builtins.listToAttrs (map (n: { name = n; value = extractTimer n; }) units);
  tmpfilesBuildStack = builtins.filter (r: lib.hasInfix "/run/build-stack" r) cfg.config.systemd.tmpfiles.rules;
  buildStack = {
    enable = bs.enable;
    lanes = bs.lanes;
    slice = bs.slice;
    diskBudget = bs.diskBudget;
    mrPilotEnable = bs.dagger.mrPilot.enable;
    adaptiveBudget = {
      enable = ab.enable;
      dryRun = ab.dryRun;
      lightFloor = ab.lightFloor;
      mediumPressureLimit = ab.mediumPressureLimit;
      minHeavy = ab.minHeavy;
      failSafeHeavy = ab.failSafeHeavy;
      failSafeCargoJobs = ab.failSafeCargoJobs;
      cargoJobsMin = ab.cargoJobsMin;
      cargoJobsMax = ab.cargoJobsMax;
      neoPsiMaxPct = ab.neoPsiMaxPct;
      etcdFsyncP99MaxMs = ab.etcdFsyncP99MaxMs;
      memAvailableMinGiB = ab.memAvailableMinGiB;
      diskFreeMinGiB = ab.diskFreeMinGiB;
      ioFullMaxPct = ab.ioFullMaxPct;
      brakeSamples = ab.brakeSamples;
      scaleUpCooldownSeconds = ab.scaleUpCooldownSeconds;
      intervalSeconds = ab.intervalSeconds;
      enableBorrowing = ab.enableBorrowing;
      borrowMediumMax = ab.borrowMediumMax;
      borrowHeavyMax = ab.borrowHeavyMax;
      metrics = {
        clickhouseUrl = ab.metrics.clickhouseUrl;
        clickhouseUser = ab.metrics.clickhouseUser;
        clickhousePasswordFile = ab.metrics.clickhousePasswordFile;
        neoInstance = ab.metrics.neoInstance;
        talosNeoNode = ab.metrics.talosNeoNode;
        maxAgeSeconds = ab.metrics.maxAgeSeconds;
        timeoutMs = ab.metrics.timeoutMs;
      };
      runnerIdsSha256 = hashJson ab.runnerIds;
    };
  };
  budgetController = {
    exists = builtins.hasAttr "build-budget-controller" cfg.config.systemd.services;
    User = bbcSc.User or null;
    Group = bbcSc.Group or null;
    Slice = bbcSc.Slice or null;
    Restart = bbcSc.Restart or null;
    RestartSec = bbcSc.RestartSec or null;
    NoNewPrivileges = bbcSc.NoNewPrivileges or null;
    PrivateTmp = bbcSc.PrivateTmp or null;
    ProtectSystem = bbcSc.ProtectSystem or null;
    ReadWritePaths = map toString (bbcSc.ReadWritePaths or []);
    ExecStart = if bbcSc ? ExecStart && bbcSc.ExecStart != null then toString bbcSc.ExecStart else null;
  };
  packages = {
    utilLinux = toString cfg.pkgs.util-linux;
    python3 = toString cfg.pkgs.python3;
    systemd = toString cfg.config.systemd.package;
  };
}
EOF
)"

# render REV NAME: archive REV and evaluate build-stack into $TMP/NAME.json.
render() {
  local rev="$1" name="$2" sha nixos_rev nixpkgs_rev
  sha="$(git rev-parse "$rev")"
  mkdir "$TMP/$name"
  git archive "$rev" | tar -x -C "$TMP/$name"
  nixos_rev="$(jq -r '.nodes[.nodes.root.inputs.nixos].locked.rev' "$TMP/$name/flake.lock")"
  nixpkgs_rev="$(jq -r '.nodes[.nodes.root.inputs.nixpkgs].locked.rev' "$TMP/$name/flake.lock")"
  nix eval --json "path:$TMP/$name#nixosConfigurations.build-stack" \
    --apply "$NIX_EXTRACT" \
    > "$TMP/$name.raw.json"
  jq --arg rev "$sha" --arg nixos_rev "$nixos_rev" --arg nixpkgs_rev "$nixpkgs_rev" \
    '. + {revision: $rev, nixosRev: $nixos_rev, nixpkgsRev: $nixpkgs_rev}' \
    "$TMP/$name.raw.json" > "$TMP/$name.json"
}

echo "=== 1. Evaluate nixosConfigurations.build-stack for HEAD ==="
render HEAD head
HEAD_JSON="$TMP/head.json"
HEAD_REV="$(jq -r '.revision' "$HEAD_JSON")"
NIXOS_REV="$(jq -r '.nixosRev' "$HEAD_JSON")"
echo "head revision: $HEAD_REV"
echo "flake.lock nixos rev: $NIXOS_REV"
echo "flake.lock nixpkgs rev: $(jq -r '.nixpkgsRev' "$HEAD_JSON")"

echo "=== 2. Verify six services, timers, hook paths, flags, lanes, slice ==="
jq -e --argjson expected "$UNITS_JSON" '
  (.services | keys | sort) == ($expected | sort) and
  (.timers | keys | sort) == ($expected | sort) and
  all(.services[]; .exists == true) and
  all(.timers[]; .exists == true)
' "$HEAD_JSON" >/dev/null || {
  echo "FAIL: missing one or more expected build-stack cleanup services or timers" >&2
  exit 1
}

# Validate every hook command line strictly and confirm all six share one
# ionice, python3, and measure-allocation.py store path.
HOOK_SUMMARY="$TMP/hooks.json"
jq -e --argjson expected "$UNITS_JSON" '
  .packages.utilLinux as $ul |
  .packages.python3 as $py |
  def parse_hook($cmd; $unit; $phase):
    if ($cmd | startswith("-+")) | not then
      error("\($unit) \($phase): missing -+ failure-isolation/privilege prefix")
    else
      ($cmd | ltrimstr("-+") | split(" ")) as $toks |
      if ($toks | length) != 8 then
        error("\($unit) \($phase): expected 8 tokens, got \($toks | length)")
      elif $toks[0] != "\($ul)/bin/ionice" then
        error("\($unit) \($phase): unexpected ionice path \($toks[0])")
      elif $toks[1] != "-c3" then
        error("\($unit) \($phase): expected -c3, got \($toks[1])")
      elif $toks[2] != "\($py)/bin/python3" then
        error("\($unit) \($phase): unexpected python3 path \($toks[2])")
      elif ($toks[3] != "-I") or ($toks[4] != "-S") then
        error("\($unit) \($phase): expected -I -S flags")
      elif (($toks[5] | startswith("/nix/store/")) and ($toks[5] | endswith("measure-allocation.py"))) | not then
        error("\($unit) \($phase): unexpected helper path \($toks[5])")
      elif $toks[6] != $unit then
        error("\($unit) \($phase): cleanup id \($toks[6]) != \($unit)")
      elif $toks[7] != $phase then
        error("\($unit) \($phase): phase \($toks[7]) != \($phase)")
      else
        {
          prefix: "-+",
          ionice: $toks[0],
          ionice_arg: $toks[1],
          python: $toks[2],
          python_flags: [$toks[3], $toks[4]],
          helper: $toks[5],
          cleanup: $toks[6],
          phase: $toks[7]
        }
      end
    end;
  def expect_lane($unit):
    if ($unit | endswith("-protected")) then "build-protected" else "build-mr" end;
  def expect_calendar($unit):
    if ($unit | startswith("build-stack-docker-prune-")) then ["hourly", "10m"]
    elif $unit == "build-stack-ci-tmp-clean-mr" then ["hourly", "5m"]
    else ["daily", "30m"] end;
  [
    $expected[] as $u |
    .services[$u] as $s |
    .timers[$u] as $t |
    (if ($s.serviceConfig.ExecStartPre | length) != 1 then error("\($u): expected 1 ExecStartPre") else parse_hook($s.serviceConfig.ExecStartPre[0]; $u; "before") end) as $pre |
    (if ($s.serviceConfig.ExecStopPost | length) != 1 then error("\($u): expected 1 ExecStopPost") else parse_hook($s.serviceConfig.ExecStopPost[0]; $u; "after") end) as $post |
    expect_lane($u) as $lane |
    expect_calendar($u) as $sched |
    if $pre.helper != $post.helper then error("\($u): before/after helper mismatch")
    elif $s.serviceConfig.Type != "oneshot" then error("\($u): expected Type=oneshot")
    elif $s.serviceConfig.User != $lane or $s.serviceConfig.Group != $lane then error("\($u): unexpected user/group")
    elif $s.serviceConfig.Slice != "aether-build.slice" then error("\($u): unexpected Slice")
    elif ($s.serviceConfig.ExecStart == null or ($s.serviceConfig.ExecStart | startswith("/nix/store/") | not)) then error("\($u): unresolved ExecStart")
    elif $t.wantedBy != ["timers.target"] then error("\($u): unexpected timer wantedBy")
    elif $t.timerConfig.OnCalendar != $sched[0] then error("\($u): unexpected OnCalendar")
    elif $t.timerConfig.RandomizedDelaySec != $sched[1] then error("\($u): unexpected RandomizedDelaySec")
    elif $t.timerConfig.Persistent != true then error("\($u): expected Persistent=true")
    else {
      unit: $u,
      user: $s.serviceConfig.User,
      group: $s.serviceConfig.Group,
      slice: $s.serviceConfig.Slice,
      exec_start: $s.serviceConfig.ExecStart,
      before: $pre,
      after: $post,
      env_keys: $s.environment.keys,
      env_sha256: $s.environment.sha256,
      sc_env_count: $s.serviceConfig.environmentCount,
      sc_env_sha256: $s.serviceConfig.environmentSha256,
      timer: $t.timerConfig
    } end
  ] as $rows |
  if ([$rows[].before.helper] | unique | length) != 1 then
    error("units do not share one measure-allocation.py store path")
  elif ([$rows[].before.ionice] | unique | length) != 1 then
    error("units do not share one ionice store path")
  elif ([$rows[].before.python] | unique | length) != 1 then
    error("units do not share one python3 store path")
  else $rows end
' "$HEAD_JSON" > "$HOOK_SUMMARY"

echo "--- Rendered unit summary (non-sensitive) ---"
jq -c '.[] | {
  unit,
  user,
  group,
  slice,
  before_prefix: .before.prefix,
  after_prefix: .after.prefix,
  before_phase: .before.phase,
  after_phase: .after.phase,
  cleanup: .before.cleanup,
  helper: .before.helper,
  ionice: .before.ionice,
  python: .before.python,
  exec_start,
  env_keys,
  env_sha256,
  sc_env_count,
  sc_env_sha256,
  timer
}' "$HOOK_SUMMARY"
echo "--- Build-stack adaptive settings (non-sensitive) ---"
jq -c '{buildStack, budgetController, tmpfilesBuildStack}' "$HEAD_JSON"

if ! jq -e --arg rule "$LOCK_DIR_RULE" '.tmpfilesBuildStack | index($rule) != null' "$HEAD_JSON" >/dev/null; then
  echo "FAIL: missing tmpfiles rule '$LOCK_DIR_RULE'" >&2
  exit 1
fi
echo "PASS: all 6 services and 6 timers resolve shared store helper with -+ isolation, lanes, slice, and schedules"

echo "=== 3. Compare against target branch ==="
TARGET_REF=""
if [ "${CI_PIPELINE_SOURCE:-}" = "merge_request_event" ]; then
  TARGET_BRANCH="${CI_MERGE_REQUEST_TARGET_BRANCH_NAME:?}"
  git fetch --quiet --depth=1 origin "$TARGET_BRANCH"
  TARGET_REF="FETCH_HEAD"
  echo "comparison target branch: $TARGET_BRANCH"
elif [ -n "${COMPARE_TARGET_REV:-}" ]; then
  TARGET_REF="$COMPARE_TARGET_REV"
  echo "comparison target rev override: $TARGET_REF"
else
  echo "NOTE: not a merge request event and COMPARE_TARGET_REV unset; skipping target diff"
fi

# Strict no-non-hook-diff enforcement applies to the measurement release MR
# (or when explicitly requested via BUILD_STACK_CLEANUP_STRICT_DIFF=1). Future
# MRs that intentionally update build-stack settings, the controller, or NixOS
# packages still print the full comparison without failing CI.
STRICT_DIFF="${BUILD_STACK_CLEANUP_STRICT_DIFF:-}"
if [ -z "$STRICT_DIFF" ]; then
  if [ "${CI_MERGE_REQUEST_SOURCE_BRANCH_NAME:-}" = "cicada/intent-736-build-stack-allocation" ]; then
    STRICT_DIFF=1
  else
    STRICT_DIFF=0
  fi
fi
if [ "$STRICT_DIFF" = "1" ]; then
  echo "comparison mode: strict (rejecting diffs outside measurement hooks and lock dir rule)"
else
  echo "comparison mode: report-only (printing diffs; set BUILD_STACK_CLEANUP_STRICT_DIFF=1 to enforce)"
fi

if [ -n "$TARGET_REF" ]; then
  render "$TARGET_REF" target
  TARGET_JSON="$TMP/target.json"
  TARGET_REV="$(jq -r '.revision' "$TARGET_JSON")"
  echo "head:   $HEAD_REV"
  echo "target: $TARGET_REV"

  jq -n --slurpfile head "$HEAD_JSON" --slurpfile target "$TARGET_JSON" --arg lockRule "$LOCK_DIR_RULE" '
    def strip_hooks:
      del(.unitText)
      | .serviceConfig |= del(.ExecStartPre, .ExecStopPost);
    def strip_timer_text: del(.unitText);
    def obj_diffs($a; $b):
      [($a + $b | keys[]) | select($a[.] != $b[.])];
    ($head[0].services | map_values(strip_hooks)) as $hs |
    ($target[0].services | map_values(strip_hooks)) as $ts |
    ($head[0].timers | map_values(strip_timer_text)) as $ht |
    ($target[0].timers | map_values(strip_timer_text)) as $tt |
    obj_diffs($hs; $ts) as $nonHookServices |
    obj_diffs($ht; $tt) as $timerDiffs |
    [
      ($head[0].services | keys[]) as $u |
      select(
        ($head[0].services[$u].serviceConfig.ExecStartPre != ($target[0].services[$u].serviceConfig.ExecStartPre // [])) or
        ($head[0].services[$u].serviceConfig.ExecStopPost != ($target[0].services[$u].serviceConfig.ExecStopPost // []))
      ) | {
        unit: $u,
        target_pre: ($target[0].services[$u].serviceConfig.ExecStartPre // []),
        head_pre: $head[0].services[$u].serviceConfig.ExecStartPre,
        target_post: ($target[0].services[$u].serviceConfig.ExecStopPost // []),
        head_post: $head[0].services[$u].serviceConfig.ExecStopPost
      }
    ] as $hookDiffs |
    ($head[0].tmpfilesBuildStack - $target[0].tmpfilesBuildStack) as $tmpAdded |
    ($target[0].tmpfilesBuildStack - $head[0].tmpfilesBuildStack) as $tmpRemoved |
    ($tmpAdded | map(select(. != $lockRule))) as $unexpectedTmpAdded |
    {
      non_hook_service_diffs: $nonHookServices,
      timer_diffs: $timerDiffs,
      build_stack_config_diff: ($head[0].buildStack != $target[0].buildStack),
      budget_controller_diff: ($head[0].budgetController != $target[0].budgetController),
      tmpfiles_added: $tmpAdded,
      tmpfiles_removed: $tmpRemoved,
      unexpected_tmpfiles_added: $unexpectedTmpAdded,
      hook_diff_units: ($hookDiffs | map(.unit)),
      hook_diffs: $hookDiffs
    }
  ' > "$TMP/diff.json"

  echo "--- Comparison summary ---"
  jq -c 'del(.hook_diffs)' "$TMP/diff.json"
  if jq -e '.hook_diffs | length > 0' "$TMP/diff.json" >/dev/null; then
    echo "--- Measurement hook changes ---"
    jq -c '.hook_diffs[]' "$TMP/diff.json"
  fi

  if jq -e '
    (.non_hook_service_diffs | length == 0) and
    (.timer_diffs | length == 0) and
    (.build_stack_config_diff == false) and
    (.budget_controller_diff == false) and
    (.tmpfiles_removed | length == 0) and
    (.unexpected_tmpfiles_added | length == 0)
  ' "$TMP/diff.json" >/dev/null; then
    echo "PASS: no difference in cleanup commands, scripts, locks, users, slices, timers, or adaptive settings"
  elif [ "$STRICT_DIFF" = "1" ]; then
    echo "FAIL: detected difference outside the measurement hooks or lock directory rule (strict mode)" >&2
    jq '.' "$TMP/diff.json" >&2
    exit 1
  else
    echo "INFO: reported configuration differences outside measurement hooks (non-blocking in report-only mode)"
  fi
fi

echo "=== 4. Realize rendered hook binaries and validate systemd unit syntax ==="
IONICE_PATH="$(jq -r '.[0].before.ionice' "$HOOK_SUMMARY")"
PYTHON_PATH="$(jq -r '.[0].before.python' "$HOOK_SUMMARY")"
HELPER_PATH="$(jq -r '.[0].before.helper' "$HOOK_SUMMARY")"

# Realize the exact packages referenced by build-stack so the actual rendered
# store executables and systemd-analyze exist locally without duplicating Nix.
nix build --no-link \
  "path:$TMP/head#nixosConfigurations.build-stack.pkgs.util-linux" \
  "path:$TMP/head#nixosConfigurations.build-stack.pkgs.python3" \
  "path:$TMP/head#nixosConfigurations.build-stack.config.systemd.package"

SYSTEMD_PKG="$(jq -r '.packages.systemd' "$HEAD_JSON")"
SYSTEMD_ANALYZE="$SYSTEMD_PKG/bin/systemd-analyze"

for f in "$IONICE_PATH" "$PYTHON_PATH" "$SYSTEMD_ANALYZE"; do
  [ -x "$f" ] || { echo "FAIL: rendered executable missing or not executable: $f" >&2; exit 1; }
done
[ -r "$HELPER_PATH" ] || { echo "FAIL: rendered helper script missing or unreadable: $HELPER_PATH" >&2; exit 1; }

echo "realized ionice:          $IONICE_PATH"
echo "realized python3:         $PYTHON_PATH"
echo "realized helper:          $HELPER_PATH"
echo "realized systemd-analyze: $SYSTEMD_ANALYZE"

# Write generated unit text files to $TMP/units and validate syntax without an
# active systemd manager or writable /run/systemd directory. Do not print raw
# unit texts (may carry env settings).
mkdir -p "$TMP/units" "$TMP/sa-run"
UNIT_FILES=()
for u in "${EXPECTED_UNITS[@]}"; do
  jq -r --arg u "$u" '.services[$u].unitText' "$HEAD_JSON" > "$TMP/units/$u.service"
  jq -r --arg u "$u" '.timers[$u].unitText' "$HEAD_JSON" > "$TMP/units/$u.timer"
  UNIT_FILES+=("$TMP/units/$u.service" "$TMP/units/$u.timer")
done

# Unbuilt ExecStart targets (e.g. docker/cargo-cache unit scripts) trigger
# "is not executable: No such file or directory" in systemd-analyze verify when
# we do not pull the full host closure. Allow only the six evaluated ExecStart
# paths (never hook executables) while failing on any syntax, directive, or
# structural error. Using --user with XDG_RUNTIME_DIR avoids /run/systemd on
# unprivileged runners without relaxing unit directive parsing.
ALLOWED_EXEC_STARTS="$(jq -r '.[].exec_start | gsub("^\\s+|\\s+$"; "")' "$HOOK_SUMMARY" | sort -u)"
if SA_OUT="$(XDG_RUNTIME_DIR="$TMP/sa-run" "$SYSTEMD_ANALYZE" verify --user --man=no --generators=no --recursive-errors=no "${UNIT_FILES[@]}" 2>&1)"; then
  echo "PASS: systemd-analyze verify accepted all 12 rendered unit files with zero warnings"
else
  SA_UNEXPECTED=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [[ "$line" =~ Command[[:space:]]+(/nix/store/[^[:space:]]+)[[:space:]]+is[[:space:]]+not[[:space:]]+executable:[[:space:]]+No[[:space:]]+such[[:space:]]+file[[:space:]]+or[[:space:]]+directory$ ]]; then
      missing_cmd="${BASH_REMATCH[1]}"
      if grep -Fqx "$missing_cmd" <<< "$ALLOWED_EXEC_STARTS"; then
        continue
      fi
    fi
    SA_UNEXPECTED+="$line"$'\n'
  done <<< "$SA_OUT"
  if [ -n "$SA_UNEXPECTED" ]; then
    echo "FAIL: systemd-analyze verify reported errors:" >&2
    printf '%s' "$SA_UNEXPECTED" >&2
    exit 1
  fi
  echo "PASS: systemd-analyze verify accepted unit syntax (ignored only unbuilt /nix/store ExecStart targets)"
fi

echo "=== 5. Exercise the rendered store helper on disposable trees ==="
echo "NOTE: Shell exercises supply INVOCATION_ID, SERVICE_RESULT, EXIT_CODE, and EXIT_STATUS directly."
echo "NOTE: They do not simulate systemd or prove that systemd supplies these fields on the activated host."

SETPRIV_PATH="$(dirname "$IONICE_PATH")/setpriv"
STORES=(
  var/lib/docker-mr
  var/lib/docker-protected
  var/lib/dagger-mr
  var/lib/dagger-protected
  var/cache/cargo-mr
  var/cache/cargo-protected
  var/cache/ci-tmp-mr
  var/cache/tofu-plugins-mr
  var/cache/ci-xdg-mr
  var/lib/gitlab-runner
  var/lib/gitlab-runner-protected
  var/lib/build-mr
  var/lib/build-protected
  nix/store
)

# Holder process whose /proc/<pid>/fd directory is readable by this user.
sleep 300 &
HOLDER_PID=$!
BG_PIDS+=("$HOLDER_PID")

make_fixture() {
  local dir="$1" s
  mkdir -p "$dir/run/build-stack/allocation"
  for s in "${STORES[@]}"; do
    mkdir -p "$dir/$s"
  done
  # Leave var/lib/dagger-mr-v1 absent to match optional MR pilot handling.
  # Plant known canary files with deterministic contents and timestamps.
  printf 'docker-mr-canary-payload\n' > "$dir/var/lib/docker-mr/$CANARY_NAME"
  printf 'cargo-mr-canary-payload\n' > "$dir/var/cache/cargo-mr/$CANARY_NAME"
  touch -d '2026-01-02T03:04:05Z' \
    "$dir/var/lib/docker-mr/$CANARY_NAME" \
    "$dir/var/cache/cargo-mr/$CANARY_NAME"
}

record_stats() {
  local dir="$1" out="$2"
  stat -c '%i %s %X %Y %Z %f %h %u %g' \
    "$dir/var/lib/docker-mr/$CANARY_NAME" \
    "$dir/var/cache/cargo-mr/$CANARY_NAME" > "$out"
}

verify_fixture_intact() {
  local dir="$1" before_stats="$2" json_file="$3" after_stats="$TMP/after-stats.$$"
  # Stat BEFORE reading contents so verification itself does not perturb atime.
  record_stats "$dir" "$after_stats"
  diff -u "$before_stats" "$after_stats" || {
    echo "FAIL: fixture metadata or timestamps changed" >&2
    exit 1
  }
  rm -f "$after_stats"
  [ "$(cat "$dir/var/lib/docker-mr/$CANARY_NAME")" = "docker-mr-canary-payload" ] || {
    echo "FAIL: docker-mr fixture contents changed" >&2
    exit 1
  }
  [ "$(cat "$dir/var/cache/cargo-mr/$CANARY_NAME")" = "cargo-mr-canary-payload" ] || {
    echo "FAIL: cargo-mr fixture contents changed" >&2
    exit 1
  }
  if grep -q "$CANARY_NAME" "$json_file"; then
    echo "FAIL: measurement output leaked fixture filename" >&2
    exit 1
  fi
}

run_hook() {
  local phase="$1" root="$2" out="$3"
  "$IONICE_PATH" -c3 "$PYTHON_PATH" -I -S "$HELPER_PATH" \
    build-stack-docker-prune-mr "$phase" "$root" "$HOLDER_PID" > "$out"
}

run_controlled_cleanup_case() {
  local case_name="$1" target_rc="$2" expected_result="$3"
  local fx="$TMP/$case_name" count_file="$TMP/$case_name.count"
  local inv="ci-${case_name}-$$" observed_rc=0 invocations=0
  make_fixture "$fx"
  record_stats "$fx" "$TMP/$case_name.stats.before"
  printf '0\n' > "$count_file"

  INVOCATION_ID="$inv" run_hook before "$fx" "$TMP/$case_name.before.json"

  set +e
  (
    c="$(cat "$count_file")"
    printf '%d\n' "$((c + 1))" > "$count_file"
    exit "$target_rc"
  )
  observed_rc=$?
  set -e
  invocations="$(cat "$count_file")"

  INVOCATION_ID="$inv" \
  SERVICE_RESULT="$expected_result" \
  EXIT_CODE="exited" \
  EXIT_STATUS="$observed_rc" \
    run_hook after "$fx" "$TMP/$case_name.after.json"

  cat "$TMP/$case_name.before.json" "$TMP/$case_name.after.json" > "$TMP/$case_name.both.jsonl"
  verify_fixture_intact "$fx" "$TMP/$case_name.stats.before" "$TMP/$case_name.both.jsonl"

  [ "$observed_rc" -eq "$target_rc" ] || {
    echo "FAIL: $case_name independent cleanup exit $observed_rc != $target_rc" >&2
    exit 1
  }
  [ "$invocations" -eq 1 ] || {
    echo "FAIL: $case_name cleanup invocations $invocations != 1" >&2
    exit 1
  }

  jq -e --arg inv "$inv" '
    .event == "build_stack_allocation" and
    .version == 1 and
    .cleanup == "build-stack-docker-prune-mr" and
    .phase == "before" and
    .invocation_id == $inv and
    .scan_status == "complete" and
    .deleted_open_status == "complete" and
    .deleted_open_scope == "one_process" and
    .root_used_bytes != null and
    .root_available_bytes != null and
    .remaining_bytes != null and
    (has("cleanup_result") | not)
  ' "$TMP/$case_name.before.json" >/dev/null || {
    echo "FAIL: $case_name before hook record invalid:" >&2
    cat "$TMP/$case_name.before.json" >&2
    exit 1
  }

  jq -e --arg inv "$inv" --arg res "$expected_result" --arg st "$target_rc" '
    .event == "build_stack_allocation" and
    .version == 1 and
    .cleanup == "build-stack-docker-prune-mr" and
    .phase == "after" and
    .invocation_id == $inv and
    .scan_status == "complete" and
    .deleted_open_status == "complete" and
    .deleted_open_scope == "one_process" and
    .root_used_bytes != null and
    .root_available_bytes != null and
    .remaining_bytes != null and
    .cleanup_result == $res and
    .exit_code == "exited" and
    .exit_status == $st
  ' "$TMP/$case_name.after.json" >/dev/null || {
    echo "FAIL: $case_name after hook record invalid:" >&2
    cat "$TMP/$case_name.after.json" >&2
    exit 1
  }

  echo "PASS: case=$case_name independent_rc=$observed_rc invocations=$invocations"
  jq -c '{phase,invocation_id,scan_status,deleted_open_status,cleanup_result,exit_code,exit_status,elapsed_ms}' "$TMP/$case_name.both.jsonl"
}

run_controlled_cleanup_case success 0 success
run_controlled_cleanup_case exit37 37 exit-code

# Negative control: lock contention (expect busy / scan_lock, cleanup runs once)
fx_lock="$TMP/lock-busy"
make_fixture "$fx_lock"
record_stats "$fx_lock" "$TMP/lock-busy.stats.before"
lock_ready="$TMP/lock-ready"
flock -x "$fx_lock/run/build-stack/allocation" sh -c "touch '$lock_ready'; exec sleep 60" &
lock_pid=$!
BG_PIDS+=("$lock_pid")
for _ in $(seq 1 50); do
  [ -e "$lock_ready" ] && break
  sleep 0.1
done
[ -e "$lock_ready" ] || { echo "FAIL: flock holder did not acquire lock" >&2; exit 1; }

inv_lock="ci-lock-busy-$$"
printf '0\n' > "$TMP/lock-busy.count"
INVOCATION_ID="$inv_lock" run_hook before "$fx_lock" "$TMP/lock-busy.before.json"
set +e
(c="$(cat "$TMP/lock-busy.count")"; printf '%d\n' "$((c + 1))" > "$TMP/lock-busy.count"; exit 37)
lock_cleanup_rc=$?
set -e
INVOCATION_ID="$inv_lock" SERVICE_RESULT=exit-code EXIT_CODE=exited EXIT_STATUS="$lock_cleanup_rc" \
  run_hook after "$fx_lock" "$TMP/lock-busy.after.json"
kill "$lock_pid" 2>/dev/null || true
wait "$lock_pid" 2>/dev/null || true

cat "$TMP/lock-busy.before.json" "$TMP/lock-busy.after.json" > "$TMP/lock-busy.both.jsonl"
verify_fixture_intact "$fx_lock" "$TMP/lock-busy.stats.before" "$TMP/lock-busy.both.jsonl"
[ "$lock_cleanup_rc" -eq 37 ] && [ "$(cat "$TMP/lock-busy.count")" -eq 1 ] || {
  echo "FAIL: lock-busy did not preserve single cleanup execution with exit 37" >&2
  exit 1
}
jq -e --arg inv "$inv_lock" '
  .invocation_id == $inv and .scan_status == "busy" and .reason == "scan_lock" and
  .root_used_bytes != null and .root_available_bytes != null
' "$TMP/lock-busy.before.json" >/dev/null || {
  echo "FAIL: lock-busy before record invalid" >&2; cat "$TMP/lock-busy.before.json" >&2; exit 1
}
jq -e --arg inv "$inv_lock" '
  .invocation_id == $inv and .scan_status == "busy" and .reason == "scan_lock" and
  .cleanup_result == "exit-code" and .exit_code == "exited" and .exit_status == "37"
' "$TMP/lock-busy.after.json" >/dev/null || {
  echo "FAIL: lock-busy after record invalid" >&2; cat "$TMP/lock-busy.after.json" >&2; exit 1
}
echo "PASS: case=lock-busy expected=(busy,scan_lock,exit-code,37,1) independent_rc=$lock_cleanup_rc invocations=1"
jq -c '{phase,invocation_id,scan_status,reason,cleanup_result,exit_code,exit_status,elapsed_ms}' "$TMP/lock-busy.both.jsonl"

# Negative control: inaccessible directory (expect partial / EACCES, cleanup runs once)
# Unprivileged rootless Docker CI containers run as container UID 0 mapped to an
# unprivileged host user. When UID is 0, drop to an unprivileged mapped UID (or
# drop DAC override capabilities if no second UID is mapped) so chmod 000
# triggers a genuine kernel EACCES.
DENIED_RUN_AS=()
DENIED_OWNER=""
DENIED_HOLDER_PID="$HOLDER_PID"
if [ "$(id -u)" -eq 0 ]; then
  [ -x "$SETPRIV_PATH" ] || {
    echo "FAIL: container runs as UID 0 and setpriv is missing: $SETPRIV_PATH" >&2
    exit 1
  }
  drop_uid=""
  drop_gid=""
  if "$SETPRIV_PATH" --reuid=65534 --regid=65534 --clear-groups true 2>/dev/null; then
    drop_uid=65534
    drop_gid=65534
  else
    alt_uid="$(awk '$1 == 0 && $3 >= 2 { print 1; exit } $1 > 0 && $3 >= 1 { print $1; exit }' /proc/self/uid_map 2>/dev/null || true)"
    alt_gid="$(awk '$1 == 0 && $3 >= 2 { print 1; exit } $1 > 0 && $3 >= 1 { print $1; exit }' /proc/self/gid_map 2>/dev/null || true)"
    if [ -n "$alt_uid" ] && [ -n "$alt_gid" ] \
      && "$SETPRIV_PATH" --reuid="$alt_uid" --regid="$alt_gid" --clear-groups true 2>/dev/null; then
      drop_uid="$alt_uid"
      drop_gid="$alt_gid"
    fi
  fi
  if [ -n "$drop_uid" ]; then
    DENIED_RUN_AS=("$SETPRIV_PATH" --reuid="$drop_uid" --regid="$drop_gid" --clear-groups)
    DENIED_OWNER="$drop_uid:$drop_gid"
    chmod 0711 "$TMP"
    "${DENIED_RUN_AS[@]}" sleep 300 &
    DENIED_HOLDER_PID=$!
    BG_PIDS+=("$DENIED_HOLDER_PID")
  elif "$SETPRIV_PATH" "--inh-caps=-dac_override,-dac_read_search" "--ambient-caps=-dac_override,-dac_read_search" "--bounding-set=-dac_override,-dac_read_search" --no-new-privs true 2>/dev/null; then
    DENIED_RUN_AS=("$SETPRIV_PATH" "--inh-caps=-dac_override,-dac_read_search" "--ambient-caps=-dac_override,-dac_read_search" "--bounding-set=-dac_override,-dac_read_search" --no-new-privs)
  else
    echo "FAIL: running as UID 0 and could not drop UID or DAC override capabilities for EACCES probe" >&2
    exit 1
  fi
fi

fx_denied="$TMP/denied"
make_fixture "$fx_denied"
mkdir -p "$fx_denied/var/lib/docker-mr/denied-dir"
printf 'hidden\n' > "$fx_denied/var/lib/docker-mr/denied-dir/$CANARY_NAME"
if [ -n "$DENIED_OWNER" ]; then
  chown -R "$DENIED_OWNER" "$fx_denied"
fi
record_stats "$fx_denied" "$TMP/denied.stats.before"
chmod 000 "$fx_denied/var/lib/docker-mr/denied-dir"
DENIED_PATHS+=("$fx_denied/var/lib/docker-mr/denied-dir")
if ${DENIED_RUN_AS[@]+"${DENIED_RUN_AS[@]}"} ls "$fx_denied/var/lib/docker-mr/denied-dir" >/dev/null 2>&1; then
  echo "FAIL: chmod 000 did not deny directory access under denied probe identity" >&2
  exit 1
fi

run_denied_hook() {
  local phase="$1" root="$2" out="$3"
  ${DENIED_RUN_AS[@]+"${DENIED_RUN_AS[@]}"} "$IONICE_PATH" -c3 "$PYTHON_PATH" -I -S "$HELPER_PATH" \
    build-stack-docker-prune-mr "$phase" "$root" "$DENIED_HOLDER_PID" > "$out"
}

inv_denied="ci-denied-$$"
printf '0\n' > "$TMP/denied.count"
INVOCATION_ID="$inv_denied" run_denied_hook before "$fx_denied" "$TMP/denied.before.json"
(c="$(cat "$TMP/denied.count")"; printf '%d\n' "$((c + 1))" > "$TMP/denied.count")
INVOCATION_ID="$inv_denied" SERVICE_RESULT=success EXIT_CODE=exited EXIT_STATUS=0 \
  run_denied_hook after "$fx_denied" "$TMP/denied.after.json"
chmod u+rwx "$fx_denied/var/lib/docker-mr/denied-dir"

cat "$TMP/denied.before.json" "$TMP/denied.after.json" > "$TMP/denied.both.jsonl"
verify_fixture_intact "$fx_denied" "$TMP/denied.stats.before" "$TMP/denied.both.jsonl"
[ "$(cat "$TMP/denied.count")" -eq 1 ] || { echo "FAIL: denied cleanup count != 1" >&2; exit 1; }
jq -e --arg inv "$inv_denied" '
  .invocation_id == $inv and .scan_status == "partial" and
  .root_used_bytes != null and .root_available_bytes != null and
  any(.stores[]; .store == "docker-mr" and .status == "partial" and .reason == "EACCES")
' "$TMP/denied.before.json" >/dev/null || {
  echo "FAIL: denied before record invalid" >&2; cat "$TMP/denied.before.json" >&2; exit 1
}
jq -e --arg inv "$inv_denied" '
  .invocation_id == $inv and .scan_status == "partial" and
  .cleanup_result == "success" and .exit_code == "exited" and .exit_status == "0" and
  any(.stores[]; .store == "docker-mr" and .status == "partial" and .reason == "EACCES")
' "$TMP/denied.after.json" >/dev/null || {
  echo "FAIL: denied after record invalid" >&2; cat "$TMP/denied.after.json" >&2; exit 1
}
echo "PASS: case=denied identity=${DENIED_OWNER:-uid:$(id -u)} expected=(partial,EACCES,success,0,1) independent_rc=0 invocations=1"
jq -c '{phase,invocation_id,scan_status,cleanup_result,exit_code,exit_status,elapsed_ms,docker_mr:(.stores[]|select(.store=="docker-mr"))}' "$TMP/denied.both.jsonl"

# Negative control: real 45-second SIGALRM deadline on the unmodified helper.
# Synchronize on the helper ACTUALLY holding <root>/run/build-stack/allocation
# (acquired inside sample(), strictly after signal.alarm(45) is armed) and
# re-confirm the lock stays held after SIGSTOP moves the process to state T.
# Run two parallel bounded probes to bracket the real ITIMER_REAL deadline to
# (35s, 46s] without modifying constants or using a reduced-limit copy:
#   - deadline-early: resume after 35s paused -> must finish "complete"
#     (rejects shorter alarms such as 1s, 10s, or 30s).
#   - deadline-fire:  resume after 46s paused -> must report "timeout" /
#     "scan_deadline" with elapsed_ms >= 45000 (independent 65s watchdog idle).
make_deadline_fixture() {
  local dir="$1" sub
  make_fixture "$dir"
  for sub in $(seq -w 1 40); do
    mkdir -p "$dir/var/lib/docker-mr/batch-$sub"
    seq -f "$dir/var/lib/docker-mr/batch-$sub/f-%04g" 1 250 | xargs touch
  done
}

# Pure bash /proc/<pid>/status reader avoids spawning awk on each poll.
read_proc_field() {
  local pid="$1" want="$2" k v
  while IFS=$':\t ' read -r k v; do
    if [ "$k" = "$want" ]; then
      printf '%s\n' "$v"
      return 0
    fi
  done < "/proc/$pid/status" 2>/dev/null || true
  return 1
}

# Read-only /proc/locks check proves the helper itself holds LOCK_EX on the
# measurement lock inode (inside sample(), strictly after signal.alarm(45))
# without contending for the lock as flock(1) would.
helper_holds_lock() {
  local want_pid="$1" want_ino="$2" _ kind mode pid dev_ino
  while read -r _ kind _ mode pid dev_ino _; do
    if [ "$kind" = "FLOCK" ] && [ "$mode" = "WRITE" ] \
      && [ "$pid" = "$want_pid" ] && [[ "$dev_ino" == *":$want_ino" ]]; then
      return 0
    fi
  done < /proc/locks
  return 1
}

launch_and_freeze_in_scan() {
  local label="$1" fx="$2" inv="$3" out="$4" pid_file="$5" wd_file="$6" epoch_file="$7"
  local attempt helper_pid watchdog_pid lock_epoch locked state lock_ino
  local lock_path="$fx/run/build-stack/allocation"
  [ -r /proc/locks ] || {
    echo "FAIL: /proc/locks is not readable; cannot synchronize deadline probe safely" >&2
    return 1
  }
  lock_ino="$(stat -c '%i' "$lock_path")"
  for attempt in 1 2 3; do
    : > "$out"
    INVOCATION_ID="$inv" "$IONICE_PATH" -c3 "$PYTHON_PATH" -I -S "$HELPER_PATH" \
      build-stack-docker-prune-mr before "$fx" "$HOLDER_PID" > "$out" &
    helper_pid=$!
    (
      sleep 65 &
      spid=$!
      trap 'kill "$spid" 2>/dev/null || true; exit 0' TERM
      wait "$spid" && kill -KILL "$helper_pid" 2>/dev/null || true
    ) &
    watchdog_pid=$!

    locked=0
    lock_epoch=""
    while kill -0 "$helper_pid" 2>/dev/null; do
      if helper_holds_lock "$helper_pid" "$lock_ino"; then
        lock_epoch="$(date +%s)"
        if kill -STOP "$helper_pid" 2>/dev/null; then
          # Confirm the kernel stopped the helper AND the lock is still held.
          state=""
          for _ in $(seq 1 20); do
            state="$(read_proc_field "$helper_pid" State || true)"
            case "$state" in
              T*) break ;;
              "") break ;;
            esac
            sleep 0.05
          done
          if [[ "$state" == T* ]] && helper_holds_lock "$helper_pid" "$lock_ino"; then
            locked=1
            break
          fi
          kill -CONT "$helper_pid" 2>/dev/null || true
        fi
        break
      fi
    done

    if [ "$locked" -eq 1 ]; then
      printf '%s\n' "$helper_pid" > "$pid_file"
      printf '%s\n' "$watchdog_pid" > "$wd_file"
      printf '%s\n' "$lock_epoch" > "$epoch_file"
      echo "deadline probe ($label): attempt=$attempt pid=$helper_pid state=$state lock_ino=$lock_ino lock_held=true"
      return 0
    fi

    wait "$helper_pid" 2>/dev/null || true
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    echo "deadline probe ($label): attempt=$attempt exited before lock-held SIGSTOP; retrying capture"
  done
  echo "FAIL: deadline probe ($label) could not freeze helper while holding measurement lock" >&2
  return 1
}

resume_and_collect() {
  local label="$1" pid="$2" wd="$3"
  kill -CONT "$pid"
  set +e
  wait "$pid"
  local rc=$?
  set -e
  kill "$wd" 2>/dev/null || true
  wait "$wd" 2>/dev/null || true
  [ "$rc" -eq 0 ] || {
    echo "FAIL: deadline probe ($label) exited $rc (watchdog or crash)" >&2
    exit 1
  }
}

fx_early="$TMP/deadline-early"
fx_fire="$TMP/deadline-fire"
make_deadline_fixture "$fx_early"
cp -a "$fx_early" "$fx_fire"
record_stats "$fx_early" "$TMP/deadline-early.stats.before"
record_stats "$fx_fire" "$TMP/deadline-fire.stats.before"

inv_early="ci-deadline-early-$$"
inv_fire="ci-deadline-fire-$$"
early_out="$TMP/deadline-early.before.json"
fire_out="$TMP/deadline-fire.before.json"

launch_and_freeze_in_scan early "$fx_early" "$inv_early" "$early_out" \
  "$TMP/early.pid" "$TMP/early.wd" "$TMP/early.epoch"
launch_and_freeze_in_scan fire "$fx_fire" "$inv_fire" "$fire_out" \
  "$TMP/fire.pid" "$TMP/fire.wd" "$TMP/fire.epoch"

early_pid="$(cat "$TMP/early.pid")"
early_wd="$(cat "$TMP/early.wd")"
early_epoch="$(cat "$TMP/early.epoch")"
fire_pid="$(cat "$TMP/fire.pid")"
fire_wd="$(cat "$TMP/fire.wd")"
fire_epoch="$(cat "$TMP/fire.epoch")"
BG_PIDS+=("$early_pid" "$early_wd" "$fire_pid" "$fire_wd")

# Resume the short control at 35s: must NOT have timed out yet.
while [ $(( $(date +%s) - early_epoch )) -lt 35 ]; do
  sleep 1
done
resume_and_collect early "$early_pid" "$early_wd"

# Resume the deadline probe at 46s: the helper's own 45s SIGALRM must have fired.
while [ $(( $(date +%s) - fire_epoch )) -lt 46 ]; do
  sleep 1
done
resume_and_collect fire "$fire_pid" "$fire_wd"

verify_fixture_intact "$fx_early" "$TMP/deadline-early.stats.before" "$early_out"
verify_fixture_intact "$fx_fire" "$TMP/deadline-fire.stats.before" "$fire_out"

jq -e --arg inv "$inv_early" '
  .event == "build_stack_allocation" and
  .version == 1 and
  .cleanup == "build-stack-docker-prune-mr" and
  .phase == "before" and
  .invocation_id == $inv and
  .scan_status == "complete" and
  .elapsed_ms >= 33000 and
  .elapsed_ms < 45000 and
  .root_used_bytes != null and
  .root_available_bytes != null
' "$early_out" >/dev/null || {
  echo "FAIL: deadline-early control did not complete before 45s (shorter deadline detected?):" >&2
  cat "$early_out" >&2
  exit 1
}

jq -e --arg inv "$inv_fire" '
  .event == "build_stack_allocation" and
  .version == 1 and
  .cleanup == "build-stack-docker-prune-mr" and
  .phase == "before" and
  .invocation_id == $inv and
  .scan_status == "timeout" and
  .reason == "scan_deadline" and
  .elapsed_ms >= 45000 and
  .elapsed_ms < 60000 and
  .root_used_bytes != null and
  .root_available_bytes != null
' "$fire_out" >/dev/null || {
  echo "FAIL: deadline-fire record invalid:" >&2
  cat "$fire_out" >&2
  exit 1
}
echo "PASS: case=deadline (lock-held bracket: >35s complete, <=46s timeout/scan_deadline, 65s watchdog idle)"
jq -c '{phase,invocation_id,scan_status,reason,elapsed_ms,root_used_bytes,root_available_bytes}' "$early_out" "$fire_out"
echo "PASS: all build-stack cleanup native validation and hook exercises succeeded"
