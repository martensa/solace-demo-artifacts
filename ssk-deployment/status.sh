#!/bin/bash
set -uo pipefail

# =============================================================
# status.sh -- read-only status of the SSK infrastructure.
# Exit 0 = core healthy (broker nisshi, its Postgres database,
# RustFS, sender to-nisshi up), 1 = not. Changes nothing; the
# Postgres queries run in a read-only session (psql_db_ro).
# =============================================================
#   ./status.sh   # Kubernetes, Kafka, Nisshi build, storage, Solace, endpoints
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

case "${1:-}" in
  "") ;;
  -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
  *) echo "Unknown argument: $1" >&2; exit 1 ;;
esac

no_xtrace
load_env
work_init
HEALTHY=1
row() { printf "   %-30s %s\n" "$1" "$2"; }
unhealthy() { HEALTHY=0; }

K8S=0
if [ "$(kubectl config current-context 2>/dev/null)" = "$KCTX" ] &&
  kubectl get namespace "$NS" >/dev/null 2>&1; then
  K8S=1
fi

workload() {   # workload KIND/NAME LABEL -> one row; returns 1 if not ready
  local o="$1" label="$2" ready desired img
  if ! k8s_exists "$o"; then row "$label" "missing"; return 1; fi
  ready="$(kubectl -n "$NS" get "$o" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"
  desired="$(kubectl -n "$NS" get "$o" -o jsonpath='{.spec.replicas}' 2>/dev/null)"
  img="$(kubectl -n "$NS" get "$o" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)"
  img="${img##*/}"
  case "$img" in *@sha256:*) img="${img%@sha256:*}@sha256:$(printf '%s' "${img#*@sha256:}" | cut -c1-8)..." ;; esac
  row "$label" "${ready:-0}/${desired:-?} ready  $img"
  [ "${ready:-0}" -ge 1 ] 2>/dev/null
}

echo "== Kubernetes ($NS)"
if [ "$K8S" = 1 ]; then
  workload sts/nisshi "nisshi (broker)" || unhealthy
  workload deploy/rustfs "rustfs" || unhealthy
  workload deploy/kafka-ui "kafka-ui" || true
  workload deploy/otel-collector "otel-collector" || true
  workload deploy/kcat "kcat" || true
  if k8s_exists cronjob/lake-maint; then
    last="$(kubectl -n "$NS" get cronjob lake-maint -o jsonpath='{.status.lastScheduleTime}' 2>/dev/null)"
    succ="$(kubectl -n "$NS" get cronjob lake-maint -o jsonpath='{.status.lastSuccessfulTime}' 2>/dev/null)"
    row "lake-maint" "last run ${last:-never}, last success ${succ:-never}"
  else
    row "lake-maint" "missing"
  fi
  certs="$(kubectl -n "$NS" get certificate -o json 2>/dev/null | jq -r '[.items[] |
    .metadata.name + " " + ((.status.conditions // [] | map(select(.type == "Ready")) |
    .[0].status) // "unknown" | if . == "True" then "Ready" else "not Ready" end)] | join(", ")' 2>/dev/null)"
  row "certificates" "${certs:-none}"
else
  row "namespace" "missing or context not $KCTX"
  unhealthy
fi

echo "== Kafka"
# The broker's JSON is one line on stdout; client logs go to stderr.
topic_count() {   # topic_count POD -> number of topics
  kubectl -n "$NS" exec "$1" -- /nisshi topic list --output json </dev/null 2>/dev/null |
    grep '^\[' | head -1 | jq 'length' 2>/dev/null
}
if [ "$K8S" = 1 ]; then
  n="$(topic_count nisshi-0)"
  row "nisshi ($NISSHI_CLUSTER_ID)" "${n:-?} topics"
  row "consumer groups" "see Kafbat UI (smoke.sh removes its groups ssk-smoke-*)"
fi
# Identity of the build: a main build reports 0.8.2 as its version, so
# channel, revision and index digest of the last start
# (.rendered/images.env) count, plus the digest the pod really runs.
img_env() {   # img_env KEY -> value in .rendered/images.env (empty if none)
  sed -n "s/^$1=//p" "$RENDER_DIR/images.env" 2>/dev/null | tail -1 | tr -d '"'
}
if [ -f "$RENDER_DIR/images.env" ]; then
  ch="$(img_env NISSHI_CHANNEL)"
  rev="$(img_env NISSHI_REVISION)"
  dg="$(img_env NISSHI_DIGEST)"
  mdg="$(img_env NISSHI_MIRROR_DIGEST)"
  src="$(img_env NISSHI_SOURCE)"
  hex="${dg#sha256:}"
  ident="${ch:-?} rev ${rev:0:12} ${hex:0:12} (${src:-?})"
  if [ "$K8S" = 1 ]; then
    # imageID is docker-pullable://<repo>@sha256:<index digest>; the repo
    # part may name another repository of the same image, so only the
    # digest counts (the pin or its mirror copy).
    run="$(kubectl -n "$NS" get pod nisshi-0 \
      -o jsonpath='{.status.containerStatuses[?(@.name=="nisshi")].imageID}' 2>/dev/null)"
    case "$run" in *@sha256:*) run="${run##*@}" ;; *) run="" ;; esac
    if [ -z "$run" ]; then
      ident="$ident, pod nisshi-0 not running"
    elif [ "$run" = "$dg" ] || { [ -n "$mdg" ] && [ "$run" = "$mdg" ]; }; then
      ident="$ident, pod nisshi-0 runs it"
    else
      run="${run#sha256:}"
      ident="$ident, pod nisshi-0 runs ${run:0:12} (NOT the pin)"
    fi
  fi
  row "Nisshi build" "$ident"
