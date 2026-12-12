#!/bin/bash

# Nginx Configuration Setup Script
# Generates Nginx configurations from templates

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$DEPLOY_DIR/.." && pwd)"
NGINX_CONF_DIR="/etc/nginx/conf.d"

# Refresh domain/base app values in .deploy.env if deploy.yml changed.
REFRESH_SCRIPT="$DEPLOY_DIR/scripts/refresh-deploy-env.sh"
if [ -f "$REFRESH_SCRIPT" ]; then
    bash "$REFRESH_SCRIPT" || true
fi

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1"
}

error() {
    echo "[ERROR] $1" >&2
    exit 1
}

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    error "This script must be run as root or with sudo"
fi

# Source environment variables
ENV_FILE="$DEPLOY_DIR/.deploy.env"
if [ -f "$ENV_FILE" ]; then
    source "$ENV_FILE"
else
    error "Environment file not found: $ENV_FILE. Please run install.sh first."
fi

if [ -z "$API_DOMAIN" ]; then
    error "Environment variables not set. Please run install.sh first."
fi

# Root/apex domain = web domain minus its first label (app.chat.example.com
# -> chat.example.com). Used for the bare-domain -> app redirect below.
ROOT_DOMAIN="${ROOT_DOMAIN:-$(echo "$WEB_DOMAIN" | sed 's|^[^.]*\.||')}"

# Optional: refresh playground settings from deploy.yml (useful for upgrades)
CONFIG_FILE="$DEPLOY_DIR/config/deploy.yml"
if command -v yq >/dev/null 2>&1 && [ -f "$CONFIG_FILE" ]; then
    if [ -z "${PLAYGROUND_ENABLED:-}" ] || [ "${PLAYGROUND_ENABLED:-}" == "null" ]; then
        PLAYGROUND_ENABLED="$(yq eval '.services.playground.enabled | select(. != null)' "$CONFIG_FILE" 2>/dev/null)"; PLAYGROUND_ENABLED="${PLAYGROUND_ENABLED:-false}"
    fi
    if [ -z "${WIDGET_ENABLED:-}" ] || [ "${WIDGET_ENABLED:-}" == "null" ]; then
        WIDGET_ENABLED="$(yq eval '.services.widget.enabled // "false"' "$CONFIG_FILE" 2>/dev/null || echo "false")"
    fi
    if [ -z "${PLAYGROUND_DOMAIN:-}" ] || [ "${PLAYGROUND_DOMAIN:-}" == "null" ]; then
        PLAYGROUND_DOMAIN="$(yq eval '.domains.playground // ""' "$CONFIG_FILE" 2>/dev/null || echo "")"
    fi
    if [ -z "${WIDGET_DOMAIN:-}" ] || [ "${WIDGET_DOMAIN:-}" == "null" ]; then
        WIDGET_DOMAIN="$(yq eval '.domains.widget // ""' "$CONFIG_FILE" 2>/dev/null || echo "")"
    fi
    if [ -z "${HOSTED_APPS_ROOT_DOMAIN:-}" ] || [ "${HOSTED_APPS_ROOT_DOMAIN:-}" == "null" ]; then
        HOSTED_APPS_ROOT_DOMAIN="$(yq eval '.domains.hosted_apps_root // ""' "$CONFIG_FILE" 2>/dev/null || echo "")"
    fi
    if [ -z "${PLAYGROUND_PORT:-}" ] || [ "${PLAYGROUND_PORT:-}" == "null" ]; then
        PLAYGROUND_PORT="$(yq eval '.services.playground.port // 3020' "$CONFIG_FILE" 2>/dev/null || echo "3020")"
    fi
    if [ -z "${WIDGET_SCRIPT_VERSION:-}" ] || [ "${WIDGET_SCRIPT_VERSION:-}" == "null" ]; then
        WIDGET_SCRIPT_VERSION="$(yq eval '.services.widget.script_version // ""' "$CONFIG_FILE" 2>/dev/null || echo "")"
    fi
    # Hosted MCP server (optional): re-read the toggle raw so an explicit false wins.
    mcp_enabled_raw="$(yq eval '.services.mcp.enabled' "$CONFIG_FILE" 2>/dev/null)"
    if [ "$mcp_enabled_raw" = "true" ] || [ "$mcp_enabled_raw" = "false" ]; then
        MCP_ENABLED="$mcp_enabled_raw"
    else
        MCP_ENABLED="${MCP_ENABLED:-false}"
    fi
    if [ -z "${MCP_DOMAIN:-}" ] || [ "${MCP_DOMAIN:-}" == "null" ]; then
        MCP_DOMAIN="$(yq eval '.domains.mcp // ""' "$CONFIG_FILE" 2>/dev/null || echo "")"
    fi
    if [ -z "${MCP_PORT:-}" ] || [ "${MCP_PORT:-}" == "null" ]; then
        MCP_PORT="$(yq eval '.services.mcp.port // 3030' "$CONFIG_FILE" 2>/dev/null || echo "3030")"
    fi
    if [ -z "${HOSTED_APPS_ENABLED:-}" ] || [ "${HOSTED_APPS_ENABLED:-}" == "null" ]; then
        HOSTED_APPS_ENABLED="$(yq eval '.services.hosted_apps.enabled // "false"' "$CONFIG_FILE" 2>/dev/null || echo "false")"
    fi
    if [ -z "${UPTIME_DOMAIN:-}" ] || [ "${UPTIME_DOMAIN:-}" == "null" ]; then
        UPTIME_DOMAIN="$(yq eval '.domains.uptime // ""' "$CONFIG_FILE" 2>/dev/null || echo "")"
    fi
    if [ -z "${UPTIME_PORT:-}" ] || [ "${UPTIME_PORT:-}" == "null" ]; then
        UPTIME_PORT="$(yq eval '.services.uptime.port // 8099' "$CONFIG_FILE" 2>/dev/null || echo "8099")"
    fi
    if [ -z "${API_CLIENT_MAX_BODY_SIZE:-}" ] || [ "${API_CLIENT_MAX_BODY_SIZE:-}" == "null" ]; then
        API_CLIENT_MAX_BODY_SIZE="$(yq eval '.services.backend.client_max_body_size // "50M"' "$CONFIG_FILE" 2>/dev/null || echo "50M")"
    fi
