#!/usr/bin/env bash
# configure.sh - write .env for the Ethora Core compose bundle from a few
# answers. The compose counterpart of deploy/scripts/setup.sh: same answers,
# same host derivation, every secret generated. Needs bash and coreutils
# only; nothing is installed and nothing is started.
#
# Usage
#   ./configure.sh                                        interactive
#   ./configure.sh --domain chat.example.com --admin-email ops@example.com --yes
#   ./configure.sh --domain 203-0-113-10.sslip.io --admin-email ops@example.com --yes
#
# Answers (flag, or env ETHORA_SETUP_<NAME>, or prompt):
#   --domain ROOT            root domain: api./app./xmpp./files./secure-files. derive from it;
#                            `auto` = <this server's public IP with dashes>.sslip.io
#   --public-url URL         one origin instead: https://chat.example.com, or
#                            http://<LAN address>:<port> (sets HTTP_PORT)
#   --api/--web/--xmpp/--files HOST   explicit host overrides
#   --secure-files HOST|off  chat attachments host (default secure-files.<root>); off = public bucket
#   --admin-email EMAIL      platform admin, base app owner, Let's Encrypt contact
#   --admin-password PASS    default: generated, printed once
#   --display-name NAME      base app display name (default: Ethora)
#   --license-key KEY        ETHORA1.<payload>.<signature>; empty = Ethora Core
#   --no-call-home           air-gapped install (needs an offline key)
#   --aws-marketplace        Ethora Enterprise paid through AWS Marketplace: the key comes
#                            from the licence server, which checks this EC2 instance's
#                            AWS-signed identity (the instance must run the paid AMI);
#                            kept in .env (ETHORA_LICENSE_SOURCE), so every re-run renews it
#   --azure-marketplace      the same for Azure Marketplace: the VM's attested document
#                            (Azure IMDS, signed by Microsoft) must name our paid plan
#   --modules LIST           modules to run, comma-separated (ai, push, playground,
#                            mcp, uptime, calls), or `none`; each one is a compose
#                            profile. The Enterprise modules' images are private:
#                            with a licence key, configure.sh fetches the licence's
#                            registry credential, runs `docker login` and checks
#                            that every module image can be pulled. (calls uses
#                            public images and opens media ports on the host.)
#   --registry-user USER     log in with this Docker Hub account instead of the
#   --registry-token TOKEN   licence's credential (a dappros org member's token)
#   --no-registry-check      skip the registry login and the image access check
#   --ai-api-key KEY         ai module: key of the OpenAI-compatible provider (embeddings; chat without an Anthropic key)
#   --anthropic-key KEY      ai module: Anthropic key; the default chat model (auto) is then Claude Sonnet 5.5
#   --ai-api-url URL         ai module: provider base URL (default https://api.openai.com/v1)
#   --widget HOST            ai module: widget host (default widget.<root>)
#   --no-caddy               no bundled proxy; the platform routes the five hosts
#   --caddy                  bundled proxy back on (the default on a fresh install)
#   --community / --no-community   the community pages (app.<root>/community/; licensed,
#                            needs the `community` feature): the API's default for the
#                            server switch, which a super admin can also flip in the
#                            admin panel (off by default)
#   --community-hosts LIST   custom host names of communities, comma-separated (Caddy
#                            gets their certificates), or `none`
#   --updater / --no-updater "Update now" in the admin panel (profile `updater`, on by
#                            default): a service that holds the Docker socket and runs ./update.sh
#   --local-certs            Caddy issues self-signed certificates (LAN tests)
#   --out FILE               default: .env next to this script
#   --force                  start over: regenerate every secret (fresh installs only)
#   --yes                    non-interactive: never prompt, fail on missing answers
#   --dry-run                print the resolved answers and exit without writing
#
# Re-running on an existing .env reconfigures it: secrets and every value
# not answered again are kept, so the databases keep accepting them.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$SCRIPT_DIR/.env.example"
OUT_FILE="$SCRIPT_DIR/.env"

log()  { echo "[configure] $*"; }
warn() { echo "[configure] $*" >&2; }
die()  { echo "[configure] ERROR: $*" >&2; exit 1; }

