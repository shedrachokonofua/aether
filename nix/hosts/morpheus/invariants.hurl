# =============================================================================
# Metatron `morpheus` — 15-Minute "Closed Means Closed" Outside-In Invariants
# =============================================================================
# Run from OCI ca-toronto-1 (zero WireGuard, zero LAN access, zero bypass).
# Grounded in the public/internal split declared in:
#   - ansible/playbooks/public_gateway_stack/caddy/Caddyfile.j2
#   - ansible/playbooks/home_gateway_stack/caddy/Caddyfile.j2 (:9444 public edge)
#   - tofu/cloudflare.tf
#
# Any failure here means either an internal surface leaked onto the public
# internet, an auth gate opened, or a declared public endpoint degraded.

# --- 1. Closed Means Closed: Keycloak Admin & Master Realm MUST 404 ----------

GET https://auth.shdr.ch/admin/
HTTP 404

GET https://auth.shdr.ch/realms/master/.well-known/openid-configuration
HTTP 404

# --- 2. Closed Means Closed: Private Subdomains MUST 404 ---------------------

GET https://mars.seven30.xyz/
HTTP 404

GET https://k8s.seven30.xyz/version
HTTP 404

GET https://k8s.seven30.xyz/api
HTTP 404

GET https://arpa.attain.ing/
HTTP 404

# --- 3. Closed Means Closed: Internal *.home.shdr.ch MUST NEVER Answer -------

GET https://bao.home.shdr.ch/v1/sys/health
HTTP 404

GET https://gitlab.home.shdr.ch/
HTTP 404

GET https://grafana.home.shdr.ch/
HTTP 404

GET https://clickhouse.home.shdr.ch/
HTTP 404

GET https://hyperdx.home.shdr.ch/
HTTP 404

GET https://bastion.home.shdr.ch/
HTTP 404

GET https://niobe.home.shdr.ch/
HTTP 404

# --- 4. Auth-Gated Public Apps MUST Reject Unauthenticated Access ------------

GET https://helios.shdr.ch/
[Options]
location: false
HTTP 302
[Asserts]
header "Location" contains "/oauth2/start"

GET https://pdf.shdr.ch/
[Options]
location: false
HTTP *
[Asserts]
status >= 302
status <= 403
status != 400
status != 404

# --- 5. HTTPS Enforcement (Always Use HTTPS at Cloudflare Edge) --------------

GET http://shdr.ch/
[Options]
location: false
HTTP *
[Asserts]
status >= 301
status <= 308
header "Location" startsWith "https://"

# --- 6. Declared Public Endpoints Must Remain Healthy ------------------------

GET https://shdr.ch/
HTTP 200

GET https://attain.ing/
HTTP 200

GET https://auth.shdr.ch/realms/aether/.well-known/openid-configuration
HTTP 200
[Asserts]
jsonpath "$.issuer" == "https://auth.shdr.ch/realms/aether"
jsonpath "$.jwks_uri" startsWith "https://auth.shdr.ch/"

GET https://k8s.seven30.xyz/.well-known/openid-configuration
HTTP 200
[Asserts]
jsonpath "$.jwks_uri" exists

GET https://nextcloud.shdr.ch/status.php
HTTP 200
[Asserts]
header "Strict-Transport-Security" contains "max-age="

GET https://status.shdr.ch/
[Options]
location: false
HTTP *
[Asserts]
status >= 200
status <= 302