fi

if [ -z "${API_CLIENT_MAX_BODY_SIZE:-}" ] || [ "${API_CLIENT_MAX_BODY_SIZE:-}" == "null" ]; then
    API_CLIENT_MAX_BODY_SIZE="50M"
fi

# MCP domain fallback: mcp.<root-of-web> when enabled and not set (mirrors setup-env.sh).
if [ "${MCP_ENABLED:-false}" == "true" ] && \
   { [ -z "${MCP_DOMAIN:-}" ] || [ "${MCP_DOMAIN:-}" == "null" ]; } && \
   [ -n "${WEB_DOMAIN:-}" ] && [ "$WEB_DOMAIN" != "localhost" ] && [[ "$WEB_DOMAIN" == *.* ]]; then
    MCP_DOMAIN="mcp.$(echo "$WEB_DOMAIN" | sed 's|^[^.]*\.||')"
fi

# Basic-auth for the uptime pages + load-test control API.
# Referenced by nginx/uptime.conf.template (auth_basic_user_file).
UPTIME_HTPASSWD_FILE="/etc/nginx/ethora-uptime.htpasswd"

# (Re)generate the uptime htpasswd file. User/password come from deploy.yml
# (.services.uptime.auth_user / auth_password); when no password is configured we
# generate a strong one once and persist it to .deploy.env so it stays stable
# across deploys (retrieve with `grep UPTIME_AUTH_PASSWORD .deploy.env`). The
# hashed file is rewritten every run from the resolved values.
setup_uptime_basic_auth() {
    local user="${UPTIME_AUTH_USER:-}"
    local pass="${UPTIME_AUTH_PASSWORD:-}"
    if command -v yq >/dev/null 2>&1 && [ -f "$CONFIG_FILE" ]; then
        [ -z "$user" ] && user="$(yq eval '.services.uptime.auth_user // ""' "$CONFIG_FILE" 2>/dev/null || echo "")"
        [ -z "$pass" ] && pass="$(yq eval '.services.uptime.auth_password // ""' "$CONFIG_FILE" 2>/dev/null || echo "")"
    fi
    [ "$user" == "null" ] && user=""
    [ "$pass" == "null" ] && pass=""
    [ -z "$user" ] && user="admin"
    if [ -z "$pass" ]; then
        pass="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-24)"
        if [ -f "$ENV_FILE" ]; then
            local tmp
            tmp="$(mktemp "$ENV_FILE.tmp.XXXXXX")"
            grep -v '^export UPTIME_AUTH_USER=' "$ENV_FILE" 2>/dev/null | grep -v '^export UPTIME_AUTH_PASSWORD=' > "$tmp" || true
            printf 'export UPTIME_AUTH_USER="%s"\n' "$user" >> "$tmp"
            printf 'export UPTIME_AUTH_PASSWORD="%s"\n' "$pass" >> "$tmp"
            chmod 600 "$tmp" 2>/dev/null || true
            chown --reference="$ENV_FILE" "$tmp" 2>/dev/null || true
            mv -f "$tmp" "$ENV_FILE"
        fi
        log "Generated uptime basic-auth (user: $user). Retrieve password: grep UPTIME_AUTH_PASSWORD $ENV_FILE"
    fi
    printf '%s:%s\n' "$user" "$(openssl passwd -apr1 "$pass")" > "$UPTIME_HTPASSWD_FILE"
    chmod 640 "$UPTIME_HTPASSWD_FILE" 2>/dev/null || true
    chown root:www-data "$UPTIME_HTPASSWD_FILE" 2>/dev/null || true
    log "Wrote uptime basic-auth file: $UPTIME_HTPASSWD_FILE (user: $user)"
}

