#!/bin/bash
# shellcheck disable=SC2034 # a library: its callers and the envsubst templates use what it sets
# =============================================================
# lib.sh -- shared helpers of the master-data-demo scripts (install.sh,
# uninstall.sh, preflight.sh). Source it; the caller sets its own
# `set -euo pipefail`. Written for the bash 3.2 of macOS (no
# associative arrays, no mapfile).
#
# Same rules as ssk-deployment/scripts/lib.sh, whose helpers these
# mirror: the SEMP login of solace-2 is read at runtime from the
# event-mesh tfvars and never printed or copied; secrets never reach
# argv; nothing is forced or pruned; deletes go by fixed names only.
# The demo changes nothing of SSK but its own keys in the ConfigMap
# ssk-schemas (own field manager), its own Nisshi topics and its own
# objects (names mdd*) in VPN ssk.
# =============================================================

# --- Paths and fixed names -----------------------------------------------
MDD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$MDD_DIR/.." && pwd)"
EMD_TFVARS="$REPO_DIR/event-mesh-deployment/terraform/terraform.tfvars"
NS=mdd-demo
KCTX=rancher-desktop
FIELD_MANAGER=master-data-demo
PART_OF_LABEL="app.kubernetes.io/part-of=master-data-demo"
APP=mdd-app
SEED_JOB=mdd-seed
MDD_HOST=mdd.solace.lab
HOSTS_MARKER="# master-data-demo"
HOSTS_LINE="127.0.0.1 $MDD_HOST $HOSTS_MARKER"
# Printed for the user (the scripts run them only from a terminal).
HOSTS_ADD_CMD="printf '\\n%s\\n' '$HOSTS_LINE' | sudo tee -a /etc/hosts"
HOSTS_REMOVE_CMD="sudo sed -i '' '/$HOSTS_MARKER\$/d' /etc/hosts"
# SSK (ssk-deployment): the broker, its schema ConfigMap and the RustFS
# login are used, never changed (the demo's schema keys excepted).
SSK_NS="ssk-solace-lab"
SSK_POD="ssk-0"
SSK_IP=10.43.0.92
SCHEMA_CM="ssk-schemas"
RUSTFS_SECRET=rustfs-secret
DELTA_DATABASE=ssk
TOPIC_RAW=mdm.changes.v1
TOPICS_LAKE="mdm.material.v1 mdm.material-site.v1"
# Solace: VPN ssk on solace-2 belongs to ssk-deployment. solace-2 runs
# PubSub+ Standard (at most 3 Message VPNs, all in use), so the demo adds
# its objects to VPN ssk under names of its own: the client and ACL
# profile mdd, the client username mdd-app, the queues mdd.*, the replay
# log mdd and the Kafka sender mdd-to-ssk. It never changes an attribute
# of the VPN, never touches SSK's objects and never deletes the VPN.
VPN=ssk
PROFILE=mdd
QUEUE_PREFIX=mdd.
REPLAY_LOG=mdd
CLIENT_USER=mdd-app
SENDER=mdd-to-ssk
BRIDGE_QUEUES="mdd.nisshi.changes mdd.nisshi.material mdd.nisshi.material-site"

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
LOCK_BASE="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"
LOCK_BASE="${LOCK_BASE:-${TMPDIR:-/tmp}}"
LOCK_BASE="${LOCK_BASE%/}"
LOCK_DIR="$LOCK_BASE/master-data-demo.lock"
SSK_LOCK_DIR="$LOCK_BASE/ssk-deployment.lock"
LOCK_HELD=0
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
TOPICS=""
MDD_IMAGE=""
MDD_IMAGE_TAG=""
SCHEMA_KEYS_CHANGED=0
PF_FIX=0

