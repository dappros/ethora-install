#!/bin/bash
# Tests for the community module on a host install (deploy.yml `community:`):
#   - the deploy.yml templates carry the block
#   - validate.sh: enabled is a boolean, hosts a list of plain host names
#   - refresh-deploy-env.sh / setup-env.sh: COMMUNITY_ENABLED, COMMUNITY_HOSTS
#     (normalised) and COMMUNITY_CLIENT_URL reach .deploy.env and backend.env
#   - setup-nginx.sh: one server block per host that has a certificate, stale
#     ones removed; `nginx -t` on the result when Docker is available
#   - setup-ssl.sh: a community host never fails the run
# Run: bash deploy/scripts/tests/community-host.test.sh   (needs yq; Docker optional)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY="$(cd "$HERE/../.." && pwd)"
S="$DEPLOY/scripts"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
skip() { SKIP=$((SKIP+1)); echo "  skip $1"; }
command -v yq >/dev/null 2>&1 || { echo "yq is required"; exit 2; }

echo "# scripts parse"
for f in validate.sh refresh-deploy-env.sh setup-env.sh setup-nginx.sh setup-ssl.sh; do
  bash -n "$S/$f" && ok "bash -n $f" || fail "bash -n $f"
done

echo "# deploy.yml templates"
for f in deploy.yml.template deploy-local.yml.template; do
  [ "$(yq eval '.community.enabled' "$DEPLOY/config/$f")" = false ] && [ "$(yq eval '.community.hosts | tag' "$DEPLOY/config/$f")" = '!!seq' ] \
    && ok "$f: community.enabled false, hosts a list" || fail "$f community block"
done
for k in COMMUNITY_ENABLED COMMUNITY_CLIENT_URL; do
  grep -qx "$k={{$k}}" "$DEPLOY/templates/backend.env.template" && grep -q "replace_literal \"{{$k}}\"" "$S/setup-env.sh" \
    && ok "backend.env.template: $k, rendered by setup-env.sh" || fail "backend.env.template / setup-env.sh: $k"
done

echo "# validate.sh"
# The community section on its own, with the script's log/warn/error.
{
  sed -n '/^log()/,/^}/p;/^error()/,/^}/p;/^warn()/,/^}/p' "$S/validate.sh"
  sed -n '/^# Community module (community:)/,/^log "  Community:/p' "$S/validate.sh"
} > "$T/validate.sh"
grep -q 'COMMUNITY_HOSTS_LIST' "$T/validate.sh" && ok "community section found" || fail "community section"
val() { # val <deploy.yml body>: runs the section, prints its output, returns its status
  printf '%s\n' "$1" > "$T/v.yml"
  CONFIG_FILE="$T/v.yml" bash -c 'set -e; source "$1"' _ "$T/validate.sh" 2>&1
}
DOMAINS='domains: {api: api.chat.example.com, web: app.chat.example.com, xmpp: xmpp.chat.example.com, files: files.chat.example.com}'
out="$(val "$DOMAINS")" && echo "$out" | grep -q 'Community: false.*custom hosts: none' && ok "no block: off, no hosts" || fail "no block" "$out"
out="$(val "$DOMAINS
community: {enabled: true, hosts: [Forum.Example.com, community.example.org]}")" \
  && echo "$out" | grep -q 'Community: true.*custom hosts: forum.example.com community.example.org' && ok "valid hosts accepted (lower-cased)" || fail "valid hosts" "$out"
for bad in 'hosts: forum.example.com' 'hosts: [https://forum.example.com]' 'hosts: ["*.example.com"]' 'hosts: [forum.example.com:8443]' \
           'hosts: [app.chat.example.com]' 'enabled: "yes"'; do
  out="$(val "$DOMAINS
community: {$bad}")" && fail "refused: $bad" "$out" || { echo "$out" | grep -q '\[ERROR\] community\.' && ok "refused: $bad" || fail "refused with a message: $bad" "$out"; }
done

