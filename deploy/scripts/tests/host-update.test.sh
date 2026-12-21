#!/bin/bash
# Tests for the chat-server config guard in update.sh. Prod, 2026-11-20: the
# ejabberd sync had written the repository default over the rendered config,
# the render died on a .deploy.env that no longer loaded, "|| true" hid it, and
# the recreated chat server could not log in to MySQL for 38 minutes. Covered:
#   - check-deploy-env.sh: .deploy.env must load under set -e
#   - refresh-deploy-env.sh / setup-env.sh: a value with line breaks is refused,
#     the file stays loadable
#   - setup-ejabberd-config.sh: renders a copy of the template and installs it
#     only when it passes its checks
#   - check-ejabberd-config.sh: the default is refused, a rendered file passes
#   - update.sh: wiring (no "|| true" on the render, the checks, the log file)
# Run: bash deploy/scripts/tests/host-update.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
S="$ROOT/deploy/scripts"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
loads() { bash -c 'set -e; source "$1" >/dev/null' _ "$1" 2>/dev/null; }

echo "# scripts parse"
for f in update.sh setup-ejabberd-config.sh refresh-deploy-env.sh setup-env.sh xmpp-from-image.sh check-deploy-env.sh check-ejabberd-config.sh; do
  bash -n "$S/$f" && ok "bash -n $f" || fail "bash -n $f"
done

echo "# check-deploy-env.sh"
good="$T/good.env"; printf 'export A="1"\nexport POSTGRES_PASSWORD="s3cret"\n' > "$good"
bash "$S/check-deploy-env.sh" "$good" >/dev/null 2>&1 && ok "a loadable file passes" || fail "good file"
# The shape prod's file had on 2026-11-20: a multi-line value whose first line
# a later rewrite removed, its tail left behind as bare lines.
bad="$T/bad.env"; printf 'export A="1"\nMIGTAgEAMBMGByqGSM49AgEG\n-----END PRIVATE KEY-----"\nexport B="2"\n' > "$bad"
out="$(bash "$S/check-deploy-env.sh" "$bad" 2>&1)"; rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "does not load" && ok "an unloadable file is refused with exit 1" || fail "bad file" "$out"
echo "$out" | grep -q "command not found" && ok "the shell's own error is shown" || fail "error text" "$out"
! echo "$out" | grep -q "s3cret" && ok "no value is printed" || fail "value printed" "$out"
bash "$S/check-deploy-env.sh" "$T/missing.env" >/dev/null 2>&1; [ $? = 1 ] && ok "a missing file is refused" || fail "missing file"

echo "# refresh-deploy-env.sh: a value with line breaks never reaches .deploy.env"
# The writer functions on their own; the script's yq reads are not needed here.
sed -n '/^escape_env_value()/,/^# Domains/p' "$S/refresh-deploy-env.sh" | tr -d '\r' > "$T/writer.sh"
E="$T/.deploy.env"; printf 'export API_DOMAIN="api.example.com"\nexport POSTGRES_PASSWORD="s3cret"\n' > "$E"
# A PEM-shaped multi-line value. The header is assembled at run time so the
# file never carries a literal key header: sync-ethora-install.yml refuses to
# publish deploy/ when it finds one.
pem_label="PRIVATE KEY"
key_file="$T/key.txt"; printf -- '-----BEGIN %s-----\nMIGTAgEAMBMGByqGSM49AgEG\n-----END %s-----\n' "$pem_label" "$pem_label" > "$key_file"
out="$(ENV_FILE="$E" KEYF="$key_file" bash -c '
  source "$1"; k="$(cat "$KEYF")"
  force_update_env_var APPLE_SIGNIN_PRIVATE_KEY "$k"
  force_update_env_var APPLE_SIGNIN_PRIVATE_KEY "$k"
  force_update_env_var API_DOMAIN "api2.example.com"' _ "$T/writer.sh" 2>&1)"
echo "$out" | grep -q "line breaks" && ok "the multi-line value is refused with a message" || fail "refusal message" "$out"
loads "$E" && ok ".deploy.env still loads after two refreshes" || fail "file loadable" "$(cat "$E")"
grep -q '^export API_DOMAIN="api2.example.com"$' "$E" && ok "a normal value is still written" || fail "normal write" "$(cat "$E")"
! grep -q 'APPLE_SIGNIN_PRIVATE_KEY' "$E" && ok "the refused key is not in the file" || fail "refused key absent"
grep -q '^export POSTGRES_PASSWORD="s3cret"$' "$E" && ok "other keys kept" || fail "other keys"

