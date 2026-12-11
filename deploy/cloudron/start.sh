#!/bin/bash
# start.sh - entrypoint of the Ethora Core Cloudron app.
#
# Maps Cloudron's addons onto the compose bundle's renderer
# (/ethora/scripts/render-config.sh, see deploy/compose), renders every
# config file into /run/ethora/config, prepares the writable trees the
# read-only image needs, and hands over to supervisord
# (/etc/supervisor/conf.d/ethora.conf).
#
#   /app/data/secrets    generated secrets (initial admin password included)
#   /app/data/minio      uploaded files (MinIO, served under /files/)
#   /app/data/ejabberd   ejabberd's Mnesia database and HTTP uploads
#   /app/data/env.sh     optional operator settings, sourced on every start
#                        (any variable of deploy/compose/.env.example)
# MongoDB, PostgreSQL and Redis are Cloudron addons; the chat archive shares
# the app's one MongoDB database. The MySQL addon is the database of package
# versions before PostgreSQL: still declared for one version, so its data can
# be copied into PostgreSQL on the first start of this one (below).
set -eu

log() { echo "[ethora] $*"; }

mkdir -p /run/ethora /tmp/ethora-uploads \
  /app/data/minio /app/data/ejabberd/database /app/data/ejabberd/upload

# ------------------------------------------------------------ renderer --
# In a subshell, so the renderer's inputs (and env.sh) stay out of the
# processes' environment: caddy, for one, substitutes its whole environment
# into its config.
(
  if [ -f /app/data/env.sh ]; then
    log "loading /app/data/env.sh"
    set -a
    # shellcheck disable=SC1091
    . /app/data/env.sh
    set +a
  fi

  # One origin: the app's Cloudron domain. Cloudron's proxy terminates TLS and
  # forwards everything to caddy on :3000, which routes by path.
  export PUBLIC_URL="$CLOUDRON_APP_ORIGIN"
  export ADMIN_EMAIL="${ADMIN_EMAIL:-admin@$CLOUDRON_APP_DOMAIN}"
  export ETHORA_SITE_ADDRESS=":3000"
  export CADDY_GLOBAL_OPTIONS="${CADDY_GLOBAL_OPTIONS:-auto_https off
  	admin off
  	servers {
  		trusted_proxies static private_ranges
  	}}"
  # The web app bundle, rendered below, served on loopback for the :3000 site.
  export ETHORA_EXTRA_SITES=":8081 {
  	bind 127.0.0.1
  	root * /run/ethora/html
  	encode gzip
  	@mutable not path /assets/*
  	header @mutable Cache-Control \"no-store, must-revalidate\"
  	header /assets/* Cache-Control \"public, max-age=31536000, immutable\"
  	try_files {path} /index.html
  	file_server
  }"

  # Addons.
  export ETHORA_MONGO_URI="$CLOUDRON_MONGODB_URL"
  export ETHORA_CHAT_DATABASE_URI="$CLOUDRON_MONGODB_URL"
  export MONGO_DB="$CLOUDRON_MONGODB_DATABASE"
  export ETHORA_POSTGRES_HOST="$CLOUDRON_POSTGRESQL_HOST"
  export ETHORA_POSTGRES_PORT="$CLOUDRON_POSTGRESQL_PORT"
  export ETHORA_POSTGRES_USER="$CLOUDRON_POSTGRESQL_USERNAME"
  export ETHORA_POSTGRES_DATABASE="$CLOUDRON_POSTGRESQL_DATABASE"
  export POSTGRES_PASSWORD="$CLOUDRON_POSTGRESQL_PASSWORD"
  export ETHORA_REDIS_HOST="$CLOUDRON_REDIS_HOST"
  export ETHORA_REDIS_PORT="$CLOUDRON_REDIS_PORT"
  # In-app processes, on loopback.
  export ETHORA_MINIO_HOST=127.0.0.1 ETHORA_MINIO_PORT=9000
  export ETHORA_XMPP_URL=http://127.0.0.1:5280
  export ETHORA_API_URL=http://127.0.0.1:8080
  export ETHORA_FRONTEND_URL=http://127.0.0.1:8081
  # Everything runs as the cloudron user.
  export API_UID=1000 XMPP_UID=1000 POSTGRES_UID=1000 MYSQL_UID=1000 MINIO_UID=1000 FRONTEND_UID=1000
  export CONFIG_OUT_DIR=/run/ethora/config SECRETS_DIR=/app/data/secrets POSTGRES_INITDB_DIR=/run/ethora/postgres-initdb

  /bin/sh /ethora/scripts/render-config.sh
)

# ------------------------------------------------------- ejabberd schema --
# The compose bundle's PostgreSQL loads it on first start; here the database
# is the addon's, so load it once (pg.sql: ejabberd's schema plus the Ethora
# modules' table).
psql_cli() {
  PGPASSWORD="$CLOUDRON_POSTGRESQL_PASSWORD" psql -v ON_ERROR_STOP=1 -qAt -h "$CLOUDRON_POSTGRESQL_HOST" -p "$CLOUDRON_POSTGRESQL_PORT" \
    -U "$CLOUDRON_POSTGRESQL_USERNAME" -d "$CLOUDRON_POSTGRESQL_DATABASE" "$@"
}
if [ "$(psql_cli -c "SELECT 1 FROM pg_tables WHERE schemaname='public' AND tablename='users'")" != 1 ]; then
  log "loading the ejabberd schema into $CLOUDRON_POSTGRESQL_DATABASE"
  psql_cli -f /ethora-dist/pg.sql >/dev/null
fi

# -------------------------------------------------- copy from MySQL --
# Package versions before this one kept ejabberd's data in the MySQL addon.
# While that addon is still declared and holds an ejabberd database, copy it
# into PostgreSQL once (the bundle's script, local mode; it ends at once when
# the copy is already recorded in PostgreSQL). ejabberd is not running yet.
if [ -n "${CLOUDRON_MYSQL_HOST:-}" ]; then
  mysql_cli() {
    MYSQL_PWD="$CLOUDRON_MYSQL_PASSWORD" mysql -h "$CLOUDRON_MYSQL_HOST" -P "$CLOUDRON_MYSQL_PORT" \
      -u "$CLOUDRON_MYSQL_USERNAME" "$CLOUDRON_MYSQL_DATABASE" "$@"
  }
  if [ -n "$(mysql_cli -N -e "SHOW TABLES LIKE 'users'" 2>/dev/null)" ]; then
    MYSQL_HOST="$CLOUDRON_MYSQL_HOST" MYSQL_TCP_PORT="$CLOUDRON_MYSQL_PORT" MYSQL_PWD="$CLOUDRON_MYSQL_PASSWORD" \
    PGHOST="$CLOUDRON_POSTGRESQL_HOST" PGPORT="$CLOUDRON_POSTGRESQL_PORT" PGUSER="$CLOUDRON_POSTGRESQL_USERNAME" \
    PGPASSWORD="$CLOUDRON_POSTGRESQL_PASSWORD" PGDATABASE="$CLOUDRON_POSTGRESQL_DATABASE" \
      bash /ethora/scripts/migrate-ejabberd-mysql-to-postgres.sh \
        --mysql-user "$CLOUDRON_MYSQL_USERNAME" --mysql-db "$CLOUDRON_MYSQL_DATABASE" \
        --pg-user "$CLOUDRON_POSTGRESQL_USERNAME" --pg-db "$CLOUDRON_POSTGRESQL_DATABASE" --schema /ethora-dist/pg.sql
  fi
fi

# ------------------------------------------------------- ejabberd home --
# /opt/ejabberd -> /run/ethora/ejabberd: the release's static files linked
# from /app/code/ejabberd, conf copied (xmpp-start.sh writes into it), the
# database and uploads in /app/data.
home=/run/ethora/ejabberd
rm -rf "$home"
mkdir -p "$home/logs"
for f in /app/code/ejabberd/* /app/code/ejabberd/.[!.]*; do
  case "${f##*/}" in conf|database|logs|upload) continue ;; esac
  ln -s "$f" "$home/${f##*/}"
done
cp -a /app/code/ejabberd/conf "$home/conf"
ln -s /app/data/ejabberd/database "$home/database"
ln -s /app/data/ejabberd/upload "$home/upload"

# ------------------------------------------------------------- web app --
rm -rf /run/ethora/html
cp -a /app/code/frontend/html /run/ethora/html
ETHORA_FRONTEND_ENV_FILE=/run/ethora/config/frontend/frontend.env \
  /bin/sh /ethora/scripts/frontend-start.sh render /run/ethora/html

chown -R cloudron:cloudron /run/ethora /tmp/ethora-uploads /app/data/minio /app/data/ejabberd

# The release's build identity, which the API reports (ping, licence).
set -a
# shellcheck disable=SC1091
. /app/code/ethora-build.env
set +a

log "starting ${CLOUDRON_APP_ORIGIN} (build ${ETHORA_BUILD_VERSION:-unknown})"
exec /usr/bin/supervisord --configuration /etc/supervisor/supervisord.conf --nodaemon -i Ethora
