#!/bin/bash
# Tests for the Helm chart (deploy/helm/ethora-core): helm lint and helm
# template on the ci/ fixtures, schema validation with kubeconform when it is
# installed, and checks on what the templates produce.
#   run: bash deploy/scripts/tests/helm-chart.test.sh    (needs helm; kubeconform optional)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="$(cd "$HERE/../../helm/ethora-core" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
skip() { SKIP=$((SKIP+1)); echo "  skip $1"; }
command -v helm >/dev/null 2>&1 || { echo "helm is required"; exit 2; }
render() { helm template ethora "$CHART" "$@" 2>"$T/err"; }
doc() { # doc <kind> <name> <file>: one rendered document
  awk -v k="kind: $1" -v n="  name: $2" 'BEGIN{RS="\n---\n"} index($0, "\n" k "\n") && index($0, "\n" n "\n") {print}' "$3"
}

echo "# lint and template"
for f in "$CHART"/ci/*-values.yaml; do
  n="$(basename "$f" -values.yaml)"
  helm lint "$CHART" -f "$f" >"$T/lint" 2>&1 && ok "helm lint ($n)" || fail "helm lint ($n)" "$(tail -n 5 "$T/lint")"
  render -f "$f" > "$T/$n.yaml" && ok "helm template ($n)" || fail "helm template ($n)" "$(cat "$T/err")"
  if command -v kubeconform >/dev/null 2>&1; then
    kubeconform -strict -summary "$T/$n.yaml" >"$T/kc" 2>&1 && ok "kubeconform ($n): $(tail -n 1 "$T/kc")" || fail "kubeconform ($n)" "$(tail -n 5 "$T/kc")"
  else
    skip "kubeconform ($n) not installed"
  fi
done
cmp -s <(sed '1,4d' "$CHART/ci/external-values.yaml") "$CHART/values-external-databases.yaml" \
  && ok "ci/external-values.yaml follows values-external-databases.yaml" || fail "ci/external-values.yaml differs from values-external-databases.yaml"
grep -rn $'\xe2\x80\x94' "$CHART" >/dev/null && fail "em dash in the chart" || ok "no em dashes in the chart"
grep -qE '^version: [0-9]{2}\.[0-9]{1,2}\.[0-9]+$' "$CHART/Chart.yaml" && ok "chart version is CalVer YY.M.patch" || fail "chart version is not YY.M.patch"

echo "# five hosts"
H="$T/hosts.yaml"
for kind in StatefulSet Deployment; do
  for c in $( [ $kind = StatefulSet ] && echo "mongo postgres redis minio" || echo "api jobs frontend xmpp"); do
    doc "$kind" "ethora-ethora-core-$c" "$H" | grep -q . && ok "$kind $c" || fail "$kind $c missing"
  done
done
[ "$(grep -c '^kind: Ingress$' "$H")" = 5 ] && ok "five ingresses" || fail "ingress count" "$(grep -c '^kind: Ingress$' "$H")"
[ "$(grep -c 'cert-manager.io/cluster-issuer: letsencrypt-prod' "$H")" = 5 ] && ok "cert-manager annotation on every ingress" || fail "cert-manager annotation"
SF="$(doc Ingress ethora-ethora-core-secure-files "$H")"
echo "$SF" | grep -q 'host: "secure-files.chat.example.com"' && echo "$SF" | grep -A6 'path: /' | grep -q 'name: ethora-ethora-core-api' \
  && ok "secure-files ingress routes the host to the API" || fail "secure-files ingress" "$(echo "$SF" | grep -E 'host:|name:')"
X="$(doc Ingress ethora-ethora-core-xmpp "$H")"
echo "$X" | grep -q 'path: /ws$' && echo "$X" | grep -q 'path: /bosh$' && ! echo "$X" | grep -qE 'path: /(api|admin)?$' \
  && ok "xmpp ingress: /ws and /bosh only" || fail "xmpp ingress paths" "$(echo "$X" | grep 'path:')"
A="$(doc Ingress ethora-ethora-core-api "$H")"
echo "$A" | grep -A6 'path: /metrics' | grep -q 'name: ethora-ethora-core-frontend' && ok "api ingress: /metrics is not the API's" || fail "api /metrics route"
echo "$A" | grep -q 'proxy-body-size: "0"' && ok "api ingress: no upload size limit" || fail "api upload annotation"
W="$(doc Ingress ethora-ethora-core-web "$H")"
echo "$W" | grep -A6 'path: /community$' | grep -q 'name: ethora-ethora-core-api' && echo "$W" | grep -A6 'path: /$' | grep -q 'name: ethora-ethora-core-frontend' \
  && ok "web ingress: /community to the API (community pages), the rest to the web app" || fail "web ingress /community" "$(echo "$W" | grep -E 'path:|name:')"
render -f "$CHART/ci/hosts-values.yaml" --set community.enabled=true > "$T/community.yaml" \
  && doc ConfigMap ethora-ethora-core-settings "$T/community.yaml" | grep -qF 'COMMUNITY_ENABLED: "true"' && ok "community.enabled=true reaches the settings" || fail "community.enabled"
doc Ingress ethora-ethora-core-xmpp "$H" | grep -q 'proxy-read-timeout: "3600"' && ok "xmpp ingress: WebSocket timeouts" || fail "xmpp websocket annotation"
grep -qiE 'centrifug|connection/websocket' "$H" && fail "nothing of Centrifugo rendered" || ok "nothing of Centrifugo rendered"
S="$(doc ConfigMap ethora-ethora-core-settings "$H")"
for kv in 'ETHORA_MONGO_URI: "mongodb://ethora-ethora-core-mongo:27017/ethora_prod?directConnection=true"' 'ETHORA_REDIS_HOST: "ethora-ethora-core-redis"' \
          'ETHORA_POSTGRES_HOST: "ethora-ethora-core-postgres"' 'ETHORA_POSTGRES_DATABASE: "ejabberd"' 'ETHORA_MINIO_HOST: "ethora-ethora-core-minio"' 'ETHORA_API_URL: "http://ethora-ethora-core-api:8080"' \
          'ETHORA_XMPP_URL: "http://ethora-ethora-core-xmpp:5280"' 'API_DOMAIN: "api.chat.example.com"' \
          'SECURE_FILES_DOMAIN: "secure-files.chat.example.com"' 'COMMUNITY_ENABLED: "false"' 'ETHORA_FRONTEND_URL: "http://ethora-ethora-core-frontend:8080"'; do
  echo "$S" | grep -qF "$kv" && ok "settings: ${kv%%:*}" || fail "settings: $kv"
done
SEC="$(doc Secret ethora-ethora-core-secrets "$H")"
[ "$(echo "$SEC" | grep -cE '^  [A-Z_]+: "')" = 14 ] && ok "secret: 14 keys generated" || fail "secret keys" "$(echo "$SEC" | grep -cE '^  [A-Z_]+: "')"
echo "$SEC" | grep -q 'helm.sh/resource-policy: keep' && ok "secret kept on uninstall" || fail "secret resource-policy"
PG="$(doc StatefulSet ethora-ethora-core-postgres "$H")"
echo "$PG" | grep -q 'subPath: postgres' && echo "$PG" | grep -q POSTGRES_PASSWORD_FILE && echo "$PG" | grep -q 'mountPath: /out/postgres-initdb' \
  && ok "postgres: subPath data, password from file, schema staged by the config step" || fail "postgres volume/password/initdb"
doc StatefulSet ethora-ethora-core-mysql "$H" | grep -q . && fail "mysql rendered on a new install" || ok "no mysql on a new install (mysql.enabled: auto, no PVC)"
XD="$(doc Deployment ethora-ethora-core-xmpp "$H")"
echo "$XD" | grep -q 'value: "+Q 65536"' && ok "xmpp: Erlang port table capped" || fail "xmpp ERL_FLAGS"
echo "$XD" | grep -q 'name: wait-postgres' && ! echo "$XD" | grep -q 'name: postgres-migrate' && ok "xmpp: waits for postgres, no MySQL copy on a new install" || fail "xmpp init containers" "$(echo "$XD" | grep -E '^        - name: ')"
render -f "$CHART/ci/hosts-values.yaml" --set mysql.enabled=true > "$T/mysql.yaml" && MY="$(doc StatefulSet ethora-ethora-core-mysql "$T/mysql.yaml")" && echo "$MY" | grep -q 'subPath: mysql' \
  && XM="$(doc Deployment ethora-ethora-core-xmpp "$T/mysql.yaml")" && echo "$XM" | grep -q 'name: postgres-migrate' && echo "$XM" | grep -q 'value: "ethora-ethora-core-mysql"' \
  && echo "$XM" | grep -q 'key: MYSQL_ROOT_PASSWORD' && echo "$XM" | grep -q 'key: POSTGRES_PASSWORD' && echo "$XM" | grep -q '/ethora-dist/pg.sql' \
  && ok "mysql.enabled=true: MySQL kept and the xmpp pod copies it into postgres first" || fail "mysql kept / postgres-migrate" "$(echo "$XM" | grep -E 'name: |value: ' | head -20)"
grep -q 'name: ethora-ethora-core-init-1$' "$H" && ok "init Job named after the revision" || fail "init job name"
for c in api jobs frontend xmpp postgres minio; do
  kind=Deployment; case $c in postgres|minio) kind=StatefulSet ;; esac
  doc "$kind" "ethora-ethora-core-$c" "$H" | grep -q 'ethora-compose-init:2610' || fail "$c renders its config with ethora-compose-init"
done; ok "every consumer renders its config with ethora-compose-init:<appVersion>"

echo "# one origin, external databases, existing secret"
O="$T/one-origin.yaml"
[ "$(grep -c '^kind: Ingress$' "$O")" = 1 ] && ok "one origin: one ingress" || fail "one-origin ingress count"
OI="$(doc Ingress ethora-ethora-core-web "$O")"
for p in /v1 /v2 /api-docs /ws /bosh /files /community /; do
  echo "$OI" | grep -q "path: $p\$" || fail "one origin: path $p"
done; ok "one origin: every path routed"
doc ConfigMap ethora-ethora-core-settings "$O" | grep -q 'PUBLIC_URL: "https://chat.example.com"' && ok "one origin: PUBLIC_URL set" || fail "one origin: PUBLIC_URL"
E="$T/external.yaml"
! grep -qE '^kind: StatefulSet$' "$E" && ok "external: no bundled databases" || fail "external: StatefulSets rendered"
ES="$(doc ConfigMap ethora-ethora-core-settings "$E")"
echo "$ES" | grep -q 'ETHORA_POSTGRES_USER: "ejabberd"' && echo "$ES" | grep -q 'ETHORA_POSTGRES_HOST: "postgres.internal.example.com"' && echo "$ES" | grep -q 'ETHORA_REDIS_HOST: "redis.internal.example.com"' \
  && echo "$ES" | grep -q 'mongodb+srv://' && ok "external: endpoints in the settings" || fail "external endpoints"
doc Deployment ethora-ethora-core-api "$E" | grep -q 'name: mongo-init' && fail "external: mongo-init should not run" || ok "external: no mongo-init"
render --set rootDomain=x.example.com --set admin.email=a@b.co --set secrets.existingSecret=mine > "$T/ex.yaml"
! grep -q '^kind: Secret$' "$T/ex.yaml" && grep -q 'name: mine' "$T/ex.yaml" && ok "existingSecret: used, none created" || fail "existingSecret"
render --set rootDomain=x.example.com >/dev/null && fail "admin.email required" || { grep -q 'admin.email is required' "$T/err" && ok "admin.email required"; }
render --set admin.email=a@b.co >/dev/null && fail "rootDomain or publicUrl required" || ok "rootDomain or publicUrl required"
render --set admin.email=a@b.co --set rootDomain=x.example.com --set publicUrl=https://x.example.com >/dev/null && fail "not both" || ok "rootDomain and publicUrl together refused"
render --set admin.email=a@b.co --set rootDomain=x.example.com --set mongo.enabled=false >/dev/null && fail "external mongo uri required" || ok "mongo.enabled=false needs external.mongo.uri"

echo
echo "passed: $PASS  failed: $FAIL  skipped: $SKIP"
[ "$FAIL" -eq 0 ]
