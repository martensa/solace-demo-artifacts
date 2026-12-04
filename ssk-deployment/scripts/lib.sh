#!/bin/bash
# shellcheck disable=SC2034 # a library: its callers and the envsubst templates use what it sets
# =============================================================
# lib.sh -- shared helpers of the ssk-deployment scripts (start.sh,
# stop.sh, scripts/build-images.sh, scripts/smoke.sh). Source it; the
# caller sets its own `set -euo pipefail`. Written for the bash 3.2 of
# macOS (no associative arrays, no mapfile).
# =============================================================
# Paths and fixed names
#   SSK_DIR REPO_DIR EMD_DIR EMD_TFVARS   paths, from BASH_SOURCE
#   NS KCTX FIELD_MANAGER PART_OF_LABEL   namespace, kube context, SSA
#   HOSTS_MARKER SSK_HOSTS SSK_HOSTS_LINE the /etc/hosts line
#   HOSTS_ADD_CMD HOSTS_REMOVE_CMD        its sudo commands (printed)
#   PG_CONTAINER PG_DB PG_ROLE            lab Postgres container, DB, role
#   PG_DATA_VOLUME                        its compose volume (never touched)
#   SSK_STS SSK_POD SSK_IP SSK_BOOTSTRAP  the broker (StatefulSet ssk)
#   SSK_DNS_BOOTSTRAP                     its in-cluster bootstrap
#   VPN                                   Message VPN ssk on solace-2
#   SSK_TOPICS_RAW SSK_TOPIC_LAKE DELTA_DATABASE  smoke topics, lake DB
#   OTEL_CONTAINER OTLP_HEALTH_URL        event-mesh collector (checked only)
#   DOCKER_HOST                           Rancher Desktop socket, when unset
# Output (no colours)
#   step TITLE   "== n/N TITLE" (globals STEP, TOTAL)
#   info MSG     three-space indented detail line
#   note MSG     "NOTE: MSG"
#   warn MSG     "WARNING: MSG" on stderr, also collected in WARN_LIST and
#                appended to $SSK_WARN_FILE when a parent script set it
#   die MSG      "ERROR: MSG" on stderr, exit 1
#   indent       filter: indent stdin by three spaces
# Guards
#   no_xtrace    refuse `set -x` (secrets would be traced)
#   need_cmd CMD...  die when a CLI is missing
#   require_lab_context  context rancher-desktop and API reachable; pins
#                the context for the run ($WORK/kube-pin.yaml first in
#                KUBECONFIG, HELM_KUBECONTEXT)
#   docker_ok    docker daemon reachable
#   work_init    WORK = new mode-700 temp dir; EXIT trap on_exit
#   lock_acquire one start.sh, stop.sh or smoke.sh at a time (lock dir + pid;
#                a stale lock is taken over under $LOCK_DIR.takeover)
# Settings
#   load_defaults      source defaults.env, check that every key is set; sets
#                      RUSTFS_IMAGE and the fixed SSK_MIRROR_REPO
#                      ($REGISTRY/ssk/ssk)
#   validate_tunables  die on a broker tunable outside its range
# SEMP (solace-2 only; URL and login read at runtime; the login is never
# printed or copied)
#   semp_creds   SEMP_URL SEMP_USER SEMP_PASS from the event-mesh tfvars
#   semp METHOD PATH [BODYFILE]  sets SEMP_CODE, SEMP_BODY, SEMP_DATE
#   semp_missing / semp_err / semp_ok_or_die / semp_delete PATH WHAT
#   urlenc NAME  percent-encode one path segment (# -> %23)
#   semp_list PATH SELECT  every .data[] object (paged), one JSON per line
#   bridge_usage "<used> <max>" Kafka bridges of solace-2, VPN ssk excluded
# Postgres (compose container postgres, docker exec only, SQL on stdin)
#   psql_admin pg_running pg_wait_ready pg_ensure pg_exists pg_drop
# Secrets
#   ensure_pg_secret   Secret ssk-pg with a 48-hex password (never rotated)
#   secret_value NAME KEY   decoded value on stdout, for pipes only
#   secret_sha NAME    16 hex of sha256 over the Secret data
# Kubernetes
#   kapply FILE...  k8s_exists KIND/NAME
#   apply_secret NAME ENVFILE [COMPONENT]  cm_from_files NAME LABELS FILE...
#   wait_ns_bootstrap  wait_rollout KIND/NAME SECONDS  wait_job NAME SECONDS
#   kick_crashloop SELECTOR KIND/NAME  kick_stale_pod STS POD
#   dry_run_check LABEL FILE
#   RENDER_VARS  render_one SRC DST LIST  render_all (into $WORK/k8s)
# Broker
#   ssk_cli ARGS...  topic_list  ensure_topic NAME raw|lake
# Images and registry
#   node_arch  is_mirror_ref REF  resolve_ssk_image
#   registry_purge REPO [KEEP_TAG...]  (sets REG_DELETED)
# Hosts
#   hosts_ok [FILE]  hosts_marker_present  hosts_add  hosts_remove
# Terraform (root terraform/, local state)
#   tf ARGS...  tf_init  tf_state_has ADDRESS  tf_files_remove
#   tf_files_present
# Preflight (start.sh step 2)
#   preflight    read-only checks, every failure with its fix
# Misc
#   now_ms  elapsed_since T0  on_exit
# =============================================================

# --- Paths and fixed names -----------------------------------------------
SSK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$SSK_DIR/.." && pwd)"
EMD_DIR="$REPO_DIR/event-mesh-deployment"
EMD_TFVARS="$EMD_DIR/terraform/terraform.tfvars"
NS=ssk-solace-lab
KCTX=rancher-desktop
FIELD_MANAGER=ssk-deployment
PART_OF_LABEL="app.kubernetes.io/part-of=ssk-deployment"
HOSTS_MARKER="# ssk-deployment"
SSK_HOSTS="kafka.solace.lab lake.solace.lab"
SSK_HOSTS_LINE="127.0.0.1 $SSK_HOSTS $HOSTS_MARKER"
# Printed for the user (the scripts run them only from a terminal). The
# leading \n keeps the line off a last line without a final newline.
HOSTS_ADD_CMD="printf '\\n%s\\n' '$SSK_HOSTS_LINE' | sudo tee -a /etc/hosts"
HOSTS_REMOVE_CMD="sudo sed -i '' '/$HOSTS_MARKER\$/d' /etc/hosts"
PG_CONTAINER=postgres
# The named volume of the compose project postgres that holds the lab
# Postgres data (mounted at /var/lib/postgresql). Shared: SSK never
# removes or changes it.
PG_DATA_VOLUME=postgres_postgresql
PG_DB=ssk
PG_ROLE=ssk
# The one broker: StatefulSet and Service ssk, pod ssk-0. Its fixed
# ClusterIP is also its advertised listener and the target of the Kafka
# sender to-ssk on solace-2.
SSK_STS=ssk
SSK_POD=ssk-0
SSK_IP=10.43.0.92
SSK_BOOTSTRAP="$SSK_IP:9092"
SSK_DNS_BOOTSTRAP="ssk.$NS.svc.cluster.local:9092"
VPN=ssk
SSK_TOPICS_RAW="smoke.in.v1 smoke.out.v1"
SSK_TOPIC_LAKE=smoke.lake.v1
DELTA_DATABASE=ssk
# The event-mesh OTel collector (compose container): SSK only checks it,
# it never starts, stops or reconfigures it.
OTEL_CONTAINER=otel-collector
OTLP_HEALTH_URL=http://127.0.0.1:13133/

# Run as your own user, never as root ("sudo ./start.sh"): the scripts
# call sudo themselves, for the /etc/hosts line only. As root they would
# miss your keychain docker login, take another lock than your own runs
# and leave root-owned Terraform files behind.
if [ "$(id -u)" = 0 ]; then
  echo "ERROR: do not run this as root or with sudo; run it as your own user in a terminal (it asks for sudo itself, only for the /etc/hosts line)." >&2
  exit 1
fi

# Lab rule: docker goes through the Rancher Desktop socket.
if [ -z "${DOCKER_HOST:-}" ] && [ -S "$HOME/.rd/docker.sock" ]; then
  export DOCKER_HOST="unix://$HOME/.rd/docker.sock"
fi

STEP=${STEP:-0}
TOTAL=${TOTAL:-0}
WARN_LIST=""
WORK=""
# The lock lives in your per-user temp directory (mode 700), which does
# not depend on the environment: TMPDIR is unset over SSH and can be
# overridden, and two runs with two locks would not exclude each other.
LOCK_DIR="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
LOCK_DIR="${LOCK_DIR:-${TMPDIR:-/tmp}}"
LOCK_DIR="${LOCK_DIR%/}/ssk-deployment.lock"
LOCK_HELD=0
LOCK_SUBSHELL=0
LOCK_TAKEOVER=0
SEMP_URL=""
SEMP_USER=""
SEMP_PASS=""
SEMP_CODE=""
SEMP_BODY=""
SEMP_DATE=""
SOLACE_DATE=""
REG_CODE=""
REG_TAGS=""
REG_DELETED=0
RUN_IMAGE=""
RUN_REV=""
TOPICS=""
COLLECTOR_STATE="not checked"
HOSTS_STATE="not checked"

# --- Output ---------------------------------------------------------------
step() { STEP=$((STEP + 1)); echo "== $STEP/$TOTAL $1"; }
info() { echo "   $*"; }
note() { echo "NOTE: $*"; }
warn() {
  echo "WARNING: $*" >&2
  WARN_LIST="${WARN_LIST}   - $*
"
  # A child script (build-images.sh, run by start.sh) has its own
  # WARN_LIST; the parent names a file in SSK_WARN_FILE and adds its lines
  # to the summary (one line per warning).
  if [ -n "${SSK_WARN_FILE:-}" ]; then
    printf '%s\n' "$*" | tr '\n' ' ' >>"$SSK_WARN_FILE" 2>/dev/null &&
      printf '\n' >>"$SSK_WARN_FILE" 2>/dev/null || true
  fi
}
die() { echo "ERROR: $*" >&2; exit 1; }
indent() { sed 's/^/   /'; }

# --- Guards ---------------------------------------------------------------
need_cmd() {
  local c f
  for c in "$@"; do
    case "$c" in
      envsubst) f="gettext" ;;
      terraform) f="hashicorp/tap/terraform" ;;
      shasum) f="perl" ;;
      timeout) f="coreutils" ;;
      *) f="$c" ;;
    esac
    command -v "$c" >/dev/null 2>&1 || die "$c not found in PATH (brew install $f)."
  done
}

no_xtrace() {
  case "$-" in
    *x*) die "refusing to run with 'set -x' (secrets would be traced)." ;;
  esac
}

