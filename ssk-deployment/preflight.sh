#!/bin/bash
set -uo pipefail

# =============================================================
# preflight.sh -- checks before the SSK infrastructure deploy.
# Read-only except one fix, `docker start postgres` when the lab
# Postgres container is stopped, and the disposable .cache/ of step 12
# (pin-images.sh --check may clone nisshi.git and cache the floor
# check). Everything owned by the event mesh (brokers, VPN default,
# DMR, queue q) is only reported, never fixed.
# =============================================================
# Hard checks: CLIs, kube context, platform (Kyverno, ingress,
# issuer, storage, CA bundle), docker daemon, event mesh SEMP, VPN
# default up, free Kafka bridges, Postgres and its connection budget
# (pool of the broker nisshi + 10), fixed ClusterIP 10.43.0.92, no
# objects of the retired two-role layout, ingress hosts, Nisshi image
# pin (scripts/pin-images.sh --check, which also reads the lab
# registry with the docker login), node resources, clock.
# Hints: docker login entry for the lab registry, broker version, DMR
# link, spool, q depth, compose helpers, /etc/hosts. Postgres is only
# read (psql_db_ro).
#
#   ./preflight.sh   # exit 0 = READY, 1 = NOT READY
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

FROM_START=0
case "${1:-}" in
  "") ;;
  --from-start) FROM_START=1 ;;
  -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
  *) echo "Unknown argument: $1" >&2; exit 1 ;;
esac

PASS=0; FIXED=0; WARNED=0; FAILED=0; STEP=0; TOTAL=14
ok()   { echo "   [OK]    $1"; PASS=$((PASS + 1)); }
fixd() { echo "   [FIXED] $1"; FIXED=$((FIXED + 1)); }
warn() { echo "   [WARN]  $1"; WARNED=$((WARNED + 1)); }
bad()  { echo "   [FAIL]  $1"; FAILED=$((FAILED + 1)); }
skip() { echo "   [SKIP]  $1"; }

no_xtrace
load_env
work_init

K8S=0      # API reachable
SEMP_UP=0  # solace-1 SEMP answers 200
PG_UP=0

# --- 1. CLIs ------------------------------------------------------------------
step "CLIs"
missing=""
formulae=""
for c in kubectl helm terraform jq python3 openssl curl docker git envsubst shasum perl; do
  if ! command -v "$c" >/dev/null 2>&1; then
    missing="$missing $c"
    case "$c" in
      envsubst) formulae="$formulae gettext" ;;
      terraform) formulae="$formulae hashicorp/tap/terraform" ;;
      shasum) formulae="$formulae perl" ;;
      *) formulae="$formulae $c" ;;
    esac
  fi
done
if [ -z "$missing" ]; then ok "kubectl helm terraform jq python3 openssl curl docker git envsubst shasum perl"
else bad "missing:$missing (brew install$formulae)"; fi
if python3 -c 'import yaml' 2>/dev/null; then
  ok "python3 PyYAML"
  if (check_fixed_names) 2>"$WORK/names.err"; then ok "names.yaml matches the fixed names"
  else bad "$(tail -1 "$WORK/names.err")"; fi
else bad "python3 module yaml missing (pip3 install pyyaml)"; fi
# validate_tunables dies on the first bad value, so it runs in a subshell
# first; once that passes, the run in this shell prints its warnings and
# counts them (warn_once keeps them out of the child scripts).
if (validate_tunables) >/dev/null 2>"$WORK/tunables.err"; then
  validate_tunables
  ok "tunables, Nisshi pin and overrides valid"
else bad "$(sed 's/^ERROR: //' "$WORK/tunables.err" | tail -1)"; fi

# --- 2. Kubernetes ---------------------------------------------------------------
step "Kubernetes context"
ctx="$(kubectl config current-context 2>/dev/null || true)"
if [ "$ctx" != "$KCTX" ]; then
  bad "context '${ctx:-none}', expected $KCTX (kubectl config use-context $KCTX)"
elif ! kubectl cluster-info --request-timeout=10s >/dev/null 2>&1; then
  bad "API of $KCTX not reachable (Rancher Desktop running?)"
else
  ok "context $KCTX, API reachable"
  K8S=1
fi

