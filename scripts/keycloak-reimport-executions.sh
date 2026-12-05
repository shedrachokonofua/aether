#!/usr/bin/env bash
# Run after moving Keycloak by realm export/import (it gives authentication
# executions new ids). Usage: KC=https://auth.shdr.ch scripts/keycloak-reimport-executions.sh [--apply]
# Without --apply it prints the state rm / import commands. Needs every tofu
# provider logged in (task login) because tofu import initialises them all.
# Prints (or with --apply runs) tofu state rm + import for the Keycloak
# authentication executions and execution configs whose ids change on a
# realm export/import. KC = base URL of the server that holds the new ids.
set -euo pipefail
KC=${KC:?}; MODE=${1:-print}
AU=$(sops -d secrets/secrets.yml | yq -r '.keycloak.bootstrap_admin_user'); AP=$(sops -d secrets/secrets.yml | yq -r '.keycloak.bootstrap_admin_password')
TOK=$(curl -s -m 15 -d grant_type=password -d client_id=admin-cli --data-urlencode "username=$AU" --data-urlencode "password=$AP" "$KC/realms/master/protocol/openid-connect/token" | jq -r .access_token)
api(){ curl -s -m 20 -H "Authorization: Bearer $TOK" "$KC/admin/realms$1"; }
EX=$(tofu -chdir=tofu state list | grep -E '^module\.home\.keycloak_authentication_execution\.' || true)
CF=$(tofu -chdir=tofu state list | grep -E '^module\.home\.keycloak_authentication_execution_config\.' || true)
declare -A NEWID
out=()
for a in $EX; do
  j=$(tofu -chdir=tofu state show -no-color "$a" | sed -nE 's/^ +(realm_id|parent_flow_alias|authenticator|priority) += +"?([^"]*)"?$/\1=\2/p')
  realm=$(echo "$j" | sed -n 's/^realm_id=//p'); flow=$(echo "$j" | sed -n 's/^parent_flow_alias=//p'); auth=$(echo "$j" | sed -n 's/^authenticator=//p')
  ids=$(api "/$realm/authentication/flows/$(jq -rn --arg s "$flow" '$s|@uri')/executions" | jq -r --arg p "$auth" --arg f "$flow" '[.[]|select(.providerId==$p)]|map(.id)|join(" ")')
  n=$(echo $ids | wc -w | tr -d ' ')
  if [ "$n" != 1 ]; then echo "AMBIGUOUS $a realm=$realm flow=$flow auth=$auth matches=$n" >&2; exit 1; fi
  NEWID[$a]=$ids
  out+=("tofu -chdir=tofu state rm '$a'" "tofu -chdir=tofu import '$a' '$realm/$flow/$ids'")
done
for c in $CF; do
  j=$(tofu -chdir=tofu state show -no-color "$c" | sed -nE 's/^ +(realm_id|alias) += +"?([^"]*)"?$/\1=\2/p')
  realm=$(echo "$j" | sed -n 's/^realm_id=//p'); alias=$(echo "$j" | sed -n 's/^alias=//p')
  # Every execution in the realm that carries a config; the one whose config
  # has this alias gives both new ids.
  pair=$(for f in $(api "/$realm/authentication/flows" | jq -r '.[].alias|@uri'); do api "/$realm/authentication/flows/$f/executions"; done \
    | jq -rs '[.[][]|select(.authenticationConfig!=null)|"\(.id) \(.authenticationConfig)"]|unique|.[]' \
    | while read -r eid cid; do a=$(api "/$realm/authentication/config/$cid" | jq -r .alias); if [ "$a" = "$alias" ]; then echo "$eid $cid"; fi; done | sort -u)
  [ "$(echo "$pair" | grep -c .)" = 1 ] || { echo "AMBIGUOUS config $c alias=$alias matches=[$pair]" >&2; exit 1; }
  set -- $pair; out+=("tofu -chdir=tofu state rm '$c'" "tofu -chdir=tofu import '$c' '$realm/$1/$2'")
done
for o in "${out[@]}"; do if [ "$MODE" = --apply ]; then echo "+ $o"; eval "TF_VAR_keycloak_url=$KC $o" 2>&1 | grep -E "Import successful|Removed|Error" | head -2; else echo "$o"; fi; done