A_DOMAIN="${ETHORA_SETUP_DOMAIN:-}"
A_PUBLIC_URL="${ETHORA_SETUP_PUBLIC_URL:-}"
A_API="${ETHORA_SETUP_API:-}"; A_WEB="${ETHORA_SETUP_WEB:-}"; A_XMPP="${ETHORA_SETUP_XMPP:-}"; A_FILES="${ETHORA_SETUP_FILES:-}"
A_SECURE_FILES="${ETHORA_SETUP_SECURE_FILES:-}"
A_ADMIN_EMAIL="${ETHORA_SETUP_ADMIN_EMAIL:-}"
A_ADMIN_PASSWORD="${ETHORA_SETUP_ADMIN_PASSWORD:-}"
A_DISPLAY_NAME="${ETHORA_SETUP_DISPLAY_NAME:-}"
A_LICENSE_KEY="${ETHORA_SETUP_LICENSE_KEY:-}"
A_CALL_HOME="${ETHORA_SETUP_CALL_HOME:-}"
A_LICENSE_SOURCE="${ETHORA_SETUP_LICENSE_SOURCE:-}"
A_MODULES="${ETHORA_SETUP_MODULES:-}"
A_AI_API_KEY="${ETHORA_SETUP_AI_API_KEY:-}"; A_ANTHROPIC_KEY="${ETHORA_SETUP_ANTHROPIC_API_KEY:-}"; A_AI_API_URL="${ETHORA_SETUP_AI_API_URL:-}"; A_WIDGET="${ETHORA_SETUP_WIDGET:-}"
A_REG_USER="${ETHORA_SETUP_REGISTRY_USER:-}"; A_REG_TOKEN="${ETHORA_SETUP_REGISTRY_TOKEN:-}"
REGISTRY_CHECK="${ETHORA_SETUP_REGISTRY_CHECK:-true}"
A_CADDY=""; A_LOCAL_CERTS=false
A_COMMUNITY="${ETHORA_SETUP_COMMUNITY:-}"; A_COMMUNITY_HOSTS="${ETHORA_SETUP_COMMUNITY_HOSTS:-}"
A_UPDATER="${ETHORA_SETUP_UPDATER:-}"
# The updater's default for installs that never chose (--no-updater turns it off).
UPDATER_DEFAULT="${ETHORA_UPDATER_DEFAULT:-on}"
FORCE=false; YES=false; DRY_RUN=false

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --domain) A_DOMAIN="$2"; shift 2 ;;
    --public-url) A_PUBLIC_URL="$2"; shift 2 ;;
    --api) A_API="$2"; shift 2 ;;
    --web) A_WEB="$2"; shift 2 ;;
    --xmpp) A_XMPP="$2"; shift 2 ;;
    --files) A_FILES="$2"; shift 2 ;;
    --secure-files) A_SECURE_FILES="$2"; shift 2 ;;
    --admin-email) A_ADMIN_EMAIL="$2"; shift 2 ;;
    --admin-password) A_ADMIN_PASSWORD="$2"; shift 2 ;;
    --display-name) A_DISPLAY_NAME="$2"; shift 2 ;;
    --license-key) A_LICENSE_KEY="$2"; shift 2 ;;
    --no-call-home) A_CALL_HOME="false"; shift ;;
    --aws-marketplace) A_LICENSE_SOURCE="aws-marketplace"; shift ;;
    --azure-marketplace) A_LICENSE_SOURCE="azure-marketplace"; shift ;;
    --modules) A_MODULES="$2"; shift 2 ;;
    --ai-api-key) A_AI_API_KEY="$2"; shift 2 ;;
    --anthropic-key) A_ANTHROPIC_KEY="$2"; shift 2 ;;
    --ai-api-url) A_AI_API_URL="$2"; shift 2 ;;
    --widget) A_WIDGET="$2"; shift 2 ;;
    --registry-user) A_REG_USER="$2"; shift 2 ;;
    --registry-token) A_REG_TOKEN="$2"; shift 2 ;;
    --no-registry-check) REGISTRY_CHECK=false; shift ;;
    --no-caddy) A_CADDY="off"; shift ;;
    --caddy) A_CADDY="on"; shift ;;
    --community) A_COMMUNITY="on"; shift ;;
    --no-community) A_COMMUNITY="off"; shift ;;
    --community-hosts) A_COMMUNITY_HOSTS="$2"; shift 2 ;;
    --updater) A_UPDATER="on"; shift ;;
    --no-updater) A_UPDATER="off"; shift ;;
    --local-certs) A_LOCAL_CERTS=true; shift ;;
    --out) OUT_FILE="$2"; shift 2 ;;
    --force) FORCE=true; shift ;;
    --yes|--non-interactive|-y) YES=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

[ -f "$TEMPLATE" ] || die "$TEMPLATE not found; run this script from the bundle directory"