echo "# refresh-deploy-env.sh"
D="$T/inst/deploy"; mkdir -p "$D/scripts" "$D/config"
cp "$S/refresh-deploy-env.sh" "$D/scripts/"
printf 'export API_DOMAIN="api.chat.example.com"\n' > "$D/.deploy.env"
printf '%s\ncommunity:\n  enabled: true\n  hosts: [Forum.Example.com, forum.example.com, "bad host", community.example.org]\n' "$DOMAINS" > "$D/config/deploy.yml"
bash "$D/scripts/refresh-deploy-env.sh" >"$T/r.out" 2>&1 || fail "refresh ran" "$(cat "$T/r.out")"
envget() { bash -c 'set -e; source "$1"; eval "printf %s \"\${$2:-}\""' _ "$D/.deploy.env" "$1"; }
[ "$(envget COMMUNITY_ENABLED)" = true ] && ok "COMMUNITY_ENABLED written" || fail "COMMUNITY_ENABLED" "$(envget COMMUNITY_ENABLED)"
[ "$(envget COMMUNITY_HOSTS)" = "forum.example.com,community.example.org" ] && ok "COMMUNITY_HOSTS lower-cased, deduplicated, invalid dropped" || fail "COMMUNITY_HOSTS" "$(envget COMMUNITY_HOSTS)"
printf '%s\ncommunity:\n  enabled: false\n  hosts: []\n' "$DOMAINS" > "$D/config/deploy.yml"
bash "$D/scripts/refresh-deploy-env.sh" >"$T/r.out" 2>&1
[ "$(envget COMMUNITY_ENABLED)" = false ] && [ -z "$(envget COMMUNITY_HOSTS)" ] && ok "switched off and the list emptied" || fail "cleared" "$(grep COMMUNITY "$D/.deploy.env")"

echo "# setup-env.sh"
{
  sed -n '/^persist_env_var()/,/^}/p' "$S/setup-env.sh"
  sed -n '/^    # Community module (community:)/,/paste -sd, -)"$/p' "$S/setup-env.sh" | sed 's/^    //'
  sed -n '/^# Where the API fetches the chat bundle the community pages load/,/^persist_env_var "COMMUNITY_CLIENT_URL"/p' "$S/setup-env.sh"
} > "$T/setup-env.sh"
grep -q 'export COMMUNITY_HOSTS=' "$T/setup-env.sh" && grep -q 'COMMUNITY_CLIENT_URL="https://' "$T/setup-env.sh" && ok "community blocks found" || fail "setup-env.sh blocks"
senv() { # senv <api domain> <web domain>: prints the resulting .deploy.env
  : > "$T/s.env"
  ENV_FILE="$T/s.env" CONFIG_FILE="$D/config/deploy.yml" API_DOMAIN="$1" WEB_DOMAIN="$2" bash -c 'set -e; source "$1"' _ "$T/setup-env.sh" >/dev/null 2>&1
  cat "$T/s.env"
}
printf '%s\ncommunity: {enabled: true, hosts: [Forum.Example.com]}\n' "$DOMAINS" > "$D/config/deploy.yml"
out="$(senv api.chat.example.com app.chat.example.com)"
grep -qx 'export COMMUNITY_ENABLED="true"' <<<"$out" && grep -qx 'export COMMUNITY_HOSTS="forum.example.com"' <<<"$out" \
  && grep -qx 'export COMMUNITY_CLIENT_URL="https://app.chat.example.com/community-client"' <<<"$out" \
  && ok "enabled, hosts and the web host's bundle URL persisted" || fail "setup-env.sh values" "$out"
out="$(senv localhost localhost)"
grep -qx 'export COMMUNITY_CLIENT_URL=""' <<<"$out" && ok "localhost: no bundle URL (Vite serves the web app)" || fail "localhost bundle URL" "$out"

echo "# setup-nginx.sh"
{
  sed -n '/^log()/,/^}/p;/^replace_template()/,/^}/p;/^remove_config_if_present()/,/^}/p;/^render_community_hosts()/,/^}/p' "$S/setup-nginx.sh"
} > "$T/nginx.sh"
grep -q 'render_community_hosts()' "$T/nginx.sh" && grep -qx 'render_community_hosts' "$S/setup-nginx.sh" && ok "render_community_hosts defined and called" || fail "render_community_hosts"
N="$T/conf.d"; L="$T/live"; mkdir -p "$N" "$L/forum.example.com"
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -keyout "$L/forum.example.com/privkey.pem" -out "$L/forum.example.com/fullchain.pem" \
  -subj "/CN=forum.example.com" >/dev/null 2>&1
