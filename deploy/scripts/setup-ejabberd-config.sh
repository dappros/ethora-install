#!/bin/bash

# Ejabberd Configuration Setup Script
# Updates Ejabberd config file with the correct domain

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# docker-compose.enterprise.yml has fail-closed data volumes (${MONGO_DATA_DIR:?...}),
# so compose refuses to interpolate the file - even for `ps`/`logs`/`down` - unless
# these are exported. Matters when this script is run standalone rather than from
# install.sh / update.sh, which export them already.
# shellcheck source=deploy/scripts/load-data-env.sh
source "$SCRIPT_DIR/load-data-env.sh"
ethora_load_data_env "$DEPLOY_DIR" || exit 1
ROOT_DIR="$(cd "$DEPLOY_DIR/.." && pwd)"

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1"
}

warn() {
    echo "[WARN] $1"
}

# In-place sed that works with both GNU sed (Linux) and BSD sed (macOS).
# BSD sed requires a suffix argument to -i, so a bare `sed -i "expr" file`
# silently consumes the expression as the suffix and fails — on macOS every
# render below would warn-and-skip, leaving url/secret blocks empty.
if sed --version >/dev/null 2>&1; then
    sed_i() { sed -i "$@"; }
else
    sed_i() { sed -i '' "$@"; }
fi

# Refresh deploy env in case deploy.yml changed.
REFRESH_SCRIPT="$DEPLOY_DIR/scripts/refresh-deploy-env.sh"
if [ -f "$REFRESH_SCRIPT" ]; then
    bash "$REFRESH_SCRIPT" || true
fi

# Source environment variables
ENV_FILE="$DEPLOY_DIR/.deploy.env"
if [ -f "$ENV_FILE" ]; then
    # A file that does not load (a value with line breaks, an unbalanced
    # quote) used to kill this script right here under set -e, unnoticed
    # behind update.sh's "|| true" (prod, 2026-11-20). Say so and fail.
    bash "$SCRIPT_DIR/check-deploy-env.sh" "$ENV_FILE" || exit 1
    source "$ENV_FILE"
else
    warn "Environment file not found: $ENV_FILE. Ejabberd config may not be updated correctly."
    exit 0
fi

if [ -z "$XMPP_DOMAIN" ]; then
    warn "XMPP_DOMAIN not set. Skipping Ejabberd config update."
    exit 0
fi

# Ensure EJABBERD_CONFIG_NAME is set when .deploy.env is stale or yq missing.
if [ -z "${EJABBERD_CONFIG_NAME:-}" ] || [ "${EJABBERD_CONFIG_NAME:-}" == "null" ]; then
    if [ "$XMPP_DOMAIN" == "localhost" ]; then
        EJABBERD_CONFIG_NAME="ejabberd-local.yml"
    else
        EJABBERD_CONFIG_NAME="ejabberd-prod.yml"
    fi
fi

log "Configuring Ejabberd for domain: $XMPP_DOMAIN"

# Get Ejabberd directory + config name from environment or use defaults
EJABBERD_DIR="${EJABBERD_DIR:-$ROOT_DIR/ejabberd-docker}"
EJABBERD_CONFIG="$EJABBERD_DIR/docker/$EJABBERD_CONFIG_NAME"

# Where the render starts from. update.sh hands over the repository default
# (EJABBERD_CONFIG_TEMPLATE: the source mirror's copy, or the file the image
# ships); this script then renders a copy of it next to the live file, checks
# the result and renames it over the live file in one step, so the config the
# chat server runs on is never the plain default or half rendered, whatever
# fails in between. Without a template (install.sh, a run by hand) the live
# file is rendered in place as before.
RENDER_TEMPLATE="${EJABBERD_CONFIG_TEMPLATE:-}"
RENDER_TARGET="$EJABBERD_CONFIG"
if [ -n "$RENDER_TEMPLATE" ]; then
    if [ ! -s "$RENDER_TEMPLATE" ]; then
        echo "[ERROR] EJABBERD_CONFIG_TEMPLATE is set but $RENDER_TEMPLATE is missing or empty" >&2
        exit 1
    fi
    RENDER_TARGET="$(mktemp "$EJABBERD_CONFIG.render.XXXXXX")"
    cp "$RENDER_TEMPLATE" "$RENDER_TARGET"
    # A failed run leaves no half-rendered copy behind; the live file is untouched.
    trap '[ "$RENDER_TARGET" = "$EJABBERD_CONFIG" ] || rm -f "$RENDER_TARGET"' EXIT
    log "Rendering a copy of $RENDER_TEMPLATE; the live file is replaced only when the result passes its checks"