# ----------------------------------------------------------------- helpers --
# Kept identical to deploy/scripts/setup.sh (deploy/scripts/tests/compose-bundle.test.sh checks).
norm_host() { printf '%s' "$1" | tr 'A-Z' 'a-z' | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##; s#\.$##; s#^[[:space:]]+|[[:space:]]+$##g'; }
valid_host() { [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] || [ "$1" = "localhost" ]; }
valid_email() { [[ "$1" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || [[ "$1" =~ ^[^[:space:]@]+@localhost$ ]]; }
valid_key() { [[ "$1" =~ ^ETHORA1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]]; }

is_tty() { [ -t 0 ] && [ -t 1 ]; }
# This server's public IPv4 (an echo service, else the first global address
# of the host), or nothing. sslip.io resolves <a-b-c-d>.sslip.io to a.b.c.d,
# so a server without a domain gets five working hosts and real certificates.
public_ip() {
  local ip=""
  if command -v curl >/dev/null 2>&1; then
    for u in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
      ip="$(curl -fsS -4 -m 4 "$u" 2>/dev/null | tr -d '[:space:]')"
      [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] && break; ip=""
    done
  fi
  if [ -z "$ip" ] && command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -vE '^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)' | head -n 1)"
  fi
  printf '%s' "$ip"
}
sslip_domain() { local ip; ip="$(public_ip)"; [ -n "$ip" ] && printf '%s.sslip.io' "$(printf '%s' "$ip" | tr . -)"; }
prompt() { # prompt VAR "question" "default": only when interactive and VAR is empty
  local var="$1" q="$2" def="${3:-}" ans
  [ -n "${!var}" ] && return 0
  if [ "$YES" = true ] || ! is_tty; then printf -v "$var" '%s' "$def"; return 0; fi
  if [ -n "$def" ]; then read -r -p "$q [$def]: " ans </dev/tty; else read -r -p "$q: " ans </dev/tty; fi
  printf -v "$var" '%s' "${ans:-$def}"
}
# Letters and digits only: safe in .env, YAML, JSON, URLs and sed.
rand() { local n="$1" s=""; while [ "${#s}" -lt "$n" ]; do s="$s$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"; done; printf '%s' "${s:0:$n}"; }
# AES-256-CBC key and IV as hex ("<64 hex>:<32 hex>"), the format the API expects
# for its at-rest encryption secrets.
keyiv() { local h; h="$(head -c 48 /dev/urandom | od -An -tx1 | tr -d ' \n')"; printf '%s:%s' "${h:0:64}" "${h:64:32}"; }

# Values of an existing .env (plain KEY=value, optionally quoted, as this
# script writes them), kept as OLD_<KEY>; bash 3.2 compatible (macOS).
OLD_KEYS=""
read_env() {
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    if [[ "$val" =~ ^\'(.*)\'$ ]]; then val="${BASH_REMATCH[1]}"; elif [[ "$val" =~ ^\"(.*)\"$ ]]; then val="${BASH_REMATCH[1]}"; fi
    printf -v "OLD_$key" '%s' "$val"
    OLD_KEYS="$OLD_KEYS $key"
  done < "$1"
}
old() { local n="OLD_$1"; printf '%s' "${!n:-}"; }
has_old() { local n="OLD_$1"; [ -n "${!n+x}" ]; }

if [ -f "$OUT_FILE" ]; then
  if [ "$FORCE" = true ]; then
    warn "WARNING: --force regenerates every secret in $OUT_FILE; databases initialised with the old ones will refuse the new passwords. Only for a fresh install."
  else
    read_env "$OUT_FILE"
    log "$OUT_FILE exists: reconfiguring it (secrets and unanswered values kept; --force to start over)"
  fi
fi

# ------------------------------------------------------------ gather answers --
# One origin (PUBLIC_URL) or five hosts under a root domain.
[ -z "$A_PUBLIC_URL" ] && [ -z "$A_DOMAIN" ] && A_PUBLIC_URL="$(old PUBLIC_URL)"
PORT_FROM_URL=""
if [ -n "$A_PUBLIC_URL" ]; then
  A_PUBLIC_URL="${A_PUBLIC_URL%/}"
  [[ "$A_PUBLIC_URL" =~ ^(https?)://([^/:]+)(:([0-9]+))?$ ]] || die "--public-url must be http(s)://host[:port] with no path (got: $A_PUBLIC_URL)"
  _scheme="${BASH_REMATCH[1]}"; _host="$(norm_host "${BASH_REMATCH[2]}")"; _port="${BASH_REMATCH[4]}"
  valid_host "$_host" || [[ "$_host" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ "$_host" =~ ^[a-z0-9-]+$ ]] || die "not a valid host in --public-url: $_host"
  A_PUBLIC_URL="$_scheme://$_host${_port:+:$_port}"
  if [ "$_scheme" = http ]; then PORT_FROM_URL="${_port:-80}"; elif [ -n "$_port" ]; then die "an https --public-url uses port 443; drop :$_port"; fi
  A_DOMAIN=""; V_API=""; V_WEB=""; V_XMPP=""; V_FILES=""; V_SECURE_FILES=""; V_WIDGET=""
else
  [ -z "$A_DOMAIN" ] && A_DOMAIN="$(old ROOT_DOMAIN)"
  if [ "$YES" != true ] && is_tty && [ -z "$A_DOMAIN" ]; then
    echo
    echo "Ethora Core, compose bundle. Two questions; everything else is derived or generated."
    echo "Root domain: the five service hosts derive from it, e.g. chat.example.com ->"
    echo "  api., app., xmpp., files. and secure-files.chat.example.com"
    echo "No domain yet? Press Enter for <this server's IP>.sslip.io: it resolves"
    echo "everywhere and gets real certificates. (One address instead of five hosts:"
    echo "re-run with --public-url.)"
    echo
    SUGGESTED_DOMAIN="$(sslip_domain || true)"
  fi
  prompt A_DOMAIN "Root domain" "${SUGGESTED_DOMAIN:-}"
  if [ "$A_DOMAIN" = auto ]; then
    A_DOMAIN="$(sslip_domain || true)"
    [ -n "$A_DOMAIN" ] || die "--domain auto: could not find this server's public IP; pass --domain"
    log "--domain auto: $A_DOMAIN"
  fi
  A_DOMAIN="$(norm_host "$A_DOMAIN")"
  [ -n "$A_DOMAIN" ] || die "a root domain is required (--domain chat.example.com), or --public-url"
  [ "$A_DOMAIN" != "localhost" ] || die "the compose bundle needs a public domain (Caddy obtains certificates for it); try <IP with dashes>.sslip.io, or --public-url http://localhost:8420"
  valid_host "$A_DOMAIN" || die "not a valid domain: $A_DOMAIN"

  # Host overrides: an answer wins, then a previous explicit override, then the
  # derived default (written empty, so it follows ROOT_DOMAIN).
  host_value() { # host_value <answer> <env key> <prefix>
    local v="$1"
    [ -z "$v" ] && v="$(old "$2")"
    [ -z "$v" ] && { echo ""; return; }
    v="$(norm_host "$v")"
    valid_host "$v" || die "not a valid host: $v"
    [ "$v" = "$3.$A_DOMAIN" ] && v=""
    echo "$v"
  }
  V_API="$(host_value "$A_API" API_DOMAIN api)"
  V_WEB="$(host_value "$A_WEB" WEB_DOMAIN app)"
  V_XMPP="$(host_value "$A_XMPP" XMPP_DOMAIN xmpp)"
  V_FILES="$(host_value "$A_FILES" FILES_DOMAIN files)"
  V_WIDGET="$(host_value "$A_WIDGET" WIDGET_DOMAIN widget)"
  # Attachments host: derived (written empty) unless answered; `off` is kept
  # literally and the renderer then leaves the fifth host out.
  [ -z "$A_SECURE_FILES" ] && A_SECURE_FILES="$(old SECURE_FILES_DOMAIN)"
  case "$(printf '%s' "$A_SECURE_FILES" | tr 'A-Z' 'a-z')" in
    off|none|false|no) V_SECURE_FILES="off" ;;
    *) V_SECURE_FILES="$(host_value "$A_SECURE_FILES" SECURE_FILES_DOMAIN secure-files)" ;;
  esac
fi

prompt A_ADMIN_EMAIL "Admin email (platform admin, base app owner, TLS contact)" "$(old ADMIN_EMAIL)"
[ -n "$A_ADMIN_EMAIL" ] || die "an admin email is required (--admin-email)"
valid_email "$A_ADMIN_EMAIL" || die "not a valid email: $A_ADMIN_EMAIL"

GENERATED_PASSWORD=false
if [ -z "$A_ADMIN_PASSWORD" ]; then
  A_ADMIN_PASSWORD="$(old ADMIN_PASSWORD)"
  if [ -z "$A_ADMIN_PASSWORD" ]; then A_ADMIN_PASSWORD="$(rand 20)"; GENERATED_PASSWORD=true; fi
fi

[ -z "$A_DISPLAY_NAME" ] && A_DISPLAY_NAME="$(old BASE_APP_DISPLAY_NAME)"
A_DISPLAY_NAME="${A_DISPLAY_NAME:-Ethora}"

[ -z "$A_LICENSE_KEY" ] && A_LICENSE_KEY="$(old ETHORA_LICENSE_KEY)"
A_LICENSE_KEY="$(printf '%s' "$A_LICENSE_KEY" | tr -d '[:space:]')"
if [ -n "$A_LICENSE_KEY" ] && ! valid_key "$A_LICENSE_KEY"; then
  die "license key does not look like an Ethora key (expected ETHORA1.<payload>.<signature>)"
fi
[ -z "$A_CALL_HOME" ] && A_CALL_HOME="$(old ETHORA_LICENSE_CALL_HOME)"
A_CALL_HOME="${A_CALL_HOME:-true}"

# Ethora Enterprise paid through AWS Marketplace: AWS bills the instance by
# the hour; the licence server checks the instance identity document AWS
# signs (IMDSv2) for our paid product code and issues a key bound to this
# instance and domain. Every run re-activates (domain changes, renewals).
[ -z "$A_LICENSE_SOURCE" ] && A_LICENSE_SOURCE="$(old ETHORA_LICENSE_SOURCE)"
case "$A_LICENSE_SOURCE" in ""|aws-marketplace|azure-marketplace) ;; *) die "unknown licence source: $A_LICENSE_SOURCE (aws-marketplace, azure-marketplace, or empty for a key)" ;; esac
json_esc() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"; printf '%s' "$s"; }
aws_activate() {
  local imds="${ETHORA_IMDS_URL:-http://169.254.169.254}" server tok doc sig p7 body domain key err
  server="${ETHORA_LICENSE_SERVER_URL:-$(old ETHORA_LICENSE_SERVER_URL)}"; server="${server:-https://license.ethora.com}"
  command -v curl >/dev/null 2>&1 || die "--aws-marketplace needs curl"
  tok="$(curl -fsS -m 5 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 300' "$imds/latest/api/token" 2>/dev/null)" \
    || die "--aws-marketplace: this does not look like an EC2 instance (no instance metadata at $imds)"
  doc="$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: $tok" "$imds/latest/dynamic/instance-identity/document")" || die "--aws-marketplace: cannot read the instance identity document"
  sig="$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: $tok" "$imds/latest/dynamic/instance-identity/signature" 2>/dev/null || true)"
  p7="$(curl -fsS -m 5 -H "X-aws-ec2-metadata-token: $tok" "$imds/latest/dynamic/instance-identity/rsa2048" 2>/dev/null || true)"
  case "$doc" in *marketplaceProductCodes*) ;; *) die "--aws-marketplace: this instance was not started from the Ethora Enterprise AMI on AWS Marketplace (no Marketplace product code); use a licence key instead (--license-key)" ;; esac
  domain="${A_DOMAIN:-$(printf '%s' "$A_PUBLIC_URL" | sed -E 's#^https?://##; s#[:/].*$##')}"
  body="{\"document\":\"$(json_esc "$doc")\",\"signature\":\"$(json_esc "$sig")\",\"pkcs7\":\"$(json_esc "$p7")\",\"domain\":\"$domain\",\"email\":\"$A_ADMIN_EMAIL\"}"
  err="$(mktemp)"
  if ! body="$(curl -sS -m 30 -X POST -H 'Content-Type: application/json' --data-binary "$body" "$server/v1/aws/activate" 2>"$err")"; then
    die "--aws-marketplace: cannot reach the licence server $server ($(head -1 "$err"))"
  fi
  rm -f "$err"
  key="$(printf '%s' "$body" | sed -n 's/.*"key" *: *"\([^"]*\)".*/\1/p' | head -1)"
  if [ -z "$key" ] || ! valid_key "$key"; then
    die "--aws-marketplace: the licence server did not activate this instance: $(printf '%s' "$body" | sed -n 's/.*"error" *: *"\([^"]*\)".*/\1/p' | head -1) (support@ethora.com)"
  fi
  A_LICENSE_KEY="$key"
  log "AWS Marketplace: activated ($(printf '%s' "$body" | sed -n 's/.*"lid" *: *"\([^"]*\)".*/\1/p' | head -1), domain $domain, expires $(printf '%s' "$body" | sed -n 's/.*"expiresAt" *: *"\([^"]*\)".*/\1/p' | head -1))"
}
# Azure: the attested document (PKCS#7 signed by Microsoft) names the
# Marketplace plan the VM was deployed from; fetched right before the call
# (it expires within hours, sometimes minutes).
azure_activate() {
  local imds="${ETHORA_IMDS_URL:-http://169.254.169.254}" server nonce raw sig body domain key err
  server="${ETHORA_LICENSE_SERVER_URL:-$(old ETHORA_LICENSE_SERVER_URL)}"; server="${server:-https://license.ethora.com}"
  command -v curl >/dev/null 2>&1 || die "--azure-marketplace needs curl"
  nonce="$(date +%s)"; nonce="${nonce:0:10}"
  raw="$(curl -fsS -m 10 -H 'Metadata: true' "$imds/metadata/attested/document?api-version=2023-07-01&nonce=$nonce" 2>/dev/null)" \
    || die "--azure-marketplace: this does not look like an Azure VM (no instance metadata at $imds)"
  sig="$(printf '%s' "$raw" | sed -n 's/.*"signature" *: *"\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$sig" ] || die "--azure-marketplace: the VM's attested document came back empty"
  domain="${A_DOMAIN:-$(printf '%s' "$A_PUBLIC_URL" | sed -E 's#^https?://##; s#[:/].*$##')}"
  body="{\"signature\":\"$(json_esc "$sig")\",\"nonce\":\"$nonce\",\"domain\":\"$domain\",\"email\":\"$A_ADMIN_EMAIL\"}"
  err="$(mktemp)"
  if ! body="$(curl -sS -m 30 -X POST -H 'Content-Type: application/json' --data-binary "$body" "$server/v1/azure/activate" 2>"$err")"; then
    die "--azure-marketplace: cannot reach the licence server $server ($(head -1 "$err"))"
  fi
  rm -f "$err"
  key="$(printf '%s' "$body" | sed -n 's/.*"key" *: *"\([^"]*\)".*/\1/p' | head -1)"
  if [ -z "$key" ] || ! valid_key "$key"; then
    die "--azure-marketplace: the licence server did not activate this VM: $(printf '%s' "$body" | sed -n 's/.*"error" *: *"\([^"]*\)".*/\1/p' | head -1) (support@ethora.com)"
  fi
  A_LICENSE_KEY="$key"
  log "Azure Marketplace: activated ($(printf '%s' "$body" | sed -n 's/.*"lid" *: *"\([^"]*\)".*/\1/p' | head -1), domain $domain, expires $(printf '%s' "$body" | sed -n 's/.*"expiresAt" *: *"\([^"]*\)".*/\1/p' | head -1))"
}
case "$A_LICENSE_SOURCE" in
  aws-marketplace|azure-marketplace)
    [ "$A_CALL_HOME" != false ] || die "--$A_LICENSE_SOURCE needs call-home (the key is renewed by the licence server)"
    if [ "$DRY_RUN" = true ]; then log "$([ "$A_LICENSE_SOURCE" = aws-marketplace ] && echo AWS || echo Azure) Marketplace: would activate this instance (dry run)"
    elif [ "$A_LICENSE_SOURCE" = aws-marketplace ]; then aws_activate
    else azure_activate; fi ;;
esac

# Profiles: the bundled proxy (caddy) and the Enterprise modules. The
# modules answered replace the previous ones; the proxy choice is kept.
KNOWN_MODULES=" ai push playground mcp uptime calls "
old_profiles="$(old COMPOSE_PROFILES)"; has_old COMPOSE_PROFILES || old_profiles="caddy"
CADDY_ON=false; case ",$old_profiles," in *,caddy,*) CADDY_ON=true ;; esac
[ "$A_CADDY" = "off" ] && CADDY_ON=false
[ "$A_CADDY" = "on" ] && CADDY_ON=true
MODULES=""
if [ -n "$A_MODULES" ]; then
  for m in $(printf '%s' "$A_MODULES" | tr ',' ' ' | tr 'A-Z' 'a-z'); do
    [ "$m" = none ] && continue
    case "$KNOWN_MODULES" in *" $m "*) ;; *) die "unknown module: $m (available:$KNOWN_MODULES)" ;; esac
    case " $MODULES " in *" $m "*) ;; *) MODULES="$MODULES${MODULES:+ }$m" ;; esac
  done
else
  for m in $(printf '%s' "$old_profiles" | tr ',' ' '); do
    case "$KNOWN_MODULES" in *" $m "*) MODULES="$MODULES${MODULES:+ }$m" ;; esac
  done
