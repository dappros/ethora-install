#!/usr/bin/env bash
# Ethora.com platform, copyright: Dappros Ltd (c) 2026, all rights reserved
#
# ensure-ejabberd-postgres.sh - ejabberd's PostgreSQL answers, its role has
# the install's password, and its schema is complete.
#
#   1. Waits for the postgres container to answer queries (a first start
#      initialises the data directory before the server listens).
#   2. Checks the ejabberd role's password over TCP, the way ejabberd connects,
#      with the POSTGRES_PASSWORD the container was started with (.deploy.env),
#      and sets it with ALTER USER when it differs. The image applies
#      POSTGRES_PASSWORD on the first start only; a value changed later in
#      .deploy.env would otherwise lock ejabberd out (init error, nginx 502 on
#      /ws and /bosh). Nothing is reinitialised and the password stays inside
#      the container.
#   3. Loads pg.sql when the schema is missing (a data directory initialised
#      without the init script) and creates the Ethora user_rooms table when
#      only that is missing. ejabberd adds its own newer tables itself
#      (update_sql_schema).
#
# Idempotent; called by install.sh and update.sh once postgres is up, safe by
# hand:
#   sudo bash deploy/scripts/ensure-ejabberd-postgres.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
COMPOSE_FILE="$DEPLOY_DIR/docker-compose.enterprise.yml"
SCHEMA_IN_CONTAINER=/docker-entrypoint-initdb.d/01-ejabberd.sql

log() { echo "[$(date +'%Y-%m-%d %H:%M:%S')] [ejabberd-postgres] $*"; }
warn() { echo "[$(date +'%Y-%m-%d %H:%M:%S')] [ejabberd-postgres] [WARN] $*" >&2; }

# shellcheck source=deploy/scripts/load-data-env.sh
source "$SCRIPT_DIR/load-data-env.sh"
ethora_load_data_env "$DEPLOY_DIR" || exit 1

compose() {
  if docker compose version >/dev/null 2>&1; then docker compose "$@"; else docker-compose "$@"; fi
}
# psql inside the container: the local connection is trusted, no password.
psql_in() { compose -f "$COMPOSE_FILE" exec -T postgres psql -v ON_ERROR_STOP=1 -qAt -U ejabberd -d ejabberd "$@"; }
has_table() { [ "$(psql_in -c "SELECT 1 FROM pg_tables WHERE schemaname='public' AND tablename='$1'" 2>/dev/null)" = 1 ]; }

[ -f "$COMPOSE_FILE" ] || { warn "no $COMPOSE_FILE; nothing to do"; exit 0; }
if [ -z "$(compose -f "$COMPOSE_FILE" ps -q postgres 2>/dev/null)" ]; then
  warn "postgres container is not running; skipping (the next update retries)"
  exit 0
fi

# 1. up
for _ in $(seq 1 60); do
  psql_in -c 'SELECT 1' >/dev/null 2>&1 && break
  sleep 2
done
if ! psql_in -c 'SELECT 1' >/dev/null 2>&1; then
  warn "postgres did not answer within 120 s (docker compose -f $COMPOSE_FILE logs postgres)"
  exit 1
fi

# 2. role password
read -r -d '' ROLE_CHECK <<'EOS' || true
pw="${POSTGRES_PASSWORD:-}"
if [ -z "$pw" ] && [ -n "${POSTGRES_PASSWORD_FILE:-}" ]; then pw="$(cat "$POSTGRES_PASSWORD_FILE" 2>/dev/null)"; fi
if [ -z "$pw" ]; then exit 3; fi
if PGPASSWORD="$pw" psql -h 127.0.0.1 -U ejabberd -d ejabberd -qAt -c 'SELECT 1' >/dev/null 2>&1; then exit 0; fi
esc="$(printf '%s' "$pw" | sed "s/'/''/g")"
printf "ALTER USER ejabberd PASSWORD '%s';\n" "$esc" | psql -v ON_ERROR_STOP=1 -q -U ejabberd -d ejabberd >/dev/null 2>&1 && exit 10
exit 1
EOS
compose -f "$COMPOSE_FILE" exec -T postgres sh -c "$ROLE_CHECK"
case $? in
  0) ;;
  10) log "the ejabberd role's password was not the install's POSTGRES_PASSWORD; set it (ALTER USER)" ;;
  3) warn "POSTGRES_PASSWORD is empty in the postgres container; the role password was left as it is" ;;
  *) warn "could not verify or set the ejabberd role's password" ;;
esac

# 3. schema
if ! has_table users; then
  log "no ejabberd schema in the database; loading $SCHEMA_IN_CONTAINER"
  if compose -f "$COMPOSE_FILE" exec -T postgres psql -v ON_ERROR_STOP=1 -q -U ejabberd -d ejabberd -f "$SCHEMA_IN_CONTAINER" >/dev/null; then
    log "schema loaded"
  else
    warn "loading the schema failed (XMPP will not work until it is loaded)"
    exit 1
  fi
elif ! has_table user_rooms; then
  log "creating the Ethora user_rooms table (missing)"
  psql_in -c 'CREATE TABLE user_rooms ("user" text NOT NULL, name text NOT NULL, host text NOT NULL, user_count integer NOT NULL DEFAULT 0); CREATE INDEX i_user_rooms_user ON user_rooms USING btree ("user"); CREATE INDEX i_user_rooms_name_host ON user_rooms USING btree (name, host);' >/dev/null \
    || { warn "creating user_rooms failed"; exit 1; }
fi
log "postgres is up, role password and schema checked"