else
  row "Nisshi build" "unknown (.rendered/images.env missing; ./start.sh writes it)"
fi

echo "== Storage"
if [ "$K8S" = 1 ]; then
  pvc="$(kubectl -n "$NS" get pvc rustfs-data \
    -o jsonpath='{.status.capacity.storage} {.status.phase}' 2>/dev/null)"
  row "RustFS PVC rustfs-data" "${pvc:-missing}"
fi
# DB nisshi holds the Kafka log of the broker; without it the broker
# cannot start, so it is a core item.
PGROW="DB nisshi (Kafka log + lake writer)"
if docker info >/dev/null 2>&1 && pg_running; then
  pg="$(printf '%s\n' "SELECT pg_size_pretty(pg_database_size('nisshi')) || ', ' || (SELECT count(*) FROM pg_stat_activity WHERE datname = 'nisshi') || ' connections' FROM pg_database WHERE datname = 'nisshi';" |
    psql_db_ro postgres 2>/dev/null)"
  if [ -n "$pg" ]; then
    cl="$(nisshi_db_clusters 2>/dev/null | paste -sd, - || true)"
    row "Postgres" "$PGROW: $pg, cluster ${cl:-none yet}"
  else
    row "Postgres" "$PGROW: database missing (./start.sh creates it)"
    unhealthy
  fi
else
  row "Postgres" "$PGROW: container postgres not running (docker start postgres)"
  unhealthy
fi

echo "== Solace (solace-1, VPN $VPN)"
SENDER="$(names_get solace.terraform.kafka_sender)"
DMQ="$(names_get solace.terraform.dmq)"
SOLACE_UP=0
if [ -f "$EMD_TFVARS" ]; then
  semp_creds
  semp GET "/SEMP/v2/monitor/msgVpns/$VPN?select=state,msgSpoolUsage,maxMsgSpoolUsage"
  [ "$SEMP_CODE" = 200 ] && SOLACE_UP=1