fi

log "Ejabberd directory: $EJABBERD_DIR"
log "Ejabberd config file: $EJABBERD_CONFIG"
COMPOSE_FILE="$DEPLOY_DIR/docker-compose.enterprise.yml"

# ejabberd keeps its state in PostgreSQL: the postgres service of
# docker-compose.enterprise.yml (role and database "ejabberd", password
# POSTGRES_PASSWORD from .deploy.env, databases.postgres in deploy.yml). Every
# sql_* key is written, not only the password, so a config that still carries
# the MySQL settings of an earlier release is turned into the PostgreSQL one by
# the same render. If the password diverges from the role's, ejabberd starts but
# fails every XMPP feature and drops /ws and /bosh (nginx 502, reconnect loops).
# A value goes into sed replacement text: \, | (the delimiter) and & are
# escaped so an operator-chosen password renders literally.
sed_escape_replacement() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }

# set_yaml_top_key <config> <key> <value>: replace the top-level line or
# append it (the template may lack a final newline).
set_yaml_top_key() {
    local cfg="$1" key="$2" value="$3"
    if grep -qE "^${key}:" "$cfg"; then
        sed_i "s|^${key}:.*|${key}: $(sed_escape_replacement "$value")|" "$cfg" || warn "Failed to update ${key} in $cfg"
    else
        [ -z "$(tail -c 1 "$cfg")" ] || echo >> "$cfg"
        printf '%s: %s\n' "$key" "$value" >> "$cfg" || warn "Failed to add ${key} to $cfg"
    fi
}

update_sql_settings() {
    local cfg="$1"
    if [ ! -f "$cfg" ]; then
        warn "Ejabberd config not found for sql settings update: $cfg"
        return 0
    fi
    set_yaml_top_key "$cfg" sql_type pgsql
    set_yaml_top_key "$cfg" sql_server "\"${EJABBERD_SQL_SERVER:-postgres}\""
    set_yaml_top_key "$cfg" sql_port "${EJABBERD_SQL_PORT:-5432}"
    set_yaml_top_key "$cfg" sql_database "\"${EJABBERD_SQL_DATABASE:-ejabberd}\""
    set_yaml_top_key "$cfg" sql_username "\"${EJABBERD_SQL_USERNAME:-ejabberd}\""
    if [ -z "${POSTGRES_PASSWORD:-}" ]; then
        warn "POSTGRES_PASSWORD is not set; skipping ejabberd sql_password update"
    else
        set_yaml_top_key "$cfg" sql_password "\"${POSTGRES_PASSWORD}\""
        log "Updated ejabberd sql_password to match POSTGRES_PASSWORD"
    fi
    grep -n -E "^sql_(type|server|port|database|username):" "$cfg" 2>/dev/null || true
}

# Ensure the admin/apicommands ACL JID matches the configured XMPP domain.
# Otherwise Ejabberd HTTP API (/api/register etc) returns 403:
#   AccessRules: Account does not have the right to perform the operation.
update_api_acl_admin_jid() {
    local cfg="$1"
    if [ ! -f "$cfg" ]; then
        return 0
    fi
    local desired="admin@${XMPP_DOMAIN}"
    # Replace any existing JID entries inside acl.admin.user and acl.apicommands.user blocks.
    # Keep it simple and safe: only rewrite the quoted JID line, not the surrounding YAML.
    sed_i \
      -e "/^  admin:/,/^  [a-z]/ s|^[ ]*- \\\"[^\\\"]*\\\"|      - \\\"${desired}\\\"|g" \
      -e "/^  apicommands:/,/^  [a-z]/ s|^[ ]*- \\\"[^\\\"]*\\\"|      - \\\"${desired}\\\"|g" \
      "$cfg" || warn "Failed to update ejabberd acl admin/apicommands JID"
    log "Updated ejabberd acl admin/apicommands to: ${desired}"
    grep -n "^[ ]*admin:" -A3 "$cfg" 2>/dev/null || true
    grep -n "^[ ]*apicommands:" -A3 "$cfg" 2>/dev/null || true
}

