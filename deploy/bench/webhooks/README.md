# App webhook benchmark

Measures how fast chat messages come out as `message.created` app webhooks,
end to end, on the local compose stack built from this checkout:

```
client --XMPP--> ejabberd (mod_track_message) --> Redis stream ethora:xmpp:events
  --> backend-jobs: archive --> app-webhooks-queue (Bull) --> POST --> receiver
```

The figure is the time from the client sending a message to the receiver
getting its webhook (`e2e`), plus how long the stack needs to clear the
backlog after a burst.

## Files

| File | What it does |
|---|---|
| `setup.mjs` | Makes a fresh app, `ROOMS` users each in a room of their own, and a `message.created` webhook to the receiver. Writes `.state/setup.json`. |
| `receiver.mjs` | Takes the webhooks, checks the signature, times the benchmark messages. `DELAY_MS` is its answer delay. |
| `load.mjs` | One XMPP connection per room; sends the `RATES` steps round robin over the rooms; samples the queue backlog and container CPU; prints a table, writes `results/<time>.json`. |
| `run.sh` | One run on the local stack: restarts `jobs` with the settings under test, starts the receiver and the sampler, runs `load.mjs`. |
| `run-remote.sh` | The same on two hosts over SSH: the stack on one, load generator and receiver on the other. |
| `sampler.mjs` | Next to the stack: peak queue backlog and container CPU, read by `load.mjs` over HTTP. |
| `teardown.mjs` | Removes the benchmark app (`run.sh teardown`). |
| `compose.override.yml` | Lets `jobs` post to the receiver on the host and takes the delivery settings from the shell. |

No dependencies beyond Node 22+ (the XMPP client is a few lines on the
built-in `WebSocket`).

## Run

The stack must be up from this checkout (`deploy/compose`, see its README,
"Develop from source"); `run.sh` uses the same `.env` and adds the overlay:

```bash
cd deploy/compose
COMPOSE_PROFILES=caddy \
COMPOSE_FILE=docker-compose.yml:docker-compose.dev.yml:../bench/webhooks/compose.override.yml \
  docker compose up -d --build api jobs xmpp caddy
cd ../..

deploy/bench/webhooks/run.sh                          # concurrency 50, receiver answers at once
CONCURRENCY=8 DELAY_MS=50 deploy/bench/webhooks/run.sh
RATES=800 DURATION=120 deploy/bench/webhooks/run.sh
deploy/bench/webhooks/run.sh teardown                 # remove the benchmark app
```

| Variable | Default | Meaning |
|---|---|---|
| `CONCURRENCY` | 50 | `WEBHOOK_DELIVERY_CONCURRENCY` of `jobs`: deliveries in flight per process |
| `TIMEOUT_MS` | 10000 | `WEBHOOK_TIMEOUT_MS` of `jobs`: one attempt's wait for the receiver |
| `DELAY_MS` | 0 | The receiver's answer delay: stands in for the customer's endpoint |
| `ROOMS` | 100 | Conversations (and XMPP connections) for a fresh setup |
| `RATES` | 100,300,600,800 | Messages a second, one step each |
| `DURATION` | 60 | Seconds of sending per step |
| `DRAIN` | 300 | Seconds a step waits at most for the last webhooks after sending |

The app counts against the install's app limit; `run.sh teardown` removes it.

## Run on two hosts

For figures that hold for a server: the stack on one host, the load
generator and the receiver on another in the same network, driven from your
machine by `run-remote.sh` over SSH. The stack host gets this checkout (with
its submodules) and runs `deploy/compose/dev-setup.sh`, then the same
`docker compose up -d --build` as above; both hosts need Node 22+.

```bash
export STACK=stack-host LOADGEN=load-host STACK_IP=10.0.0.10 LOADGEN_IP=10.0.0.11
deploy/bench/webhooks/run-remote.sh prepare      # copy files, /etc/hosts, sampler, setup
CONCURRENCY=8 DELAY_MS=0 deploy/bench/webhooks/run-remote.sh run
deploy/bench/webhooks/run-remote.sh teardown
```

`run` takes the same variables as `run.sh` (default `RATES` here:
50,100,200,300,400,600,800) and copies the result file into `results/`.
`sampler.mjs` runs on the stack host and reports the peak backlog and
container CPU to `load.mjs`.

## Reading the table

| Column | Meaning |
|---|---|
| `msg/s` | The step's target, and in brackets the rate actually sent |
| `lost` | Sent but no webhook within the drain time |
| `e2e p50 … max` | Client send to webhook received, ms |
| `drain after send` | How long after the last message was sent the last webhook came, ms: the backlog the step left |
| `peak queue` | Most deliveries waiting in `app-webhooks-queue` |
| `peak stream lag` | Most xmpp events written by ejabberd and not yet read by `jobs` |

`results/*.json` also holds `sinceCreatedMs` (from ejabberd's timestamp to
the webhook) and peak CPU per container.

Delivery throughput is about `CONCURRENCY / (receiver time + round trip)`:
with the receiver answering in 50 ms, 8 in flight carry about 160 a second.
Run with a `DELAY_MS` close to the real endpoint's answer time.

## Notes

- Messages of one room are handled in order, one at a time (ejabberd's
  callback worker and the stream consumer both key on the room), so the load
  is spread over `ROOMS` rooms; a single room tops out much lower.
- Everything shares one machine: the load generator, the stack and anything
  else running there. Treat the figures as a floor for a dedicated server.
- The receiver and load generator use the same clock, so `e2e` needs no
  clock sync.
