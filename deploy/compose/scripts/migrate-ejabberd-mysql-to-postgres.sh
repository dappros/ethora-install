#!/usr/bin/env bash
# Ethora.com platform, copyright: Dappros Ltd (c) 2026, all rights reserved
#
# migrate-ejabberd-mysql-to-postgres.sh - copy ejabberd's database from the
# MySQL server earlier releases ran into the PostgreSQL server this release
# runs. Once per install: the host installer's update.sh runs it when it finds
# MySQL data and a PostgreSQL not yet marked as migrated; the compose bundle and
# the Helm chart run it on every start as the postgres-migrate one-shot (local
# mode, from the ethora-compose-init image), which ends at once afterwards.
#
# How: xmpp is stopped (the copy is the only downtime), then every table of
# the PostgreSQL schema that MySQL also has is streamed, table by table:
#   mysql --batch --raw  SELECT <columns, escaped for COPY>  |  psql \copy FROM stdin
# The column list of a table is the intersection of both schemas (ejabberd's
# MySQL schema grew apart from the PostgreSQL one over the years): a column
# MySQL never had gets its PostgreSQL default, or a constant from
# REQUIRED_DEFAULTS when it has none. Sequences are set past the copied
# maximums and the row count of every table is compared before the result is
# accepted. Runtime tables (sessions, routes, online rooms, BOSH, proxy65) and
# schema_version are not copied: ejabberd rebuilds them.
#
# The MySQL data is only read, so a rollback to the previous release runs on
# it untouched. A failed or interrupted copy leaves PostgreSQL unmarked: the
# next run drops its schema, loads pg.sql again and copies again. Success is
# recorded in PostgreSQL itself (table ethora_migrations), so no marker on
# disk can go out of step with the data.
#
# Reaching the two servers:
#   --compose-file FILE   host installer: docker compose -f FILE, services
#                         mysql (profile mysql-migration) and postgres
#   --compose-dir DIR     compose bundle: docker compose run in DIR
#   (neither)             local mode: mysql (or mariadb) and psql on PATH,
#                         connection settings from the clients' environment
#                         (MYSQL_HOST, MYSQL_TCP_PORT, MYSQL_PWD; PGHOST, PGPORT,
#                         PGUSER, PGPASSWORD, PGDATABASE); xmpp must not run;
#                         TLS to MySQL is off (same network; MariaDB's client
#                         would refuse MySQL's self-signed certificate)
# In the compose modes the script also starts mysql, stops xmpp, and removes
# the mysql container when done; the caller brings xmpp back (compose up).
#
# Options:
#   --mysql-data DIR      nothing to do unless DIR holds the MySQL database (the
#                         server's data directory, or the volume mounted read-only)
#   --mysql-volume NAME   compose-dir mode: nothing to do unless the volume exists
#   --mysql-user USER     MySQL user (default root)
#   --mysql-db NAME       MySQL database (default ejabberd_db)
#   --pg-user / --pg-db   PostgreSQL role and database (default ejabberd, both)
#   --schema FILE         pg.sql, loaded again before a retry; default in the
#                         compose modes: /docker-entrypoint-initdb.d/01-ejabberd.sql
#                         inside the postgres container
#   --force               copy again although PostgreSQL is marked as migrated
#                         (after a rollback that wrote to MySQL for a while)
#   --keep-mysql          leave the mysql container as it is afterwards
#   --dry-run             report what would be copied, change nothing
#
# Exit codes: 0 done or nothing to do, 1 failed (xmpp left stopped in the
# compose modes: run update.sh again, or roll back), 2 usage.
set -uo pipefail

MODE=local; COMPOSE_FILE=""; COMPOSE_DIR=""
MYSQL_DATA=""; MYSQL_VOLUME=""; MYSQL_USER=root; MYSQL_DB=ejabberd_db
MYSQL_SERVICE=mysql; PG_SERVICE=postgres; PG_USER=ejabberd; PG_DB=ejabberd
SCHEMA=""; FORCE=false; KEEP_MYSQL=false; DRY_RUN=false
MARKER=mysql_to_postgres
# Tables ejabberd fills at run time, and the two bookkeeping tables.
SKIP_TABLES="sm route bosh proxy65 muc_online_room muc_online_users schema_version ethora_migrations"
# PostgreSQL NOT NULL columns without a default that ejabberd's MySQL schema
# never had: 0 = plain (SCRAM or password) account, false = subscription not
# pre-approved; the values ejabberd itself writes for every row.
REQUIRED_DEFAULTS="users.type=0 rosterusers.approved=false"
# A number in PostgreSQL that an older MySQL schema kept as text: digits are
# copied as they are, anything else becomes the value here. Seen on a long-
# running install: users.type was varchar(16) DEFAULT 'scram', holding 'scram'
# on older rows and '1' on newer ones, every row a plain password (empty
# serverkey); ejabberd on PostgreSQL stores such accounts as type 1.
TEXT_NUMBER_FALLBACK="users.type=1"
# Parents of foreign keys go first; the rest in name order.
FIRST_TABLES="pubsub_node privacy_list"