fi
PROFILES=""; [ "$CADDY_ON" != true ] || PROFILES="caddy"
for m in $MODULES; do PROFILES="$PROFILES${PROFILES:+,}$m"; done
# The updater: the answer, else the previous choice, else the default.
UPDATER="$A_UPDATER"; [ -n "$UPDATER" ] || UPDATER="$(old ETHORA_UPDATER)"; [ -n "$UPDATER" ] || UPDATER="$UPDATER_DEFAULT"
case "$UPDATER" in on|off) ;; *) die "ETHORA_UPDATER must be on or off (got: $UPDATER)" ;; esac
[ "$UPDATER" != on ] || PROFILES="$PROFILES${PROFILES:+,}updater"
AI_ON=false; case " $MODULES " in *" ai "*) AI_ON=true ;; esac
[ -z "$A_AI_API_KEY" ] && A_AI_API_KEY="$(old AI_API_KEY)"
[ -z "$A_ANTHROPIC_KEY" ] && A_ANTHROPIC_KEY="$(old ANTHROPIC_API_KEY)"
[ -z "$A_AI_API_URL" ] && A_AI_API_URL="$(old AI_API_URL)"
A_AI_API_URL="${A_AI_API_URL:-https://api.openai.com/v1}"
if [ "$AI_ON" = true ]; then
  [ -n "$A_LICENSE_KEY" ] || warn "WARNING: the ai module needs a licence key with the ai feature (--license-key); without one the API refuses agent requests"
  [ -n "$A_AI_API_KEY" ] || [ -n "$A_ANTHROPIC_KEY" ] || warn "WARNING: no AI provider key (--ai-api-key / --anthropic-key); agents cannot answer until AI_API_KEY or ANTHROPIC_API_KEY is set in .env"
  [ -n "$A_AI_API_KEY" ] || [ -z "$A_ANTHROPIC_KEY" ] || warn "WARNING: no --ai-api-key: agents answer with Claude, but knowledge search (embeddings) needs an OpenAI-compatible key in AI_API_KEY"