echo stale > "$N/ethora-community-host-old.example.com.conf"
echo keep > "$N/ethora-web.conf"
out="$(NGINX_CONF_DIR="$N" LETSENCRYPT_LIVE_DIR="$L" DEPLOY_DIR="$DEPLOY" ROOT_DIR="$T" BACKEND_PORT=8080 \
  COMMUNITY_HOSTS="forum.example.com,new.example.org" bash -c 'set -e; source "$1"; render_community_hosts' _ "$T/nginx.sh" 2>&1)" \
  && ok "renders" || fail "render" "$out"
C="$N/ethora-community-host-forum.example.com.conf"
[ -f "$C" ] && grep -q 'server_name forum.example.com;' "$C" && grep -q 'proxy_pass http://127.0.0.1:8080/community/;' "$C" \
  && grep -q 'proxy_set_header X-Community-Base "/";' "$C" && grep -q 'proxy_set_header X-Community-App "";' "$C" \
  && grep -q 'ssl_certificate /etc/letsencrypt/live/forum.example.com/fullchain.pem;' "$C" \
  && ok "host with a certificate: server block to the API's community pages" || fail "server block" "$(cat "$C" 2>/dev/null)"
! grep -q '{{' "$C" && ok "no unrendered placeholders" || fail "placeholders left" "$(grep '{{' "$C")"
[ ! -e "$N/ethora-community-host-new.example.org.conf" ] && echo "$out" | grep -q 'Community host new.example.org has no certificate' \
  && ok "host without a certificate: left out with a warning" || fail "host without certificate" "$out"
[ ! -e "$N/ethora-community-host-old.example.com.conf" ] && [ -f "$N/ethora-web.conf" ] && ok "a host no longer listed is removed, other configs kept" || fail "stale cleanup" "$(ls "$N")"
NGINX_CONF_DIR="$N" LETSENCRYPT_LIVE_DIR="$L" DEPLOY_DIR="$DEPLOY" ROOT_DIR="$T" BACKEND_PORT=8080 COMMUNITY_HOSTS="" \
  bash -c 'set -e; source "$1"; render_community_hosts' _ "$T/nginx.sh" >/dev/null 2>&1
[ ! -e "$C" ] && ok "an emptied list removes every community host" || fail "emptied list"
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && docker image inspect nginx:1.27-alpine >/dev/null 2>&1; then
  NGINX_CONF_DIR="$N" LETSENCRYPT_LIVE_DIR="$L" DEPLOY_DIR="$DEPLOY" ROOT_DIR="$T" BACKEND_PORT=8080 COMMUNITY_HOSTS="forum.example.com" \
    bash -c 'set -e; source "$1"; render_community_hosts' _ "$T/nginx.sh" >/dev/null 2>&1
  rm -f "$N/ethora-web.conf"; chmod -R a+rX "$T/conf.d" "$L"
  docker run --rm -v "$N:/etc/nginx/conf.d:ro" -v "$L:/etc/letsencrypt/live:ro" nginx:1.27-alpine nginx -t >"$T/nt" 2>&1 \
    && ok "nginx -t accepts the server block" || fail "nginx -t" "$(tail -n 3 "$T/nt")"
else
  skip "nginx -t (Docker or nginx:1.27-alpine not available)"
fi

echo "# setup-ssl.sh"
B="$(sed -n '/# Custom host names of communities (community.hosts, COMMUNITY_HOSTS in/,/^    done$/p' "$S/setup-ssl.sh")"
echo "$B" | grep -q 'certbot certonly' && echo "$B" | grep -q '|| warn' && ! echo "$B" | grep -qE 'failed_count|write_placeholder_cert' \
  && ok "certbot: a community host that fails is a warning, no placeholder" || fail "certbot community loop" "$B"
fl=$(grep -n 'Custom host names of communities (community.hosts, COMMUNITY_HOSTS in' "$S/setup-ssl.sh" | cut -d: -f1)
fc=$(grep -n 'if \[ "${failed_count:-0}" -gt 0 \]' "$S/setup-ssl.sh" | cut -d: -f1)
[ -n "$fl" ] && [ -n "$fc" ] && [ "$fl" -lt "$fc" ] && ok "requested while nginx is stopped (before the failure exit)" || fail "order in setup-ssl.sh"
grep -q 'cert_matches_domain "$domain" "$CERT_PATH"' "$S/setup-ssl.sh" && ok "provided certificates: copied only where they cover the host" || fail "provided certificates"

echo
echo "passed: $PASS  failed: $FAIL  skipped: $SKIP"
[ "$FAIL" -eq 0 ]