# --- Output ---------------------------------------------------------------
step() { STEP=$((STEP + 1)); echo "== $STEP/$TOTAL $1"; }
info() { echo "   $*"; }
note() { echo "NOTE: $*"; }
warn() {
  echo "WARNING: $*" >&2
  WARN_LIST="${WARN_LIST}   - $*
"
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

# Pins the context for the whole run (as ssk-deployment does): a context
# switch in another terminal cannot redirect a later kubectl call.
require_lab_context() {
  local ctx
  ctx="$(kubectl config current-context 2>/dev/null || true)"
  [ "$ctx" = "$KCTX" ] ||
    die "kube context is '${ctx:-none}', expected '$KCTX' (kubectl config use-context $KCTX)."
  { [ -n "$WORK" ] && [ -d "$WORK" ]; } || die "require_lab_context: work_init must run first."
  printf 'apiVersion: v1\nkind: Config\ncurrent-context: %s\n' "$KCTX" >"$WORK/kube-pin.yaml"
  export KUBECONFIG="$WORK/kube-pin.yaml:${KUBECONFIG:-$HOME/.kube/config}"
  kubectl cluster-info --request-timeout=10s >/dev/null 2>&1 ||
    die "Kubernetes API not reachable (is Rancher Desktop running?)."
}

docker_ok() {
  docker info >/dev/null 2>&1 ||
    die "docker daemon not reachable via ${DOCKER_HOST:-the default socket} (is Rancher Desktop running?)."
}

work_init() {
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/mdd.XXXXXX")"
  chmod 700 "$WORK"
  trap on_exit EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# One install.sh, uninstall.sh or preflight.sh at a time (mkdir is atomic;
# a lock whose holder no longer runs is stale and taken over).
_lock_pid() { cat "$1/pid" 2>/dev/null || true; }

_pid_runs() {   # _pid_runs PID PATTERN... -> 0 when PID runs a command matching a pattern
  local pid="$1" cmd p
  shift
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  cmd="$(ps -p "$pid" -o command= 2>/dev/null || true)"
  for p in "$@"; do
    case "$cmd" in *"$p"*) return 0 ;; esac
  done
  return 1
}

lock_acquire() {
  local i pid
  for i in 1 2 3; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      echo "$$" >"$LOCK_DIR/pid"
      LOCK_HELD=1
      return 0
    fi
    pid="$(_lock_pid "$LOCK_DIR")"
    if [ -z "$pid" ]; then
      sleep 1
      pid="$(_lock_pid "$LOCK_DIR")"
    fi
    if _pid_runs "$pid" install.sh uninstall.sh preflight.sh; then
      die "another install.sh, uninstall.sh or preflight.sh of the demo is running (pid $pid) -- wait for it to finish."
    fi
    if mkdir "$LOCK_DIR.takeover" 2>/dev/null; then
      LOCK_TAKEOVER=1
      if [ -n "$pid" ] && [ "$(_lock_pid "$LOCK_DIR")" = "$pid" ]; then
        rm -rf "$LOCK_DIR"
      fi
      rmdir "$LOCK_DIR.takeover" 2>/dev/null || true
      LOCK_TAKEOVER=0
    else
      sleep 1
    fi
  done
  die "could not take the lock $LOCK_DIR (remove it and $LOCK_DIR.takeover if no demo script runs)."
}

lock_release() {
  [ "$LOCK_HELD" = 1 ] || return 0
  if [ "$(_lock_pid "$LOCK_DIR")" = "$$" ]; then
    rm -rf "$LOCK_DIR"
  fi
  LOCK_HELD=0
}

# ssk-deployment's start.sh, stop.sh or smoke.sh runs (its lock is held
# by a live run): the broker may restart or vanish under the demo.
ssk_busy() {
  _pid_runs "$(_lock_pid "$SSK_LOCK_DIR")" start.sh stop.sh smoke.sh
}

# --- Settings -------------------------------------------------------------
DEFAULT_KEYS="REGISTRY MDD_VERSION PYTHON_BASE_IMAGE"

load_defaults() {
  local k
  [ -f "$MDD_DIR/defaults.env" ] || die "defaults.env missing in $MDD_DIR."
  # shellcheck source=../defaults.env
  . "$MDD_DIR/defaults.env"
  for k in $DEFAULT_KEYS; do
    [ -n "${!k:-}" ] || die "defaults.env: $k is missing or empty."
  done
  grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' <<<"$MDD_VERSION" ||
    die "defaults.env: MDD_VERSION must look like 1.2.3."
  IMAGE_REPO="$REGISTRY/mdd/app"
}

# --- SEMP (solace-2) ---------------------------------------------------------
_tfvar() {   # _tfvar FILE KEY -> value on stdout (callers never print the login)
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

_semp_creds_read() {   # 1 when the tfvars or a key is missing (no message)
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

# semp METHOD PATH [BODYFILE] -> SEMP_CODE, SEMP_BODY, SEMP_DATE. The
# credentials reach curl only through --config; no response header goes
# to disk (SEMP answers with session cookies).
semp() {
  local m="$1" p="$2" b="${3:-}" out r=""
  [ -n "$WORK" ] || die "semp: work_init must run first."
  out="$WORK/semp.body"
  : >"$out"
  if [ -n "$b" ]; then
    r="$(curl -s -m 15 -X "$m" \
      --config <(_curl_user_cfg "$SEMP_USER" "$SEMP_PASS") \
      -H "Content-Type: application/json" \
      --data-binary "@$b" -o "$out" -w '%{http_code} %header{date}' \
      "$SEMP_URL$p" 2>/dev/null)" || true
  else
    r="$(curl -s -m 15 -X "$m" \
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

urlenc() {
  python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

semp_list() {   # semp_list PATH SELECT -> one JSON object per line (paged)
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

vpn_path() { printf '/SEMP/v2/config/msgVpns/%s\n' "$VPN"; }

vpn_exists() {   # 0 VPN ssk exists (SSK deployed), 1 it does not; dies otherwise
  semp GET "$(vpn_path)?select=msgVpnName"
  semp_ok_or_die
  [ "$SEMP_CODE" = 200 ] && return 0
  semp_missing && return 1
  die "SEMP GET of VPN $VPN answered HTTP $SEMP_CODE: $(semp_err)"
}

sender_exists() {   # 0 the demo's Kafka sender is in VPN ssk, 1 it is not; dies otherwise
  semp GET "$(vpn_path)/kafkaSenders/$SENDER?select=kafkaSenderName"
  semp_ok_or_die
  [ "$SEMP_CODE" = 200 ] && return 0
  semp_missing && return 1
  die "SEMP GET of Kafka sender $SENDER answered HTTP $SEMP_CODE: $(semp_err)"
}

# Kafka senders plus receivers of every VPN on solace-2, except the demo's
# own sender, against the broker limit.
bridge_usage() {   # -> "<used> <max>"; 1 when it cannot be read
  local max vpn used=0 n
  semp GET "/SEMP/v2/monitor?select=maxKafkaBridgeCount"
  [ "$SEMP_CODE" = 200 ] || return 1
  max="$(printf '%s' "$SEMP_BODY" | jq -r '.data.maxKafkaBridgeCount // empty' 2>/dev/null || true)"
  case "$max" in '' | *[!0-9]*) return 1 ;; esac
  semp_list /SEMP/v2/config/msgVpns msgVpnName >"$WORK/bridge-vpns.json" || return 1
  jq -r '.msgVpnName' "$WORK/bridge-vpns.json" >"$WORK/bridge-vpns.txt" || return 1
  while IFS= read -r vpn <&3; do
    [ -n "$vpn" ] || continue
    semp_list "/SEMP/v2/config/msgVpns/$(urlenc "$vpn")/kafkaSenders" kafkaSenderName >"$WORK/bridges.json" || return 1
    if [ "$vpn" = "$VPN" ]; then
      jq -r --arg s "$SENDER" 'select(.kafkaSenderName != $s) | .kafkaSenderName' \
        "$WORK/bridges.json" >"$WORK/bridges.txt" || return 1
    else
      cp "$WORK/bridges.json" "$WORK/bridges.txt"
    fi
    n="$(grep -c . "$WORK/bridges.txt" || true)"
    used=$((used + n))
    semp_list "/SEMP/v2/config/msgVpns/$(urlenc "$vpn")/kafkaReceivers" kafkaReceiverName >"$WORK/bridges.json" || return 1
    n="$(grep -c . "$WORK/bridges.json" || true)"
    used=$((used + n))
  done 3<"$WORK/bridge-vpns.txt"
  echo "$used $max"
}

# --- Kubernetes -----------------------------------------------------------------
kapply() {   # kapply FILE... -- server-side apply with the demo's field manager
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

k8s_exists() { kubectl -n "${2:-$NS}" get "$1" --request-timeout=10s >/dev/null 2>&1; }

_labels_json() {   # "k=v,k=v" -> JSON object
  jq -cn --arg s "$1" '$s | split(",") | map(select(length > 0) | split("=") |
    {(.[0]): (.[1:] | join("="))}) | add // {}'
}

_rv() { kubectl -n "${2:-$NS}" get "$1" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true; }

# apply_secret NAME ENVFILE [COMPONENT] -- the values stay in the file
# (mode 600, in $WORK) and in pipes, never in argv.
apply_secret() {
  local name="$1" f="$2" before after labels
  labels="$(_labels_json "$PART_OF_LABEL,app.kubernetes.io/name=$name,app.kubernetes.io/component=${3:-app}")"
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

secret_value() {   # secret_value NS NAME KEY -> decoded value on stdout (pipes only)
  kubectl -n "$1" get secret "$2" -o json --request-timeout=10s |
    jq -je --arg k "$3" '.data[$k] // empty | @base64d'
}

secret_sha() {   # secret_sha NAME... -> 16 hex of sha256 over the data of the Secrets in NS
  local n
  for n in "$@"; do
    kubectl -n "$NS" get secret "$n" -o json --request-timeout=10s | jq -cS '.data' ||
      die "cannot read Secret $n in namespace $NS."
  done | shasum -a 256 | cut -c1-16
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

wait_rollout() {   # wait_rollout KIND/NAME SECONDS -> 1 on timeout (WARNING)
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
    sleep 3
  done
  return 1
}

# Server-side admission dry run; Pod Security warnings fail it too (PSA
# enforce rejects only Pods, a Deployment or Job passes with a warning).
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

# k8s/NN-*.yaml into $WORK/k8s with GNU envsubst, only RENDER_VARS.
# shellcheck disable=SC2016 # the list names the variables literally
RENDER_VARS='$MDD_IMAGE $SECRETS_SHA'
render_all() {
  local v src bad
  for v in $RENDER_VARS; do
    v="${v#\$}"
    [ -n "${!v:-}" ] || die "render: $v is empty."
  done
  grep -Eq "^$IMAGE_REPO@sha256:[0-9a-f]{64}\$" <<<"$MDD_IMAGE" ||
    die "render: MDD_IMAGE must be $IMAGE_REPO@sha256:<64 hex> (got $MDD_IMAGE)."
  rm -rf "$WORK/k8s"
  mkdir -m 700 "$WORK/k8s"
  (
    for v in $RENDER_VARS; do export "${v#\$}"; done
    for src in "$MDD_DIR"/k8s/[0-9][0-9]-*.yaml; do
      # shellcheck disable=SC2094 # reads k8s/, writes $WORK/k8s/
      envsubst "$RENDER_VARS" <"$src" >"$WORK/k8s/$(basename "$src")" || exit 1
    done
  ) || die "render: envsubst failed."
  # shellcheck disable=SC2016 # a literal ${: a variable envsubst left
  bad="$(grep -l '\${' "$WORK"/k8s/*.yaml 2>/dev/null || true)"
  [ -z "$bad" ] || die "render: leftover \${ in $(echo "$bad" | xargs -n1 basename | tr '\n' ' ')"
}

# --- SSK broker: topics (Nisshi CLI in ssk-0) ------------------------------
# Every timeout runs with --foreground (Ctrl-C would wait for it otherwise).
ssk_cli() {
  timeout --foreground -k 5 60 kubectl -n "$SSK_NS" exec "$SSK_POD" -c ssk -- /nisshi "$@" </dev/null
}

topic_list() {   # -> topic names, one per line; non-zero when the list fails
  local out
  out="$(ssk_cli topic list --output json 2>/dev/null)" || return 1
  grep '^\[' <<<"$out" | jq -rs '.[0] | .[].name // empty'
}

topics_read() {   # -> TOPICS (one per line); dies after 5 failed lists
  local i
  for i in 1 2 3 4 5; do
    if TOPICS="$(topic_list)"; then
      return 0
    fi
    [ "$i" = 5 ] || sleep 3
  done
  die "topic list in pod $SSK_POD failed 5 times (kubectl -n $SSK_NS logs $SSK_POD)."
}

has_topic() { grep -Fqx -- "$1" <<<"$TOPICS"; }

# ensure_topic NAME raw|lake -- create it when missing. Every demo topic
# keeps its records forever; the lake topics are compacted (latest value
# per key) and append every record to Delta. The CLI cannot change a
# topic later: the config is set at creation.
ensure_topic() {
  local name="$1" kind="$2" rc
  local args=(--config max.message.bytes=1048588 --config retention.ms=-1)
  case "$kind" in
    raw) args+=(--config cleanup.policy=delete --config nisshi.schema.validation=false) ;;
    lake)
      [ -f "$MDD_DIR/schemas/$name.json" ] || die "lake topic $name needs schemas/$name.json."
      args+=(--config cleanup.policy=compact --config nisshi.lake.z_order=key
        --config nisshi.lake.normalize=true --config nisshi.lake.normalize.separator=_)
      ;;
    *) die "ensure_topic $name: the kind must be raw or lake (got '$kind')." ;;
  esac
  topics_read
  if has_topic "$name"; then
    info "topic $name: present"
    return 0
  fi
  rc=0
  ssk_cli topic create "$name" --partitions 1 "${args[@]}" >"$WORK/topic-create.out" 2>&1 || rc=$?
  topics_read
  if has_topic "$name"; then
    info "topic $name: created ($kind)"
    return 0
  fi
  tail -5 "$WORK/topic-create.out" | indent
  die "could not create topic $name in pod $SSK_POD (exit $rc, output above)."
}

# --- SSK broker: the demo's schema keys in ConfigMap ssk-schemas (D1) -------
# Server-side apply with the demo's own field manager and without
# --force-conflicts: SSK's own keys and labels are never touched, and a
# re-run of ssk-deployment/start.sh keeps the demo's keys (they are not
# its fields). The apply carries no labels (they belong to SSK).
_schema_cm_json() {   # _schema_cm_json with|without -> the apply body on stdout
  python3 -I - "$1" "$SSK_NS" "$SCHEMA_CM" "$MDD_DIR"/schemas/*.json <<'PY'
import json, os, sys
mode, ns, name, files = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
body = {"apiVersion": "v1", "kind": "ConfigMap",
        "metadata": {"name": name, "namespace": ns}}
if mode == "with":
    body["data"] = {os.path.basename(f): open(f).read() for f in files}
print(json.dumps(body))
PY
}

schema_keys_present() {   # -> the demo's keys that ssk-schemas holds, one per line
  local f
  kubectl -n "$SSK_NS" get configmap "$SCHEMA_CM" -o json --request-timeout=10s >"$WORK/schema-cm.json" ||
    return 1
  for f in "$MDD_DIR"/schemas/*.json; do
    jq -e --arg k "$(basename "$f")" '.data | has($k)' "$WORK/schema-cm.json" >/dev/null &&
      basename "$f"
  done
  return 0
}

schema_keys_apply() {   # sets SCHEMA_KEYS_CHANGED (1 when the keys changed)
  local before after
  before="$(_rv "configmap/$SCHEMA_CM" "$SSK_NS")"
  [ -n "$before" ] || die "ConfigMap $SCHEMA_CM missing in $SSK_NS (run ssk-deployment/start.sh first)."
  _schema_cm_json with >"$WORK/schema-apply.json" || die "could not build the schema keys."
  kubectl apply --server-side --field-manager="$FIELD_MANAGER" -f "$WORK/schema-apply.json" \
    >"$WORK/schema-apply.out" 2>&1 ||
    { indent <"$WORK/schema-apply.out"; die "could not add the demo's keys to ConfigMap $SCHEMA_CM (see above)."; }
  after="$(_rv "configmap/$SCHEMA_CM" "$SSK_NS")"
  if [ "$before" != "$after" ]; then
    SCHEMA_KEYS_CHANGED=1
    info "configmap/$SCHEMA_CM: demo keys added or changed ($(cd "$MDD_DIR/schemas" && echo *.json))"
  else
    SCHEMA_KEYS_CHANGED=0
    info "configmap/$SCHEMA_CM: demo keys unchanged"
  fi
}

schema_keys_remove() {   # 0 = no demo key left in ssk-schemas
  local left
  k8s_exists "configmap/$SCHEMA_CM" "$SSK_NS" || return 0
  _schema_cm_json without >"$WORK/schema-apply.json" || return 1
  kubectl apply --server-side --field-manager="$FIELD_MANAGER" -f "$WORK/schema-apply.json" \
    >"$WORK/schema-apply.out" 2>&1 || { indent <"$WORK/schema-apply.out"; return 1; }
  left="$(schema_keys_present)" || return 1
  [ -z "$left" ]
}

# The kubelet refreshes the projected /schema volume of ssk-0 within about
# a minute (sync period plus watch delay); the image has no shell to look.
# Settled: the pod started after the keys last changed, or 100 s passed.
SCHEMA_SETTLE_S=100
schema_keys_wait() {
  local t_keys t_pod left
  # kubectl drops managedFields from -o json unless asked for them.
  kubectl -n "$SSK_NS" get configmap "$SCHEMA_CM" -o json --show-managed-fields \
    --request-timeout=10s >"$WORK/schema-cm.json" || die "cannot read ConfigMap $SCHEMA_CM."
  t_keys="$(jq -r --arg m "$FIELD_MANAGER" \
    '[.metadata.managedFields[]? | select(.manager == $m) | .time] | max // empty' "$WORK/schema-cm.json")"
  t_pod="$(kubectl -n "$SSK_NS" get pod "$SSK_POD" -o jsonpath='{.status.startTime}' --request-timeout=10s 2>/dev/null || true)"
  [ -n "$t_keys" ] || die "ConfigMap $SCHEMA_CM holds no field of $FIELD_MANAGER (the schema step did not run)."
  if [ -n "$t_pod" ] && [[ "$t_pod" > "$t_keys" ]]; then
    info "$SSK_POD started after the schema keys changed: it reads them"
    return 0
  fi
  left="$(python3 -I -c '
import sys
from datetime import datetime, timezone
t = datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
age = (datetime.now(timezone.utc) - t).total_seconds()
print(max(0, min(int(sys.argv[2]), int(int(sys.argv[2]) - age))))
' "$t_keys" "$SCHEMA_SETTLE_S")" || die "cannot compute the schema wait."
  if [ "$left" -gt 0 ]; then
    info "waiting $left s until $SSK_POD sees the schema keys (kubelet refresh of /schema)"
    sleep "$left"
  else
    info "schema keys changed more than $SCHEMA_SETTLE_S s ago: $SSK_POD reads them"
  fi
}

# --- Image -------------------------------------------------------------------
node_arch() {   # -> the CPU architecture of the cluster node(s); 1 when mixed or unknown
  local a
  a="$(kubectl get nodes --request-timeout=10s -o jsonpath='{range .items[*]}{.status.nodeInfo.architecture}{"\n"}{end}' 2>/dev/null | sort -u)" ||
    return 1
  [ -n "$a" ] && [ "$(printf '%s\n' "$a" | wc -l | tr -d ' ')" = 1 ] || return 1
  echo "$a"
}

# 12 hex over the build context (the files .dockerignore lets in), the
# Dockerfile and the build arguments: any change gives a new tag.
srchash() {
  python3 -I - "$MDD_DIR" "$@" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
h = hashlib.sha256()
files = ["app/Dockerfile", ".dockerignore", "app/requirements.txt"]
for sub in ("app/mdd", "app/static", "schemas"):
    for d, dirs, names in os.walk(os.path.join(root, sub)):
        dirs[:] = sorted(x for x in dirs if x != "__pycache__")
        for n in names:
            if n == ".DS_Store" or n.endswith(".pyc"):
                continue
            files.append(os.path.relpath(os.path.join(d, n), root))
for rel in sorted(files):
    h.update(rel.encode() + b"\0")
    with open(os.path.join(root, rel), "rb") as fh:
        h.update(fh.read())
    h.update(b"\0")
for arg in sys.argv[2:]:
    h.update(b"arg\0" + arg.encode() + b"\0")
print(h.hexdigest()[:12])
PY
}

# build_push -> MDD_IMAGE (repo@digest), MDD_IMAGE_TAG. An image with the
# tag is reused (local store, else the lab registry); only a missing one
# is built (PyPI wheels pinned by hash). Pushed on every run.
build_push() {
  local hash arch log digest plat=() node
  hash="$(srchash "PYTHON_BASE_IMAGE=$PYTHON_BASE_IMAGE" "MDD_VERSION=$MDD_VERSION")" ||
    die "cannot hash the build context."
  MDD_IMAGE_TAG="$MDD_VERSION-$hash"
  log="$WORK/build.log"
  node="$(node_arch 2>/dev/null || true)"
  [ -z "$node" ] || plat=(--platform "linux/$node")
  if docker image inspect "$IMAGE_REPO:$MDD_IMAGE_TAG" >/dev/null 2>&1; then
    info "$IMAGE_REPO:$MDD_IMAGE_TAG present locally"
  elif docker pull ${plat[@]+"${plat[@]}"} "$IMAGE_REPO:$MDD_IMAGE_TAG" >"$log" 2>&1; then
    info "$IMAGE_REPO:$MDD_IMAGE_TAG pulled from $REGISTRY"
  else
    info "building $IMAGE_REPO:$MDD_IMAGE_TAG (unless cached: the base image from Docker Hub, wheels from PyPI)"
    if ! docker build ${plat[@]+"${plat[@]}"} \
      --build-arg "PYTHON_BASE_IMAGE=$PYTHON_BASE_IMAGE" --build-arg "MDD_VERSION=$MDD_VERSION" \
      -f "$MDD_DIR/app/Dockerfile" -t "$IMAGE_REPO:$MDD_IMAGE_TAG" "$MDD_DIR" >"$log" 2>&1; then
      tail -30 "$log" | indent
      die "docker build failed (log above)."
    fi
  fi
  arch="$(docker image inspect -f '{{.Architecture}}' "$IMAGE_REPO:$MDD_IMAGE_TAG" 2>/dev/null || true)"
  if [ -n "$node" ] && [ "$arch" != "$node" ]; then
    warn "$IMAGE_REPO:$MDD_IMAGE_TAG is '$arch', the cluster node is $node."
  fi
  if ! docker push "$IMAGE_REPO:$MDD_IMAGE_TAG" >"$log" 2>&1; then
    tail -5 "$log" | indent
    die "docker push $IMAGE_REPO:$MDD_IMAGE_TAG failed -- run 'docker login $REGISTRY' once and re-run."
  fi
  digest="$(grep -Eo 'digest: sha256:[0-9a-f]{64}' "$log" | tail -1 | cut -d' ' -f2 || true)"
  if [ -z "$digest" ]; then
    digest="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$IMAGE_REPO:$MDD_IMAGE_TAG" |
      grep "^$IMAGE_REPO@" | head -1 | cut -d@ -f2 || true)"
  fi
  grep -Eq '^sha256:[0-9a-f]{64}$' <<<"$digest" ||
    die "no registry digest for $IMAGE_REPO:$MDD_IMAGE_TAG after the push."
  MDD_IMAGE="$IMAGE_REPO@$digest"
  info "pushed $IMAGE_REPO:$MDD_IMAGE_TAG (${digest:0:19}...)"
}

# --- Lab registry (registry API with the docker login) -----------------------
REG_ACCEPT='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
REG_USER_CFG=""

# The docker login of REGISTRY as the credential helper returns it (JSON
# with Username and Secret). Callers only pipe it, never print it.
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
  [ "$rc" = 0 ] || REG_CODE=000
  REG_CODE="${REG_CODE:-000}"
}

_reg_digest() { tr -d '\r' <"$WORK/reg.hdr" | awk -F': ' 'tolower($1) == "docker-content-digest" {print $2}' | tail -1; }

_reg_tags() {   # _reg_tags REPO -> REG_TAGS (one per line, empty for no repo); 1 = unreadable
  REG_TAGS=""
  _reg_req GET "/v2/$1/tags/list"
  case "$REG_CODE" in
    200) REG_TAGS="$(jq -r '.tags // [] | .[]' "$WORK/reg.body")" || return 1 ;;
    404) ;;
    *) return 1 ;;
  esac
}

# registry_purge REPO [KEEP_TAG...] -- delete every other tag of REPO
# (an index's child manifests first). Blobs stay until the registry
# owner runs a plain garbage collect (never with --delete-untagged).
# 0 = only the kept tags are left; 1 = a WARNING says what failed.
registry_purge() {
  local repo="$1" tags tag k dig kids kfail keep="" kept="" failed=0 left
  shift
  REG_DELETED=0
  if ! _reg_login; then
    warn "no docker login for $REGISTRY found -- $repo not tidied (docker login $REGISTRY)."
    return 1
  fi
  if ! _reg_tags "$repo"; then
    warn "$REGISTRY: tags of $repo not readable (HTTP $REG_CODE)."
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
    if [ "$kfail" = 1 ]; then
      failed=1
      continue
    fi
    case " $keep " in
      *" $dig "*) ;;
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

# --- /etc/hosts -------------------------------------------------------------
hosts_ok() {   # 0 when MDD_HOST maps to 127.0.0.1 (and nowhere else)
  [ -r /etc/hosts ] || return 1
  awk -v h="$MDD_HOST" '
    { sub(/#.*/, "") }
    { for (i = 2; i <= NF; i++) if ($i == h) { if ($1 == "127.0.0.1") ok = 1; else if ($1 != "::1") other = 1 } }
    END { exit (ok && !other) ? 0 : 1 }' /etc/hosts
}

hosts_marker_present() { grep -q "$HOSTS_MARKER\$" /etc/hosts 2>/dev/null; }

_is_tty() { [ -t 0 ] && [ -t 1 ]; }

hosts_add() {   # 1 = not added (no terminal, sudo refused)
  _is_tty || return 1
  info "adding '$HOSTS_LINE' to /etc/hosts with sudo (it may ask for your password)"
  if [ -z "$(tail -c 1 /etc/hosts)" ]; then
    printf '%s\n' "$HOSTS_LINE" | sudo tee -a /etc/hosts >/dev/null || return 1
  else
    printf '\n%s\n' "$HOSTS_LINE" | sudo tee -a /etc/hosts >/dev/null || return 1
  fi
  hosts_ok
}

hosts_remove() {   # 1 = still there
  hosts_marker_present || return 0
  _is_tty || return 1
  info "removing the '$HOSTS_MARKER' line from /etc/hosts with sudo (it may ask for your password)"
  sudo sed -i '' "/$HOSTS_MARKER\$/d" /etc/hosts || return 1
  ! hosts_marker_present
}

# --- Terraform (root terraform/, local state) ----------------------------------
# tf ARGS... -- terraform in terraform/ with the solace-2 login as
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
  cd "$MDD_DIR/terraform" || die "tf: directory terraform/ missing."
  rc=0
  terraform "$@" || rc=$?
  for f in terraform.tfstate terraform.tfstate.backup errored.tfstate; do
    if [ -f "$f" ]; then chmod 600 "$f"; fi
  done
  exit "$rc"
)

tf_init() {
  tf init -input=false -no-color >"$WORK/tf-init.log" 2>&1 && return 0
  if tf validate -no-color >/dev/null 2>&1; then
    warn "terraform init failed (offline?) -- using the provider already installed in terraform/.terraform."
    return 0
  fi
  tail -20 "$WORK/tf-init.log" | indent
  die "terraform init failed (see above): it needs registry.terraform.io and GitHub releases for the solacebroker provider."
}

# _tf_state_probe TYPE.NAME -> 0 held, 1 not held (no or empty state),
# 2 unreadable. Reads the state file directly and prints nothing of it.
_tf_state_probe() {
  local rc=0
  python3 -I - "$MDD_DIR/terraform/terraform.tfstate" "$1" <<'PY' || rc=$?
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

tf_files_remove() {
  local d="$MDD_DIR/terraform"
  rm -f "$d/terraform.tfstate" "$d/terraform.tfstate.backup" "$d/errored.tfstate" \
    "$d/.terraform.tfstate.lock.info" "$d/crash.log" "$d/.terraform.lock.hcl"
  rm -f "$d"/terraform.tfstate.*.backup "$d"/crash.*.log
  rm -rf "$d/.terraform"
}

tf_files_present() {
  local d="$MDD_DIR/terraform" f
  for f in "$d/terraform.tfstate" "$d/terraform.tfstate.backup" "$d/errored.tfstate" \
    "$d/.terraform.tfstate.lock.info" "$d/crash.log" "$d/.terraform.lock.hcl" "$d/.terraform" \
    "$d"/terraform.tfstate.*.backup "$d"/crash.*.log; do
    if [ -e "$f" ]; then echo "terraform/$(basename "$f")"; fi
  done
}

# --- Preflight ------------------------------------------------------------------
# Read-only checks; with PF_FIX=1 (install.sh) the /etc/hosts line is
# added (sudo, only in a terminal). Every failure is collected with its
# fix; the run dies after the last check.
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

pf_platform() {
  local arch
  if kubectl get clusterissuer solace-lab-ca-issuer --request-timeout=10s >/dev/null 2>&1; then
    pf_ok "ClusterIssuer solace-lab-ca-issuer (lab CA)"
  else
    pf_fail "ClusterIssuer solace-lab-ca-issuer missing" "install solace-lab-infrastructure (cert-manager and the lab PKI)"
  fi
  if kubectl get ingressclass nginx --request-timeout=10s >/dev/null 2>&1; then
    pf_ok "IngressClass nginx"
  else
    pf_fail "IngressClass nginx missing" "install solace-lab-infrastructure (ingress-nginx)"
  fi
  if arch="$(node_arch)"; then
    pf_ok "cluster node: linux/$arch"
  else
    pf_warn "node architecture unknown or mixed: the image is built for the Mac's default platform"
  fi
}

pf_ssk() {
  local ready ip
  if ssk_busy; then
    pf_fail "ssk-deployment start.sh, stop.sh or smoke.sh is running" "wait until it has finished, then re-run"
  fi
  if ! kubectl get namespace "$SSK_NS" --request-timeout=10s >/dev/null 2>&1; then
    pf_fail "namespace $SSK_NS missing: SSK is not deployed" "cd ssk-deployment && ./start.sh"
    return 0
  fi
  ready="$(kubectl -n "$SSK_NS" get pod "$SSK_POD" --request-timeout=10s \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  if [ "$ready" = True ]; then
    pf_ok "SSK broker $SSK_POD Ready"
  else
    pf_fail "SSK broker $SSK_POD not Ready (${ready:-no pod})" "cd ssk-deployment && ./start.sh"
  fi
  ip="$(kubectl -n "$SSK_NS" get service ssk -o jsonpath='{.spec.clusterIP}' --request-timeout=10s 2>/dev/null || true)"
  if [ "$ip" = "$SSK_IP" ]; then pf_ok "Service ssk at $SSK_IP:9092 (bootstrap of the Kafka sender)"
  else pf_fail "Service ssk has ClusterIP '${ip:-none}', the demo expects $SSK_IP" "cd ssk-deployment && ./start.sh"; fi
  if k8s_exists "configmap/$SCHEMA_CM" "$SSK_NS"; then pf_ok "ConfigMap $SCHEMA_CM (schema registry of $SSK_POD)"
  else pf_fail "ConfigMap $SCHEMA_CM missing in $SSK_NS" "cd ssk-deployment && ./start.sh"; fi
  if k8s_exists "secret/$RUSTFS_SECRET" "$SSK_NS"; then pf_ok "Secret $RUSTFS_SECRET (RustFS login for the Delta reader)"
  else pf_fail "Secret $RUSTFS_SECRET missing in $SSK_NS" "cd ssk-deployment && ./start.sh"; fi
}

pf_docker() {
  if ! docker info >/dev/null 2>&1; then
    pf_fail "docker daemon not reachable via ${DOCKER_HOST:-the default socket}" "start Rancher Desktop"
    return 0
  fi
  pf_ok "docker daemon"
  if _reg_login; then pf_ok "docker login for $REGISTRY present"
  else pf_fail "no docker login for $REGISTRY" "docker login $REGISTRY"; fi
}

pf_bridges() {
  local usage used max need=1 free
  if ! usage="$(bridge_usage 2>/dev/null)" || [ -z "$usage" ]; then
    pf_warn "Kafka bridges of solace-2 not countable (maxKafkaBridgeCount not readable)"
    return 0
  fi
  read -r used max <<<"$usage"
  free=$((max - used))   # the demo needs 1: its sender mdd-to-ssk
  if [ "$free" -ge "$need" ]; then
    pf_ok "Kafka bridges on solace-2: $used of $max used by others, $free free (need $need)"
  else
    pf_fail "only $free of $max Kafka bridges free on solace-2, the demo needs $need" \
      "remove unused Kafka senders or receivers of solace-2"
  fi
}

# VPN ssk must exist (ssk-deployment). It holds no replay log but the
# demo's (a VPN has at most one), and the demo's objects in it exist only
# with the local Terraform state that holds them (anchor: the sender).
pf_vpn() {
  local rc=0 logs
  semp GET "$(vpn_path)?select=msgVpnName"
  if semp_missing; then
    pf_fail "VPN $VPN not on solace-2 (SSK not deployed)" "cd ../ssk-deployment && ./start.sh"
    return 0
  fi
  if [ "$SEMP_CODE" != 200 ]; then
    pf_fail "SEMP GET of VPN $VPN answered HTTP $SEMP_CODE: $(semp_err)" "docker logs solace-2"
    return 0
  fi
  pf_ok "VPN $VPN on solace-2 (ssk-deployment's; the demo adds only its own objects)"
  if ! semp_list "$(vpn_path)/replayLogs" replayLogName >"$WORK/pf-replay.json"; then
    pf_fail "the replay logs of VPN $VPN cannot be read (SEMP)" "docker logs solace-2"
    return 0
  fi
  logs="$(jq -r --arg r "$REPLAY_LOG" 'select(.replayLogName != $r) | .replayLogName' \
    "$WORK/pf-replay.json" | tr '\n' ' ')"
  if [ -n "$logs" ]; then
    pf_fail "VPN $VPN already holds replay log ${logs% } (a VPN holds at most one)" \
      "the demo needs its own replay log $REPLAY_LOG there: ask the owner of that replay log"
  fi
  semp GET "$(vpn_path)/kafkaSenders/$SENDER?select=kafkaSenderName"
  if semp_missing; then
    pf_ok "demo objects not in VPN $VPN yet (Terraform creates them)"
    return 0
  fi
  if [ "$SEMP_CODE" != 200 ]; then
    pf_fail "SEMP GET of Kafka sender $SENDER answered HTTP $SEMP_CODE: $(semp_err)" "docker logs solace-2"
    return 0
  fi
  _tf_state_probe solacebroker_msg_vpn_kafka_sender.mdd 2>/dev/null || rc=$?
  case "$rc" in
    0) pf_ok "demo objects in VPN $VPN, held by the local Terraform state" ;;
    1) pf_fail "Kafka sender $SENDER is in VPN $VPN, but the local Terraform state does not hold it" \
      "run ./uninstall.sh first; it removes the demo's objects from VPN $VPN" ;;
    *) pf_fail "the local Terraform state terraform/terraform.tfstate cannot be read" \
      "fix its permissions, or run ./uninstall.sh first (it removes the demo's objects and the state)" ;;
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
      "check event-mesh-deployment/terraform/terraform.tfvars"; return 0 ;;
    *) pf_fail "SEMP of solace-2 answered HTTP $SEMP_CODE" "docker logs solace-2"; return 0 ;;
  esac
  SOLACE_DATE="$SEMP_DATE"
  pf_bridges
  pf_vpn
}

