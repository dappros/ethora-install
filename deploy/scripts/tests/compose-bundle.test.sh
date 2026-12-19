#!/bin/bash
# Tests for the compose bundle (deploy/compose). Pure bash; the parts that
# need Docker (BusyBox parity of the renderer, `docker compose config`, the
# Caddyfile) are skipped when it is not available.
#   run: bash deploy/scripts/tests/compose-bundle.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY="$(cd "$HERE/../.." && pwd)"
BUNDLE="$DEPLOY/compose"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
skip() { SKIP=$((SKIP+1)); echo "  skip $1"; }
envval() { sed -n "s/^$1=//p" "$2" | head -n 1 | sed "s/^'\(.*\)'$/\1/"; }
have_docker() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }
XMPP_IMAGE="$(sed -n 's/^ETHORA_XMPP_IMAGE=//p' "$BUNDLE/.env.example")"

echo "# bundle is in sync with the installer"
for t in backend.env.template frontend.env.template ai-service.env.template docs-parse.env.template widget.env.template \
         push.env.template mcp.env.template uptime.env.template uptime-config.yml.template livekit.yaml.template coturn.conf.template; do
  cmp -s "$BUNDLE/templates/$t" "$DEPLOY/templates/$t" && ok "templates/$t identical to deploy/templates" \
    || fail "templates/$t differs from deploy/templates/$t" "cp deploy/templates/$t deploy/compose/templates/"
done
for fn in norm_host valid_host valid_email valid_key; do
  a="$(grep -E "^$fn\(\)" "$DEPLOY/scripts/setup.sh")"; b="$(grep -E "^$fn\(\)" "$BUNDLE/configure.sh")"
  [ -n "$a" ] && [ "$a" = "$b" ] && ok "configure.sh $fn() identical to setup.sh" || fail "configure.sh $fn() differs from setup.sh"
done
# templates/ are verbatim copies of the installer's, checked above.
grep -rn --exclude-dir=templates $'\xe2\x80\x94' "$BUNDLE" >/dev/null && fail "em dash in the bundle" "$(grep -rln --exclude-dir=templates $'\xe2\x80\x94' "$BUNDLE")" || ok "no em dashes in the bundle"
# Heap cap and memory limit on every Node service, the installer's numbers
# (setup-node-services.sh node_caps, DPP-881): heap/limit in MB.
for pair in api:768/1024 jobs:384/512 ai-service:384/512 docs-parse:384/512 push:192/256 push-worker:192/256 mcp:384/512; do
  svc="${pair%%:*}"; heap="${pair#*:}"; heap="${heap%/*}"; lim="${pair##*/}"
  block="$(awk -v s="  $svc:" '$0==s{f=1;next} f&&/^  [a-z-]+:$/{exit} f' "$BUNDLE/docker-compose.yml")"
  echo "$block" | grep -q "^      NODE_OPTIONS: --max-old-space-size=$heap\$" || fail "$svc: heap cap is not $heap MB"
  echo "$block" | grep -q "^    mem_limit: ${lim}m\$" || fail "$svc: mem_limit is not ${lim}m"
done; ok "every Node service carries the installer's heap cap and memory limit"

echo "# platforms/coolify"
CT="$BUNDLE/platforms/coolify/ethora-core.yaml"
"$BUNDLE/platforms/coolify/build-template.sh" --check >/dev/null 2>"$T/tpl.err" && ok "coolify template regenerates identically" || fail "coolify template out of date" "run deploy/compose/platforms/coolify/build-template.sh"
grep -q $'\xe2\x80\x94' "$CT" && fail "em dash in the coolify template" || ok "no em dashes in the coolify template"
for f in scripts/api-entrypoint.sh scripts/init.sh scripts/verify.js scripts/render-config.sh scripts/mongo-init.sh scripts/xmpp-start.sh scripts/frontend-start.sh \
         scripts/migrate-ejabberd-mysql-to-postgres.sh templates/backend.env.template templates/frontend.env.template; do
  grep -q "source: ./$f$" "$CT" || fail "coolify template carries $f"
done; ok "coolify template carries every script and template inline"
grep -q "^# port: 8080" "$CT" && grep -q "^# slogan:" "$CT" && ok "coolify template header" || fail "coolify template header"
grep -qE '^  caddy:' "$CT" && fail "coolify template must not include caddy" || ok "coolify template has no bundled proxy"
if command -v python3 >/dev/null 2>&1 && python3 -c "import yaml" 2>/dev/null; then
  python3 - "$CT" >"$T/tpl.out" 2>&1 <<'PY' && ok "coolify template parses: $(cat "$T/tpl.out")" || fail "coolify template does not parse" "$(cat "$T/tpl.out")"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
svcs = d["services"]
assert set(svcs) == {"config","mongo","mongo-init","postgres","mysql","postgres-migrate","redis","minio","xmpp","api","jobs","init","frontend"}, sorted(svcs)
files = {(v["source"], len(v["content"])) for s in svcs.values() for v in s.get("volumes", []) if isinstance(v, dict) and "content" in v}
assert len(files) == 10, files
assert all(n > 0 for _, n in files)
print(f"{len(svcs)} services, {len(files)} inline files, {sum(n for _, n in files)} bytes of content")
PY
else skip "coolify template parses (python3 + pyyaml not available)"; fi

echo "# platforms/dokploy"
DT="$BUNDLE/platforms/dokploy"
"$DT/build-template.sh" --check >/dev/null 2>"$T/dtpl.err" && ok "dokploy blueprint regenerates identically" || fail "dokploy blueprint out of date" "run deploy/compose/platforms/dokploy/build-template.sh"
for f in scripts/api-entrypoint.sh scripts/init.sh scripts/verify.js scripts/render-config.sh scripts/mongo-init.sh scripts/xmpp-start.sh scripts/frontend-start.sh \
         scripts/ai-start.sh scripts/ai-pg-schema.js scripts/module-start.sh \
         scripts/migrate-ejabberd-mysql-to-postgres.sh \
         templates/backend.env.template templates/frontend.env.template \
         templates/ai-service.env.template templates/docs-parse.env.template templates/widget.env.template \
         templates/push.env.template templates/mcp.env.template templates/uptime.env.template templates/uptime-config.yml.template; do
  grep -q "^filePath = \"/$f\"$" "$DT/template.toml" || fail "dokploy blueprint carries $f"
done; ok "dokploy blueprint carries every script and template as a mount"
DC="$DT/docker-compose.yml"
grep -qE '^  caddy:' "$DC" && fail "dokploy compose must not include caddy" || ok "dokploy compose has no bundled proxy"
grep -qE '^\s+(ports|container_name|networks):' "$DC" && fail "dokploy compose has ports/container_name/networks (the templates repository rejects them)" || ok "dokploy compose has no ports, container_name or networks"
grep -qE '\./(scripts|templates):' "$DC" && fail "dokploy compose still mounts ./scripts or ./templates" || ok "dokploy compose mounts ../files/scripts and ../files/templates"
grep -qE '^name:' "$DC" && fail "dokploy compose sets a project name" || ok "dokploy compose leaves the project name to Dokploy"
python3 -c 'import json,sys,os; d=json.load(open(sys.argv[1])); assert d["id"]=="ethora-core" and all(k in d for k in ("name","version","description","links","logo","tags")); assert os.path.exists(os.path.join(os.path.dirname(sys.argv[1]), d["logo"]))' "$DT/meta.json" 2>"$T/meta.err" && ok "dokploy meta.json complete, logo present" || fail "dokploy meta.json" "$(cat "$T/meta.err")"
if command -v python3 >/dev/null 2>&1 && python3 -c "import tomllib" 2>/dev/null; then
  python3 - "$DT/template.toml" "$BUNDLE" >"$T/dtpl.out" 2>&1 <<'PY' && ok "dokploy template.toml parses: $(cat "$T/dtpl.out")" || fail "dokploy template.toml" "$(cat "$T/dtpl.out")"
import sys, tomllib, re
d = tomllib.load(open(sys.argv[1], "rb")); bundle = sys.argv[2]
c = d["config"]
doms = {(x["serviceName"], x["port"], x["host"], x.get("path", "/")) for x in c["domains"]}
assert doms == {("api", 8080, "api.${root_domain}", "/"), ("frontend", 8080, "app.${root_domain}", "/"),
                ("xmpp", 5280, "xmpp.${root_domain}", "/ws"),
                ("xmpp", 5280, "xmpp.${root_domain}", "/bosh"), ("minio", 9000, "files.${root_domain}", "/"),
                ("api", 8080, "secure-files.${root_domain}", "/"), ("api", 8080, "app.${root_domain}", "/community")}, doms
assert d["variables"]["root_domain"] == "${domain}"
for m in c["mounts"]:
    assert m["content"] == open(bundle + m["filePath"]).read(), m["filePath"]
env = dict(l.split("=", 1) for l in c["env"])
example = [l.split("=", 1)[0] for l in open(bundle + "/.env.example") if re.match(r"^[A-Z0-9_]+=", l)]
skipped = {"API_DOMAIN", "WEB_DOMAIN", "XMPP_DOMAIN", "FILES_DOMAIN", "SECURE_FILES_DOMAIN", "WIDGET_DOMAIN", "PLAYGROUND_DOMAIN", "MCP_DOMAIN", "UPTIME_DOMAIN", "TURN_DOMAIN", "LIVEKIT_DOMAIN", "COMMUNITY_HOSTS", "ACME_EMAIL", "CADDY_GLOBAL_OPTIONS", "HTTP_PORT", "HTTPS_PORT",
           "PUBLIC_URL", "ETHORA_COMPOSE_INIT_IMAGE",  # hosts routed by Traefik; the dev form renders with the xmpp image
           "ETHORA_TAG", "ETHORA_UPDATER_IMAGE", "ETHORA_UPDATER", "UPDATER_SECRET", "ETHORA_HOST_ROOT", "ETHORA_BUNDLE_DIR", "ETHORA_DOCKER_CONFIG",  # the updater needs a bundle checkout
           "ETHORA_LICENSE_SOURCE"}  # AWS Marketplace activation runs in configure.sh, on EC2
assert [k for k in example if k not in skipped] == list(env), list(env)
assert env["COMPOSE_PROFILES"] == "" and env["ROOT_DOMAIN"] == "${root_domain}"
secrets = [k for k in env if k.endswith(("_SECRET", "_PASSWORD", "_KEY")) and k not in ("ETHORA_LICENSE_KEY", "AI_API_KEY", "PLAYGROUND_APP_SECRET", "APPLE_SIGNIN_PRIVATE_KEY", "MYSQL_ROOT_PASSWORD")] + ["MINIO_ROOT_USER"]
assert env["MYSQL_ROOT_PASSWORD"] == "", env["MYSQL_ROOT_PASSWORD"]  # releases before PostgreSQL only; never generated
for k in secrets:
    v = re.fullmatch(r"(ethora)?\$\{([a-z0-9_]+)\}", env[k]); assert v and "${password:" in d["variables"][v.group(2)], (k, env[k])
print(f"{len(c['domains'])} domains, {len(c['mounts'])} mounts, {len(env)} env keys, {len(secrets)} generated secrets")
PY
else skip "dokploy template.toml parses (python3 3.11+ with tomllib not available)"; fi