fi
if [ "$SOLACE_UP" = 1 ]; then
  row "VPN $VPN" "$(printf '%s' "$SEMP_BODY" | jq -r '.data.state + ", spool " +
    (if (.data.maxMsgSpoolUsage // 0) > 0 then
       ((.data.msgSpoolUsage // 0) / (.data.maxMsgSpoolUsage * 1048576) * 100 * 10 | floor / 10 | tostring)
     else "?" end) + " % of " + (.data.maxMsgSpoolUsage | tostring) + " MB"')"
  semp GET "/SEMP/v2/monitor/msgVpns/$VPN/kafkaSenders/$(urlenc "$SENDER")?select=up,failureReason"
  SENDER_N=0
  if [ "$SEMP_CODE" = 200 ]; then
    SENDER_N=1
    up="$(printf '%s' "$SEMP_BODY" | jq -r '.data.up')"
    row "Kafka sender $SENDER" "$([ "$up" = true ] && echo up || echo down) (failureReason $(printf '%s' "$SEMP_BODY" | jq -r '.data.failureReason // "none" | if . == "" then "none" else . end'))"
    [ "$up" = true ] || unhealthy
  else
    row "Kafka sender $SENDER" "missing"
    unhealthy
  fi
  semp GET "/SEMP/v2/monitor/msgVpns/$VPN/queues/$(urlenc "$DMQ")"
  if [ "$SEMP_CODE" = 200 ]; then
    row "SSK queues" "$DMQ depth $(printf '%s' "$SEMP_BODY" | jq -r '.collections.msgs.count // .data.spooledMsgCount // "?"')"
  else
    row "SSK queues" "$DMQ missing"
  fi
  usage="$(bridge_usage 2>/dev/null || true)"
  if [ -n "$usage" ]; then
    semp GET "/SEMP/v2/config/msgVpns/$VPN/kafkaReceivers?select=kafkaReceiverName&count=100"
    own="$(printf '%s' "$SEMP_BODY" | jq -r '.data[]?.kafkaReceiverName' 2>/dev/null |
      ssk_owned_filter kafka_receivers | grep -c . || true)"
    row "Kafka bridges" "$(( ${usage% *} + SENDER_N + own )) of ${usage#* } in use (all VPNs, incl. $SENDER)"
  fi
  hints=""
  semp GET "/SEMP/v2/monitor/dmrClusters/cluster-solace-1/links/solace-2?select=up"
  [ "$SEMP_CODE" = 200 ] && hints="DMR link $(printf '%s' "$SEMP_BODY" | jq -r 'if .data.up then "up" else "down" end')"
  if semp_creds2 2>/dev/null; then
    SEMP_TARGET=2 semp GET "/SEMP/v2/monitor/msgVpns/$VPN/queues/q"
    [ "$SEMP_CODE" = 200 ] &&
      hints="${hints:+$hints, }q on solace-2 depth $(printf '%s' "$SEMP_BODY" | jq -r '.collections.msgs.count // .data.spooledMsgCount // "?"')"
  fi
  row "hints" "${hints:-none}"
else
  row "SEMP" "not reachable (event mesh down?)"
  unhealthy
fi

echo "== Endpoints"
row "Kafbat UI" "https://kafka.solace.lab (read-only, no login)"
row "RustFS console" "https://lake.solace.lab/rustfs/console/ (keys: RUSTFS_ACCESS_KEY / RUSTFS_SECRET_KEY in .env)"
row "Grafana" "https://monitoring.solace.lab (folder SSK)"
row "Kafka (in cluster)" "$NISSHI_BOOTSTRAP  nisshi.$NS.svc.cluster.local:9092"
row "kcat" "kubectl -n $NS exec deploy/kcat -- kcat -b nisshi:9092 -L"
row "S3 for DuckDB on the Mac" "kubectl -n $NS port-forward --address 127.0.0.1 svc/rustfs-svc 19000:9000"
if "$SSK_DIR/scripts/hosts.sh" --check; then row "/etc/hosts" "ok"
else row "/etc/hosts" "missing (./scripts/hosts.sh --apply, or ./start.sh from a terminal)"; fi

if [ "$HEALTHY" = 1 ]; then
  echo "SSK core healthy."
  exit 0
fi
echo "SSK core NOT healthy (see above; recovery: ./start.sh)."
exit 1
