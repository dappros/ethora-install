#!/bin/sh
# render-config.sh - the `config` service of the compose bundle.
#
# Renders every config file the stack reads from the operator's settings
# (.env, or the variables a platform passes in), using the same templates
# the host installer renders (deploy/scripts/setup-env.sh,
# deploy/scripts/setup-ejabberd-config.sh):
#
#   /out/config/api/backend.env            <- templates/backend.env.template
#   /out/config/frontend/frontend.env      <- templates/frontend.env.template
#   /out/config/xmpp/ejabberd.yml, jwt.key <- /ethora-dist/ejabberd-prod.yml (from the xmpp image)
#   /out/config/caddy/Caddyfile            <- /ethora/Caddyfile
#   /out/config/postgres, /out/config/minio <- the database credentials, as *_FILE secrets
#   /out/config/scripts/                   <- the bundle's scripts, which every other service runs
#   /out/postgres-initdb/01-ejabberd.sql   <- /ethora-dist/pg.sql (from the xmpp image)
#   /out/config/mysql/root-password        the MySQL password of releases before PostgreSQL,
#                                          for the one-time copy of that database
# and, with the ai module (profile `ai` in COMPOSE_PROFILES, or AI_SERVICE_ENABLED=true):
#   /out/config/ai/ai-service.env          <- templates/ai-service.env.template
#   /out/config/ai/docs-parse.env          <- templates/docs-parse.env.template
#   /out/config/widget/widget.env          <- templates/widget.env.template
#   /out/config/widget/Caddyfile           the static server of the widget bundle
#   /out/config/ai-postgres/password       the bundled Postgres' password
# and likewise for the push, playground, mcp, uptime and calls modules (profiles of the
# same names, or PUSH_ENABLED / PLAYGROUND_ENABLED / MCP_ENABLED / UPTIME_ENABLED / CALLS_ENABLED):
#   /out/config/push/push.env              <- templates/push.env.template
#   /out/config/playground/playground.env  the SDK playground's public URLs and its sandbox app
#   /out/config/mcp/mcp.env                <- templates/mcp.env.template
#   /out/config/uptime/uptime.env, uptime.yml, auth-password
#                                          <- templates/uptime.env.template, uptime-config.yml.template
#   /out/config/uptime-db/password         the uptime Postgres' password
#   /out/config/livekit/livekit.yaml       <- templates/livekit.yaml.template
#   /out/config/coturn/turnserver.conf     <- templates/coturn.conf.template
# (init.sh adds /out/config/base-app/credentials.env, the base app's API
# credentials the uptime module signs in with.)
#
# It runs in the ethora-xmpp image (development form, scripts bind-mounted)
# or in the ethora-compose-init image, which is the xmpp image plus this
# directory (single-file form); either way the ejabberd template and schema
# come from the xmpp release that is about to run. It runs on every
# `docker compose up` and rewrites everything; the rendered files are
# disposable.
#
# Secrets: a secret given in the environment wins. One left empty is taken
# from /out/secrets/secrets.env (the `secrets` volume) or, on the first start,
# generated there, so a compose file with nothing but ROOT_DOMAIN and
# ADMIN_EMAIL is a complete install.
#
# Two routing modes, chosen by PUBLIC_URL:
#   unset  five hosts, api./app./xmpp./files./secure-files.<ROOT_DOMAIN>, TLS by Caddy
#          (the host installer's layout).
#   set    one origin, e.g. https://chat.example.com or http://nas.local:8420
#          (appliances: Umbrel, CasaOS): Caddy routes by path, and the web
#          app takes its API / XMPP URLs from the address the
#          browser used.
#
# Internal endpoints default to the compose service names; the Helm chart and
# installs with external databases override them (all optional):
#   ETHORA_MONGO_URI, ETHORA_CHAT_DATABASE_URI   Mongo, app data and chat archive
#   ETHORA_AI_SERVICE_MONGO_URI                  Mongo, the ai-service db (stats email reads it)
#   ETHORA_REDIS_HOST, ETHORA_REDIS_PORT         Redis (no password: the API has none)
#   ETHORA_POSTGRES_HOST, ETHORA_POSTGRES_PORT, ETHORA_POSTGRES_USER
#                                                ejabberd's PostgreSQL; the password is
#                                                POSTGRES_PASSWORD whatever the user
#   ETHORA_POSTGRES_DATABASE                     default ejabberd
#   ETHORA_MINIO_HOST, ETHORA_MINIO_PORT         S3-compatible storage over plain HTTP
#   ETHORA_XMPP_URL, ETHORA_API_URL, ETHORA_FRONTEND_URL
#                                                http://xmpp:5280, http://api:8080,
#                                                http://frontend:8080
#   ETHORA_AI_SERVICE_URL, ETHORA_DOCS_PARSE_URL, ETHORA_WIDGET_URL (ai module)
#                                                http://ai-service:8013, http://docs-parse:8201,
#                                                http://widget:8080
#   ETHORA_AI_POSTGRES_HOST, ETHORA_AI_POSTGRES_PORT   the bundled pgvector Postgres
#                                                (ai-postgres, 5432) unless AI_PG_URL is set
#   ETHORA_PUSH_URL, ETHORA_PLAYGROUND_URL, ETHORA_MCP_URL, ETHORA_UPTIME_URL,
#   ETHORA_LIVEKIT_URL                           http://push:8098, http://playground:3020,
#                                                http://mcp:3030, http://uptime:8099,
#                                                http://livekit:7880
#   ETHORA_UPTIME_POSTGRES_HOST, ETHORA_UPTIME_POSTGRES_PORT   uptime-db, 5432
#   COMMUNITY_CLIENT_URL                         the web app's chat bundle for the community
#                                                pages, ETHORA_FRONTEND_URL/community-client
# and, for a host that is not compose (the Cloudron package):
#   ETHORA_SITE_ADDRESS    the one-origin site's Caddy address, e.g. :3000
#                          behind a proxy that terminates TLS itself
#   ETHORA_EXTRA_SITES     more Caddy site blocks, appended as they are
#   API_UID, XMPP_UID, POSTGRES_UID, MYSQL_UID, MINIO_UID, FRONTEND_UID,
#   AI_UID, AI_POSTGRES_UID, MODULE_UID, UPTIME_POSTGRES_UID, COTURN_UID
#                          owners of the rendered files (the images' users)
#
# Differences from the host installer, all because the services talk over the
# compose network instead of the host's loopback:
#   - backend.env: MONGO_URI, CHAT_DATABASE, AI_SERVICE_MONGO_URI, REDIS_HOST, MINIO_HOST,
#     MAM_PG_HOST and XMPP_PATH point at the compose service names
#     (mongo, redis, minio, postgres, xmpp).
#   - ejabberd.yml: the tracking / audit URLs point at http://api:8080
#     instead of the public https://api.<root>, so ejabberd never hairpins
#     through the proxy.
#   - BUILD_* stay empty, so the version baked into each image is reported.
set -eu

TEMPLATES="${TEMPLATES_DIR:-/ethora/templates}"
CADDYFILE_TEMPLATE="${CADDYFILE_TEMPLATE:-/ethora/Caddyfile}"
SCRIPTS_SRC="$(cd "$(dirname "$0")" && pwd)"
DIST="${XMPP_DIST_DIR:-/ethora-dist}"
OUT="${CONFIG_OUT_DIR:-/out/config}"
SECRETS_DIR="${SECRETS_DIR:-/out/secrets}"
POSTGRES_INITDB="${POSTGRES_INITDB_DIR:-/out/postgres-initdb}"
# Numeric owners of the consumers (the stock images' users). Rendering as
# root, each file is handed to the one container user that reads it.
API_UID="${API_UID:-1000}"          # ethora-api: node
XMPP_UID="${XMPP_UID:-9000}"        # ethora-xmpp: ejabberd
POSTGRES_UID="${POSTGRES_UID:-999}" # pgvector/pgvector: postgres
MYSQL_UID="${MYSQL_UID:-999}"       # mysql: mysql (releases before PostgreSQL)
MINIO_UID="${MINIO_UID:-0}"         # minio: root
FRONTEND_UID="${FRONTEND_UID:-0}"   # ethora-frontend: root
AI_UID="${AI_UID:-1000}"            # ethora-ai: node
AI_POSTGRES_UID="${AI_POSTGRES_UID:-999}"   # pgvector/pgvector: postgres
MODULE_UID="${MODULE_UID:-1000}"            # ethora-push, ethora-playground, ethora-mcp: node
UPTIME_POSTGRES_UID="${UPTIME_POSTGRES_UID:-70}"   # postgres:alpine: postgres
COTURN_UID="${COTURN_UID:-65534}"           # coturn/coturn: nobody

log() { echo "[config] $*"; }
die() { echo "[config] ERROR: $*" >&2; exit 1; }

# -------------------------------------------------------------- secrets --
SECRETS_FILE="$SECRETS_DIR/secrets.env"
store=""
if mkdir -p "$SECRETS_DIR" 2>/dev/null && touch "$SECRETS_FILE" 2>/dev/null; then
  chmod 700 "$SECRETS_DIR"; chmod 600 "$SECRETS_FILE"
  store=1