require_lab_context() {
  local ctx
  ctx="$(kubectl config current-context 2>/dev/null || true)"
  [ "$ctx" = "$KCTX" ] ||
    die "kube context is '${ctx:-none}', expected '$KCTX' (kubectl config use-context $KCTX)."
  # Pin the context for the whole run. Of several kubeconfig files the
  # first one that sets current-context wins, so a context switch in
  # another terminal (it writes ~/.kube/config) cannot redirect a later
  # kubectl or helm call of this run, also through timeout and in the
  # child scripts. The pin file holds no credentials: clusters and users
  # still come from the kubeconfig of the user.
  { [ -n "$WORK" ] && [ -d "$WORK" ]; } || die "require_lab_context: work_init must run first."
  printf 'apiVersion: v1\nkind: Config\ncurrent-context: %s\n' "$KCTX" >"$WORK/kube-pin.yaml"
  export KUBECONFIG="$WORK/kube-pin.yaml:${KUBECONFIG:-$HOME/.kube/config}"
  export HELM_KUBECONTEXT="$KCTX"
  kubectl cluster-info --request-timeout=10s >/dev/null 2>&1 ||
    die "Kubernetes API not reachable (is Rancher Desktop running?)."
}

docker_ok() {
  docker info >/dev/null 2>&1 ||
    die "docker daemon not reachable via ${DOCKER_HOST:-the default socket} (is Rancher Desktop running?)."
}

work_init() {
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/ssk.XXXXXX")"
  chmod 700 "$WORK"
  trap on_exit EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# One start.sh, stop.sh or smoke.sh at a time: mkdir is atomic, the pid
# file names the holder. A lock whose holder no longer runs one of the
# scripts (a killed run, a reused pid) is stale and taken over, under a
# second lock ($LOCK_DIR.takeover) and only while it still names that
# holder: two runs that find the same stale lock never both get it. A
# script started by the holder (smoke.sh run by start.sh) shares the
# holder's lock.
_lock_pid() { cat "$LOCK_DIR/pid" 2>/dev/null || true; }

_lock_live() {   # _lock_live PID -> 0 when PID runs start.sh, stop.sh or smoke.sh
  local cmd
  case "$1" in '' | *[!0-9]*) return 1 ;; esac
  kill -0 "$1" 2>/dev/null || return 1
  cmd="$(ps -p "$1" -o command= 2>/dev/null || true)"
  case "$cmd" in
    *start.sh* | *stop.sh* | *smoke.sh*) return 0 ;;
  esac
  return 1
}

lock_acquire() {
  local i pid
  if [ -n "${SSK_LOCK_PID:-}" ] && [ "$(_lock_pid)" = "$SSK_LOCK_PID" ] &&
    _lock_live "$SSK_LOCK_PID"; then
    return 0
  fi
  for i in 1 2 3; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      echo "$$" >"$LOCK_DIR/pid"
      LOCK_HELD=1
      LOCK_SUBSHELL="$BASH_SUBSHELL"
      SSK_LOCK_PID=$$
      export SSK_LOCK_PID
      return 0
    fi
    pid="$(_lock_pid)"
    if [ -z "$pid" ]; then
      sleep 1   # the holder may not have written its pid yet
      pid="$(_lock_pid)"
    fi
    if _lock_live "$pid"; then
      die "another start.sh, stop.sh or smoke.sh is running (pid $pid, lock $LOCK_DIR) -- wait for it to finish."
    fi
    # Stale. Another run may take it over at the same time and hold a
    # fresh lock by now: remove it only under the takeover lock, and only
    # while it still names the same holder (never an empty pid, which a
    # fresh lock also has for a moment).
    if mkdir "$LOCK_DIR.takeover" 2>/dev/null; then
      LOCK_TAKEOVER=1
      if [ -n "$pid" ] && [ "$(_lock_pid)" = "$pid" ]; then
        rm -rf "$LOCK_DIR"
      fi
      rmdir "$LOCK_DIR.takeover" 2>/dev/null || true
      LOCK_TAKEOVER=0
    else
      sleep 1   # another run takes it over right now: look again
    fi
  done
  die "could not take the lock $LOCK_DIR (remove it and $LOCK_DIR.takeover if no start.sh, stop.sh or smoke.sh runs)."
}

lock_release() {
  [ "$LOCK_HELD" = 1 ] && [ "$BASH_SUBSHELL" = "$LOCK_SUBSHELL" ] || return 0
  if [ "$(_lock_pid)" = "$$" ]; then
    rm -rf "$LOCK_DIR"
  fi
  LOCK_HELD=0
}

# --- Settings -------------------------------------------------------------
DEFAULT_KEYS="SSK_SOURCE_REPO SSK_SOURCE_TAG RUSTFS_CHART_REPO RUSTFS_CHART_VERSION RUSTFS_CHART_SHA256 RUSTFS_IMAGE_REPO RUSTFS_IMAGE_TAG BUSYBOX_IMAGE_REPO BUSYBOX_IMAGE_TAG KAFBAT_IMAGE REGISTRY LAKE_MAINT_VERSION KCAT_VERSION PYTHON_BASE_IMAGE ALPINE_BASE_IMAGE SSK_MAINTENANCE_INTERVAL SSK_POOL_MAX_SIZE SSK_PRODUCE_DECODED_BYTES LAKE_MAINT_SCHEDULE SOLACE_TESTED_VERSION"

load_defaults() {
  local k
  [ -f "$SSK_DIR/defaults.env" ] || die "defaults.env missing in $SSK_DIR."
  # shellcheck source=../defaults.env
  . "$SSK_DIR/defaults.env"
  for k in $DEFAULT_KEYS; do
    [ -n "${!k:-}" ] || die "defaults.env: $k is missing or empty."
  done
  RUSTFS_IMAGE="$RUSTFS_IMAGE_REPO:$RUSTFS_IMAGE_TAG"
  # The broker copy: a fixed name (stop.sh empties this repository), set
  # here because REGISTRY comes from defaults.env.
  SSK_MIRROR_REPO="$REGISTRY/ssk/ssk"
}

validate_tunables() {
  local n u secs b
  # The broker refuses to start on a maintenance interval without a unit,
  # of zero or above 365 days, and on a pool size outside 2..262143.
  grep -Eq '^[1-9][0-9]{0,8}(s|m|h|d)$' <<<"$SSK_MAINTENANCE_INTERVAL" ||
    die "SSK_MAINTENANCE_INTERVAL must look like 30m or 1h (non-zero, at most 365d)."
  n="${SSK_MAINTENANCE_INTERVAL%?}"
  u="${SSK_MAINTENANCE_INTERVAL#"$n"}"
  case "$u" in
    s) secs=$n ;;
    m) secs=$((n * 60)) ;;
    h) secs=$((n * 3600)) ;;
    d) secs=$((n * 86400)) ;;
  esac
  [ "$secs" -le $((365 * 86400)) ] ||
    die "SSK_MAINTENANCE_INTERVAL must be at most 365d (the broker refuses to start above)."
  grep -Eq '^[1-9][0-9]{0,5}$' <<<"$SSK_POOL_MAX_SIZE" &&
    [ "$SSK_POOL_MAX_SIZE" -ge 2 ] && [ "$SSK_POOL_MAX_SIZE" -le 262143 ] ||
    die "SSK_POOL_MAX_SIZE must be an integer from 2 to 262143 (the broker's range)."
  # Decoded produce budget (env PRODUCE_DECODED_BYTES): the broker takes
  # any positive value; its own default is above the pod memory limit.
  b="$SSK_PRODUCE_DECODED_BYTES"
  grep -Eq '^[1-9][0-9]{0,9}$' <<<"$b" &&
    [ "$b" -ge 16777216 ] && [ "$b" -le 4294967296 ] ||
    die "SSK_PRODUCE_DECODED_BYTES must be an integer from 16777216 (16 MiB) to 4294967296 (4 GiB)."
  [ "$b" -le 805306368 ] ||
    warn "SSK_PRODUCE_DECODED_BYTES=$b is above 768 MiB: decoded produce batches may exceed the memory limit of pod $SSK_POD (1Gi)."
  [ "$(printf '%s' "$LAKE_MAINT_SCHEDULE" | awk '{print NF}')" = 5 ] ||
    die "LAKE_MAINT_SCHEDULE must be a five-field cron expression."
}

# --- SEMP (solace-2) ---------------------------------------------------------
# _tfvar FILE KEY -> value on stdout. Callers never print or copy the SEMP
# login (solace_2_username, solace_2_password); the URL (solace_2_url) is
# no secret and may appear in messages.
_tfvar() {
  python3 -I -c '
import re, sys
pat = re.compile(r"^\s*" + re.escape(sys.argv[2]) + r"\s*=\s*\"?([^\"\n]*)\"?\s*$")
for line in open(sys.argv[1]):
    m = pat.match(line)
    if m:
        print(m.group(1))
        break
' "$1" "$2"
}

# _semp_creds_read: 1 when the tfvars or a key is missing (no message).
_semp_creds_read() {
  [ -f "$EMD_TFVARS" ] || return 1
  SEMP_URL="$(_tfvar "$EMD_TFVARS" solace_2_url)" || return 1
  SEMP_USER="$(_tfvar "$EMD_TFVARS" solace_2_username)" || return 1
  SEMP_PASS="$(_tfvar "$EMD_TFVARS" solace_2_password)" || return 1
  SEMP_URL="${SEMP_URL%/}"
  [ -n "$SEMP_URL" ] && [ -n "$SEMP_USER" ] && [ -n "$SEMP_PASS" ]
}

semp_creds() {
  [ -f "$EMD_TFVARS" ] ||
    die "the event mesh is not deployed (event-mesh-deployment/terraform/terraform.tfvars missing)."
  _semp_creds_read ||
    die "solace_2_url/_username/_password not found in the event-mesh tfvars."
}

_curl_user_cfg() {   # curl config line "user = ..." with escaped quotes
  local u="$1" p="$2"
  u="${u//\\/\\\\}"; u="${u//\"/\\\"}"
  p="${p//\\/\\\\}"; p="${p//\"/\\\"}"
  printf 'user = "%s:%s"\n' "$u" "$p"
}

# semp METHOD PATH [BODYFILE] -- SEMP_CTYPE overrides the content type
# (SEMP v1 takes XML). The credentials reach curl only through --config.
# No response header goes to disk (SEMP answers with session cookies):
# curl hands over only the code and the Date header (curl 7.84 or later).
semp() {
  local m="$1" p="$2" b="${3:-}" out r=""
  [ -n "$WORK" ] || die "semp: work_init must run first."
  out="$WORK/semp.body"
  : >"$out"
  if [ -n "$b" ]; then
    r="$(curl -s -m 10 -X "$m" \
      --config <(_curl_user_cfg "$SEMP_USER" "$SEMP_PASS") \
      -H "Content-Type: ${SEMP_CTYPE:-application/json}" \
      --data-binary "@$b" -o "$out" -w '%{http_code} %header{date}' \
      "$SEMP_URL$p" 2>/dev/null)" || true
  else
    r="$(curl -s -m 10 -X "$m" \
      --config <(_curl_user_cfg "$SEMP_USER" "$SEMP_PASS") \
      -o "$out" -w '%{http_code} %header{date}' \
      "$SEMP_URL$p" 2>/dev/null)" || true
  fi
  SEMP_CODE="${r%% *}"
  case "$SEMP_CODE" in [0-9][0-9][0-9]) ;; *) SEMP_CODE=000 ;; esac
  SEMP_DATE=""
  case "$r" in *" "*) SEMP_DATE="${r#* }" ;; esac
  SEMP_BODY="$(cat "$out" 2>/dev/null || true)"
}