echo "# setup-env.sh: the same guard in persist_env_var"
sed -n '/^persist_env_var()/,/^}/p' "$S/setup-env.sh" | tr -d '\r' > "$T/persist.sh"
printf 'export API_DOMAIN="api.example.com"\n' > "$E"
out="$(ENV_FILE="$E" KEYF="$key_file" bash -c 'source "$1"; persist_env_var SOME_KEY "$(cat "$KEYF")"; persist_env_var OTHER_KEY "fine"' _ "$T/persist.sh" 2>&1)"
echo "$out" | grep -q "line breaks" && loads "$E" && grep -q '^export OTHER_KEY="fine"$' "$E" && ! grep -q SOME_KEY "$E" \
  && ok "refused, file loadable, the next key written" || fail "persist_env_var guard" "$out; $(cat "$E")"

echo "# setup-env.sh: POSTGRES_PASSWORD on an install from before PostgreSQL (none in .deploy.env yet)"
sed -n '/^# --- POSTGRES_PASSWORD (begin) ---/,/^# --- POSTGRES_PASSWORD (end) ---/p' "$S/setup-env.sh" | tr -d '\r' > "$T/pgpw.sh"
[ -s "$T/pgpw.sh" ] && ok "the POSTGRES_PASSWORD block is in setup-env.sh" || fail "POSTGRES_PASSWORD block missing"
PE="$T/pgpw.env"; PY="$T/pgpw-deploy.yml"
pgpw() { bash -c 'source "$1"; log() { :; }; source "$2"; printf "%s" "${POSTGRES_PASSWORD:-}"' _ "$T/persist.sh" "$T/pgpw.sh" 2>/dev/null; }
printf 'export API_DOMAIN="api.example.com"\n' > "$PE"; printf 'databases:\n  postgres:\n    port: 5432\n' > "$PY"
pw="$(env -u POSTGRES_PASSWORD ENV_FILE="$PE" CONFIG_FILE="$PY" bash -c "$(declare -f pgpw); T='$T'; pgpw")"
[ "${#pw}" = 48 ] && grep -q "^export POSTGRES_PASSWORD=\"$pw\"\$" "$PE" && grep -q '^export API_DOMAIN="api.example.com"$' "$PE" \
  && ok "generated (48 hex chars) and persisted next to the other keys" || fail "generated and persisted" "pw='$pw'; $(cat "$PE")"
pw2="$(ENV_FILE="$PE" CONFIG_FILE="$PY" POSTGRES_PASSWORD="$pw" bash -c "$(declare -f pgpw); T='$T'; pgpw")"
[ "$pw2" = "$pw" ] && [ "$(grep -c '^export POSTGRES_PASSWORD=' "$PE")" = 1 ] && ok "a value already in the env is kept, one line in the file" || fail "kept" "pw2='$pw2'; $(cat "$PE")"
if command -v yq >/dev/null 2>&1; then
  printf 'databases:\n  postgres:\n    password: from-deploy-yml\n' > "$PY"
  pw3="$(env -u POSTGRES_PASSWORD ENV_FILE="$PE" CONFIG_FILE="$PY" bash -c "$(declare -f pgpw); T='$T'; pgpw")"
  [ "$pw3" = "from-deploy-yml" ] && grep -q '^export POSTGRES_PASSWORD="from-deploy-yml"$' "$PE" && ok "databases.postgres.password from deploy.yml wins over generating" || fail "deploy.yml password" "pw3='$pw3'; $(cat "$PE")"
else echo "  skip databases.postgres.password from deploy.yml (yq not available)"; fi

