# Release notes for operators

What changes for the person running an install when moving between
release lines: new `deploy.yml` keys, new services or ports, host
requirements, data migrations, and anything that needs a decision before
the upgrade. Application features are listed only where they have an
operational side.

Release lines are branches named by year and month. Upgrading is
`update.sh --ref <line>` from the previous line; skipping a line is
supported, read every section in between. New `deploy.yml` keys always
have a default, so an unedited file keeps working; the notes say when the
default is not what you want.

## 2612 (December 2026)

**Default chat model is now `auto`, and Claude is supported.** New key
`ai.anthropic_api_key` (`ANTHROPIC_API_KEY`; `setup.sh --anthropic-key`,
`configure.sh --anthropic-key`). `ai.chat_model` (`AI_CHAT_MODEL`) defaults to
`auto`, which resolves to:
- Claude Sonnet 5.5 when an Anthropic key is set;
- otherwise `gpt-6-luna` when `ai.ai_api_key` is set;
- otherwise Claude Sonnet 5.5 on Bedrock when only Bedrock is configured.

An install that names a model keeps it, except a retired one: gpt-4.1 and
gpt-4o retire at OpenAI on 2027-01-14, and the AI service now reads them as
`auto`. Agents and Apps without a model of their own follow the default, so
adding an Anthropic key moves them to Claude.

Knowledge search still needs `ai.ai_api_key`: Anthropic has no embeddings API.
The chat model can change freely; the indexes depend only on
`ai.embedding_model`.

**Server settings AI values now apply.** Until this line the ai-service
reloaded its `.env` after applying the admin panel's AI settings, so a value
saved there for the AI provider URL, key, chat model or embedding model was
ignored whenever the deploy also wrote that key (it always does). After the
upgrade the saved value wins, as the page says: check Server settings > AI for
values saved earlier that never took effect.

**More AI providers, all optional, all set on Server settings > AI (or as
env of the ai-service):**
- Anthropic: `ANTHROPIC_API_KEY`. App owners can then choose Claude models.
- Amazon Bedrock: `BEDROCK_REGION`, plus a Bedrock API key or an access key
  pair. Without either, the default AWS chain is used (the instance role on
  EC2, the natural choice for an AWS Marketplace install). Claude models for
  chat, `AI_EMBEDDING_MODEL=bedrock:amazon.titan-embed-text-v2:0` for
  embeddings. Changing the embedding model means re-indexing every agent's
  knowledge.
- A second OpenAI-compatible endpoint: `AI_EXTRA_API_URL`, `AI_EXTRA_API_KEY`,
  `AI_EXTRA_LABEL`, `AI_EXTRA_MODELS` (a self-hosted LLM, another vendor).
- Message translation with a model: `AI_TRANSLATE_MODEL` and
  `AI_TRANSLATE_LANGUAGES`. Point mod_translate's `translate_url` at
  `http://<ai-service host>:<port>/translate?secret=<AI_SERVICE_SECRET>&`
  instead of a separate translation server.

App owners choose their App's default chat model in App settings > AI models,
and each agent's model in its settings. They may also connect their own
OpenAI-compatible endpoint: it must be https on a public address unless
`AI_CUSTOM_ENDPOINT_ALLOW_PRIVATE` is on, and the key is stored encrypted under
`SECRET_KEY` (or `APP_AI_KEY_ENCRYPTION_KEY` when set). Premium models and own
endpoints need a paid plan only where billing is on or on the hosted service;
`AI_PLAN_GATING` (`auto`, `on`, `off`) overrides that.

**AI spend limits and alerts.** Usage rows now carry a dollar cost priced from
a built-in table (`AI_MODEL_PRICES` overrides it). Two new daily caps, on
by default:
- `AI_APP_DAILY_COST_CAP_USD`: per App, $2 unless set. The base App is exempt;
  an App's owner may lower it, a super admin may set any value per App.
- `AI_SERVER_DAILY_COST_CAP_USD`: the whole server, $20 unless set. At this cap
  every agent pauses until 00:00 UTC.

`0` turns a cap off. An install whose Apps legitimately spend more than this
should raise the values before upgrading (Server settings > AI).

Alerts for the server cap (50, 80 and 100%) and for an App spending ten times
its usual day go to `AI_ALERT_EMAILS` (the super admins when empty) and to
`AI_ALERT_SLACK_WEBHOOK_URL`. The caps are a backstop to the provider's own
limits, not a replacement for them.

**Knowledge search v2: automatic re-embedding after the upgrade.** The
knowledge base moves from 256- to 1536-dimension vectors, and each chunk now
carries its page title, section path and a one-line summary. Nothing to run:
- On first start the AI service adds three columns and three indexes to the
  `documents` table (the host installer and the compose bundle apply the same
  schema). Index builds run concurrently, so writes continue.
- A background worker then re-embeds every stored chunk with the current
  embedding model, 64 chunks every 2 seconds by default
  (`AI_REINDEX_BATCH`, `AI_REINDEX_INTERVAL_MS`; `AI_REINDEX_ENABLED=off`
  stops it). Search keeps working throughout: chunks not yet re-embedded are
  found through the old vectors. On text-embedding-3-small it costs about $0.02
  per million tokens, roughly $0.50 per 100,000 chunks, charged to each App
  as `embed_reindex`.
- Page summaries and section paths are written when a page is next indexed
  (a scheduled Web Index refresh, a manual reindex, a new upload); until then
  older chunks are searched without them.
- Changing `ai.embedding_model` later re-embeds the same way.

Search also rewrites short follow-up questions and reranks candidates with a
small model (Claude Haiku 5.5 with an Anthropic key, else gpt-6-luna;
`AI_RAG_HELPER_MODEL` overrides). These calls are charged to the App and add
about one second to an agent's reply when its knowledge base is searched;
`AI_RAG_RERANK=off`, `AI_RAG_QUERY_REWRITE=off` and `AI_RAG_CHUNK_CONTEXT=off`
turn the pieces off.

**Knowledge store size and memory.** The 1536-dimension vectors are stored
as 16-bit floats (pgvector `halfvec`): on a 130,000-chunk store about 0.7 GB
of table and 0.35 GB of index. The AI Postgres now runs with `shared_buffers`
a quarter of the host's RAM (256 MB-4 GB) and `effective_cache_size` half,
set by `install.sh` / `update.sh` (override with
`services.ai_service.postgres_shared_buffers` /
`postgres_effective_cache_size`), `maintenance_work_mem` 256 MB and a 512 MB
`/dev/shm`. The compose bundle uses fixed defaults for a 4 GB host
(`AI_PG_SHARED_BUFFERS`, `AI_PG_EFFECTIVE_CACHE_SIZE` in `.env`). The update
recreates the AI Postgres container once for these settings. The old
256-dimension vectors are kept so a rollback still works; once the release has
settled, `node dist/tools/dropLegacyVectors.js --apply` in the ai-service
directory drops them (about 0.1 GB of index per 130,000 chunks), then restart
the ai-service.

**Crawler CPU.** The crawler container is capped at one CPU core
(`CRAWLER_CPUS`, default 1.0): its headless browser is the heaviest part of a
crawl and could take every core of a small host. Raise it on a larger host.
The container now runs with `init: true`, which reaps the browser processes
each crawl used to leave behind as defunct entries.

**Host memory: sizes, swappiness, crawler cap.** The documented host sizes
are now per edition: Core 4 GB of RAM (8 GB recommended), Enterprise
modules 8 GB (16 GB recommended with moderation and the crawler on); a 4 GB
host runs the Enterprise modules for an evaluation only, with the swap file
carrying the rest. Every install and update now writes `vm.swappiness = 10`
to `/etc/sysctl.d/99-ethora-swappiness.conf` and applies it: with the kernel
default of 60 the hosts paged 3.5 to 4 GB out while RAM was still free, and
one froze swap-thrashing under load. `ETHORA_SWAPPINESS=<0-200>` (in
`deploy/.deploy.env`, or the environment of the script) picks another value,
`keep` leaves the host's setting alone. The crawler container is capped at
1 GB of memory next to its one core (`CRAWLER_MEM_LIMIT`, default `1g`; one
crawl reached 1030 MB on a 4 GB host): a crawl that needs more fails on its
own, with the browser process ended by the kernel, and the service keeps
running; raise it on a larger host. `databases.mongo.cache_gb` in `deploy.yml`
caps the MongoDB cache, whose default of half the host RAM minus 1 GB left
nothing for the rest on an 8 GB host; the AI Postgres sizing is described
above.