update_tracking_urls_and_secret() {
    local cfg="$1"
    if [ ! -f "$cfg" ]; then
        return 0
    fi
    if [ -z "${TRACK_MEMBER_URL:-}" ] || [ -z "${TRACK_LAST_MESSAGE_URL:-}" ]; then
        warn "TRACK_MEMBER_URL / TRACK_LAST_MESSAGE_URL not set; skipping ejabberd tracking URL update"
        return 0
    fi
    if [ -z "${XMPP_SECRET:-}" ]; then
        warn "XMPP_SECRET not set; leaving ejabberd track secrets empty. The backend rejects an empty secret (fail closed), so tracking/audit callbacks stay DISABLED until you set security.xmpp_secret (or let the installer auto-generate it)."
        return 0
    fi

    # Update custom module URLs + secret (mod_track_member / mod_track_last_message /
    # mod_track_message). These modules post to the backend on each membership/message
    # event: track_member/track_last_message update app stats + chat-list previews,
    # track_message archives every message to the chat archive (search / unread).
    sed_i \
      -e "/^  mod_track_member:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"${TRACK_MEMBER_URL}\"|g" \
      -e "/^  mod_track_member:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"${XMPP_SECRET}\"|g" \
      -e "/^  mod_track_last_message:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"${TRACK_LAST_MESSAGE_URL}\"|g" \
      -e "/^  mod_track_last_message:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"${XMPP_SECRET}\"|g" \
      "$cfg" || warn "Failed to update ejabberd tracking urls/secrets"

    # mod_track_message is optional (only present once the ejabberd image ships it).
    # Substitute its url/secret only when the block exists so older configs don't break.
    if [ -n "${TRACK_MESSAGE_URL:-}" ] && grep -q "^  mod_track_message:" "$cfg"; then
      sed_i \
        -e "/^  mod_track_message:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"${TRACK_MESSAGE_URL}\"|g" \
        -e "/^  mod_track_message:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"${XMPP_SECRET}\"|g" \
        "$cfg" || warn "Failed to update mod_track_message url/secret"
    fi

    # mod_history_access posts MAM (XEP-0313) history-read audit events to the
    # backend, which records them in the `logs` collection for compliance
    # reporting. Same optional-block guard as mod_track_message: an older image's
    # config has no such block, and the install must not fail on that.
    if [ -n "${HISTORY_ACCESS_URL:-}" ] && grep -q "^  mod_history_access:" "$cfg"; then
      sed_i \
        -e "/^  mod_history_access:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"${HISTORY_ACCESS_URL}\"|g" \
        -e "/^  mod_history_access:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"${XMPP_SECRET}\"|g" \
        "$cfg" || warn "Failed to update mod_history_access url/secret"
    fi

    # mod_track_presence posts users coming online / going offline (the app
    # webhooks user.online / user.offline). Same optional-block guard.
    if [ -n "${TRACK_PRESENCE_URL:-}" ] && grep -q "^  mod_track_presence:" "$cfg"; then
      sed_i \
        -e "/^  mod_track_presence:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"${TRACK_PRESENCE_URL}\"|g" \
        -e "/^  mod_track_presence:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"${XMPP_SECRET}\"|g" \
        "$cfg" || warn "Failed to update mod_track_presence url/secret"
    fi

    # mod_edit / mod_delete post message edit/delete audit events to the same
    # backend `logs` pipeline (POST /v1/chats/message-audit). Both share one
    # URL. The stock prod config ships them as bare `mod_edit: {}` /
    # `mod_delete: {}` blocks with no url/secret lines, so a plain
    # substitution is a no-op there and the modules never post (the backend
    # then never sees edits/deletes for the message archive). Expand a bare
    # block into empty url/secret lines first, then render it like the rest.
    if [ -n "${MESSAGE_AUDIT_URL:-}" ]; then
      for audit_mod in mod_edit mod_delete; do
        if grep -qE "^  ${audit_mod}:[[:space:]]*\{\}[[:space:]]*$" "$cfg"; then
          sed_i \
            -e "s|^  ${audit_mod}:[[:space:]]*{}[[:space:]]*$|  ${audit_mod}:|" \
            -e "/^  ${audit_mod}:$/a\    url: \"\"" \
            -e "/^  ${audit_mod}:$/a\    secret: \"\"" \
            "$cfg" || warn "Failed to expand bare ${audit_mod} block"
        fi
        if grep -q "^  ${audit_mod}:" "$cfg"; then
          sed_i \
            -e "/^  ${audit_mod}:/,/^  [a-z_]/ s|^[ ]*url:.*|    url: \"${MESSAGE_AUDIT_URL}\"|g" \
            -e "/^  ${audit_mod}:/,/^  [a-z_]/ s|^[ ]*secret:.*|    secret: \"${XMPP_SECRET}\"|g" \
            "$cfg" || warn "Failed to update ${audit_mod} url/secret"
        fi
      done
    fi

    log "Updated ejabberd tracking modules:"
    grep -n "mod_track_member:" -A3 "$cfg" 2>/dev/null || true
    grep -n "mod_track_last_message:" -A3 "$cfg" 2>/dev/null || true
    grep -n "mod_track_message:" -A3 "$cfg" 2>/dev/null || true
    grep -n "mod_history_access:" -A3 "$cfg" 2>/dev/null || true
    grep -n "mod_track_presence:" -A3 "$cfg" 2>/dev/null || true
    grep -n "mod_edit:" -A3 "$cfg" 2>/dev/null || true
    grep -n "mod_delete:" -A3 "$cfg" 2>/dev/null || true
}