fi
rand() { case "$1" in keyiv) keyiv ;; yymm) date -u +%y%m ;; *) tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$1" ;; esac; }
# "<64 hex>:<32 hex>": AES-256-CBC key and IV for the API's at-rest encryption.
keyiv() { h="$(head -c 48 /dev/urandom | od -An -tx1 | tr -d ' \n')"; printf '%s:%s' "$(printf '%s' "$h" | cut -c1-64)" "$(printf '%s' "$h" | cut -c65-96)"; }
stored() { [ -n "$store" ] && sed -n "s/^$1=//p" "$SECRETS_FILE" | head -n 1; }
record() {
  awk -v k="$1" 'index($0, k "=") != 1' "$SECRETS_FILE" > "$SECRETS_FILE.tmp"
  printf '%s=%s\n' "$1" "$2" >> "$SECRETS_FILE.tmp"
  mv "$SECRETS_FILE.tmp" "$SECRETS_FILE"; chmod 600 "$SECRETS_FILE"
}
missing=""; generated=""
secret() { # secret NAME LENGTH [PREFIX]: environment > secrets volume > generated
  eval "cur=\${$1:-}"
  old="$(stored "$1" || true)"
  if [ -n "$cur" ]; then val="$cur"
  elif [ -n "$old" ]; then val="$old"
  elif [ -n "$store" ]; then val="${3:-}$(rand "$2")"; generated="$generated $1"
  else missing="$missing $1"; return 0
  fi
  export "$1=$val"
  if [ -n "$store" ] && [ "$val" != "$old" ]; then record "$1" "$val"; fi
}
secret ADMIN_PASSWORD 20
secret JWT_SECRET 64
secret REFRESH_SECRET 64
secret XMPP_JWT_SECRET 64
secret XMPP_SECRET 32
secret CRYPTOPAIR_SECRET 48
secret SECRET_FOR_DB_ENCRYPTION keyiv
secret SECRET_FOR_FILES_ENCRYPTION keyiv
secret XMPP_ADMIN_PASSWORD 24
secret INTERNAL_REQUESTS_SECRET 32
secret POSTGRES_PASSWORD 32
# The MySQL password of releases before PostgreSQL: kept from the secrets
# volume for the one-time copy of that database, never generated anew.
MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD:-$(stored MYSQL_ROOT_PASSWORD || true)}"
secret MINIO_ROOT_USER 12 ethora-
secret MINIO_ROOT_PASSWORD 32
# The ai module's (generated for every install, so switching it on later
# needs no new values). WIDGET_SCRIPT_VERSION is not secret, only persistent:
# the version suffix of the widget URL, fixed at the first start.
secret AI_SERVICE_SECRET 32
secret DOCS_PARSE_SECRET 32
secret AI_POSTGRES_PASSWORD 32
secret WIDGET_SCRIPT_VERSION yymm
secret B2B_PUSH_SECRET 32
secret UPTIME_POSTGRES_PASSWORD 32
secret UPTIME_AUTH_PASSWORD 24
# The calls module's: the LiveKit key pair (also the webhook signing pair) and
# the TURN REST API secret shared by the API and coturn.
secret LIVEKIT_API_KEY 16 API
secret LIVEKIT_API_SECRET 48
secret TURN_SECRET 48
[ -z "$missing" ] || die "missing:$missing (set them in .env, or mount the secrets volume at $SECRETS_DIR so they are generated)"
[ -z "$generated" ] || log "generated and stored in the secrets volume:$generated"
case " $generated " in
  *" ADMIN_PASSWORD "*) log "admin password (generated, shown once): $ADMIN_PASSWORD" ;;
esac