# --- 3. Platform -------------------------------------------------------------------
step "Lab platform (solace-lab-infrastructure)"
if [ "$K8S" = 1 ]; then
  n="$(kubectl -n kyverno get deploy kyverno-admission-controller \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)"
  if [ "${n:-0}" -ge 1 ] 2>/dev/null; then ok "Kyverno admission controller available"
  else bad "kyverno/kyverno-admission-controller not available (its webhooks fail closed)"; fi
  if kubectl get ingressclass nginx >/dev/null 2>&1; then ok "IngressClass nginx"
  else bad "IngressClass nginx missing"; fi
  st="$(kubectl get clusterissuer solace-lab-ca-issuer \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  if [ "$st" = True ]; then ok "ClusterIssuer solace-lab-ca-issuer Ready"
  else bad "ClusterIssuer solace-lab-ca-issuer not Ready"; fi
  if kubectl get storageclass local-path >/dev/null 2>&1; then ok "StorageClass local-path"
  else bad "StorageClass local-path missing"; fi
  if kubectl get bundles.trust.cert-manager.io solace-lab-ca-trust-bundle >/dev/null 2>&1; then
    ok "trust-manager Bundle solace-lab-ca-trust-bundle"
  else bad "trust-manager Bundle solace-lab-ca-trust-bundle missing"; fi
  if have_crd servicemonitors.monitoring.coreos.com; then ok "CRD ServiceMonitor"
  else warn "CRD servicemonitors.monitoring.coreos.com missing -- ServiceMonitor skipped"; fi
else
  skip "no Kubernetes API"
fi

# --- 4. Docker -----------------------------------------------------------------------
step "Docker"
if docker info >/dev/null 2>&1; then ok "docker daemon via $DOCKER_HOST"
else bad "docker daemon not reachable via $DOCKER_HOST (Rancher Desktop running?)"; fi
# Step 3 of start.sh pushes lake-maint and kcat to the lab registry (and
# copies the Nisshi build there when its tag is missing); it answers 401
# without a login. The config entry is only a hint (a credential store
# can hold a login without one). The test is the authenticated registry
# read of step 12. start.sh skips step 12; there pin-images.sh only
# warns while ghcr.io serves the build (else it stops: no verified
# source), and build-images.sh stops the run at its push (or at a
# rebuild that cannot run when the image is not local).
if registry_login "$REGISTRY"; then
  ok "docker login $REGISTRY present"
else
  warn "no docker login entry for $REGISTRY in the docker config -- step 3 pushes lake-maint and kcat there; unless a credential store holds the login: docker login $REGISTRY"
fi

# --- 5. Event mesh ----------------------------------------------------------------------
step "Event mesh (solace-1 SEMP)"
if [ ! -f "$EMD_TFVARS" ]; then
  bad "event mesh not started (event-mesh-deployment/terraform/terraform.tfvars missing)"
else
  semp_creds
  semp GET /SEMP/v2/config/about
  case "$SEMP_CODE" in
    200) ok "SEMP $SEMP_URL answers"; SEMP_UP=1 ;;
    401 | 403) bad "SEMP rejected the credentials from the event-mesh tfvars (HTTP $SEMP_CODE)" ;;
    000) bad "SEMP $SEMP_URL not reachable -- start the brokers by hand: docker start solace-1 solace-2 (never event-mesh-deployment/start.sh from here)" ;;
    *) bad "SEMP answered HTTP $SEMP_CODE" ;;
  esac
fi
if [ "$SEMP_UP" = 1 ]; then
  SEMP_DATE="$(awk -F': ' 'tolower($1) == "date" {print $2}' "$SEMP_HDR" | tr -d '\r' | tail -1)"
fi