semp_missing() {   # the last answer says: no such object
  [ "$SEMP_CODE" = 404 ] && return 0
  [ "$SEMP_CODE" = 400 ] &&
    printf '%s' "$SEMP_BODY" | jq -e '.meta.error.status == "NOT_FOUND"' >/dev/null 2>&1
}

semp_err() {
  printf '%s' "$SEMP_BODY" |
    jq -r '(.meta.error.status // "") + " " + (.meta.error.description // "")' 2>/dev/null |
    head -c 300 || true
}

semp_ok_or_die() {
  case "$SEMP_CODE" in
    000) die "SEMP of solace-2 not reachable (start the brokers: docker start solace-1 solace-2)." ;;
    401 | 403) die "SEMP of solace-2 rejected the credentials from the event-mesh tfvars (HTTP $SEMP_CODE)." ;;
    5??) die "SEMP of solace-2 answered HTTP $SEMP_CODE: $(semp_err)" ;;
  esac
}

semp_delete() {   # semp_delete PATH WHAT -- 0 deleted or already gone
  semp DELETE "$1"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    info "deleted $2"
    return 0
  fi
  semp_missing && return 0
  warn "SEMP DELETE of $2 answered HTTP $SEMP_CODE: $(semp_err)"
  return 1
}

urlenc() {
  python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

semp_list() {   # semp_list PATH SELECT -> one JSON object per line
  local path="$1" sel="$2" next sep
  case "$path" in *\?*) sep='&' ;; *) sep='?' ;; esac
  path="${path}${sep}count=100&select=$sel"
  while [ -n "$path" ]; do
    semp GET "$path"
    semp_ok_or_die
    [ "$SEMP_CODE" = 200 ] || return 1
    printf '%s' "$SEMP_BODY" | jq -c '.data[]?'
    next="$(printf '%s' "$SEMP_BODY" | jq -r '.meta.paging.nextPageUri // empty')"
    if [ -n "$next" ]; then
      path="/SEMP/${next#*/SEMP/}"
    else
      path=""
    fi
  done
}

# Kafka senders plus receivers of every VPN on solace-2 except VPN ssk,
# against the broker limit. SSK needs two free bridges (to-ssk, from-ssk).
bridge_usage() {   # -> "<used> <max>"; 1 when it cannot be read
  local max vpn v used=0 n
  semp GET "/SEMP/v2/monitor?select=maxKafkaBridgeCount"
  [ "$SEMP_CODE" = 200 ] || return 1
  max="$(printf '%s' "$SEMP_BODY" | jq -r '.data.maxKafkaBridgeCount // empty' 2>/dev/null || true)"
  case "$max" in '' | *[!0-9]*) return 1 ;; esac
  semp_list /SEMP/v2/config/msgVpns msgVpnName >"$WORK/bridge-vpns.json" || return 1
  jq -r '.msgVpnName' "$WORK/bridge-vpns.json" >"$WORK/bridge-vpns.txt" || return 1
  while IFS= read -r vpn <&3; do
    [ -n "$vpn" ] && [ "$vpn" != "$VPN" ] || continue
    v="$(urlenc "$vpn")"
    semp_list "/SEMP/v2/config/msgVpns/$v/kafkaSenders" kafkaSenderName >"$WORK/bridges.json" || return 1
    n="$(grep -c . "$WORK/bridges.json" || true)"
    used=$((used + n))
    semp_list "/SEMP/v2/config/msgVpns/$v/kafkaReceivers" kafkaReceiverName >"$WORK/bridges.json" || return 1
    n="$(grep -c . "$WORK/bridges.json" || true)"
    used=$((used + n))
  done 3<"$WORK/bridge-vpns.txt"
  echo "$used $max"
}

# --- Postgres ---------------------------------------------------------------
psql_admin() {   # psql as postgres on DB postgres; SQL on stdin only
  docker exec -i "$PG_CONTAINER" psql -X -q -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"
}

pg_running() {
  [ "$(docker container inspect -f '{{.State.Running}}' "$PG_CONTAINER" 2>/dev/null || true)" = true ]
}

pg_wait_ready() {   # up to 60 s
  local i
  for i in $(seq 1 30); do
    if docker exec "$PG_CONTAINER" pg_isready -q -U postgres >/dev/null 2>&1; then
      return 0
    fi
    [ "$i" = 30 ] || sleep 2
  done
  return 1
}

pg_exists() {   # -> "<databases named PG_DB> <roles named PG_ROLE>", e.g. "0 0"
  printf '%s\n' "SELECT (SELECT count(*) FROM pg_database WHERE datname = '$PG_DB') || ' ' || (SELECT count(*) FROM pg_roles WHERE rolname = '$PG_ROLE');" |
    psql_admin -At
}

_pg_fill_password() {   # stdin: the password; stdout: FILE with @PW@ replaced
  python3 -I -c '
import re, sys
pw = sys.stdin.read().strip()
if not re.fullmatch(r"[0-9a-f]{48}", pw):
    sys.exit("the password in Secret ssk-pg is not 48 hex characters")
sys.stdout.write(open(sys.argv[1]).read().replace("@PW@", pw))
' "$1"
}

# Role and database ssk for the broker (its Kafka log, PostgreSQL engine).
# Creates what is missing and sets the role password from Secret ssk-pg on
# every run. The password travels Secret -> python -> psql on stdin only;
# statement logging is off for this session (also for failing statements)
# and psql prints no statement context, so it never reaches a log.
pg_ensure() {
  local before
  pg_running || die "container $PG_CONTAINER is not running (docker start $PG_CONTAINER)."
  pg_wait_ready || die "Postgres in container $PG_CONTAINER not ready after 60 s (docker logs $PG_CONTAINER)."
  before="$(pg_exists)" || die "cannot query Postgres in container $PG_CONTAINER."
  cat >"$WORK/pg-ensure.sql" <<SQL
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SET log_min_error_statement = panic;
SELECT 'CREATE ROLE $PG_ROLE LOGIN'
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$PG_ROLE')\gexec
ALTER ROLE $PG_ROLE WITH LOGIN PASSWORD '@PW@';
SELECT 'CREATE DATABASE $PG_DB OWNER $PG_ROLE'
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = '$PG_DB')\gexec
REVOKE CONNECT ON DATABASE $PG_DB FROM PUBLIC;
GRANT CONNECT ON DATABASE $PG_DB TO $PG_ROLE;
SQL
  secret_value ssk-pg password | _pg_fill_password "$WORK/pg-ensure.sql" |
    psql_admin -v VERBOSITY=terse >/dev/null ||
    die "could not create or update role $PG_ROLE and database $PG_DB in container $PG_CONTAINER."
  rm -f "$WORK/pg-ensure.sql"
  case "$before" in
    *" 1") info "role $PG_ROLE: present (password set from Secret ssk-pg)" ;;
    *) info "role $PG_ROLE: created" ;;
  esac
  case "$before" in
    "1 "*) info "database $PG_DB: present" ;;
    *) info "database $PG_DB: created" ;;
  esac
}

pg_drop() {   # 0 = database and role verified gone
  printf '%s\n' "DROP DATABASE IF EXISTS $PG_DB WITH (FORCE);" "DROP ROLE IF EXISTS $PG_ROLE;" |
    psql_admin >/dev/null || return 1
  [ "$(pg_exists 2>/dev/null || true)" = "0 0" ]
}

# --- Secrets ------------------------------------------------------------------
secret_value() {   # secret_value NAME KEY -> decoded value on stdout (pipes only)
  kubectl -n "$NS" get secret "$1" -o json --request-timeout=10s |
    jq -je --arg k "$2" '.data[$k] // empty | @base64d'
}

secret_sha() {   # secret_sha NAME -> 16 hex of sha256 over the Secret data
  kubectl -n "$NS" get secret "$1" -o json --request-timeout=10s |
    jq -cS '.data' | shasum -a 256 | cut -c1-16
}

# The only generated secret: the password of role ssk, 48 hex, kept only in
# Secret ssk-pg. A valid one is never rotated; a missing or invalid one is
# replaced (pg_ensure then sets the role password from it).
ensure_pg_secret() {
  local state
  state="$(kubectl -n "$NS" get secret ssk-pg --ignore-not-found -o json --request-timeout=10s |
    jq -r 'if ((.data.password // "") | @base64d | test("^[0-9a-f]{48}$")) then "valid" else "invalid" end')" ||
    die "cannot read Secret ssk-pg in namespace $NS."
  case "$state" in
    valid) info "secret/ssk-pg: present (password kept)"; return 0 ;;
    invalid) note "secret/ssk-pg holds no valid password -- a new one is generated." ;;
  esac
  (umask 077 && { printf 'password='; openssl rand -hex 24; } >"$WORK/ssk-pg.secret")
  grep -Eq '^password=[0-9a-f]{48}$' "$WORK/ssk-pg.secret" ||
    { rm -f "$WORK/ssk-pg.secret"; die "openssl rand did not return 48 hex characters."; }
  apply_secret ssk-pg "$WORK/ssk-pg.secret" broker
  rm -f "$WORK/ssk-pg.secret"
}

# --- Kubernetes -----------------------------------------------------------------
kapply() {   # kapply FILE... -- server-side apply with the SSK field manager
  local f
  for f in "$@"; do
    if ! kubectl apply --server-side --field-manager="$FIELD_MANAGER" --force-conflicts \
      -f "$f" >"$WORK/kapply.out" 2>&1; then
      indent <"$WORK/kapply.out"
      die "kubectl apply of $(basename "$f") failed (see above)."
    fi
    indent <"$WORK/kapply.out"
  done
}

k8s_exists() { kubectl -n "$NS" get "$1" --request-timeout=10s >/dev/null 2>&1; }

_labels_json() {   # "k=v,k=v" -> JSON object
  jq -cn --arg s "$1" '$s | split(",") | map(select(length > 0) | split("=") |
    {(.[0]): (.[1:] | join("="))}) | add // {}'
}

_rv() { kubectl -n "$NS" get "$1" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true; }

# apply_secret NAME ENVFILE [COMPONENT] -- the values stay in the file
# (mode 600, in $WORK) and in pipes, never in argv.
apply_secret() {
  local name="$1" f="$2" before after labels
  labels="$(_labels_json "$PART_OF_LABEL,app.kubernetes.io/name=$name,app.kubernetes.io/component=${3:-platform}")"
  before="$(_rv "secret/$name")"
  kubectl -n "$NS" create secret generic "$name" --from-env-file="$f" \
    --dry-run=client -o json |
    jq --argjson l "$labels" '.metadata.labels = ((.metadata.labels // {}) + $l)' |
    kubectl apply --server-side --field-manager="$FIELD_MANAGER" --force-conflicts -f - >/dev/null ||
    die "could not apply Secret $name."
  after="$(_rv "secret/$name")"
  if [ -z "$before" ]; then
    info "secret/$name: created"
  elif [ "$before" != "$after" ]; then
    info "secret/$name: changed"
  else
    info "secret/$name: unchanged"
  fi
}