# ------------------------------------------------------ hosts and mode --
[ -n "${ADMIN_EMAIL:-}" ] || die "ADMIN_EMAIL is not set"
PUBLIC_URL="${PUBLIC_URL:-}"
if [ -n "$PUBLIC_URL" ]; then
  PUBLIC_URL="${PUBLIC_URL%/}"
  case "$PUBLIC_URL" in
    http://*|https://*) ;;
    *) die "PUBLIC_URL must start with http:// or https:// (got: $PUBLIC_URL)" ;;
  esac
  scheme="${PUBLIC_URL%%://*}"
  hostport="${PUBLIC_URL#*://}"
  case "$hostport" in */*) die "PUBLIC_URL must be an origin without a path (got: $PUBLIC_URL)" ;; esac
  host="${hostport%%:*}"
  [ -n "$host" ] || die "PUBLIC_URL has no host (got: $PUBLIC_URL)"
  ws_origin="ws${scheme#http}://$hostport"
  # One origin: every public host is that one, the XMPP domain included. The
  # web client (chat-component) takes the XMPP domain from the host of its
  # WebSocket URL, so the two must match, even when the host is an IP address.
  export ROOT_DOMAIN="${ROOT_DOMAIN:-$host}"
  export API_DOMAIN="$host" WEB_DOMAIN="$host" FILES_DOMAIN="$host" XMPP_DOMAIN="$host"
  # No fifth host on one origin: attachments use the public files bucket.
  export SECURE_FILES_DOMAIN=""
  export BASE_APP_DOMAIN_NAME="${BASE_APP_DOMAIN_NAME:-ethora}"
else
  [ -n "${ROOT_DOMAIN:-}" ] || die "ROOT_DOMAIN is not set (or set PUBLIC_URL for a one-origin install)"
  # Same derivations as setup.sh / refresh-deploy-env.sh / setup-env.sh.
  export API_DOMAIN="${API_DOMAIN:-api.$ROOT_DOMAIN}"
  export WEB_DOMAIN="${WEB_DOMAIN:-app.$ROOT_DOMAIN}"
  export XMPP_DOMAIN="${XMPP_DOMAIN:-xmpp.$ROOT_DOMAIN}"
  export FILES_DOMAIN="${FILES_DOMAIN:-files.$ROOT_DOMAIN}"
  # Chat attachments: their own host, served by the API and gated by chat
  # membership. Derived like the others; `off` leaves it empty (public bucket).
  case "$(printf '%s' "${SECURE_FILES_DOMAIN:-}" | tr 'A-Z' 'a-z')" in
    off|none|false|no) SECURE_FILES_DOMAIN="" ;;
    "") SECURE_FILES_DOMAIN="secure-files.$ROOT_DOMAIN" ;;
  esac
  export SECURE_FILES_DOMAIN
  # Base app slug: first label of the web host (app.chat.example.com -> app).
  export BASE_APP_DOMAIN_NAME="${BASE_APP_DOMAIN_NAME:-${WEB_DOMAIN%%.*}}"
fi
export HOSTED_APPS_ROOT_DOMAIN="${HOSTED_APPS_ROOT_DOMAIN:-$ROOT_DOMAIN}"
export DOMAIN_NAME="$BASE_APP_DOMAIN_NAME"
export BASE_APP_DISPLAY_NAME="${BASE_APP_DISPLAY_NAME:-Ethora}"
export BASE_APP_OWNER_EMAIL="${BASE_APP_OWNER_EMAIL:-$ADMIN_EMAIL}"
export BASE_APP_OWNER_PASSWORD="${BASE_APP_OWNER_PASSWORD:-$ADMIN_PASSWORD}"
export BASE_APP_START_BALANCE="${BASE_APP_START_BALANCE:-1000000}"
export ACME_EMAIL="${ACME_EMAIL:-$ADMIN_EMAIL}"
export CADDY_GLOBAL_OPTIONS="${CADDY_GLOBAL_OPTIONS:-}"

export NODE_ENV="${NODE_ENV:-production}"
export BACKEND_PORT=8080
export MONGO_PORT=27017
export MONGO_DB="${MONGO_DB:-ethora_prod}"
# Internal endpoints (see the header).
ETHORA_REDIS_HOST="${ETHORA_REDIS_HOST:-redis}"
ETHORA_POSTGRES_HOST="${ETHORA_POSTGRES_HOST:-postgres}"
ETHORA_POSTGRES_USER="${ETHORA_POSTGRES_USER:-ejabberd}"
ETHORA_POSTGRES_DATABASE="${ETHORA_POSTGRES_DATABASE:-ejabberd}"
ETHORA_MINIO_HOST="${ETHORA_MINIO_HOST:-minio}"
ETHORA_XMPP_URL="${ETHORA_XMPP_URL:-http://xmpp:5280}"
ETHORA_API_URL="${ETHORA_API_URL:-http://api:8080}"
ETHORA_FRONTEND_URL="${ETHORA_FRONTEND_URL:-http://frontend:8080}"
ETHORA_AI_SERVICE_URL="${ETHORA_AI_SERVICE_URL:-http://ai-service:8013}"
ETHORA_DOCS_PARSE_URL="${ETHORA_DOCS_PARSE_URL:-http://docs-parse:8201}"
ETHORA_WIDGET_URL="${ETHORA_WIDGET_URL:-http://widget:8080}"
ETHORA_PUSH_URL="${ETHORA_PUSH_URL:-http://push:8098}"
ETHORA_PLAYGROUND_URL="${ETHORA_PLAYGROUND_URL:-http://playground:3020}"
ETHORA_MCP_URL="${ETHORA_MCP_URL:-http://mcp:3030}"
ETHORA_UPTIME_URL="${ETHORA_UPTIME_URL:-http://uptime:8099}"
ETHORA_LIVEKIT_URL="${ETHORA_LIVEKIT_URL:-http://livekit:7880}"
export REDIS_PORT="${ETHORA_REDIS_PORT:-6379}"
export POSTGRES_PORT="${ETHORA_POSTGRES_PORT:-5432}"
MINIO_PORT="${ETHORA_MINIO_PORT:-9000}"
export PUSH_PORT="${PUSH_PORT:-8098}"
export AI_SERVICE_PORT="${AI_SERVICE_PORT:-8013}"
export DOCS_PARSE_PORT="${DOCS_PARSE_PORT:-8201}"
export MINIO_SECURE_BUCKET="${MINIO_SECURE_BUCKET:-secure-media}"

def() { # def NAME value: export NAME=value unless NAME is already set
  eval "[ -n \"\${$1+x}\" ]" || export "$1=$2"
}
# Modules: a compose profile in COMPOSE_PROFILES switches a module on; an
# explicit flag wins (hosts without profiles, e.g. the Helm chart, set the
# flag). The crawler is not part of the ai module yet.
profiles=",$(printf '%s' "${COMPOSE_PROFILES:-}" | tr -d ' '),"
has_profile() { case "$profiles" in *,"$1",*) return 0 ;; *) return 1 ;; esac; }
flag_of() { if has_profile "$1"; then echo true; else echo false; fi; }
def AI_SERVICE_ENABLED "$(flag_of ai)"
def PUSH_ENABLED "$(flag_of push)"
def PLAYGROUND_ENABLED "$(flag_of playground)"
def MCP_ENABLED "$(flag_of mcp)"
def UPTIME_ENABLED "$(flag_of uptime)"
def CALLS_ENABLED "$(flag_of calls)"
AI_MODULE="$AI_SERVICE_ENABLED"; PUSH_MODULE="$PUSH_ENABLED"; PLAYGROUND_MODULE="$PLAYGROUND_ENABLED"
MCP_MODULE="$MCP_ENABLED"; UPTIME_MODULE="$UPTIME_ENABLED"; CALLS_MODULE="$CALLS_ENABLED"
# For the admin panel's module cards (backend.env ETHORA_MODULES and the
# internal URLs of the modules the API has no other address for).
ETHORA_MODULES=""
for _m in ai:$AI_MODULE push:$PUSH_MODULE playground:$PLAYGROUND_MODULE mcp:$MCP_MODULE uptime:$UPTIME_MODULE calls:$CALLS_MODULE; do
  [ "${_m#*:}" != true ] || ETHORA_MODULES="$ETHORA_MODULES${ETHORA_MODULES:+,}${_m%%:*}"
done
# `none` (not empty): this install reports that it runs no module.
[ -n "$ETHORA_MODULES" ] || ETHORA_MODULES=none
export ETHORA_MODULES
export MCP_INTERNAL_URL=""; [ "$MCP_MODULE" != true ] || MCP_INTERNAL_URL="${ETHORA_MCP_URL:-http://mcp:3030}"
export PLAYGROUND_INTERNAL_URL=""; [ "$PLAYGROUND_MODULE" != true ] || PLAYGROUND_INTERNAL_URL="${ETHORA_PLAYGROUND_URL:-http://playground:3020}"
export UPTIME_INTERNAL_URL=""; [ "$UPTIME_MODULE" != true ] || UPTIME_INTERNAL_URL="${ETHORA_UPTIME_URL:-http://uptime:8099}"
export TRANSLATE_URL="${TRANSLATE_URL:-}"
export TRANSLATE_TIMEOUT_MS="${TRANSLATE_TIMEOUT_MS:-}"
export TRANSLATE_MODE="${TRANSLATE_MODE:-}"
if [ -n "$PUBLIC_URL" ] && { [ "$PLAYGROUND_MODULE" = true ] || [ "$MCP_MODULE" = true ] || [ "$UPTIME_MODULE" = true ] || [ "$CALLS_MODULE" = true ]; }; then
  die "the playground, mcp, uptime and calls modules need hosts of their own (ROOT_DOMAIN), not a one-origin install (PUBLIC_URL)"
fi
def MCP_ENABLE_DANGEROUS_TOOLS true
def MCP_OPENAI_APPS_CHALLENGE ""
def UPTIME_AUTH_USER admin
def ETHORA_INSTALL_KIND compose
def PUSH_PLATFORM_PROJECT_ID ""
def PUSH_GATEWAY_URL ""
def PUSH_GATEWAY_TOKEN ""
def PLAYGROUND_APP_ID ""
def PLAYGROUND_APP_SECRET ""
def REACTION_PUSHES_ENABLED true
def ERRORS_PUSH_DSN ""
export PUSH_PORT=8098 MCP_PORT=3030 UPTIME_PORT=8099 PLAYGROUND_PORT=3020
def BLOCKCHAIN_ENABLED false
def DOCS_PARSE_ENABLED "$AI_MODULE"
def CRAWLER_ENABLED false
def AI_FEATURE_ENABLED "$AI_MODULE"
def AI_API_URL https://api.openai.com/v1
def AI_API_KEY ""
def AI_CHAT_MODEL gpt-5.6-luna
def AI_EMBEDDING_MODEL text-embedding-3-small
# Long agent replies; empty = the AI service default.
def AI_REPLY_MAX_TOKENS ""
def AI_REPLY_MAX_CONTINUATIONS ""
def AI_REPLY_TRUNCATED_NOTE ""
def AI_REPLY_DEADLINE_SEC ""
def AI_LLM_REQUEST_TIMEOUT_SEC ""
def AI_CONVERSATION_MAX_LAST_REPLY_TOKENS ""
def ERRORS_AI_DSN ""
def ENABLE_SWAGGER true
def ENABLE_SWAGGER_INTERNAL false
def DEFAULT_ROOMS_INACTIVE_DAYS 0
# Sign in with Apple: token verification for these client ids and token
# revocation on account deletion (team id, key id, one-line private key).
def APPLE_TEAM_ID ""
def APPLE_SIGNIN_KEY_ID ""
def APPLE_SIGNIN_PRIVATE_KEY ""
def APPLE_SIGNIN_CLIENT_IDS ""
def EMAIL_TLD_VALIDATION off
def RATE_LIMIT_DISABLED false
def REFRESH_TOKEN_TTL_DAYS 7
def REFRESH_REUSE_POLICY log_only
def XMPP_JWT_TTL 10m
def XMPP_JWT_WIDGET_TTL 100d
# The bundle's Caddy sets no request body limit: the API publishes none
# (empty), only its per-file document limit.
def API_CLIENT_MAX_BODY_SIZE ""
def POSTMARK_ENABLED false
def POSTMARK_FROM_EMAIL noreply@ethoramail.com
def POSTMARK_FROM_NAME "Ethora Platform"
def POSTMARK_SUBJECT_PREFIX Ethora
def FEEDBACK_RETENTION_DAYS 180
def ANALYTICS_ENABLED false
def REPORT_DAILY_SCHEDULE "30 8 * * *"
def REPORT_WEEKLY_SCHEDULE "30 8 * * 1"
def REPORT_MONTHLY_SCHEDULE "30 8 1 * *"
def STRIPE_ENABLED false
def IAP_ENABLED false
def FIREBASE_ENABLED false
def HUBSPOT_ENABLED false
def HUBSPOT_REGION na1
def IMMUTABLE_LOGS_ENABLED false
def ETHORA_LICENSE_CALL_HOME true
def VIDEO_CALLS_ENABLED "$CALLS_MODULE"
def E2EE_ENABLED false
# Community pages (a licensed feature of the API): the default of the server
# switch, and where the API fetches the chat bundle the pages load (the web
# app's build, served by the frontend service).
def COMMUNITY_ENABLED false
def COMMUNITY_CLIENT_URL "$ETHORA_FRONTEND_URL/community-client"
def DISABLE_FIREBASE false
def DISABLE_GA true
def DISABLE_CLARITY true
# Error tracker (deploy/monitoring/README.md, "Errors"): a DSN in .env makes
# the API or the web app report to a Bugsink; empty, nothing is reported. The
# policy mirrors the installer's default.
def ERRORS_API_DSN ""
def ERRORS_WEB_DSN ""
def ERRORS_ENVIRONMENT "$ROOT_DOMAIN"
def ERRORS_SEND_PII true

# Whole-line placeholders in the env templates. The values are the
# production (non-localhost) branch of setup-env.sh replace_template(), with
# the compose service names where the installer uses 127.0.0.1.
export ROOT_DOMAIN_PLACEHOLDER="ROOT_DOMAIN=$ROOT_DOMAIN"
export XMPP_PATH_PLACEHOLDER="XMPP_PATH=$ETHORA_XMPP_URL/api"
export MINIO_SECURE_URL_PLACEHOLDER="MINIO_SECURE_URL=${SECURE_FILES_DOMAIN:+https://$SECURE_FILES_DOMAIN}"
if [ -z "$PUBLIC_URL" ]; then
  web_url="https://$WEB_DOMAIN"; api_url="https://$API_DOMAIN"; files_url="https://$FILES_DOMAIN"
  xmpp_ws="wss://$XMPP_DOMAIN/ws"
  export AUTH_COOKIE_DOMAIN_PLACEHOLDER="AUTH_COOKIE_DOMAIN=.$ROOT_DOMAIN"
  export VITE_API_PLACEHOLDER="VITE_API=https://$API_DOMAIN/v1"
  export VITE_API_V2_PLACEHOLDER="VITE_API_V2=https://$API_DOMAIN/v2"
  export VITE_APP_XMPP_SERVICE_PLACEHOLDER="VITE_APP_XMPP_SERVICE=wss://$XMPP_DOMAIN/ws"
else
  web_url="$PUBLIC_URL"; api_url="$PUBLIC_URL"; files_url="$PUBLIC_URL"
  xmpp_ws="$ws_origin/ws"
  export AUTH_COOKIE_DOMAIN_PLACEHOLDER="AUTH_COOKIE_DOMAIN="
  # The web app resolves __ETHORA_ORIGIN__ / __ETHORA_ORIGIN_WS__ against
  # window.location when it loads (frontend-start.sh), so the API follows
  # whatever address the install was opened by. XMPP does
  # not: the web client names its XMPP domain after the WebSocket host, so it
  # always connects to PUBLIC_URL itself.
  export VITE_API_PLACEHOLDER="VITE_API=__ETHORA_ORIGIN__/v1"
  export VITE_API_V2_PLACEHOLDER="VITE_API_V2=__ETHORA_ORIGIN__/v2"
  export VITE_APP_XMPP_SERVICE_PLACEHOLDER="VITE_APP_XMPP_SERVICE=$xmpp_ws"
fi
export DEFAULT_APP_URL_PLACEHOLDER="DEFAULT_APP_URL=$web_url"
export VERIFY_EMAIL_WEB_URL_PLACEHOLDER="VERIFY_EMAIL_WEB_URL=$web_url/verifyEmail"
export TEMP_PASSSORD_WEB_URL_PLACEHOLDER="TEMP_PASSSORD_WEB_URL=$web_url/tempPassword"
export XMPP_SERVICE_PLACEHOLDER="XMPP_SERVICE=$xmpp_ws"
export MINIO_URL_PLACEHOLDER="MINIO_URL=$files_url"

# Website chat widget (ai module): its own host next to the others, or
# /widget/ on one origin. The URLs reach the web app (frontend.env, the embed
# snippet on the AI Widget tab) and the widget bundle (widget.env); without
# the module they are empty, as on a host install without widget hosting.
hostport_of() { u="${1#*://}"; printf '%s' "${u%%/*}"; }
widget_url=""
if [ "$AI_MODULE" = true ]; then
  if [ -z "$PUBLIC_URL" ]; then
    case "$(printf '%s' "${WIDGET_DOMAIN:-}" | tr 'A-Z' 'a-z')" in
      ""|off|none|false|no) WIDGET_DOMAIN="widget.$ROOT_DOMAIN" ;;
    esac
    widget_url="https://$WIDGET_DOMAIN"
  else
    WIDGET_DOMAIN=""
    widget_url="$PUBLIC_URL/widget"
  fi
  export WIDGET_URL="$widget_url/assistant.js" WIDGET_VERSIONED_URL="$widget_url/assistant$WIDGET_SCRIPT_VERSION.js"
else
  WIDGET_DOMAIN=""
  export WIDGET_URL="" WIDGET_VERSIONED_URL=""
fi
export WIDGET_DOMAIN
export WIDGET_API_URL="$api_url/v1" WIDGET_XMPP_DOMAIN="$XMPP_DOMAIN" WIDGET_XMPP_WS_URL="$xmpp_ws"
export WIDGET_XMPP_CONFERENCE="conference.$XMPP_DOMAIN" WIDGET_QR_URL="$web_url/app/chat/?qrChatId="
# ai-service joins ejabberd over the compose network, never through the proxy.
export AI_SERVICE_XMPP_SERVICE_PLACEHOLDER="XMPP_SERVICE=ws://$(hostport_of "$ETHORA_XMPP_URL")/ws"
export PLATFORM_API_URL="$ETHORA_API_URL"

# Hosts of the playground, mcp, uptime and calls modules (five-host layout only).
module_host() { # module_host VAR default-prefix on|off
  eval "v=\${$1:-}"
  if [ "$3" != true ]; then v=""; else
    case "$(printf '%s' "$v" | tr 'A-Z' 'a-z')" in ""|off|none|false|no) v="$2.$ROOT_DOMAIN" ;; esac
  fi
  export "$1=$v"
}
module_host PLAYGROUND_DOMAIN playground "$PLAYGROUND_MODULE"
module_host MCP_DOMAIN mcp "$MCP_MODULE"
module_host UPTIME_DOMAIN uptime "$UPTIME_MODULE"
module_host TURN_DOMAIN turn "$CALLS_MODULE"
module_host LIVEKIT_DOMAIN livekit "$CALLS_MODULE"
playground_url="${PLAYGROUND_DOMAIN:+https://$PLAYGROUND_DOMAIN}"
uptime_url="${UPTIME_DOMAIN:+https://$UPTIME_DOMAIN}"
# Calls module: LiveKit (group calls) and coturn (peer-to-peer calls). The API
# reaches LiveKit over the compose network and hands clients the public URL;
# WEBRTC_HOST / WEBRTC_API_KEY / WEBRTC_API_SECRET are lines of backend.env.template,
# the rest is appended to backend.env below. The key pair is LiveKit's and also
# signs its webhooks to the API.
if [ "$CALLS_MODULE" = true ]; then
  export WEBRTC_HOST="$ETHORA_LIVEKIT_URL" WEBRTC_API_KEY="$LIVEKIT_API_KEY" WEBRTC_API_SECRET="$LIVEKIT_API_SECRET"
  WEBRTC_PUBLIC_URL="wss://$LIVEKIT_DOMAIN"
  # The web app's LiveKit address (the calls switch itself is VIDEO_CALLS_ENABLED).
  def LIVEKIT_URL "$WEBRTC_PUBLIC_URL"
  export TURN_REALM="$ROOT_DOMAIN"
  TURN_URLS="turn:$TURN_DOMAIN:3478?transport=udp,turn:$TURN_DOMAIN:3478?transport=tcp"
  TURN_STUN_URLS="stun:$TURN_DOMAIN:3478"
  # The renderer's template lines: a set address is used as given, an unset one
  # leaves a comment (coturn looks its address up at start, LiveKit asks STUN).
  export TURN_EXTERNAL_IP_LINE="# external-ip: not set"
  [ -z "${TURN_EXTERNAL_IP:-}" ] || TURN_EXTERNAL_IP_LINE="external-ip=$TURN_EXTERNAL_IP"
  export LIVEKIT_USE_EXTERNAL_IP=true LIVEKIT_NODE_IP_LINE="# node_ip: not set"
  if [ -n "${LIVEKIT_NODE_IP:-}" ]; then LIVEKIT_USE_EXTERNAL_IP=false; LIVEKIT_NODE_IP_LINE="node_ip: $LIVEKIT_NODE_IP"; fi
  export LIVEKIT_WEBHOOK_URL="$ETHORA_API_URL/v1/chats/call/webhook"
fi
# Hosted MCP server: its public URL for the web app's "AI assistants" page,
# and the API's OAuth authorization server (issuer = the API's public URL),
# with the login and sign-up rate limits the host installer raises for it.
export MCP_PUBLIC_URL="${MCP_DOMAIN:+https://$MCP_DOMAIN/mcp}"
if [ "$MCP_MODULE" = true ]; then
  def OAUTH_ISSUER "$api_url"
  def RATE_LIMIT_AUTH_LOGIN_MAX 120
  def RATE_LIMIT_AUTH_SIGNUP_MAX 30
else
  def OAUTH_ISSUER ""
fi

# ------------------------------------------------------------- render --
# render TEMPLATE OUT: literal substitution of {{NAME}} with $NAME (empty
# when unset, like setup-env.sh's ${NAME:-}) and of whole-line NAME_PLACEHOLDER
# with $NAME_PLACEHOLDER. Values are read from ENVIRON, never from the awk
# program text, so secrets need no escaping. Template-language lines
# ({{#if ...}}, {{/if}}) are dropped; their content stays, as in the installer.
render() {
  awk '
    /^[[:space:]]*\{\{[#\/]/ { next }
    /^[A-Z0-9_]+_PLACEHOLDER[[:space:]]*$/ {
      key = $1
      if (key in ENVIRON) { print ENVIRON[key] } else { print; unresolved[key] = 1 }
      next
    }
    {
      line = $0; out = ""
      while (match(line, /\{\{[A-Z0-9_]+\}\}/)) {
        name = substr(line, RSTART + 2, RLENGTH - 4)
        out = out substr(line, 1, RSTART - 1) ((name in ENVIRON) ? ENVIRON[name] : "")
        line = substr(line, RSTART + RLENGTH)
      }
      print out line
    }
    END { for (k in unresolved) printf("[config] WARN: unresolved placeholder %s\n", k) > "/dev/stderr" }
  ' "$1" > "$2"
}

# set_env_line FILE KEY VALUE: replace the KEY= line (every occurrence).
set_env_line() {
  awk -v k="$2" -v v="$3" 'index($0, k "=") == 1 { print k "=" v; next } { print }' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}

stage="$(mktemp -d "${TMPDIR:-/tmp}/ethora-config.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/api" "$stage/frontend" "$stage/xmpp"

for t in backend.env.template frontend.env.template; do
  [ -f "$TEMPLATES/$t" ] || die "template not found: $TEMPLATES/$t (is ./templates mounted?)"
done

# backend.env
render "$TEMPLATES/backend.env.template" "$stage/api/backend.env"
set_env_line "$stage/api/backend.env" MONGO_URI "${ETHORA_MONGO_URI:-mongodb://mongo:27017/$MONGO_DB?directConnection=true}"
set_env_line "$stage/api/backend.env" CHAT_DATABASE "${ETHORA_CHAT_DATABASE_URI:-mongodb://mongo:27017/chat_archive?directConnection=true}"
set_env_line "$stage/api/backend.env" AI_SERVICE_MONGO_URI "${ETHORA_AI_SERVICE_MONGO_URI:-mongodb://mongo:27017/aiservice?directConnection=true}"
set_env_line "$stage/api/backend.env" REDIS_HOST "$ETHORA_REDIS_HOST"
set_env_line "$stage/api/backend.env" MAM_PG_HOST "$ETHORA_POSTGRES_HOST"
set_env_line "$stage/api/backend.env" MAM_PG_USER "$ETHORA_POSTGRES_USER"
set_env_line "$stage/api/backend.env" MAM_PG_DATABASE "$ETHORA_POSTGRES_DATABASE"
set_env_line "$stage/api/backend.env" MINIO_HOST "$ETHORA_MINIO_HOST"
set_env_line "$stage/api/backend.env" MINIO_PORT "$MINIO_PORT"
set_env_line "$stage/api/backend.env" AI_SERVICE_URL "$ETHORA_AI_SERVICE_URL"
set_env_line "$stage/api/backend.env" DOCS_PARSE_URL "$ETHORA_DOCS_PARSE_URL"
set_env_line "$stage/api/backend.env" PUSH_SERVER_URL "$ETHORA_PUSH_URL"
ai_internal_url=""; docs_parse_internal_url=""
if [ "$AI_MODULE" = true ]; then ai_internal_url="$ETHORA_AI_SERVICE_URL"; docs_parse_internal_url="$ETHORA_DOCS_PARSE_URL"; fi
push_internal_url=""; [ "$PUSH_MODULE" != true ] || push_internal_url="$ETHORA_PUSH_URL"
{
  echo "# Rendered by the compose bundle's config service from backend.env.template"
  echo "# on every 'docker compose up'. Edit .env, not this file."
  cat "$stage/api/backend.env"
  echo
  echo "# Compose bundle: the public entry points (scripts/verify.js reads them)."
  echo "ETHORA_PUBLIC_WEB_URL=$web_url"
  echo "ETHORA_PUBLIC_API_URL=$api_url"
  echo "ETHORA_PUBLIC_FILES_URL=$files_url"
  echo "ETHORA_PUBLIC_SECURE_FILES_URL=${SECURE_FILES_DOMAIN:+https://$SECURE_FILES_DOMAIN}"
  echo "ETHORA_PUBLIC_XMPP_WS_URL=$xmpp_ws"
  echo "ETHORA_PUBLIC_WIDGET_URL=$WIDGET_URL"
  echo "# The API as the other services reach it (scripts/init.sh)."
  echo "API_INTERNAL_URL=$ETHORA_API_URL"
  echo "# The ai module's services as verify.js reaches them (empty without the module)."
  echo "AI_SERVICE_INTERNAL_URL=$ai_internal_url"
  echo "DOCS_PARSE_INTERNAL_URL=$docs_parse_internal_url"
  echo "# The other modules (verify.js): switches, public URLs and internal endpoints, empty when off"
  echo "# (MCP_INTERNAL_URL and UPTIME_INTERNAL_URL come from the template, with ETHORA_MODULES)."
  echo "PUSH_ENABLED=$PUSH_MODULE"
  echo "PLAYGROUND_ENABLED=$PLAYGROUND_MODULE"
  echo "MCP_ENABLED=$MCP_MODULE"
  echo "UPTIME_ENABLED=$UPTIME_MODULE"
  echo "ETHORA_PUBLIC_PLAYGROUND_URL=$playground_url"
  echo "ETHORA_PUBLIC_MCP_URL=$MCP_PUBLIC_URL"
  echo "ETHORA_PUBLIC_UPTIME_URL=$uptime_url"
  echo "PUSH_INTERNAL_URL=$push_internal_url"
  echo "UPTIME_AUTH_USER=$UPTIME_AUTH_USER"
  echo "UPTIME_AUTH_PASSWORD=$UPTIME_AUTH_PASSWORD"
  echo "# The updater (profile updater): Update now / Roll back in the admin panel. Empty when off."
  if has_profile updater && [ -n "${UPDATER_SECRET:-}" ]; then
    echo "ETHORA_UPDATER_URL=${ETHORA_UPDATER_URL:-http://updater:8090}"
    echo "ETHORA_UPDATER_SECRET=$UPDATER_SECRET"
  else
    echo "ETHORA_UPDATER_URL="
    echo "ETHORA_UPDATER_SECRET="
  fi
  if [ "$CALLS_MODULE" = true ]; then
    echo "# Calls module: LiveKit for group calls (WEBRTC_HOST, WEBRTC_API_KEY and WEBRTC_API_SECRET are above)"
    echo "# and coturn for peer-to-peer calls. Absent without the module."
    echo "WEBRTC_PUBLIC_URL=$WEBRTC_PUBLIC_URL"
    echo "CALLS_P2P_ENABLED=true"
    echo "TURN_URLS=$TURN_URLS"
    echo "TURN_STUN_URLS=$TURN_STUN_URLS"
    echo "TURN_SECRET=$TURN_SECRET"
    echo "TURN_CREDENTIAL_TTL_SECONDS=86400"
  fi
} > "$stage/api/backend.env.tmp" && mv "$stage/api/backend.env.tmp" "$stage/api/backend.env"

# push, playground, mcp, uptime and calls modules.
mkdir -p "$stage/push" "$stage/playground" "$stage/mcp" "$stage/uptime" "$stage/uptime-db" "$stage/livekit" "$stage/coturn"
if [ "$PUSH_MODULE" = true ]; then
  [ -f "$TEMPLATES/push.env.template" ] || die "template not found: $TEMPLATES/push.env.template (push module)"
  export PUSH_UPLOADS_DIR=/app/push/uploads
  render "$TEMPLATES/push.env.template" "$stage/push/push.env"
  set_env_line "$stage/push/push.env" MONGO_URI "${ETHORA_MONGO_URI:-mongodb://mongo:27017/$MONGO_DB?directConnection=true}"
  set_env_line "$stage/push/push.env" REDIS_HOST "$ETHORA_REDIS_HOST"
  set_env_line "$stage/push/push.env" API_INTERNAL_URL "$ETHORA_API_URL"
fi
if [ "$PLAYGROUND_MODULE" = true ]; then
  # What the host installer writes to the playground's .env.local. The
  # playground mints tokens of the app it runs as for anonymous visitors, so
  # it runs as the app the operator names (PLAYGROUND_APP_ID /
  # PLAYGROUND_APP_SECRET in .env), best a sandbox app of its own.
  [ -n "$PLAYGROUND_APP_ID" ] && [ -n "$PLAYGROUND_APP_SECRET" ] \
    || die "the playground module needs PLAYGROUND_APP_ID and PLAYGROUND_APP_SECRET in .env (an app created for it in the admin panel)"
  {
    echo "ETHORA_CHAT_API_URL=$api_url"
    echo "NEXT_PUBLIC_ETHORA_CHAT_API_URL=$api_url"
    echo "ETHORA_CHAT_APP_ID=$PLAYGROUND_APP_ID"
    echo "ETHORA_CHAT_APP_SECRET=$PLAYGROUND_APP_SECRET"
    echo "NEXT_PUBLIC_BACKEND_URL=$playground_url"
    echo "PORT=$PLAYGROUND_PORT"
  } > "$stage/playground/playground.env"
fi
if [ "$MCP_MODULE" = true ]; then
  [ -f "$TEMPLATES/mcp.env.template" ] || die "template not found: $TEMPLATES/mcp.env.template (mcp module)"
  render "$TEMPLATES/mcp.env.template" "$stage/mcp/mcp.env"
  set_env_line "$stage/mcp/mcp.env" ETHORA_API_URL "$ETHORA_API_URL/v1"
fi
if [ "$UPTIME_MODULE" = true ]; then
  for t in uptime.env.template uptime-config.yml.template; do
    [ -f "$TEMPLATES/$t" ] || die "template not found: $TEMPLATES/$t (uptime module)"
  done
  export UPTIME_DATABASE_URL="postgresql://uptime:$UPTIME_POSTGRES_PASSWORD@${ETHORA_UPTIME_POSTGRES_HOST:-uptime-db}:${ETHORA_UPTIME_POSTGRES_PORT:-5432}/uptime"
  export UPTIME_PUBLIC_ENABLED="${UPTIME_PUBLIC_ENABLED:-true}" UPTIME_ETHORA_ENABLED="${UPTIME_ETHORA_ENABLED:-false}"
  export UPTIME_MCP_ENABLED="$MCP_MODULE" UPTIME_MCP_PUBLIC_ENABLED="$MCP_MODULE" UPTIME_MCP_DOMAIN="${MCP_DOMAIN:-mcp.localhost}"
  export UPTIME_B2B_APP_ID="" UPTIME_B2B_APP_SECRET=""
  render "$TEMPLATES/uptime.env.template" "$stage/uptime/uptime.env"
  set_env_line "$stage/uptime/uptime.env" ETHORA_API_BASE "$ETHORA_API_URL"
  set_env_line "$stage/uptime/uptime.env" ETHORA_XMPP_API_URL "$ETHORA_XMPP_URL/api"
  set_env_line "$stage/uptime/uptime.env" ETHORA_XMPP_SERVICE "ws://$(hostport_of "$ETHORA_XMPP_URL")/ws"
  set_env_line "$stage/uptime/uptime.env" UPTIME_CONFIG /ethora/config/uptime/uptime.yml
  # The checks reach the services by their compose names, not the docker host.
  render "$TEMPLATES/uptime-config.yml.template" "$stage/uptime/uptime.yml"
  sed -i -e "s|host.docker.internal:$BACKEND_PORT|$(hostport_of "$ETHORA_API_URL")|g" \
         -e "s|host.docker.internal:$MINIO_PORT|$ETHORA_MINIO_HOST:$MINIO_PORT|g" \
         -e "s|host.docker.internal:$MCP_PORT|$(hostport_of "$ETHORA_MCP_URL")|g" "$stage/uptime/uptime.yml"
  printf '%s' "$UPTIME_AUTH_PASSWORD" > "$stage/uptime/auth-password"
  printf '%s' "$UPTIME_POSTGRES_PASSWORD" > "$stage/uptime-db/password"
fi

if [ "$CALLS_MODULE" = true ]; then
  for t in livekit.yaml.template coturn.conf.template; do
    [ -f "$TEMPLATES/$t" ] || die "template not found: $TEMPLATES/$t (calls module)"
  done
  render "$TEMPLATES/livekit.yaml.template" "$stage/livekit/livekit.yaml"
  render "$TEMPLATES/coturn.conf.template" "$stage/coturn/turnserver.conf"
fi

# ai module: ai-service.env, docs-parse.env, widget.env, the bundled
# Postgres' password and the widget bundle's static server.
mkdir -p "$stage/ai" "$stage/ai-postgres" "$stage/widget"
if [ "$AI_MODULE" = true ]; then
  for t in ai-service.env.template docs-parse.env.template widget.env.template; do
    [ -f "$TEMPLATES/$t" ] || die "template not found: $TEMPLATES/$t (ai module)"
  done
  export AI_PG_URL="${AI_PG_URL:-postgresql://ai_embeddings:$AI_POSTGRES_PASSWORD@${ETHORA_AI_POSTGRES_HOST:-ai-postgres}:${ETHORA_AI_POSTGRES_PORT:-5432}/ai_service_embeddings_db}"
  render "$TEMPLATES/ai-service.env.template" "$stage/ai/ai-service.env"
  set_env_line "$stage/ai/ai-service.env" MONGO_URL "${ETHORA_AI_SERVICE_MONGO_URI:-mongodb://mongo:27017/aiservice?directConnection=true}"
  set_env_line "$stage/ai/ai-service.env" BACKEND_MONGO_URL "${ETHORA_MONGO_URI:-mongodb://mongo:27017/$MONGO_DB?directConnection=true}"
  render "$TEMPLATES/docs-parse.env.template" "$stage/ai/docs-parse.env"
  render "$TEMPLATES/widget.env.template" "$stage/widget/widget.env"
  printf 'WIDGET_SCRIPT_VERSION=%s\n' "$WIDGET_SCRIPT_VERSION" >> "$stage/widget/widget.env"
  printf '%s' "$AI_POSTGRES_PASSWORD" > "$stage/ai-postgres/password"
  # The widget service (caddy) serves the exported bundle: the cache policy
  # of the host installer's widget vhost, and CORS for the pdf.js modules a
  # page on another origin imports.
  printf ':8080 {\n\troot * /widget\n\t@versioned path_regexp ^/assistant[0-9]{4}\\.js(\\.map)?$\n\t@pdfjs path /pdfjs/*\n\t@rest not path_regexp ^/(assistant[0-9]{4}\\.js(\\.map)?|pdfjs/.*)$\n\theader @rest Cache-Control "public, max-age=300"\n\theader @versioned Cache-Control "public, max-age=31536000, immutable"\n\theader @pdfjs Cache-Control "public, max-age=86400"\n\theader @pdfjs Access-Control-Allow-Origin "*"\n\tfile_server\n}\n' > "$stage/widget/Caddyfile"
fi

# frontend.env
render "$TEMPLATES/frontend.env.template" "$stage/frontend/frontend.env"

# ejabberd.yml + jwt.key: the production branch of setup-ejabberd-config.sh.
[ -f "$DIST/ejabberd-prod.yml" ] || die "$DIST/ejabberd-prod.yml not found; the config service must run the ethora-xmpp image"
cfg="$stage/xmpp/ejabberd.yml"
cp "$DIST/ejabberd-prod.yml" "$cfg"
export TRACK_MEMBER_URL="${TRACK_MEMBER_URL:-$ETHORA_API_URL/v1/chats/track-member}"
export TRACK_LAST_MESSAGE_URL="${TRACK_LAST_MESSAGE_URL:-$ETHORA_API_URL/v1/chats/track-last-message}"
export TRACK_MESSAGE_URL="${TRACK_MESSAGE_URL:-$ETHORA_API_URL/v1/chats/archive-message}"
export HISTORY_ACCESS_URL="${HISTORY_ACCESS_URL:-$ETHORA_API_URL/v1/chats/history-access}"
export TRACK_PRESENCE_URL="${TRACK_PRESENCE_URL:-$ETHORA_API_URL/v1/chats/track-presence}"
export MESSAGE_AUDIT_URL="${MESSAGE_AUDIT_URL:-$ETHORA_API_URL/v1/chats/message-audit}"
# ejabberd's offline pushes: the push service itself with the push module,
# else the public URL the host installer uses (answers 404 without the module).
if [ "$PUSH_MODULE" = true ]; then PUSH_COMMON_POST_URL="${PUSH_COMMON_POST_URL:-$ETHORA_PUSH_URL/api/v2/push}"
else PUSH_COMMON_POST_URL="${PUSH_COMMON_POST_URL:-https://$API_DOMAIN/push/api/v2/push}"; fi
PUSH_VOIP_POST_URL="${PUSH_VOIP_POST_URL:-http://host.docker.internal:7778/api/v1/voippush}"
push_token="${B2B_PUSH_SECRET:-$INTERNAL_REQUESTS_SECRET}"
admin_jid="admin@$XMPP_DOMAIN"

# Values go into sed replacement text below: escape \, | (the delimiter) and
# & so an operator-chosen password with those characters renders literally.
esc() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }
E_XMPP_DOMAIN="$(esc "$XMPP_DOMAIN")"
E_ADMIN_JID="$(esc "$admin_jid")"
# ejabberd.yml is YAML: inside the double quotes of sql_password a backslash
# or a quote has to be escaped (generated passwords never carry them).
yaml_dq() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
E_POSTGRES_PASSWORD="$(esc "$(yaml_dq "$POSTGRES_PASSWORD")")"
E_XMPP_SECRET="$(esc "$XMPP_SECRET")"
E_TRACK_MEMBER_URL="$(esc "$TRACK_MEMBER_URL")"
E_TRACK_LAST_MESSAGE_URL="$(esc "$TRACK_LAST_MESSAGE_URL")"
E_TRACK_MESSAGE_URL="$(esc "$TRACK_MESSAGE_URL")"
E_HISTORY_ACCESS_URL="$(esc "$HISTORY_ACCESS_URL")"
E_TRACK_PRESENCE_URL="$(esc "$TRACK_PRESENCE_URL")"
E_MESSAGE_AUDIT_URL="$(esc "$MESSAGE_AUDIT_URL")"
E_PUSH_COMMON_POST_URL="$(esc "$PUSH_COMMON_POST_URL")"
E_PUSH_VOIP_POST_URL="$(esc "$PUSH_VOIP_POST_URL")"
E_PUSH_TOKEN="$(esc "$push_token")"
E_TRANSLATE_URL="$(esc "${TRANSLATE_URL:-}")"

# hosts
sed -i "/^hosts:/,/^[a-z]/s|^  -.*|  - $E_XMPP_DOMAIN|" "$cfg"
# acl admin / apicommands
sed -i \
  -e "/^  admin:/,/^  [a-z]/ s|^[ ]*- \"[^\"]*\"|      - \"$E_ADMIN_JID\"|g" \
  -e "/^  apicommands:/,/^  [a-z]/ s|^[ ]*- \"[^\"]*\"|      - \"$E_ADMIN_JID\"|g" \
  "$cfg"
# sql: PostgreSQL (the template carries sql_type pgsql and the compose
# defaults postgres / 5432 / ejabberd / ejabberd; every key is written so a
# template from before the move would be converted too).
sql_key() { # sql_key NAME VALUE: replace the top-level line, or add it after sql_type
  if grep -q "^$1:" "$cfg"; then sed -i "s|^$1:.*|$1: $2|" "$cfg"
  else awk -v l="$1: $2" '{ print } /^sql_type:/ { print l }' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"; fi
}
grep -q '^sql_type:' "$cfg" || printf '\nsql_type: pgsql\n' >> "$cfg"
sql_key sql_type pgsql
sql_key sql_server "\"$(esc "$ETHORA_POSTGRES_HOST")\""
sql_key sql_port "$POSTGRES_PORT"
sql_key sql_database "\"$(esc "$ETHORA_POSTGRES_DATABASE")\""
sql_key sql_username "\"$(esc "$ETHORA_POSTGRES_USER")\""
sql_key sql_password "\"$E_POSTGRES_PASSWORD\""
# tracking modules
sed -i \
  -e "/^  mod_track_member:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"$E_TRACK_MEMBER_URL\"|g" \
  -e "/^  mod_track_member:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"$E_XMPP_SECRET\"|g" \
  -e "/^  mod_track_last_message:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"$E_TRACK_LAST_MESSAGE_URL\"|g" \
  -e "/^  mod_track_last_message:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"$E_XMPP_SECRET\"|g" \
  "$cfg"
if grep -q "^  mod_track_message:" "$cfg"; then
  sed -i \
    -e "/^  mod_track_message:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"$E_TRACK_MESSAGE_URL\"|g" \
    -e "/^  mod_track_message:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"$E_XMPP_SECRET\"|g" \
    "$cfg"
fi
if grep -q "^  mod_history_access:" "$cfg"; then
  sed -i \
    -e "/^  mod_history_access:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"$E_HISTORY_ACCESS_URL\"|g" \
    -e "/^  mod_history_access:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"$E_XMPP_SECRET\"|g" \
    "$cfg"
fi
if grep -q "^  mod_track_presence:" "$cfg"; then
  sed -i \
    -e "/^  mod_track_presence:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"$E_TRACK_PRESENCE_URL\"|g" \
    -e "/^  mod_track_presence:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"$E_XMPP_SECRET\"|g" \
    "$cfg"
fi
# mod_edit / mod_delete ship as bare `{}` blocks: expand them into url/secret
# lines first (awk, so BusyBox and GNU produce the same text), then render.
for audit_mod in mod_edit mod_delete; do
  if grep -qE "^  $audit_mod:[[:space:]]*\{\}[[:space:]]*$" "$cfg"; then
    awk -v m="$audit_mod" '
      $0 ~ "^  " m ":[[:space:]]*\\{\\}[[:space:]]*$" { print "  " m ":"; print "    url: \"\""; print "    secret: \"\""; next }
      { print }' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
  fi
  if grep -q "^  $audit_mod:" "$cfg"; then
    sed -i \
      -e "/^  $audit_mod:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"$E_MESSAGE_AUDIT_URL\"|g" \
      -e "/^  $audit_mod:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"$E_XMPP_SECRET\"|g" \
      "$cfg"
  fi
done
# mod_offline_post
sed -i \
  -e "/^  mod_offline_post:/,/^  [a-z_]/ s|^[ ]*common_post_url:.*|    common_post_url: \"$E_PUSH_COMMON_POST_URL\"|g" \
  -e "/^  mod_offline_post:/,/^  [a-z_]/ s|^[ ]*voip_post_url:.*|    voip_post_url: \"$E_PUSH_VOIP_POST_URL\"|g" \
  -e "/^  mod_offline_post:/,/^  [a-z_]/ s|^[ ]*auth_token:.*|    auth_token: \"$E_PUSH_TOKEN\"|g" \
  "$cfg"
# certfiles
sed -i "s|/cert/[^\" ]*\\.pem|/cert/$E_XMPP_DOMAIN.pem|g" "$cfg"
# translate_url (only when set)
if [ -n "${TRANSLATE_URL:-}" ]; then
  sed -i "s|^\([[:space:]]*\)translate_url:.*|\1translate_url: \"$E_TRANSLATE_URL\"|" "$cfg"
fi
# translate_timeout in ms (only when set): the repo config has no such line, so
# add one after the active translate_url, same indent; replace it when present.
if [ -n "${TRANSLATE_TIMEOUT_MS:-}" ]; then
  case "$TRANSLATE_TIMEOUT_MS" in
    *[!0-9]*|'') die "TRANSLATE_TIMEOUT_MS must be a whole number of milliseconds (got '$TRANSLATE_TIMEOUT_MS')" ;;
  esac
  if grep -qE '^[[:space:]]*translate_timeout:' "$cfg"; then
    sed -i "s|^\([[:space:]]*\)translate_timeout:.*|\1translate_timeout: $TRANSLATE_TIMEOUT_MS|" "$cfg"
  else
    awk -v t="$TRANSLATE_TIMEOUT_MS" '
      { print }
      /^[[:space:]]*translate_url:/ && !done {
        match($0, /^[[:space:]]*/)
        print substr($0, 1, RLENGTH) "translate_timeout: " t
        done = 1
      }' "$cfg" > "$cfg.tmp" && cat "$cfg.tmp" > "$cfg" && rm -f "$cfg.tmp"
  fi
