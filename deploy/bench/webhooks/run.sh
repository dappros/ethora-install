#!/usr/bin/env bash
# One benchmark run on the local compose stack (deploy/compose, built from
# this checkout): restarts jobs with the delivery settings under test, starts
# the receiver with the given answer delay, sends the rate steps, prints the
# table. Run setup first (ROOMS conversations), or let this do it.
#
#   deploy/bench/webhooks/run.sh                       defaults below
#   CONCURRENCY=8 DELAY_MS=50 deploy/bench/webhooks/run.sh
#   RATES=600,800 DURATION=120 deploy/bench/webhooks/run.sh
#   deploy/bench/webhooks/run.sh teardown              removes the bench app
#
#   CONCURRENCY   WEBHOOK_DELIVERY_CONCURRENCY for jobs (default 50)
#   TIMEOUT_MS    WEBHOOK_TIMEOUT_MS for jobs (default 10000)
#   DELAY_MS      the receiver's answer delay (default 0)
#   ROOMS         conversations for a fresh setup (default 100)
#   RATES, DURATION, DRAIN: see load.mjs
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
compose_dir="$here/../../compose"
cd "$here"

set -a
# shellcheck disable=SC1091
. "$compose_dir/.env"
set +a
export COMPOSE_PROFILES=caddy
export COMPOSE_FILE=docker-compose.yml:docker-compose.dev.yml:../bench/webhooks/compose.override.yml

if [ "${1:-}" = teardown ]; then
  exec node teardown.mjs
fi

[ -f .state/setup.json ] || ROOMS="${ROOMS:-100}" node setup.mjs

export WEBHOOK_DELIVERY_CONCURRENCY="${CONCURRENCY:-50}"
export WEBHOOK_TIMEOUT_MS="${TIMEOUT_MS:-10000}"
(cd "$compose_dir" && docker compose up -d --no-build --no-deps jobs >/dev/null 2>&1)
for _ in $(seq 1 60); do
  docker logs --since 2m ethora-local-jobs-1 2>&1 | grep -q "\"concurrency\":${WEBHOOK_DELIVERY_CONCURRENCY}," && break
  sleep 2
done
# Let the stream consumer and the queue workers settle after the restart.
sleep 5

WEBHOOK_SECRET="$(node -p "require('./.state/setup.json').webhookSecret")" DELAY_MS="${DELAY_MS:-0}" node receiver.mjs &
receiver=$!
PROJECT="${COMPOSE_PROJECT_NAME:-ethora-local}" node sampler.mjs &
sampler=$!
trap 'kill $receiver $sampler 2>/dev/null || true' EXIT
sleep 1

LABEL="concurrency ${WEBHOOK_DELIVERY_CONCURRENCY}, receiver delay ${DELAY_MS:-0} ms, timeout ${WEBHOOK_TIMEOUT_MS} ms" node load.mjs