while [ $# -gt 0 ]; do
  case "$1" in
    --compose-file) MODE=compose-file; COMPOSE_FILE="$2"; shift 2 ;;
    --compose-dir) MODE=compose-dir; COMPOSE_DIR="$2"; shift 2 ;;
    --mysql-data) MYSQL_DATA="$2"; shift 2 ;;
    --mysql-volume) MYSQL_VOLUME="$2"; shift 2 ;;
    --mysql-user) MYSQL_USER="$2"; shift 2 ;;
    --mysql-db) MYSQL_DB="$2"; shift 2 ;;
    --pg-user) PG_USER="$2"; shift 2 ;;
    --pg-db) PG_DB="$2"; shift 2 ;;
    --schema) SCHEMA="$2"; shift 2 ;;
    --force) FORCE=true; shift ;;
    --keep-mysql) KEEP_MYSQL=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) sed -n '3,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "[migrate-sql] unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done
[ "$MODE" = local ] && [ -z "$SCHEMA" ] && [ "$DRY_RUN" = false ] && SCHEMA=""
[ "$MODE" = local ] || SCHEMA="${SCHEMA:-/docker-entrypoint-initdb.d/01-ejabberd.sql}"

log()  { echo "[migrate-sql] $(date -u +%H:%M:%S) $*"; }
warn() { echo "[migrate-sql] [WARN] $*" >&2; }
die()  { echo "[migrate-sql] [ERROR] $*" >&2; exit 1; }

compose() {
  case "$MODE" in
    compose-file)
      if docker compose version >/dev/null 2>&1; then docker compose -f "$COMPOSE_FILE" "$@"
      else docker-compose -f "$COMPOSE_FILE" "$@"; fi ;;
    compose-dir) (cd "$COMPOSE_DIR" && docker compose "$@") ;;
    *) die "compose() called in local mode" ;;
  esac
}

# mysql_q <sql>: tab separated rows, no header, no client-side escaping (the
# SELECTs below escape for COPY themselves). The password never leaves the
# mysql container: the client reads it from the container's own environment
# (MYSQL_ROOT_PASSWORD on a host install, MYSQL_ROOT_PASSWORD_FILE in the bundle).
MYSQL_BIN="${MYSQL_BIN:-$(command -v mariadb || command -v mysql || echo mysql)}"
# MariaDB's client (11.4 and later) verifies the server certificate by default
# and MySQL's self-signed one fails that; the copy runs on the stack's own
# network, so TLS is left out (MySQL's own client spells that --ssl-mode).
case "$("$MYSQL_BIN" --version 2>/dev/null)" in
  *MariaDB*) MYSQL_SSL_OPT=--skip-ssl ;;
  *) MYSQL_SSL_OPT=--ssl-mode=DISABLED ;;
esac
mysql_q() {
  case "$MODE" in
    local) "$MYSQL_BIN" $MYSQL_SSL_OPT --batch --raw --skip-column-names --default-character-set=utf8mb4 -u"$MYSQL_USER" "$MYSQL_DB" -e "$1" ;;
    *) compose exec -T "$MYSQL_SERVICE" sh -c 'MYSQL_PWD="${MYSQL_ROOT_PASSWORD:-$(cat "${MYSQL_ROOT_PASSWORD_FILE:-/dev/null}" 2>/dev/null)}" exec mysql --batch --raw --skip-column-names --default-character-set=utf8mb4 -u"$0" "$1" -e "$2"' "$MYSQL_USER" "$MYSQL_DB" "$1" ;;
  esac
}
# psql_c <psql args>: quiet, tuples only, tab separated, stops at the first
# error. Inside the postgres container the local connection needs no password.
psql_c() {
  case "$MODE" in
    local) psql -v ON_ERROR_STOP=1 -qAt -F "$(printf '\t')" "$@" ;;
    *) compose exec -T "$PG_SERVICE" psql -v ON_ERROR_STOP=1 -qAt -F "$(printf '\t')" -U "$PG_USER" -d "$PG_DB" "$@" ;;
  esac
}