# Skip Nginx setup for localhost
if [ "$API_DOMAIN" == "localhost" ]; then
    log "Skipping Nginx setup (localhost mode)"
    exit 0
fi

# Keep the host nginx on the newest build the distribution ships. Every TLS
# vhost below listens with HTTP/2, which is where nginx's critical bugs tend
# to land (CVE-2026-123007 and CVE-2026-123633, November 2026: remote code
# execution over HTTP/2). Hosts without unattended-upgrades would otherwise
# keep a vulnerable binary across any number of updates. Only the nginx
# packages already installed are upgraded, local edits to /etc/nginx are kept,
# and a failure here is a warning, never a failed deploy.
# ETHORA_NGINX_UPGRADE=false skips it.
upgrade_nginx_packages() {
    [ "${ETHORA_NGINX_UPGRADE:-true}" = "false" ] && { log "Skipping nginx package upgrade (ETHORA_NGINX_UPGRADE=false)"; return 0; }
    command -v apt-get >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1 || return 0
    local pkgs=() p before after
    for p in nginx nginx-common nginx-core nginx-full nginx-light nginx-extras; do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" && pkgs+=("$p")
    done
    [ "${#pkgs[@]}" -gt 0 ] || return 0
    before="$(nginx -v 2>&1) ($(dpkg-query -W -f='${Version}' nginx-common 2>/dev/null || true))"
    log "Checking for nginx package updates..."
    timeout 300 env DEBIAN_FRONTEND=noninteractive apt-get update -y -o DPkg::Lock::Timeout=120 >/dev/null 2>&1 || true
    if ! timeout 600 env DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade \
            -o DPkg::Lock::Timeout=120 \
            -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
            "${pkgs[@]}" >/dev/null 2>&1; then
        log "[WARN] Could not upgrade nginx (${pkgs[*]}); upgrade it by hand: apt-get install --only-upgrade ${pkgs[*]}"
        return 0
    fi
    after="$(nginx -v 2>&1) ($(dpkg-query -W -f='${Version}' nginx-common 2>/dev/null || true))"
    if [ "$before" != "$after" ]; then
        log "Upgraded nginx: $before -> $after"
    else
        log "nginx is current: $after"
    fi
}

# A reload starts new workers from the running master, which keeps the binary
# it was started with. When the package replaced /usr/sbin/nginx (here or by
# unattended-upgrades) without a restart, the master's executable shows as
# deleted; only a restart puts the new binary in service.
restart_nginx_if_binary_replaced() {
    local pid exe
    pid="$(systemctl show -p MainPID --value nginx 2>/dev/null || true)"
    { [ -n "$pid" ] && [ "$pid" != "0" ]; } || pid="$(cat /run/nginx.pid 2>/dev/null || true)"
    [ -n "$pid" ] || return 0
    exe="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
    case "$exe" in
        *" (deleted)")
            log "Running nginx master predates the installed binary; restarting nginx to load it"
            systemctl restart nginx || log "[WARN] nginx restart failed; run: systemctl restart nginx"
            ;;
    esac
}

upgrade_nginx_packages

