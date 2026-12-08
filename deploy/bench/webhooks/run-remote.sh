#!/usr/bin/env bash
# The benchmark on two hosts, driven from your machine over SSH: the stack
# (deploy/compose built from source, with compose.override.yml) on one, the
# load generator and the webhook receiver on the other, so neither takes CPU
# from the stack and webhooks cross a real network hop.
#
#   STACK=ebench-stack LOADGEN=ebench-loadgen \
#   STACK_IP=172.31.x.x LOADGEN_IP=172.31.y.y deploy/bench/webhooks/run-remote.sh prepare
#   ... run-remote.sh run            CONCURRENCY, TIMEOUT_MS, DELAY_MS, RATES, DURATION, DRAIN as run.sh
#   ... run-remote.sh teardown       removes the benchmark app
#
#   STACK, LOADGEN        ssh destinations (host aliases are fine)
#   STACK_IP, LOADGEN_IP  their private addresses, as each sees the other
#   DIR                   the monoserver checkout on the stack host, and where
#                         the bench files go on the load host (~/ethora-monoserver)
#
# Both hosts need Node 22+; the stack host needs docker. `prepare` copies
# these files to the load host, points api/xmpp.ethora.localhost at the stack
# there (/etc/hosts), starts sampler.mjs on the stack host and runs setup.mjs
# with the stack's admin login. `run` writes results/<time>.json here too.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
: "${STACK:?}" "${LOADGEN:?}" "${STACK_IP:?}" "${LOADGEN_IP:?}"
DIR="${DIR:-ethora-monoserver}"
bench="$DIR/deploy/bench/webhooks"
compose_env='export COMPOSE_PROFILES=caddy COMPOSE_FILE=docker-compose.yml:docker-compose.dev.yml:../bench/webhooks/compose.override.yml'
files=(receiver.mjs sampler.mjs setup.mjs load.mjs teardown.mjs)

# Keepalives: a step can print nothing for minutes while a backlog drains.
ssh_opts=(-o LogLevel=ERROR -o ServerAliveInterval=20 -o ServerAliveCountMax=6)
on_stack() { ssh "${ssh_opts[@]}" "$STACK" "$@"; }
on_load() { ssh "${ssh_opts[@]}" "$LOADGEN" "$@"; }

case "${1:-run}" in
  prepare)
    on_load "mkdir -p $bench"
    (cd "$here" && rsync -az "${files[@]}" "$LOADGEN:$bench/")
    (cd "$here" && rsync -az "${files[@]}" "$STACK:$bench/")
    on_load "grep -q 'ethora-bench' /etc/hosts || printf '%s api.ethora.localhost xmpp.ethora.localhost # ethora-bench\n' $STACK_IP | sudo tee -a /etc/hosts >/dev/null"
    on_stack "pgrep -f '^node sampler.mjs' >/dev/null || (cd $bench && setsid nohup node sampler.mjs </dev/null >/tmp/sampler.log 2>&1 &)"
    # The stack's admin login, from its .env to the load host only (mode 600).
    on_stack "grep -E '^(ADMIN_EMAIL|ADMIN_PASSWORD)=' $DIR/deploy/compose/.env" | on_load "umask 077; cat > ~/.bench-admin.env"
    on_load "cd $bench && { [ -f .state/setup.json ] || { set -a; . ~/.bench-admin.env; set +a; ROOMS=${ROOMS:-100} RECEIVER_URL=http://$LOADGEN_IP:4100/hook node setup.mjs; }; }"
    ;;
  run)
    c="${CONCURRENCY:-50}"; t="${TIMEOUT_MS:-10000}"; d="${DELAY_MS:-0}"
    (cd "$here" && rsync -az "${files[@]}" "$LOADGEN:$bench/")
    on_stack "cd $DIR/deploy/compose && $compose_env && WEBHOOK_DELIVERY_CONCURRENCY=$c WEBHOOK_TIMEOUT_MS=$t docker compose up -d --no-build --no-deps jobs >/dev/null 2>&1
      for _ in \$(seq 1 60); do docker logs --since 2m ethora-local-jobs-1 2>&1 | grep -q '\"concurrency\":$c,' && break; sleep 2; done
      # Start from an empty stream: a backlog left by an earlier run would count here.
      for _ in \$(seq 1 120); do [ \"\$(docker exec ethora-local-redis-1 redis-cli XINFO GROUPS ethora:xmpp:events | sed -n '/^lag\$/{n;p}')\" = 0 ] && break; sleep 5; done; sleep 5"
    label="concurrency $c, receiver delay $d ms, timeout $t ms, stack $(on_stack nproc) vCPU"
    on_load "cd $bench && pkill -f '^node (receiver|load).mjs' || true
      while pgrep -f '^node receiver.mjs' >/dev/null; do sleep 0.5; done
      WEBHOOK_SECRET=\$(node -p \"require('./.state/setup.json').webhookSecret\") DELAY_MS=$d setsid nohup node receiver.mjs </dev/null >/tmp/receiver.log 2>&1 &
      for _ in \$(seq 1 20); do curl -sf localhost:4100/stats >/dev/null && break; sleep 0.5; done
      RATES=${RATES:-50,100,200,300,400,600,800} DURATION=${DURATION:-60} DRAIN=${DRAIN:-300} STOP_AFTER_BACKLOG=${STOP_AFTER_BACKLOG:-60} SAMPLER=http://$STACK_IP:4200 LABEL='$label' node load.mjs
      pkill -f '^node receiver.mjs' || true"
    mkdir -p "$here/results"
    latest="$(on_load "ls -t $bench/results/*.json | head -1")"
    rsync -az "$LOADGEN:$latest" "$here/results/"
    ;;
  teardown)
    on_load "cd $bench && set -a && . ~/.bench-admin.env && set +a && node teardown.mjs"
    ;;
  *) echo "usage: $0 prepare|run|teardown" >&2; exit 2 ;;
esac