echo "# setup-ejabberd-config.sh renders a copy of the template and installs it only when it passes"
D="$T/install"; mkdir -p "$D/deploy/scripts" "$D/ejabberd-docker/docker"
cp "$S/setup-ejabberd-config.sh" "$S/check-deploy-env.sh" "$S/check-ejabberd-config.sh" "$S/load-data-env.sh" "$S/refresh-deploy-env.sh" "$D/deploy/scripts/"
tpl="$T/ejabberd-prod.template.yml"
printf 'hosts:\n  - xmpp.ethoradev.com\n\nauth_method: [sql]\nsql_type: pgsql\nsql_server: "postgres"\nsql_port: 5432\nsql_database: "ejabberd"\nsql_username: "ejabberd"\nsql_password: "ejabberd"\n' > "$tpl"
live="$D/ejabberd-docker/docker/ejabberd-prod.yml"
printf 'hosts:\n  - xmpp.test.example\n\nauth_method: [sql, jwt, anonymous]\nsql_password: "old-pw"\n# rendered earlier\n' > "$live"; chmod 644 "$live"
write_env() { printf 'export API_DOMAIN="api.test.example"\nexport XMPP_DOMAIN="xmpp.test.example"\nexport POSTGRES_PASSWORD="%s"\nexport EJABBERD_CONFIG_NAME="ejabberd-prod.yml"\nexport DATA_DIR="%s/data"\n' "$1" "$T" > "$D/deploy/.deploy.env"; }
write_env "pw-123"
out="$(EJABBERD_CONFIG_TEMPLATE="$tpl" bash "$D/deploy/scripts/setup-ejabberd-config.sh" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "render from the template succeeds" || fail "render rc=$rc" "$out"
grep -q '^  - xmpp.test.example$' "$live" && grep -q '^sql_password: "pw-123"$' "$live" && ! grep -q 'rendered earlier' "$live" \
  && ok "the live file is the rendered template" || fail "live content" "$(cat "$live")"