**Backend updates no longer build into the live `dist`.** `update.sh`
compiles the backend in a copy of its package and renames the finished
`dist` into place (uploads move over, the previous build stays as
`services/api/.ethora_deploy/dist.prev`), so the running backend is never
served from a half-written directory and a failed build changes nothing;
until this line the build emptied `dist` first and compiled into it for
minutes while pm2 served from it. The backend's `.env` left the build stamp:
an update that only changes configuration restarts the services without
recompiling. Before the build the script compares available RAM plus free
swap with the build heap (2 GB): below the heap it stops with the numbers
before anything is built (`ETHORA_SKIP_MEMORY_CHECK=true` builds anyway),
within 512 MB of it it warns.

**Crawling without a browser where possible.** The crawler fetches a site's
first page both as plain HTML and in the headless browser. When the plain HTML
carries the same text and links, the site is crawled over plain HTTP and only
pages that come back thin are re-rendered in the browser; sites that draw
their pages in JavaScript keep using the browser. The choice is remembered per
site for a week, so scheduled refreshes skip the check. Measured on a 2-vCPU
host, a 100-page crawl of a server-rendered site took 3 minutes instead of 10,
at 22% average CPU instead of 90% (load 0.95 instead of 3.0).
`CRAWL_FETCH_MODE=browser` in the crawler env restores the old behaviour;
`CRAWL_HTTP_MIN_WORDS`, `CRAWL_HTTP_MATCH` and `CRAWL_MODE_CACHE_HOURS` tune
the decision (see `deploy/templates/crawler.env.template`).

**Sitemap refreshes and robots.txt.** Scheduled Web Index refreshes within
`SITE_FULL_CRAWL_DAYS` (Server settings, default 7; 0 = off) of a site's last
full crawl read the site's sitemap and fetch only pages changed since then.
Sites without a usable sitemap (none, or one listing under half the pages the
last full crawl found), "Refresh now" and the first refresh after the window
still crawl in full, which is what removes deleted pages. Measured on QA: a
scheduled refresh of a 776-page sitemap fetched 13 pages in 31 s instead of a
100-page crawl in about 3 minutes. The crawler now also respects robots.txt
(`CRAWL_RESPECT_ROBOTS=true` in the crawler env; set `false` only to crawl
your own site that blocks crawlers); a start address robots.txt disallows ends
the crawl with an explanatory error.

**Agent quality: unanswered questions and answer checks.** Two new tabs in
Agent settings, for the agent's owner. *Unanswered* lists questions visitors
asked that the agent's knowledge did not answer, grouped by meaning, with
email addresses and phone or card numbers removed (kept 90 days); on the Free
plan, where plans are enforced, it shows the three most asked with an upgrade
prompt for the rest. *Answer
checks* holds test questions with the expected answer; each run asks the agent
every question and a grader model marks each reply pass, partial or fail. Runs
are on demand (5 a day per agent) and nightly after `AI_ANSWER_CHECK_HOUR`
(UTC, default 3) for Apps on a paid plan where plans are enforced, and for
every App on a server that does not enforce plans. Runs count toward the App's
AI cap. Knowledge search also writes extra search queries when the question
alone does not find the answer (`AI_RAG_MULTI_QUERY=auto`). The ai-service
creates the new tables (`knowledge_gaps`, `answer_checks`,
`answer_check_runs`) at start; `deploy/sql/ai-postgres-schema.sql` carries
them too. Settings: `deploy/templates/ai-service.env.template`.

**Community and knowledge gaps.** Where an App's community is on, its
agents' knowledge gaps (Agent settings, the tab formerly called Unanswered)
can be sent to the community as open questions; when an answered topic goes
into the answering agent's knowledge, the linked and nearest open gaps are
searched again and closed by the community. Harvested candidates are checked
against the agent's knowledge, and the review queue puts those that answer a
gap first and those the agent already knows last. Answered topics are offered
as answer checks. Nothing changes for Apps without a community; the
ai-service adds two columns to `knowledge_gaps` at start (also in
`deploy/sql/ai-postgres-schema.sql`).

**Community on an App's own website.** An App can put its community on a
subdomain of its own or on a path of its site (`example.com/community`,
behind the site's proxy with `X-Community-App` and `X-Community-Base`); the
steps and proxy snippets are in
[COMMUNITY_ON_YOUR_SITE.md](COMMUNITY_ON_YOUR_SITE.md), and the admin panel
shows them filled in. With a public address set, the pages are listed by
search engines only there: served at any other address (the web host's
`/community/` among them) they say `noindex, follow`. A proxy in front of the
API must keep `X-Forwarded-Host` for this; the nginx configs this repo
writes pass it on. Caddy (the compose bundle) replaces it on requests from
clients it does not trust: on a compose install, list the site proxy's
addresses in Caddy's `trusted_proxies`, or use a subdomain of its own. New in the App's Community settings: links to the App's
website, a Google tag and a Microsoft Clarity ID (the pages' CSP names their
hosts only when set), and "Check my address", which fetches the public
address from the API host (outbound HTTPS from the API, 8 second timeout, no
private addresses). Nothing to configure on the server.

**Paid plans first (where plans are enforced).** On a server that sells plans
(or the hosted service), Apps on a paid plan get a larger daily indexing
allowance (`AI_PAID_DAILY_INDEXING_TOKEN_CAP`, 20M tokens; the default for
others stays `AI_APP_DAILY_INDEXING_TOKEN_CAP`, 1M), a higher page ceiling
per crawl (500 instead of 100, `CRAWL_PRIORITY_MAX_PAGES`), and first place
in the crawler queue, the refresh scheduler, the embedding retry and the AI
service's indexing slots (`AI_INDEX_CONCURRENCY`, 2 at a time).
`SITE_REFRESH_FREE_HOURS` (Server settings, e.g. `1-6` UTC) limits other Apps'
scheduled refreshes to those hours. Installs that do not enforce plans treat
every App the same, as before.

**Translation with the platform's models.** The AI service now serves the
translation API that ejabberd's `mod_translate` calls. To translate with
your configured models instead of a separate translation server, set
`services.ejabberd.translate_url` in `deploy.yml` to
`http://<AI service host>:<port>/translate?secret=<AI_SERVICE_SECRET>&`, and
list the target languages in `AI_TRANSLATE_LANGUAGES` (Server settings > AI).
`AI_TRANSLATE_MODEL` defaults to `auto`, the same small model as above. Each
App can turn translation off or choose its own model in App settings > AI
models, and the spend is charged to the App. `mod_translate` now sends the
room with each request (`room=`); other translation services ignore it.

## 2610 (development line, September 2026)

**Community: public forum pages built from chats, with an AI assistant;
licensed, off by default.** The API serves the pages under `/community/` on
the web app's host (and on hosted app hosts); every deploy form now routes
that path to the API (nginx, the bundle's Caddy, the Helm ingress, the
Coolify and Dokploy domains). Three switches must be on: `community.enabled`
in `deploy.yml` (`COMMUNITY_ENABLED` in the bundle's `.env`, `--community` in
`configure.sh`, `community.enabled` in Helm), which is only the API's default
for a server setting a super admin can also flip on the admin panel's Server
settings page; a licence key with the `community` feature; and the App's own
Community settings. `community.hosts` (`COMMUNITY_HOSTS`,
`--community-hosts`) lists custom host names that show a community at their
root, e.g. `forum.example.com`: point their DNS at the server and assign each
name to its community in the admin panel. A host install requests a
certificate for each and writes an nginx server block per name; a name
without a certificate is left out with a warning and does not fail the
update. The bundle's Caddy gets the certificates itself (not on a plain-HTTP
one-origin install). Helm and Cloudron do not route custom hosts.
`backend.env` gains `COMMUNITY_ENABLED` and `COMMUNITY_CLIENT_URL` (where the
API fetches the pages' chat bundle: the web host's `/community-client` on a
host install, the frontend service in the bundle); `.deploy.env` gains
`COMMUNITY_ENABLED`, `COMMUNITY_HOSTS` and `COMMUNITY_CLIENT_URL`. Nothing to
do when the module is not wanted.