# cm_from_files NAME LABELS FILE... -- LABELS ("k=v,k=v", may be empty)
# come on top of the part-of and name labels.
cm_from_files() {
  local name="$1" labels before after f
  local args=()
  labels="$(_labels_json "$PART_OF_LABEL,app.kubernetes.io/name=$name${2:+,$2}")"
  shift 2
  [ $# -gt 0 ] || die "cm_from_files $name: no files."
  for f in "$@"; do args+=("--from-file=$f"); done
  before="$(_rv "configmap/$name")"
  kubectl -n "$NS" create configmap "$name" "${args[@]}" --dry-run=client -o json |
    jq --argjson l "$labels" '.metadata.labels = ((.metadata.labels // {}) + $l)' |
    kubectl apply --server-side --field-manager="$FIELD_MANAGER" --force-conflicts -f - >/dev/null ||
    die "could not apply ConfigMap $name."
  after="$(_rv "configmap/$name")"
  if [ -z "$before" ]; then
    info "configmap/$name: created"
  elif [ "$before" != "$after" ]; then
    info "configmap/$name: changed"
  else
    info "configmap/$name: unchanged"
  fi
}

# The lab platform fills every new namespace: Kyverno generates the pull
# Secret, trust-manager the CA bundle ConfigMap.
wait_ns_bootstrap() {
  local i missing
  for i in $(seq 1 30); do
    missing=""
    k8s_exists secret/registry-pull-secret || missing="secret/registry-pull-secret (Kyverno generate)"
    k8s_exists configmap/solace-lab-ca-trust-bundle ||
      missing="${missing:+$missing, }configmap/solace-lab-ca-trust-bundle (trust-manager)"
    [ -z "$missing" ] && return 0
    sleep 2
  done
  die "namespace $NS not bootstrapped after 60 s: missing $missing. Check Kyverno and trust-manager (solace-lab-infrastructure)."
}

wait_rollout() {   # wait_rollout KIND/NAME SECONDS -- WARNING on timeout
  if ! kubectl -n "$NS" rollout status "$1" --timeout="${2}s" >"$WORK/rollout.out" 2>&1; then
    indent <"$WORK/rollout.out"
    warn "$1 not ready after ${2} s (kubectl -n $NS describe $1)."
    return 1
  fi
  indent <"$WORK/rollout.out"
}

wait_job() {   # wait_job NAME SECONDS -> 0 Complete, 1 Failed or timeout
  local name="$1" secs="$2" end conds
  end=$(($(date +%s) + secs))
  while [ "$(date +%s)" -lt "$end" ]; do
    conds="$(kubectl -n "$NS" get job "$name" --request-timeout=10s \
      -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}' 2>/dev/null || true)"
    case " $conds " in
      *" Complete "*) return 0 ;;
      *" Failed "*) return 1 ;;
    esac
    sleep 2
  done
  return 1
}