fi
# translate_mode (only when set): sync, async or on_demand. Added after the
# active translate_url when the config has no such line, replaced when present.
# The xmpp image must know the mode (ejabberd-docker with the async mode, with
# on_demand for that one), or ejabberd refuses to start.
if [ -n "${TRANSLATE_MODE:-}" ]; then
  case "$TRANSLATE_MODE" in
    sync|async|on_demand) ;;
    *) die "TRANSLATE_MODE must be sync, async or on_demand (got '$TRANSLATE_MODE')" ;;
  esac
  if grep -qE '^[[:space:]]*translate_mode:' "$cfg"; then
    sed -i "s|^\([[:space:]]*\)translate_mode:.*|\1translate_mode: $TRANSLATE_MODE|" "$cfg"
  else
    awk -v m="$TRANSLATE_MODE" '
      { print }
      /^[[:space:]]*translate_url:/ && !done {
        match($0, /^[[:space:]]*/)
        print substr($0, 1, RLENGTH) "translate_mode: " m
        done = 1
      }' "$cfg" > "$cfg.tmp" && cat "$cfg.tmp" > "$cfg" && rm -f "$cfg.tmp"
  fi
fi
# JWT SASL auth
k="$(printf '%s' "$XMPP_JWT_SECRET" | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '=')"
printf '{"kty":"oct","k":"%s"}' "$k" > "$stage/xmpp/jwt.key"
sed -i "s|^auth_method:.*|auth_method: [sql, jwt, anonymous]|" "$cfg"
if ! grep -qE "^jwt_key:" "$cfg"; then
  awk '{ print } /^auth_method:/ { print "jwt_key: \"/home/ejabberd/conf/jwt.key\""; print "jwt_jid_field: \"jid\"" }' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