# --- 6. VPN default -------------------------------------------------------------------------
step "VPN default on solace-1"
if [ "$SEMP_UP" = 1 ]; then
  semp GET "/SEMP/v2/monitor/msgVpns/$VPN?select=state,msgSpoolUsage,maxMsgSpoolUsage"
  st="$(printf '%s' "$SEMP_BODY" | jq -r '.data.state // empty' 2>/dev/null)"
  if [ "$st" = up ]; then ok "VPN $VPN up"
  else bad "VPN $VPN state '${st:-unknown}' -- likely cause: solace-2 down or DMR subscription sync pending"; fi
  pct="$(printf '%s' "$SEMP_BODY" | jq -r \
    'if (.data.maxMsgSpoolUsage // 0) > 0 then
       ((.data.msgSpoolUsage // 0) / (.data.maxMsgSpoolUsage * 1048576) * 100 * 10 | floor / 10 | tostring)
       + " % of " + (.data.maxMsgSpoolUsage | tostring) + " MB"
     else "unknown" end' 2>/dev/null)"
  ok "VPN $VPN spool usage ${pct:-unknown} (hint)"
else
  skip "SEMP not reachable"
fi

# --- 7. Kafka bridges ------------------------------------------------------------------------
step "Kafka bridge budget"
if [ "$SEMP_UP" = 1 ]; then
  # bridge_usage leaves every SSK bridge (to-nisshi, ssk-smoke-*) out of
  # "used", so SSK always needs two free slots: sender + smoke receiver.
  need=2
  usage="$(bridge_usage 2>/dev/null || true)"
  if [ -z "$usage" ]; then
    warn "could not count Kafka bridges (maxKafkaBridgeCount not readable)"
  else
    used="${usage% *}"; max="${usage#* }"
    free=$((max - used))
    if [ "$free" -ge "$need" ]; then ok "$used of $max Kafka bridges used by others, $free free (need $need)"
    else bad "only $free of $max Kafka bridges free, SSK needs $need (sender + smoke receiver)"; fi
  fi
else
  skip "SEMP not reachable"
fi

# --- 8. Postgres -----------------------------------------------------------------------------------
step "Lab Postgres (container postgres)"
if ! docker info >/dev/null 2>&1; then
  skip "docker not reachable"
elif ! docker container inspect postgres >/dev/null 2>&1; then
  bad "container 'postgres' missing (~/docker-compose/postgres; never created from here)"
else
  if pg_running; then
    ok "container postgres running"
  elif docker start postgres >/dev/null 2>&1; then
    fixd "container postgres was stopped -- docker start postgres"
  else
    bad "docker start postgres failed"
  fi
  if pg_running && pg_wait_ready; then
    PG_UP=1
    cat >"$WORK/budget.sql" <<'SQL'
SELECT current_setting('max_connections')::int
     - current_setting('superuser_reserved_connections')::int
     - coalesce(nullif(current_setting('reserved_connections', true), '')::int, 0)
     - (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend')
     + (SELECT count(*) FROM pg_stat_activity WHERE usename = 'nisshi');
SQL
    budget="$(psql_db_ro postgres <"$WORK/budget.sql" 2>/dev/null || true)"
    # Need: the pool of the broker nisshi plus a margin of 10 connections.
    case "$NISSHI_POOL_MAX_SIZE" in
      '' | 0* | *[!0-9]*) need="" ;;
      *) need=$((NISSHI_POOL_MAX_SIZE + 10)) ;;
    esac
    if [ -z "$need" ]; then warn "connection budget not checked (NISSHI_POOL_MAX_SIZE invalid, see step 1)"
    elif [ -z "$budget" ]; then warn "connection budget not readable"
    elif [ "$budget" -ge "$need" ]; then ok "Postgres ready, $budget free connections (need $need)"
    else bad "Postgres has $budget free connections, need $need (NISSHI_POOL_MAX_SIZE + 10)"; fi
  elif pg_running; then
    bad "Postgres not ready after 60 s (docker logs postgres)"
  fi
fi

# --- 9. ClusterIP ---------------------------------------------------------------------------------------
step "Fixed ClusterIP $NISSHI_IP"
if [ "$K8S" = 1 ]; then
  if kubectl get svc -A -o json 2>/dev/null >"$WORK/svc.json"; then
    holder="$(jq -r --arg ip "$NISSHI_IP" '.items[] | select(.spec.clusterIP == $ip) |
      .metadata.namespace + "/" + .metadata.name' "$WORK/svc.json" 2>/dev/null)"
    if [ -z "$holder" ]; then ok "$NISSHI_IP free"
    elif [ "$holder" = "$NS/nisshi" ]; then ok "$NISSHI_IP held by $holder"
    else bad "$NISSHI_IP taken by $holder"; fi
  else
    warn "Services not readable (kubectl get svc -A)"
  fi
else
  skip "no Kubernetes API"
fi

# --- 10. Legacy layout ---------------------------------------------------------------------------------------
# The two-role layout ran a second broker (deploy/svc nisshi-lake, cluster
# mdm-lake) that keeps writing to s3://lake; kapply never prunes it.
step "Retired two-role layout"
if [ "$K8S" = 1 ]; then
  if legacy="$(kubectl -n "$NS" get deploy/nisshi-lake svc/nisshi-lake \
    --ignore-not-found -o name 2>"$WORK/legacy.err")"; then
    if [ -n "$legacy" ]; then
      bad "two-role layout found ($(printf '%s' "$legacy" | paste -sd, -)) -- run ./stop.sh first (keeps data) or ./stop.sh --purge"
    else
      ok "no deploy/svc nisshi-lake in $NS"
    fi
  else
    warn "deploy/svc nisshi-lake not readable ($(tail -1 "$WORK/legacy.err"))"
  fi
else
  skip "no Kubernetes API"
fi
# Data of the old lake broker in DB nisshi: only a note, the broker nisshi
# uses its own cluster mdm (skipped when the database is not readable).
if [ "$PG_UP" = 1 ] && clusters="$(nisshi_db_clusters 2>/dev/null)" &&
  printf '%s\n' "$clusters" | grep -qx mdm-lake; then
  note "DB nisshi still holds cluster mdm-lake of the two-role layout (broker nisshi uses cluster $NISSHI_CLUSTER_ID); ./stop.sh --purge drops it for a clean start."
fi

# --- 11. Ingress hosts ---------------------------------------------------------------------------------------
step "Ingress hosts"
if [ "$K8S" = 1 ]; then
  kubectl get ingress -A -o json 2>/dev/null >"$WORK/ing.json"
  for h in $(names_get kubernetes.hosts); do
    other="$(jq -r --arg h "$h" --arg ns "$NS" '.items[] | select(.metadata.namespace != $ns) |
      select([.spec.rules[]?.host] | index($h)) | .metadata.namespace + "/" + .metadata.name' \
      "$WORK/ing.json" 2>/dev/null | head -1)"
    if [ -z "$other" ]; then ok "$h free for $NS"
    else bad "$h already used by ingress $other"; fi
  done
else
  skip "no Kubernetes API"
fi

# --- 12. Nisshi image pin -----------------------------------------------------------------------------------------
step "Nisshi image pin"
if [ "$FROM_START" = 1 ]; then
  skip "resolved in step 3 of start.sh"
else
  # pin-images.sh --check resolves read-only and prints one finding per
  # line: WARNING: -> [WARN], ERROR: -> [FAIL], NOTE: and plain lines ->
  # [OK]. A non-zero exit without an ERROR: line turns its last plain line
  # into [FAIL].
  rc=0
  "$SSK_DIR/scripts/pin-images.sh" --check </dev/null >"$WORK/pin.out" 2>&1 || rc=$?
  failn=""
  if [ "$rc" != 0 ] && ! grep -Eq '^[[:space:]]*ERROR:' "$WORK/pin.out"; then
    failn="$(grep -nvE '^[[:space:]]*(WARNING:|ERROR:|$)' "$WORK/pin.out" | tail -1 | cut -d: -f1)"
    [ -n "$failn" ] || failn=none
  fi
  i=0; shown=0
  while IFS= read -r line || [ -n "$line" ]; do
    i=$((i + 1))
    line="${line#"${line%%[![:space:]]*}"}"
    msg="${line#*:}"; msg="${msg# }"
    case "$line" in
      "") continue ;;
      WARNING:*) warn "$msg" ;;
      ERROR:*) bad "$msg" ;;
      *)
        [ "${line#NOTE:}" = "$line" ] || line="$msg"
        if [ "$i" = "$failn" ]; then bad "$line"; else ok "$line"; fi
        ;;
    esac
    shown=$((shown + 1))
  done <"$WORK/pin.out"
  [ "$failn" != none ] || bad "scripts/pin-images.sh --check failed (exit $rc)"
  [ "$shown" -gt 0 ] || [ "$rc" != 0 ] || ok "scripts/pin-images.sh --check: image resolvable"