update_offline_post_urls_and_secret() {
    local cfg="$1"
    if [ ! -f "$cfg" ]; then
        return 0
    fi

    # Derive defaults:
    # - localhost installs: ejabberd runs in docker and must reach host services via host.docker.internal
    # - production installs: use the public API domain and reverse-proxy /push/ to the local push service
    local common_url=""
    if [ -n "${PUSH_COMMON_POST_URL:-}" ] && [ "${PUSH_COMMON_POST_URL:-}" != "null" ]; then
        common_url="$PUSH_COMMON_POST_URL"
    else
        if [ "${API_DOMAIN:-}" == "localhost" ]; then
            common_url="http://host.docker.internal:${PUSH_PORT:-8098}/api/v2/push"
        else
            common_url="https://${API_DOMAIN}/push/api/v2/push"
        fi
    fi

    local voip_url=""
    if [ -n "${PUSH_VOIP_POST_URL:-}" ] && [ "${PUSH_VOIP_POST_URL:-}" != "null" ]; then
        voip_url="$PUSH_VOIP_POST_URL"
    else
        # Keep legacy default (best-effort; only used when VoIP payload is sent).
        voip_url="http://host.docker.internal:7778/api/v1/voippush"
    fi

    # mod_offline_post uses auth_token and sends it as access_token form field.
    # Reuse B2B_PUSH_SECRET so we don't introduce yet another secret.
    local token="${B2B_PUSH_SECRET:-}"
    if [ -z "$token" ]; then
        token="${INTERNAL_REQUESTS_SECRET:-}"
    fi

    if [ -z "$common_url" ]; then
        warn "PUSH common_post_url is empty; skipping mod_offline_post url update"
        return 0
    fi

    sed_i \
      -e "/^  mod_offline_post:/,/^  [a-z_]/ s|^[ ]*common_post_url:.*|    common_post_url: \"${common_url}\"|g" \
      -e "/^  mod_offline_post:/,/^  [a-z_]/ s|^[ ]*voip_post_url:.*|    voip_post_url: \"${voip_url}\"|g" \
      -e "/^  mod_offline_post:/,/^  [a-z_]/ s|^[ ]*auth_token:.*|    auth_token: \"${token}\"|g" \
      "$cfg" || warn "Failed to update mod_offline_post urls/token"

    log "Updated ejabberd mod_offline_post:"
    grep -n "mod_offline_post:" -A4 "$cfg" 2>/dev/null || true
}