[ "$(stat -c %a "$live")" = 644 ] && ok "mode of the live file kept (644)" || fail "mode" "$(stat -c %a "$live")"
! ls "$D"/ejabberd-docker/docker/*.render.* >/dev/null 2>&1 && ok "no render temp file left" || fail "temp left"
grep -q 'xmpp.ethoradev.com' "$tpl" && grep -q 'sql_password: "ejabberd"' "$tpl" && ok "the template itself is untouched" || fail "template changed"

cp "$live" "$T/live.before"
# No PostgreSQL password to put in: the result still carries the template's and is refused.
write_env ""
out="$(EJABBERD_CONFIG_TEMPLATE="$tpl" bash "$D/deploy/scripts/setup-ejabberd-config.sh" 2>&1)"; rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "left as it was" && ok "a result still on the default password is refused" || fail "refuse default" "$out"
cmp -s "$live" "$T/live.before" && ok "the live file was not touched" || fail "live changed"
! ls "$D"/ejabberd-docker/docker/*.render.* >/dev/null 2>&1 && ok "no temp left after the refusal" || fail "temp left 2"

# An unloadable .deploy.env stops the render before anything is rendered.
printf 'export XMPP_DOMAIN="xmpp.test.example"\nMIGTAgEAMBMGByqGSM49AgEG\n' > "$D/deploy/.deploy.env"
out="$(EJABBERD_CONFIG_TEMPLATE="$tpl" bash "$D/deploy/scripts/setup-ejabberd-config.sh" 2>&1)"; rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "does not load" && ok "an unloadable .deploy.env fails the render loudly" || fail "env fail" "$out"
cmp -s "$live" "$T/live.before" && ok "live file untouched" || fail "live changed 2"

# Without a template the live file is rendered in place, as install.sh does.
write_env "pw-456"
out="$(bash "$D/deploy/scripts/setup-ejabberd-config.sh" 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q '^sql_password: "pw-456"$' "$live" && ok "in-place render still works" || fail "in-place" "$out"

echo "# check-ejabberd-config.sh"
out="$(XMPP_DOMAIN=xmpp.test.example POSTGRES_PASSWORD=pw-456 bash "$S/check-ejabberd-config.sh" "$tpl" "$tpl" 2>&1)"; rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "sql_password" && echo "$out" | grep -q "hosts" && ok "the repository default is refused (password and host)" || fail "default refused" "$out"
XMPP_DOMAIN=xmpp.test.example POSTGRES_PASSWORD=pw-456 bash "$S/check-ejabberd-config.sh" "$live" "$tpl" >/dev/null 2>&1 && ok "the rendered file passes" || fail "rendered passes"
out="$(XMPP_DOMAIN=xmpp.test.example POSTGRES_PASSWORD=other bash "$S/check-ejabberd-config.sh" "$live" 2>&1)"; rc=$?
[ "$rc" = 1 ] && ! echo "$out" | grep -q "other" && ! echo "$out" | grep -q "pw-456" && ok "a wrong password is refused without printing any password" || fail "no secrets" "$out"
XMPP_DOMAIN=xmpp.test.example bash "$S/check-ejabberd-config.sh" "$T/nope.yml" >/dev/null 2>&1; [ $? = 1 ] && ok "a missing config is refused" || fail "missing cfg"
XMPP_DOMAIN=xmpp.test.example bash "$S/check-ejabberd-config.sh" "$live" >/dev/null 2>&1 && ok "without POSTGRES_PASSWORD only the host is checked" || fail "host only"
printf 'hosts:\n  - xmpp.test.example\n\nsql_type: mysql\nsql_password: "pw-456"\n' > "$T/mysql.yml"
out="$(XMPP_DOMAIN=xmpp.test.example POSTGRES_PASSWORD=pw-456 bash "$S/check-ejabberd-config.sh" "$T/mysql.yml" 2>&1)"; rc=$?
[ "$rc" = 1 ] && echo "$out" | grep -q "sql_type" && ok "a config still on MySQL (sql_type) is refused" || fail "sql_type refused" "$out"

echo "# update.sh wiring"
U="$S/update.sh"
! grep -q 'setup-ejabberd-config.sh" || true' "$U" && ok "the render is no longer behind || true" || fail "|| true still there"
grep -q 'check-deploy-env.sh" "\$ENV_FILE" || exit 1' "$U" && ok ".deploy.env is checked after setup-env.sh" || fail "env check wiring"
grep -q 'check-ejabberd-config.sh' "$U" && ok "the rendered config is checked" || fail "config check wiring"
grep -q 'docker/sitecert.pem,docker/\${EJABBERD_CONFIG_NAME}' "$U" && ok "the live ejabberd config is excluded from the sync" || fail "sync exclude"
grep -q 'ETHORA_UPDATE_LOG' "$U" && grep -q 'tee -a "\$ETHORA_UPDATE_LOG"' "$U" && ok "every run is written to a log file" || fail "log wiring"
grep -q 'ETHORA_UPDATE_TTY' "$U" && ! grep -q 'elif \[ -t 0 \] && \[ -t 1 \]; then' "$U" && ok "the prune prompt uses the remembered tty state" || fail "prune prompt tty"
env_chk=$(grep -n 'check-deploy-env.sh" "\$ENV_FILE"' "$U" | tail -1 | cut -d: -f1); setup_env=$(grep -n 'scripts/setup-env.sh"$' "$U" | head -1 | cut -d: -f1)
[ -n "$env_chk" ] && [ -n "$setup_env" ] && [ "$env_chk" -gt "$setup_env" ] && [ $((env_chk - setup_env)) -lt 12 ] && ok ".deploy.env check right after setup-env.sh" || fail "env check position" "check at $env_chk, setup-env at $setup_env"
cfg_chk=$(grep -n 'check-ejabberd-config.sh' "$U" | head -1 | cut -d: -f1); docker_up=$(grep -n 'Starting/refreshing docker services' "$U" | head -1 | cut -d: -f1)
[ -n "$cfg_chk" ] && [ -n "$docker_up" ] && [ "$cfg_chk" -lt "$docker_up" ] && ok "config check runs before docker services are refreshed" || fail "order" "check at $cfg_chk, docker at $docker_up"

echo "# xmpp-from-image.sh keeps the live config when asked for the template"
grep -q 'EJABBERD_CONFIG_TEMPLATE_OUT' "$S/xmpp-from-image.sh" && ok "template hand-over present" || fail "xmpp-from-image"

echo "# setup-node-services.sh: pm2 logs get a logrotate entry (daily or 200 MB, copytruncate)"
# The function up to its call line (the logrotate stanza inside it has its
# own "}" line, so the usual "up to ^}" range would cut it short).
sed -n '/^ensure_pm2_logrotate()/,/^ensure_pm2_logrotate$/p' "$S/setup-node-services.sh" | tr -d '\r' > "$T/logrotate.sh"
[ -s "$T/logrotate.sh" ] && bash -n "$T/logrotate.sh" && ok "ensure_pm2_logrotate parses" || fail "function missing or broken"
mkdir -p "$T/lr"
out="$(HOME="$T/home" SUDO_USER= ETHORA_LOGROTATE_CONF="$T/lr/ethora-pm2" bash -c '
  log() { echo "[log] $*"; }; warn() { echo "[warn] $*"; }; logrotate() { :; }
  source "$1"; ensure_pm2_logrotate' _ "$T/logrotate.sh" 2>&1)"
[ -f "$T/lr/ethora-pm2" ] && ok "the logrotate file is written" || fail "no file" "$out"
# The deploy user's home as the function resolves it (tilde expansion of the
# current user, like ensure_pm2_startup), not $HOME.
exp_home="$(eval echo "~$(id -un)" 2>/dev/null)"; [ -n "$exp_home" ] && [ "$exp_home" != "~$(id -un)" ] || exp_home="$T/home"
grep -q "^$exp_home/.pm2/logs/\*.log $exp_home/.pm2/pm2.log {" "$T/lr/ethora-pm2" && ok "it covers the deploy user's pm2 logs" || fail "paths" "$(cat "$T/lr/ethora-pm2")"
for d in 'su ' 'daily' 'maxsize 200M' 'rotate 14' 'copytruncate' 'compress' 'delaycompress' 'missingok' 'notifempty'; do
  grep -q "^    $d" "$T/lr/ethora-pm2" || fail "directive $d missing"
done
grep -q "^    copytruncate" "$T/lr/ethora-pm2" && ok "the live file is truncated in place, not moved from under pm2 and Vector" || true
[ "$(echo "$out" | grep -c 'log rotation written')" = 1 ] && ok "a second run with the same content writes nothing" || fail "idempotence" "$out"
grep -q 'ensure_pm2_logrotate$' "$S/setup-node-services.sh" && ok "it runs on every install and update" || fail "not called"

echo "# setup-node-services.sh: every pm2 service starts with a heap cap and a restart limit (DPP-881)"
sed -n '/^node_caps()/,/^}/p' "$S/setup-node-services.sh" | tr -d '\r' > "$T/node_caps.sh"
[ -s "$T/node_caps.sh" ] && bash -n "$T/node_caps.sh" && ok "node_caps parses" || fail "function missing or broken"
caps() { bash -c 'source "$1"; shift; node_caps "$@"' _ "$T/node_caps.sh" "$@"; }
[ "$(caps backend)" = "--max-memory-restart 1024M --node-args=--max-old-space-size=768" ] && ok "backend: 768 MB heap, restart past 1024 MB" || fail "backend caps" "$(caps backend)"
[ "$(caps push-worker)" = "--max-memory-restart 256M --node-args=--max-old-space-size=192" ] && ok "push-worker: 192 MB heap, restart past 256 MB" || fail "push-worker caps" "$(caps push-worker)"
[ -z "$(caps frontend)" ] && ok "a service outside the table gets no flags" || fail "unknown service" "$(caps frontend)"
[ "$(ETHORA_BACKEND_JOBS_HEAP_MB=512 ETHORA_BACKEND_JOBS_RESTART_MB=700 caps backend-jobs)" = "--max-memory-restart 700M --node-args=--max-old-space-size=512" ] \
  && ok "ETHORA_<SERVICE>_HEAP_MB / _RESTART_MB from .deploy.env override the table" || fail "override" "$(ETHORA_BACKEND_JOBS_HEAP_MB=512 ETHORA_BACKEND_JOBS_RESTART_MB=700 caps backend-jobs)"
[ "$(ETHORA_BACKEND_HEAP_MB=lots ETHORA_BACKEND_RESTART_MB= caps backend)" = "$(caps backend)" ] && ok "a non-numeric or empty override is ignored" || fail "bad override"
for svc in backend backend-jobs backend-bc-worker push push-worker ai-service mcp; do
  grep -qF -- "--name $svc \$(node_caps $svc) --time --update-env" "$S/setup-node-services.sh" || fail "$svc starts without node_caps"
done; ok "backend, jobs, bc-worker, push, push-worker, ai-service and mcp start with their caps"
grep -qF -- 'pm2 start index.js --name docs-parse $(node_caps docs-parse)' "$S/setup-node-services.sh" && ok "the docs-parse fallback start carries its caps (the ecosystem file has its own)" || fail "docs-parse fallback"

echo "# install.sh / update.sh: vm.swappiness is managed through /etc/sysctl.d (DPP-880)"
sed -n '/^ensure_swappiness()/,/^}/p' "$S/update.sh" | tr -d '\r' > "$T/swappiness.sh"
[ -s "$T/swappiness.sh" ] && bash -n "$T/swappiness.sh" && ok "ensure_swappiness parses" || fail "function missing or broken"
# install.sh carries the same function, indented like the rest of that file.
diff <(sed 's/^[[:space:]]*//' "$T/swappiness.sh") <(sed -n '/^ensure_swappiness()/,/^}/p' "$S/install.sh" | tr -d '\r' | sed 's/^[[:space:]]*//') >/dev/null \
  && ok "install.sh has the same function" || fail "install.sh and update.sh differ"