fi

# Redis for ejabberd's event stream to the backend (ethora_callback in the
# xmpp image): with redis_server set, membership / archive / audit events go
# to a Redis stream that the jobs service consumes, instead of HTTP callbacks.
# The template may lack a final newline.
[ -z "$(tail -c 1 "$cfg")" ] || echo >> "$cfg"
printf '\n# Redis for the event stream to the backend (ethora_callback).\nredis_server: "%s"\nredis_port: %s\n' \
  "$ETHORA_REDIS_HOST" "$REDIS_PORT" >> "$cfg"

# xmpp-start.sh registers admin@<xmpp host> with this password.
printf '%s\n' "$XMPP_ADMIN_PASSWORD" > "$stage/xmpp/admin-password"

# Database credentials for the images' *_FILE variables. The MySQL one only
# exists on an install that ran releases before PostgreSQL (the one-time copy
# of that database reads it).
mkdir -p "$stage/postgres" "$stage/mysql" "$stage/minio"
printf '%s' "$POSTGRES_PASSWORD" > "$stage/postgres/password"
[ -z "$MYSQL_ROOT_PASSWORD" ] || printf '%s' "$MYSQL_ROOT_PASSWORD" > "$stage/mysql/root-password"
printf '%s' "$MINIO_ROOT_USER" > "$stage/minio/root-user"
printf '%s' "$MINIO_ROOT_PASSWORD" > "$stage/minio/root-password"