update_translate_url() {
    local cfg="$1"
    if [ -z "${TRANSLATE_URL:-}" ]; then
        return 0
    fi
    if [ ! -f "$cfg" ]; then
        return 0
    fi
    # A config without an active mod_translate block (ejabberd-local.yml ships
    # it commented out) would leave the URL nowhere to go and the module off:
    # add the block as the first entry under modules:. The sed below fills in
    # the URL.
    if ! grep -qE '^[[:space:]]+mod_translate:' "$cfg"; then
        if grep -qE '^modules:' "$cfg"; then
            awk '
                { print }
                /^modules:/ && !done {
                    print "  mod_translate:"
                    print "    translate_url: \"\""
                    done = 1
                }' "$cfg" > "$cfg.tmp" && cat "$cfg.tmp" > "$cfg" && rm -f "$cfg.tmp" \
              || warn "Failed to enable mod_translate in $cfg"
            log "Enabled mod_translate in $cfg"
        else
            warn "No modules: section in $cfg; mod_translate not enabled"
            return 0
        fi
    fi
    # Replace only the active (non-commented) translate_url line, preserving indent.
    sed_i "s|^\([[:space:]]*\)translate_url:.*|\1translate_url: \"${TRANSLATE_URL}\"|" "$cfg" \
      || warn "Failed to update translate_url in $cfg"
    log "Updated ejabberd translate_url"
    grep -n "translate_url:" "$cfg" 2>/dev/null || true
}

update_translate_timeout() {
    local cfg="$1"
    if [ -z "${TRANSLATE_TIMEOUT_MS:-}" ]; then
        return 0
    fi
    if [ ! -f "$cfg" ]; then
        return 0
    fi
    case "$TRANSLATE_TIMEOUT_MS" in
        *[!0-9]*|'')
            warn "TRANSLATE_TIMEOUT_MS must be a whole number of milliseconds (got '${TRANSLATE_TIMEOUT_MS}'); keeping the module default"
            return 0 ;;
    esac
    if grep -qE '^[[:space:]]*translate_timeout:' "$cfg"; then
        # Replace only the active (non-commented) line, preserving indent.
        sed_i "s|^\([[:space:]]*\)translate_timeout:.*|\1translate_timeout: ${TRANSLATE_TIMEOUT_MS}|" "$cfg" \
          || warn "Failed to update translate_timeout in $cfg"
    elif grep -qE '^[[:space:]]*translate_url:' "$cfg"; then
        # The repo config has no translate_timeout line: add one right after the
        # active translate_url, same indent, so it stays in the mod_translate block.
        awk -v t="$TRANSLATE_TIMEOUT_MS" '
            { print }
            /^[[:space:]]*translate_url:/ && !done {
                match($0, /^[[:space:]]*/)
                print substr($0, 1, RLENGTH) "translate_timeout: " t
                done = 1
            }' "$cfg" > "$cfg.tmp" && cat "$cfg.tmp" > "$cfg" && rm -f "$cfg.tmp" \
          || warn "Failed to add translate_timeout to $cfg"
    else
        warn "mod_translate is not active in $cfg; translate_timeout not set"
        return 0
    fi
    log "Updated ejabberd translate_timeout"
    grep -n "translate_timeout:" "$cfg" 2>/dev/null || true
}