echo "# configure.sh"
B="$T/bundle"; cp -r "$BUNDLE" "$B"; rm -f "$B/.env"
# The registry login and image access check talk to Docker and the licence
# server; off here, exercised with stubs under "configure.sh: registry".
cfg() { ETHORA_SETUP_REGISTRY_CHECK=false "$B/configure.sh" "$@" >"$T/out" 2>"$T/err"; }
cfg --domain Chat.Example.com --admin-email ops@example.com --yes
E="$B/.env"
[ -f "$E" ] && ok "wrote .env" || fail "wrote .env" "$(cat "$T/err")"
[ "$(envval ROOT_DOMAIN "$E")" = "chat.example.com" ] && ok "root domain normalised" || fail "root domain" "$(envval ROOT_DOMAIN "$E")"
[ -z "$(envval API_DOMAIN "$E")" ] && ok "hosts left to derive from ROOT_DOMAIN" || fail "hosts derived" "$(envval API_DOMAIN "$E")"
[ -z "$(envval SECURE_FILES_DOMAIN "$E")" ] && ok "secure files host left to derive" || fail "secure files derived" "$(envval SECURE_FILES_DOMAIN "$E")"
[ "$(stat -c %a "$E")" = "600" ] && ok ".env mode 600" || fail ".env mode" "$(stat -c %a "$E")"
missing=""
for k in ADMIN_PASSWORD JWT_SECRET REFRESH_SECRET XMPP_SECRET XMPP_JWT_SECRET XMPP_ADMIN_PASSWORD INTERNAL_REQUESTS_SECRET \
         POSTGRES_PASSWORD MINIO_ROOT_USER MINIO_ROOT_PASSWORD; do
  v="$(envval "$k" "$E")"; [ ${#v} -ge 12 ] || missing="$missing $k"
done
[ -z "$missing" ] && ok "every secret generated" || fail "secrets not generated:$missing"
[ -z "$(envval MYSQL_ROOT_PASSWORD "$E")" ] && ok "no MySQL password generated (the key is listed, empty, for installs from before PostgreSQL)" || fail "MYSQL_ROOT_PASSWORD generated (releases before PostgreSQL only)"
[ "$(envval JWT_SECRET "$E" | tr -d "\n" | wc -c)" -ge 64 ] && ok "signing keys are 64 chars" || fail "JWT_SECRET length"
pw="$(envval ADMIN_PASSWORD "$E")"; grep -q "$pw" "$T/out" && ok "generated admin password printed" || fail "admin password printed"
[ "$(envval COMPOSE_PROFILES "$E")" = "caddy,updater" ] && ok "caddy profile on" || fail "caddy profile"
keys_example="$(grep -oE '^[A-Z0-9_]+=' "$BUNDLE/.env.example" | sort)"; keys_env="$(grep -oE '^[A-Z0-9_]+=' "$E" | sort)"
[ "$keys_example" = "$keys_env" ] && ok "same keys as .env.example" || fail "keys differ from .env.example" "$(diff <(echo "$keys_example") <(echo "$keys_env") | head -5)"

cp "$E" "$T/first.env"; echo "POSTMARK_ENABLED=true" >> "$E"; echo "MYSQL_ROOT_PASSWORD=oldmysqlpw" >> "$E"
cfg --display-name "Acme Chat" --yes
for k in JWT_SECRET POSTGRES_PASSWORD MINIO_ROOT_PASSWORD ADMIN_PASSWORD; do
  [ "$(envval "$k" "$E")" = "$(envval "$k" "$T/first.env")" ] || { fail "re-run kept $k"; continue; }
done; ok "re-run keeps secrets and the admin password"
[ "$(envval BASE_APP_DISPLAY_NAME "$E")" = "Acme Chat" ] && grep -q "^BASE_APP_DISPLAY_NAME='Acme Chat'$" "$E" && ok "answer applied, quoted" || fail "display name" "$(grep DISPLAY "$E")"
[ "$(envval POSTMARK_ENABLED "$E")" = "true" ] && ok "operator-added variable kept" || fail "added variable kept"
[ "$(envval MYSQL_ROOT_PASSWORD "$E")" = "oldmysqlpw" ] && ok "MySQL password of an older .env kept for the one-time copy" || fail "old MYSQL_ROOT_PASSWORD kept"
[ "$(envval ROOT_DOMAIN "$E")" = "chat.example.com" ] && ok "unanswered domain kept" || fail "domain kept"
cfg --api api-x.example.com --no-caddy --yes
[ "$(envval API_DOMAIN "$E")" = "api-x.example.com" ] && ok "explicit host override" || fail "host override"
[ "$(envval COMPOSE_PROFILES "$E")" = "updater" ] && ok "--no-caddy drops the caddy profile" || fail "--no-caddy"
cfg --force --domain chat.example.com --admin-email ops@example.com --yes
[ "$(envval JWT_SECRET "$E")" != "$(envval JWT_SECRET "$T/first.env")" ] && ok "--force regenerates secrets" || fail "--force"
rm -f "$E"
cfg --domain localhost --admin-email a@b.co --yes && fail "localhost refused" || ok "localhost refused"
cfg --domain 'not a domain' --admin-email a@b.co --yes && fail "invalid domain refused" || ok "invalid domain refused"
cfg --domain chat.example.com --admin-email nope --yes && fail "invalid email refused" || ok "invalid email refused"
cfg --domain chat.example.com --admin-email a@b.co --admin-password "it's" --yes && fail "single quote refused" || ok "single quote refused"
cfg --domain chat.example.com --admin-email a@b.co --license-key bogus --yes && fail "bad licence key refused" || ok "bad licence key refused"
cfg --domain chat.example.com --admin-email a@b.co --dry-run --yes; [ ! -f "$E" ] && ok "--dry-run writes nothing" || fail "--dry-run wrote"
echo "# configure.sh: community"
cfg --domain chat.example.com --admin-email ops@example.com --yes
[ "$(envval COMMUNITY_ENABLED "$E")" = "false" ] && [ -z "$(envval COMMUNITY_HOSTS "$E")" ] && ok "community off, no hosts by default" || fail "community default" "$(grep '^COMMUNITY' "$E")"
cfg --community --community-hosts 'Forum.Example.com,https://forum.example.com/,community.example.org' --yes
[ "$(envval COMMUNITY_ENABLED "$E")" = "true" ] && [ "$(envval COMMUNITY_HOSTS "$E")" = "forum.example.com,community.example.org" ] \
  && ok "--community and --community-hosts (normalised, deduplicated)" || fail "--community" "$(grep '^COMMUNITY' "$E")"
grep -q 'community pages need a licence key' "$T/err" && grep -q 'Community:       on, custom hosts forum.example.com,community.example.org' "$T/out" \
  && ok "report and the licence warning" || fail "community report" "$(grep -i community "$T/out" "$T/err")"
cfg --display-name Acme --yes
[ "$(envval COMMUNITY_ENABLED "$E")" = "true" ] && [ "$(envval COMMUNITY_HOSTS "$E")" = "forum.example.com,community.example.org" ] && ok "re-run keeps them" || fail "community kept" "$(grep '^COMMUNITY' "$E")"
cfg --no-community --community-hosts none --yes
[ "$(envval COMMUNITY_ENABLED "$E")" = "false" ] && [ -z "$(envval COMMUNITY_HOSTS "$E")" ] && ok "--no-community, --community-hosts none clears" || fail "community off" "$(grep '^COMMUNITY' "$E")"
cfg --community-hosts 'not a host' --yes && fail "invalid community host refused" || ok "invalid community host refused"
cfg --community-hosts app.chat.example.com --yes && fail "own host as community host refused" || ok "own host as community host refused"
rm -f "$E"

echo "# configure.sh: modules"
cfg --domain chat.example.com --admin-email ops@example.com --modules ai --ai-api-key sk-test --yes
[ "$(envval COMPOSE_PROFILES "$E")" = "caddy,ai,updater" ] && ok "--modules ai adds the profile" || fail "--modules ai" "$(envval COMPOSE_PROFILES "$E")"
[ "$(envval AI_API_KEY "$E")" = "sk-test" ] && [ "$(envval AI_API_URL "$E")" = "https://api.openai.com/v1" ] && ok "AI provider key and default URL written" || fail "AI_API_*" "$(grep '^AI_API' "$E")"
grep -qE '^WIDGET_SCRIPT_VERSION=[0-9]{4}$' "$E" && ok "widget script version generated (YYMM)" || fail "WIDGET_SCRIPT_VERSION" "$(grep WIDGET_SCRIPT "$E")"
for k in AI_SERVICE_SECRET DOCS_PARSE_SECRET AI_POSTGRES_PASSWORD; do v="$(envval "$k" "$E")"; [ ${#v} -ge 32 ] || fail "$k generated"; done; ok "ai module secrets generated"
grep -q 'needs a licence key' "$T/err" && grep -q 'docker compose pull' "$T/out" && ok "warns about the missing licence key, says to pull first" || fail "ai module warnings" "$(cat "$T/err")"
cp "$E" "$T/ai.env"
cfg --display-name "Acme" --yes
[ "$(envval COMPOSE_PROFILES "$E")" = "caddy,ai,updater" ] && [ "$(envval WIDGET_SCRIPT_VERSION "$E")" = "$(envval WIDGET_SCRIPT_VERSION "$T/ai.env")" ] && [ "$(envval AI_API_KEY "$E")" = "sk-test" ] \
  && ok "re-run keeps the modules, the widget version and the provider key" || fail "re-run with modules" "$(grep -E '^(COMPOSE_PROFILES|WIDGET_SCRIPT_VERSION|AI_API_KEY)=' "$E")"
cfg --modules none --no-caddy --yes
[ "$(envval COMPOSE_PROFILES "$E")" = "updater" ] && ok "--modules none --no-caddy leaves only the updater" || fail "--modules none" "$(envval COMPOSE_PROFILES "$E")"
cfg --modules ai --yes
[ "$(envval COMPOSE_PROFILES "$E")" = "ai,updater" ] && ok "modules without caddy" || fail "modules without caddy" "$(envval COMPOSE_PROFILES "$E")"
cfg --modules nope --yes && fail "unknown module refused" || ok "unknown module refused"
cfg --modules ai,push,playground,mcp,uptime --caddy --yes
[ "$(envval COMPOSE_PROFILES "$E")" = "caddy,ai,push,playground,mcp,uptime,updater" ] && ok "every module as a profile, --caddy turns the proxy back on" || fail "all modules" "$(envval COMPOSE_PROFILES "$E")"
for k in B2B_PUSH_SECRET UPTIME_POSTGRES_PASSWORD UPTIME_AUTH_PASSWORD; do v="$(envval "$k" "$E")"; [ ${#v} -ge 24 ] || fail "$k generated"; done; ok "push and uptime secrets generated"
grep -q 'uptime: https://uptime.chat.example.com' "$T/out" && grep -q 'mcp: https://mcp.chat.example.com/mcp' "$T/out" && ok "report names the module hosts" || fail "module hosts in the report" "$(grep -E 'uptime|mcp' "$T/out")"
cfg --widget chat-widget.example.com --modules ai --yes
[ "$(envval WIDGET_DOMAIN "$E")" = "chat-widget.example.com" ] && ok "explicit widget host" || fail "widget host" "$(envval WIDGET_DOMAIN "$E")"
rm -f "$E"
cfg --public-url https://chat.example.com --admin-email a@b.co --modules mcp --yes && fail "mcp on one origin refused" || ok "playground/mcp/uptime refused on a one-origin install"
cfg --public-url https://chat.example.com --admin-email a@b.co --modules ai,push --yes && ok "ai and push allowed on one origin" || fail "ai,push on one origin" "$(cat "$T/err")"
rm -f "$E"
cfg --public-url https://chat.example.com --admin-email a@b.co --modules calls --yes && fail "calls on one origin refused" || { grep -q 'calls module needs a host of its own' "$T/err" && ok "calls refused on a one-origin install (needs a host of its own)" || fail "calls on one origin message" "$(cat "$T/err")"; }
cfg --domain chat.example.com --admin-email ops@example.com --modules calls --yes
[ "$(envval COMPOSE_PROFILES "$E")" = "caddy,calls,updater" ] && ok "--modules calls adds the profile" || fail "--modules calls" "$(envval COMPOSE_PROFILES "$E")"
grep -qE '^LIVEKIT_API_KEY=API[A-Za-z0-9]{16}$' "$E" && ok "LiveKit API key generated (API + 16)" || fail "LIVEKIT_API_KEY" "$(grep '^LIVEKIT_API_KEY' "$E")"
for k in LIVEKIT_API_SECRET TURN_SECRET; do v="$(envval "$k" "$E")"; [ ${#v} -ge 48 ] || fail "$k generated"; done; ok "LiveKit secret and TURN secret generated"
grep -q 'calls: wss://livekit.chat.example.com and turn.chat.example.com:3478' "$T/out" && grep -q '3478 udp+tcp, 49160-49200/udp, 7881/tcp, 50000-50100/udp' "$T/out" && ok "report names the calls hosts and the ports to open" || fail "calls in the report" "$(grep calls "$T/out")"
cp "$E" "$T/calls.env"; cfg --display-name Acme --yes
[ "$(envval TURN_SECRET "$E")" = "$(envval TURN_SECRET "$T/calls.env")" ] && [ "$(envval LIVEKIT_API_KEY "$E")" = "$(envval LIVEKIT_API_KEY "$T/calls.env")" ] && [ "$(envval COMPOSE_PROFILES "$E")" = "caddy,calls,updater" ] \
  && ok "re-run keeps the calls module and its secrets" || fail "calls re-run"
cfg --modules ai,calls --yes
[ "$(envval COMPOSE_PROFILES "$E")" = "caddy,ai,calls,updater" ] && ok "calls alongside another module" || fail "ai,calls" "$(envval COMPOSE_PROFILES "$E")"
rm -f "$E"

echo "# configure.sh: registry"
SB="$T/stub"; mkdir -p "$SB"; SL="$T/stub.log"
cat > "$SB/docker" <<'STUB'
#!/bin/sh
echo "docker $*" >> "$STUB_LOG"
case "$1" in
  info) exit "${STUB_INFO:-0}" ;;
  login) cat > "$STUB_LOG.pw"; exit 0 ;;
  compose) printf '%s\n' docker.io/dappros/ethora-api:2610 docker.io/dappros/ethora-push:2610 docker.io/dappros/ethora-mcp:2610 docker.io/dappros/ethora-push:2610 ;;
  manifest) case "$3" in *ethora-push*) [ -z "${STUB_DENY:-}" ] || { echo "denied: requested access to the resource is denied" >&2; exit 1; } ;; esac ;;
esac
exit 0
STUB
cat > "$SB/curl" <<'STUB'
#!/bin/sh
echo "curl $*" >> "$STUB_LOG"
printf '%s' "$STUB_CURL_BODY"
STUB
chmod +x "$SB/docker" "$SB/curl"
rcf() { # rcf [VAR=value ...] [configure.sh flags ...]
  local vars=()
  while [ $# -gt 0 ] && [[ "$1" =~ ^[A-Z_]+= ]]; do vars+=("$1"); shift; done
  rm -f "$SL" "$SL.pw"
  env STUB_LOG="$SL" PATH="$SB:$PATH" ${vars[@]+"${vars[@]}"} "$B/configure.sh" --domain chat.example.com --admin-email ops@example.com --yes "$@" >"$T/out" 2>"$T/err"
}
REGBODY='{"ok":true,"registry":{"username":"dappros","token":"dckr_oat_t1"}}'
rcf STUB_CURL_BODY="$REGBODY" --modules push,mcp --license-key ETHORA1.abc.def \
  && grep -q '^curl .*https://license.ethora.com/v1/registry' "$SL" && grep -q '"key":"ETHORA1.abc.def"' "$SL" \
  && grep -q '^docker login -u dappros --password-stdin docker.io' "$SL" && [ "$(cat "$SL.pw")" = "dckr_oat_t1" ] \
  && ok "licence key: fetches the registry credential and logs in (token on stdin)" || fail "registry login from the licence" "$(cat "$SL" "$T/err")"
[ "$(grep -c '^docker manifest inspect' "$SL")" = 2 ] && ! grep -q 'manifest inspect .*ethora-api' "$SL" \
  && ok "access check covers each module image once, not the public core images" || fail "access check images" "$(grep manifest "$SL")"
grep -q 'dckr_oat_t1' "$T/out" "$T/err" "$B/.env" && fail "registry token never printed or written to .env" || ok "registry token never printed or written to .env"
rcf STUB_CURL_BODY="$REGBODY" STUB_DENY=1 --license-key ETHORA1.abc.def; rc=$?
[ "$rc" = 3 ] && grep -q 'NO ACCESS: docker.io/dappros/ethora-push:2610' "$T/err" && grep -q 'ask Ethora support' "$T/err" \
  && ok "image without access: named, exit 3, .env still written" || fail "denied image" "rc=$rc $(cat "$T/err")"
rcf STUB_CURL_BODY='{"ok":false,"error":"licence key expired; ask for a new one"}' --license-key ETHORA1.abc.def
grep -q 'licence server: licence key expired' "$T/err" && ! grep -q '^docker login' "$SL" && ok "licence server refusal shown, no login attempted" || fail "licence refusal" "$(cat "$T/err")"
rcf STUB_CURL_BODY="$REGBODY" STUB_DENY=1 --registry-user someone --registry-token pat_x; rc=$?
grep -q '^docker login -u someone' "$SL" && [ "$(cat "$SL.pw")" = pat_x ] && ! grep -q '^curl' "$SL" && [ "$rc" = 3 ] \
  && ok "--registry-user/--registry-token log in instead of the licence's credential" || fail "explicit registry login" "rc=$rc $(cat "$SL")"
rcf STUB_INFO=1 --license-key ETHORA1.abc.def; rc=$?
[ "$rc" = 3 ] && grep -q 'cannot reach the Docker daemon' "$T/err" && ok "docker daemon out of reach: same-user hint, exit 3" || fail "daemon unreachable" "rc=$rc $(cat "$T/err")"
rcf --modules none; rc=$?
[ "$rc" = 0 ] && [ ! -s "$SL" ] && ok "no modules: no registry step" || fail "no modules" "rc=$rc $(cat "$SL" 2>/dev/null)"
rcf --modules push --no-registry-check; rc=$?
[ "$rc" = 0 ] && [ ! -s "$SL" ] && ok "--no-registry-check skips it" || fail "--no-registry-check" "rc=$rc"
rcf STUB_CURL_BODY="$REGBODY" --modules calls --license-key ETHORA1.abc.def; rc=$?
[ "$rc" = 0 ] && ! grep -q '^docker login\|^curl\|^docker manifest' "$SL" && ok "calls alone: public images, no registry login or check" || fail "calls alone, registry" "rc=$rc $(cat "$SL" 2>/dev/null)"
rcf --registry-token x --modules push && fail "--registry-token without --registry-user refused" || ok "--registry-token without --registry-user refused"
rm -f "$E"

echo "# render-config.sh"
TPL=""
if [ -f "$DEPLOY/../ejabberd-docker/docker/ejabberd-prod.yml" ]; then
  mkdir -p "$T/dist"; cp "$DEPLOY/../ejabberd-docker/docker/ejabberd-prod.yml" "$DEPLOY/../ejabberd-docker/docker/pg.sql" "$T/dist/"; TPL=submodule
elif have_docker && { docker image inspect "$XMPP_IMAGE" >/dev/null 2>&1 || docker pull -q "$XMPP_IMAGE" >/dev/null 2>&1; }; then
  cid="$(docker create "$XMPP_IMAGE")"; mkdir -p "$T/dist"
  docker cp "$cid:/ethora-dist/ejabberd-prod.yml" "$T/dist/" >/dev/null && docker cp "$cid:/ethora-dist/pg.sql" "$T/dist/" >/dev/null && TPL=image
  docker rm -f "$cid" >/dev/null
fi
if [ -z "$TPL" ]; then
  skip "render tests (no ejabberd-docker checkout and no Docker to read $XMPP_IMAGE)"
else
  # Passwords with the characters sed and dotenv care about. The installer's
  # own seds only survive base64-style secrets, so the comparison with it
  # below uses those everywhere except POSTGRES_PASSWORD (checked apart).
  renv=(ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com 'ADMIN_PASSWORD=p&w|d\1' JWT_SECRET=jwt REFRESH_SECRET=ref
        XMPP_SECRET='x+s/ec=' XMPP_JWT_SECRET='jwt+/=secret' XMPP_ADMIN_PASSWORD=xadm 'POSTGRES_PASSWORD=my|sq&l\1/x' MYSQL_ROOT_PASSWORD=oldmysqlpw
        MINIO_ROOT_USER=mu MINIO_ROOT_PASSWORD=mp INTERNAL_REQUESTS_SECRET=irs 'BASE_APP_DISPLAY_NAME=Acme Chat'
  AI_SERVICE_SECRET=aisvc DOCS_PARSE_SECRET=dparse AI_POSTGRES_PASSWORD=aipg WIDGET_SCRIPT_VERSION=2610
  B2B_PUSH_SECRET=b2b UPTIME_POSTGRES_PASSWORD=uppgs UPTIME_AUTH_PASSWORD=upauths
  CRYPTOPAIR_SECRET=testpassphrase SECRET_FOR_DB_ENCRYPTION=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb SECRET_FOR_FILES_ENCRYPTION=cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc:dddddddddddddddddddddddddddddddd
)
  R="$T/r"; mkdir -p "$R"
  # rcfg <out dir> [VAR=value ...]: run the renderer on the host (GNU tools).
  rcfg() {
    local o="$1"; shift
    env -i PATH="$PATH" TMPDIR="$T" TEMPLATES_DIR="$BUNDLE/templates" XMPP_DIST_DIR="$T/dist" \
      CADDYFILE_TEMPLATE="$BUNDLE/Caddyfile" CONFIG_OUT_DIR="$o/config" POSTGRES_INITDB_DIR="$o/initdb" \
      SECRETS_DIR="$o/secrets" "$@" sh "$BUNDLE/scripts/render-config.sh"
  }
  rcfg "$R" "${renv[@]}" >"$T/out" 2>"$T/err" && ok "renders (template from $TPL)" || fail "render" "$(cat "$T/err")"
  be="$R/config/api/backend.env"; fe="$R/config/frontend/frontend.env"
  ! grep -nE '\{\{|_PLACEHOLDER' "$be" "$fe" >/dev/null && ok "no unrendered placeholders" \
    || fail "unrendered placeholders" "$(grep -nE '\{\{|_PLACEHOLDER' "$be" "$fe" | head -3)"
  ! grep -qiE 'centrifug' "$be" "$fe" && [ ! -e "$R/config/centrifugo" ] && ok "nothing rendered for Centrifugo" \
    || fail "nothing rendered for Centrifugo" "$(grep -iE 'centrifug' "$be" "$fe" | head -3)"
  missing=""
  for k in $(grep -oE '^[A-Z0-9_]+=' "$DEPLOY/templates/backend.env.template" | tr -d =; grep -oE '^[A-Z0-9_]+_PLACEHOLDER' "$DEPLOY/templates/backend.env.template" | sed 's/_PLACEHOLDER$//'); do
    grep -q "^$k=" "$be" || missing="$missing $k"
  done
  [ -z "$missing" ] && ok "backend.env carries every variable of backend.env.template" || fail "backend.env misses:$missing"
  missing=""
  for k in $(grep -oE '^[A-Z0-9_]+=' "$DEPLOY/templates/frontend.env.template" | tr -d =; grep -oE '^[A-Z0-9_]+_PLACEHOLDER' "$DEPLOY/templates/frontend.env.template" | sed 's/_PLACEHOLDER$//'); do
    grep -q "^$k=" "$fe" || missing="$missing $k"
  done
  [ -z "$missing" ] && ok "frontend.env carries every variable of frontend.env.template" || fail "frontend.env misses:$missing"
  for kv in 'MONGO_URI=mongodb://mongo:27017/ethora_prod?directConnection=true' REDIS_HOST=redis MINIO_HOST=minio MAM_PG_HOST=postgres MAM_PG_PORT=5432 MAM_PG_USER=ejabberd MAM_PG_DATABASE=ejabberd \
            'XMPP_PATH=http://xmpp:5280/api' 'XMPP_SERVICE=wss://xmpp.chat.example.com/ws' \
            'MINIO_URL=https://files.chat.example.com' 'MINIO_SECURE_URL=https://secure-files.chat.example.com' 'AUTH_COOKIE_DOMAIN=.chat.example.com' \
            ENABLE_SWAGGER=true BASE_APP_DOMAIN_NAME=app 'PLATFORM_ACCOUNT_PASSWORD="p&w|d\1"' \
            'ETHORA_LICENSED_HOSTS=api.chat.example.com,app.chat.example.com,xmpp.chat.example.com,files.chat.example.com'; do
    grep -qxF "$kv" "$be" && ok "backend.env: $kv" || fail "backend.env: $kv" "$(grep "^${kv%%=*}=" "$be")"
  done
  for kv in 'VITE_API=https://api.chat.example.com/v1' 'VITE_APP_XMPP_SERVICE=wss://xmpp.chat.example.com/ws' \
            'VITE_PLATFORM_NAME=Acme Chat' VITE_DOMAIN_NAME=app; do
    grep -qxF "$kv" "$fe" && ok "frontend.env: $kv" || fail "frontend.env: $kv"
  done
  [ "$(cat "$R/config/xmpp/jwt.key")" = '{"kty":"oct","k":"'"$(printf '%s' 'jwt+/=secret' | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '=')"'"}' ] && ok "jwt.key" || fail "jwt.key" "$(cat "$R/config/xmpp/jwt.key")"
  cmp -s "$R/initdb/01-ejabberd.sql" "$T/dist/pg.sql" && ok "ejabberd schema staged for postgres" || fail "schema staged"
  grep -qxF 'sql_type: pgsql' "$R/config/xmpp/ejabberd.yml" && grep -qxF 'sql_server: "postgres"' "$R/config/xmpp/ejabberd.yml" && grep -qxF 'sql_port: 5432' "$R/config/xmpp/ejabberd.yml" \
    && grep -qxF 'sql_username: "ejabberd"' "$R/config/xmpp/ejabberd.yml" && grep -qxF 'sql_password: "my|sq&l\\1/x"' "$R/config/xmpp/ejabberd.yml" \
    && ok "ejabberd.yml: PostgreSQL settings" || fail "ejabberd.yml sql_*" "$(grep -E '^sql_' "$R/config/xmpp/ejabberd.yml")"
  [ "$(stat -c %a "$R/config/api/backend.env")" = "600" ] && [ "$(stat -c %a "$R/config/api")" = "700" ] && ok "rendered secrets are 600 in 700 dirs" || fail "rendered modes"
  for f in postgres/password mysql/root-password minio/root-user minio/root-password xmpp/admin-password; do
    [ -f "$R/config/$f" ] && [ "$(stat -c %a "$R/config/$f")" = "600" ] || fail "config/$f rendered 600"
  done
  [ "$(cat "$R/config/postgres/password")" = 'my|sq&l\1/x' ] && [ "$(cat "$R/config/mysql/root-password")" = oldmysqlpw ] && [ "$(cat "$R/config/minio/root-user")" = mu ] \
    && ok "database credentials rendered for the *_FILE variables" || fail "database credential files"
  n="$(ls "$R/config/scripts" | wc -l)"; [ "$n" = "$(ls "$BUNDLE"/scripts/*.sh "$BUNDLE"/scripts/*.js | wc -l)" ] \
    && ok "scripts published into the config volume ($n)" || fail "scripts published" "$n"
  grep -q '^api.chat.example.com {$' "$R/config/caddy/Caddyfile" && grep -q '^	import files$' "$R/config/caddy/Caddyfile" \
    && grep -q '^secure-files.chat.example.com {$' "$R/config/caddy/Caddyfile" && grep -q '^	import secure_files$' "$R/config/caddy/Caddyfile" \
    && ! grep -q '{\$' <(grep -v '^[[:space:]]*#' "$R/config/caddy/Caddyfile") && ok "Caddyfile rendered for five hosts" || fail "Caddyfile (five hosts)"
  grep -qxF 'ETHORA_PUBLIC_XMPP_WS_URL=wss://xmpp.chat.example.com/ws' "$be" && grep -qxF 'ETHORA_PUBLIC_FILES_URL=https://files.chat.example.com' "$be" \
    && grep -qxF 'ETHORA_PUBLIC_SECURE_FILES_URL=https://secure-files.chat.example.com' "$be" \
    && ok "backend.env names the public entry points" || fail "ETHORA_PUBLIC_* in backend.env"
  # SECURE_FILES_DOMAIN=off: four hosts, attachments in the public bucket.
  R2b="$T/r2b"; mkdir -p "$R2b"
  rcfg "$R2b" ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com SECURE_FILES_DOMAIN=off >/dev/null 2>&1
  grep -qxF 'MINIO_SECURE_URL=' "$R2b/config/api/backend.env" && ! grep -q '^secure-files' "$R2b/config/caddy/Caddyfile" \
    && grep -qxF 'ETHORA_PUBLIC_SECURE_FILES_URL=' "$R2b/config/api/backend.env" \
    && ok "SECURE_FILES_DOMAIN=off: no fifth host, MINIO_SECURE_URL empty" || fail "SECURE_FILES_DOMAIN=off" "$(grep -n 'MINIO_SECURE_URL\|secure-files' "$R2b/config/api/backend.env" "$R2b/config/caddy/Caddyfile")"

  # Secrets left out are generated once into the secrets volume and reused.
  R3="$T/r3"; mkdir -p "$R3"
  rcfg "$R3" ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com >"$T/out3" 2>&1 && ok "renders with only ROOT_DOMAIN and ADMIN_EMAIL" || fail "minimal render" "$(cat "$T/out3")"
  [ "$(grep -c '=' "$R3/secrets/secrets.env")" = "23" ] && [ "$(stat -c %a "$R3/secrets/secrets.env")" = "600" ] \
    && ok "23 secrets generated into the secrets volume (600)" || fail "generated secrets" "$(cut -d= -f1 "$R3/secrets/secrets.env" | tr '\n' ' ')"
  grep -qE '^LIVEKIT_API_KEY=API[A-Za-z0-9]{16}$' "$R3/secrets/secrets.env" && [ "$(sed -n 's/^LIVEKIT_API_SECRET=//p;s/^TURN_SECRET=//p' "$R3/secrets/secrets.env" | awk '{ if (length($0) != 48) bad = 1 } END { print bad + 0 }')" = 0 ] \
    && ok "LiveKit key pair and TURN secret generated at the first start" || fail "calls secrets" "$(grep -E 'LIVEKIT|TURN' "$R3/secrets/secrets.env" | cut -c1-12)"
  grep -qE '^WIDGET_SCRIPT_VERSION=[0-9]{4}$' "$R3/secrets/secrets.env" && ok "widget script version fixed at the first start (YYMM)" || fail "WIDGET_SCRIPT_VERSION" "$(grep WIDGET "$R3/secrets/secrets.env")"
  pw="$(sed -n 's/^ADMIN_PASSWORD=//p' "$R3/secrets/secrets.env")"
  grep -q "admin password (generated, shown once): $pw" "$T/out3" && ok "generated admin password printed" || fail "admin password printed"
  cp "$R3/secrets/secrets.env" "$T/secrets.1"
  rcfg "$R3" ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com >"$T/out3b" 2>&1
  cmp -s "$T/secrets.1" "$R3/secrets/secrets.env" && ! grep -q 'generated' "$T/out3b" && ok "second start reuses them" || fail "secrets reused"
  grep -qxF "PLATFORM_ACCOUNT_PASSWORD=\"$pw\"" "$R3/config/api/backend.env" && ok "generated secrets reach the rendered config" || fail "generated secrets rendered"
  rcfg "$R3" ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com JWT_SECRET=from-env >/dev/null 2>&1
  grep -qxF "SECRET_KEY='from-env'" "$R3/config/api/backend.env" && grep -qxF 'JWT_SECRET=from-env' "$R3/secrets/secrets.env" \
    && ok "a secret in the environment wins and is recorded" || fail "environment secret" "$(grep '^SECRET_KEY' "$R3/config/api/backend.env")"
  rcfg "$T/r4" ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com SECRETS_DIR=/proc/nope >"$T/out4" 2>&1 \
    && fail "no secrets volume and no secrets refused" || { grep -q 'missing: ADMIN_PASSWORD' "$T/out4" && ok "no secrets volume and no secrets refused"; }
  rcfg "$T/r5" ADMIN_EMAIL=ops@example.com >"$T/out5" 2>&1 && fail "ROOT_DOMAIN or PUBLIC_URL required" || ok "ROOT_DOMAIN or PUBLIC_URL required"

  # One origin (PUBLIC_URL).
  R6="$T/r6"; mkdir -p "$R6"
  rcfg "$R6" PUBLIC_URL=http://192.168.1.20:8456/ ADMIN_EMAIL=ops@example.com >"$T/out6" 2>&1 && ok "renders for one origin" || fail "one-origin render" "$(cat "$T/out6")"
  be6="$R6/config/api/backend.env"; fe6="$R6/config/frontend/frontend.env"
  for kv in 'DEFAULT_APP_URL=http://192.168.1.20:8456' 'MINIO_URL=http://192.168.1.20:8456' 'XMPP_SERVICE=ws://192.168.1.20:8456/ws' \
            'XMPP_HOST=192.168.1.20' 'AUTH_COOKIE_DOMAIN=' 'BASE_APP_DOMAIN_NAME=ethora' 'ETHORA_PUBLIC_API_URL=http://192.168.1.20:8456' \
            'MINIO_SECURE_URL=' 'ETHORA_PUBLIC_SECURE_FILES_URL='; do
    grep -qxF "$kv" "$be6" && ok "one origin, backend.env: $kv" || fail "one origin, backend.env: $kv" "$(grep "^${kv%%=*}=" "$be6")"
  done
  for kv in 'VITE_API=__ETHORA_ORIGIN__/v1' 'VITE_APP_XMPP_SERVICE=ws://192.168.1.20:8456/ws' \
            'VITE_XMPP_HOST=192.168.1.20'; do
    grep -qxF "$kv" "$fe6" && ok "one origin, frontend.env: $kv" || fail "one origin, frontend.env: $kv"
  done
  grep -q '^:80 {$' "$R6/config/caddy/Caddyfile" && grep -q '^	import single_origin$' "$R6/config/caddy/Caddyfile" \
    && ok "one origin over HTTP: Caddy site :80" || fail "one-origin Caddyfile (http)"
  grep -q '^  - 192.168.1.20$' "$R6/config/xmpp/ejabberd.yml" && ok "the XMPP domain is the origin's host (the web client derives it from the WebSocket URL)" || fail "xmpp domain for an IP origin"
  R7="$T/r7"; mkdir -p "$R7"
  rcfg "$R7" PUBLIC_URL=https://chat.example.com ADMIN_EMAIL=ops@example.com >/dev/null 2>&1
  grep -q '^chat.example.com {$' "$R7/config/caddy/Caddyfile" && grep -qxF 'XMPP_SERVICE=wss://chat.example.com/ws' "$R7/config/api/backend.env" \
    && grep -q '^  - chat.example.com$' "$R7/config/xmpp/ejabberd.yml" && ok "one origin over HTTPS: site block for the host, wss" || fail "one-origin Caddyfile (https)"
  rcfg "$T/r8" PUBLIC_URL=https://chat.example.com/app ADMIN_EMAIL=ops@example.com >/dev/null 2>&1 && fail "PUBLIC_URL with a path refused" || ok "PUBLIC_URL with a path refused"

  # Community pages: the API's switch and bundle URL, /community/ on the web
  # host, and custom hosts as Caddy sites (only where Caddy terminates TLS).
  grep -qxF 'COMMUNITY_ENABLED=false' "$be" && grep -qxF 'COMMUNITY_CLIENT_URL=http://frontend:8080/community-client' "$be" \
    && ok "community: off by default, bundle from the frontend service" || fail "community defaults" "$(grep '^COMMUNITY' "$be")"
  grep -q 'import community$' "$R/config/caddy/Caddyfile" && grep -q 'handle /community/\* {' "$R/config/caddy/Caddyfile" && ! grep -q 'import community_host' "$R/config/caddy/Caddyfile" \
    && ok "community: /community/ on the web host, no custom host site" || fail "community route" "$(grep -n community "$R/config/caddy/Caddyfile")"
  RCO="$T/rco"; mkdir -p "$RCO"
  rcfg "$RCO" "${renv[@]}" COMMUNITY_ENABLED=true COMMUNITY_HOSTS='Forum.Example.com, community.example.org' >"$T/outco" 2>&1 \
    && grep -qxF 'COMMUNITY_ENABLED=true' "$RCO/config/api/backend.env" \
    && [ "$(grep -A1 -E '^(forum\.example\.com|community\.example\.org) \{$' "$RCO/config/caddy/Caddyfile" | grep -c 'import community_host')" = 2 ] \
    && ok "COMMUNITY_HOSTS: a Caddy site per host" || fail "community hosts" "$(cat "$T/outco"; grep -n -A1 'example\.\(com\|org\) {' "$RCO/config/caddy/Caddyfile")"
  rcfg "$T/rco2" "${renv[@]}" COMMUNITY_HOSTS='forum.example.com,forum.example.com' >"$T/outco2" 2>&1 && fail "COMMUNITY_HOSTS: a host twice refused" \
    || { grep -q 'listed twice' "$T/outco2" && ok "COMMUNITY_HOSTS: a host twice refused"; }
  rcfg "$T/rco3" "${renv[@]}" COMMUNITY_HOSTS='https://forum.example.com' >"$T/outco3" 2>&1 && fail "COMMUNITY_HOSTS: a URL refused" \
    || { grep -q 'not a plain host name' "$T/outco3" && ok "COMMUNITY_HOSTS: a URL refused"; }
  rcfg "$T/rco4" PUBLIC_URL=http://192.168.1.20:8456 ADMIN_EMAIL=ops@example.com COMMUNITY_HOSTS=forum.example.com >"$T/outco4" 2>&1 \
    && ! grep -q 'forum.example.com' "$T/rco4/config/caddy/Caddyfile" && grep -q 'COMMUNITY_HOSTS ignored' "$T/outco4" \
    && ok "COMMUNITY_HOSTS ignored on a plain-HTTP origin" || fail "community hosts on plain HTTP" "$(cat "$T/outco4")"

  # Internal endpoints (Helm chart, external databases).
  R9="$T/r9"; mkdir -p "$R9"
  rcfg "$R9" ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com \
    'ETHORA_MONGO_URI=mongodb://u:p@db.internal:27017/ethora?tls=true' ETHORA_CHAT_DATABASE_URI=mongodb://db.internal/chat_archive \
    ETHORA_REDIS_HOST=cache.internal ETHORA_REDIS_PORT=6380 ETHORA_POSTGRES_HOST=sql.internal ETHORA_POSTGRES_PORT=5433 ETHORA_POSTGRES_USER=ejuser \
    ETHORA_MINIO_HOST=s3.internal ETHORA_MINIO_PORT=9900 \
    ETHORA_XMPP_URL=http://x.internal:5280 ETHORA_API_URL=http://a.internal:8080 \
    ETHORA_POSTGRES_DATABASE=ejdb ETHORA_FRONTEND_URL=http://web.internal:8081 ETHORA_WIDGET_URL=http://wg.internal:8082 \
    ETHORA_MCP_URL=http://m.internal:3031 ETHORA_PLAYGROUND_URL=http://pg.internal:3021 ETHORA_LIVEKIT_URL=http://lk.internal:7880 >/dev/null 2>&1
  be9="$R9/config/api/backend.env"; ej9="$R9/config/xmpp/ejabberd.yml"
  for kv in 'MONGO_URI=mongodb://u:p@db.internal:27017/ethora?tls=true' 'CHAT_DATABASE=mongodb://db.internal/chat_archive' REDIS_HOST=cache.internal REDIS_PORT=6380 \
            MAM_PG_HOST=sql.internal MAM_PG_PORT=5433 MAM_PG_USER=ejuser MINIO_HOST=s3.internal MINIO_PORT=9900 \
            'XMPP_PATH=http://x.internal:5280/api' 'API_INTERNAL_URL=http://a.internal:8080' \
            MAM_PG_DATABASE=ejdb; do
    grep -qxF "$kv" "$be9" && ok "endpoint override, backend.env: $kv" || fail "endpoint override, backend.env: $kv" "$(grep "^${kv%%=*}=" "$be9")"
  done
  grep -qxF 'sql_server: "sql.internal"' "$ej9" && grep -qxF 'sql_username: "ejuser"' "$ej9" && grep -qxF 'sql_port: 5433' "$ej9" \
    && grep -q 'url: "http://a.internal:8080/v1/chats/track-member"' "$ej9" && ok "endpoint override, ejabberd.yml: sql server/user/port, tracking URLs" \
    || fail "endpoint override, ejabberd.yml" "$(grep -E '^sql_(server|username|port)' "$ej9")"
  grep -qxF 'sql_database: "ejdb"' "$ej9" && grep -qxF 'sql_database: "ejabberd"' "$R/config/xmpp/ejabberd.yml" \
    && ok "endpoint override, ejabberd.yml: sql_database (default kept otherwise)" || fail "sql_database" "$(grep '^sql_database' "$ej9")"
  grep -qxF 'API_INTERNAL_URL=http://api:8080' "$be" && ok "default internal API URL is the compose service" || fail "default API_INTERNAL_URL"

  # ai module: off by default (Core), on with the profile or the flag.
  grep -qxF 'AI_SERVICE_ENABLED=false' "$be" && grep -qxF 'VITE_AI_FEATURE_ENABLED=false' "$fe" && grep -qxF 'VITE_WIDGET_URL=' "$fe" \
    && grep -qxF 'ETHORA_PUBLIC_WIDGET_URL=' "$be" && ! grep -q '^widget' "$R/config/caddy/Caddyfile" && [ ! -f "$R/config/ai/ai-service.env" ] \
    && ok "ai module off by default: flags false, no widget URL, no widget host, no ai env files" || fail "ai module off" "$(grep -nE 'AI_SERVICE_ENABLED|WIDGET' "$be" "$fe" | head -5)"
  grep -qxF 'AI_SERVICE_URL=http://ai-service:8013' "$be" && grep -qxF 'DOCS_PARSE_URL=http://docs-parse:8201' "$be" && ok "backend.env: ai-service and docs-parse URLs are the compose services" || fail "AI_SERVICE_URL/DOCS_PARSE_URL" "$(grep -E '^(AI_SERVICE|DOCS_PARSE)_URL' "$be")"
  RA="$T/ra"; mkdir -p "$RA"
  rcfg "$RA" "${renv[@]}" COMPOSE_PROFILES=caddy,ai AI_API_KEY=sk-test AI_SERVICE_SECRET=aisec DOCS_PARSE_SECRET=dpsec AI_POSTGRES_PASSWORD=pgpw WIDGET_SCRIPT_VERSION=2610 >"$T/outa" 2>&1 \
    && ok "renders with the ai profile" || fail "ai render" "$(cat "$T/outa")"
  bea="$RA/config/api/backend.env"; fea="$RA/config/frontend/frontend.env"; aie="$RA/config/ai/ai-service.env"
  for kv in AI_SERVICE_ENABLED=true DOCS_PARSE_ENABLED=true CRAWLER_ENABLED=false AI_SERVICE_SECRET=aisec DOCS_PARSE_SECRET=dpsec \
            'ETHORA_PUBLIC_WIDGET_URL=https://widget.chat.example.com/assistant.js' 'AI_SERVICE_INTERNAL_URL=http://ai-service:8013' 'DOCS_PARSE_INTERNAL_URL=http://docs-parse:8201'; do
    grep -qxF "$kv" "$bea" && ok "ai, backend.env: $kv" || fail "ai, backend.env: $kv" "$(grep "^${kv%%=*}=" "$bea")"
  done
  for kv in VITE_AI_FEATURE_ENABLED=true 'VITE_WIDGET_URL=https://widget.chat.example.com/assistant.js' 'VITE_WIDGET_VERSIONED_URL=https://widget.chat.example.com/assistant2610.js' \
            VITE_WIDGET_SCRIPT_VERSION=2610 'VITE_QR_URL=https://app.chat.example.com/app/chat/?qrChatId='; do
    grep -qxF "$kv" "$fea" && ok "ai, frontend.env: $kv" || fail "ai, frontend.env: $kv" "$(grep "^${kv%%=*}=" "$fea")"
  done
  for kv in PORT=8013 AI_SERVICE_SECRET=aisec 'XMPP_SERVICE=ws://xmpp:5280/ws' XMPP_HOST=xmpp.chat.example.com 'MONGO_URL=mongodb://mongo:27017/aiservice?directConnection=true' \
            'BACKEND_MONGO_URL=mongodb://mongo:27017/ethora_prod?directConnection=true' 'PLATFORM_API_URL=http://api:8080' 'AI_API_URL=https://api.openai.com/v1' AI_API_KEY=sk-test \
            AI_CHAT_MODEL=gpt-5.6-luna AI_EMBEDDING_MODEL=text-embedding-3-small 'PG_URL=postgresql://ai_embeddings:pgpw@ai-postgres:5432/ai_service_embeddings_db' \
            AI_REPLY_MAX_TOKENS= AI_REPLY_MAX_CONTINUATIONS= AI_REPLY_TRUNCATED_NOTE= AI_REPLY_DEADLINE_SEC= AI_LLM_REQUEST_TIMEOUT_SEC= AI_CONVERSATION_MAX_LAST_REPLY_TOKENS=; do
    grep -qxF "$kv" "$aie" && ok "ai, ai-service.env: $kv" || fail "ai, ai-service.env: $kv" "$(grep "^${kv%%=*}=" "$aie")"
  done
  ! grep -nE '\{\{|_PLACEHOLDER' "$aie" "$RA/config/ai/docs-parse.env" "$RA/config/widget/widget.env" >/dev/null && ok "ai env files have no unrendered placeholders" \
    || fail "ai env files: unrendered placeholders" "$(grep -nE '\{\{|_PLACEHOLDER' "$aie" "$RA/config/ai/docs-parse.env" "$RA/config/widget/widget.env" | head -3)"
  grep -qxF 'PORT=8201' "$RA/config/ai/docs-parse.env" && grep -qxF 'DOCS_PARSE_SECRET=dpsec' "$RA/config/ai/docs-parse.env" && ok "ai, docs-parse.env" || fail "docs-parse.env" "$(cat "$RA/config/ai/docs-parse.env")"
  for kv in 'VITE_WIDGET_API_URL=https://api.chat.example.com/v1' VITE_WIDGET_XMPP_DOMAIN=xmpp.chat.example.com 'VITE_WIDGET_XMPP_WS_URL=wss://xmpp.chat.example.com/ws' \
            VITE_WIDGET_XMPP_CONFERENCE=conference.xmpp.chat.example.com 'VITE_WIDGET_QR_URL=https://app.chat.example.com/app/chat/?qrChatId=' WIDGET_SCRIPT_VERSION=2610; do
    grep -qxF "$kv" "$RA/config/widget/widget.env" && ok "ai, widget.env: $kv" || fail "ai, widget.env: $kv" "$(grep "^${kv%%=*}=" "$RA/config/widget/widget.env")"
  done
  [ "$(cat "$RA/config/ai-postgres/password")" = pgpw ] && [ "$(stat -c %a "$RA/config/ai-postgres/password")" = 600 ] && ok "ai, bundled Postgres password file (600)" || fail "ai-postgres/password"
  grep -q '^widget.chat.example.com {$' "$RA/config/caddy/Caddyfile" && grep -q '^	import widget$' "$RA/config/caddy/Caddyfile" && grep -q 'reverse_proxy widget:8080' "$RA/config/caddy/Caddyfile" \
    && ok "ai, Caddyfile: sixth host widget.<root> to widget:8080" || fail "ai Caddyfile" "$(grep -n widget "$RA/config/caddy/Caddyfile")"
  grep -q '^:8080 {$' "$RA/config/widget/Caddyfile" && grep -q 'file_server' "$RA/config/widget/Caddyfile" && grep -q 'immutable' "$RA/config/widget/Caddyfile" && ok "ai, widget static server Caddyfile" || fail "widget Caddyfile"
  [ "$(stat -c %a "$RA/config/ai")" = 700 ] && [ "$(stat -c %a "$RA/config/widget")" = 755 ] && ok "ai env files 700, widget config 755" || fail "ai modes"
  RA2="$T/ra2"; mkdir -p "$RA2"
  rcfg "$RA2" "${renv[@]}" AI_SERVICE_ENABLED=true WIDGET_DOMAIN=w.example.com 'AI_PG_URL=postgresql://u:p@pg.internal:5432/vec' AI_SERVICE_SECRET=a DOCS_PARSE_SECRET=b AI_POSTGRES_PASSWORD=c WIDGET_SCRIPT_VERSION=2610 >/dev/null 2>&1
  grep -qxF 'PG_URL=postgresql://u:p@pg.internal:5432/vec' "$RA2/config/ai/ai-service.env" && grep -q '^w.example.com {$' "$RA2/config/caddy/Caddyfile" \
    && grep -qxF 'VITE_WIDGET_URL=https://w.example.com/assistant.js' "$RA2/config/frontend/frontend.env" \
    && ok "ai by flag (no profile): external Postgres and explicit widget host" || fail "ai by flag" "$(grep -n 'PG_URL\|^w\.' "$RA2/config/ai/ai-service.env" "$RA2/config/caddy/Caddyfile")"
  RA4="$T/ra4"; mkdir -p "$RA4"
  rcfg "$RA4" "${renv[@]}" COMPOSE_PROFILES=ai AI_SERVICE_SECRET=a DOCS_PARSE_SECRET=b AI_POSTGRES_PASSWORD=c WIDGET_SCRIPT_VERSION=2610 \
    AI_REPLY_MAX_TOKENS=4000 AI_REPLY_MAX_CONTINUATIONS=0 'AI_REPLY_TRUNCATED_NOTE=(Cut off. Say "continue".)' AI_REPLY_DEADLINE_SEC=180 AI_LLM_REQUEST_TIMEOUT_SEC=120 AI_CONVERSATION_MAX_LAST_REPLY_TOKENS=2500 >/dev/null 2>&1
  for kv in AI_REPLY_MAX_TOKENS=4000 AI_REPLY_MAX_CONTINUATIONS=0 'AI_REPLY_TRUNCATED_NOTE=(Cut off. Say "continue".)' AI_REPLY_DEADLINE_SEC=180 AI_LLM_REQUEST_TIMEOUT_SEC=120 AI_CONVERSATION_MAX_LAST_REPLY_TOKENS=2500; do
    grep -qxF "$kv" "$RA4/config/ai/ai-service.env" && ok "ai, long replies: $kv" || fail "ai, long replies: $kv" "$(grep "^${kv%%=*}=" "$RA4/config/ai/ai-service.env")"
  done
  RA3="$T/ra3"; mkdir -p "$RA3"
  rcfg "$RA3" PUBLIC_URL=https://chat.example.com ADMIN_EMAIL=ops@example.com COMPOSE_PROFILES=ai >/dev/null 2>&1
  grep -qxF 'VITE_WIDGET_URL=https://chat.example.com/widget/assistant.js' "$RA3/config/frontend/frontend.env" && grep -q 'handle /widget/\* {' "$RA3/config/caddy/Caddyfile" \
    && grep -q 'uri strip_prefix /widget' "$RA3/config/caddy/Caddyfile" && grep -q 'VITE_WIDGET_API_URL=https://chat.example.com/v1' "$RA3/config/widget/widget.env" \
    && ok "ai on one origin: widget under /widget/" || fail "ai one origin" "$(grep -n widget "$RA3/config/caddy/Caddyfile" "$RA3/config/frontend/frontend.env" | head -5)"
  ! grep -q 'handle /widget' "$R7/config/caddy/Caddyfile" && ok "one origin without the module: no /widget/ route" || fail "widget route without the module"

  # push, playground, mcp, uptime: off by default, on with their profiles.
  for kv in ETHORA_MODULES=none PUSH_ENABLED=false PLAYGROUND_ENABLED=false MCP_ENABLED=false UPTIME_ENABLED=false 'OAUTH_ISSUER=' 'PUSH_SERVER_URL=http://push:8098' 'ETHORA_PUBLIC_MCP_URL=' 'PUSH_INTERNAL_URL='; do
    grep -qxF "$kv" "$be" && ok "modules off, backend.env: $kv" || fail "modules off, backend.env: $kv" "$(grep "^${kv%%=*}=" "$be")"
  done
  grep -qxF 'VITE_MCP_PUBLIC_URL=' "$fe" && ! grep -q 'handle /push' "$R/config/caddy/Caddyfile" && ! grep -qE '^(playground|mcp|uptime)\.' "$R/config/caddy/Caddyfile" \
    && [ ! -f "$R/config/push/push.env" ] && [ ! -f "$R/config/uptime/uptime.yml" ] && ok "modules off: no MCP URL, no push route, no module hosts, no module env files" || fail "modules off leftovers"
  grep -q 'common_post_url: "https://api.chat.example.com/push/api/v2/push"' "$R/config/xmpp/ejabberd.yml" && ok "modules off: ejabberd pushes to the public push URL (as the host installer)" || fail "offline push URL without the module" "$(grep common_post_url "$R/config/xmpp/ejabberd.yml")"
  RM="$T/rm"; mkdir -p "$RM"
  rcfg "$RM" "${renv[@]}" COMPOSE_PROFILES=caddy,push,playground,mcp,uptime B2B_PUSH_SECRET=b2bsec UPTIME_POSTGRES_PASSWORD=uppg UPTIME_AUTH_PASSWORD=upauth PLAYGROUND_APP_ID=pgapp PLAYGROUND_APP_SECRET=pgsec >"$T/outm" 2>&1 \
    && ok "renders with the push, playground, mcp and uptime profiles" || fail "modules render" "$(cat "$T/outm")"
  bem="$RM/config/api/backend.env"; fem="$RM/config/frontend/frontend.env"; cfm="$RM/config/caddy/Caddyfile"
  for kv in PUSH_ENABLED=true PLAYGROUND_ENABLED=true MCP_ENABLED=true UPTIME_ENABLED=true B2B_PUSH_SECRET=b2bsec 'OAUTH_ISSUER=https://api.chat.example.com' \
            RATE_LIMIT_AUTH_LOGIN_MAX=120 RATE_LIMIT_AUTH_SIGNUP_MAX=30 'ETHORA_PUBLIC_PLAYGROUND_URL=https://playground.chat.example.com' 'ETHORA_PUBLIC_MCP_URL=https://mcp.chat.example.com/mcp' \
            'ETHORA_PUBLIC_UPTIME_URL=https://uptime.chat.example.com' 'PUSH_INTERNAL_URL=http://push:8098' 'MCP_INTERNAL_URL=http://mcp:3030' 'UPTIME_INTERNAL_URL=http://uptime:8099' 'PLAYGROUND_INTERNAL_URL=http://playground:3020' 'ETHORA_MODULES=push,playground,mcp,uptime' ETHORA_INSTALL_KIND=compose UPTIME_AUTH_USER=admin UPTIME_AUTH_PASSWORD=upauth; do
    grep -qxF "$kv" "$bem" && ok "modules, backend.env: $kv" || fail "modules, backend.env: $kv" "$(grep "^${kv%%=*}=" "$bem")"
  done
  dups="$(grep -oE '^(ETHORA_MODULES|ETHORA_INSTALL_KIND|MCP_INTERNAL_URL|PLAYGROUND_INTERNAL_URL|UPTIME_INTERNAL_URL|E2EE_ENABLED|TRANSLATE_URL)=' "$bem" | sort | uniq -d | tr '\n' ' ')"
  [ -z "$dups" ] && ok "modules, backend.env: module keys once each" || fail "modules, backend.env: duplicate keys" "$dups"
  for _ in once; do :
  done
  grep -qxF 'VITE_MCP_PUBLIC_URL=https://mcp.chat.example.com/mcp' "$fem" && ok "modules, frontend.env: MCP public URL" || fail "VITE_MCP_PUBLIC_URL" "$(grep MCP "$fem")"
  for kv in PUSH_PORT=8098 B2B_PUSH_SECRET=b2bsec PUSH_OFFLINE_AUTH_TOKEN=b2bsec 'MONGO_URI=mongodb://mongo:27017/ethora_prod?directConnection=true' REDIS_HOST=redis PUSH_UPLOADS_DIR=/app/push/uploads; do
    grep -qxF "$kv" "$RM/config/push/push.env" && ok "modules, push.env: $kv" || fail "modules, push.env: $kv" "$(grep "^${kv%%=*}=" "$RM/config/push/push.env")"
  done
  for kv in 'ETHORA_CHAT_API_URL=https://api.chat.example.com' 'NEXT_PUBLIC_BACKEND_URL=https://playground.chat.example.com' PORT=3020 ETHORA_CHAT_APP_ID=pgapp ETHORA_CHAT_APP_SECRET=pgsec; do
    grep -qxF "$kv" "$RM/config/playground/playground.env" && ok "modules, playground.env: $kv" || fail "modules, playground.env: $kv"
  done
  for kv in ETHORA_MCP_HTTP_PORT=3030 'ETHORA_MCP_PUBLIC_URL=https://mcp.chat.example.com/mcp' 'ETHORA_API_URL=http://api:8080/v1' 'ETHORA_MCP_AUTH_ISSUER=https://api.chat.example.com' ETHORA_APP_DOMAIN_NAME=app ETHORA_MCP_ENABLE_DANGEROUS_TOOLS=true; do
    grep -qxF "$kv" "$RM/config/mcp/mcp.env" && ok "modules, mcp.env: $kv" || fail "modules, mcp.env: $kv" "$(grep "^${kv%%=*}=" "$RM/config/mcp/mcp.env")"
  done
  for kv in PORT=8099 'DATABASE_URL=postgresql://uptime:uppg@uptime-db:5432/uptime' 'UPTIME_CONFIG=/ethora/config/uptime/uptime.yml' 'ETHORA_API_BASE=http://api:8080' 'ETHORA_XMPP_API_URL=http://xmpp:5280/api' ETHORA_XMPP_HOST=xmpp.chat.example.com ETHORA_ADMIN_EMAIL=ops@example.com; do
    grep -qxF "$kv" "$RM/config/uptime/uptime.env" && ok "modules, uptime.env: $kv" || fail "modules, uptime.env: $kv" "$(grep "^${kv%%=*}=" "$RM/config/uptime/uptime.env")"
  done
  ! grep -q 'host.docker.internal' "$RM/config/uptime/uptime.yml" && grep -q 'url: "http://api:8080/ping"' "$RM/config/uptime/uptime.yml" && grep -q 'url: "http://mcp:3030/healthz"' "$RM/config/uptime/uptime.yml" \
    && grep -q 'url: "https://mcp.chat.example.com/.well-known/mcp"' "$RM/config/uptime/uptime.yml" && ! grep -vE '^\s*#' "$RM/config/uptime/uptime.yml" | grep -qE '\{\{|_PLACEHOLDER' \
    && ok "modules, uptime.yml: checks address the compose services, mcp checks on" || fail "uptime.yml" "$(grep -n 'host.docker\|api:8080/ping\|mcp' "$RM/config/uptime/uptime.yml" | head -4)"
  [ "$(cat "$RM/config/uptime/auth-password")" = upauth ] && [ "$(cat "$RM/config/uptime-db/password")" = uppg ] && ok "modules, uptime password files" || fail "uptime password files"
  grep -q 'common_post_url: "http://push:8098/api/v2/push"' "$RM/config/xmpp/ejabberd.yml" && grep -q 'auth_token: "b2bsec"' "$RM/config/xmpp/ejabberd.yml" && ok "modules, ejabberd.yml: offline pushes go to the push service with B2B_PUSH_SECRET" || fail "ejabberd push URL" "$(grep -E 'common_post_url|auth_token' "$RM/config/xmpp/ejabberd.yml")"
  grep -q 'handle /push/\* {' "$cfm" && grep -q 'uri strip_prefix /push' "$cfm" && grep -q 'reverse_proxy push:8098' "$cfm" && ok "modules, Caddyfile: api.<root>/push/ to the push service" || fail "push route" "$(grep -n push "$cfm")"
  grep -q '^playground.chat.example.com {$' "$cfm" && grep -q '^	import playground$' "$cfm" && grep -q '^mcp.chat.example.com {$' "$cfm" && grep -q '^	import mcp$' "$cfm" \
    && grep -q 'reverse_proxy playground:3020' "$cfm" && grep -q 'reverse_proxy mcp:3030' "$cfm" && ok "modules, Caddyfile: playground and mcp hosts" || fail "playground/mcp sites" "$(grep -n -E 'playground|mcp' "$cfm" | head -6)"
  grep -q '^uptime.chat.example.com {$' "$cfm" && grep -q 'basic_auth {' "$cfm" && grep -q 'admin {$UPTIME_AUTH_HASH}' "$cfm" && grep -q 'reverse_proxy uptime:8099' "$cfm" \
    && ok "modules, Caddyfile: uptime host behind basic auth (hash from the caddy service)" || fail "uptime site" "$(grep -n -A5 '^uptime' "$cfm")"
  [ "$(stat -c %a "$RM/config/uptime")" = 700 ] && [ "$(stat -c %a "$RM/config/push/push.env")" = 600 ] && ok "modules, rendered modes" || fail "module modes"
  [ -d "$RM/config/base-app" ] && [ "$(stat -c %a "$RM/config/base-app")" = 700 ] && ok "base-app/ created for init.sh's credentials file" || fail "base-app dir"
  rcfg "$T/rm2" PUBLIC_URL=https://chat.example.com ADMIN_EMAIL=ops@example.com COMPOSE_PROFILES=uptime >"$T/outm2" 2>&1 && fail "uptime on one origin refused by the renderer" || { grep -q 'hosts of their own' "$T/outm2" && ok "uptime/mcp/playground on one origin refused by the renderer"; }
  rcfg "$T/rm4" "${renv[@]}" COMPOSE_PROFILES=caddy,playground >"$T/outm4" 2>&1 && fail "playground without a sandbox app refused by the renderer" \
    || { grep -q 'PLAYGROUND_APP_ID' "$T/outm4" && ok "playground without PLAYGROUND_APP_ID / PLAYGROUND_APP_SECRET refused by the renderer" || fail "playground refusal message" "$(tail -n 3 "$T/outm4")"; }
  RM3="$T/rm3"; mkdir -p "$RM3"
  rcfg "$RM3" PUBLIC_URL=https://chat.example.com ADMIN_EMAIL=ops@example.com COMPOSE_PROFILES=push >/dev/null 2>&1 && grep -q 'handle /push/\* {' "$RM3/config/caddy/Caddyfile" \
    && grep -qxF 'PUSH_ENABLED=true' "$RM3/config/api/backend.env" && ok "push on one origin: /push/ routed" || fail "push on one origin"
  # calls module (LiveKit and coturn): off by default, on with the profile.
  ! grep -qE '^(WEBRTC_PUBLIC_URL|CALLS_P2P_ENABLED|TURN_[A-Z_]+)=' "$be" && grep -qxF 'WEBRTC_HOST=' "$be" && grep -qxF 'WEBRTC_API_KEY=' "$be" \
    && grep -qxF 'VITE_VIDEO_CALLS_ENABLED=false' "$fe" && grep -qxF 'VITE_LIVEKIT_URL=' "$fe" && ! grep -qE '^(turn|livekit)\.' "$R/config/caddy/Caddyfile" \
    && [ ! -f "$R/config/livekit/livekit.yaml" ] && [ ! -f "$R/config/coturn/turnserver.conf" ] \
    && ok "calls off: no call settings in backend.env (CALLS_P2P_ENABLED unset), calls flag false, no hosts, no config files" || fail "calls module off" "$(grep -nE 'WEBRTC|TURN|CALLS' "$be")"
  RC="$T/rc"; mkdir -p "$RC"
  rcfg "$RC" "${renv[@]}" COMPOSE_PROFILES=caddy,calls LIVEKIT_API_KEY=APIkey123 LIVEKIT_API_SECRET=lksecret TURN_SECRET=turnsecret >"$T/outc" 2>&1 \
    && ok "renders with the calls profile" || fail "calls render" "$(cat "$T/outc")"
  bec="$RC/config/api/backend.env"; lk="$RC/config/livekit/livekit.yaml"; tc="$RC/config/coturn/turnserver.conf"
  for kv in WEBRTC_HOST=http://livekit:7880 WEBRTC_PUBLIC_URL=wss://livekit.chat.example.com WEBRTC_API_KEY=APIkey123 WEBRTC_API_SECRET=lksecret CALLS_P2P_ENABLED=true \
            'TURN_URLS=turn:turn.chat.example.com:3478?transport=udp,turn:turn.chat.example.com:3478?transport=tcp' 'TURN_STUN_URLS=stun:turn.chat.example.com:3478' \
            TURN_SECRET=turnsecret TURN_CREDENTIAL_TTL_SECONDS=86400 ETHORA_MODULES=calls; do
    grep -qxF "$kv" "$bec" && ok "calls, backend.env: ${kv%%=*}" || fail "calls, backend.env: $kv" "$(grep "^${kv%%=*}=" "$bec")"
  done
  dups="$(grep -oE '^(WEBRTC_[A-Z_]+|CALLS_P2P_ENABLED|TURN_[A-Z_]+|ETHORA_MODULES)=' "$bec" | sort | uniq -d | tr '\n' ' ')"
  [ -z "$dups" ] && ok "calls, backend.env: each key once" || fail "calls, backend.env: duplicate keys" "$dups"
  grep -qxF 'VITE_VIDEO_CALLS_ENABLED=true' "$RC/config/frontend/frontend.env" && grep -qxF 'VITE_LIVEKIT_URL=wss://livekit.chat.example.com' "$RC/config/frontend/frontend.env" \
    && ok "calls, frontend.env: calls switch and LiveKit URL" || fail "calls, frontend.env" "$(grep -E 'VIDEO_CALLS|LIVEKIT' "$RC/config/frontend/frontend.env")"
  for kv in 'port: 7880' '  tcp_port: 7881' '  port_range_start: 50000' '  port_range_end: 50100' '  use_external_ip: true' '  # node_ip: not set' '  "APIkey123": "lksecret"' \
            '  api_key: "APIkey123"' '    - http://api:8080/v1/chats/call/webhook'; do
    grep -qxF "$kv" "$lk" && ok "calls, livekit.yaml: ${kv# }" || fail "calls, livekit.yaml: $kv" "$(cat "$lk")"
  done
  for kv in listening-port=3478 realm=chat.example.com server-name=turn.chat.example.com lt-cred-mech use-auth-secret static-auth-secret=turnsecret '# external-ip: not set' \
            min-port=49160 max-port=49200 fingerprint no-cli no-tls denied-peer-ip=10.0.0.0-10.255.255.255 denied-peer-ip=172.16.0.0-172.31.255.255 \
            denied-peer-ip=192.168.0.0-192.168.255.255 denied-peer-ip=127.0.0.0-127.255.255.255 denied-peer-ip=169.254.0.0-169.254.255.255 denied-peer-ip=::1; do
    grep -qxF "$kv" "$tc" && ok "calls, turnserver.conf: $kv" || fail "calls, turnserver.conf: $kv" "$(grep -v '^#' "$tc" | head -20)"
  done
  ! grep -nE '\{\{|_PLACEHOLDER' "$lk" "$tc" >/dev/null && ok "calls config files have no unrendered placeholders" || fail "calls files: unrendered placeholders"
  [ "$(stat -c %a "$RC/config/livekit")" = 700 ] && [ "$(stat -c %a "$lk")" = 600 ] && [ "$(stat -c %a "$RC/config/coturn")" = 700 ] && [ "$(stat -c %a "$tc")" = 600 ] \
    && ok "calls, rendered modes (secrets 600 in 700 dirs)" || fail "calls modes"
  cfc="$RC/config/caddy/Caddyfile"
  grep -q '^livekit.chat.example.com {$' "$cfc" && grep -q '^	import livekit$' "$cfc" && grep -q 'reverse_proxy livekit:7880' "$cfc" && ! grep -q '^turn\.' "$cfc" \
    && ok "calls, Caddyfile: livekit host proxied, turn host left to DNS only" || fail "calls Caddyfile" "$(grep -n -E 'livekit|turn' "$cfc")"
  RC2="$T/rc2"; mkdir -p "$RC2"
  rcfg "$RC2" "${renv[@]}" COMPOSE_PROFILES=calls LIVEKIT_API_KEY=k LIVEKIT_API_SECRET=s TURN_SECRET=t TURN_EXTERNAL_IP=203.0.113.7 LIVEKIT_NODE_IP=203.0.113.8 \
    TURN_DOMAIN=t.example.com LIVEKIT_DOMAIN=lk.example.com VIDEO_CALLS_ENABLED=false >/dev/null 2>&1
  grep -qxF 'external-ip=203.0.113.7' "$RC2/config/coturn/turnserver.conf" && grep -qxF '  use_external_ip: false' "$RC2/config/livekit/livekit.yaml" && grep -qxF '  node_ip: 203.0.113.8' "$RC2/config/livekit/livekit.yaml" \
    && ok "calls: TURN_EXTERNAL_IP and LIVEKIT_NODE_IP reach the configs" || fail "calls external IPs" "$(grep -E 'external|node_ip' "$RC2/config/coturn/turnserver.conf" "$RC2/config/livekit/livekit.yaml")"
  grep -qxF 'WEBRTC_PUBLIC_URL=wss://lk.example.com' "$RC2/config/api/backend.env" && grep -qxF 'TURN_STUN_URLS=stun:t.example.com:3478' "$RC2/config/api/backend.env" \
    && grep -q '^lk.example.com {$' "$RC2/config/caddy/Caddyfile" && grep -qxF 'server-name=t.example.com' "$RC2/config/coturn/turnserver.conf" \
    && ok "calls: TURN_DOMAIN and LIVEKIT_DOMAIN override the hosts" || fail "calls host overrides"
  grep -qxF 'VITE_VIDEO_CALLS_ENABLED=false' "$RC2/config/frontend/frontend.env" && ok "calls: VIDEO_CALLS_ENABLED=false in .env wins" || fail "VIDEO_CALLS_ENABLED override"
  rcfg "$T/rc3" PUBLIC_URL=https://chat.example.com ADMIN_EMAIL=ops@example.com COMPOSE_PROFILES=calls >"$T/outc3" 2>&1 && fail "calls on one origin refused by the renderer" \
    || { grep -q 'hosts of their own' "$T/outc3" && ok "calls on one origin refused by the renderer"; }
  proxies() { grep -o 'reverse_proxy [^ ]*' "$1" | sort -u | tr '\n' ' '; }
  [ "$(proxies "$R/config/caddy/Caddyfile")" = "reverse_proxy api:8080 reverse_proxy frontend:8080 reverse_proxy livekit:7880 reverse_proxy mcp:3030 reverse_proxy minio:9000 reverse_proxy playground:3020 reverse_proxy widget:8080 reverse_proxy xmpp:5280 " ] \
    && ok "Caddyfile upstreams default to the compose services" || fail "default Caddyfile upstreams" "$(proxies "$R/config/caddy/Caddyfile")"
  [ "$(proxies "$R9/config/caddy/Caddyfile")" = "reverse_proxy a.internal:8080 reverse_proxy lk.internal:7880 reverse_proxy m.internal:3031 reverse_proxy pg.internal:3021 reverse_proxy s3.internal:9900 reverse_proxy web.internal:8081 reverse_proxy wg.internal:8082 reverse_proxy x.internal:5280 " ] \
    && ok "endpoint override, Caddyfile upstreams follow the internal URLs" || fail "Caddyfile upstream overrides" "$(proxies "$R9/config/caddy/Caddyfile")"
  # A host that is not compose (the Cloudron package): its own site address
  # behind a TLS-terminating proxy, and an extra site of its own.
  R10="$T/r10"; mkdir -p "$R10"
  rcfg "$R10" PUBLIC_URL=https://chat.example.com ADMIN_EMAIL=ops@example.com ETHORA_SITE_ADDRESS=:3000 \
    "$(printf 'ETHORA_EXTRA_SITES=:8081 {\n\tbind 127.0.0.1\n\troot * /srv\n\tfile_server\n}')" \
    API_UID=4242 XMPP_UID=4242 POSTGRES_UID=4242 MYSQL_UID=4242 MINIO_UID=4242 FRONTEND_UID=4242 >"$T/out10" 2>&1
  grep -q '^:3000 {$' "$R10/config/caddy/Caddyfile" && grep -q '^:8081 {$' "$R10/config/caddy/Caddyfile" && ! grep -q '^chat.example.com {$' "$R10/config/caddy/Caddyfile" \
    && grep -qxF 'XMPP_SERVICE=wss://chat.example.com/ws' "$R10/config/api/backend.env" \
    && ok "ETHORA_SITE_ADDRESS and ETHORA_EXTRA_SITES shape the Caddyfile" || fail "site address / extra sites" "$(cat "$T/out10")"
  # Caddy substitutes its environment everywhere in the file, comments included.
  grep -nE '^[[:space:]]*#.*\{\$' "$BUNDLE/Caddyfile" >"$T/cc" && fail "placeholder syntax in a Caddyfile comment" "$(head -n 3 "$T/cc")" || ok "no placeholder syntax in Caddyfile comments"

  # ejabberd.yml must equal what setup-ejabberd-config.sh produces from the
  # same template and values (its production branch), except the tracking URLs
  # which point at the api service here and the Redis host, which is the redis
  # service here (passed to both sides below).
  I="$T/installer"; mkdir -p "$I/docker"; cp "$T/dist/ejabberd-prod.yml" "$I/docker/ejabberd-prod.yml"
  sed -n '/^if sed --version/,/^fi$/p; /^update_[a-z_]*() {/,/^}$/p' "$DEPLOY/scripts/setup-ejabberd-config.sh" > "$T/installer-fns.sh"
  (
    set +u
    log() { :; }; warn() { :; }
    for kv in "${renv[@]}"; do export "$kv"; done
    export XMPP_DOMAIN=xmpp.chat.example.com API_DOMAIN=api.chat.example.com EJABBERD_DIR="$I"
    export TRACK_MEMBER_URL=http://api:8080/v1/chats/track-member TRACK_LAST_MESSAGE_URL=http://api:8080/v1/chats/track-last-message \
           TRACK_MESSAGE_URL=http://api:8080/v1/chats/archive-message HISTORY_ACCESS_URL=http://api:8080/v1/chats/history-access \
           TRACK_PRESENCE_URL=http://api:8080/v1/chats/track-presence \
           MESSAGE_AUDIT_URL=http://api:8080/v1/chats/message-audit EJABBERD_REDIS_HOST=redis
    # shellcheck disable=SC1090
    source "$T/installer-fns.sh"
    cfg="$I/docker/ejabberd-prod.yml"
    sed -i "/^hosts:/,/^[a-z]/s/^  -.*/  - $XMPP_DOMAIN/" "$cfg"
    update_api_acl_admin_jid "$cfg"; update_tracking_urls_and_secret "$cfg"
    update_offline_post_urls_and_secret "$cfg"; update_certfiles_path "$cfg"; update_translate_url "$cfg"; update_jwt_auth "$cfg"
    update_redis_server "$cfg"
  ) >/dev/null 2>&1
  # sql_password differs by design: the installer's template value stays on its
  # side (update_sql_settings is not run here) and the bundle writes the .env
  # password YAML-escaped, so compare that line separately.
  if diff <(grep -v '^sql_password:' "$I/docker/ejabberd-prod.yml") <(grep -v '^sql_password:' "$R/config/xmpp/ejabberd.yml") >"$T/ej.diff"; then
    ok "ejabberd.yml identical to setup-ejabberd-config.sh's rendering"
  else
    fail "ejabberd.yml differs from setup-ejabberd-config.sh's rendering" "$(head -n 12 "$T/ej.diff")"
  fi
  grep -qxF 'sql_password: "my|sq&l\\1/x"' "$R/config/xmpp/ejabberd.yml" && ok "sql_password rendered YAML-escaped" || fail "sql_password" "$(grep '^sql_password' "$R/config/xmpp/ejabberd.yml")"
  cmp -s "$I/docker/jwt.key" "$R/config/xmpp/jwt.key" && ok "jwt.key identical to the installer's" || fail "jwt.key differs from the installer's"

  if have_docker && docker image inspect "$XMPP_IMAGE" >/dev/null 2>&1; then
    R2="$T/r2"; mkdir -p "$R2"
    args=(); for kv in "${renv[@]}"; do args+=(-e "$kv"); done
    docker run --rm --user "$(id -u):$(id -g)" --entrypoint sh "${args[@]}" -v "$BUNDLE/scripts:/ethora/scripts:ro" \
      -v "$BUNDLE/templates:/ethora/templates:ro" -v "$BUNDLE/Caddyfile:/ethora/Caddyfile:ro" -v "$R2:/out" \
      "$XMPP_IMAGE" /ethora/scripts/render-config.sh >/dev/null 2>"$T/err2" \
      && ok "renders in $XMPP_IMAGE (BusyBox)" || fail "render in $XMPP_IMAGE" "$(cat "$T/err2")"
    diff -r "$R/config" "$R2/config" >"$T/bb.diff" 2>&1 \
      && ok "BusyBox and GNU renderings identical" || fail "BusyBox rendering differs" "$(head -n 12 "$T/bb.diff")"
  else
    skip "BusyBox parity ($XMPP_IMAGE not available)"
  fi
fi

echo "# compose files"
keys_env_example="$(grep -oE '^[A-Z0-9_]+=' "$BUNDLE/.env.example" | tr -d = | grep -vE '^(ETHORA_[A-Z_]*_IMAGE|HTTP_PORT|HTTPS_PORT|ETHORA_TAG|ETHORA_UPDATER|ETHORA_HOST_ROOT|ETHORA_BUNDLE_DIR|ETHORA_DOCKER_CONFIG|ETHORA_LICENSE_SOURCE)$' | sort)"
keys_config="$(sed -n '/^  config:/,/^  [a-z]/p' "$BUNDLE/docker-compose.yml" | sed -n 's/^      \([A-Z0-9_]*\): .*/\1/p' | sort)"
[ "$keys_env_example" = "$keys_config" ] && ok "config lists every .env.example setting (platforms without a .env)" \
  || fail "config environment differs from .env.example" "$(diff <(echo "$keys_env_example") <(echo "$keys_config") | head -5)"
n="$(grep -cE '^\s+- \./' "$BUNDLE/docker-compose.yml")"
[ "$n" = "3" ] && sed -n '/^  config:/,/^  # -/p' "$BUNDLE/docker-compose.yml" | grep -qE '^\s+- \./Caddyfile' \
  && ok "only config mounts the working tree (scripts, templates, Caddyfile)" || fail "working-tree mounts outside config" "$n"
"$BUNDLE/single/build.sh" --check >/dev/null 2>"$T/sgl.err" && ok "single/docker-compose.yml regenerates identically" \
  || fail "single/docker-compose.yml out of date" "run deploy/compose/single/build.sh; $(head -c 300 "$T/sgl.err")"
for f in deploy/compose/scripts/ deploy/compose/templates/ deploy/compose/Caddyfile; do
  grep -qxF "!$f" "$DEPLOY/../.dockerignore" || fail ".dockerignore lets $f into the compose-init build context"
done; ok ".dockerignore lets the bundle files into the compose-init build context"
grep -q 'compose-init.Dockerfile' "$DEPLOY/../.github/workflows/release-images.yml" && ok "release-images.yml builds ethora-compose-init" || fail "release-images.yml has no compose-init job"

if have_docker; then
  B2="$T/b2"; cp -r "$BUNDLE" "$B2"; rm -f "$B2/.env"
  "$B2/configure.sh" --domain chat.example.com --admin-email ops@example.com --yes >/dev/null 2>&1
  (cd "$B2" && docker compose config --quiet) 2>"$T/err" && ok "docker compose config" || fail "docker compose config" "$(cat "$T/err")"
  (cd "$B2" && docker compose config 2>/dev/null) > "$T/resolved.yml"
  ports="$(grep -cE '^\s+published: ' "$T/resolved.yml")"
  [ "$ports" = "3" ] && ok "only caddy publishes ports (80, 443, 443/udp)" || fail "published ports" "$ports"
  (cd "$B2" && COMPOSE_PROFILES= docker compose config --services 2>/dev/null) | grep -qx caddy && fail "caddy off without the profile" || ok "caddy off without the profile"
  (cd "$B2" && docker compose config --services 2>/dev/null) | grep -qE '^(ai-service|widget|ai-postgres)$' && fail "ai module services active without the profile" || ok "ai module services inactive without the profile"
  (cd "$B2" && docker compose config --images 2>/dev/null) | grep -q 'ethora-ai' && fail "the private ai image is referenced without the profile" || ok "no private image without the ai profile"
  (cd "$B2" && COMPOSE_PROFILES=caddy,ai docker compose config --quiet) 2>"$T/err" && ok "docker compose config with the ai profile" || fail "docker compose config (ai)" "$(cat "$T/err")"
  svcs="$(cd "$B2" && COMPOSE_PROFILES=caddy,ai docker compose config --services 2>/dev/null | sort | tr '\n' ' ')"
  for sv in ai-postgres ai-init ai-service docs-parse widget-export widget; do case " $svcs " in *" $sv "*) ;; *) fail "ai profile starts $sv" ;; esac; done; ok "ai profile adds ai-postgres, ai-init, ai-service, docs-parse, widget-export, widget"
  (cd "$B2" && COMPOSE_PROFILES=caddy,ai,push,playground,mcp,uptime docker compose config --quiet) 2>"$T/err" && ok "docker compose config with every module profile" || fail "docker compose config (all modules)" "$(cat "$T/err")"
  svcs="$(cd "$B2" && COMPOSE_PROFILES=caddy,push,playground,mcp,uptime docker compose config --services 2>/dev/null | sort | tr '\n' ' ')"
  for sv in push push-worker playground mcp uptime-db uptime; do case " $svcs " in *" $sv "*) ;; *) fail "module profiles start $sv" ;; esac; done; ok "push, playground, mcp and uptime profiles add their services"
  (cd "$B2" && COMPOSE_PROFILES=caddy,ai,push,playground,mcp,uptime docker compose config 2>/dev/null) | grep -cE '^\s+published: ' | grep -qx 3 && ok "module profiles publish no port" || fail "module ports"

  echo "# dev-setup.sh"
  D="$T/dev"; mkdir -p "$D/ethora-backend/services/api" "$D/deploy"; touch "$D/ethora-backend/services/api/Dockerfile"
  cp -r "$BUNDLE" "$D/deploy/compose"; D="$D/deploy/compose"; rm -f "$D/.env"
  "$D/dev-setup.sh" >/dev/null 2>"$T/err" && ok "dev-setup.sh writes .env" || fail "dev-setup.sh" "$(cat "$T/err")"
  dsvc="$(cd "$D" && docker compose config --services 2>/dev/null)"
  printf '%s\n' "$dsvc" | grep -qx crawler && ok "the dev overlay adds the crawler" || fail "the dev overlay adds the crawler"
  printf '%s\n' "$dsvc" | grep -qx playground && fail "playground off by default in dev" || ok "playground off by default in dev"
  (cd "$D" && docker compose config --images 2>/dev/null) | grep -q 'docker.io/dappros/ethora-\(api\|frontend\|xmpp\|ai\|push\|mcp\|uptime\):' \
    && fail "dev still pulls a component image" || ok "dev builds every component image"
  (cd "$D" && docker compose --profile '*' config --format json 2>/dev/null) > "$T/dev.json"
  grep -q '"context": ".*/ethora-backend/services/api"' "$T/dev.json" && ok "dev builds the API from the submodule" || fail "dev builds the API from the submodule"
  grep -qE '^CRAWLER_CALLBACK_SECRET=.+' "$D/.env" && ok "dev-setup.sh generates the crawler secret" || fail "dev-setup.sh generates the crawler secret"
  keep="$(grep -E '^(JWT_SECRET|ADMIN_PASSWORD|CRAWLER_CALLBACK_SECRET)=' "$D/.env")"
  "$D/dev-setup.sh" --modules ai >/dev/null 2>&1
  [ "$keep" = "$(grep -E '^(JWT_SECRET|ADMIN_PASSWORD|CRAWLER_CALLBACK_SECRET)=' "$D/.env")" ] && ok "dev-setup.sh keeps the secrets on a re-run" || fail "dev-setup.sh keeps the secrets on a re-run"
  grep -qx 'COMPOSE_PROFILES=caddy,ai' "$D/.env" && ok "dev-setup.sh flags win over its defaults" || fail "dev-setup.sh flags win over its defaults" "$(grep '^COMPOSE_PROFILES=' "$D/.env")"
  [ "$(grep -c '^COMPOSE_FILE=' "$D/.env")" = 1 ] && ok "dev-setup.sh does not repeat a key" || fail "dev-setup.sh does not repeat a key"
  (cd "$B2" && docker compose config --images 2>/dev/null) | grep -qE 'ethora-(push|playground|mcp|uptime)|coturn|livekit' && fail "a module image is referenced without its profile" || ok "no module image without its profile"
  (cd "$B2" && COMPOSE_PROFILES=caddy,calls docker compose config --quiet) 2>"$T/err" && ok "docker compose config with the calls profile" || fail "docker compose config (calls)" "$(cat "$T/err")"
  (cd "$B2" && COMPOSE_PROFILES=caddy,calls docker compose config --services 2>/dev/null) | grep -cxE 'coturn|livekit' | grep -qx 2 && ok "calls profile adds coturn and livekit" || fail "calls profile services"
  for cf in "$BUNDLE/docker-compose.yml" "$BUNDLE/../docker-compose.coturn.yml"; do
    grep -qF -- '--allowed-peer-ip=$$own' "$cf" && grep -qF -- '--external-ip=$$ip' "$cf" && ok "coturn start command allows its own address as a peer: ${cf#$BUNDLE/}" \
      || fail "coturn start command: ${cf#$BUNDLE/}" "$(grep -n 'allowed-peer-ip\|external-ip' "$cf")"
  done
  (cd "$B2" && COMPOSE_PROFILES=caddy,calls docker compose config 2>/dev/null) > "$T/calls.yml"
  [ "$(grep -cE '^\s+published: ' "$T/calls.yml")" = "148" ] && grep -qE '^\s+target: 7881$' "$T/calls.yml" && ok "calls publishes 3478 (udp, tcp), 49160-49200/udp, 7881/tcp and 50000-50100/udp besides caddy's ports" || fail "calls published ports" "$(grep -cE '^\s+published: ' "$T/calls.yml")"
  (cd "$B2" && COMPOSE_PROFILES=caddy,ai docker compose config 2>/dev/null) | grep -cE '^\s+published: ' | grep -qx 3 && ok "ai profile publishes no port" || fail "ai profile ports"
  S="$T/single"; mkdir -p "$S"; cp "$BUNDLE/single/docker-compose.yml" "$S/"
  printf 'ROOT_DOMAIN=chat.example.com\nADMIN_EMAIL=ops@example.com\n' > "$S/.env"
  (cd "$S" && docker compose config --quiet) 2>"$T/err" && ok "single file validates with a two-line .env" || fail "single file with a two-line .env" "$(cat "$T/err")"
  (cd "$S" && docker compose config --services 2>/dev/null) | grep -qx caddy && ok "single file runs caddy without a profile" || fail "single file caddy"
  (cd "$S" && rm .env && ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com docker compose config 2>/dev/null) | grep -q 'ADMIN_EMAIL: ops@example.com' \
    && ok "single file takes the settings from the environment too (no .env)" || fail "single file without .env"
  if docker image inspect caddy:2.10-alpine >/dev/null 2>&1 || docker pull -q caddy:2.10-alpine >/dev/null 2>&1; then
    for r in r r6 r7 r9 r10 ra ra2 ra3 rm rm3 rc rc2 rco; do
      [ -f "$T/$r/config/caddy/Caddyfile" ] || { skip "Caddyfile $r (not rendered)"; continue; }
      # UPTIME_AUTH_HASH is what the caddy service computes at start.
      docker run --rm -e UPTIME_AUTH_HASH='$2a$14$R7YCCVuwXR.7QaaaaaaaaOaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' -v "$T/$r/config/caddy/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2.10-alpine \
        caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >"$T/cv" 2>&1 \
        && ok "rendered Caddyfile validates ($r)" || fail "Caddyfile $r" "$(tail -n 3 "$T/cv")"
    done
    # Without the ai render there is no file to mount: Docker would create a
    # root-owned directory in its place and the mount would fail.
    if [ -f "$T/ra/config/widget/Caddyfile" ]; then
      docker run --rm -v "$T/ra/config/widget/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2.10-alpine \
        caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >"$T/cv" 2>&1 \
        && ok "widget static server Caddyfile validates" || fail "widget Caddyfile" "$(tail -n 3 "$T/cv")"
    else
      skip "widget Caddyfile (not rendered)"
    fi
  else
    skip "Caddyfile validation (no caddy image)"
  fi