fi
if [ -n "$A_PUBLIC_URL" ]; then
  for m in playground mcp uptime calls; do
    case " $MODULES " in *" $m "*) die "the $m module needs a host of its own (api./app./... under a root domain); it cannot run on a one-origin install" ;; esac
  done
fi
# Community pages: the answer, else the previous setting, else off. Custom
# hosts are plain host names, none of the install's own; `none` clears them.
case "$(printf '%s' "$A_COMMUNITY" | tr 'A-Z' 'a-z')" in
  on|true|yes) COMMUNITY=true ;; off|false|no) COMMUNITY=false ;;
  "") COMMUNITY="$(old COMMUNITY_ENABLED)"; [ "$COMMUNITY" = true ] || COMMUNITY=false ;;
  *) die "--community takes no value; use --community or --no-community" ;;
esac
[ -n "$A_COMMUNITY_HOSTS" ] || A_COMMUNITY_HOSTS="$(old COMMUNITY_HOSTS)"
COMMUNITY_HOSTS=""
if [ "$(printf '%s' "$A_COMMUNITY_HOSTS" | tr 'A-Z' 'a-z')" != none ]; then
  for h in $(printf '%s' "$A_COMMUNITY_HOSTS" | tr ',' ' '); do
    h="$(norm_host "$h")"; [ -n "$h" ] || continue
    valid_host "$h" && [ "$h" != localhost ] || die "--community-hosts: not a valid host name: $h"
    case " ${V_API:-api.$A_DOMAIN} ${V_WEB:-app.$A_DOMAIN} ${V_XMPP:-xmpp.$A_DOMAIN} ${V_FILES:-files.$A_DOMAIN} ${V_WIDGET:-widget.$A_DOMAIN} " in
      *" $h "*) die "--community-hosts: $h is one of the install's own hosts" ;;
    esac
    case ",$COMMUNITY_HOSTS," in *",$h,"*) continue ;; esac
    COMMUNITY_HOSTS="$COMMUNITY_HOSTS${COMMUNITY_HOSTS:+,}$h"
  done