**ejabberd's database moves from MySQL to PostgreSQL.** The chat server's data
(accounts, rosters, rooms, message archive) now lives in a PostgreSQL 16 server:
the `postgres` service, the pgvector image the AI module already runs, so a
later release can put both on one server. MySQL is no longer part of a new
install. An existing install is converted once, by the update itself:
`update.sh` starts the new PostgreSQL next to the old MySQL, stops ejabberd,
copies every table (row counts compared, the result recorded in PostgreSQL)
and starts ejabberd on PostgreSQL. The chat server is down for the copy only,
seconds to a few minutes depending on the size of the message archive
(`deploy/compose/scripts/migrate-ejabberd-mysql-to-postgres.sh --help`
describes it; `--dry-run` shows the plan). In `deploy.yml`,
`databases.postgres` (`port`, default 5432 on loopback, and `password`,
generated) replaces `databases.mysql`; the old key is read for the copy and may
be removed afterwards. `deploy/.deploy.env` gains `POSTGRES_PASSWORD`,
`POSTGRES_PORT` and `POSTGRES_DATA_DIR` (default `<DATA_DIR>/postgres`); the
`MYSQL_*` lines stay as they are. Backups: `export-stateful-snapshots.sh` now
writes `ejabberd.dump` (`pg_dump -Fc`) instead of `ejabberd_db.sql`, restored
with `pg_restore` (runbooks updated). Rollback: the MySQL data is only read, so
checking out the previous release and running `update.sh` runs on it
untouched; after a rollback that ran on MySQL for a while, the next update
copies again only when told to (`--force`, see the script's header). Once the
release has soaked, the MySQL data directory (`MYSQL_DATA_DIR`) can be
deleted; the next release removes the `mysql` service, which this one keeps
under the compose profile `mysql-migration` for the copy only. Compose bundle,
marketplace images, Umbrel, CasaOS, Coolify, Dokploy, Portainer: the same copy
runs inside the stack (`postgres-migrate`, a one-shot that `docker compose up`
runs before ejabberd); MySQL keeps running next to PostgreSQL for this release
so a rollback still finds it, and `docker volume rm <project>_mysql` frees
the space after the next release. Helm: see the chart's README, Upgrading from
MySQL. Cloudron: the `postgresql` addon is added and the MySQL addon's data
copied on the first start; the MySQL addon goes with the next package version.

**Every Node service runs with a heap cap and a memory restart limit.** The
processes the installer starts with pm2 now get a V8 heap ceiling
(`--max-old-space-size`) and a pm2 restart limit (`--max-memory-restart`):
backend 768/1024 MB, backend-jobs 384/512, backend-bc-worker 256/384,
ai-service 384/512, mcp 384/512, docs-parse 384/512, push and push-worker
192/256 each (heap/restart). The restart limits sit above the highest
value each service reached in a week of measurements on QA and production, so
a healthy service does not meet them; a leak or a burst in one process now
ends in a restart of that process
(`pm2 list` shows the restart count, `~/.pm2/pm2.log` names the limit)
instead of the whole host swapping until it freezes. Image mode and the
compose bundle set the same numbers as `NODE_OPTIONS` and `mem_limit`. To
change one on a host install, add `export ETHORA_<SERVICE>_HEAP_MB=...` and
`export ETHORA_<SERVICE>_RESTART_MB=...` to `deploy/.deploy.env` (the
service name in upper case with `_` for `-`, for example
`ETHORA_BACKEND_JOBS_HEAP_MB=512`) and run `update.sh`; updates keep lines
they did not write. In the compose forms edit the two values in
`docker-compose.yml`. Applied on the next update. The mcp number assumes the
session cap `ETHORA_MCP_MAX_SESSIONS` (64, in the env template) is in place.

**Moderation runs only the image classifiers the image level needs.** The
API now tells the moderation service which image models to run for each
upload, from the effective image level (install `TS_IMAGE_LEVEL` and the
App's own level): `custom` (the default) and `off` run NudeNet only,
`relaxed` adds Falconsai, `standard` and `strict` add AdamCodd. On a default
install an image check takes about 40 ms instead of about 355 ms (the same
per video frame), and with `lazy_image_models` (see further down) Falconsai
and AdamCodd never load unless an App's level needs them. Decisions do not change. The
Falconsai and AdamCodd scores in the moderation and evidence views show
"not run" where the level does not use them. No `deploy.yml` change; update
the API and the moderation container together (either one alone keeps
running every model, as before).

**Messages can be translated only when someone reads them
(`services.ejabberd.translate_mode: on_demand`).** In sync and async modes
`mod_translate` translates every room message into every language of the
translation service, whether anyone reads it in that language or not. In
`on_demand` mode a message is delivered untranslated; when a client whose
reader's language differs from the message's opens it, the client asks the
room for that one language, the translation service translates into it alone,
and the result is stored with the message in the archive, so the next reader
in that language gets it without a new translation. The cost follows what is
read in another language instead of everything sent. Only clients that ask
show translations: the web chat component from this release does; older web
builds, the React Native SDK and the AI widget show the original text in this
mode, so switch an install only when its readers use updated clients. Pushes
carry the original text, as in async mode. The mode needs the matching
ejabberd image and translate service (`target=`); `setup-ejabberd-config.sh`
leaves the config alone when the ejabberd source lacks the mode.

The translate service also refuses a text longer than
`services.translate.max_text_length` characters (default 2000, `0` = no cap)
and the message is delivered untranslated, in every mode.

**Moderation loads its whole-image classifiers on demand
(`services.moderation.lazy_image_models`).** Falconsai and AdamCodd used to
load at startup and stay in memory. They now load on the first image and
unload after 10 minutes without one, which frees about 180 MB while no images
arrive (idle service about 320 MB instead of 500 MB). The first image after a
quiet spell takes about 0.1 s longer per model. NudeNet and the text model
stay loaded. To keep the old behaviour set `lazy_image_models: ""`; to make
only one lazy, name it (`"adamcodd"`). Applied on the next install or update,
which restarts the moderation container.

**pm2 logs are rotated.** Host installs never rotated `~/.pm2/logs`; prod
reached a 1.08 GB API log, a 0.74 GB ai-service log and a stale 7.5 GB
error log (2026-11-21). `setup-node-services.sh` now writes
`/etc/logrotate.d/ethora-pm2` on every install and update: rotated daily or
as soon as a file passes 200 MB, 14 rotations kept compressed, the live file
truncated in place so pm2 and the log shipper keep their open handles.
Nothing to configure; the file is overwritten on each update, so local edits
belong in a separate logrotate entry. Existing oversized logs are rotated at
the next daily run (or at once with `sudo logrotate -f /etc/logrotate.d/ethora-pm2`).

**Message translation can run on the install itself (`services.translate`).**
The translation server that ejabberd's `mod_translate` calls used to be a
separate deployment, reached through `services.ejabberd.translate_url`. It is
now part of the platform (`ethora-backend/services/translate`) and runs as the
optional `translate` container, about 100 MB of RAM, published on 127.0.0.1
only since the endpoint has no auth. To turn it on:

```yaml
services:
  translate:
    enabled: true
    api_key: ""        # empty = ai.ai_api_key
    base_url: ""       # OpenAI-compatible, incl. /v1; empty = ai.ai_api_url
    model: gpt-4o-mini

translate:
  languages: "en-CA,fr-CA,es-US"   # what clients are offered, and what the service translates into
```

then run `update.sh`. With `services.ejabberd.translate_url` left empty,
ejabberd is pointed at the container (`http://translate:3000/translate?`); a
URL set there still wins, so installs that use an external translation server
keep it. Switching the service off removes the container and drops the derived
URL. `validate.sh` warns when the service is on and `translate.languages` is
empty (clients would hide the chat language picker).

**Document uploads: one limit, stated everywhere.** Documents uploaded to an
Agent's knowledge (`POST /v2/apps/:appId/sources/docs`) used to run into
three different ceilings: nginx's request limit on the API host (50M), the
API's own 50 MB per file and the parser's 25 MB per file, and a file over any
of them, or a damaged PDF, came back as a bare 413 or a 500 "docs parse
failed". Now the per-file limit is one Server setting in the admin panel
(Uploads > `DOCS_UPLOAD_MAX_FILE_SIZE_MB`, 25 MB unless changed), the API
publishes it together with the host's request limit, and the admin panel can
refuse a file before sending it. `services.backend.client_max_body_size`
(50M unless changed) stays the ceiling of one whole upload and is now also
rendered into the API's env as `API_MAX_REQUEST_BODY_SIZE`; keep the per-file
setting below it. nginx answers a request over that limit with a JSON 413
(`REQUEST_TOO_LARGE`, with CORS headers) instead of its HTML page. A document
that cannot be read (damaged, a scan without a text layer, an unsupported
type) no longer fails the other files of the same upload: they are stored
and the response is a 422 naming the file and the reason. The parser's own
ceiling is `DOCS_PARSE_MAX_FILE_SIZE_MB` in its env (50 MB unless set); it
only matters when the setting is raised above it.

**update.sh: the chat server's config is checked before the chat server is
touched.** On a host-mode update the ejabberd config the chat server runs on
(`ejabberd-docker/docker/ejabberd-prod.yml`) used to be overwritten by the
source sync with the repository default and rendered back afterwards; when
that render failed, `update.sh` carried on (`|| true`) and recreated the chat
server on the default, which cannot log in to MySQL (prod, 2026-11-20, 38
minutes). Now the live file is left out of the sync, the render works on a
copy of the source's default and renames it over the live file only when the
result carries the install's MySQL password and XMPP domain, `update.sh`
checks the live file once more and stops before `docker compose up` when it
is not the install's, and a failed render stops the update instead of being
ignored. `.deploy.env` is checked right after it is rewritten (a value with
line breaks, such as a private key pasted as a YAML block, made it unloadable
on that day); the writers refuse such values. Every `update.sh` run is also
written to `deploy/.deploy-state/logs/update-<utc time>.log` (last 30 kept).
Image-mode installs: `xmpp-from-image.sh` no longer extracts the image's
config over the rendered one; the image's copy is the render's template.

**nginx HTTP/2 security fixes (CVE-2026-123007, CVE-2026-123633).** Both
allow remote code execution over HTTP/2, which every TLS host of a host-mode
install serves. On Ubuntu 24.04 the fix is nginx `1.24.0-2ubuntu7.20` or
later (`dpkg -l nginx`); unattended-upgrades installs it, but the running
nginx only picks it up after a restart. `update.sh` now upgrades the host
nginx packages and restarts nginx when its running binary is stale
(`ETHORA_NGINX_UPGRADE=false` skips that). To check by hand:
`sudo apt-get install --only-upgrade nginx nginx-common`, then
`sudo readlink /proc/$(cat /run/nginx.pid)/exe`; if it ends in `(deleted)`,
`sudo systemctl restart nginx`. The `dappros/ethora-frontend` image moves from
nginx 1.27 (no longer built upstream) to 1.30; it serves plain HTTP/1.1
behind the proxy, so it was not exposed. Compose, Helm and Cloudron installs
use Caddy or the platform's ingress in front, not this nginx. If you run your
own nginx or ingress in front of Ethora, upgrade it to 1.30.7 / 1.31.9 or a
distribution build carrying the fix.

**Paid plans through Stripe (hosted service only).** With
`features.stripe: true` the admin Billing page sells plans per App through
Stripe Checkout and links to the Stripe Customer Portal. Two new keys under
`integrations.stripe`: `webhook_secret` (signing secret of the endpoint
`https://<api>/v1/stripe/webhook`, events `checkout.session.completed`,
`customer.subscription.*`, `invoice.paid`, `invoice.payment_failed`) and
`return_url` (default `https://<web domain>`). Prices are read from Stripe by
lookup key: `ethora_ai_assistant_monthly`, `ethora_ai_assistant_annual`,
`ethora_small_business_monthly`, `ethora_small_business_annual`. A plan with no
price is not offered. Self-hosted installs keep `features.stripe: false` and
see no change. The webhook signing secret is no longer built into the API.

**Update and restart from the admin panel (compose bundle).** Server
settings > System > Status gets **Update now** (download first, restart at a
chosen time, check, **Roll back**) and **Restart services** with a time
(now, in 1, 5 or 15 minutes). Every signed-in user of the web app sees a
notice with the countdown (public `GET /v2/server-notice`). Updates go
through the new `updater` service (profile `updater`, image
`dappros/ethora-updater`, holds the Docker socket, no published port), on by
default for new installs and for existing ones on their next
`./configure.sh` run (`--no-updater` keeps it off); `./update.sh` does the
same from a shell on any compose install. Images are now pinned by `ETHORA_TAG` in `.env`
(`update.sh` sets it; empty = the release line tag as before), and
`configure.sh` empties `ETHORA_*_IMAGE` settings that only repeat the stock
image. Caddy now reloads its configuration when `docker compose up -d`
re-renders it (it kept the old one until a restart). Host installs keep
`deploy/scripts/update.sh`.

**Retry codes during a restart or update.** While the API restarts (from the
admin panel's Server settings, `docker compose up -d` or `update.sh`) it
answers new requests with `503` and `{"code":"SERVER_RESTARTING"}`, and while
it is down the proxy (Caddy in the compose bundle, nginx on host installs)
answers `503` with `{"code":"SERVER_UNAVAILABLE"}` instead of a bare 502 page.
Both carry `Retry-After`. The admin panel and the MCP server retry reads by
themselves; backend integrations should retry idempotent requests after
`Retry-After` and treat writes as not applied.

**Agents no longer invent prices, policies or links, on by default.** An
agent now takes facts about the business it serves (prices, fees and
minimum amounts, delivery terms, policies such as returns or account
deletion, company and product names, contact details, health information,
links) only from its instructions and its knowledge. When the answer is not
there it says so, in the visitor's language, instead of guessing; before,
an agent whose knowledge search found nothing answered from the model's
general knowledge. Links that are not in its instructions, its knowledge
excerpts or the conversation are removed from replies, and the AI service
logs each one (`[grounding] removed links`), which shows pages missing from
the agent's knowledge. This applies to every agent, existing ones included,
in rooms, the AI widget, heartbeat messages and the agent reply API. Nothing
to do on update. Agents that should talk from general knowledge (a
character in a group chat, a post writer) can be switched back on the
agent's Instructions tab ("Answer business facts only from instructions and
knowledge") or with `grounding: "off"` in `PUT /v2/agents/:idOrAddress`.

**Product catalogue for store agents.** An agent can hold a store's products
as records (name, model, price, stock, link, category, specs), imported with
`POST /v2/agents/:idOrAddress/products` (JSON, up to 5,000 items per
request; `GET .../products/status` shows what each import did and which rows
it rejected). An agent with products gets a `search_products` tool and
quotes prices, stock and links from it instead of from crawled page text;
links it returns pass the grounding filter. Agents without products see no
change. Nothing to do on update: the `products` and `product_catalogs`
collections and their indexes are created by the API on start, and the AI
service reads them over its existing backend Mongo connection
(`BACKEND_MONGO_URL`, which the deploy sets); without that connection the
tool is never offered. Products are deleted with their agent and with the
App they were imported under. Two optional environment variables, not in
`deploy.yml`: `PRODUCTS_MAX_PER_AGENT` on the API (default 50,000 products
per agent) and `AI_PRODUCT_CANDIDATES` on the AI service (products read per
search before ranking, default 300). The shared platform agent takes no
catalogue; a tenant imports into its App's own agent.

**WooCommerce stores as product feeds.** An agent's catalogue can be filled
from a WooCommerce store and kept current:
`POST /v2/agents/:idOrAddress/product-feeds` with the store address and a
WooCommerce REST API key with Read access. The key is checked against the
store before it is saved, stored encrypted and never returned. The first
import starts right away; after that backend-jobs refreshes each feed every
`refreshHours` (default 24), and products the store no longer publishes are
marked removed. Between refreshes backend-jobs applies the store's changes
every `incrementalMinutes` (default 15, `0` turns it off, per feed in the
admin panel): it asks the store only for the products saved since its last
look (`modified_after`, WooCommerce 5.8 or later), so prices and stock,
variations included, stay current within minutes at a few requests per
look. Products deleted outright, and edits written around WooCommerce
(direct database writes by some sync plugins), wait for the next full
refresh. backend-jobs must run for the scheduled refreshes; "Refresh
now" (`POST .../product-feeds/:feedId/run`) runs in the API. Nothing to do
on update; feeds that already exist start the changes runs after their
next full refresh. Optional environment variables, not in `deploy.yml`:
`PRODUCT_FEEDS_ENCRYPTION_KEY` on the API and backend-jobs (key for stored
store keys; default derived from `SECRET_KEY`, so set it before the first
feed if you want a separate one, and keep it: changing it later makes the
stored keys unreadable and the feeds fail until their keys are entered
again), `PRODUCT_FEEDS_CRON` (how often backend-jobs looks for due feeds,
default every 5 minutes), `PRODUCT_FEEDS_MAX_PER_TICK` (full refreshes per
look, default 5) and `PRODUCT_FEEDS_MAX_INCREMENTAL_PER_TICK` (changes runs
per look, default 20) on backend-jobs. The API and backend-jobs need outbound https to
the stores. Store addresses that resolve to a private network address are
refused, and plain http is not allowed; `PRODUCT_FEEDS_ALLOW_PRIVATE=true`
on the API and backend-jobs lifts both, for stores on your internal network.

**Daily AI spend caps per App, on by default.** Every App now has two daily
caps, counted per UTC day. Conversations: 2,000,000 tokens (agent replies,
reply checks, heartbeat messages, flow answers, the agent reply API and
knowledge-search embeddings). Indexing: 1,000,000 embedding tokens, about
4 MB of text (Web Index pages and uploaded documents). At 80% of the
conversation cap the App's owner is emailed. At the cap the App's agents
stop answering until 00:00 UTC or until the cap is raised; the agent reply
API answers 429 `AI_BUDGET_EXCEEDED`, and scripted flow steps that need no
model keep working. A person writing to a paused App's agent gets one line
per room per day, "Sorry, I can't reply right now. Please try again later."
(the AI service variable `AI_BUDGET_PAUSED_MESSAGE` changes it; it does not
mention the cap). The agents of an App that is archived or deleted now stay
quiet; before, they kept answering in its rooms. Pages and documents past the indexing cap are stored
and indexed on a later day; the admin panel marks them "Waiting to be
indexed". The base App is not capped unless it is given caps of its own.
Decide before the update whether the defaults suit your installs: an App
that used more than this in a day before the update will pause or index
more slowly after it. Change the defaults on the admin panel's Server
settings page (`AI_APP_DAILY_TOKEN_CAP` under Agents,
`AI_APP_DAILY_INDEXING_TOKEN_CAP` under Web Index refresh; 0 turns a cap
off). Owners change their own App's caps on the App's Statistics page, AI
tokens tab, and integrations with `PATCH /v2/apps/:appId/ai-budget` using
the App's server token. The owner emails go out only when email (Postmark)
is configured. backend-jobs must run: its embed retry indexes what was held
back, about 100 pages every 10 minutes across all Apps, and now also
re-sends uploaded documents whose embedding failed (before, such a document
stayed unsearchable).

**Smaller prompts per agent reply.** The AI service sends less with each
model call. Knowledge excerpts: at most 8 instead of 15, at most 3 from one
page, and about 3,000 tokens in all; text that neighbouring chunks of a page
repeat is sent once. Room history: the newest messages that fit in about
4,000 tokens, with one message cut at about 1,500. On a knowledge-heavy
agent this was about 40% fewer tokens per reply in testing. Nothing to do
on update. If an agent's answers lose detail, these are AI service
environment variables: `AI_RAG_MAX_DOCS`, `AI_RAG_MAX_PER_SOURCE`,
`AI_RAG_KEYWORD_DOCS`, `AI_RAG_MAX_CONTEXT_TOKENS`,
`AI_CONVERSATION_MAX_HISTORY_TOKENS`, `AI_CONVERSATION_MAX_MESSAGE_TOKENS`.

**The rendered `.env` wins over inherited environment (host installs).** The
API, the AI service, the push service and the MCP server now take the values
in their rendered `.env` over variables the process inherited from the shell
PM2 was started in. Before, PM2 kept the deploy shell's variables from the
first `pm2 start`, so a value you changed in a rendered `.env` afterwards (a
rotated secret, a hand edit while debugging) did not reach the running
service after `pm2 restart --update-env` unless the same variable was also
exported in that shell. Nothing to do on update; if you relied
on exporting a variable to override a rendered `.env` value, put it in
`deploy.yml` instead. Containers carry no `.env`, so image and compose
installs are unaffected. The MCP server applies this only when its `.env`
carries `ETHORA_MCP_DOTENV_OVERRIDE=true`, which the deploy writes.

**Centrifugo is gone.** The admin panel's live updates (app statistics, site
crawl progress) now arrive as XMPP events on the web app's existing chat
connection, so the Centrifugo container, its config and the
`/connection/websocket` route are removed from every deploy form: host
installer, compose bundle, Helm chart, Cloudron and the platform templates.
`update.sh` removes the old `centrifugo` container once; host port 8001 is
free afterwards. `services.centrifugo` in `deploy.yml` and the
`CENTRIFUGO_*` values in `.deploy.env` or the compose `.env` are ignored and
can be deleted. Login, refresh and `/users/me` responses no longer carry
`wsToken`; a client of your own that read it can drop it. Backend and web app
must be on this line together, an older web app loses live counters (pages
still show correct numbers after a reload). On a compose install, run
`docker compose restart caddy` after the update: `up -d` does not restart
Caddy when only its rendered Caddyfile changed, and until then the old
route answers 502.

**ejabberd events go through Redis.** Membership, message archive, "last
message" and edit / delete / history-read audit events no longer reach the API
as one HTTP request per stanza from inside the chat room: ejabberd appends them
to the Redis stream `ethora:xmpp:events` and backend-jobs consumes it, so a
slow or restarting API no longer slows chat, and events published while the
API is down are handled once it is back. Every deploy form now renders
`redis_server` / `redis_port` into `ejabberd.yml` (host installer:
`redis-server:6379`, override with `EJABBERD_REDIS_HOST` /
`EJABBERD_REDIS_PORT`; compose, Helm and Cloudron: the Redis the API uses).
backend-jobs must run: it is the only consumer. Without `redis_server`, or
while Redis is unreachable, ejabberd sends the same events to the existing
`/v1/chats/*` callbacks as before, so the URLs and `security.xmpp_secret`
stay. The stream is capped at about 100,000 entries.

**App webhooks.** App admins can add webhooks in the admin panel (app
settings, Webhooks) for chat and account events: new, edited and deleted
messages, accounts created, signed in, signed out, deleted, and users coming
online and going offline. Deliveries run in backend-jobs with retries for
about an hour. Webhooks to private network addresses are refused unless the
API and jobs get `WEBHOOK_ALLOW_PRIVATE=1` in their environment; set it only
where everyone who manages an app is trusted with the internal network. The
online / offline events come from a new ejabberd module, `mod_track_presence`,
rendered like the other tracking modules; on a host install its callback URL
is derived from the API domain, override with
`services.ejabberd.track_presence_url`.

**XMPP app isolation.** `mod_ethora` now refuses any stanza that crosses from
one app to another: messages of every type, presence and iq, to users and to
rooms (so also MucSub and room history), plus anything a room or
`/api/send_stanza` would deliver across apps. Anonymous sessions reach no JID
but their own. `ejabberd-prod.yml` ships with `isolation_mode: log`, which only
reports: watch the ejabberd log for `cross-app stanza`, then set
`mod_ethora: isolation_mode: enforce`. The module default, used by the local
config, is `enforce`. Also dropped for the same reason: the MQTT listener on
port 1883 with `mod_mqtt`, and `jabber:iq:search` (`mod_vcard: search: false`);
standalone pubsub (`pubsub.<host>`) is closed to users, PEP is unchanged.
Federation is off as well: the s2s listener on port 5269 and
`mod_s2s_dialback` are gone, and `s2s_access: none` refuses outbound
connections, so a stanza to another server gets `forbidden`.

**Peer-to-peer 1:1 calls with a bundled STUN/TURN relay.** `features.calls_p2p: true`
(with `features.video_calls`) runs 1:1 calls directly between the two
browsers instead of through LiveKit; the API hands callers short-lived TURN
credentials minted from a shared secret, group calls stay on LiveKit.
`services.coturn.enabled: true` starts coturn next to the stack
(`deploy/docker-compose.coturn.yml`; host `domains.turn` or
`turn.<root-of-web>`, secret generated into `.deploy.env`; set
`services.coturn.external_ip` behind NAT), or `integrations.turn.urls` /
`secret` point the API at a relay of your own. The relay's ports are public
on purpose: open 3478/udp, 3478/tcp and 49160-49200/udp in the firewall and
the security group, and give the host a DNS record. Compose bundle: the
`calls` profile (`./configure.sh --modules calls`) runs LiveKit for group
calls and coturn, with ports 3478 udp+tcp, 49160-49200/udp, 7881/tcp and
50000-50100/udp. Off by default everywhere; with `calls_p2p` on but no relay
the deploy warns and 1:1 calls stay on LiveKit.

**The SDK playground is off by default and runs as a sandbox app.** The
playground (`playground.<root>`) is a public demo whose server routes mint
tokens of the app it runs as for anonymous visitors; until now the installer
pointed it at the base app, so anyone could obtain a server token of the
platform's base app or a session as any of its users. `services.playground.enabled`
now defaults to `false`, and enabling it requires `playground.app_id` /
`playground.app_secret` in `deploy.yml`: an app created for the purpose in
the admin panel (App ID and App Secret are on its settings page, API tab).
The installer no longer falls back to the base app's credentials (pointing
the keys at the base app on purpose still works). Existing installs with
`enabled: true` and the two keys empty: the next update stops the playground (PM2 process and
nginx site removed) and prints a warning; to keep it, create the sandbox app
and set the keys first. Compose bundle: `PLAYGROUND_APP_ID` /
`PLAYGROUND_APP_SECRET` in `.env`, and the `playground` profile does not
render without them. The uptime B2B journey keeps signing in as the base app
(`UPTIME_B2B_APP_ID` / `UPTIME_B2B_APP_SECRET` in `.deploy.env`, filled by
`init-services.sh`). Treat the sandbox app as throwaway: anyone can create
users and rooms in it.

**Docker-published ports are bound to loopback.** MongoDB, Redis, MySQL,
MinIO (9000/9001), the crawler, ejabberd's HTTP listeners
(5280/5443), the AI and uptime Postgres and the uptime service now listen on
127.0.0.1 only; nginx keeps proxying them where they are public (the XMPP
websocket, files, the uptime page). Nothing changes for clients. If you
connected to a datastore from outside the host, use an SSH tunnel. The
monitoring stack's Prometheus joins the platform's docker network
(`deploy_ethora-network`, override with `ETHORA_STACK_NETWORK` in
`deploy/monitoring/.env`) to scrape the uptime container. The first update
with this change recreates the docker containers once (new port bindings), a
short interruption of chat and files.

**Reaction pushes can be switched off.** Clients that put an emoji on a
message now trigger a push to the message's author (silent, one per sender
and receiver per 10 seconds). `features.reaction_pushes: false` in
`deploy.yml` (`REACTION_PUSHES_ENABLED=false` in the compose bundle's `.env`)
makes the push service drop them for the whole install; chat message pushes
are not affected. Default: on.

**Licence call-home is on by default.** An empty `license.server_url` (or
`ETHORA_LICENSE_SERVER_URL` in the compose bundle) used to switch the daily
heartbeat off; it now means https://license.ethora.com. Keys renew on their
own and the registry credential for the module images reaches the License
page. With call-home on, a key that is not `offline` must reach the server
within 30 days or the install goes to grace, then unlicensed. Air-gapped
installs set `license.call_home: false` and use an offline key. The License
page now shows the last contact and a renewed key without an API restart.

**Fresh installs: the admin is a super admin.** A new install's admin
account could not apply a licence key or open Server settings. The next
init (`docker compose up`, or `update.sh`) repairs an affected install.

**Pushes for messages that a dead session swallowed.** ejabberd's
`mod_stream_mgmt` now runs with `resend_on_timeout: if_offline` in the
shipped `ejabberd*.yml`; a normal update applies it and restarts the xmpp
container. Messages sent to a session that went away without acknowledging
them (phone lost the network, app frozen in the background) used to be
dropped or bounced when ejabberd finally closed the session, so only the
messages sent after that produced a push. They are now re-routed to offline
storage when the user has no other live session, so each of them produces
a push, up to a couple of minutes late. Nothing to configure. The same
update rebuilds the ejabberd custom modules (`mod_offline_post` now forwards
the sender JID, chat title and attachment type), and the push service shows
the attachment type instead of `media`, resolves the sender's name from
their profile when the stanza carries none, and groups a chat's
notifications on iOS. Also applied to 2609.

**Enterprise modules in the compose bundle (ai first).** `deploy/compose`
now carries the AI module as the compose profile `ai`: `configure.sh
--modules ai --license-key ... --ai-api-key ...` (or `COMPOSE_PROFILES=caddy,ai`
in `.env`) starts ai-service, docs-parse, a pgvector Postgres, the schema
step and the website chat widget on a sixth host, `widget.<root>`
(`/widget/` on one origin), all rendered by the same config service from
the installer's `ai-service`, `docs-parse` and `widget` templates. The
images come from a private `dappros/ethora-ai` repository on Docker Hub
(registry token from the License page; GHCR until the Hub repository
exists). Three more generated values (`AI_SERVICE_SECRET`,
`DOCS_PARSE_SECRET`, `AI_POSTGRES_PASSWORD`) and the widget script version
(`WIDGET_SCRIPT_VERSION`, fixed at the first start) join the secrets
volume on every install, module or not. `verify` checks the widget
script, both services and the licence feature when the module is on. The
push, playground, MCP and uptime modules follow; the host installer still
runs them meanwhile. Store packages (Umbrel, CasaOS) and the Coolify
template stay Core-only; the Dokploy blueprint carries the module behind
its profile.

**Server settings page.** Super admins get `/app/admin/server` (nav entry
"Server"): email delivery, feedback retention, default-room trimming, the
analytics report schedules, rate limits and the AI provider, without
editing deploy.yml or `.env`. A value saved there is kept in Mongo
(`installSettings`, keys `server.<ENV>`) and wins over the rendered env;
"Reset" returns to it. Some settings take effect at once; the rest apply
when the API, the jobs process or ai-service restarts, and the page says
which one still has to (`docker compose restart api jobs ai-service`, or
`pm2 restart backend backend-jobs ai-service`). Every change is an audit
event (`server_settings_changed`).

**The other modules in the compose bundle.** The profiles `push`,
`playground`, `mcp` and `uptime` complete the set: `configure.sh --modules
ai,push,playground,mcp,uptime` (any subset). The push service answers the
API's `/v1/push/*` proxy and mobile apps at `api.<root>/push/`, and
ejabberd's offline pushes go to it directly; the playground, MCP server
(with the API's OAuth server switched on) and uptime dashboard get their
own hosts (`playground.`, `mcp.`, `uptime.<root>`), the uptime one behind
basic auth whose bcrypt hash the caddy service computes at start. The
uptime module signs in as the base app with credentials the init step leaves
in the config volume; the playground runs as the sandbox app named in `.env`
(see the note above). Three more generated values
(`B2B_PUSH_SECRET`, `UPTIME_POSTGRES_PASSWORD`, `UPTIME_AUTH_PASSWORD`; 24 in
all) and a fifth private image, `dappros/ethora-uptime`, built by
release-images from the submodule's own Dockerfile. Each private image
moves to Docker Hub as its repository is created (`HUB_PRIVATE_IMAGES`).

**Push certificates of the base app serve every app.** The rules, with no
settings in `deploy.yml` and no limits:

1. If push certificates are uploaded in the base app, they work for all apps
   on the server automatically.
2. If the owner of any other app uploads a push certificate into their app,
   that certificate takes priority and the app sends with it.
3. Parent / child relations between apps play no role: a child app without
   its own certificate keeps using the base app's, not its parent's.

Each server uses its own base app certificate; nothing is shared across
servers. `services.push.platform_project_id` is now only an override of the
base app and can stay empty; `platform_daily_quota`, `platform_push_default`
and `platform_fallback` from earlier 2610 builds are ignored and can be
removed. An app can be switched off with `PUT /v1/push/platform/:appId`
(`enabled: false`) or created switched off with `platformPushEnabled: false`.
Also applied to 2609.

**Error tracker.** New `services.monitoring.errors` block in `deploy.yml`
(`api`, `push`, `ai`, `web`), all empty by default, so nothing changes on
an unedited file. A DSN from the central monitoring server's Bugsink makes
that component report its exceptions there: stack trace, request id, user
and app ids, release and this host's tenant name, plus, with `pii: true`
(the default), the request's headers, cookies and body, the client IP and
the user's e-mail; `pii: false` keeps ids only. A host whose data must stay
on-site leaves the DSNs empty. Details in `deploy/monitoring/README.md`,
section "Errors".

**Seed superadmin is bootstrap only.** The `admin:` block in `deploy.yml`
(`email`, `password`) now creates the first administrator once, when the
base app has no superadmin, and is never read again: changing it later does
nothing, and an update no longer re-creates a seed account you deleted.
Leave `admin.password` empty; `setup.sh` fills in a generated one and the
installer keeps it in `deploy/.deploy.env`. The old template value
`admin123` is refused and flagged by the end-of-deploy configuration gap
report. Recovery and extra superadmins: `deploy/scripts/admin-reset.sh`.
Also applied to 2609.

**Licensing and editions.** New `deploy.yml` block `license:` (`key`,
`key_file`, `call_home`, `server_url`, `grace_days`), all optional. Without
a key an install is Ethora Core (unregistered): Core features, 5 apps and
500 user accounts per server, no expiry, nothing locked. Registering from
the admin panel License page (free) raises the caps to 10 and 5,000. An
enterprise key unlocks the paid modules (AI agents need it) and lifts the
caps. Existing installs upgrading to 2610 with more than 5 apps or 500
users keep working; they cannot create more until they register or install
a key, so get the key before upgrading a production install. Chat is never
gated. Reference: [LICENSING.md](LICENSING.md).

**At-rest encryption secrets are now per install.** `CRYPTOPAIR_SECRET`
(wallet private keys), `SECRET_FOR_DB_ENCRYPTION` (custom object fields)
and `SECRET_FOR_FILES_ENCRYPTION` (legacy encrypted uploads) used to be
fixed values in the backend env template, shared by every install. They
are generated at install time now and persisted in `deploy/.deploy.env`.
An existing install keeps its current values on update (read back from
the rendered `.env`), so nothing stops decrypting; to replace them, run
the re-encrypt tool described in [LICENSING.md](LICENSING.md)'s companion
note on the API tools (`tools/security/rotate-encryption-secrets.js`)
once per install, then update. Do this on every install that was set up
before this change.

**Chat attachments host on every install.** `setup.sh` now derives
`domains.secure_files` (`secure-files.<root>`) like the other hosts, so a
fifth DNS record is needed (a wildcard covers it); `--secure-files off`
keeps the old four-host layout, with attachments in the public `files.`
bucket. Until now the host was blank unless set by hand, and on such
installs every chat attachment failed to load: the API stored it behind a
URL nothing served. The API now serves the host itself (any proxy only has
to route `secure-files.<root>` to it; the nginx vhost is unchanged) and
answers `503` on the secure upload route when the host is not configured,
which the web client takes as "use the public bucket". The compose bundle
(`SECURE_FILES_DOMAIN`), the Helm chart (`hosts.secureFiles`) and the cloud
images follow the same rule. Existing installs are not changed by an
update; add `domains.secure_files` and the DNS record, then run the update.

**Cloud images run the compose bundle.** The AWS AMI, the Azure and
DigitalOcean images and the Vultr snapshot (and the Akamai StackScript) now
install Ethora Core as the compose bundle (`deploy/compose`: Caddy, the three
Ethora images, the databases, data in Docker volumes) instead of the host
installer with nginx, certbot and `deploy.yml`. The first-boot setup page
asks for the domain, the e-mail and an optional licence key, runs
`deploy/cloud/install.sh` and ends with the bundle's end-to-end check.
Afterwards settings are in `deploy/compose/.env` (then `docker compose up -d
--force-recreate`), updates are `git pull && docker compose pull && docker
compose up -d`, and backups follow `deploy/compose/README.md`. Instances
created from the earlier images keep the host installer and `update.sh`;
nothing changes for them. One provisioning script, `deploy/cloud/provision.sh`,
bakes every cloud.

**Image mode.** Every Node service can run from a prebuilt container
instead of being built on the host: `services.<name>.mode: source | image`
and `services.<name>.image` for `backend`, `frontend`, `ai_service`,
`push`, `playground`, `mcp` and `ejabberd`. Default stays `source`; nothing changes
unless you switch. Verified on our QA, not yet used on customer instances.
Reference: [CONTAINER_IMAGES.md](CONTAINER_IMAGES.md).

**Editions.** `deploy.yml` gains `edition: core | full`. Core (written by
`setup.sh --edition core`) enables only the API, admin panel and XMPP and
pulls the public Docker Hub images; it is what the public installer
distributes. Existing files without the key are `full`.

**Image versions.** Builds are numbered `<line>.<n>` (`2610.4`); the git tag
of the same name marks the commit. `deploy.yml` can pin a build instead of
the moving line tag.

**Setup engine.** `deploy/scripts/setup.sh` writes `deploy.yml` from a few
answers (root domain, admin email, license key, TLS, AI, modules) and can
reconfigure an existing file with `--from`. Optional; hand-edited files
keep working.

**ejabberd MySQL schema: MUC index width.** Existing databases are altered
on the next update (`scripts/ensure-ejabberd-sql-schema.sh`, online, no
restart): the unique indexes of `muc_room`, `muc_online_room`,
`muc_online_users` and `muc_registered` move from a 75- to a
191-character prefix. The old width made every 1:1 room of the same first
member one row, so ejabberd lost such rooms on restart. The
`reconcile-muc-rooms` data migration then recreates the rooms that exist
in Mongo but not in ejabberd and sets the missing affiliations; it logs
one line per room it touches. Runbook: TROUBLESHOOTING.md 7d.

**PM2 process metrics.** With monitoring on (`local` or `remote`),
`setup-node-services.sh` also starts `pm2-exporter` under pm2
(`deploy/monitoring/pm2-exporter/pm2-exporter.js`, host port 9209, no
dependencies): CPU, memory, restarts and status per pm2 process (backend,
backend-jobs, push, ai-service, ...). Prometheus scrapes it as job `pm2` and
the dashboards gain "PM2 — CPU % by process" and "PM2 — memory (MB) by
process". The exporter answers loopback and private-range clients only;
keep port 9209 closed in the firewall. With monitoring off it is removed.

**PM2 alerts and agent log levels.** Three alert rules join the set: a pm2
process that restarted three or more times in 15 minutes, a process pm2
left in the `errored` state, and pm2 metrics that stopped while the host
still reports. Their e-mails link the warn/error logs of that process.
Vector now also reads the level from logfmt (`level=warn`, as the
Prometheus agent and node_exporter write it), klog (cAdvisor) and
PostgreSQL prefixes, so warnings of the monitoring agents no longer land
as info.

**Monitoring modes.** `services.monitoring.mode: off | local | remote`
replaces `enabled` (still honoured: `enabled: true` is `local`). `local`
is the stack as before, on the host. `remote` keeps only the agents on
the host and pushes metrics, and with `logs.enabled` the logs, to the
central monitoring server set in `services.monitoring.remote` (URL,
token and tenant name from that server's config).

**Monitoring alerts.** `services.monitoring.alerts.emails` and the
`smtp_*` keys configure Grafana alert e-mail. Leave empty to disable;
earlier 2610 builds crash-looped Grafana on an empty address, fixed
before the line was promoted.

**Alert screenshots.** `services.monitoring.screenshots` (default
`false`) attaches a panel screenshot to alert e-mails. It runs a headless
Chromium renderer container that needs about 400 MB of RAM; leave it off
on 4 GB hosts.

**MinIO image source.** MinIO no longer publishes to Docker Hub; the
enterprise compose file pulls `quay.io/minio/minio` at the release
already deployed everywhere. Hosts with the image cached see a container
recreate on the next update; fresh installs on the previous lines fail to
pull unless they carry the same fix (applied to 2609 as well).

**End-to-end encryption, per app.** `features.e2ee` in `deploy.yml` is now
the install gate only. Each app opts in separately through **App Settings >
Chats > End-to-End Encryption**, off by default, so turning the deploy flag
on surfaces the choice to app owners without encrypting anyone's chats. The
API refuses `POST /v1/chats/private` with `e2ee: true` on an app that has
not opted in (`403 E2EE_DISABLED`), including for server-to-server callers.
Encrypted rooms stay encrypted for life: switching an app back off stops new
ones being created and cannot decrypt existing ones — and nothing in an
encrypted room is moderatable, searchable, exportable or recoverable by the
operator. No migration: apps that predate the setting read as off.

**Stats email.** The daily and weekly report to
`analytics.daily_report_receivers` now opens with activity figures (signups,
active people, messages from people and from agents, AI agent replies, API /
MCP calls, files) compared with the trailing week, then the top apps by
messages, API calls, agent replies and new users, then the signup tables.
Logins are listed per person rather than per login; the per-login rows stay
in the CSV attachment. Anonymous widget visitors are counted, not listed, and
synthetic uptime traffic is excluded. The AI block reads the ai-service
database: new optional `AI_SERVICE_MONGO_URI` in the backend env (rendered by
the template; defaults to the `aiservice` db on the main Mongo). To check a
report against real data without waiting for the cron:
`node dist/scripts/deploy/report-preview.js [--weekly] [--date YYYY-MM-DD] --out /tmp/report.html`
from `ethora-backend/services/api`.

**Website widget: visitors on demand.** The hosted widget (`assistant.js`,
served from every line) creates its anonymous visitor account, XMPP account
and room when the launcher is first hovered or opened, not on every page
view, and a returning visitor gets the same account and conversation back
(the API returns their existing room on resume; both lines carry the API
change). Expect far fewer `isVisitor` users and widget rooms per day; the
stats email counts the remaining ones separately.

**AI agents: room replay.** The ai-service no longer persists widget rooms
to an agent's joined-room list and replays at most `AI_BOT_MAX_REPLAY_ROOMS`
(default 200) persisted rooms when an agent comes online; refused joins are
logged as `room join refused`. Installs that ran a widget before this change
should run, from `ethora-backend/services/api`,
`node dist/scripts/deploy/prune-bot-widget-rooms.js --dry-run` and then
without the flag, to drop the accumulated rooms; a long list made the agent
miss new conversations after a restart once it passed ejabberd's
`max_user_conferences`.

**One install or update at a time.** `install.sh` and `update.sh` now refuse
to start while another one runs on the same install (lock in
`deploy/.deploy-state/deploy.lock`, the message names the running one). Two
updates started from different SSH sessions used to race: both recreated the
same containers (`Conflict. The container name ... is already in use`) and
both rewrote `deploy/.deploy.env`, which could come out truncated, without
secrets, data paths or `ROOT_DIR`. If `.deploy.env` looks much shorter than
before after such a run, do not run `update.sh` again until it is restored:
the next run would generate new secrets and point at the default data
directories. Restore database passwords from the value the database was
created with (an older `.deploy.env` backup), not from rendered service env
files: those may already carry a regenerated one, and Postgres and MySQL keep
the password of their first start. Installs from before mid-2026 can have a
`JWT_SECRET` / `REFRESH_SECRET` value that spans two lines (base64 wrapped at
64 characters); copy the whole quoted value, or every key after it is read as
part of it. Check with
`env -i bash -c 'source deploy/.deploy.env; echo ${#MINIO_ROOT_PASSWORD} ${#MYSQL_ROOT_PASSWORD}'`
(both non-zero). `.deploy.env` is now rewritten by rename, never in place.

**AI agents: room cap while running.** A busy agent no longer piles up widget
rooms between restarts: it silently leaves a widget room after
`AI_BOT_ROOM_IDLE_SEC` (default 1800) without messages, never holds more than
`AI_BOT_MAX_ACTIVE_ROOMS` (default 1500; keep it under
`max_user_conferences`) by leaving the quietest ones first, and on a
`resource-constraint` refusal lets a tenth of its quiet rooms go and retries
once. A returning visitor's session call puts the agent back in the same room
without a join line or a second opening flow, and the agent answers a visitor
message it missed while away when it is at most `AI_BOT_CATCHUP_MAX_AGE_SEC`
(default 3600) old; the conversation and its context are unchanged. The
legacy app AI bot now joins widget rooms the same way (MUC invite only as a
fallback). The ai-service removes widget rooms from persisted room lists at
start, in both `botinstances` and the legacy `aiservice.bots`, so the prune
script above is no longer required. `GET /bot-instances/:xmppUsername/status`
shows `roomCount` against `maxActiveRooms`.

**Web Index refresh and the crawler.** Crawled sites are re-crawled on a
schedule (Server settings: `SITE_REFRESH_ENABLED`, `SITE_REFRESH_DEFAULT_SCHEDULE`,
`SITE_REFRESH_INACTIVE_DAYS`). Sites crawled before this release are watched
after running, from `ethora-backend/services/api`,
`node tools/sources/backfill-site-watches.js --mongo-uri "$MONGO_URI"` (dry run)
and then with `--apply`; from `services/ai/ai-service`,
`node dist/tools/pruneStaleSiteChunks.js` (dry run, then `--apply`) removes
duplicate knowledge chunks earlier re-crawls left behind. The crawler runs
`CRAWL_WORKERS` crawls at once (default 2, never two on one site; each is
about one more Chromium renderer of memory). `update.sh` now restarts the
crawler when its `main.py` changed and rebuilds it when its Dockerfile or
requirements changed; before, the running container kept the old code until
someone restarted it (`docker restart crawler-service`). The first update
with this change restarts it once.

**Archive closes access, not only login.** Archiving a user or an App used to
block only the email login: an archived user, or any user of an archived App,
could still refresh, exchange a client token, sign in with Google, Apple or a
wallet, use OAuth, open widget sessions, keep using earlier access tokens and
stay in chat. Now all of these answer `403 USER_ARCHIVED` / `APP_ARCHIVED`, an
archived App's app and server tokens stop working, and the ejabberd account is
banned (`ban_account`): open chat sessions close and new chat logins are
refused. Restore lifts it without a new login. The chat part needs
`mod_admin_extra` and `mod_private` in `ejabberd.yml`, which every shipped
config has. Accounts archived before this update are not banned in chat until
they are restored and archived again. Details:
[SOFT_DELETE_AND_BUNDLES.md](SOFT_DELETE_AND_BUNDLES.md#what-archive-blocks).

**Host.** No new ports. Node.js 24 as in 2609.

## 2609 (production line, promoted 2026-09-15)

**Seed superadmin is bootstrap only** (from 2026-10-02 on this line). The
`admin:` block in `deploy.yml` creates the first administrator once, when the
base app has no superadmin, and is never read again; an update no longer
re-creates a seed account you deleted. Leave `admin.password` empty (a
generated one is kept in `deploy/.deploy.env`); `admin123` is refused.
Recovery and extra superadmins: `deploy/scripts/admin-reset.sh`.

**Node.js 24.** `install.sh` installs Node 24 and `update.sh` switches a
host from Node 20 on its first run (`ensure_node_major`). Builds take the
same time; PM2 restarts under the new runtime. Nothing to do by hand.

**Hosted MCP server.** New optional service `mcp` (PM2 name `mcp`,
default port 3030, host `mcp.<root domain>`), `deploy.yml` block
`services.mcp:` (`enabled`, `port`, `enable_dangerous_tools`,
`oauth_issuer`, `openai_apps_challenge`), new nginx vhost and certificate
when enabled. Default `enabled: false`. Reference:
[`deploy/README.md`, Hosted MCP server](../deploy/README.md#hosted-mcp-server-optional).

**Feedback channel.** `feedback:` block (`email_to`, `slack_webhook_url`,
`retention_days`). Feedback submitted from the apps and MCP tools is
stored 180 days by default and forwarded when a destination is set.

**Rate limits.** `rate_limits:` block to override the auth and feedback
limits per install. Empty values keep the built-in limits.

**Translation.** `translate.languages` lists the languages offered for
message translation (needs an AI provider key).

**AI defaults.** `services.ai_service.chat_model` default moved to
`gpt-5.6-luna`; per-agent override in the admin panel. `platform_*` and
`gateway_*` keys under `ai_service` configure the platform-provided AI
quota and gateway for installs without their own key.

**Optional e-mail verification.** Verification is optional platform-wide;
only the OAuth consent step (MCP) guides users through it. No config.

**Data migrations.** `run-migrations.sh` runs from `install.sh` and
`update.sh`; the `source-agent-id-v2` migration attributes indexed sources
to agents. Automatic, idempotent, safe to run while serving.

## 2608 (August 2026)

**Clean path layout.** Source, target and data directories must be
distinct; `preflight-paths.sh` stops a deploy whose layout overlaps or
whose data sits inside a tree. Installs from before this line need the
one-time move in [MIGRATE_TO_CLEAN_PATHS.md](MIGRATE_TO_CLEAN_PATHS.md).
This is the one upgrade that can require manual work; budget ten
minutes plus a restart.

**Data directory variables.** `MONGO_DATA_DIR`, `MINIO_DATA_DIR`,
`MYSQL_DATA_DIR`, `REDIS_DATA_DIR` are persisted in `deploy/.deploy.env`
and the compose file refuses to start without them (fail-closed), so a
database can no longer start against the wrong directory.

**Message archive endpoint.** `services.ejabberd.track_message_url`
points ejabberd's archival module at the API so unread counts and message
search work. Empty keeps archival off.

**Analytics keys.** `frontend.posthog_key`, `frontend.posthog_host`.
Empty by default.

**Config gap report.** `report-config-gaps.sh` lists `deploy.yml` keys the
current template has and your file does not.

## 2607 (July 2026)

**Soft delete and portable bundles.** Lifecycle status on apps and users,
a cascade purge worker inside `backend-jobs`, JSON / ZIP export and import
of apps and agents. No new services, ports or keys. Reference:
[SOFT_DELETE_AND_BUNDLES.md](SOFT_DELETE_AND_BUNDLES.md).

**Per-agent source ownership.** Carries the `source-agent-id` data
migration; automatic on update, and the application reads correctly before
and after it completes.

**Secure files host.** `domains.secure_files` serves authenticated chat
attachments from its own host and certificate. Blank keeps the feature
off; add the DNS record before enabling.

## Earlier lines

`2606` and earlier predate these notes. The [MIGRATE_TO_CLEAN_PATHS.md](MIGRATE_TO_CLEAN_PATHS.md)
guide covers the path layout change that every older install meets first;
after that, upgrade one line at a time and run `health-check.sh` between
them.