# The broker crash-loops while Postgres is down (its Kafka log lives
# there), for example after a Rancher Desktop or Mac restart until the
# preflight starts the container. A pod that waits out its CrashLoopBackOff
# (up to 5 min) would make the rollout time out, so restart it at once.
# The pod of a StatefulSet is deleted gracefully, never with --force: one
# Delta writer and one PostgreSQL user at a time.
kick_crashloop() {   # kick_crashloop SELECTOR KIND/NAME
  local sel="$1" w="$2" pod reasons
  reasons="$(kubectl -n "$NS" get pods -l "$sel" --request-timeout=10s \
    -o jsonpath='{range .items[*].status.containerStatuses[*]}{.state.waiting.reason}{"\n"}{end}' \
    2>/dev/null || true)"
  grep -qx CrashLoopBackOff <<<"$reasons" || return 0
  info "$w is in CrashLoopBackOff (Postgres was down?) -- restarting it now"
  case "$w" in
    sts/* | statefulset/*)
      for pod in $(kubectl -n "$NS" get pods -l "$sel" -o name 2>/dev/null); do
        kubectl -n "$NS" delete "$pod" --wait=false >/dev/null 2>&1 || true
      done
      ;;
    *) kubectl -n "$NS" rollout restart "$w" >/dev/null ;;
  esac
}

# OrderedReady: the StatefulSet controller replaces a pod of a superseded
# template only once that pod is Running and Ready (the Kubernetes "forced
# rollback" case). A not-Ready ssk-0 of another template that is not in
# CrashLoopBackOff right now (a build that hangs before it binds 9092, or
# the refused build that the rollback of start.sh replaces) would block
# the new template, so it is deleted -- gracefully, never with --force:
# one Delta writer and one PostgreSQL user at a time. updateRevision
# counts only once the controller has seen the new spec
# (observedGeneration), so that is awaited first (up to 30 s).
kick_stale_pod() {   # kick_stale_pod STS POD
  local sts="$1" pod="$2" i s gen obs upd p rev ready del
  upd=""
  for i in $(seq 1 15); do
    s="$(kubectl -n "$NS" get sts "$sts" --request-timeout=10s \
      -o jsonpath='{.metadata.generation}|{.status.observedGeneration}|{.status.updateRevision}' \
      2>/dev/null || true)"
    IFS='|' read -r gen obs upd <<<"$s" || true
    case "$gen" in '' | *[!0-9]*) gen="" ;; esac
    case "$obs" in '' | *[!0-9]*) obs="" ;; esac
    if [ -n "$gen" ] && [ -n "$obs" ] && [ "$obs" -ge "$gen" ] && [ -n "$upd" ]; then
      break
    fi
    upd=""
    [ "$i" = 15 ] || sleep 2
  done
  [ -n "$upd" ] || return 0
  # The '|' separator keeps the fields apart when one is empty (no Ready
  # condition yet, no deletionTimestamp).
  p="$(kubectl -n "$NS" get pod "$pod" --ignore-not-found --request-timeout=10s \
    -o jsonpath='{.metadata.labels.controller-revision-hash}|{.status.conditions[?(@.type=="Ready")].status}|{.metadata.deletionTimestamp}' \
    2>/dev/null || true)"
  IFS='|' read -r rev ready del <<<"$p" || true
  if [ -n "$rev" ] && [ "$rev" != "$upd" ] && [ "$ready" != True ] && [ -z "$del" ]; then
    info "$pod is not Ready and runs a superseded template -- deleting it (gracefully) so that sts/$sts can roll"
    kubectl -n "$NS" delete pod "$pod" --wait=false >/dev/null 2>&1 || true
  fi
}

# --- Render ---------------------------------------------------------------------
# The render contract: the manifests use exactly these ${VAR}. Kubernetes
# $(VAR) expansions are not in the list, so envsubst leaves them alone.
# shellcheck disable=SC2016
RENDER_VARS='$SSK_IMAGE $SSK_REVISION $SSK_PG_SHA $SSK_SCHEMAS_SHA $SSK_MAINTENANCE_INTERVAL $SSK_POOL_MAX_SIZE $SSK_PRODUCE_DECODED_BYTES $KAFBAT_IMAGE $RUSTFS_IMAGE $LAKE_MAINT_IMAGE $KCAT_IMAGE $LAKE_MAINT_SCHEDULE'

render_one() {   # render_one SRC DST LIST (the caller exports the variables)
  envsubst "$3" <"$1" >"$2"
}

is_mirror_ref() {   # is_mirror_ref REF -> 0 for <SSK_MIRROR_REPO>@sha256:<64 hex>
  case "$1" in
    "$SSK_MIRROR_REPO@sha256:"*) ;;
    *) return 1 ;;
  esac
  grep -Eq '^[0-9a-f]{64}$' <<<"${1#"$SSK_MIRROR_REPO@sha256:"}"
}

# 16 hex of the sha256 over the schema files (name and content, sorted):
# a changed schema changes the pod template annotation and rolls the pod.
schemas_sha() {
  local f n=0
  for f in "$SSK_DIR"/k8s/schemas/*.json; do
    [ -f "$f" ] && n=$((n + 1))
  done
  [ "$n" -gt 0 ] || die "k8s/schemas/ holds no *.json schema file."
  (
    cd "$SSK_DIR/k8s/schemas"
    for f in *.json; do
      printf '%s\n' "$f"
      cat "$f"
    done
  ) | shasum -a 256 | cut -c1-16
}

# Every k8s/NN-*.yaml into $WORK/k8s. The caller sets SSK_IMAGE and
# SSK_REVISION (resolve_ssk_image), LAKE_MAINT_IMAGE and KCAT_IMAGE
# (build-images.sh) and SSK_PG_SHA (secret_sha ssk-pg) first.
render_all() {
  local v src bad
  SSK_SCHEMAS_SHA="$(schemas_sha)" || die "render: cannot hash k8s/schemas/*.json."
  for v in $RENDER_VARS; do
    v="${v#\$}"
    [ -n "${!v:-}" ] || die "render: $v is empty."
  done
  is_mirror_ref "$SSK_IMAGE" ||
    die "render: SSK_IMAGE must be $SSK_MIRROR_REPO@sha256:<64 hex> (got $SSK_IMAGE)."
  grep -Eq '^[0-9a-f]{40}$' <<<"$SSK_REVISION" ||
    die "render: SSK_REVISION must be a full commit id (40 lowercase hex characters)."
  rm -rf "$WORK/k8s"
  mkdir -m 700 "$WORK/k8s"
  (
    for v in $RENDER_VARS; do export "${v#\$}"; done
    for src in "$SSK_DIR"/k8s/[0-9][0-9]-*.yaml; do
      render_one "$src" "$WORK/k8s/$(basename "$src")" "$RENDER_VARS" || exit 1
    done
  ) || die "render: envsubst failed."
  # shellcheck disable=SC2016 # a literal ${: a variable envsubst left
  bad="$(grep -l '\${' "$WORK"/k8s/*.yaml 2>/dev/null || true)"
  [ -z "$bad" ] || die "render: leftover \${ in $(echo "$bad" | xargs -n1 basename | tr '\n' ' ')"
}

# Server-side admission dry run. PSA `enforce` rejects only Pods; for a
# Deployment, StatefulSet, Job or CronJob the API answers success plus a
# "would violate PodSecurity" warning, so that warning fails it too.
dry_run_check() {   # dry_run_check LABEL FILE
  kubectl apply --dry-run=server --server-side --field-manager="$FIELD_MANAGER" \
    --force-conflicts -f "$2" >"$WORK/dryrun.out" 2>&1 ||
    { indent <"$WORK/dryrun.out"; die "admission dry run of $1 failed (see above)."; }
  if grep -qi 'would violate PodSecurity' "$WORK/dryrun.out"; then
    grep -i 'warning' "$WORK/dryrun.out" | indent || true
    die "admission dry run of $1: Pod Security restricted would reject its pods (see above)."
  fi
  info "$1: admitted"
}

# --- Broker topics ----------------------------------------------------------------
# The broker's own CLI in pod ssk-0 (stdin closed). It prints results on
# stdout and logs on stderr; exit 4 = the broker refused (an existing
# topic is refused too). It has no way to change a topic's config.
# Every timeout call runs with --foreground: without it, timeout moves the
# command into a process group of its own, and Ctrl-C (or a closed
# terminal) would wait until the command ends. On a time-out only the
# command is signalled (exit 124).
ssk_cli() {
  timeout --foreground -k 5 60 kubectl -n "$NS" exec "$SSK_POD" -c ssk -- /nisshi "$@" </dev/null
}

topic_list() {   # -> topic names, one per line; non-zero when the list fails
  local out
  out="$(ssk_cli topic list --output json 2>/dev/null)" || return 1
  # grep and jq read everything (no broken pipe); jq takes the first
  # line that holds a JSON array.
  grep '^\[' <<<"$out" | jq -rs '.[0] | .[].name // empty'
}

_topic_list_retry() {   # -> TOPICS (one per line); dies after 5 failed lists
  local i
  for i in 1 2 3 4 5; do
    if TOPICS="$(topic_list)"; then
      return 0
    fi
    [ "$i" = 5 ] || sleep 3
  done
  die "topic list in pod $SSK_POD failed 5 times (kubectl -n $NS logs $SSK_POD)."
}

ensure_topic() {   # ensure_topic NAME raw|lake -- create it when missing
  local name="$1" kind="$2" rc
  local args=(--config max.message.bytes=1048588)
  case "$kind" in
    raw) args+=(--config nisshi.schema.validation=false --config retention.ms=3600000) ;;
    lake)
      # A lake topic needs its schema (ConfigMap ssk-schemas) and Z-order
      # columns: the broker's maintenance sweep stops at a lake table
      # without them. `key` exists in every record.
      [ -f "$SSK_DIR/k8s/schemas/$name.json" ] ||
        die "lake topic $name needs the schema file k8s/schemas/$name.json."
      args+=(--config nisshi.lake.z_order=key --config retention.ms=3600000)
      ;;
    *) die "ensure_topic $name: the kind must be raw or lake (got '$kind')." ;;
  esac
  _topic_list_retry
  if grep -Fqx -- "$name" <<<"$TOPICS"; then
    info "topic $name: present"
    return 0
  fi
  # The CLI cannot change a topic later: the config is set at creation.
  rc=0
  ssk_cli topic create "$name" --partitions 1 "${args[@]}" >"$WORK/topic-create.out" 2>&1 || rc=$?
  _topic_list_retry
  if grep -Fqx -- "$name" <<<"$TOPICS"; then
    info "topic $name: created ($kind)"
    return 0
  fi
  tail -5 "$WORK/topic-create.out" | indent
  die "could not create topic $name in pod $SSK_POD (exit $rc, output above)."
}

# --- Images and registry -----------------------------------------------------------
node_arch() {   # -> the CPU architecture of the cluster node(s); 1 when mixed or unknown
  local archs
  archs="$(kubectl get nodes --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.status.nodeInfo.architecture}{"\n"}{end}' 2>/dev/null |
    sort -u | grep . || true)"
  [ -n "$archs" ] && [ "$(printf '%s\n' "$archs" | wc -l | tr -d ' ')" = 1 ] || return 1
  printf '%s\n' "$archs"
}

_raw_sha() {   # _raw_sha FILE -> sha256:<hex> of the exact bytes
  printf 'sha256:%s' "$(shasum -a 256 "$1" | cut -d' ' -f1)"
}

_image_error() {   # _image_error ERRFILE RC -> short reason
  if [ "$2" = 124 ] || [ "$2" = 137 ]; then
    echo "no answer within 60 s"
  elif grep -qi 'not found' "$1"; then
    echo "not found"
  elif grep -Eqi '401|403|unauthorized|denied' "$1"; then
    echo "access denied"
  elif grep -Eqi 'no such host|dial tcp|connection refused|timeout|network is unreachable' "$1"; then
    echo "not reachable"
  else
    # buildx starts its own error line with "ERROR: "; the die and the
    # WARNING that quote the reason carry their own prefix.
    tail -1 "$1" | sed 's/^ERROR: //' | cut -c1-200
  fi
}

# _index_problem FILE ARCH -> empty when FILE is an image index with a
# linux/ARCH image and a 40-hex revision annotation, else the problem.
_index_problem() {
  jq -r --arg arch "$2" '
    (.mediaType // "application/vnd.oci.image.index.v1+json") as $mt
    | if ($mt != "application/vnd.oci.image.index.v1+json"
          and $mt != "application/vnd.docker.distribution.manifest.list.v2+json")
        or ((.manifests | type) != "array")
      then "not an image index"
      elif ([.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch)]
            | length) == 0
      then "no linux/\($arch) image in the index"
      elif ((.annotations["org.opencontainers.image.revision"] // "") | test("^[0-9a-f]{40}$")) | not
      then "no 40-hex org.opencontainers.image.revision annotation"
      else "" end' "$1" 2>/dev/null || echo "not JSON"
}

# _mirror_matches REF DIGEST -> 0 when REF (in SSK_MIRROR_REPO) serves
# exactly those bytes and every child manifest of that index resolves
# there too: a tag that stop.sh kept after a failed child DELETE can have
# lost children, and kubelet could not pull it. $WORK/mirror.json keeps
# the index for the callers.
_mirror_matches() {
  local rc=0 kids c
  timeout --foreground -k 5 60 docker buildx imagetools inspect --raw "$1" \
    >"$WORK/mirror.json" 2>"$WORK/mirror.err" || rc=$?
  [ "$rc" = 0 ] && [ "$(_raw_sha "$WORK/mirror.json")" = "$2" ] || return 1
  kids="$(jq -r '.manifests // [] | .[].digest' "$WORK/mirror.json")" || return 1
  for c in $kids; do
    timeout --foreground -k 5 60 docker buildx imagetools inspect --raw "$SSK_MIRROR_REPO@$c" \
      >/dev/null 2>>"$WORK/mirror.err" || return 1
  done
}

# The image of the running StatefulSet ssk, when it is a mirror digest
# with a revision annotation: sets RUN_IMAGE and RUN_REV.
_running_ssk_image() {
  local js
  js="$(kubectl -n "$NS" get sts "$SSK_STS" --ignore-not-found -o json --request-timeout=10s 2>/dev/null)" ||
    return 1
  [ -n "$js" ] || return 1
  RUN_IMAGE="$(jq -r '.spec.template.spec.containers[]? | select(.name == "ssk") | .image' <<<"$js")"
  RUN_REV="$(jq -r '.spec.template.metadata.annotations["ssk.solace.lab/revision"] // empty' <<<"$js")"
  is_mirror_ref "$RUN_IMAGE" && grep -Eq '^[0-9a-f]{40}$' <<<"$RUN_REV"
}

# The broker image: the latest published Nisshi main build (ghcr tag
# edge), copied by digest into the lab registry and deployed by digest.
# Sets SSK_IMAGE, SSK_REVISION, SSK_IMAGE_CREATED, SSK_IMAGE_TAG.
resolve_ssk_image() {
  local arch src="$SSK_SOURCE_REPO:$SSK_SOURCE_TAG" rc=0 reason="" hint digest rev d run_dig run_d
  arch="$(node_arch)" || die "cannot read one CPU architecture of the cluster node(s) (kubectl get nodes)."
  timeout --foreground -k 5 60 docker buildx imagetools inspect --raw "$src" \
    >"$WORK/edge.json" 2>"$WORK/edge.err" || rc=$?
  if [ "$rc" != 0 ]; then
    reason="$(_image_error "$WORK/edge.err" "$rc")"
  else
    reason="$(_index_problem "$WORK/edge.json" "$arch")"
  fi
  if [ -n "$reason" ]; then
    if _running_ssk_image; then
      warn "could not check the latest main build ($src: $reason); keeping the running build ${RUN_REV:0:12}"
      SSK_IMAGE="$RUN_IMAGE"
      SSK_REVISION="$RUN_REV"
      digest="${RUN_IMAGE#*@}"
      d="${digest#sha256:}"
      SSK_IMAGE_TAG="${RUN_REV:0:12}-${d:0:12}"
      SSK_IMAGE_CREATED=unknown
      if _mirror_matches "$RUN_IMAGE" "$digest"; then
        SSK_IMAGE_CREATED="$(jq -r '.annotations["org.opencontainers.image.created"] // "unknown"' \
          "$WORK/mirror.json" 2>/dev/null || echo unknown)"
      else
        warn "the lab registry does not serve the running build ($RUN_IMAGE): a new pod could not pull it."
      fi
      return 0
    fi
    # The hint follows the reason: a re-run alone helps only after a
    # network problem (any reason not listed here, such as x509 or 429).
    case "$reason" in
      "access denied") hint="an old ghcr.io login can cause it: docker logout ghcr.io, then re-run ./start.sh" ;;
      "not found") hint="upstream removed or renamed the image or its tag" ;;
      "not an image index" | "no linux/"* | "no 40-hex"* | "not JSON")
        hint="the current $SSK_SOURCE_TAG build lacks what SSK needs: re-run ./start.sh after the next upstream build" ;;
      *) hint="check the network, then re-run ./start.sh" ;;
    esac
    die "cannot read the broker image $src: $reason. A first start needs a usable build there ($hint)."
  fi
  digest="$(_raw_sha "$WORK/edge.json")"
  rev="$(jq -r '.annotations["org.opencontainers.image.revision"]' "$WORK/edge.json")"
  SSK_IMAGE_CREATED="$(jq -r '.annotations["org.opencontainers.image.created"] // "unknown"' "$WORK/edge.json")"
  d="${digest#sha256:}"
  # Upstream republishes edge at every scheduled run, also without a new
  # main commit: the same binaries with a new created stamp, so a new
  # index digest. While ssk runs that same revision from a mirror tag that
  # the lab registry still serves, the running build stays: such a re-run
  # copies nothing and restarts nothing. A new revision rolls ssk-0.
  if _running_ssk_image && [ "$RUN_REV" = "$rev" ] && [ "${RUN_IMAGE#*@}" != "$digest" ]; then
    run_dig="${RUN_IMAGE#*@}"
    run_d="${run_dig#sha256:}"
    if _mirror_matches "$SSK_MIRROR_REPO:${rev:0:12}-${run_d:0:12}" "$run_dig" &&
      [ "$(jq -r '.annotations["org.opencontainers.image.revision"] // empty' "$WORK/mirror.json" 2>/dev/null || true)" = "$rev" ]; then
      SSK_IMAGE="$RUN_IMAGE"
      SSK_REVISION="$rev"
      SSK_IMAGE_TAG="${rev:0:12}-${run_d:0:12}"
      SSK_IMAGE_CREATED="$(jq -r '.annotations["org.opencontainers.image.created"] // "unknown"' \
        "$WORK/mirror.json" 2>/dev/null || echo unknown)"
      info "edge was rebuilt without a new main commit (build ${rev:0:12}, new index ${d:0:12}); the running build stays: $SSK_MIRROR_REPO:$SSK_IMAGE_TAG"
      return 0
    fi
  fi
  SSK_IMAGE_TAG="${rev:0:12}-${d:0:12}"
  if _mirror_matches "$SSK_MIRROR_REPO:$SSK_IMAGE_TAG" "$digest"; then
    info "mirror $SSK_MIRROR_REPO:$SSK_IMAGE_TAG: present"
  else
    info "copying $SSK_SOURCE_REPO@${digest:0:19}... to $SSK_MIRROR_REPO:$SSK_IMAGE_TAG"
    # One source, no annotations: the copy keeps the index digest.
    rc=0
    timeout --foreground -k 5 900 docker buildx imagetools create -t "$SSK_MIRROR_REPO:$SSK_IMAGE_TAG" \
      "$SSK_SOURCE_REPO@$digest" >"$WORK/mirror-copy.log" 2>&1 || rc=$?
    if [ "$rc" != 0 ]; then
      tail -5 "$WORK/mirror-copy.log" | indent
      die "copy of the broker image to $SSK_MIRROR_REPO failed (exit $rc). If the registry refused it: docker login $REGISTRY, then re-run ./start.sh."
    fi
    _mirror_matches "$SSK_MIRROR_REPO:$SSK_IMAGE_TAG" "$digest" ||
      die "the copy in $SSK_MIRROR_REPO:$SSK_IMAGE_TAG does not match $digest (docker login $REGISTRY, then re-run ./start.sh)."
    info "mirror $SSK_MIRROR_REPO:$SSK_IMAGE_TAG: copied and verified"
  fi
  SSK_IMAGE="$SSK_MIRROR_REPO@$digest"
  SSK_REVISION="$rev"
}

REG_ACCEPT='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
REG_USER_CFG=""

# The docker login of REGISTRY as the credential helper returns it (JSON
# with Username and Secret): credHelpers[REGISTRY], else credsStore, else
# an inline auths entry. Callers only pipe it, never print it.
_reg_cred_json() {
  local cfg="${DOCKER_CONFIG:-$HOME/.docker}/config.json" helper url out
  [ -f "$cfg" ] || return 1
  helper="$(jq -r --arg r "$REGISTRY" '(.credHelpers // {})[$r] // .credsStore // empty' "$cfg" 2>/dev/null || true)"
  if [ -n "$helper" ]; then
    command -v "docker-credential-$helper" >/dev/null 2>&1 || return 1
    for url in "$REGISTRY" "https://$REGISTRY"; do
      out="$(printf '%s' "$url" | "docker-credential-$helper" get 2>/dev/null)" || continue
      printf '%s' "$out"
      return 0
    done
    return 1
  fi
  jq -e --arg r "$REGISTRY" '((.auths // {})[$r] // (.auths // {})["https://" + $r] // {}).auth // empty
    | @base64d | capture("^(?<Username>[^:]*):(?<Secret>.*)$")' "$cfg" 2>/dev/null
}

_reg_login() {   # REG_USER_CFG = curl config line with the login; 1 = none
  REG_USER_CFG="$(_reg_cred_json | jq -r '
    def esc: gsub("\\\\"; "\\\\") | gsub("\""; "\\\"") | gsub("\n"; "\\n") | gsub("\r"; "\\r");
    select((.Username // "") != "" and (.Secret // "") != "")
    | "user = \"" + (.Username | esc) + ":" + (.Secret | esc) + "\""' 2>/dev/null)" || REG_USER_CFG=""
  [ -n "$REG_USER_CFG" ]
}

_reg_req() {   # _reg_req METHOD PATH -> REG_CODE; body $WORK/reg.body, headers $WORK/reg.hdr
  local rc=0
  : >"$WORK/reg.body"
  : >"$WORK/reg.hdr"
  REG_CODE="$(curl -s -m 30 -X "$1" --config <(printf '%s\n' "$REG_USER_CFG") \
    -H "$REG_ACCEPT" -D "$WORK/reg.hdr" -o "$WORK/reg.body" -w '%{http_code}' \
    "https://$REGISTRY$2" 2>/dev/null)" || rc=$?
  # A transfer that ended early still reports the status line it got, and
  # curl leaves -o untouched without a body byte: such an answer is
  # unreadable (000), never a 200 with an old or empty body.
  [ "$rc" = 0 ] || REG_CODE=000
  REG_CODE="${REG_CODE:-000}"
}

_reg_digest() { tr -d '\r' <"$WORK/reg.hdr" | awk -F': ' 'tolower($1) == "docker-content-digest" {print $2}' | tail -1; }

_reg_tags() {   # _reg_tags REPO -> REG_TAGS (one per line, empty for no repo); 1 = unreadable (see REG_CODE)
  REG_TAGS=""
  _reg_req GET "/v2/$1/tags/list"
  case "$REG_CODE" in
    200) REG_TAGS="$(jq -r '.tags // [] | .[]' "$WORK/reg.body")" || return 1 ;;
    404) ;;
    *) return 1 ;;
  esac
}

# registry_purge REPO [KEEP_TAG...] -- delete every other tag of REPO in the
# lab registry: an index's child manifests first, then the tag's own
# manifest. The digests of the kept tags and all their children are never
# deleted (tags can share a digest, indexes can share children). Blobs
# stay until the registry owner runs a plain garbage collect (never with
# --delete-untagged: it would destroy foreign multi-arch tags).
# 0 = only the kept tags are left; 1 = a WARNING says what failed.
# REG_DELETED = the number of tags deleted (also after a failure).
registry_purge() {
  local repo="$1" tags tag k dig kids kfail keep="" kept="" failed=0 left
  shift
  REG_DELETED=0
  if ! _reg_login; then
    warn "no docker login for $REGISTRY found -- $repo not tidied (docker login $REGISTRY)."
    return 1
  fi
  if ! _reg_tags "$repo"; then
    if [ "$REG_CODE" = 401 ]; then
      warn "$REGISTRY refused the docker login (HTTP 401) -- $repo not tidied (docker login $REGISTRY)."
    else
      warn "$REGISTRY: tags of $repo not readable (HTTP $REG_CODE)."
    fi
    return 1
  fi
  tags="$REG_TAGS"
  for k in "$@"; do
    if ! grep -Fqx -- "$k" <<<"$tags"; then
      warn "$REGISTRY/$repo has no tag $k to keep -- nothing deleted."
      return 1
    fi
    _reg_req GET "/v2/$repo/manifests/$k"
    dig="$(_reg_digest)"
    if [ "$REG_CODE" != 200 ] || [ -z "$dig" ]; then
      warn "$REGISTRY/$repo:$k not readable (HTTP $REG_CODE) -- nothing deleted."
      return 1
    fi
    # Checked explicitly: the callers run registry_purge under || true,
    # which turns errexit off in here, so a failed jq (a cut body) would
    # go unnoticed and the kept index's children would be missing from
    # keep.
    if ! kids="$(jq -r '.manifests // [] | .[].digest' "$WORK/reg.body")"; then
      warn "$REGISTRY/$repo:$k: manifest not readable -- nothing deleted."
      return 1
    fi
    keep="$keep $dig $(printf '%s\n' "$kids" | tr '\n' ' ')"
    kept="$kept $k"
  done
  for tag in $tags; do
    case " $kept " in *" $tag "*) continue ;; esac
    _reg_req GET "/v2/$repo/manifests/$tag"
    dig="$(_reg_digest)"
    # Gone already: it shared its digest with a tag deleted before it.
    [ "$REG_CODE" != 404 ] || continue
    if [ "$REG_CODE" != 200 ] || [ -z "$dig" ]; then
      warn "$REGISTRY/$repo:$tag not readable (HTTP $REG_CODE) -- skipped."
      failed=1
      continue
    fi
    if ! kids="$(jq -r '.manifests // [] | .[].digest' "$WORK/reg.body")"; then
      warn "$REGISTRY/$repo:$tag: manifest not readable -- skipped."
      failed=1
      continue
    fi
    kfail=0
    for k in $kids; do
      case " $keep " in *" $k "*) continue ;; esac
      _reg_req DELETE "/v2/$repo/manifests/$k"
      case "$REG_CODE" in
        202 | 404) ;;
        *) kfail=1; warn "$REGISTRY/$repo:$tag: DELETE of child $k answered HTTP $REG_CODE."; break ;;
      esac
    done
    # The first failed child DELETE stops the loop and keeps the tag:
    # deleting the index would untag the rest for good (no tag would lead
    # to them). A re-run finishes the job; start.sh copies a kept tag
    # that lost children again (_mirror_matches).
    if [ "$kfail" = 1 ]; then
      failed=1
      continue
    fi
    case " $keep " in
      *" $dig "*) ;;   # shares its digest with a kept tag: cannot go alone
      *)
        _reg_req DELETE "/v2/$repo/manifests/$dig"
        case "$REG_CODE" in
          202 | 404) REG_DELETED=$((REG_DELETED + 1)) ;;
          *) failed=1; warn "$REGISTRY/$repo:$tag: DELETE answered HTTP $REG_CODE." ;;
        esac
        ;;
    esac
  done
  if ! _reg_tags "$repo"; then
    warn "$REGISTRY: tags of $repo not readable after the tidy (HTTP $REG_CODE)."
    return 1
  fi
  left=""
  for tag in $REG_TAGS; do
    case " $kept " in *" $tag "*) ;; *) left="$left $tag" ;; esac
  done
  if [ -n "$left" ] || [ "$failed" = 1 ]; then
    warn "$REGISTRY/$repo still holds tag(s)${left:- (see above)} -- re-run after a fix."
    return 1
  fi
  info "$REGISTRY/$repo: $REG_DELETED tag(s) deleted${kept:+, kept:$kept}"
}

# --- /etc/hosts -------------------------------------------------------------------------
hosts_ok() {   # hosts_ok [FILE] -> 0 when both hosts map to 127.0.0.1 (and nowhere else)
  local f="${1:-/etc/hosts}" h
  [ -r "$f" ] || return 1
  for h in $SSK_HOSTS; do
    awk -v h="$h" '
      { sub(/#.*/, "") }
      { for (i = 2; i <= NF; i++) if ($i == h) { if ($1 == "127.0.0.1") ok = 1; else if ($1 != "::1") other = 1 } }
      END { exit (ok && !other) ? 0 : 1 }' "$f" || return 1
  done
}