# Caddyfile: the template's {$NAME} placeholders (Caddy's own syntax), with
# the site blocks of the routing mode in {$ETHORA_SITES}.
if [ -z "$PUBLIC_URL" ]; then
  ETHORA_SITES="$(printf '%s {\n\timport api\n}\n%s {\n\timport web\n}\n%s {\n\timport xmpp\n}\n%s {\n\timport files\n}' \
    "$API_DOMAIN" "$WEB_DOMAIN" "$XMPP_DOMAIN" "$FILES_DOMAIN")"
  if [ -n "$SECURE_FILES_DOMAIN" ]; then
    ETHORA_SITES="$ETHORA_SITES$(printf '\n%s {\n\timport secure_files\n}' "$SECURE_FILES_DOMAIN")"
  fi
  if [ -n "$WIDGET_DOMAIN" ]; then
    ETHORA_SITES="$ETHORA_SITES$(printf '\n%s {\n\timport widget\n}' "$WIDGET_DOMAIN")"
  fi
  if [ -n "$PLAYGROUND_DOMAIN" ]; then
    ETHORA_SITES="$ETHORA_SITES$(printf '\n%s {\n\timport playground\n}' "$PLAYGROUND_DOMAIN")"
  fi
  if [ -n "$MCP_DOMAIN" ]; then
    ETHORA_SITES="$ETHORA_SITES$(printf '\n%s {\n\timport mcp\n}' "$MCP_DOMAIN")"
  fi
  if [ -n "$LIVEKIT_DOMAIN" ]; then
    ETHORA_SITES="$ETHORA_SITES$(printf '\n%s {\n\timport livekit\n}' "$LIVEKIT_DOMAIN")"
  fi
  if [ -n "$UPTIME_DOMAIN" ]; then
    # The bcrypt hash is computed by the caddy service at start from
    # uptime/auth-password and arrives as its environment variable.
    ETHORA_SITES="$ETHORA_SITES$(printf '\n%s {\n\timport security_headers\n\tbasic_auth {\n\t\t%s {$UPTIME_AUTH_HASH}\n\t}\n\treverse_proxy %s\n}' \
      "$UPTIME_DOMAIN" "$UPTIME_AUTH_USER" "$(hostport_of "$ETHORA_UPTIME_URL")")"
  fi