pf_ingress_host() {
  local other
  if ! kubectl get ingress -A -o json --request-timeout=10s >"$WORK/ing.json" 2>/dev/null; then
    pf_warn "Ingresses not readable (kubectl get ingress -A)"
    return 0
  fi
  other="$(jq -r --arg h "$MDD_HOST" --arg ns "$NS" '.items[] | select(.metadata.namespace != $ns) |
    select([.spec.rules[]?.host] | index($h)) | .metadata.namespace + "/" + .metadata.name' \
    "$WORK/ing.json" 2>/dev/null | head -1)"
  if [ -z "$other" ]; then pf_ok "host $MDD_HOST free for $NS"
  else pf_fail "host $MDD_HOST already used by Ingress $other" "remove that Ingress or change its host"; fi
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
  elif [ "$skew" -gt 300 ]; then pf_fail "clock of solace-2 is off by $skew s (Rancher Desktop clock after sleep?)" \
    "restart Rancher Desktop (record timestamps and replay times depend on it)"
  elif [ "$skew" -gt 30 ]; then pf_warn "clock of solace-2 is off by $skew s"
  else pf_ok "clock of solace-2 within $skew s of the Mac"; fi
}

pf_hosts() {
  if hosts_ok; then
    pf_ok "/etc/hosts maps $MDD_HOST"
  elif hosts_marker_present; then
    pf_warn "/etc/hosts has the $HOSTS_MARKER line, but $MDD_HOST does not map to 127.0.0.1 only -- fix /etc/hosts by hand"
  elif [ "$PF_FIX" = 1 ] && hosts_add; then
    pf_fixed "/etc/hosts line added: $HOSTS_LINE"
  else
    pf_warn "/etc/hosts does not map $MDD_HOST -- run: $HOSTS_ADD_CMD"
  fi
}

preflight() {
  PF_FAILS=""
  PF_FAILN=0
  pf_platform
  pf_ssk
  pf_docker
  pf_solace
  pf_ingress_host
  pf_clock
  pf_hosts
  if [ "$PF_FAILN" -gt 0 ]; then
    echo "Preflight found $PF_FAILN problem(s):" >&2
    printf '%s' "$PF_FAILS" >&2
    die "preflight failed -- fix the items above, then re-run."
  fi
  info "preflight passed"
}

# --- Misc -------------------------------------------------------------------------
on_exit() {
  local rc=$?
  if [ "$LOCK_TAKEOVER" = 1 ]; then rmdir "$LOCK_DIR.takeover" 2>/dev/null || true; fi
  lock_release
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
  return "$rc"
}