hosts_marker_present() { grep -q "$HOSTS_MARKER\$" /etc/hosts 2>/dev/null; }

_is_tty() { [ -t 0 ] && [ -t 1 ]; }

hosts_add() {   # add SSK_HOSTS_LINE with sudo; 1 = not added (no terminal, refused)
  _is_tty || return 1
  info "adding '$SSK_HOSTS_LINE' to /etc/hosts with sudo (it may ask for your password)"
  if [ -z "$(tail -c 1 /etc/hosts)" ]; then
    printf '%s\n' "$SSK_HOSTS_LINE" | sudo tee -a /etc/hosts >/dev/null || return 1
  else
    printf '\n%s\n' "$SSK_HOSTS_LINE" | sudo tee -a /etc/hosts >/dev/null || return 1
  fi
  hosts_ok
}

hosts_remove() {   # remove the marker line with sudo; 1 = still there
  hosts_marker_present || return 0
  _is_tty || return 1
  info "removing the '$HOSTS_MARKER' line from /etc/hosts with sudo (it may ask for your password)"
  sudo sed -i '' "/$HOSTS_MARKER\$/d" /etc/hosts || return 1
  ! hosts_marker_present
}

# --- Terraform ---------------------------------------------------------------------------
# tf ARGS... -- terraform in terraform/ with the solace-2 credentials as
# TF_VAR_* (only for commands that talk to the broker). Never console,
# state pull, -json or -out: they print or store values.
tf() (
  umask 077
  unset TF_LOG TF_LOG_CORE TF_LOG_PROVIDER TF_LOG_PATH
  export CHECKPOINT_DISABLE=1 TF_IN_AUTOMATION=1
  case "${1:-} ${2:-}" in
    console\ * | "state pull") die "tf: never '$1 ${2:-}' (prints values of the state)." ;;
  esac
  for a in "$@"; do
    case "$a" in
      -json | -json=* | --json | -out | -out=* | --out | --out=*)
        die "tf: never $a (prints or stores values of the state)." ;;
    esac
  done
  case "${1:-}" in
    init | fmt | validate | version | providers | state) ;;
    *)
      semp_creds
      export TF_VAR_solace_2_url="$SEMP_URL"
      export TF_VAR_solace_2_username="$SEMP_USER"
      export TF_VAR_solace_2_password="$SEMP_PASS"
      ;;
  esac
  cd "$SSK_DIR/terraform" || die "tf: directory terraform/ missing."
  rc=0
  terraform "$@" || rc=$?
  for f in terraform.tfstate terraform.tfstate.backup errored.tfstate; do
    if [ -f "$f" ]; then chmod 600 "$f"; fi
  done
  exit "$rc"
)