update_translate_mode() {
    local cfg="$1"
    if [ -z "${TRANSLATE_MODE:-}" ]; then
        return 0
    fi
    if [ ! -f "$cfg" ]; then
        return 0
    fi
    case "$TRANSLATE_MODE" in
        sync|async|on_demand) ;;
        *)
            warn "TRANSLATE_MODE must be sync, async or on_demand (got '${TRANSLATE_MODE}'); leaving the config as it is"
            return 0 ;;
    esac
    # An ejabberd that does not know the option refuses to start, so the line
    # is only written when the mod_translate source here has the mode
    # (image-only installs have no source and are not checked).
    local src="$EJABBERD_DIR/docker/custom_modules/mod_translate/src/mod_translate.erl"
    if [ -f "$src" ] && ! grep -q "translate_mode" "$src"; then
        warn "mod_translate in $EJABBERD_DIR has no translate_mode option; leaving the config as it is"
        return 0
    fi
    if [ -f "$src" ] && [ "$TRANSLATE_MODE" = "on_demand" ] && ! grep -q "on_demand" "$src"; then
        warn "mod_translate in $EJABBERD_DIR has no on_demand mode; leaving the config as it is"
        return 0
    fi
    if grep -qE '^[[:space:]]*translate_mode:' "$cfg"; then
        # Replace only the active (non-commented) line, preserving indent.
        sed_i "s|^\([[:space:]]*\)translate_mode:.*|\1translate_mode: ${TRANSLATE_MODE}|" "$cfg" \
          || warn "Failed to update translate_mode in $cfg"
    elif grep -qE '^[[:space:]]*translate_url:' "$cfg"; then
        # No active translate_mode line: add one right after the active
        # translate_url, same indent, so it stays in the mod_translate block.
        awk -v m="$TRANSLATE_MODE" '
            { print }
            /^[[:space:]]*translate_url:/ && !done {
                match($0, /^[[:space:]]*/)
                print substr($0, 1, RLENGTH) "translate_mode: " m
                done = 1
            }' "$cfg" > "$cfg.tmp" && cat "$cfg.tmp" > "$cfg" && rm -f "$cfg.tmp" \
          || warn "Failed to add translate_mode to $cfg"
    else
        warn "mod_translate is not active in $cfg; translate_mode not set"
        return 0
    fi
    log "Updated ejabberd translate_mode"
    grep -n "translate_mode:" "$cfg" 2>/dev/null || true
}

update_certfiles_path() {
    local cfg="$1"
    if [ ! -f "$cfg" ]; then
        return 0
    fi
    # Update any /cert/*.pem entry to the current XMPP domain cert.
    sed_i "s|/cert/[^\" ]*\\.pem|/cert/${XMPP_DOMAIN}.pem|g" "$cfg" || warn "Failed to update certfiles path in $cfg"
    log "Updated ejabberd certfiles path to /cert/${XMPP_DOMAIN}.pem"
    grep -n "^certfiles:" -A2 "$cfg" 2>/dev/null || true
}

# Enable JWT SASL auth: the client connects with a short-lived JWT (issued by the
# backend, signed with XMPP_JWT_SECRET) as its password instead of the raw
# xmppPassword. ejabberd verifies it via jwt_key. We render the JWK key file from
# the same shared secret and add `jwt` to auth_method (keeping sql for register /
# system accounts / bots, and anonymous for widget/anon logins).
# ejabberd publishes its events (membership, archive, audit) to a Redis stream
# that backend-jobs consumes, and falls back to the HTTP callbacks above when
# redis_server is unset. It reaches the platform's Redis as the redis-server
# container on ethora-network, on the container port.
update_redis_server() {
    local cfg="$1"
    if [ ! -f "$cfg" ]; then
        return 0
    fi
    local host="${EJABBERD_REDIS_HOST:-redis-server}"
    local port="${EJABBERD_REDIS_PORT:-6379}"
    if grep -qE "^redis_server:" "$cfg"; then
        sed_i -e "s|^redis_server:.*|redis_server: \"${host}\"|" -e "s|^redis_port:.*|redis_port: ${port}|" "$cfg" \
          || warn "Failed to update redis_server"
    else
        # The template may lack a final newline.
        [ -z "$(tail -c 1 "$cfg")" ] || echo >> "$cfg"
        printf '\n# Redis for the event stream to the backend (ethora_callback).\nredis_server: "%s"\nredis_port: %s\n' \
          "$host" "$port" >> "$cfg" || warn "Failed to add redis_server"
    fi
    log "Configured ejabberd redis_server: ${host}:${port}"
}

