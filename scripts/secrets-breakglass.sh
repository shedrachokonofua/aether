#!/usr/bin/env bash
# Write an offline break-glass copy of the SOPS files, encrypted to the offline
# age key.
#
# The files in git are locked with OpenBao Transit and AWS KMS only. This is
# the copy that still opens when both are gone: each secrets file is decrypted
# in a pipe and re-encrypted to the age recipient in config/public-age-keys.txt.
# Plaintext never touches disk.
#
# The output belongs offline, next to the age private key (USB, safe). Do not
# commit it or upload it: an age-wrapped copy that others can fetch is exactly
# what the SOPS files no longer carry. Re-run after secrets change.
#
# Usage:   task secrets:breakglass [-- <output-dir>]
#          (default output: ~/.aether-toolbox/breakglass)
# Restore: age -d -i <age-key-file> secrets.yml.age > secrets.yml
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

out_dir="${1:-${AETHER_CACHE_DIR:-$HOME/.aether-toolbox}/breakglass}"
mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd -P)"
case "$out_dir/" in
  "$(pwd -P)"/*) echo "ERROR: refusing to write the break-glass copy inside the repo" >&2; exit 1 ;;
esac
chmod 700 "$out_dir"
umask 077

recipient="$(grep -m1 '^age1' config/public-age-keys.txt || true)"
[ -n "$recipient" ] || { echo "ERROR: no age recipient in config/public-age-keys.txt" >&2; exit 1; }

count=0
for f in secrets/*.yml secrets/*.yaml; do
  [ -f "$f" ] || continue
  grep -q '^sops:' "$f" || continue
  out="$out_dir/$(basename "$f").age"
  sops -d "$f" | age -r "$recipient" -o "$out.tmp"
  mv "$out.tmp" "$out"
  echo "wrote:   $out"
  count=$((count + 1))
done
[ "$count" -gt 0 ] || { echo "ERROR: no SOPS files found under secrets/" >&2; exit 1; }

printf '%s  commit %s  recipient %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(git rev-parse HEAD)" "$recipient" > "$out_dir/MANIFEST"
echo "done:    $count files, readable only with the offline age key"
echo "next:    copy $out_dir to offline storage next to the age key"