# terraform init asks registry.terraform.io for the provider even when the
# locked version is installed, so it fails offline; validate starts the
# installed provider, so it proves that the fallback works.
tf_init() {
  tf init -input=false -no-color >"$WORK/tf-init.log" 2>&1 && return 0
  if tf validate -no-color >/dev/null 2>&1; then
    warn "terraform init failed (offline?) -- using the provider already installed in terraform/.terraform."
    return 0
  fi
  tail -20 "$WORK/tf-init.log" | indent
  die "terraform init failed (see above): it needs registry.terraform.io and GitHub releases (github.com), which serve the solacebroker provider."
}

# _tf_state_probe TYPE.NAME -> 0 held, 1 not held (no or empty state),
# 2 the state cannot be read (message on stderr). Reads the state file
# directly and prints nothing of it.
_tf_state_probe() {
  local rc=0
  python3 -I - "$SSK_DIR/terraform/terraform.tfstate" "$1" <<'PY' || rc=$?
import json, os, sys
path, addr = sys.argv[1], sys.argv[2]
typ, _, name = addr.partition(".")
try:
    if not os.path.exists(path) or os.path.getsize(path) == 0:
        sys.exit(1)
    with open(path) as fh:
        state = json.load(fh)
    if not isinstance(state, dict) or "version" not in state:
        raise ValueError("not a Terraform state")
except SystemExit:
    raise
except Exception as e:
    sys.stderr.write("terraform/terraform.tfstate: %s\n" % e)
    sys.exit(2)
for r in state.get("resources") or []:
    if (r.get("mode", "managed") == "managed" and r.get("type") == typ
            and r.get("name") == name and r.get("instances")):
        sys.exit(0)
sys.exit(1)
PY
  return "$rc"
}

tf_state_has() {   # tf_state_has TYPE.NAME -> 0 held, 1 not held; dies when unreadable
  local rc=0
  _tf_state_probe "$1" || rc=$?
  case "$rc" in
    0 | 1) return "$rc" ;;
    *) die "the SSK Terraform state terraform/terraform.tfstate cannot be read -- fix its permissions, or run ./stop.sh (it deletes VPN $VPN through SEMP and the state), then ./start.sh." ;;
  esac
}

tf_files_remove() {   # every file terraform init/apply leaves in terraform/
  local d="$SSK_DIR/terraform"
  rm -f "$d/terraform.tfstate" "$d/terraform.tfstate.backup" "$d/errored.tfstate" \
    "$d/.terraform.tfstate.lock.info" "$d/crash.log" "$d/.terraform.lock.hcl"
  rm -f "$d"/terraform.tfstate.*.backup "$d"/crash.*.log
  rm -rf "$d/.terraform"
}

tf_files_present() {   # -> names of the Terraform files left in terraform/
  local d="$SSK_DIR/terraform" f
  for f in "$d/terraform.tfstate" "$d/terraform.tfstate.backup" "$d/errored.tfstate" \
    "$d/.terraform.tfstate.lock.info" "$d/crash.log" "$d/.terraform.lock.hcl" "$d/.terraform" \
    "$d"/terraform.tfstate.*.backup "$d"/crash.*.log; do
    if [ -e "$f" ]; then echo "terraform/$(basename "$f")"; fi
  done
}

# --- Preflight (start.sh step 2) ------------------------------------------------------------
# Read-only checks, except two allowed fixes: `docker start postgres` for a
# stopped lab Postgres and the /etc/hosts line (sudo, only in a terminal).
# Every failure is collected with its fix; the run dies after the last one.
PF_FAILS=""
PF_FAILN=0
pf_ok() { info "[OK]    $*"; }
pf_fixed() { info "[FIXED] $*"; }
pf_skip() { info "[SKIP]  $*"; }
pf_warn() {
  info "[WARN]  $*"
  WARN_LIST="${WARN_LIST}   - $*
"
}
pf_fail() {   # pf_fail PROBLEM FIX
  info "[FAIL]  $1"
  info "        fix: $2"
  PF_FAILN=$((PF_FAILN + 1))
  PF_FAILS="${PF_FAILS}   - $1
     fix: $2
"
}

pf_kubernetes() {
  local out bad n st
  if ! out="$(kubectl get nodes --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' \
    2>/dev/null)" || [ -z "$out" ]; then
    pf_fail "cannot list the cluster nodes" "check Rancher Desktop (kubectl get nodes)"
  else
    bad="$(printf '%s\n' "$out" | awk 'NF && $2 != "True" {print $1}' | paste -sd, -)"
    if [ -z "$bad" ]; then pf_ok "context $KCTX, node(s) Ready"
    else pf_fail "node(s) not Ready: $bad" "wait for Rancher Desktop, or restart it"; fi
  fi
  n="$(kubectl -n kyverno get deploy kyverno-admission-controller --request-timeout=10s \
    -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)"
  if [ "${n:-0}" -ge 1 ] 2>/dev/null; then pf_ok "Kyverno admission controller available"
  else pf_fail "kyverno/kyverno-admission-controller not available (its webhooks fail closed)" "repair Kyverno (solace-lab-infrastructure)"; fi
  if kubectl get ingressclass nginx --request-timeout=10s >/dev/null 2>&1; then pf_ok "IngressClass nginx"
  else pf_fail "IngressClass nginx missing" "install ingress-nginx (solace-lab-infrastructure)"; fi
  st="$(kubectl get clusterissuer solace-lab-ca-issuer --request-timeout=10s \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  if [ "$st" = True ]; then pf_ok "ClusterIssuer solace-lab-ca-issuer Ready"
  else pf_fail "ClusterIssuer solace-lab-ca-issuer not Ready" "repair cert-manager and the lab CA (solace-lab-infrastructure)"; fi
  if kubectl get storageclass local-path --request-timeout=10s >/dev/null 2>&1; then pf_ok "StorageClass local-path"
  else pf_fail "StorageClass local-path missing" "enable the k3s local-path provisioner of Rancher Desktop"; fi
  if kubectl get bundles.trust.cert-manager.io solace-lab-ca-trust-bundle --request-timeout=10s >/dev/null 2>&1; then
    pf_ok "trust-manager Bundle solace-lab-ca-trust-bundle"
  else pf_fail "trust-manager Bundle solace-lab-ca-trust-bundle missing" "install trust-manager and the lab CA bundle (solace-lab-infrastructure)"; fi
}

pf_docker() {
  local rc=0
  if ! docker info >/dev/null 2>&1; then
    pf_fail "docker daemon not reachable via ${DOCKER_HOST:-the default socket}" "start Rancher Desktop"
    return 0
  fi
  pf_ok "docker daemon"
  # A tag that does not exist: "not found" proves the login works (the
  # registry answers 401 before it looks for a tag).
  timeout --foreground -k 5 60 docker buildx imagetools inspect "$SSK_MIRROR_REPO:does-not-exist" \
    >/dev/null 2>"$WORK/regprobe.err" || rc=$?
  if [ "$rc" = 0 ] || grep -qi 'not found' "$WORK/regprobe.err"; then
    pf_ok "registry $REGISTRY accepts the docker login"
  elif grep -Eqi '401|unauthorized|authentication required|no basic auth' "$WORK/regprobe.err"; then
    pf_fail "registry $REGISTRY refused access (no docker login)" "docker login $REGISTRY"
  else
    pf_fail "registry $REGISTRY not usable: $(_image_error "$WORK/regprobe.err" "$rc")" \
      "check the lab registry (solace-lab-infrastructure), then docker login $REGISTRY"
  fi
}

pf_version() {   # hint only: the broker version against SOLACE_TESTED_VERSION
  local ver
  printf '<rpc><show><version/></show></rpc>' >"$WORK/version.xml"
  SEMP_CTYPE=text/xml semp POST /SEMP "$WORK/version.xml"
  ver="$(printf '%s' "$SEMP_BODY" | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
  if [ -z "$ver" ]; then pf_warn "solace-2 version not readable (tested with $SOLACE_TESTED_VERSION)"
  elif [ "$ver" = "$SOLACE_TESTED_VERSION" ]; then pf_ok "solace-2 version $ver (tested)"
  else note "solace-2 runs $ver, SSK was tested with $SOLACE_TESTED_VERSION"; fi
}

pf_bridges() {
  local usage used max free
  if ! usage="$(bridge_usage 2>/dev/null)" || [ -z "$usage" ]; then
    pf_warn "Kafka bridges of solace-2 not countable (maxKafkaBridgeCount not readable)"
    return 0
  fi
  used="${usage% *}"
  max="${usage#* }"
  free=$((max - used))
  if [ "$free" -ge 2 ]; then pf_ok "Kafka bridges on solace-2: $used of $max used by other VPNs, $free free (need 2)"
  else pf_fail "only $free of $max Kafka bridges free on solace-2, SSK needs 2 (sender to-ssk, receiver from-ssk)" \
    "remove unused Kafka senders or receivers in other VPNs of solace-2"; fi
}

pf_vpn_owner() {   # VPN ssk exists only with the local Terraform state that holds it
  local rc=0
  semp GET "/SEMP/v2/config/msgVpns/$(urlenc "$VPN")?select=msgVpnName"
  if semp_missing; then
    pf_ok "VPN $VPN not on solace-2 yet (Terraform creates it)"
    return 0
  fi
  if [ "$SEMP_CODE" != 200 ]; then
    pf_fail "SEMP GET of VPN $VPN answered HTTP $SEMP_CODE: $(semp_err)" "docker logs solace-2"
    return 0
  fi
  _tf_state_probe solacebroker_msg_vpn.ssk 2>/dev/null || rc=$?
  case "$rc" in
    0) pf_ok "VPN $VPN exists and the local Terraform state holds it" ;;
    1) pf_fail "VPN $VPN exists on solace-2, but the local Terraform state does not hold it" \
      "run ./stop.sh first; it deletes VPN $VPN" ;;
    *) pf_fail "the local Terraform state terraform/terraform.tfstate cannot be read" \
      "fix its permissions, or run ./stop.sh first (it deletes VPN $VPN and the state)" ;;
  esac
}