in_list() { local x="$1" e; shift; for e in "$@"; do [ "$e" = "$x" ] && return 0; done; return 1; }
has_data() { [ -d "$1" ] && [ -n "$(ls -A "$1" 2>/dev/null | head -1)" ]; }
pg_has_table() { [ "$(psql_c -c "SELECT 1 FROM pg_tables WHERE schemaname='public' AND tablename='$1'" 2>/dev/null)" = 1 ]; }
is_marked() { pg_has_table ethora_migrations && [ "$(psql_c -c "SELECT 1 FROM ethora_migrations WHERE name='$MARKER'")" = 1 ]; }
mark_done() {
  psql_c -c "CREATE TABLE IF NOT EXISTS ethora_migrations (name text PRIMARY KEY, finished_at timestamptz NOT NULL DEFAULT now(), details text)" >/dev/null || return 1
  psql_c -c "INSERT INTO ethora_migrations (name, details) VALUES ('$MARKER', '$(printf '%s' "$1" | sed "s/'/''/g")') ON CONFLICT (name) DO UPDATE SET finished_at = now(), details = EXCLUDED.details" >/dev/null
}
mysql_container_exists() { [ "$MODE" != local ] && [ -n "$(compose --profile mysql-migration ps -aq "$MYSQL_SERVICE" 2>/dev/null)" ]; }
remove_mysql() {
  [ "$MODE" = local ] && return 0
  [ "$KEEP_MYSQL" = true ] && { log "mysql container kept (--keep-mysql)"; return 0; }
  mysql_container_exists || return 0
  log "stopping and removing the mysql container (its data directory stays)"
  compose --profile mysql-migration stop "$MYSQL_SERVICE" >/dev/null 2>&1 || true
  compose --profile mysql-migration rm -f "$MYSQL_SERVICE" >/dev/null 2>&1 || true
}

# ---------------------------------------------------------- is there work --
psql_c -c 'SELECT 1' >/dev/null 2>&1 || die "PostgreSQL is not answering (mode $MODE); start it first"
if is_marked && [ "$FORCE" != true ]; then
  log "already done: $(psql_c -c "SELECT 'finished ' || to_char(finished_at, 'YYYY-MM-DD HH24:MI') || ' UTC, ' || coalesce(details, '') FROM ethora_migrations WHERE name='$MARKER'")"
  remove_mysql
  exit 0
fi
if [ -n "$MYSQL_DATA" ]; then
  if ! has_data "$MYSQL_DATA"; then log "no MySQL data at $MYSQL_DATA: nothing to migrate"; exit 0; fi
  if [ ! -d "$MYSQL_DATA/$MYSQL_DB" ]; then log "MySQL data at $MYSQL_DATA holds no database $MYSQL_DB: nothing to migrate"; exit 0; fi
fi
if [ "$MODE" = compose-dir ] && [ -n "$MYSQL_VOLUME" ] && ! docker volume inspect "$MYSQL_VOLUME" >/dev/null 2>&1; then
  log "no docker volume $MYSQL_VOLUME: nothing to migrate"; exit 0
fi

# ------------------------------------------------------------- the servers --
if [ "$MODE" != local ]; then
  log "starting the mysql container (profile mysql-migration)"
  compose --profile mysql-migration up -d --no-deps "$MYSQL_SERVICE" >/dev/null 2>&1 || die "the mysql container did not start (docker compose --profile mysql-migration logs $MYSQL_SERVICE)"
fi
for _ in $(seq 1 90); do mysql_q 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
mysql_q 'SELECT 1' >/dev/null 2>&1 || die "MySQL is not answering after 180 s (user $MYSQL_USER, database $MYSQL_DB${MYSQL_HOST:+, host $MYSQL_HOST})"
mysql_tables="$(mysql_q "SELECT table_name FROM information_schema.tables WHERE table_schema=DATABASE() AND table_type='BASE TABLE' ORDER BY 1")" || die "cannot list the MySQL tables"
in_list users $mysql_tables || die "MySQL database $MYSQL_DB has no users table: not an ejabberd database"
pg_has_table users || [ "$DRY_RUN" = true ] || log "PostgreSQL has no ejabberd schema yet; pg.sql is loaded below"