# Replace template variables
replace_template() {
    local template_file="$1"
    local output_file="$2"
    
    if [ ! -f "$template_file" ]; then
        error "Template file not found: $template_file"
    fi
    
    local content=$(cat "$template_file")
    
    # Replace variables
    content=$(echo "$content" | sed "s|{{API_DOMAIN}}|${API_DOMAIN}|g")
    content=$(echo "$content" | sed "s|{{WEB_DOMAIN}}|${WEB_DOMAIN}|g")
    content=$(echo "$content" | sed "s|{{ROOT_DOMAIN}}|${ROOT_DOMAIN:-}|g")
    content=$(echo "$content" | sed "s|{{XMPP_DOMAIN}}|${XMPP_DOMAIN}|g")
    content=$(echo "$content" | sed "s|{{FILES_DOMAIN}}|${FILES_DOMAIN}|g")
    content=$(echo "$content" | sed "s|{{SECURE_FILES_DOMAIN}}|${SECURE_FILES_DOMAIN:-}|g")
    content=$(echo "$content" | sed "s|{{BACKEND_PORT}}|${BACKEND_PORT}|g")
    content=$(echo "$content" | sed "s|{{API_CLIENT_MAX_BODY_SIZE}}|${API_CLIENT_MAX_BODY_SIZE}|g")
    content=$(echo "$content" | sed "s|{{PUSH_PORT}}|${PUSH_PORT:-8098}|g")
    content=$(echo "$content" | sed "s|{{FRONTEND_BUILD_DIR}}|${ROOT_DIR}/ethora-app-reactjs/dist|g")
    content=$(echo "$content" | sed "s|{{PLAYGROUND_DOMAIN}}|${PLAYGROUND_DOMAIN:-}|g")
    content=$(echo "$content" | sed "s|{{PLAYGROUND_PORT}}|${PLAYGROUND_PORT:-3020}|g")
    content=$(echo "$content" | sed "s|{{MCP_DOMAIN}}|${MCP_DOMAIN:-}|g")
    content=$(echo "$content" | sed "s|{{MCP_PORT}}|${MCP_PORT:-3030}|g")
    content=$(echo "$content" | sed "s|{{WIDGET_DOMAIN}}|${WIDGET_DOMAIN:-}|g")
    content=$(echo "$content" | sed "s|{{WIDGET_BUILD_DIR}}|${ROOT_DIR}/ethora-ai-chat-widget/dist|g")
    content=$(echo "$content" | sed "s|{{WIDGET_SCRIPT_VERSION}}|${WIDGET_SCRIPT_VERSION:-}|g")
    content=$(echo "$content" | sed "s|{{HOSTED_APPS_ROOT_DOMAIN}}|${HOSTED_APPS_ROOT_DOMAIN:-}|g")
    content=$(echo "$content" | sed "s|{{HOSTED_APPS_TLS_DOMAIN}}|${HOSTED_APPS_ROOT_DOMAIN:-}|g")
    content=$(echo "$content" | sed "s|{{UPTIME_DOMAIN}}|${UPTIME_DOMAIN:-}|g")
    content=$(echo "$content" | sed "s|{{UPTIME_PORT}}|${UPTIME_PORT:-8099}|g")
    content=$(echo "$content" | sed "s|{{COMMUNITY_HOST}}|${COMMUNITY_HOST:-}|g")

    echo "$content" > "$output_file"
    log "Generated Nginx config: $output_file"
}

log "Setting up Nginx configurations..."

# Remove stale optional configs when corresponding services are disabled or domains are unset.
remove_config_if_present() {
    local output_file="$1"
    if [ -f "$output_file" ]; then
        rm -f "$output_file"
        log "Removed Nginx config: $output_file"
    fi
}

# Compression for the assets nginx serves itself (admin panel, widget). The
# distribution nginx.conf compresses text/html only. Skipped when the main
# config already defines gzip_types: nginx refuses the directive twice at the
# same level, and an operator who set their own list keeps it.
if grep -qE '^\s*gzip_types' /etc/nginx/nginx.conf 2>/dev/null; then
    log "nginx.conf already sets gzip_types; leaving compression config as is"
    remove_config_if_present "$NGINX_CONF_DIR/ethora-gzip.conf"
else
    cp "$DEPLOY_DIR/nginx/gzip.conf" "$NGINX_CONF_DIR/ethora-gzip.conf"
    log "Generated Nginx config: $NGINX_CONF_DIR/ethora-gzip.conf"
fi

# Generate API configuration
replace_template \
    "$DEPLOY_DIR/nginx/api.conf.template" \
    "$NGINX_CONF_DIR/ethora-api.conf"

# Generate Web configuration
replace_template \
    "$DEPLOY_DIR/nginx/web.conf.template" \
    "$NGINX_CONF_DIR/ethora-web.conf"

# Generate Files configuration
replace_template \
    "$DEPLOY_DIR/nginx/files.conf.template" \
    "$NGINX_CONF_DIR/ethora-files.conf"

# Generate Secure Files configuration (optional: membership-gated chat attachments)
if [ -n "${SECURE_FILES_DOMAIN:-}" ] && [ "${SECURE_FILES_DOMAIN:-}" != "null" ]; then
    replace_template \
        "$DEPLOY_DIR/nginx/secure-files.conf.template" \
        "$NGINX_CONF_DIR/ethora-secure-files.conf"