elif [ -n "${ETHORA_SITE_ADDRESS:-}" ]; then
  ETHORA_SITES="$(printf '%s {\n\timport single_origin\n}' "$ETHORA_SITE_ADDRESS")"
elif [ "$scheme" = https ]; then
  ETHORA_SITES="$(printf '%s {\n\timport single_origin\n}' "$hostport")"
else
  # Plain HTTP (a LAN appliance): any host name on the container's port 80,
  # which the platform or HTTP_PORT maps to the port in PUBLIC_URL.
  ETHORA_SITES="$(printf ':80 {\n\timport single_origin\n}')"
fi
# Custom host names of communities (COMMUNITY_HOSTS, comma separated): the
# whole host goes to the API's community pages (snippet community_host).
# Caddy gets their certificates, so only where it terminates TLS itself.
community_sites=""; seen_hosts=" $API_DOMAIN $WEB_DOMAIN $XMPP_DOMAIN $FILES_DOMAIN ${SECURE_FILES_DOMAIN:-} ${WIDGET_DOMAIN:-} "
for h in $(printf '%s' "${COMMUNITY_HOSTS:-}" | tr 'A-Z,' 'a-z '); do
  printf '%s' "$h" | grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$' \
    || die "COMMUNITY_HOSTS: '$h' is not a plain host name (no scheme, port, path or wildcard)"
  case "$seen_hosts" in *" $h "*) die "COMMUNITY_HOSTS: '$h' is listed twice or is one of the install's own hosts" ;; esac
  seen_hosts="$seen_hosts$h "
  community_sites="$community_sites$(printf '\n%s {\n\timport community_host\n}' "$h")"
