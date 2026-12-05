#!/bin/bash
# Tests for the translate service on a fresh install.sh run. Before this, a
# local install with services.translate.enabled came up without the service:
#   - install.sh gated the container on TRANSLATE_ENABLED, which only the child
#     setup-env.sh exported (moderation had the same gap)
#   - ejabberd-local.yml ships mod_translate commented out, and
#     update_translate_url only rewrote an active translate_url line
# Also covered: the local template no longer sets a base app owner password the
# API refuses (under 12 characters), and install.sh treats the old one as unset.
# Run: bash deploy/scripts/tests/translate-install.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
S="$ROOT/deploy/scripts"
C="$ROOT/deploy/config"
EJ="$ROOT/ejabberd-docker/docker"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
# Only what the test needs out of the parsed YAML, so no yq is required.
yget() { python3 -c 'import sys,yaml; d=yaml.safe_load(open(sys.argv[1])); m=(d.get("modules") or {}).get("mod_translate"); print("" if m is None else m.get(sys.argv[2], ""))' "$1" "$2"; }
has_mod() { python3 -c 'import sys,yaml; d=yaml.safe_load(open(sys.argv[1])); sys.exit(0 if "mod_translate" in (d.get("modules") or {}) else 1)' "$1"; }

echo "# scripts parse"
for f in install.sh setup-ejabberd-config.sh; do
  bash -n "$S/$f" && ok "bash -n $f" || fail "bash -n $f"
done

echo "# setup-ejabberd-config.sh: update_translate_url"
# The functions on their own; the script's top level reads deploy.yml.
{
  sed -n '/^log()/,/^}/p;/^warn()/,/^}/p' "$S/setup-ejabberd-config.sh"
  # sed_i is defined per platform inside an if/else block.
  sed -n '/^if sed --version/,/^fi$/p' "$S/setup-ejabberd-config.sh"
  sed -n '/^update_translate_url()/,/^}/p;/^update_translate_timeout()/,/^}/p' "$S/setup-ejabberd-config.sh"
} | tr -d '\r' > "$T/fns.sh"
URL="http://translate:3000/translate?"
run() { TRANSLATE_URL="$1" TRANSLATE_TIMEOUT_MS="${3:-}" bash -c 'source "$1"; update_translate_url "$2"; update_translate_timeout "$2"' _ "$T/fns.sh" "$2" >/dev/null 2>&1; }

if [ -f "$EJ/ejabberd-local.yml" ]; then
  cp "$EJ/ejabberd-local.yml" "$T/local.yml"
  ! has_mod "$T/local.yml" && ok "ejabberd-local.yml ships mod_translate off (what this covers)" || ok "ejabberd-local.yml already has mod_translate on"
  run "$URL" "$T/local.yml"
  [ "$(yget "$T/local.yml" translate_url)" = "$URL" ] && ok "local config: mod_translate on, pointed at the service" || fail "local config url" "$(grep -n -A2 'mod_translate:' "$T/local.yml")"
  [ "$(grep -cE '^[[:space:]]+mod_translate:' "$T/local.yml")" = 1 ] && ok "one active mod_translate block" || fail "block count"
  run "$URL" "$T/local.yml"
  [ "$(grep -cE '^[[:space:]]+mod_translate:' "$T/local.yml")" = 1 ] && ok "a second render adds nothing" || fail "second render"
  run "$URL" "$T/local.yml" 9000
  [ "$(yget "$T/local.yml" translate_timeout)" = 9000 ] && ok "translate_timeout lands in the added block" || fail "timeout" "$(grep -n -A3 'mod_translate:' "$T/local.yml")"
else
  fail "ejabberd-local.yml not found (submodules initialised?)"
fi

if [ -f "$EJ/ejabberd.yml" ]; then
  cp "$EJ/ejabberd.yml" "$T/prod.yml"
  run "$URL" "$T/prod.yml"
  [ "$(yget "$T/prod.yml" translate_url)" = "$URL" ] && ok "config with the block on: url replaced" || fail "prod url"
  [ "$(grep -cE '^[[:space:]]+mod_translate:' "$T/prod.yml")" = 1 ] && ok "no second block added" || fail "prod block count"
fi

cp "$EJ/ejabberd-local.yml" "$T/untouched.yml" 2>/dev/null && {
  run "" "$T/untouched.yml"
  cmp -s "$EJ/ejabberd-local.yml" "$T/untouched.yml" && ok "no TRANSLATE_URL: config untouched" || fail "changed without TRANSLATE_URL"
}

printf 'hosts:\n  - localhost\n' > "$T/nomods.yml"
out="$(TRANSLATE_URL="$URL" bash -c 'source "$1"; update_translate_url "$2"' _ "$T/fns.sh" "$T/nomods.yml" 2>&1)"
echo "$out" | grep -q "No modules: section" && ok "no modules: section: warns, adds nothing" || fail "no modules section" "$out"