pf_solace() {
  if [ ! -f "$EMD_TFVARS" ]; then
    pf_fail "the event mesh is not deployed (event-mesh-deployment/terraform/terraform.tfvars missing)" \
      "deploy the event mesh first (event-mesh-deployment/README.md)"
    return 0
  fi
  if ! _semp_creds_read; then
    pf_fail "solace_2_url/_username/_password missing in the event-mesh tfvars" \
      "redeploy the event mesh (event-mesh-deployment/README.md)"
    return 0
  fi
  semp GET /SEMP/v2/config/about
  case "$SEMP_CODE" in
    200) pf_ok "SEMP of solace-2 answers ($SEMP_URL)" ;;
    000) pf_fail "SEMP of solace-2 not reachable ($SEMP_URL)" "docker start solace-1 solace-2"; return 0 ;;
    401 | 403) pf_fail "SEMP of solace-2 rejected the credentials of the event-mesh tfvars (HTTP $SEMP_CODE)" \
      "check solace_2_username and solace_2_password in event-mesh-deployment/terraform/terraform.tfvars"; return 0 ;;
    *) pf_fail "SEMP of solace-2 answered HTTP $SEMP_CODE" "docker logs solace-2"; return 0 ;;
  esac
  SOLACE_DATE="$SEMP_DATE"   # the Date of solace-2, for pf_clock
  pf_version
  pf_bridges
  pf_vpn_owner
}

pg_free_connections() {   # free client connections; those of role ssk count as free
  cat >"$WORK/pg-budget.sql" <<SQL
SELECT current_setting('max_connections')::int
     - current_setting('superuser_reserved_connections')::int
     - coalesce(nullif(current_setting('reserved_connections', true), '')::int, 0)
     - (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend')
     + (SELECT count(*) FROM pg_stat_activity WHERE usename = '$PG_ROLE');
SQL
  psql_admin -At <"$WORK/pg-budget.sql"
}

pf_postgres() {
  local budget need
  if ! docker info >/dev/null 2>&1; then
    pf_skip "lab Postgres (docker not reachable)"
    return 0
  fi
  if ! docker container inspect "$PG_CONTAINER" >/dev/null 2>&1; then
    pf_fail "container $PG_CONTAINER missing (the shared lab Postgres; never created from here)" \
      "start it from its compose project (~/docker-compose/postgres)"
    return 0
  fi
  if pg_running; then
    pf_ok "container $PG_CONTAINER running"
  elif docker start "$PG_CONTAINER" >/dev/null 2>&1; then
    pf_fixed "container $PG_CONTAINER was stopped -- started it (docker start $PG_CONTAINER)"
  else
    pf_fail "docker start $PG_CONTAINER failed" "docker logs $PG_CONTAINER"
    return 0
  fi
  if ! pg_wait_ready; then
    pf_fail "Postgres in container $PG_CONTAINER not ready after 60 s" "docker logs $PG_CONTAINER"
    return 0
  fi
  need=$((SSK_POOL_MAX_SIZE + 10))
  budget="$(pg_free_connections 2>/dev/null || true)"
  case "$budget" in
    '' | *[!0-9-]*) pf_warn "Postgres connection budget not readable" ;;
    *)
      if [ "$budget" -ge "$need" ]; then pf_ok "Postgres ready, $budget free connections (need $need)"
      else pf_fail "Postgres has $budget free connections, SSK needs $need (SSK_POOL_MAX_SIZE + 10)" \
        "close idle clients of the lab Postgres, or lower SSK_POOL_MAX_SIZE in defaults.env"; fi
      ;;
  esac
}

pf_cluster_ip() {
  local holder
  if ! kubectl get svc -A -o json --request-timeout=10s >"$WORK/svc.json" 2>/dev/null; then
    pf_warn "Services not readable (kubectl get svc -A)"
    return 0
  fi
  holder="$(jq -r --arg ip "$SSK_IP" '.items[] | select(.spec.clusterIP == $ip) |
    .metadata.namespace + "/" + .metadata.name' "$WORK/svc.json" 2>/dev/null | head -1)"
  if [ -z "$holder" ]; then pf_ok "ClusterIP $SSK_IP free"
  elif [ "$holder" = "$NS/$SSK_STS" ]; then pf_ok "ClusterIP $SSK_IP held by $holder"
  else pf_fail "ClusterIP $SSK_IP taken by Service $holder (the broker needs it: advertised listener and Solace bootstrap)" \
    "free it (delete or re-address Service $holder)"; fi
}

pf_ingress_hosts() {
  local h other
  if ! kubectl get ingress -A -o json --request-timeout=10s >"$WORK/ing.json" 2>/dev/null; then
    pf_warn "Ingresses not readable (kubectl get ingress -A)"
    return 0
  fi
  for h in $SSK_HOSTS; do
    other="$(jq -r --arg h "$h" --arg ns "$NS" '.items[] | select(.metadata.namespace != $ns) |
      select([.spec.rules[]?.host] | index($h)) | .metadata.namespace + "/" + .metadata.name' \
      "$WORK/ing.json" 2>/dev/null | head -1)"
    if [ -z "$other" ]; then pf_ok "host $h free for $NS"
    else pf_fail "host $h already used by Ingress $other" "remove that Ingress or change its host"; fi
  done
}

pf_node_resources() {
  local node mem fs gib=1073741824
  if k8s_exists "pod/$SSK_POD"; then
    pf_skip "node resources ($SSK_POD already runs)"
    return 0
  fi
  node="$(kubectl get nodes --request-timeout=10s -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  kubectl get --raw "/api/v1/nodes/$node/proxy/stats/summary" >"$WORK/summary.json" 2>/dev/null || true
  mem="$(jq -r '.node.memory.availableBytes // empty' "$WORK/summary.json" 2>/dev/null || true)"
  fs="$(jq -r '.node.fs.availableBytes // empty' "$WORK/summary.json" 2>/dev/null || true)"
  if [ -z "$mem" ]; then pf_warn "node memory not readable"
  elif [ "$mem" -lt $((2 * gib)) ]; then pf_fail "node $node has $((mem / 1048576)) MiB memory available, SSK needs at least 2 GiB" \
    "free memory (stop other workloads) or give Rancher Desktop more memory"
  elif [ "$mem" -lt $((3 * gib)) ]; then pf_warn "node $node has only $((mem / 1048576)) MiB memory available (< 3 GiB)"
  else pf_ok "node $node: $((mem / 1048576)) MiB memory available"; fi
  if k8s_exists pvc/rustfs-data; then pf_ok "PVC rustfs-data exists (no new volume)"
  elif [ -z "$fs" ]; then pf_warn "node disk not readable"
  elif [ "$fs" -lt $((25 * gib)) ]; then pf_fail "node $node has $((fs / gib)) GiB disk free, SSK needs at least 25 GiB (RustFS volume 20Gi)" \
    "free disk space in the Rancher Desktop VM"
  else pf_ok "node $node: $((fs / gib)) GiB disk available"; fi
}

pf_clock() {
  local skew
  if [ -z "$SOLACE_DATE" ]; then
    pf_skip "clock (no Date header from solace-2)"
    return 0
  fi
  skew="$(python3 -I -c '
import sys, time
from email.utils import parsedate_to_datetime
print(abs(int(parsedate_to_datetime(sys.argv[1]).timestamp() - time.time())))
' "$SOLACE_DATE" 2>/dev/null || true)"
  if [ -z "$skew" ]; then pf_warn "clock of solace-2 not readable"
  elif [ "$skew" -gt 86400 ]; then pf_fail "clock of solace-2 is off by $skew s (Rancher Desktop clock after sleep?)" \
    "restart Rancher Desktop"
  elif [ "$skew" -gt 60 ]; then pf_warn "clock of solace-2 is off by $skew s"
  else pf_ok "clock of solace-2 within $skew s of the Mac"; fi
}

pf_collector() {
  local st
  st="$(docker container inspect -f '{{.State.Status}}' "$OTEL_CONTAINER" 2>/dev/null || true)"
  if [ "$st" = running ]; then
    if curl -fsS -m 5 -o /dev/null "$OTLP_HEALTH_URL" 2>/dev/null; then
      COLLECTOR_STATE="running (healthy)"
    else
      COLLECTOR_STATE="running (health endpoint $OTLP_HEALTH_URL did not answer)"
    fi
    pf_ok "event-mesh collector $OTEL_CONTAINER: $COLLECTOR_STATE"
  else
    COLLECTOR_STATE="${st:-missing} -- SSK metrics are not recorded"
    pf_warn "SSK metrics are not recorded until the event-mesh $OTEL_CONTAINER runs (state: ${st:-missing}); SSK never starts it"
  fi
}

pf_hosts() {
  if hosts_ok; then
    HOSTS_STATE="$SSK_HOSTS map to 127.0.0.1"
    pf_ok "/etc/hosts maps $SSK_HOSTS"
  elif hosts_marker_present; then
    HOSTS_STATE="ssk-deployment line present, but another line maps a host elsewhere"
    pf_warn "/etc/hosts has the ssk-deployment line, but $SSK_HOSTS do not both map to 127.0.0.1 -- fix /etc/hosts by hand"
  elif hosts_add; then
    HOSTS_STATE="line added"
    pf_fixed "/etc/hosts line added: $SSK_HOSTS_LINE"
  else
    HOSTS_STATE="missing -- run: $HOSTS_ADD_CMD"
    pf_warn "/etc/hosts does not map $SSK_HOSTS (not added: no terminal, or sudo refused) -- run: $HOSTS_ADD_CMD"
  fi
}

preflight() {
  PF_FAILS=""
  PF_FAILN=0
  pf_kubernetes
  pf_docker
  pf_solace
  pf_postgres
  pf_cluster_ip
  pf_ingress_hosts
  pf_node_resources
  pf_clock
  pf_collector
  pf_hosts
  if [ "$PF_FAILN" -gt 0 ]; then
    echo "Preflight found $PF_FAILN problem(s):" >&2
    printf '%s' "$PF_FAILS" >&2
    die "preflight failed -- fix the items above, then re-run ./start.sh."
  fi
  info "preflight passed"
}

# --- Misc -----------------------------------------------------------------------------------------
on_exit() {
  local rc=$?
  # A HUP, INT or TERM inside the takeover of a stale lock leaves no
  # takeover lock behind.
  if [ "$LOCK_TAKEOVER" = 1 ]; then rmdir "$LOCK_DIR.takeover" 2>/dev/null || true; fi
  lock_release
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
  return "$rc"
}

now_ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }

elapsed_since() {   # elapsed_since T0 -> seconds with one decimal
  local t1
  t1="$(now_ms)"
  awk -v a="$1" -v b="$t1" 'BEGIN { printf "%.1f", (b - a) / 1000 }'
}