mkdir -p "$T/sysctl.d" "$T/bin"
# A sysctl that keeps its value in a file and counts the writes.
printf '#!/bin/bash\ncase "$*" in\n  "-n vm.swappiness") cat "$SYSCTL_STATE" ;;\n  "-q -w vm.swappiness="*) v="$*"; echo "${v##*=}" > "$SYSCTL_STATE"; echo w >> "$SYSCTL_CALLS" ;;\n  *) exit 1 ;;\nesac\n' > "$T/bin/sysctl"
chmod +x "$T/bin/sysctl"; echo 60 > "$T/state"; : > "$T/calls"
sw() { PATH="$T/bin:$PATH" SYSCTL_STATE="$T/state" SYSCTL_CALLS="$T/calls" ETHORA_SYSCTL_D="${ETHORA_SYSCTL_D:-$T/sysctl.d}" bash -c 'log() { echo "[log] $*"; }; warn() { echo "[warn] $*"; }; source "$1"; ensure_swappiness' _ "$T/swappiness.sh" 2>&1; }
conf="$T/sysctl.d/99-ethora-swappiness.conf"
out="$(sw)"
grep -qx 'vm.swappiness = 10' "$conf" 2>/dev/null && ok "99-ethora-swappiness.conf written with 10" || fail "conf" "$out; $(cat "$conf" 2>/dev/null)"
[ "$(cat "$T/state")" = 10 ] && [ "$(grep -c . "$T/calls")" = 1 ] && echo "$out" | grep -q '60 -> 10' && ok "applied at once and logged" || fail "sysctl -w" "$out"
out="$(sw)"
[ "$(grep -c . "$T/calls")" = 1 ] && ! echo "$out" | grep -q 'written' && ok "a second run changes nothing" || fail "idempotence" "$out"
out="$(ETHORA_SWAPPINESS=30 sw)"
grep -qx 'vm.swappiness = 30' "$conf" && [ "$(cat "$T/state")" = 30 ] && ok "ETHORA_SWAPPINESS=30 picks another value" || fail "other value" "$out; $(cat "$conf")"
out="$(ETHORA_SWAPPINESS=keep sw)"
grep -qx 'vm.swappiness = 30' "$conf" && [ "$(cat "$T/state")" = 30 ] && echo "$out" | grep -q 'keep' && ok "ETHORA_SWAPPINESS=keep leaves everything alone" || fail "keep" "$out"
out="$(ETHORA_SWAPPINESS=lots sw)"
echo "$out" | grep -q '0 to 200' && [ "$(cat "$T/state")" = 30 ] && grep -qx 'vm.swappiness = 30' "$conf" && ok "a bad value warns and changes nothing" || fail "bad value" "$out"
out="$(ETHORA_SYSCTL_D="$T/absent" sw)"
echo "$out" | grep -q 'not found' && [ "$(cat "$T/state")" = 30 ] && ok "no /etc/sysctl.d: a warning, nothing else" || fail "missing dir" "$out"
grep -q '^ensure_swappiness$' "$S/update.sh" && grep -q '^    ensure_swappiness$' "$S/install.sh" && ok "it runs on every install and update" || fail "not called"