else
    remove_config_if_present "$NGINX_CONF_DIR/ethora-secure-files.conf"
fi

# Generate XMPP configuration (optional)
replace_template \
    "$DEPLOY_DIR/nginx/xmpp.conf.template" \
    "$NGINX_CONF_DIR/ethora-xmpp.conf"

# Generate Playground configuration (optional)
if [ "${PLAYGROUND_ENABLED:-false}" == "true" ] && [ -n "${PLAYGROUND_DOMAIN:-}" ] && [ "${PLAYGROUND_DOMAIN:-}" != "null" ]; then
    replace_template \
        "$DEPLOY_DIR/nginx/playground.conf.template" \
        "$NGINX_CONF_DIR/ethora-playground.conf"
else
    remove_config_if_present "$NGINX_CONF_DIR/ethora-playground.conf"
fi

# Generate hosted MCP server configuration (optional)
if [ "${MCP_ENABLED:-false}" == "true" ] && [ -n "${MCP_DOMAIN:-}" ] && [ "${MCP_DOMAIN:-}" != "null" ]; then
    replace_template \
        "$DEPLOY_DIR/nginx/mcp.conf.template" \
        "$NGINX_CONF_DIR/ethora-mcp.conf"
else
    remove_config_if_present "$NGINX_CONF_DIR/ethora-mcp.conf"
fi

# Generate Widget configuration (optional)
if [ "${WIDGET_ENABLED:-false}" == "true" ] && [ -n "${WIDGET_DOMAIN:-}" ] && [ "${WIDGET_DOMAIN:-}" != "null" ]; then
    replace_template \
        "$DEPLOY_DIR/nginx/widget.conf.template" \
        "$NGINX_CONF_DIR/ethora-widget.conf"
else
    remove_config_if_present "$NGINX_CONF_DIR/ethora-widget.conf"
fi

if [ "${HOSTED_APPS_ENABLED:-false}" == "true" ] && [ -n "${HOSTED_APPS_ROOT_DOMAIN:-}" ] && [ "${HOSTED_APPS_ROOT_DOMAIN:-}" != "null" ]; then
    replace_template \
        "$DEPLOY_DIR/nginx/hosted-apps.conf.template" \
        "$NGINX_CONF_DIR/ethora-hosted-apps.conf"
else
    remove_config_if_present "$NGINX_CONF_DIR/ethora-hosted-apps.conf"
fi

# Custom host names of communities (deploy.yml community.hosts, kept in
# .deploy.env as COMMUNITY_HOSTS): one server block per host, everything on it
# to the API's community pages. A host without a certificate (setup-ssl.sh got
# none, e.g. its DNS does not point here yet) is left out with a warning, so
# one new name never fails `nginx -t`; files of hosts no longer listed go.
render_community_hosts() {
    local live_dir="${LETSENCRYPT_LIVE_DIR:-/etc/letsencrypt/live}" host file keep=" "
    for host in $(printf '%s' "${COMMUNITY_HOSTS:-}" | tr ',' ' '); do
        [ "$host" == "null" ] && continue
        if [ ! -f "$live_dir/$host/fullchain.pem" ] || [ ! -f "$live_dir/$host/privkey.pem" ]; then
            log "[WARN] Community host $host has no certificate in $live_dir/$host: not served. Point its DNS at this server, then re-run setup-ssl.sh and setup-nginx.sh."
            continue
        fi
        file="$NGINX_CONF_DIR/ethora-community-host-$host.conf"
        COMMUNITY_HOST="$host" replace_template "$DEPLOY_DIR/nginx/community-host.conf.template" "$file"
        keep="$keep$(basename "$file") "
    done
    for file in "$NGINX_CONF_DIR"/ethora-community-host-*.conf; do
        [ -f "$file" ] || continue
        case "$keep" in
            *" $(basename "$file") "*) ;;
            *) remove_config_if_present "$file" ;;
        esac
    done
}
render_community_hosts