# ------------------------------------------------------------------- plan --
BS="CHAR(92 USING utf8mb4)"               # a backslash
NULLMARK="CONCAT($BS,'N')"                # COPY's null, \N
# column_expr <column> <mysql type>: the column as COPY text format wants it.
# NUL bytes are dropped (PostgreSQL text cannot hold them; XML never does),
# backslash, newline, carriage return and tab are escaped, NULL becomes \N.
# Binary columns go as hex (bytea's \x form, doubled for COPY).
column_expr() {
  case "$2" in
    blob|tinyblob|mediumblob|longblob|binary|varbinary) printf 'IFNULL(CONCAT(%s,%s,%s,HEX(`%s`)),%s)' "$BS" "$BS" "'x'" "$1" "$NULLMARK" ;;
    *) printf "IFNULL(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(CONVERT(\`%s\` USING utf8mb4),CHAR(0 USING utf8mb4),''),%s,CONCAT(%s,%s)),CHAR(10 USING utf8mb4),CONCAT(%s,'n')),CHAR(13 USING utf8mb4),CONCAT(%s,'r')),CHAR(9 USING utf8mb4),CONCAT(%s,'t')),%s)" \
         "$1" "$BS" "$BS" "$BS" "$BS" "$BS" "$BS" "$NULLMARK" ;;
  esac
}
required_default() { local k="$1.$2" e; for e in $REQUIRED_DEFAULTS; do [ "${e%%=*}" = "$k" ] && { printf '%s' "${e#*=}"; return 0; }; done; return 1; }
text_number_fallback() { local k="$1.$2" e; for e in $TEXT_NUMBER_FALLBACK; do [ "${e%%=*}" = "$k" ] && { printf '%s' "${e#*=}"; return 0; }; done; printf '0'; }

# plan_table <table>: sets COLS (PostgreSQL column list) and EXPRS (MySQL
# select list) for the columns both sides have, plus the required constants.
plan_table() {
  local t="$1" mcols pcols col nullable def dtype mtype expr n=0
  COLS=""; EXPRS=""
  mcols="$(mysql_q "SELECT column_name, data_type FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='$t'")" || return 1
  # '-' stands for "no default": an empty field would vanish between two tabs
  # (read collapses runs of whitespace separators) and shift the type into it.
  pcols="$(psql_c -c "SELECT column_name, is_nullable, coalesce(column_default, '-'), data_type FROM information_schema.columns WHERE table_schema='public' AND table_name='$t' ORDER BY ordinal_position")" || return 1
  while IFS="$(printf '\t')" read -r col nullable def dtype; do
    [ -n "$col" ] || continue
    [ "$def" != '-' ] || def=""
    mtype="$(printf '%s\n' "$mcols" | awk -F'\t' -v c="$col" '$1==c{print $2}')"
    if [ -n "$mtype" ]; then
      expr="$(column_expr "$col" "$mtype")"
      case "$dtype:$mtype" in
        smallint:*char|smallint:*text|integer:*char|integer:*text|bigint:*char|bigint:*text)
          expr="IF(\`$col\` REGEXP '^-?[0-9]+\$', \`$col\`, '$(text_number_fallback "$t" "$col")')" ;;
      esac
    elif [ "$nullable" = YES ] || [ -n "$def" ]; then
      continue
    else
      expr="'$(required_default "$t" "$col")'" || { warn "$t.$col: NOT NULL without a default in PostgreSQL and absent in MySQL; no value known"; return 1; }
    fi
    COLS="${COLS:+$COLS, }\"$col\""; EXPRS="${EXPRS:+$EXPRS, }$expr"; n=$((n+1))
  done <<< "$pcols"
  [ "$n" -gt 0 ]
}

pg_tables="$(psql_c -c "SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY 1")"
if [ -z "$pg_tables" ]; then
  # Nothing loaded yet (an empty data directory the init script never saw):
  # the plan needs the target schema, which only the copy step loads.
  [ "$DRY_RUN" = true ] && die "PostgreSQL has no schema to plan against; load pg.sql first"