echo "# docker-compose.enterprise.yml: the crawler container has a memory limit next to its CPU cap (DPP-880)"
awk '/^  crawler:/{f=1} f && /^  [a-z]/ && !/^  crawler:/{f=0} f' "$ROOT/deploy/docker-compose.enterprise.yml" | tr -d '\r' > "$T/crawler.yml"
grep -q '^    mem_limit: \${CRAWLER_MEM_LIMIT:-1g}$' "$T/crawler.yml" && ok "crawler: mem_limit 1g, CRAWLER_MEM_LIMIT overrides" || fail "crawler mem_limit" "$(grep -n 'mem_limit\|cpus' "$T/crawler.yml")"
grep -q '^    cpus: \${CRAWLER_CPUS:-1.0}$' "$T/crawler.yml" && ok "crawler: the one-core cap is still there" || fail "crawler cpus"

echo "# setup-node-services.sh: the backend is built in a copy and swapped in only after success (DPP-880)"
N="$S/setup-node-services.sh"
sed -n '/^build_backend_into_copy()/,/^}/p' "$N" | tr -d '\r' > "$T/build.sh"
[ -s "$T/build.sh" ] && bash -n "$T/build.sh" && ok "build_backend_into_copy parses" || fail "build function missing or broken"
A="$T/api"; mkdir -p "$A/src" "$A/tools" "$A/node_modules/dep" "$A/dist/src" "$A/dist/uploads"
printf '{"name":"api"}\n' > "$A/package.json"; echo v1 > "$A/BUILD_TAG"; echo 'export {}' > "$A/src/app.ts"; echo "SECRET=1" > "$A/.env"
echo old > "$A/dist/src/app.js"; echo keep > "$A/dist/uploads/keep.bin"
# The package's own build, as the real one: empties dist and compiles into it.
mkdir -p "$T/npmbin"
printf '#!/bin/bash\nif [ "$1 $2" = "run build" ]; then\n  rm -rf dist; mkdir -p dist/src dist/uploads\n  echo "built-$(cat BUILD_TAG)" > dist/src/app.js; cp package.json dist/package.json\n  [ -f "$NPM_FAIL_FLAG" ] && exit 7\n  exit 0\nfi\nexit 1\n' > "$T/npmbin/npm"
chmod +x "$T/npmbin/npm"
build() { PATH="$T/npmbin:$PATH" NPM_FAIL_FLAG="$T/npm-fail" SUDO_USER= bash -c 'log() { echo "[log] $*"; }; warn() { echo "[warn] $*"; }; run_as_deploy_user() { bash -c "$1"; }; source "$1"; build_backend_into_copy "$2"' _ "$T/build.sh" "$1" 2>&1; echo "rc=$?"; }
out="$(build "$A")"
echo "$out" | grep -q 'rc=0' && [ "$(cat "$A/dist/src/app.js")" = built-v1 ] && ok "a successful build replaces dist" || fail "success" "$out"
[ "$(cat "$A/dist/uploads/keep.bin" 2>/dev/null)" = keep ] && ok "dist/uploads (where the backend writes uploads) is carried over" || fail "uploads" "$(ls -R "$A/dist" 2>/dev/null | head)"
[ "$(cat "$A/.ethora_deploy/dist.prev/src/app.js" 2>/dev/null)" = old ] && ok "the previous dist is kept once as .ethora_deploy/dist.prev" || fail "prev" "$out"
[ ! -e "$A/.ethora_deploy/build/dist" ] && [ -e "$A/.ethora_deploy/build/node_modules" ] && [ -f "$A/.ethora_deploy/build/src/app.ts" ] && [ ! -e "$A/.ethora_deploy/build/.env" ] \
  && ok "the copy holds the sources and node_modules, not .env; its dist moved out" || fail "copy" "$(ls -a "$A/.ethora_deploy/build" 2>/dev/null)"
