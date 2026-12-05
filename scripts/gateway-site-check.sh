#!/usr/bin/env bash
# Prints "<host> <HTTP status>" for every named site the home gateway's Caddy
# serves, read from the Caddyfile template the NixOS host renders. Run it
# before and after a gateway change and diff the two outputs:
#
#   scripts/gateway-site-check.sh > /tmp/gw-before.txt
#   ... deploy ...
#   scripts/gateway-site-check.sh > /tmp/gw-after.txt
#   diff /tmp/gw-before.txt /tmp/gw-after.txt
#
# A status is what the site answers from this machine (redirects are not
# followed, so SSO-protected sites show 302). 000 means no answer in 8 s.
# Wildcard and port-only site blocks are skipped.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
caddyfile="$root/ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2"

# Site addresses: lines starting at column 0 that open a block, e.g.
# "grafana.home.shdr.ch {" or "a.example, b.example {".
hosts=$(grep -E '^[a-z0-9][^ {]*([ ,]+[^ {]+)* *\{ *$' "$caddyfile" \
  | sed 's/{.*//' | tr ',' '\n' | tr -d ' ' \
  | grep -E '^[a-z0-9.-]+\.[a-z]+$' | sort -u)

for h in $hosts; do
  code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' "https://$h/" || true)
  echo "$h $code"
done