fi
if [ "$COMMUNITY" = true ] && [ -z "$A_LICENSE_KEY" ] && [ -z "$A_LICENSE_SOURCE" ]; then
  warn "WARNING: the community pages need a licence key with the community feature (--license-key); without one the API keeps them off"
fi
if [ -n "$COMMUNITY_HOSTS" ] && [[ "$A_PUBLIC_URL" == http://* ]]; then
  warn "WARNING: --community-hosts are not served on a plain-HTTP one-origin install"
fi
CADDY_OPTS="$(old CADDY_GLOBAL_OPTIONS)"
[ "$A_LOCAL_CERTS" = true ] && CADDY_OPTS="local_certs"

# Every value goes into .env. Refuse the one character this file format
# cannot carry literally in a single-quoted value.
[ -z "$A_REG_TOKEN" ] || [ -n "$A_REG_USER" ] || die "--registry-token needs --registry-user"
for v in "$A_ADMIN_PASSWORD" "$A_DISPLAY_NAME" "$A_AI_API_KEY" "$A_ANTHROPIC_KEY"; do
  case "$v" in *"'"*) die "values cannot contain a single quote (') - choose another admin password / display name" ;; esac
done

# ------------------------------------------------------------------ report --
echo
if [ -n "$A_PUBLIC_URL" ]; then
  echo "  One origin:      $A_PUBLIC_URL (web app, API, XMPP and files routed by path)"
else
  echo "  Hosts:           api=${V_API:-api.$A_DOMAIN} web=${V_WEB:-app.$A_DOMAIN}"
  echo "                   xmpp=${V_XMPP:-xmpp.$A_DOMAIN} files=${V_FILES:-files.$A_DOMAIN}"
  echo "                   secure-files=$([ "$V_SECURE_FILES" = off ] && echo "off (public bucket)" || echo "${V_SECURE_FILES:-secure-files.$A_DOMAIN}")"
fi
echo "  Admin:           $A_ADMIN_EMAIL  ($([ "$GENERATED_PASSWORD" = true ] && echo "password generated" || echo "password kept/supplied"))"
echo "  Display name:    $A_DISPLAY_NAME"
case "$A_LICENSE_SOURCE" in
  aws-marketplace) LIC_TEXT="AWS Marketplace (billed by AWS, key from the licence server)" ;;
  azure-marketplace) LIC_TEXT="Azure Marketplace (billed by Azure, key from the licence server)" ;;
  *) if [ -n "$A_LICENSE_KEY" ]; then LIC_TEXT="key ${A_LICENSE_KEY:0:24}..."; else LIC_TEXT="none (Ethora Core; register from the admin panel)"; fi ;;
esac
echo "  License:         $LIC_TEXT  call-home=$A_CALL_HOME"
if [ -n "$MODULES" ]; then
  echo "  Modules:         $MODULES"
  [ "$AI_ON" != true ] || echo "                   ai: widget=$([ -n "$A_PUBLIC_URL" ] && echo "$A_PUBLIC_URL/widget/" || echo "${V_WIDGET:-widget.$A_DOMAIN}"), AI provider $A_AI_API_URL, key $([ -n "$A_AI_API_KEY" ] && echo set || echo MISSING)"
  for m in playground mcp uptime; do
    case " $MODULES " in *" $m "*) echo "                   $m: https://$m.$A_DOMAIN$([ "$m" = mcp ] && echo /mcp)$([ "$m" = uptime ] && echo ' (basic auth, password in .env as UPTIME_AUTH_PASSWORD)')" ;; esac
  done
  case " $MODULES " in *" calls "*) echo "                   calls: wss://livekit.$A_DOMAIN and turn.$A_DOMAIN:3478 (DNS records for both; open 3478 udp+tcp, 49160-49200/udp, 7881/tcp, 50000-50100/udp)" ;; esac
  case " $MODULES " in *" push "*) echo "                   push: api.$A_DOMAIN/push/ for mobile apps; platform keys uploaded in the admin panel" ;; esac
else
  echo "  Modules:         none (Ethora Core)"
fi
echo "  Community:       $([ "$COMMUNITY" = true ] && echo on || echo off)${COMMUNITY_HOSTS:+, custom hosts $COMMUNITY_HOSTS}"
echo "  Updater:         $([ "$UPDATER" = on ] && echo "on (Update now in the admin panel; it holds the Docker socket)" || echo "off (update with ./update.sh)")"
echo "  Proxy:           $([ -n "$PROFILES" ] && echo "bundled Caddy (ports ${PORT_FROM_URL:-$(old HTTP_PORT | grep . || echo 80)}/$(old HTTPS_PORT | grep . || echo 443))${CADDY_OPTS:+, $CADDY_OPTS}" || echo "none (route the five hosts yourself)")"
echo "  Output:          $OUT_FILE"
echo
echo "  Installing accepts the Ethora Core Software License:"
echo "  https://ethora.com/legal/ethora-core-license/"
echo
[ "$DRY_RUN" = true ] && { log "dry run, nothing written"; exit 0; }
if [ "$YES" != true ] && is_tty; then
  read -r -p "Write this configuration? [Y/n]: " _go </dev/tty
  case "$_go" in n|N|no|NO) die "aborted" ;; esac
fi