fi

# --- 13. Resources -------------------------------------------------------------------------------------------------
step "Node resources"
if [ "$K8S" = 1 ] && ! k8s_exists pod/nisshi-0; then
  node="$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)"
  kubectl get --raw "/api/v1/nodes/$node/proxy/stats/summary" >"$WORK/summary.json" 2>/dev/null || true
  mem="$(jq -r '.node.memory.availableBytes // empty' "$WORK/summary.json" 2>/dev/null)"
  fs="$(jq -r '.node.fs.availableBytes // empty' "$WORK/summary.json" 2>/dev/null)"
  gib=1073741824
  if [ -z "$mem" ]; then warn "node memory not readable"
  elif [ "$mem" -lt $((2 * gib)) ]; then bad "node $node has $((mem / 1048576)) MiB available memory, need >= 2 GiB (SSK requests 976 MiB, 1168 MiB while lake-maint runs)"
  elif [ "$mem" -lt $((3 * gib)) ]; then warn "node $node has $((mem / 1048576)) MiB available memory (< 3 GiB)"
  else ok "node $node: $((mem / 1048576)) MiB memory available"; fi
  if k8s_exists pvc/rustfs-data; then
    ok "PVC rustfs-data exists (no new volume)"
  elif [ -z "$fs" ]; then warn "node filesystem not readable"
  elif [ "$fs" -lt $((25 * gib)) ]; then bad "node $node has $((fs / gib)) GiB free disk, need >= 25 GiB (RustFS 20Gi)"
  else ok "node $node: $((fs / gib)) GiB disk available"; fi