# Monitoring (optional; deploy/monitoring). services.monitoring.mode decides
# what runs on this host:
#   off    - nothing
#   local  - Prometheus + Grafana here; the UIs hang off the uptime vhost
#            (https://<uptime domain>/grafana/ and /prometheus/) and the alert
#            e-mails are sent from here
#   remote - agents only (node-exporter, cAdvisor, a Prometheus in agent mode
#            and, with logs enabled, Vector) pushing to the central monitoring
#            server named in services.monitoring.remote
# deploy.yml files from before `mode` have services.monitoring.enabled:
# enabled: true is the local mode.
# Everything docker compose needs goes to monitoring/.env (compose auto-loads
# it from that directory): the mode, the profiles to start, Grafana's alerting
# and SMTP settings, and the paths of the configs rendered per mode into
# generated/monitoring. update.sh reads MONITORING_MODE from the same file.
MONITORING_MODE="off"
if [ -d "$DEPLOY_DIR/monitoring" ]; then
    mon_cfg() { yq eval "$1 // \"\"" "$CONFIG_FILE" 2>/dev/null || echo ""; }
    MONITORING_MODE="$(mon_cfg '.services.monitoring.mode')"
    if [ -z "$MONITORING_MODE" ] || [ "$MONITORING_MODE" == "false" ]; then
        MONITORING_MODE="off"
        [ "$(mon_cfg '.services.monitoring.enabled')" == "true" ] && MONITORING_MODE="local"
    fi
    remote_url="$(mon_cfg '.services.monitoring.remote.url')"
    remote_url="${remote_url%/}"
    remote_token="$(mon_cfg '.services.monitoring.remote.token')"
    remote_tenant="$(mon_cfg '.services.monitoring.remote.tenant')"
    case "$MONITORING_MODE" in
        off|local) ;;
        remote)
            if [ -z "$remote_url" ] || [ -z "$remote_token" ] || [ -z "$remote_tenant" ]; then
                log "[WARN] Monitoring: mode is remote but services.monitoring.remote.url, .token and .tenant are not all set; monitoring stays off."
                MONITORING_MODE="off"
            fi
            ;;
        *)
            log "[WARN] Monitoring: services.monitoring.mode must be off, local or remote (got '$MONITORING_MODE'); monitoring stays off."
            MONITORING_MODE="off"
            ;;
    esac

    # Grafana alerting (local mode): recipients, SMTP and whether to run the
    # screenshot renderer. SMTP defaults to the platform's Postmark server
    # token (integrations.postmark) unless services.monitoring.alerts.smtp_*
    # override it.
    alert_emails="$(mon_cfg '.services.monitoring.alerts.emails')"
    smtp_host="$(mon_cfg '.services.monitoring.alerts.smtp_host')"
    smtp_user="$(mon_cfg '.services.monitoring.alerts.smtp_user')"
    smtp_password="$(mon_cfg '.services.monitoring.alerts.smtp_password')"
    smtp_from="$(mon_cfg '.services.monitoring.alerts.smtp_from')"
    screenshots="$(mon_cfg '.services.monitoring.screenshots')"
    logs_enabled="$(mon_cfg '.services.monitoring.logs.enabled')"
    if [ -z "$smtp_host" ]; then
        postmark_token="$(mon_cfg '.integrations.postmark.token')"
        if [ -n "$postmark_token" ]; then
            smtp_host="smtp.postmarkapp.com:587"
            smtp_user="$postmark_token"
            smtp_password="$postmark_token"
            [ -n "$smtp_from" ] || smtp_from="$(mon_cfg '.integrations.postmark.from_email')"
        fi
    fi
    smtp_enabled="false"
    [ -n "$smtp_host" ] && smtp_enabled="true"
    # pm2 runs as the deploying user (run_as_deploy_user in
    # setup-node-services.sh); Vector tails that user's ~/.pm2/logs.
    pm2_user="${SUDO_USER:-}"
    { [ -z "$pm2_user" ] || [ "$pm2_user" == "root" ]; } && pm2_user="$(id -un)"
    pm2_home="$(getent passwd "$pm2_user" 2>/dev/null | cut -d: -f6)"
    pm2_log_dir="${PM2_LOG_DIR:-${pm2_home:-/root}/.pm2/logs}"

    # Render the alerting provisioning. Grafana validates the e-mail
    # contact point at start-up and exits when `addresses` is empty, so
    # with no recipients configured we provision no contact point at all
    # and route the notification policy to Grafana's built-in
    # grafana-default-email receiver. Rules and templates ship either way.
    alerting_src="$DEPLOY_DIR/monitoring/grafana/provisioning/alerting"
    alerting_dir="$DEPLOY_DIR/generated/monitoring/alerting"
    mkdir -p "$alerting_dir" && rm -f "$alerting_dir"/*.yml
    for f in rules.yml templates.yml; do
        [ -f "$alerting_src/$f" ] && cp "$alerting_src/$f" "$alerting_dir/$f"
    done
    if [ -n "$alert_emails" ]; then
        cp "$alerting_src/contact-points.yml" "$alerting_dir/contact-points.yml"
        cp "$alerting_src/policies.yml" "$alerting_dir/policies.yml"
    else
        sed 's/receiver: ethora-email/receiver: grafana-default-email/' "$alerting_src/policies.yml" > "$alerting_dir/policies.yml"
        [ "$MONITORING_MODE" == "local" ] && log "Monitoring: no services.monitoring.alerts.emails configured; Grafana alerts route to the built-in default receiver (no e-mail)."
    fi
    chmod -R a+rX "$alerting_dir" 2>/dev/null || true

    # What to start, as compose profiles: local (Prometheus + Grafana), remote
    # (the Prometheus agent), victorialogs, logs (Vector), renderer. The remote
    # mode renders the agent config and, with logs, the Vector sink from their
    # templates with the server URL, token and tenant.
    monitoring_profiles=""
    add_monitoring_profile() { monitoring_profiles="${monitoring_profiles:+$monitoring_profiles,}$1"; }
    generated_dir="$DEPLOY_DIR/generated/monitoring"
    mkdir -p "$generated_dir"
    agent_config="$generated_dir/prometheus-agent.yml"
    vector_sink="$DEPLOY_DIR/monitoring/vector/sink-local.yaml"
    rm -f "$agent_config" "$generated_dir/vector-sink.yaml"
    render_monitoring_template() { # TEMPLATE OUTPUT
        sed -e "s|{{MONITORING_REMOTE_URL}}|${remote_url}|g" \
            -e "s|{{MONITORING_REMOTE_TOKEN}}|${remote_token}|g" \
            -e "s|{{MONITORING_TENANT}}|${remote_tenant}|g" "$1" > "$2"
        chmod 600 "$2" 2>/dev/null || true
    }
    case "$MONITORING_MODE" in
        local)
            add_monitoring_profile local
            [ "$screenshots" == "true" ] && add_monitoring_profile renderer
            if [ "$logs_enabled" == "true" ]; then
                add_monitoring_profile victorialogs
                add_monitoring_profile logs
            fi
            ;;
        remote)
            add_monitoring_profile remote
            render_monitoring_template "$DEPLOY_DIR/monitoring/prometheus/agent.yml.template" "$agent_config"
            if [ "$logs_enabled" == "true" ]; then
                add_monitoring_profile logs
                vector_sink="$generated_dir/vector-sink.yaml"
                render_monitoring_template "$DEPLOY_DIR/monitoring/vector/sink-remote.yaml.template" "$vector_sink"
            fi
            log "Monitoring: remote mode, pushing to $remote_url as tenant '$remote_tenant' (logs: ${logs_enabled:-false})."
            ;;
    esac
    {
        printf 'MONITORING_MODE=%s\n' "$MONITORING_MODE"
        # Grafana and Prometheus emit absolute links behind the /grafana/ and
        # /prometheus/ sub-paths of the uptime vhost.
        if [ "${UPTIME_ENABLED:-false}" == "true" ] && [ -n "${UPTIME_DOMAIN:-}" ] && [ "${UPTIME_DOMAIN:-}" != "null" ]; then
            printf 'MONITORING_BASE_URL=https://%s\n' "$UPTIME_DOMAIN"
        fi
        printf 'GRAFANA_ALERT_EMAILS="%s"\n' "$alert_emails"
        printf 'GRAFANA_ALERTING_DIR="%s"\n' "$alerting_dir"
        printf 'GRAFANA_SMTP_ENABLED=%s\n' "$smtp_enabled"
        printf 'GRAFANA_SMTP_HOST="%s"\n' "$smtp_host"
        printf 'GRAFANA_SMTP_USER="%s"\n' "$smtp_user"
        printf 'GRAFANA_SMTP_PASSWORD="%s"\n' "$smtp_password"
        printf 'GRAFANA_SMTP_FROM="%s"\n' "$smtp_from"
        printf 'GRAFANA_SCREENSHOTS=%s\n' "${screenshots:-false}"
        printf 'PM2_LOG_DIR="%s"\n' "$pm2_log_dir"
        if [ -f "$agent_config" ]; then
            printf 'PROMETHEUS_AGENT_CONFIG="%s"\n' "$agent_config"
        fi
        printf 'VECTOR_SINK_CONFIG="%s"\n' "$vector_sink"
        printf 'COMPOSE_PROFILES=%s\n' "$monitoring_profiles"
    } > "$DEPLOY_DIR/monitoring/.env" 2>/dev/null || true
    chmod 600 "$DEPLOY_DIR/monitoring/.env" 2>/dev/null || true
fi

# Generate Uptime configuration (optional)
if [ "${UPTIME_ENABLED:-false}" == "true" ] && [ -n "${UPTIME_DOMAIN:-}" ] && [ "${UPTIME_DOMAIN:-}" != "null" ]; then
    # Must run before rendering: the conf references the htpasswd file, so it has
    # to exist or `nginx -t` fails.
    setup_uptime_basic_auth
    replace_template \
        "$DEPLOY_DIR/nginx/uptime.conf.template" \
        "$NGINX_CONF_DIR/ethora-uptime.conf"
    # The /grafana/ and /prometheus/ locations only make sense with the local
    # monitoring stack behind them; without it they would answer 502.
    if [ "$MONITORING_MODE" == "local" ]; then
        sed -i '/#BEGIN_MONITORING_UI/d;/#END_MONITORING_UI/d' "$NGINX_CONF_DIR/ethora-uptime.conf"
    else
        sed -i '/#BEGIN_MONITORING_UI/,/#END_MONITORING_UI/d' "$NGINX_CONF_DIR/ethora-uptime.conf"
    fi
else
    remove_config_if_present "$NGINX_CONF_DIR/ethora-uptime.conf"
    rm -f "$UPTIME_HTPASSWD_FILE" 2>/dev/null || true
fi

# Bare root/apex domain -> app subdomain redirect (so e.g. chat.example.com
# lands on the app login instead of nginx's default "Welcome" page). Only
# when the apex differs from the web domain AND a cert covering the apex
# exists (the hosted-apps wildcard provides apex + *.<root>). The cert check
# avoids referencing a missing certificate, which would fail `nginx -t`.
if [ -n "${ROOT_DOMAIN:-}" ] && [ "${ROOT_DOMAIN}" != "${WEB_DOMAIN}" ] && [ -f "/etc/letsencrypt/live/${ROOT_DOMAIN}/fullchain.pem" ]; then
    replace_template \
        "$DEPLOY_DIR/nginx/root-redirect.conf.template" \
        "$NGINX_CONF_DIR/ethora-root-redirect.conf"
else
    remove_config_if_present "$NGINX_CONF_DIR/ethora-root-redirect.conf"
fi

# Bump top-level nginx limits in /etc/nginx/nginx.conf if the host is still
# on the stock defaults. Stock is `worker_connections 768;` with no
# `worker_rlimit_nofile`, which is inadequate for an Ethora host because
# every running bot in ai-service holds a persistent XMPP WebSocket
# connection through this nginx instance. With ~2000 bots (the realistic
# fleet size after the legacy-AI-Bot migration) the connection pool is
# exhausted and ALL new TLS handshakes (API, admin UI, monitoring probes)
# start failing with no worker available.
#
# Idempotent:
#  - Only bumps `worker_connections` when current value is < 8192.
#  - Only inserts `worker_rlimit_nofile 65535;` if no line for that
#    directive exists.
# A noop on hosts that already meet the threshold.
NGINX_MAIN_CONF="/etc/nginx/nginx.conf"
if [ -f "$NGINX_MAIN_CONF" ]; then
    if grep -qE '^[[:space:]]*worker_connections[[:space:]]+[0-9]+;' "$NGINX_MAIN_CONF"; then
        current_wc="$(grep -E '^[[:space:]]*worker_connections[[:space:]]+[0-9]+;' "$NGINX_MAIN_CONF" \
            | head -1 | grep -oE '[0-9]+' | head -1)"
        if [ -n "$current_wc" ] && [ "$current_wc" -lt 8192 ]; then
            sed -i 's/worker_connections[[:space:]]\+[0-9]\+;/worker_connections 16384;/' "$NGINX_MAIN_CONF"
            log "Bumped nginx worker_connections: ${current_wc} -> 16384"
        fi
    fi
    if ! grep -qE '^[[:space:]]*worker_rlimit_nofile\b' "$NGINX_MAIN_CONF"; then
        # Insert right after the worker_processes directive so it sits at
        # the top of the main context (the only valid location).
        sed -i '/^worker_processes/a worker_rlimit_nofile 65535;' "$NGINX_MAIN_CONF"
        log "Added worker_rlimit_nofile 65535 to nginx.conf"
    fi
fi

# Test Nginx configuration
log "Testing Nginx configuration..."
if nginx -t; then
    log "Nginx configuration is valid"
    systemctl reload nginx || systemctl restart nginx
    log "Nginx reloaded successfully"
    restart_nginx_if_binary_replaced
else
    error "Nginx configuration test failed"
fi

log "Nginx setup completed successfully"