# ------------------------------------------------------------------- write --
# The answered values, as NEW_<KEY>.
set_new() { printf -v "NEW_$1" '%s' "$2"; }
set_new ROOT_DOMAIN "$A_DOMAIN"
set_new PUBLIC_URL "$A_PUBLIC_URL"
[ -n "$PORT_FROM_URL" ] && set_new HTTP_PORT "$PORT_FROM_URL"
set_new API_DOMAIN "$V_API"; set_new WEB_DOMAIN "$V_WEB"; set_new XMPP_DOMAIN "$V_XMPP"; set_new FILES_DOMAIN "$V_FILES"
set_new SECURE_FILES_DOMAIN "$V_SECURE_FILES"
set_new WIDGET_DOMAIN "$V_WIDGET"
set_new AI_API_KEY "$A_AI_API_KEY"; set_new AI_API_URL "$A_AI_API_URL"; set_new ANTHROPIC_API_KEY "$A_ANTHROPIC_KEY"
set_new ADMIN_EMAIL "$A_ADMIN_EMAIL"; set_new ADMIN_PASSWORD "$A_ADMIN_PASSWORD"
set_new BASE_APP_DISPLAY_NAME "$A_DISPLAY_NAME"
set_new ETHORA_LICENSE_KEY "$A_LICENSE_KEY"; set_new ETHORA_LICENSE_CALL_HOME "$A_CALL_HOME"
set_new ETHORA_LICENSE_SOURCE "$A_LICENSE_SOURCE"
set_new COMPOSE_PROFILES "$PROFILES"; set_new CADDY_GLOBAL_OPTIONS "$CADDY_OPTS"
set_new ETHORA_UPDATER "$UPDATER"
set_new COMMUNITY_ENABLED "$COMMUNITY"; set_new COMMUNITY_HOSTS "$COMMUNITY_HOSTS"
# Where the install lives on this host: the updater mounts it at the same path.
set_new ETHORA_BUNDLE_DIR "$SCRIPT_DIR"
set_new ETHORA_HOST_ROOT "$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || echo "$SCRIPT_DIR")"
v="$(old ETHORA_DOCKER_CONFIG)"; set_new ETHORA_DOCKER_CONFIG "${v:-${DOCKER_CONFIG:-${HOME:-/root}/.docker}}"
# Images: a stock image on the bare release line tag is what an empty setting
# means anyway, and an empty one follows ETHORA_TAG (update.sh pins builds).
for k in ETHORA_API_IMAGE ETHORA_FRONTEND_IMAGE ETHORA_XMPP_IMAGE ETHORA_AI_IMAGE ETHORA_PUSH_IMAGE \
         ETHORA_PLAYGROUND_IMAGE ETHORA_MCP_IMAGE ETHORA_UPTIME_IMAGE ETHORA_COMPOSE_INIT_IMAGE ETHORA_UPDATER_IMAGE; do
  [[ "$(old "$k")" =~ ^docker\.io/dappros/ethora-[a-z-]+:[0-9]{4}$ ]] && set_new "$k" ""
done
# Secrets: kept when present, generated otherwise. Lengths follow what the
# host installer generates (64 for signing keys, 32 for the rest).
secret() { local v; v="$(old "$1")"; [ -n "$v" ] || v="${3:-}$(rand "$2")"; set_new "$1" "$v"; }
secret JWT_SECRET 64
secret REFRESH_SECRET 64
secret XMPP_JWT_SECRET 64
secret XMPP_SECRET 32
# At-rest encryption: wallet private keys (CRYPTOPAIR_SECRET, a passphrase),
# custom object fields and the legacy encrypted upload path (key:iv). Never
# shared between installs; rotating them needs the re-encrypt tool.
secret CRYPTOPAIR_SECRET 48
secret_keyiv() { local v; v="$(old "$1")"; [ -n "$v" ] || v="$(keyiv)"; set_new "$1" "$v"; }
secret_keyiv SECRET_FOR_DB_ENCRYPTION
secret_keyiv SECRET_FOR_FILES_ENCRYPTION
secret XMPP_ADMIN_PASSWORD 24
secret INTERNAL_REQUESTS_SECRET 32
secret POSTGRES_PASSWORD 32
# The MySQL password of releases before PostgreSQL: kept when .env has it, for
# the one-time copy of that database (postgres-migrate); never generated.
[ -z "$(old MYSQL_ROOT_PASSWORD)" ] || set_new MYSQL_ROOT_PASSWORD "$(old MYSQL_ROOT_PASSWORD)"
secret MINIO_ROOT_USER 12 ethora-
secret MINIO_ROOT_PASSWORD 32
# The ai module's, generated for every install so the module can be switched
# on later. WIDGET_SCRIPT_VERSION is the widget URL's version suffix: fixed
# the first time (year and month) and kept, since pages embed that URL.
secret AI_SERVICE_SECRET 32
secret UPDATER_SECRET 32
secret DOCS_PARSE_SECRET 32
secret AI_POSTGRES_PASSWORD 32
secret B2B_PUSH_SECRET 32
secret UPTIME_POSTGRES_PASSWORD 32
secret UPTIME_AUTH_PASSWORD 24
# The calls module's: LiveKit's key pair (also its webhook signing pair) and
# the secret the API and coturn share for TURN credentials.
secret LIVEKIT_API_KEY 16 API
secret LIVEKIT_API_SECRET 48
secret TURN_SECRET 48
v="$(old WIDGET_SCRIPT_VERSION)"; set_new WIDGET_SCRIPT_VERSION "${v:-$(date -u +%y%m)}"

quote() { # plain when safe, else single-quoted (compose takes it literally)
  if [[ "$1" =~ ^[A-Za-z0-9_./:@,+=-]*$ ]]; then printf '%s' "$1"; else printf "'%s'" "$1"; fi
}

TMP="$(mktemp "$OUT_FILE.XXXXXX")"
trap 'rm -f "$TMP"' EXIT
WRITTEN=" "
while IFS= read -r line || [ -n "$line" ]; do
  if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
    key="${BASH_REMATCH[1]}"; def="${BASH_REMATCH[2]}"; n="NEW_$key"
    if [ -n "${!n+x}" ]; then val="${!n}"
    elif has_old "$key"; then val="$(old "$key")"
    else val="$def"; fi
    printf '%s=%s\n' "$key" "$(quote "$val")"
    WRITTEN="$WRITTEN$key "
  else
    printf '%s\n' "$line"
  fi
done < "$TEMPLATE" > "$TMP"
# Anything the operator added to the previous .env (POSTMARK_*, ...) is kept.
extra=""
for key in $OLD_KEYS; do
  case "$WRITTEN" in *" $key "*) continue ;; esac
  WRITTEN="$WRITTEN$key "
  extra="$extra$key=$(quote "$(old "$key")")"$'\n'
done
if [ -n "$extra" ]; then
  { echo; echo "# ------------------------------------------------------------- added --"; printf '%s' "$extra" | sort; } >> "$TMP"
fi
chmod 600 "$TMP"
mv "$TMP" "$OUT_FILE"
trap - EXIT
log "wrote $OUT_FILE"