done
if [ -n "$community_sites" ]; then
  if [ -n "${ETHORA_SITE_ADDRESS:-}" ] || { [ -n "$PUBLIC_URL" ] && [ "$scheme" != https ]; }; then
    log "COMMUNITY_HOSTS ignored: this proxy does not terminate TLS (one origin over plain HTTP, or a platform proxy in front)"
  else
    ETHORA_SITES="$ETHORA_SITES$community_sites"
  fi
fi
export ETHORA_SITES
export ETHORA_EXTRA_SITES="${ETHORA_EXTRA_SITES:-}"
export UPSTREAM_API="$(hostport_of "$ETHORA_API_URL")"
export UPSTREAM_WIDGET="$(hostport_of "$ETHORA_WIDGET_URL")"
export UPSTREAM_PLAYGROUND="$(hostport_of "$ETHORA_PLAYGROUND_URL")"
export UPSTREAM_MCP="$(hostport_of "$ETHORA_MCP_URL")"
export UPSTREAM_LIVEKIT="$(hostport_of "$ETHORA_LIVEKIT_URL")"
# Mobile apps reach the push service at api.<root>/push/ (the one-origin
# install's /push/ too); nothing is routed without the module.
ETHORA_PUSH_ROUTE=""
if [ "$PUSH_MODULE" = true ]; then
  ETHORA_PUSH_ROUTE="$(printf 'handle /push/* {\n\t\turi strip_prefix /push\n\t\treverse_proxy %s\n\t}' "$(hostport_of "$ETHORA_PUSH_URL")")"
fi
export ETHORA_PUSH_ROUTE
# One origin with the ai module: the widget under /widget/ (the upstream is
# written out, Caddy does not substitute inside a substituted value).
ETHORA_WIDGET_ROUTE=""
if [ -n "$PUBLIC_URL" ] && [ "$AI_MODULE" = true ]; then
  ETHORA_WIDGET_ROUTE="$(printf 'handle /widget/* {\n\t\turi strip_prefix /widget\n\t\treverse_proxy %s\n\t}' "$UPSTREAM_WIDGET")"
fi
export ETHORA_WIDGET_ROUTE
export UPSTREAM_XMPP="$(hostport_of "$ETHORA_XMPP_URL")"
export UPSTREAM_FRONTEND="$(hostport_of "$ETHORA_FRONTEND_URL")"
export UPSTREAM_MINIO="$ETHORA_MINIO_HOST:$MINIO_PORT"
mkdir -p "$stage/caddy"
if [ -f "$CADDYFILE_TEMPLATE" ]; then
  awk '
    /^[[:space:]]*#/ { print; next }
    {
      line = $0; out = ""
      while (match(line, /\{\$[A-Z0-9_]+\}/)) {
        name = substr(line, RSTART + 2, RLENGTH - 3)
        out = out substr(line, 1, RSTART - 1) ((name in ENVIRON) ? ENVIRON[name] : "")
        line = substr(line, RSTART + RLENGTH)
      }
      print out line
    }' "$CADDYFILE_TEMPLATE" > "$stage/caddy/Caddyfile"
else
  log "no Caddyfile template at $CADDYFILE_TEMPLATE; the caddy service will not start"
fi

# The bundle's scripts, for every service that runs one.
mkdir -p "$stage/scripts"
cp "$SCRIPTS_SRC"/*.sh "$SCRIPTS_SRC"/*.js "$stage/scripts/"

# ------------------------------------------------------------ install --
# Hand each directory to the one container user that reads it; secrets stay
# unreadable to the others. Then swap the whole tree in.
chmod 700 "$stage/api" "$stage/frontend" "$stage/xmpp" "$stage/postgres" "$stage/mysql" "$stage/minio" "$stage/ai" "$stage/ai-postgres" \
  "$stage/push" "$stage/playground" "$stage/mcp" "$stage/uptime" "$stage/uptime-db" "$stage/livekit" "$stage/coturn"
chmod 600 "$stage"/api/* "$stage"/frontend/* "$stage"/xmpp/* "$stage"/postgres/* "$stage"/minio/*
for f in "$stage"/mysql/* "$stage"/ai/* "$stage"/ai-postgres/* "$stage"/push/* "$stage"/playground/* "$stage"/mcp/* "$stage"/uptime/* "$stage"/uptime-db/* "$stage"/livekit/* "$stage"/coturn/*; do [ -f "$f" ] && chmod 600 "$f"; done
# Neither secret nor per-service: readable by every container (the widget's
# env names public URLs only).
chmod 755 "$stage/caddy" "$stage/scripts" "$stage/widget"
for f in "$stage"/caddy/* "$stage"/scripts/* "$stage"/widget/*; do [ -f "$f" ] && chmod 644 "$f"; done
# (Only root can hand files over; a non-root run, e.g. the bundle's tests,
# keeps its own ownership.)
own() { chown -R "$1" "$2" 2>/dev/null || [ "$(id -u)" != 0 ] || die "chown $1 $2 failed"; }
own "$API_UID:$API_UID" "$stage/api"
own "$FRONTEND_UID:$FRONTEND_UID" "$stage/frontend"
own "$XMPP_UID:$XMPP_UID" "$stage/xmpp"
own "$POSTGRES_UID:$POSTGRES_UID" "$stage/postgres"
own "$MYSQL_UID:$MYSQL_UID" "$stage/mysql"
own "$MINIO_UID:$MINIO_UID" "$stage/minio"
own 0:0 "$stage/caddy"
own 0:0 "$stage/scripts"
own "$AI_UID:$AI_UID" "$stage/ai"
own "$AI_POSTGRES_UID:$AI_POSTGRES_UID" "$stage/ai-postgres"
own 0:0 "$stage/widget"
own "$MODULE_UID:$MODULE_UID" "$stage/push"
own "$MODULE_UID:$MODULE_UID" "$stage/playground"
own "$MODULE_UID:$MODULE_UID" "$stage/mcp"
own 0:0 "$stage/uptime"                    # the uptime image and caddy run as root
own "$UPTIME_POSTGRES_UID:$UPTIME_POSTGRES_UID" "$stage/uptime-db"
own 0:0 "$stage/livekit"                   # livekit-server runs as root
own "$COTURN_UID:$COTURN_UID" "$stage/coturn"
mkdir -p "$OUT"
# base-app/ is written by init.sh (the API image's user) after the first
# boot and kept across renders: created here once, owned by that user.
if [ ! -d "$OUT/base-app" ]; then
  mkdir -p "$OUT/base-app" && chmod 700 "$OUT/base-app" && own "$API_UID:$API_UID" "$OUT/base-app"
fi
for d in api frontend xmpp postgres mysql minio caddy scripts ai ai-postgres widget push playground mcp uptime uptime-db livekit coturn; do
  rm -rf "$OUT/$d.new"
  cp -a "$stage/$d" "$OUT/$d.new"
  rm -rf "$OUT/$d"
  mv "$OUT/$d.new" "$OUT/$d"
done
# Left by renders from before Centrifugo was removed; it holds its secrets.
rm -rf "$OUT/centrifugo"
chmod 755 "$OUT"

# PostgreSQL runs this only when its data directory is empty (first start);
# the copy of an older MySQL database loads it again before a retry.
mkdir -p "$POSTGRES_INITDB"
cp "$DIST/pg.sql" "$POSTGRES_INITDB/01-ejabberd.sql"
chmod 644 "$POSTGRES_INITDB/01-ejabberd.sql"

if [ -n "$PUBLIC_URL" ]; then
  log "rendered for one origin $PUBLIC_URL (xmpp domain $XMPP_DOMAIN, base app slug $BASE_APP_DOMAIN_NAME)"
else
  log "rendered for $ROOT_DOMAIN: api=$API_DOMAIN web=$WEB_DOMAIN xmpp=$XMPP_DOMAIN files=$FILES_DOMAIN secure-files=${SECURE_FILES_DOMAIN:-off}${WIDGET_DOMAIN:+ widget=$WIDGET_DOMAIN} (base app slug: $BASE_APP_DOMAIN_NAME)"
fi
[ "$AI_MODULE" != true ] || log "ai module on: ai-service, docs-parse, widget ($WIDGET_URL), postgres ${AI_PG_URL#*@}"
[ "$PUSH_MODULE" != true ] || log "push module on: push + push-worker ($ETHORA_PUSH_URL; mobile apps: $api_url/push/)"
[ "$PLAYGROUND_MODULE" != true ] || log "playground module on: $playground_url"
[ "$MCP_MODULE" != true ] || log "mcp module on: $MCP_PUBLIC_URL (OAuth issuer $OAUTH_ISSUER)"
[ "$UPTIME_MODULE" != true ] || log "uptime module on: $uptime_url (user $UPTIME_AUTH_USER), postgres ${UPTIME_DATABASE_URL#*@}"
[ "$CALLS_MODULE" != true ] || log "calls module on: livekit $WEBRTC_PUBLIC_URL, turn $TURN_DOMAIN:3478 (media ports 7881/tcp, 50000-50100/udp, 49160-49200/udp; not proxied)"