else
  skip "docker compose config / Caddyfile (no Docker)"
fi

echo "# platforms/umbrel and platforms/casaos"
if command -v yq >/dev/null 2>&1 && yq --version 2>/dev/null | grep -qE 'version v?4\.'; then
  P="$BUNDLE/platforms"
  "$P/umbrel/build.sh" --check >/dev/null 2>"$T/u.err" && ok "umbrel package regenerates identically" || fail "umbrel package out of date" "run deploy/compose/platforms/umbrel/build.sh; $(head -c 300 "$T/u.err")"
  "$P/casaos/build.sh" --check >/dev/null 2>"$T/c.err" && ok "casaos app regenerates identically" || fail "casaos app out of date" "run deploy/compose/platforms/casaos/build.sh; $(head -c 300 "$T/c.err")"
  U="$P/umbrel/ethora"
  [ "$(yq '.id' "$U/umbrel-app.yml")" = ethora ] && [ "$(yq '.port' "$U/umbrel-app.yml")" = 8456 ] && [ "$(yq '.deterministicPassword' "$U/umbrel-app.yml")" = true ] \
    && ok "umbrel-app.yml: id, port, deterministic password" || fail "umbrel-app.yml"
  [ "$(yq '.services.app_proxy.environment.APP_HOST' "$U/docker-compose.yml")" = ethora_caddy_1 ] && ok "umbrel app_proxy fronts caddy" || fail "umbrel app_proxy"
  bad="$(yq '.services[] | select(has("image")) | .image' "$U/docker-compose.yml" | grep -vE ':[^@:]+@sha256:([0-9a-f]{64}|PENDING)$' || true)"
  [ -z "$bad" ] && ok "umbrel images pinned as tag@digest" || fail "umbrel images not pinned" "$bad"
  bad="$(yq '.services[] | select(has("volumes")) | .volumes[]' "$U/docker-compose.yml" | grep -vE '^\$\{APP_DATA_DIR\}/data/[a-z-]+:' || true)"
  [ -z "$bad" ] && ok "umbrel volumes are bind mounts under APP_DATA_DIR/data" || fail "umbrel volumes" "$bad"
  for d in $(yq '.services[] | select(has("volumes")) | .volumes[]' "$U/docker-compose.yml" | sed -n 's#^\${APP_DATA_DIR}/data/\([a-z-]*\):.*#\1#p' | sort -u); do
    [ -f "$U/data/$d/.gitkeep" ] || fail "umbrel data/$d/.gitkeep missing"
  done; ok "umbrel bind-mount sources committed (data/*/.gitkeep)"
  grep -q 'PENDING' "$U/docker-compose.yml" && echo "       note: an image is still PENDING in images.env (run platforms/pin-images.sh after the release build)"
  C="$P/casaos/docker-compose.yml"
  for k in id main index port_map icon title category version; do
    [ "$(yq ".[\"x-casaos\"].$k" "$C")" != null ] || fail "casaos x-casaos.$k"
  done; ok "casaos x-casaos has id, main, index, port_map, icon, title, category, version"
  [ "$(yq '.["x-casaos"].main' "$C")" = caddy ] && [ "$(yq '.services.caddy.ports[0].published' "$C")" = "$(yq '.["x-casaos"].port_map' "$C")" ] \
    && ok "casaos main service publishes port_map" || fail "casaos port_map"
  if have_docker; then
    (cd "$P/casaos" && AppID=ethora docker compose config --quiet) 2>"$T/err" && ok "casaos compose validates" || fail "casaos compose" "$(cat "$T/err")"
  fi
else
  skip "umbrel / casaos packages (yq v4 not installed)"
fi

echo "# deploy/cloudron"
CL="$DEPLOY/cloudron"
"$CL/pin.sh" --check >/dev/null 2>"$T/cl.err" && ok "cloudron package pinned to images.env" || fail "cloudron package pins out of date" "run deploy/cloudron/pin.sh"
python3 - "$CL" >"$T/cl.out" 2>&1 <<'PY' && ok "CloudronManifest.json: $(cat "$T/cl.out")" || fail "CloudronManifest.json" "$(cat "$T/cl.out")"
import json, os, re, sys
d = sys.argv[1]; m = json.load(open(os.path.join(d, "CloudronManifest.json")))
for k in ("id", "title", "author", "tagline", "version", "upstreamVersion", "httpPort", "healthCheckPath", "addons", "icon", "description", "postInstallMessage", "changelog"):
    assert k in m, k
assert m["manifestVersion"] == 2 and re.fullmatch(r"\d+\.\d+\.\d+", m["version"]), m["version"]
assert set(m["addons"]) == {"localstorage", "mongodb", "postgresql", "mysql", "redis"}, m["addons"]  # mysql: one release, for the copy
assert m["addons"]["redis"].get("noPassword") is True  # the API has no Redis password
for k in ("icon", "description", "postInstallMessage", "changelog"):
    v = m[k]; assert not v.startswith("file://") or os.path.exists(os.path.join(d, v[7:])), v
png = open(os.path.join(d, "icon.png"), "rb").read(32)
assert png[:8] == b"\x89PNG\r\n\x1a\n" and int.from_bytes(png[16:20], "big") == 256 == int.from_bytes(png[20:24], "big")
print(f"{m['id']} {m['version']} ({m['upstreamVersion']}), port {m['httpPort']}, 256px icon")
PY
bash -n "$CL/start.sh" && ok "start.sh parses" || fail "start.sh syntax"
awk '/^FROM /{n=NR} {l[NR]=$0} END{for(i=n;i<=NR;i++) print l[i]}' "$CL/Dockerfile" | grep -qE "^USER " \
  && fail "final stage sets USER (start.sh runs as root; supervisord drops privileges per program)" || ok "final stage runs start.sh as root"
bad=""; for c in $(sed -n 's/^command=//p' "$CL/supervisor/ethora.conf" | grep -oE '/ethora/scripts/[a-z-]+\.sh' | sort -u); do
  [ -f "$BUNDLE/scripts/${c##*/}" ] || bad="$bad $c"; done
[ -z "$bad" ] && ok "supervisor programs run the bundle's scripts" || fail "supervisor programs name missing scripts:$bad"
grep -rn $'\xe2\x80\x94' "$CL" >/dev/null && fail "em dash in deploy/cloudron" || ok "no em dashes in deploy/cloudron"

echo "# updater (profile updater, update.sh, updater/server.js)"
B3="$T/b3"; cp -r "$BUNDLE" "$B3"; rm -rf "$B3/.env" "$B3/.update"
cfg3() { "$B3/configure.sh" --yes --no-registry-check "$@" >"$T/u.out" 2>"$T/u.err"; }
cfg3 --domain chat.example.com --admin-email ops@example.com \
  && grep -qx 'ETHORA_UPDATER=on' "$B3/.env" && grep -qx 'COMPOSE_PROFILES=caddy,updater' "$B3/.env" \
  && ok "updater on by default" || fail "updater default" "$(grep -E '^(ETHORA_UPDATER|COMPOSE_PROFILES)=' "$B3/.env"; cat "$T/u.err")"
cfg3 --updater && grep -qx 'COMPOSE_PROFILES=caddy,updater' "$B3/.env" && grep -qx 'ETHORA_UPDATER=on' "$B3/.env" \
  && grep -qE '^UPDATER_SECRET=[A-Za-z0-9]{32}$' "$B3/.env" && grep -qx "ETHORA_BUNDLE_DIR=$B3" "$B3/.env" && grep -q '^ETHORA_HOST_ROOT=/' "$B3/.env" \
  && ok "--updater: profile, secret and the host paths it mounts" || fail "--updater" "$(grep -E '^(ETHORA_UPDATER|COMPOSE_PROFILES|ETHORA_BUNDLE_DIR|ETHORA_HOST_ROOT)=' "$B3/.env")"
s1="$(grep '^UPDATER_SECRET=' "$B3/.env")"
printf 'ETHORA_API_IMAGE=docker.io/dappros/ethora-api:2610\nETHORA_XMPP_IMAGE=registry.example.com/mirror/ethora-xmpp:2610\n' >> "$B3/.env"
cfg3 && grep -qx 'COMPOSE_PROFILES=caddy,updater' "$B3/.env" && [ "$(grep '^UPDATER_SECRET=' "$B3/.env")" = "$s1" ] \
  && ok "re-run keeps the updater and its secret" || fail "re-run keeps the updater"
grep -qx 'ETHORA_API_IMAGE=' "$B3/.env" && grep -qx 'ETHORA_XMPP_IMAGE=registry.example.com/mirror/ethora-xmpp:2610' "$B3/.env" \
  && ok "stock image on the line tag emptied (follows ETHORA_TAG), a mirror kept" || fail "image settings" "$(grep -E '^ETHORA_(API|XMPP)_IMAGE=' "$B3/.env")"
cfg3 --no-updater && grep -qx 'COMPOSE_PROFILES=caddy' "$B3/.env" && ok "--no-updater" || fail "--no-updater"
grep -q 'dappros/ethora-api:${ETHORA_TAG:-2610}}' "$BUNDLE/docker-compose.yml" && grep -q 'ethora-updater:2610}' "$BUNDLE/docker-compose.yml" \
  && ok "images follow ETHORA_TAG; the updater follows the line" || fail "ETHORA_TAG in docker-compose.yml"
if [ -d "$T/dist" ]; then
  for p in "caddy,updater:ETHORA_UPDATER_URL=http://updater:8090" "caddy:ETHORA_UPDATER_URL="; do
    o="$T/ur-${p%%:*}"; mkdir -p "$o"
    env -i PATH="$PATH" TMPDIR="$T" TEMPLATES_DIR="$BUNDLE/templates" XMPP_DIST_DIR="$T/dist" CADDYFILE_TEMPLATE="$BUNDLE/Caddyfile" \
      CONFIG_OUT_DIR="$o/config" POSTGRES_INITDB_DIR="$o/initdb" SECRETS_DIR="$o/secrets" ROOT_DOMAIN=chat.example.com ADMIN_EMAIL=ops@example.com \
      COMPOSE_PROFILES="${p%%:*}" UPDATER_SECRET=updsecret sh "$BUNDLE/scripts/render-config.sh" >/dev/null 2>&1
    grep -qx "${p#*:}" "$o/config/api/backend.env" && ok "backend.env with profiles ${p%%:*}: ${p#*:}" || fail "updater URL for ${p%%:*}" "$(grep UPDATER "$o/config/api/backend.env")"
  done
  grep -qx 'ETHORA_UPDATER_SECRET=updsecret' "$T/ur-caddy,updater/config/api/backend.env" && ok "backend.env carries the updater secret" || fail "updater secret in backend.env"
fi
bash -n "$BUNDLE/update.sh" && ok "update.sh parses" || fail "update.sh syntax"
B4="$T/b4"; mkdir -p "$B4"; cp "$BUNDLE/update.sh" "$B4/"
if command -v flock >/dev/null 2>&1; then
  ( cd "$B4" && bash ./update.sh --yes --to 2610.9 >/dev/null 2>&1 ); rc=$?
  [ "$rc" = 1 ] && grep -q '"state":"failed"' "$B4/.update/state.json" && grep -q 'no .env' "$B4/.update/state.json" \
    && ok "update.sh without .env: fails and says so in state.json" || fail "update.sh without .env" "rc=$rc $(cat "$B4/.update/state.json" 2>/dev/null)"
else skip "update.sh run (flock not available)"; fi
if command -v node >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
  port=$(( 20000 + RANDOM % 20000 ))
  ETHORA_BUNDLE_DIR="$B4" UPDATER_SECRET=s3cret UPDATER_IMAGE=x PORT="$port" node "$BUNDLE/updater/server.js" >"$T/upd.log" 2>&1 & upid=$!
  for i in $(seq 1 30); do curl -fsS "http://127.0.0.1:$port/healthz" >/dev/null 2>&1 && break; sleep 0.2; done
  hc() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
  [ "$(hc "http://127.0.0.1:$port/healthz")" = 200 ] && ok "updater: /healthz without a secret" || fail "updater healthz" "$(cat "$T/upd.log")"
  [ "$(hc "http://127.0.0.1:$port/v1/status")" = 401 ] && [ "$(hc -H 'X-Updater-Secret: wrong' "http://127.0.0.1:$port/v1/status")" = 401 ] \
    && ok "updater: 401 without the right secret" || fail "updater auth"
  [ "$(hc -X POST -H 'X-Updater-Secret: s3cret' -d '{"target":"latest"}' "http://127.0.0.1:$port/v1/update")" = 400 ] \
    && [ "$(hc -X POST -H 'X-Updater-Secret: s3cret' -d '{"target":"2610.9","notBefore":"2099-01-01T00:00:00Z"}' "http://127.0.0.1:$port/v1/update")" = 400 ] \
    && ok "updater: rejects a bad target and a far notBefore" || fail "updater validation"
  [ "$(hc -X POST -H 'X-Updater-Secret: s3cret' "http://127.0.0.1:$port/v1/rollback")" = 409 ] && ok "updater: rollback with no previous build is 409" || fail "updater rollback 409"
  kill "$upid" 2>/dev/null; wait "$upid" 2>/dev/null
else skip "updater server (node or curl not available)"; fi
grep -qxF '!deploy/compose/updater/' "$DEPLOY/../.dockerignore" && grep -q 'updater.Dockerfile' "$DEPLOY/../.github/workflows/release-images.yml" \
  && ok "release-images.yml builds ethora-updater (context allowlisted)" || fail "updater image build"

echo "# configure.sh --aws-marketplace (stub IMDS + licence server)"
if command -v python3 >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
  AW="$T/aws"; mkdir -p "$AW"; B5="$T/b5"; cp -r "$BUNDLE" "$B5"; rm -rf "$B5/.env" "$B5/.update"
  printf '{\n  "accountId" : "123456789012",\n  "instanceId" : "i-0abc",\n  "marketplaceProductCodes" : [ "paidcode" ],\n  "region" : "us-east-1"\n}' > "$AW/document.json"
  aport=$(( 20000 + RANDOM % 20000 ))
  python3 "$DEPLOY/scripts/tests/fixtures/aws-stub.py" "$aport" "$AW" & spid=$!
  for i in $(seq 1 30); do curl -s -o /dev/null -X PUT "http://127.0.0.1:$aport/latest/api/token" && break; sleep 0.2; done
  aws_cfg() { ETHORA_IMDS_URL="http://127.0.0.1:$aport" ETHORA_LICENSE_SERVER_URL="http://127.0.0.1:$aport" "$B5/configure.sh" --yes --no-registry-check "$@" >"$T/aw.out" 2>"$T/aw.err"; }
  aws_cfg --domain chat.example.com --admin-email ops@example.com --aws-marketplace \
    && grep -qx 'ETHORA_LICENSE_KEY=ETHORA1.eyJsaWQiOiJBV1MifQ.c2ln' "$B5/.env" && grep -qx 'ETHORA_LICENSE_SOURCE=aws-marketplace' "$B5/.env" \
    && ok "--aws-marketplace: activates and writes the key and the source" || fail "--aws-marketplace activation" "$(cat "$T/aw.err")"
  python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["domain"]=="chat.example.com" and r["email"]=="ops@example.com" and r["signature"]=="c2ln\nbmF0dXJl" and r["pkcs7"].startswith("MIAG")' "$AW/request.json" 2>"$T/aw.py" \
    && ok "activation request: valid JSON, document byte for byte, signature, domain, e-mail" || fail "activation request" "$(cat "$T/aw.py")"
  rm -f "$AW/request.json"
  aws_cfg --domain chat2.example.com && python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["domain"]=="chat2.example.com"' "$AW/request.json" \
    && ok "re-run re-activates (kept in .env) with the new domain" || fail "re-activation on re-run" "$(cat "$T/aw.err")"
  printf '{"instanceId":"i-0abc","marketplaceProductCodes":["other"],"region":"us-east-1"}' > "$AW/document.json"
  kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
  python3 "$DEPLOY/scripts/tests/fixtures/aws-stub.py" "$aport" "$AW" & spid=$!
  for i in $(seq 1 30); do curl -s -o /dev/null -X PUT "http://127.0.0.1:$aport/latest/api/token" && break; sleep 0.2; done
  cp "$B5/.env" "$T/aw.env"
  ! aws_cfg && grep -q 'does not run the paid product' "$T/aw.err" && cmp -s "$B5/.env" "$T/aw.env" \
    && ok "a refused activation stops configure.sh and leaves .env untouched" || fail "refused activation" "$(cat "$T/aw.err")"
  kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
  ETHORA_IMDS_URL="http://127.0.0.1:9" "$B5/configure.sh" --yes --no-registry-check >/dev/null 2>"$T/aw.err"; grep -q 'not look like an EC2 instance' "$T/aw.err" \
    && ok "--aws-marketplace off EC2: a clear error" || fail "off-EC2 error" "$(cat "$T/aw.err")"
  B6="$T/b6"; cp -r "$BUNDLE" "$B6"; rm -rf "$B6/.env" "$B6/.update"
  python3 "$DEPLOY/scripts/tests/fixtures/aws-stub.py" "$aport" "$AW" & spid=$!
  for i in $(seq 1 30); do curl -s -o /dev/null -X PUT "http://127.0.0.1:$aport/latest/api/token" && break; sleep 0.2; done
  ETHORA_IMDS_URL="http://127.0.0.1:$aport" ETHORA_LICENSE_SERVER_URL="http://127.0.0.1:$aport" "$B6/configure.sh" --yes --no-registry-check \
    --domain chat.example.com --admin-email ops@example.com --azure-marketplace >"$T/az.out" 2>"$T/az.err" \
    && grep -qx 'ETHORA_LICENSE_KEY=ETHORA1.eyJsaWQiOiJBWiJ9.c2ln' "$B6/.env" && grep -qx 'ETHORA_LICENSE_SOURCE=azure-marketplace' "$B6/.env" \
    && grep -q 'Azure Marketplace (billed by Azure' "$T/az.out" && ! grep -q 'AWS Marketplace' "$T/az.out" \
    && ok "--azure-marketplace: attested document + nonce to the licence server, key and source written" || fail "--azure-marketplace" "$(cat "$T/az.err")"
  kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
else skip "configure.sh --aws-marketplace (python3 or curl not available)"; fi

echo "# installer compose files publish on loopback only"
for f in docker-compose.enterprise.yml docker-compose.ai.yml docker-compose.uptime.yml; do
  open="$(grep -nE '^\s*-\s*"?(\$\{[A-Z_]+:-[0-9]+\}|[0-9]+):[0-9]+"?\s*$' "$DEPLOY/$f" || true)"
  [ -z "$open" ] && ok "$f: every published port is bound to 127.0.0.1" || fail "$f publishes a port on all interfaces" "$open"
done

echo
echo "passed: $PASS  failed: $FAIL  skipped: $SKIP"
[ "$FAIL" -eq 0 ]