if [ "$GENERATED_PASSWORD" = true ]; then
  echo
  echo "  Admin password (generated, shown once; it is also in $OUT_FILE as ADMIN_PASSWORD):"
  echo "  $A_ADMIN_PASSWORD"
  echo
fi
# --------------------------------------------------------------- registry --
# The module images are private. Log in with the licence's registry
# credential (or the one given), then ask the registry for every module image
# this install will pull, so a missing login shows here as one clear line
# instead of `docker compose up` aborting every pull with "Interrupted".
LICENSE_SERVER="${ETHORA_LICENSE_SERVER_URL:-$(old ETHORA_LICENSE_SERVER_URL)}"
LICENSE_SERVER="${LICENSE_SERVER:-https://license.ethora.com}"
REG_FAILED=false
json_str() { sed -n "s/.*\"$1\" *: *\"\([^\"]*\)\".*/\1/p" | head -1; }
registry_step() {
  local who errf reg_src="" body user="$A_REG_USER" token="$A_REG_TOKEN" images img out bad=""
  who="$(id -un 2>/dev/null || echo "this user")"
  errf="$(mktemp)"
  if ! command -v docker >/dev/null 2>&1; then
    warn "docker not found: install Docker, then re-run configure.sh to log in to the registry"; REG_FAILED=true; rm -f "$errf"; return
  fi
  if ! docker info >/dev/null 2>"$errf"; then
    warn "$who cannot reach the Docker daemon ($(head -1 "$errf"))."
    warn "Run configure.sh and docker compose as the same user, one that can run docker (or both with sudo)."
    REG_FAILED=true; rm -f "$errf"; return
  fi
  echo
  if [ -z "$token" ] && [ -n "$A_LICENSE_KEY" ] && [ "$A_CALL_HOME" != false ]; then
    if ! command -v curl >/dev/null 2>&1; then
      warn "curl not found: cannot fetch the licence's registry credential"
    elif body="$(curl -sS -m 20 -X POST -H 'Content-Type: application/json' -d "{\"key\":\"$A_LICENSE_KEY\"}" "$LICENSE_SERVER/v1/registry" 2>"$errf")"; then
      user="$(printf '%s' "$body" | json_str username)"; token="$(printf '%s' "$body" | json_str token)"
      if [ -n "$token" ]; then reg_src="the licence's registry credential"
      else warn "licence server: $(printf '%s' "$body" | json_str error)$(printf '%s' "$body" | json_str message)"; fi
    else
      warn "cannot reach the licence server $LICENSE_SERVER ($(head -1 "$errf"))"
    fi
  elif [ -n "$token" ]; then
    reg_src="--registry-user $user"
  fi
  if [ -n "$token" ]; then
    if printf '%s' "$token" | docker login -u "$user" --password-stdin docker.io >/dev/null 2>"$errf"; then
      log "logged in to Docker Hub as $user ($reg_src), for $who"
    else
      warn "docker login with $reg_src failed: $(grep -v '^WARNING' "$errf" | head -1)"
    fi
  fi
  if ! images="$(cd "$SCRIPT_DIR" && docker compose --env-file "$OUT_FILE" config --images 2>"$errf")"; then
    warn "cannot list the images (docker compose config: $(head -1 "$errf")); skipping the access check"; rm -f "$errf"; return
  fi
  for img in $(printf '%s\n' "$images" | grep -E '/ethora-(ai|push|playground|mcp|uptime)(:|@)' | sort -u); do
    if docker manifest inspect "$img" >/dev/null 2>"$errf"; then
      log "image access ok: $img"
    else
      out="$(tr '\n' ' ' <"$errf")"
      case "$out" in
        *denied*|*unauthorized*|*authentication*) warn "NO ACCESS: $img" ;;
        *"no such manifest"*|*"manifest unknown"*|*"not found"*) warn "NOT PUBLISHED: $img (check the *_IMAGE tags in $OUT_FILE)" ;;
        *) warn "cannot check $img: ${out:0:200}" ;;
      esac
      bad="$bad $img"
    fi
  done
  rm -f "$errf"
  [ -z "$bad" ] && return
  REG_FAILED=true
  echo >&2
  warn "The configuration is written, but docker compose cannot pull every module image as $who."
  if [ -z "$token" ] && [ -n "$A_LICENSE_KEY" ] && [ "$A_CALL_HOME" != false ]; then
    warn "The licence server gave no registry credential for this key (see above): ask Ethora support, or log in"
    warn "with a Docker Hub account that has access: --registry-user USER --registry-token TOKEN."
  elif [ -z "$token" ]; then
    warn "Log in to the registry first, then re-run configure.sh (or docker compose pull):"
    warn "  - with a licence key: --license-key ETHORA1... fetches the licence's registry credential;"
    warn "  - a Docker Hub account with access to the dappros images: --registry-user USER --registry-token TOKEN"
    warn "    (a personal access token with Read access; public-repo-only tokens cannot pull private images)."
  else
    warn "The credential ($reg_src) does not cover these images: ask Ethora support to extend it."
  fi
  if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ]; then
    warn "You ran this with sudo: Docker keeps root's login separate from $SUDO_USER's, so run docker compose with sudo too."
  fi
}
# (calls runs public images: nothing to log in to.)
PRIVATE_MODULES=" $MODULES "; PRIVATE_MODULES="${PRIVATE_MODULES// calls / }"
if [ -n "${PRIVATE_MODULES// /}" ] && [ "$REGISTRY_CHECK" = true ]; then registry_step; fi

echo
if [ "$REG_FAILED" = true ]; then
  echo "Next, once the registry problem above is fixed (re-run configure.sh to check again):"
else
  echo "Next$([ -n "${PRIVATE_MODULES// /}" ] && echo " (as $(id -un 2>/dev/null || echo "the same user"), the user whose registry login docker uses)"):"
fi
echo "  docker compose pull         # about 10 GB on disk with every module; any access problem shows here"
echo "  docker compose up -d        # first start takes a few minutes"
echo "  docker compose logs -f init # first-boot steps; ends with 'done'"
if [ "$REG_FAILED" = true ]; then exit 3; fi