update_jwt_auth() {
    local cfg="$1"
    if [ ! -f "$cfg" ]; then
        return 0
    fi
    if [ -z "${XMPP_JWT_SECRET:-}" ] || [ "${XMPP_JWT_SECRET:-}" == "null" ]; then
        warn "XMPP_JWT_SECRET not set; skipping ejabberd JWT auth"
        return 0
    fi
    # JWK (oct) key file ejabberd verifies the token with. k = base64url(secret);
    # the backend signs the JWT with the same raw secret, so the HMAC keys match.
    local k keyfile
    k="$(printf '%s' "$XMPP_JWT_SECRET" | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
    keyfile="$EJABBERD_DIR/docker/jwt.key"
    printf '{"kty":"oct","k":"%s"}' "$k" > "$keyfile" || { warn "Failed to write $keyfile"; return 0; }
    sed_i "s|^auth_method:.*|auth_method: [sql, jwt, anonymous]|" "$cfg" || warn "Failed to set auth_method"
    if ! grep -qE "^jwt_key:" "$cfg"; then
        sed_i "/^auth_method:/a jwt_key: \"/home/ejabberd/conf/jwt.key\"" "$cfg" || warn "Failed to add jwt_key"
        sed_i "/^jwt_key:/a jwt_jid_field: \"jid\"" "$cfg" || warn "Failed to add jwt_jid_field"
    fi
    log "Configured ejabberd JWT auth (auth_method + jwt_key)"
}

# Update the hosts section in ejabberd.yml
if [ "$XMPP_DOMAIN" == "localhost" ]; then
    log "Using localhost configuration for Ejabberd"
    # For localhost, use the local config which already has localhost
    if [ -f "$EJABBERD_DIR/docker/ejabberd-local.yml" ]; then
        # When EJABBERD_CONFIG_NAME is ejabberd-local.yml, source and destination
        # are the same file; cp errors out and (with set -e) aborts the script
        # before any url/secret rendering happens. Render in place instead.
        if [ -z "$RENDER_TEMPLATE" ] && [ "$EJABBERD_DIR/docker/ejabberd-local.yml" != "$EJABBERD_CONFIG" ]; then
            cp "$EJABBERD_DIR/docker/ejabberd-local.yml" "$RENDER_TARGET"
            log "Copied ejabberd-local.yml -> $EJABBERD_CONFIG (configured for localhost)"
        else
            log "Config is ejabberd-local.yml itself; rendering in place"
        fi
        update_api_acl_admin_jid "$RENDER_TARGET"
        update_sql_settings "$RENDER_TARGET"
        update_tracking_urls_and_secret "$RENDER_TARGET"
        update_offline_post_urls_and_secret "$RENDER_TARGET"
        update_certfiles_path "$RENDER_TARGET"
        update_translate_url "$RENDER_TARGET"
        update_translate_timeout "$RENDER_TARGET"
        update_translate_mode "$RENDER_TARGET"
        update_jwt_auth "$RENDER_TARGET"
        update_redis_server "$RENDER_TARGET"
    else
        warn "ejabberd-local.yml not found, using existing config"
    fi
