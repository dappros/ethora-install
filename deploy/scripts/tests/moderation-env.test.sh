#!/bin/bash
# Tests for the moderation env that setup-env.sh renders: the whole-image
# classifiers are lazy by default (services.moderation.lazy_image_models),
# an empty value keeps them loaded at startup, and a deploy.yml without the
# key or without a config file gets the default.
# Run: bash deploy/scripts/tests/moderation-env.test.sh   (needs yq)

set -u
S="$(cd "$(dirname "$0")/.." && pwd)"
SETUP_ENV="$S/setup-env.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
pass=0; failed=0
ok() { echo "ok   - $1"; pass=$((pass + 1)); }
fail() { echo "FAIL - $1${2:+ ($2)}"; failed=$((failed + 1)); }

command -v yq >/dev/null 2>&1 || { echo "yq is required"; exit 2; }

# The two pieces of setup-env.sh under test, taken from the script itself.
grep -E '^\s+export MODERATION_(TEXT_MODEL|LAZY_IMAGE_MODELS)=' "$SETUP_ENV" | sed 's/^ *//' > "$T/read.sh"
sed -n '/^if \[ "\${MODERATION_ENABLED:-false}" == "true" \]; then$/,/^else$/p' "$SETUP_ENV" | sed '$d' > "$T/render.sh"; echo fi >> "$T/render.sh"
[ "$(wc -l < "$T/read.sh")" -eq 2 ] && ok "deploy.yml reads text_model and lazy_image_models" || fail "deploy.yml reads" "$(cat "$T/read.sh")"
grep -q 'printf' "$T/render.sh" && ok "moderation.env render block found" || fail "render block"

# render <deploy.yml body or "-" for no config file> -> prints moderation.env
render() {
    local dir="$T/run$RANDOM"; mkdir -p "$dir"
    (
        unset MODERATION_TEXT_MODEL MODERATION_LAZY_IMAGE_MODELS
        DEPLOY_DIR="$dir"; MODERATION_ENABLED=true; MODERATION_PORT=8030; MODERATION_SECRET=s3cret
        if [ "$1" != "-" ]; then
            CONFIG_FILE="$dir/deploy.yml"; printf '%s\n' "$1" > "$CONFIG_FILE"
            # shellcheck source=/dev/null
            . "$T/read.sh"
        fi
        # shellcheck source=/dev/null
        . "$T/render.sh"
        cat "$dir/generated/moderation/moderation.env"
    )
}

out="$(render 'services: {moderation: {enabled: true}}')"
grep -qx 'MODERATION_LAZY_IMAGE_MODELS=falconsai,adamcodd' <<<"$out" && ok "key absent: both classifiers lazy" || fail "default" "$out"
grep -qx 'MODERATION_TEXT_MODEL=original' <<<"$out" && ok "key absent: text model original" || fail "text model default" "$out"
grep -qx 'MODERATION_SECRET=s3cret' <<<"$out" && grep -qx 'PORT=8030' <<<"$out" && ok "secret and port kept" || fail "secret/port" "$out"

out="$(render 'services: {moderation: {enabled: true, lazy_image_models: ""}}')"
grep -qx 'MODERATION_LAZY_IMAGE_MODELS=' <<<"$out" && ok '"" keeps both classifiers loaded at startup' || fail "empty value" "$out"

out="$(render 'services: {moderation: {enabled: true, lazy_image_models: "adamcodd", text_model: multilingual}}')"
grep -qx 'MODERATION_LAZY_IMAGE_MODELS=adamcodd' <<<"$out" && ok "one classifier lazy" || fail "single value" "$out"
grep -qx 'MODERATION_TEXT_MODEL=multilingual' <<<"$out" && ok "text model from deploy.yml" || fail "text model" "$out"

out="$(render -)"
grep -qx 'MODERATION_LAZY_IMAGE_MODELS=falconsai,adamcodd' <<<"$out" && ok "no config file: both classifiers lazy" || fail "no config" "$out"

grep -qE '^\s+lazy_image_models: "falconsai,adamcodd"' "$S/../config/deploy.yml.template" && ok "deploy.yml.template documents the key" || fail "template key"

echo
echo "passed: $pass  failed: $failed"
[ "$failed" -eq 0 ]
