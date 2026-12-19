# Ethora Core with Docker Compose

This directory runs [Ethora](https://ethora.com) Core on any Docker host with
nothing else installed: an API, a web chat and admin panel, an XMPP server
and file storage, behind Caddy with Let's Encrypt certificates. Copy the
directory to the server, answer two questions, start it.

It is the second way to run Ethora Core, next to the host installer
(`deploy/scripts/install.sh`). Both run the same images from the same
configuration templates; this one needs only Docker.

## Install with one command

On a fresh Linux server (Ubuntu 22.04 / 24.04 or similar) with ports 80 and
443 open, 2 vCPU, 4 GB RAM and 20 GB of disk:

```bash
curl -fsSL https://raw.githubusercontent.com/dappros/ethora-install/main/deploy/compose/get.sh | sudo bash
```

It installs Docker and git when they are missing, fetches this bundle into
`/opt/ethora`, asks four questions (domain, admin email, licence key, AI key;
press Enter for the suggestions) and runs the install below, including the
first-boot wait and the end-to-end check. No domain yet? The suggested
`<server IP>.sslip.io` works at once, with real certificates. Prefer a form
in the browser: `... | sudo bash -s -- --web` serves the setup page on port
8888 with a one-time password. Everything is scriptable:
`... | sudo bash -s -- --domain chat.example.com --admin-email you@example.com --yes`.

## Install

On a server with Docker Engine 24+ and the Compose plugin (2.24+), ports 80
and 443 open, 2 vCPU, 4 GB RAM and 20 GB of disk (30 GB with the Enterprise
modules):

```bash
cd ethora-compose            # this directory, copied to the server
./configure.sh --domain chat.example.com --admin-email you@example.com
docker compose up -d
```

`--domain auto` uses `<this server's public IP with dashes>.sslip.io`; run
`./configure.sh` without flags for questions with suggestions.
`configure.sh` writes `.env`: the hosts derive from your root domain, every
secret is generated, and the admin password is printed once. The first start
pulls the images and takes a few minutes; `docker compose logs -f init` ends
with `done` when the base app and admin account are ready. Then open
`https://app.chat.example.com` and sign in with your e-mail and that password.

Before you start, create five DNS records pointing at the server, all plain
`A` (or `AAAA`) records, no proxy:

| Record | Points to |
|---|---|
| `api.chat.example.com` | your server's IP |
| `app.chat.example.com` | your server's IP |
| `xmpp.chat.example.com` | your server's IP |
| `files.chat.example.com` | your server's IP |
| `secure-files.chat.example.com` | your server's IP |

(`chat.example.com` is your root; every host derives from it. A wildcard
`*.chat.example.com` record covers all five. `secure-files.` serves chat
attachments, gated by chat membership; `SECURE_FILES_DOMAIN=off` in `.env`
drops it and attachments go to the public `files.` bucket.)

**No domain yet?** Use a magic DNS name for a test install: with server IP
`203.0.113.10`, pass `--domain 203-0-113-10.sslip.io`. It resolves
everywhere, gets a real Let's Encrypt certificate, and needs no DNS setup.

No `configure.sh` (a platform that only takes a compose file and variables):
copy `.env.example` to `.env`, or enter its values in the platform, and set
`ROOT_DOMAIN` and `ADMIN_EMAIL`. Secrets left empty are generated on the
first start and kept in the `secrets` volume; the admin password is printed
once by `docker compose logs config`.

### One file instead of this directory

[`single/docker-compose.yml`](single/docker-compose.yml) is the same stack in
one file: nothing else on disk, for "paste a stack" screens (Portainer) and
for anyone copying a compose file from a web page. Save it in an empty
directory next to a two-line `.env`:

```bash
curl -fsSLo docker-compose.yml https://raw.githubusercontent.com/dappros/ethora-install/main/deploy/compose/single/docker-compose.yml
printf 'ROOT_DOMAIN=chat.example.com\nADMIN_EMAIL=you@example.com\n' > .env
docker compose up -d
docker compose logs config | grep 'admin password'
```

Its scripts and templates come from the `ethora-compose-init` image (the
xmpp image of the same release plus this directory's `scripts/`,
`templates/` and `Caddyfile`), which renders the configuration and hands
every other service its start script through the `config` volume. Every
variable of `.env.example` works there too. Caddy always runs in the single
file; behind a proxy of your own, start it with
`docker compose up -d --scale caddy=0`. The file is generated from
`docker-compose.yml` by `single/build.sh`, and the tests fail when it is out
of date.

### One address instead of five hosts

Set `PUBLIC_URL` instead of `ROOT_DOMAIN` (`./configure.sh --public-url ...`)
to put everything on one address, routed by path: the web app at `/`, the
API at `/v1`, `/v2` and `/api-docs`, XMPP at `/ws` and `/bosh`, files at
`/files/`. Chat attachments then go to the
public files bucket (the membership-gated `secure-files.` host needs a host
of its own).

- `PUBLIC_URL=https://chat.example.com`: one DNS record, a Let's Encrypt
  certificate for it.
- `PUBLIC_URL=http://192.168.1.20:8456` with `HTTP_PORT=8456`: a LAN
  install without TLS (NAS, home server). This is how the Umbrel and CasaOS
  apps run (`platforms/`).

The host of `PUBLIC_URL` is also the XMPP domain (an IP address works), and
the web app connects to XMPP and links stored files through `PUBLIC_URL`
itself; only its API calls follow the address the page was opened by. So
open it by the `PUBLIC_URL` address, and make sure that name resolves for
every client.

This directory is also what the cloud images run (the AWS AMI, the Azure,
DigitalOcean and Vultr images, the Akamai StackScript): their first-boot
setup page calls `deploy/cloud/install.sh`, which is `./configure.sh` plus
`docker compose up -d` plus the check below, so everything on this page
applies to them.

## Check it

```bash
docker compose ps                              # every service running or exited (0)
docker compose --profile verify run --rm verify
```

`verify` goes through the public URLs the way a browser does: certificates,
web app, API docs, admin login, licence state, a chat room created and a
message sent over `wss://xmpp.<root>/ws`, a file uploaded and read back from
`files.<root>`. It prints one line per check.

## What runs

| Service | Image | Role |
|---|---|---|
| `caddy` | `caddy` | TLS and routing for the five hosts (ports 80, 443) |
| `frontend` | `dappros/ethora-frontend` | web chat and admin panel (`app.<root>`) |
| `api`, `jobs` | `dappros/ethora-api` | HTTP API (`api.<root>`, Swagger at `/api-docs/`), cron and queue workers |
| `xmpp` | `dappros/ethora-xmpp` | ejabberd with the Ethora modules (`xmpp.<root>`, WebSocket at `/ws`) |
| `minio` | `dappros/minio` | file storage (`files.<root>`) |
| `mongo`, `postgres`, `redis` | stock images | internal only (`postgres`: ejabberd's database, the pgvector image) |
| `mysql` | stock image | this release only: the database of installs from before PostgreSQL, copied into `postgres` on the first start by `postgres-migrate`; exits at once on a new install |
| `config`, `mongo-init`, `postgres-migrate`, `init` | the images above | one-shot steps, run on every `up`, then exit (0) |
| `ai-service`, `docs-parse`, `widget`, `ai-postgres` | `dappros/ethora-ai`, `pgvector`, `caddy` | the `ai` module (profile `ai`; see Enterprise modules) |
| `push`, `push-worker`, `playground`, `mcp`, `uptime`, `uptime-db` | `dappros/ethora-push`, `-playground`, `-mcp`, `-uptime`, `postgres` | the other modules, each behind its profile |
| `livekit`, `coturn` | `livekit/livekit-server`, `coturn/coturn` | the `calls` module (profile `calls`): group calls and peer-to-peer call relay |

`config` renders every service's configuration from `.env` with the same
templates the host installer uses (and generates the secrets `.env` leaves
out), `mongo-init` makes MongoDB a replica set,
and `init` creates the base app and admin account and provisions their XMPP
accounts. All three are idempotent; running them again changes nothing.

Only Caddy publishes ports, plus the `calls` module's media ports when that
module is on (see Enterprise modules). Native XMPP clients on port 5222 are
not exposed; web, mobile and SDK clients use `wss://xmpp.<root>/ws`.

Every Node service runs with a V8 heap ceiling (`NODE_OPTIONS`
`--max-old-space-size`) and a container memory limit (`mem_limit`), the
numbers the host installer uses: `api` 768/1024 MB, `jobs` 384/512,
`ai-service` 384/512, `mcp` 384/512, `docs-parse` 384/512, `push` and
`push-worker` 192/256 each. A healthy service stays below them; a leak or a burst
in one process ends in a restart of that container (`docker compose
ps` shows it, `docker inspect <container>` the OOM flag) instead of the whole
host swapping. To change one, edit the two values in `docker-compose.yml`.

## Update

From the admin panel: **Server settings > System > Status** shows "Update
available" when Docker Hub has a newer build of this release line. With the
updater (on by default), **Update now** downloads it while
everything keeps running, restarts the services at the time you pick (now,
or in 1, 5 or 15 minutes; every signed-in user sees a notice with the
countdown), checks them and offers **Roll back** to the build that ran
before. The API is unavailable for about a minute and chat reconnects by
itself.

From a shell, the same steps:

```bash
sudo ./update.sh                  # the newest build of this release line
sudo ./update.sh --to 2610.80     # a given build
sudo ./update.sh --rollback       # back to the build before the last update
```

`update.sh` pins the build in `.env` (`ETHORA_TAG=2610.80`), updates these
files (`git pull`), re-runs `./configure.sh --yes` (keeps every answer and
secret, refreshes the registry login), pulls, restarts and checks. A failure
before the restart changes nothing that runs. Take a backup first if the
server holds data you care about: database migrations run forward when the
new build starts, and a rollback after one is not guaranteed to work.

Without `ETHORA_TAG` the images follow the release line tag (`2610`), and
`docker compose pull && docker compose up -d` also updates. Moving to a newer
release line is a manual upgrade: take this directory from the newer release
and read its release notes.

### The updater

The `updater` service (profile `updater`, image `dappros/ethora-updater`) is
what the admin panel's buttons talk to (on unless `./configure.sh --no-updater`). It publishes no port: only the API
reaches it, over the compose network, with the shared `UPDATER_SECRET`. It
holds the Docker socket, which is root on this host, and mounts this install
directory; that is what updating from a browser needs. Turn it off with
`./configure.sh --no-updater && docker compose up -d --remove-orphans`; the
admin panel then shows the `update.sh` command instead. Details and the API:
`updater/README.md`.

## Change a setting

Edit `.env` (or re-run `./configure.sh` with the new answer; it keeps every
secret), then:

```bash
docker compose up -d --force-recreate
```

`ADMIN_PASSWORD` only sets the password the admin account starts with;
change it in the admin panel afterwards. `POSTGRES_PASSWORD` and
`MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` are written into the databases on
the first start and must not change after it.

Any variable of the installer's service templates can be added to `.env`
(`templates/backend.env.template`, `templates/frontend.env.template`), for
example `POSTMARK_ENABLED=true` with `POSTMARK_TOKEN=...` for e-mail.

The community pages (licensed, off by default) are at
`https://app.<root>/community/`: `COMMUNITY_ENABLED=true` (or
`./configure.sh --community`) sets the API's default for the server switch,
which a super admin can also flip on the admin panel's Server settings page.
`COMMUNITY_HOSTS` (`--community-hosts forum.example.com,...`) adds custom host
names that show a community at their root; the bundled Caddy gets their
certificates.

## Where the data is

Named Docker volumes (under `/var/lib/docker/volumes/` on a default host):

| Volume | Contents |
|---|---|
| `ethora_mongo` | apps, users, chats, message archive |
| `ethora_postgres` | ejabberd: XMPP accounts, rooms, message history |
| `ethora_mysql` | the same data of an install from before PostgreSQL, kept for a rollback until the next release (`docker volume rm ethora_mysql` after that) |
| `ethora_minio` | uploaded files |
| `ethora_redis` | cache and queues |
| `ethora_caddy-data` | certificates and the ACME account |
| `ethora_secrets` | the secrets `.env` left out, generated on the first start |
| `ethora_ai-postgres` | ai module: the agents' document embeddings |
| `ethora_push-uploads` | push module: uploaded platform keys |
| `ethora_uptime-postgres` | uptime module: check history |
| `ethora_playground-next` | playground module: the built app (regenerated; no backup needed) |
| `.env` (this directory) | your settings and the secrets it carries |

They survive `docker compose down`, image updates and reboots.
`docker compose down -v` deletes them, and with them every chat and file.
The volumes `ethora_config`, `ethora_postgres-initdb`, `ethora_mongo-config` and
`ethora_caddy-config` are regenerated and need no backup; `ethora_secrets`
does, since the databases were initialised with its passwords.

## Backup and restore

Stop the stack for a consistent copy (a minute of downtime):

```bash
mkdir -p backup && cp .env backup/
docker compose stop
for v in mongo postgres minio redis caddy-data secrets; do
  docker run --rm -v ethora_$v:/v:ro -v "$PWD/backup:/b" alpine tar czf /b/$v.tgz -C /v .
done
docker compose start
```

(Add `ai-postgres`, `push-uploads` and `uptime-postgres` to the list with
those modules.)

Restore on a new host: copy this directory with `backup/`, then, before
anything has started there:

```bash
cp backup/.env .env
docker compose create          # pulls the images, creates the empty volumes
for v in mongo postgres minio redis caddy-data secrets; do
  docker run --rm -v ethora_$v:/v -v "$PWD/backup:/b:ro" alpine tar xzf /b/$v.tgz -C /v
done
docker compose up -d
```

Without downtime, dump the two databases instead and copy the files volume:

```bash
docker compose exec -T mongo mongodump --archive --gzip > backup/mongo.archive.gz
docker compose exec -T postgres pg_dump -U ejabberd -d ejabberd -Fc > backup/ejabberd.dump
docker run --rm -v ethora_minio:/v:ro -v "$PWD/backup:/b" alpine tar czf /b/minio.tgz -C /v .
```

## Enterprise modules

The Enterprise modules run from this same bundle as compose profiles. Each
module needs a licence key that carries its feature (the admin panel's
License page, or `--license-key`), and its images come from the private
`dappros` repositories on Docker Hub. With a licence key, `configure.sh`
fetches the licence's registry credential from the licence server, runs
`docker login` and checks that every module image can be pulled; a missing
login shows there, by image, and the script exits with status 3.

```bash
./configure.sh --modules ai --license-key ETHORA1.... --ai-api-key sk-...
docker compose pull                                  # same user as configure.sh
docker compose up -d
```

Docker keeps one login per user: run `configure.sh` and `docker compose`
as the same user (or both with `sudo`). To log in with a Docker Hub account
instead of the licence's credential, pass `--registry-user USER
--registry-token TOKEN` (a personal access token with Read access; a
public-repo-only token cannot pull private images). `--no-registry-check`
skips the login and the check.

`configure.sh --modules` writes the profiles into `COMPOSE_PROFILES`
(`caddy,ai`); without `configure.sh`, set that variable and the module's
values in `.env` by hand (see `.env.example`, "modules").

| Module | Profile | Runs | Host |
|---|---|---|---|
| AI agents | `ai` | `ai-service`, `docs-parse`, `ai-postgres` (pgvector), `ai-init`, `widget-export`, `widget` from `dappros/ethora-ai` | `widget.<root>` (the website chat widget; `/widget/` on one origin) |
| Push notifications | `push` | `push`, `push-worker` from `dappros/ethora-push` | none of its own: the API proxies `/v1/push/*`, mobile apps use `api.<root>/push/` |
| SDK playground | `playground` | `playground` from `dappros/ethora-playground` (builds on its first start, about 1.5 GB of RAM for a few minutes); runs as the app in `PLAYGROUND_APP_ID` / `PLAYGROUND_APP_SECRET` (`.env`) | `playground.<root>` |
| Hosted MCP server | `mcp` | `mcp` from `dappros/ethora-mcp`; the API serves OAuth on `api.<root>` | `mcp.<root>` (`/mcp`) |
| Uptime | `uptime` | `uptime`, `uptime-db` (Postgres) from `dappros/ethora-uptime` | `uptime.<root>`, basic auth (`UPTIME_AUTH_USER`, `UPTIME_AUTH_PASSWORD` in `.env`) |
| Calls | `calls` | `livekit` (group calls), `coturn` (STUN/TURN for peer-to-peer calls); public images, no licence feature | `livekit.<root>` (wss, through Caddy) and `turn.<root>` (3478, not proxied) |

`./configure.sh --modules ai,push,playground,mcp,uptime,calls` takes any
subset. The playground, mcp, uptime and calls modules need the five-host
layout (a host each, covered by a wildcard record); on a one-origin install
only `ai` and `push` run. The playground runs as the app named in `.env`
(`PLAYGROUND_APP_ID`, `PLAYGROUND_APP_SECRET`); it hands that app's tokens to
anonymous visitors, so create a sandbox app for it in the admin panel rather
than using the base app. The module does not start without the two values.
The push service sends with the platform keys uploaded in the
admin panel; `PUSH_PLATFORM_PROJECT_ID` and the `PUSH_GATEWAY_*` values in
`.env.example` cover the other arrangements. The uptime dashboard's
password is generated into `.env`; behind a proxy of your own, protect
`uptime.<root>` with that proxy's basic auth. Each module's checks are part
of `verify`.

The `ai` module turns the Agents section of the admin panel on, serves the
embeddable website chat widget from `widget.<root>` (a sixth DNS record,
covered by a wildcard) and needs an OpenAI-compatible provider: `AI_API_KEY`,
and `AI_API_URL`, `AI_CHAT_MODEL`, `AI_EMBEDDING_MODEL` for another
provider or model. Embeddings live in the bundled Postgres (volume
`ethora_ai-postgres`; back it up with the others); `AI_PG_URL` points
ai-service at a Postgres of your own with the pgvector extension instead.
Long agent replies are continued past `AI_REPLY_MAX_TOKENS` and sent to the
room in parts; `AI_REPLY_MAX_CONTINUATIONS`, `AI_REPLY_DEADLINE_SEC`,
`AI_REPLY_TRUNCATED_NOTE`, `AI_LLM_REQUEST_TIMEOUT_SEC` and
`AI_CONVERSATION_MAX_LAST_REPLY_TOKENS` tune it (`.env.example`; empty = the
ai-service default).
The widget's long-lived script URL carries a version suffix
(`assistant<WIDGET_SCRIPT_VERSION>.js`), fixed at the first start and kept,
so pages that embed it keep working across updates. `docker compose
--profile verify run --rm verify` checks the module too: the widget script
on its public URL, ai-service and docs-parse answering, the licence
feature.

The `calls` module carries real-time calls: 1:1 chats use peer-to-peer
WebRTC, with `coturn` as the STUN/TURN server for clients that cannot reach
each other directly, and group chats use LiveKit. Run
`./configure.sh --modules calls` (or add `calls` to `COMPOSE_PROFILES`); the
LiveKit key pair and the TURN secret are generated into `.env`
(`LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`, `TURN_SECRET`), and the API
receives its side of them: `WEBRTC_HOST=http://livekit:7880`,
`WEBRTC_PUBLIC_URL=wss://livekit.<root>`, `WEBRTC_API_KEY`, `WEBRTC_API_SECRET`,
`CALLS_P2P_ENABLED=true`, `TURN_URLS`, `TURN_STUN_URLS`, `TURN_SECRET` and
`TURN_CREDENTIAL_TTL_SECONDS=86400` (TURN credentials are minted per call by
the API, TURN REST API style; nothing static is handed to clients). The
web app's `VIDEO_CALLS_ENABLED` follows the module (set it in `.env` to
override). Two more DNS records are needed, `livekit.<root>` and
`turn.<root>`, plain `A` records without a proxy (a wildcard covers them).

Unlike the other modules, `calls` publishes ports on the host: coturn and
LiveKit carry media, which Caddy cannot proxy. Open these in the server's
firewall and in any cloud security group:

| Port | Protocol | Service | Used for |
|---|---|---|---|
| 3478 | udp and tcp | `coturn` | STUN and TURN (`turn:` and `stun:` URLs; `turns:` on 5349 is not enabled) |
| 49160-49200 | udp | `coturn` | TURN relay ports (about 20 relayed calls at once) |
| 7881 | tcp | `livekit` | WebRTC over TCP, when UDP is blocked |
| 50000-50100 | udp | `livekit` | WebRTC media |

LiveKit signalling is the only part behind Caddy (`wss://livekit.<root>`,
port 443). Behind NAT (a cloud VM with a private address, a home server) set
`TURN_EXTERNAL_IP` and `LIVEKIT_NODE_IP` in `.env` to the server's public IP;
left empty, coturn looks its address up at start and LiveKit asks a STUN
server. coturn refuses to relay to loopback and private address ranges, so a
TURN allocation cannot be used to reach other services of the host or its
network; the one exception is the container's own address, which two callers
relayed by the same server need to reach each other (coturn maps the public
address back to it). The port ranges are fixed in `docker-compose.yml` and
`templates/coturn.conf.template` / `templates/livekit.yaml.template`; change
them in both places together.

Switching a module off: remove its profile from `COMPOSE_PROFILES` and run
`docker compose up -d --remove-orphans`; its volumes stay until
`docker volume rm`.

The push, SDK playground, MCP and uptime modules follow the same pattern
and are added in later releases; until then the host installer runs them.

## On a platform with its own proxy

Coolify, Dokploy and similar platforms run their own reverse proxy on ports
80 and 443. Leave the bundled one off (`./configure.sh --no-caddy`, or an
empty `COMPOSE_PROFILES`) and route the five hosts to these containers, with
WebSocket upgrades allowed:

| Host | Container and port | Paths |
|---|---|---|
| `api.<root>` | `api:8080` | all (block `/metrics`) |
| `app.<root>` | `frontend:8080` | all but `/community` |
| `app.<root>/community` | `api:8080` | the community pages, path kept, original `Host` header |
| `xmpp.<root>` | `xmpp:5280` | `/ws` and `/bosh` only; never `/api` or `/admin` |
| `files.<root>` | `minio:9000` | all, with the original `Host` header |
| `secure-files.<root>` | `api:8080` | all, with the original `Host` header (the API serves this host itself) |
| `widget.<root>` (ai module) | `widget:8080` | all |
| `api.<root>/push/` (push module) | `push:8098`, with `/push` stripped | mobile apps' push registration |
| `playground.<root>` (playground module) | `playground:3020` | all |
| `livekit.<root>` (calls module) | `livekit:7880` | all, WebSocket upgrades allowed (the media ports and coturn are published on the host, not proxied) |
| `mcp.<root>` (mcp module) | `mcp:3030` | all |
| `uptime.<root>` (uptime module) | `uptime:8099` | all, behind basic auth of your proxy |
| a community's own host (`COMMUNITY_HOSTS`) | `api:8080` | all, path prefixed with `/community`, header `X-Community-Base: /`, original `Host` header |

For Coolify the exact steps (git-based application, and a draft one-click
service template) are in `platforms/coolify/README.md`; for Dokploy
(Compose service from git, and a template in the format of Dokploy's
templates repository) in `platforms/dokploy/README.md`.

## Portainer

Portainer users can add the bundle to their app templates: Settings > App
Templates > URL, paste

    https://raw.githubusercontent.com/dappros/ethora-install/main/deploy/compose/platforms/portainer-template.json

and Ethora Core appears in the templates list with a field for every value
`.env` needs; secret fields left empty are generated on the first start. To
paste a stack instead (Stacks > Add stack > Web editor), paste
[`single/docker-compose.yml`](single/docker-compose.yml) and add
`ROOT_DOMAIN` and `ADMIN_EMAIL` as environment variables. See
[platforms/](platforms/) for the template and other platforms.

## Kubernetes

The Helm chart [`deploy/helm/ethora-core`](../helm/ethora-core/) runs the same
images and renders the same configuration with `ethora-compose-init`:
`helm install ethora oci://docker.io/dappros/ethora-core --set rootDomain=... --set admin.email=...`.

## Cloudron

The Cloudron package [`deploy/cloudron`](../cloudron/) runs the stack as one
Cloudron app: the same payloads, copied out of the release images, under
supervisord, on Cloudron's MongoDB, PostgreSQL and Redis addons, rendered by this
bundle's `render-config.sh` in one-origin mode behind Cloudron's proxy.

## Umbrel and CasaOS

App-store packages for home servers, generated from the single file and run
on one address over the LAN (`PUBLIC_URL`, port 8456):
[platforms/umbrel/](platforms/umbrel/) (umbrelOS, behind its `app_proxy`) and
[platforms/casaos/](platforms/casaos/) (CasaOS and ZimaOS). Each README has
the store's submission steps.

## Develop from source

In a monoserver checkout, `docker-compose.dev.yml` builds every image from the
submodules instead of pulling it, and adds the site crawler to the `ai`
profile. No registry login is needed.

```bash
git submodule update --init --recursive
cd deploy/compose
./dev-setup.sh                 # writes .env with your own secrets; prints the admin password
docker compose up -d --build
```

Sign in at `https://app.ethora.localhost` as `admin@example.test`; the password
is `ADMIN_PASSWORD` in `.env`. The first build takes a while and needs about
10 GB of disk; plan for 16 GB of RAM with every module on.

`.env` is yours and is not committed. Flags of `dev-setup.sh` go to
`configure.sh`, and re-running it keeps the secrets:

```bash
./dev-setup.sh --license-key ETHORA1.... --ai-api-key sk-...
./dev-setup.sh --modules ai,push        # fewer modules
```

- **Ports:** 80 and 443, and with the `calls` module 3478, 7881 and two UDP
  ranges. Stop anything else that holds them first.
- **Certificates:** Caddy issues self-signed ones. Accept the browser warning
  once for each of the `app`, `api` and `xmpp` hosts, or sign-in and chat fail.
- **Licence:** the modules' containers start without a key, but their features
  stay off in the API until a key that carries them is set. AI also needs
  `--ai-api-key`.
- **Playground:** off by default. Create an app for it in the admin panel, add
  `PLAYGROUND_APP_ID` and `PLAYGROUND_APP_SECRET` to `.env`, and re-run
  `dev-setup.sh --modules ai,push,playground,mcp,uptime,calls`.
- **Crawler:** `main.py` is mounted from the checkout, so a change needs only
  `docker compose restart crawler`.

## Common questions

- **Certificate failed.** DNS does not point at this server yet, or port 80
  is blocked. `docker compose logs caddy` names the host; fix it and
  `docker compose restart caddy`.
- **A service keeps restarting.** `docker compose logs <service>`. If `config`
  exited non-zero, `.env` is missing a value; its log lists which.
- **Which admin password?** The one in `.env` (`ADMIN_PASSWORD`), or, when
  it was left empty, the one `docker compose logs config` printed on the
  first start (also in the `secrets` volume). Change it in the admin panel.
- **Can I put it behind Cloudflare?** Start with plain DNS records first;
  proxying can be switched on afterwards for `app.` and `api.`. `xmpp.` must
  stay unproxied.
- **Mobile apps?** The Ethora SDKs for iOS, Android and React connect to
  `api.<root>` and `xmpp.<root>`; see https://ethora.com/docs.

## Licence

Ethora Core, free with per-server limits (5 apps and 500 user accounts; 10
and 5,000 after registering for free on the admin panel's License page).
Installing it accepts the Ethora Core Software License:
https://ethora.com/legal/ethora-core-license/. The MinIO image is an
unmodified copy of MinIO under AGPL-3.0; the other third-party images keep
their own licences.
