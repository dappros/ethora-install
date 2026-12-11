#!/bin/bash
#
# Checks that an ejabberd config file is the rendered one of this install and
# not the repository default: the SQL password is the install's PostgreSQL
# password, the database type is PostgreSQL and the XMPP host is the install's
# domain. update.sh runs it after
# the render and refuses to touch the chat server when it fails: on prod,
# 2026-11-20, a render that had failed unnoticed left the default in place and
# the recreated chat server could not log in to its database for 38 minutes.
#
#   check-ejabberd-config.sh <config> [template]
#   env: XMPP_DOMAIN (required), POSTGRES_PASSWORD (checked when set)
#
# The template, when given, is the repository default the config was rendered
# from: a config still carrying its password is refused too. No password is
# ever printed.
#
set -uo pipefail

cfg="${1:-}"
tpl="${2:-}"
if [ -z "$cfg" ]; then
  echo "usage: $0 <config> [template]" >&2
  exit 2
fi

# First `key: value` at the start of a line, surrounding quotes removed.
yaml_value() {
  sed -n "s/^$1:[[:space:]]*//p" "$2" | head -1 | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

problems=()
if [ ! -s "$cfg" ]; then
  problems+=("$cfg is missing or empty")
else
  pw="$(yaml_value sql_password "$cfg")"
  if [ -n "${POSTGRES_PASSWORD:-}" ] && [ "$pw" != "$POSTGRES_PASSWORD" ]; then
    problems+=("sql_password is not the install's PostgreSQL password (POSTGRES_PASSWORD in deploy/.deploy.env)")
  fi
  sql_type="$(yaml_value sql_type "$cfg")"
  if [ "$sql_type" != "pgsql" ]; then
    problems+=("sql_type is '${sql_type:-unset}', not pgsql: ejabberd runs on PostgreSQL (the postgres service) since this release")
  fi
  if [ -n "$tpl" ] && [ -s "$tpl" ]; then
    tpl_pw="$(yaml_value sql_password "$tpl")"
    if [ -n "$tpl_pw" ] && [ "$pw" = "$tpl_pw" ]; then
      problems+=("sql_password is still the repository default from $tpl")
    fi
  fi
  if [ -n "${XMPP_DOMAIN:-}" ]; then
    dom_re="$(printf '%s' "$XMPP_DOMAIN" | sed 's/[.]/\./g')"
    if ! sed -n '/^hosts:/,/^[a-z]/p' "$cfg" | grep -qE "^  - [\"']?${dom_re}[\"']?[[:space:]]*$"; then
      problems+=("hosts does not list the install's XMPP domain ${XMPP_DOMAIN}")
    fi
  else
    problems+=("XMPP_DOMAIN is not set, so the host cannot be checked")
  fi
fi

if [ "${#problems[@]}" -eq 0 ]; then
  exit 0
fi
echo "[ERROR] ejabberd config check failed for $cfg:" >&2
for p in "${problems[@]}"; do
  echo "[ERROR]   - $p" >&2
done
exit 1