elif [ "$K8S" = 1 ]; then
  skip "nisshi-0 already runs"
else
  skip "no Kubernetes API"
fi

# --- 14. Clock -------------------------------------------------------------------------------------------------------
step "Clock"
if [ "$SEMP_UP" = 1 ] && [ -n "${SEMP_DATE:-}" ]; then
  skew="$(python3 -c '
import sys, time
from email.utils import parsedate_to_datetime
print(abs(int(parsedate_to_datetime(sys.argv[1]).timestamp() - time.time())))
' "$SEMP_DATE" 2>/dev/null || true)"
  if [ -z "$skew" ]; then warn "broker clock not readable"
  elif [ "$skew" -gt 86400 ]; then bad "broker clock off by $skew s (Rancher Desktop clock wedge after sleep?)"
  elif [ "$skew" -gt 60 ]; then warn "broker clock off by $skew s"
  else ok "broker clock within $skew s of the Mac"; fi
else
  skip "SEMP not reachable"
fi

# --- Hints ------------------------------------------------------------------------------------------------------------
echo "== Hints"
if [ "$SEMP_UP" = 1 ]; then
  printf '<rpc><show><version/></show></rpc>' >"$WORK/v1.xml"
  SEMP_CTYPE=text/xml semp POST /SEMP "$WORK/v1.xml"
  ver="$(printf '%s' "$SEMP_BODY" | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
  if [ -z "$ver" ]; then warn "solace-1 version not readable"
  elif [ "$ver" = "$SOLACE_TESTED_VERSION" ]; then ok "solace-1 version $ver (tested)"
  else warn "solace-1 version $ver, tested with $SOLACE_TESTED_VERSION"; fi
  semp GET "/SEMP/v2/monitor/dmrClusters/cluster-solace-1/links/solace-2"
  if [ "$SEMP_CODE" = 200 ]; then
    up="$(printf '%s' "$SEMP_BODY" | jq -r '.data.up // false')"
    # The link object has no depth; its channel for VPN default names the
    # link queue (#cluster:...), whose depth is collections.msgs.count
    # (only present without ?select).
    qd=n/a
    semp GET "/SEMP/v2/monitor/dmrClusters/cluster-solace-1/links/solace-2/channels/$(urlenc "$VPN")?select=queueName"
    lq="$(printf '%s' "$SEMP_BODY" | jq -r '.data.queueName // empty' 2>/dev/null || true)"
    if [ -n "$lq" ]; then
      semp GET "/SEMP/v2/monitor/msgVpns/$(urlenc "$VPN")/queues/$(urlenc "$lq")"
      [ "$SEMP_CODE" != 200 ] ||
        qd="$(printf '%s' "$SEMP_BODY" | jq -r '.collections.msgs.count // "n/a"' 2>/dev/null || echo n/a)"
    fi
    if [ "$up" = true ]; then ok "DMR link cluster-solace-1/solace-2 up (link queue $qd msgs)"
    else warn "DMR link cluster-solace-1/solace-2 down (event mesh owns it; not fixed here)"; fi
  else
    warn "DMR link cluster-solace-1/solace-2 not readable (HTTP $SEMP_CODE)"
  fi
  if semp_creds2 2>/dev/null; then
    SEMP_TARGET=2 semp GET "/SEMP/v2/monitor/msgVpns/$VPN/queues/q"
    if [ "$SEMP_CODE" = 200 ]; then
      qd="$(printf '%s' "$SEMP_BODY" | jq -r '.collections.msgs.count // .data.spooledMsgCount // "n/a"')"
      ok "queue q on solace-2: $qd messages (DMR copies of VPN default, decision 2)"
    else
      warn "queue q on solace-2 not readable (HTTP $SEMP_CODE)"
    fi
  fi
fi
if docker info >/dev/null 2>&1; then
  for c in otel-collector event-generator event-consumer; do
    st="$(docker container inspect -f '{{.State.Status}}' "$c" 2>/dev/null || true)"
    [ -z "$st" ] || ok "container $c: $st (event mesh; never started from here)"
  done
fi
if "$SSK_DIR/scripts/hosts.sh" --check; then
  ok "/etc/hosts maps kafka.solace.lab and lake.solace.lab"
else
  warn "/etc/hosts line missing -- ./start.sh adds it from a terminal, or run: $HOSTS_ADD_CMD"
fi

echo "== Result: $PASS ok, $FIXED fixed, $WARNED warned, $FAILED failed"
if [ "$FAILED" -eq 0 ]; then
  echo "READY -- the SSK infrastructure can be deployed (./start.sh)."
  exit 0
fi
echo "NOT READY -- resolve the [FAIL] items above."
exit 1
