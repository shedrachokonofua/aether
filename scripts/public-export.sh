#!/usr/bin/env bash
# Build the sanitized public snapshot of this repo.
#
# The public repo gets snapshots, never private history: each run turns one
# commit of the private repo into a single tree with the paths in
# .public-export-exclude removed, checks that tree against .public-export-deny
# and gitleaks, and only then (with --commit) records it as one squashed
# commit on refs/public-export/main. Nothing is pushed by this script.
#
# Usage: task public:export [-- --ref <ref>] [--commit] [--keep]
#   --ref <ref>  commit to export (default HEAD)
#   --commit     record the snapshot on refs/public-export/main if the guards pass
#   --keep       keep the exported tree on disk and print its path
#
# Publishing is a separate, deliberate step:
#   git push <public-remote> refs/public-export/main:refs/heads/main
# The first push replaces the public history and needs --force.
set -euo pipefail

REF="HEAD"
COMMIT=0
KEEP=0
SNAPSHOT_REF="refs/public-export/main"

while [ $# -gt 0 ]; do
  case "$1" in
    --ref) REF="${2:?--ref needs a value}"; shift 2 ;;
    --commit) COMMIT=1; shift ;;
    --keep) KEEP=1; shift ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

exclude_file=".public-export-exclude"
deny_file=".public-export-deny"
for f in "$exclude_file" "$deny_file"; do
  [ -f "$f" ] || { echo "ERROR: $f is missing; refusing to export without it" >&2; exit 1; }
done

# Strip comments, blank lines and trailing slashes from a list file.
read_list() { sed -e 's/[[:space:]]*#.*$//' -e 's/[[:space:]]*$//' -e 's:/*$::' "$1" | grep -v '^$' || true; }

tmp="$(mktemp -d)"
export_dir="$tmp/tree"
mkdir -p "$export_dir"
cleanup() { if [ "$KEEP" -eq 1 ]; then echo "kept:     $export_dir"; else rm -rf "$tmp"; fi; }
trap cleanup EXIT

# Build the tree in a scratch index: the source commit minus the excluded
# paths. The guards below run on exactly this tree, and --commit records
# exactly this tree, so what is checked is what would be published.
export GIT_INDEX_FILE="$tmp/index"
git read-tree "$REF"
total="$(git ls-files | wc -l | tr -d ' ')"

excludes=()
while IFS= read -r line; do excludes+=("$line"); done < <(read_list "$exclude_file")
[ "${#excludes[@]}" -gt 0 ] || { echo "ERROR: $exclude_file lists no paths" >&2; exit 1; }
git rm -r -q --cached --ignore-unmatch -- "${excludes[@]}"

kept="$(git ls-files | wc -l | tr -d ' ')"
tree="$(git write-tree)"
git --work-tree="$export_dir" checkout-index -a -f
unset GIT_INDEX_FILE

echo "source:   $(git rev-parse --short "$REF") ($total files)"
echo "snapshot: $kept files, $((total - kept)) excluded"

failed=0

# Guard 1: nothing on the deny list may appear anywhere in the snapshot.
while IFS= read -r pattern; do
  hits="$(grep -rIlE -e "$pattern" "$export_dir" 2>/dev/null | sed "s|^$export_dir/||" || true)"
  if [ -n "$hits" ]; then
    failed=1
    echo "DENIED:   pattern '$pattern' found in:"
    echo "$hits" | sed 's/^/            /'
  fi
done < <(read_list "$deny_file")

# Guard 2: gitleaks over the snapshot, with the working tree's .gitleaks.toml
# (like the exclude and deny lists, policy comes from the working tree). Its
# SOPS path allowance cannot hide a leaked SOPS file, because guard 1 rejects
# any SOPS ciphertext by content.
if command -v gitleaks >/dev/null 2>&1; then
  if ! gitleaks dir "$export_dir" --config "$repo_root/.gitleaks.toml" \
      --no-banner --redact --log-level error \
      --report-format json --report-path "$tmp/gitleaks.json" >/dev/null 2>&1; then
    failed=1
    echo "DENIED:   gitleaks findings:"
    if command -v jq >/dev/null 2>&1; then
      jq -r '.[] | "            \(.RuleID)  \(.File):\(.StartLine)"' "$tmp/gitleaks.json" \
        | sed "s|$export_dir/||" | sort -u
    fi
  fi
else
  failed=1
  echo "DENIED:   gitleaks is not on PATH (run inside nix develop)"
fi

if [ "$failed" -ne 0 ]; then
  echo "result:   BLOCKED, no snapshot recorded"
  exit 1
fi
echo "guards:   deny list clean, gitleaks clean"

if [ "$COMMIT" -eq 0 ]; then
  echo "result:   dry run passed (use --commit to record the snapshot)"
  exit 0
fi

parent="$(git rev-parse -q --verify "$SNAPSHOT_REF" || true)"
if [ -n "$parent" ] && [ "$(git rev-parse "$parent^{tree}")" = "$tree" ]; then
  echo "result:   no change since the last snapshot ($(git rev-parse --short "$parent"))"
  exit 0
fi

message="sync: $(date -u +%Y-%m-%d)"
if [ -n "$parent" ]; then
  commit="$(git commit-tree "$tree" -p "$parent" -m "$message")"
else
  commit="$(git commit-tree "$tree" -m "$message")"
fi
git update-ref "$SNAPSHOT_REF" "$commit"
echo "result:   recorded $(git rev-parse --short "$commit") on $SNAPSHOT_REF (not pushed)"