echo v2 > "$A/BUILD_TAG"; : > "$T/npm-fail"
out="$(build "$A")"
echo "$out" | grep -q 'rc=7' && [ "$(cat "$A/dist/src/app.js")" = built-v1 ] && [ "$(cat "$A/dist/uploads/keep.bin")" = keep ] && [ "$(cat "$A/.ethora_deploy/dist.prev/src/app.js")" = old ] \
  && ok "a failed build (exit 7) leaves the live dist, uploads and dist.prev untouched" || fail "failure" "$out"
rm -f "$T/npm-fail"
out="$(build "$A")"
[ "$(cat "$A/dist/src/app.js")" = built-v2 ] && [ "$(cat "$A/.ethora_deploy/dist.prev/src/app.js")" = built-v1 ] && [ "$(cat "$A/dist/uploads/keep.bin")" = keep ] \
  && ok "the next successful build swaps again, uploads still there" || fail "second build" "$out"
rm -f "$A/src/app.ts"; out="$(build "$A")"
[ ! -e "$A/.ethora_deploy/build/src/app.ts" ] && ok "a file deleted from the sources is gone from the copy too" || fail "stale source" "$(ls "$A/.ethora_deploy/build/src")"
B="$T/api-fresh"; mkdir -p "$B/src" "$B/node_modules"; printf '{}\n' > "$B/package.json"; echo v1 > "$B/BUILD_TAG"
out="$(build "$B")"
[ "$(cat "$B/dist/src/app.js" 2>/dev/null)" = built-v1 ] && [ ! -e "$B/.ethora_deploy/dist.prev" ] && ok "a first build with no dist yet just puts it in place" || fail "first build" "$out"