fi
order=""; rest=""
for t in $FIRST_TABLES; do in_list "$t" $pg_tables && order="$order $t"; done
for t in $pg_tables; do in_list "$t" $FIRST_TABLES $SKIP_TABLES && continue; rest="$rest $t"; done
TABLES="$order $rest"
for t in $mysql_tables; do
  in_list "$t" $pg_tables $SKIP_TABLES && continue
  warn "MySQL table $t ($(mysql_q "SELECT COUNT(*) FROM \`$t\`") rows) has no PostgreSQL counterpart; not copied"
done

if [ "$DRY_RUN" = true ]; then
  log "dry run: tables and columns that would be copied"
  for t in $TABLES; do
    in_list "$t" $mysql_tables || { echo "  $t: only in PostgreSQL (stays empty)"; continue; }
    plan_table "$t" || { echo "  $t: cannot be planned"; continue; }
    printf '  %-24s %10s rows  %s\n' "$t" "$(mysql_q "SELECT COUNT(*) FROM \`$t\`")" "$(printf '%s' "$COLS" | tr -d '"')"
  done
  is_marked && echo "  (PostgreSQL is marked as migrated; a real run needs --force)"
  [ "$MODE" = local ] || [ "$KEEP_MYSQL" = true ] || { compose --profile mysql-migration stop "$MYSQL_SERVICE" >/dev/null 2>&1 || true; }
  exit 0
fi

# ------------------------------------------------------------------- copy --
if [ "$MODE" != local ]; then
  log "stopping xmpp for the copy"
  compose stop xmpp >/dev/null 2>&1 || warn "could not stop xmpp (not running?)"
fi

pg_rows=0
if pg_has_table users; then
  pg_rows="$(psql_c -c "SELECT (SELECT count(*) FROM users) + (SELECT count(*) FROM archive) + (SELECT count(*) FROM muc_room)")"
fi
if ! pg_has_table users || [ "${pg_rows:-0}" -gt 0 ] || [ "$FORCE" = true ]; then
  [ -n "$SCHEMA" ] || die "PostgreSQL holds data from an earlier attempt (or --force); loading the schema again needs --schema <pg.sql>"
  if pg_has_table users; then log "PostgreSQL holds $pg_rows rows from an earlier attempt: dropping the schema, loading $SCHEMA again"; else log "loading $SCHEMA"; fi
  psql_c -c "SET client_min_messages TO WARNING; DROP SCHEMA public CASCADE; CREATE SCHEMA public;" >/dev/null || die "could not reset the PostgreSQL schema"
  case "$MODE" in
    local) psql_c -f "$SCHEMA" >/dev/null ;;
    *) compose exec -T "$PG_SERVICE" psql -v ON_ERROR_STOP=1 -q -U "$PG_USER" -d "$PG_DB" -f "$SCHEMA" >/dev/null ;;
  esac || die "loading $SCHEMA failed"
  pg_tables="$(psql_c -c "SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY 1")"
  order=""; rest=""
  for t in $FIRST_TABLES; do in_list "$t" $pg_tables && order="$order $t"; done
  for t in $pg_tables; do in_list "$t" $FIRST_TABLES $SKIP_TABLES && continue; rest="$rest $t"; done
  TABLES="$order $rest"
fi

started=$(date +%s); total=0; copied=0; summary=""
for t in $TABLES; do
  in_list "$t" $mysql_tables || continue
  plan_table "$t" || die "cannot plan table $t (see above)"
  want="$(mysql_q "SELECT COUNT(*) FROM \`$t\`")" || die "cannot count MySQL table $t"
  if [ "$want" = 0 ]; then summary="$summary$(printf '  %-24s %10s rows\n' "$t" 0)"$'\n'; continue; fi
  mysql_q "SET time_zone='+00:00'; SELECT $EXPRS FROM \`$t\`" | psql_c -c "\\copy \"$t\" ($COLS) FROM pstdin"
  rc=("${PIPESTATUS[@]}")
  [ "${rc[0]}" = 0 ] && [ "${rc[1]}" = 0 ] || die "copying $t failed (mysql exit ${rc[0]}, psql exit ${rc[1]})"
  got="$(psql_c -c "SELECT count(*) FROM \"$t\"")"
  [ "$got" = "$want" ] || die "$t: MySQL has $want rows, PostgreSQL got $got"
  total=$((total + got)); copied=$((copied + 1))
  summary="$summary$(printf '  %-24s %10s rows\n' "$t" "$got")"$'\n'
done

# Sequences past the copied ids, statistics for the planner.
psql_c -c "SELECT format('SELECT setval(%L, coalesce((SELECT max(%I) FROM %I), 0) + 1, false);', pg_get_serial_sequence(table_name, column_name), column_name, table_name) FROM information_schema.columns WHERE table_schema='public' AND column_default LIKE 'nextval(%'" \
  | psql_c >/dev/null || die "setting the sequences failed"
psql_c -c "ANALYZE" >/dev/null || warn "ANALYZE failed (harmless)"

details="$copied tables, $total rows, $(( $(date +%s) - started )) s, from $MYSQL_DB"
mark_done "$details" || die "copied, but the marker row could not be written"
log "done: $details"
printf '%s' "$summary"
remove_mysql