echo "# setup-ejabberd-config.sh: update_translate_mode"
{
  sed -n '/^log()/,/^}/p;/^warn()/,/^}/p' "$S/setup-ejabberd-config.sh"
  sed -n '/^if sed --version/,/^fi$/p' "$S/setup-ejabberd-config.sh"
  sed -n '/^update_translate_mode()/,/^}/p' "$S/setup-ejabberd-config.sh"
} | tr -d '\r' > "$T/modefns.sh"
mode_run() { EJABBERD_DIR="$3" TRANSLATE_MODE="$1" bash -c 'source "$1"; update_translate_mode "$2"' _ "$T/modefns.sh" "$2" 2>&1; }
printf 'modules:\n  mod_translate:\n    translate_url: "%s"\n' "$URL" > "$T/mode.yml"
mkdir -p "$T/ej-new/docker/custom_modules/mod_translate/src" "$T/ej-old/docker/custom_modules/mod_translate/src"
printf -- '-module(mod_translate).\n%% translate_mode: sync, async, on_demand\n' > "$T/ej-new/docker/custom_modules/mod_translate/src/mod_translate.erl"
printf -- '-module(mod_translate).\n%% translate_mode: sync, async\n' > "$T/ej-old/docker/custom_modules/mod_translate/src/mod_translate.erl"
mode_run on_demand "$T/mode.yml" "$T/ej-new" >/dev/null
[ "$(yget "$T/mode.yml" translate_mode)" = on_demand ] && ok "on_demand written when the module has it" || fail "on_demand" "$(cat "$T/mode.yml")"
mode_run async "$T/mode.yml" "$T/ej-old" >/dev/null
[ "$(yget "$T/mode.yml" translate_mode)" = async ] && ok "async still written for a module without on_demand" || fail "async" "$(cat "$T/mode.yml")"
out="$(mode_run on_demand "$T/mode.yml" "$T/ej-old")"
[ "$(yget "$T/mode.yml" translate_mode)" = async ] && echo "$out" | grep -q "no on_demand mode" && ok "on_demand refused for a module without it (config left as it is)" || fail "on_demand on old module" "$out"
out="$(mode_run lazy "$T/mode.yml" "$T/ej-new")"
[ "$(yget "$T/mode.yml" translate_mode)" = async ] && echo "$out" | grep -q "must be sync, async or on_demand" && ok "unknown mode refused" || fail "unknown mode" "$out"
[ -f "$EJ/custom_modules/mod_translate/src/mod_translate.erl" ] && {
  grep -q "on_demand" "$EJ/custom_modules/mod_translate/src/mod_translate.erl" && ok "the ejabberd-docker checkout has on_demand" || ok "the ejabberd-docker checkout predates on_demand (pointer not bumped yet)"
}

echo "# setup-env.sh: services.translate.max_text_length"
grep -q "export TRANSLATE_MAX_TEXT_LENGTH=\"\$(yq eval '.services.translate.max_text_length" "$S/setup-env.sh" && ok "max_text_length read from deploy.yml" || fail "max_text_length read"
grep -q "printf 'MAX_TEXT_LENGTH=%s" "$S/setup-env.sh" && ok "MAX_TEXT_LENGTH written to translate.env when set" || fail "MAX_TEXT_LENGTH write"
grep -qE '^    max_text_length: ""' "$C/deploy.yml.template" && ok "deploy.yml.template documents max_text_length" || fail "template max_text_length"

echo "# install.sh: the service flags come from deploy.yml"
pc="$(sed -n '/^parse_config()/,/^}/p' "$S/install.sh")"
for k in translate moderation; do
  K="$(echo "$k" | tr a-z A-Z)"
  echo "$pc" | grep -q "export ${K}_ENABLED=\"\$(yq eval '.services.$k.enabled" && ok "parse_config reads services.$k.enabled" || fail "parse_config $k"
done
# The flags are read before the step that starts the containers.
first_read="$(grep -n "export TRANSLATE_ENABLED=\"\$(yq" "$S/install.sh" | head -1 | cut -d: -f1)"
use="$(grep -n 'if \[ "${TRANSLATE_ENABLED:-false}" == "true" \]' "$S/install.sh" | head -1 | cut -d: -f1)"
[ -n "$first_read" ] && [ -n "$use" ] && [ "$first_read" -lt "$use" ] && ok "TRANSLATE_ENABLED set before it is used" || fail "order" "read=$first_read use=$use"

echo "# base app owner password"
grep -qE '^  owner_password: ""' "$C/deploy-local.yml.template" && ok "local template leaves owner_password empty (admin.password)" || fail "local template owner_password" "$(grep -n owner_password "$C/deploy-local.yml.template")"
grep -q 'if \[ "$BASE_APP_OWNER_PASSWORD" == "admin123" \]' "$S/install.sh" && ok "install.sh treats the old template owner password as unset" || fail "owner placeholder"
! grep -q 'If `base` is omitted, the system installs into `source`' "$C/deploy-local.yml.template" "$C/deploy.yml.template" && ok "templates no longer promise an in-place install" || fail "templates base comment"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" = 0 ]