else
    log "Updating Ejabberd config for domain: $XMPP_DOMAIN"
    # For production, update the hosts line using sed
    if [ -f "$RENDER_TARGET" ]; then
        # Simple sed replacement - find hosts: line and the next line with domain
        sed_i "/^hosts:/,/^[a-z]/s/^  -.*/  - $XMPP_DOMAIN/" "$RENDER_TARGET" || \
        sed_i "s/^  - .*/  - $XMPP_DOMAIN/" "$RENDER_TARGET" || \
        warn "Could not automatically update Ejabberd hosts - manual edit may be needed"
        log "Updated Ejabberd hosts to: $XMPP_DOMAIN"
        # Show the result for quick troubleshooting (helps when multiple ejabberd.yml files exist).
        grep -n "^hosts:" -A2 "$RENDER_TARGET" || true
        update_api_acl_admin_jid "$RENDER_TARGET"
        update_sql_settings "$RENDER_TARGET"
        update_tracking_urls_and_secret "$RENDER_TARGET"
        update_offline_post_urls_and_secret "$RENDER_TARGET"
        update_certfiles_path "$RENDER_TARGET"
        update_translate_url "$RENDER_TARGET"
        update_translate_timeout "$RENDER_TARGET"
        update_translate_mode "$RENDER_TARGET"
        update_jwt_auth "$RENDER_TARGET"
        update_redis_server "$RENDER_TARGET"
    else
        warn "ejabberd.yml not found, creating from template..."
        if [ -f "$ROOT_DIR/ejabberd-docker/docker/ejabberd-prod.yml" ]; then
            cp "$ROOT_DIR/ejabberd-docker/docker/ejabberd-prod.yml" "$RENDER_TARGET"
            sed_i "s/^  - .*/  - $XMPP_DOMAIN/" "$RENDER_TARGET"
            grep -n "^hosts:" -A2 "$RENDER_TARGET" || true
            update_api_acl_admin_jid "$RENDER_TARGET"
            update_sql_settings "$RENDER_TARGET"
            update_tracking_urls_and_secret "$RENDER_TARGET"
            update_offline_post_urls_and_secret "$RENDER_TARGET"
            update_certfiles_path "$RENDER_TARGET"
            update_translate_url "$RENDER_TARGET"
            update_translate_timeout "$RENDER_TARGET"
            update_translate_mode "$RENDER_TARGET"
        update_jwt_auth "$RENDER_TARGET"
        update_redis_server "$RENDER_TARGET"
        else
            warn "No Ejabberd template found"
        fi
    fi
fi

log "Ejabberd configuration updated"

# The result must be this install's config before anything runs on it: the
# SQL password from .deploy.env and the install's XMPP host. A template render
# that fails the check is thrown away and the live file stays as it was; an
# in-place render that fails is reported (the file is already changed) and
# update.sh stops before docker touches the chat server.
if ! POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}" XMPP_DOMAIN="$XMPP_DOMAIN" \
     bash "$SCRIPT_DIR/check-ejabberd-config.sh" "$RENDER_TARGET" "$RENDER_TEMPLATE"; then
    if [ "$RENDER_TARGET" != "$EJABBERD_CONFIG" ]; then
        echo "[ERROR] The rendered ejabberd config failed its checks; $EJABBERD_CONFIG is left as it was" >&2
    else
        echo "[ERROR] $EJABBERD_CONFIG failed its checks after the render" >&2
    fi
    exit 1
fi
if [ "$RENDER_TARGET" != "$EJABBERD_CONFIG" ]; then
    # Same owner and mode as the file it replaces: the container reads it as
    # its own user, and mktemp's 600 would lock it out. 644 for a first render.
    if [ -f "$EJABBERD_CONFIG" ]; then
        chmod --reference="$EJABBERD_CONFIG" "$RENDER_TARGET" 2>/dev/null || chmod 644 "$RENDER_TARGET"
        chown --reference="$EJABBERD_CONFIG" "$RENDER_TARGET" 2>/dev/null || true
    else
        chmod 644 "$RENDER_TARGET"
    fi
    mv -f "$RENDER_TARGET" "$EJABBERD_CONFIG"
    RENDER_TARGET="$EJABBERD_CONFIG"
    log "Rendered config in place: $EJABBERD_CONFIG"
fi

# Note: Updating the host config file is not enough if the Ejabberd container isn't restarted.
# The most common pitfall is running docker-compose from $ROOT_DIR and using a relative compose path,
# which fails when ROOT_DIR is a custom base (e.g. /home/ubuntu/deptest) and the compose file lives in $DEPLOY_DIR.
if [ -f "$COMPOSE_FILE" ]; then
    log "To apply Ejabberd config changes, restart xmpp with:"
    echo "  sudo bash -lc 'source \"$ENV_FILE\"; docker-compose -f \"$COMPOSE_FILE\" restart xmpp'"
    echo "  # If restart doesn't pick up changes (rare), force recreate:"
    echo "  sudo bash -lc 'source \"$ENV_FILE\"; docker-compose -f \"$COMPOSE_FILE\" up -d --force-recreate xmpp'"
else
    warn "Compose file not found at $COMPOSE_FILE. If your xmpp container is running, restart it so config changes take effect."
    warn "Example: sudo docker restart deploy-xmpp-1"
fi