echo "# setup-node-services.sh: memory check before the backend build"
sed -n '/^ensure_build_headroom()/,/^}/p' "$N" | tr -d '\r' > "$T/headroom.sh"
[ -s "$T/headroom.sh" ] && bash -n "$T/headroom.sh" && ok "ensure_build_headroom parses" || fail "headroom function missing or broken"
mi() { printf 'MemTotal:        3924000 kB\nMemAvailable:    %d kB\nSwapTotal:       8388608 kB\nSwapFree:        %d kB\n' "$1" "$2" > "$T/meminfo"; }
hr() { ETHORA_MEMINFO="$T/meminfo" bash -c 'log() { echo "[log] $*"; }; warn() { echo "[warn] $*"; }; error() { echo "[ERROR] $*" >&2; exit 1; }; source "$1"; ensure_build_headroom backend 2048' _ "$T/headroom.sh" 2>&1; echo "rc=$?"; }
mi $((851*1024)) $((4751*1024))
out="$(hr)"; echo "$out" | grep -q 'rc=0' && ! echo "$out" | grep -qi 'warn\|ERROR' && echo "$out" | grep -q '= 5602 MB' && ok "QA-like headroom (5.6 GB): one log line with the numbers, no warning" || fail "plenty" "$out"
mi $((900*1024)) $((1400*1024))
out="$(hr)"; echo "$out" | grep -q 'rc=0' && echo "$out" | grep -q 'tight' && ok "between the heap and heap + 512 MB: a warning, the build goes on" || fail "tight" "$out"
mi $((500*1024)) $((600*1024))
out="$(hr)"; echo "$out" | grep -q 'rc=1' && echo "$out" | grep -q 'Not enough memory' && echo "$out" | grep -q 'ETHORA_SKIP_MEMORY_CHECK' && ok "below the heap: stops with the numbers and the way out" || fail "short" "$out"
out="$(ETHORA_SKIP_MEMORY_CHECK=true hr)"; echo "$out" | grep -q 'rc=0' && echo "$out" | grep -q 'building anyway' && ok "ETHORA_SKIP_MEMORY_CHECK=true: a warning, the build goes on" || fail "skip" "$out"
printf 'MemTotal: 1 kB\n' > "$T/meminfo"; out="$(hr)"; echo "$out" | grep -q 'rc=0' && echo "$out" | grep -q 'unknown' && ok "no MemAvailable: logged as unknown, the build goes on" || fail "unknown" "$out"

echo "# setup-node-services.sh: wiring of the backend build"
grep -q 'needs_project_build "backend" "\$BACKEND_API_DIR" "\$BACKEND_API_DIR/dist"; then' "$N" && ok "the backend build stamp no longer includes .env (pm2 restarts apply config either way)" || fail "backend stamp"
grep -q 'needs_project_build "frontend" "\$FRONTEND_DIR" "\$FRONTEND_DIR/dist" "\$FRONTEND_DIR/.env"' "$N" && ok "the frontend stamp keeps its .env (VITE values are baked in at build time)" || fail "frontend stamp"
grep -q '^    ensure_build_headroom backend "\$NODE_BUILD_MAX_OLD_SPACE_MB"$' "$N" && grep -q '^    build_backend_into_copy "\$BACKEND_API_DIR"$' "$N" && ok "the backend build runs the memory check, then the copy build" || fail "wiring"
! grep -q 'cd \\"\$BACKEND_API_DIR\\" && NODE_OPTIONS=' "$N" && ok "no in-place backend build is left" || fail "in-place build still there"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
