#!/bin/bash
# =============================================================
# lib.sh -- shared helpers of the ssk-deployment scripts. Source it;
# callers set their own `set -euo pipefail` (preflight: -uo).
# Mirrors the agent-mesh helpers, never sources them.
# =============================================================
# Paths and constants
#   SSK_DIR REPO_DIR EMD_DIR RENDER_DIR NS KCTX   fixed, from BASH_SOURCE
#   DOCKER_HOST                                   exported unconditionally
# Output (no colours)
#   step TITLE        "== n/N TITLE" (globals STEP, TOTAL)
#   info MSG          three-space indented detail line
#   warn MSG          "WARNING: MSG" on stderr, appended to WARN_LIST (and to
#                     SSK_WARN_FILE when a parent runs this script via run_child)
#   note MSG          "NOTE: MSG"
#   die MSG           "ERROR: MSG" on stderr, exit 1
#   indent            filter: indent stdin by three spaces
#   run_child CMD...  run a child script; its warnings join WARN_LIST, rc kept
#   warn_once KEY MSG warn once per run: KEY joins the exported
#                     SSK_WARNED_ONCE, so child scripts stay silent
# Guards
#   need_cmd CMD...   die when a CLI is missing
#   no_xtrace         refuse to run under set -x (secrets would be traced)
#   require_lab_context  context rancher-desktop and API reachable
#   docker_ok         docker daemon reachable through DOCKER_HOST
#   registry_login HOST  0 = the docker config has an auths entry for
#                     HOST (a hint only: a credential store can hold a
#                     login without one)
# Env
#   load_env          source defaults.env, then .env (no set -a). An empty
#                     override in .env means the default (ENV_OVERRIDES);
#                     the legacy names NISSHI_LAKE_MAINTENANCE_INTERVAL and
#                     NISSHI_LAKE_POOL_MAX_SIZE map to the new ones (one
#                     WARNING each); a non-empty NISSHI_VERSION dies (the
#                     build is pinned); the old Kafbat login keys are ignored
#   ensure_env        create .env (600) from the example, fill empty
#                     generated keys with random hex, validate them
#   env_set KEY       write KEY=$VAL into .env (value via stdin, never argv)
#   gen_hex N         N random bytes as 2N lowercase hex characters
#   validate_tunables die on a malformed tunable, pin or override (Nisshi
#                     ranges, digest and revision formats, mirror repo);
#                     WARNING for a decoded budget near the pod limit
# Names (names.yaml)
#   names_get KEY     dotted key; scalar, or one list item per line
#   check_fixed_names die when names.yaml disagrees with the fixed
#                     constants (namespaces, Postgres, hosts, marker,
#                     Kafka cluster nisshi, ClusterIP)
#   ssk_owned TYPE NAME   0 = SSK name or cleanup pattern match, not protected
#   ssk_owned_filter TYPE stdin names -> owned names on stdout
#   ssk_tf_name NAME  0 = name is owned by the Terraform root
# SEMP (solace-1 credentials read at runtime, never copied or printed)
#   semp_creds        SEMP_URL SEMP_USER SEMP_PASS from the event-mesh tfvars
#   semp_creds2       the same for solace-2 (read-only hints)
#   semp METHOD PATH [BODYFILE]  sets SEMP_CODE, SEMP_BODY, SEMP_HDR (file)
#   semp_missing      last answer is 404, or 400 with status NOT_FOUND
#   semp_ok_or_die    die on 000, 401, 403 and 5xx
#   semp_err          short error text of the last answer
#   urlenc NAME       percent-encode one path segment
#   semp_list PATH SELECT  every .data[] object (paged), one JSON per line
#   bridge_usage      "<in-use> <max>" Kafka bridges of solace-1, SSK excluded
# Postgres (compose container `postgres`, docker exec only)
#   psql_admin [ARGS] psql as postgres on DB postgres, SQL on stdin only
#   psql_db_ro DB     read-only session (default_transaction_read_only) as
#                     postgres on DB, SQL on stdin, rows -At on stdout;
#                     non-zero when Postgres or the database is missing
#   nisshi_db_clusters  Kafka clusters recorded in DB nisshi, one per line
#   pg_running        container postgres is running
#   pg_wait_ready     wait up to 60 s for pg_isready
# Kubernetes
#   kapply FILE...    server-side apply, field manager ssk-start
#   apply_secret NAME ENVFILE  Secret from a 600 env file; sets SECRET_CHANGED
#   cm_from_files NAME LABELS ANNOTATIONS FILE...  ConfigMap via SSA;
#                     sets CM_CHANGED
#   wait_ns_bootstrap wait for registry-pull-secret and the CA bundle
#   wait_rollout KIND/NAME SECONDS  rollout status, WARNING on timeout
#   wait_job NAME SECONDS  0 = Complete, 1 = Failed or timeout
#   kick_crashloop SELECTOR KIND/NAME  restart a workload whose pod waits
#                     out a CrashLoopBackOff: sts/nisshi while Postgres was
#                     down (its pod is deleted gracefully, never --force)
#   k8s_exists KIND/NAME   object exists in the namespace
#   have_crd NAME     CRD exists
# Render
#   RENDER_VARS       explicit envsubst list (the render contract)
#   render_one SRC DST LIST  envsubst with an explicit list
#   render_all        every k8s/NN-*.yaml into .rendered/k8s; the caller
#                     sources .rendered/images.env (NISSHI_IMAGE,
#                     NISSHI_REVISION) and built-images.env first. Also
#                     sets the content hashes of Secrets and schemas that
#                     the pod templates carry as annotations (a change
#                     rolls them)
#   content_sha LABEL VALUE...  16 hex of sha256 over stdin-fed values
# Terraform
#   tf ARGS           terraform -chdir=terraform with TF_VAR_* in a subshell
#   tf_init           terraform init; offline it falls back to the provider
#                     already installed in terraform/.terraform (warning)
#   tf_state_count    number of resources in the local state; exit 1
#                     (message on stderr, nothing on stdout) when it
#                     cannot be read, or is empty or missing while its
#                     .backup lists resources or cannot be read
#   tf_state_names    "<address>=<identifier>" per resource of the state
#                     (identifier attributes only, never other attributes)
# Misc
#   work_init         WORK=$(mktemp -d), trap on_exit EXIT
#   EXIT_HOOKS        space separated function names run by on_exit
#   now_ms, elapsed_since T0  millisecond timer, prints seconds (1 decimal)
#   with_demo_hook install|uninstall [ARGS]  ../ssk-mdm-demo/<x>.sh
#   demo_state_count  resources in ../ssk-mdm-demo/terraform state (exit 1
#                     when the state is unreadable)
#   demo_active_pods [SELECTOR]  pods of namespace ssk-mdm-demo not yet
#                     finished (dies when the API cannot be asked)
#   demo_installed    0 = demo state has resources (or is unreadable) or
#                     its namespace exists
#   NISSHI_HOSTS_LINE the /etc/hosts line (HOSTS_MARKER, NISSHI_HOSTS)
#   HOSTS_ADD_CMD     the sudo command that adds it (printed, never run)
#   PG_CONTAINER PG_DB PG_ROLE  lab Postgres container, database, role
#   NISSHI_IP NISSHI_CLUSTER_ID NISSHI_BOOTSTRAP  the one broker nisshi
# =============================================================

# --- Paths and constants ------------------------------------------------
SSK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$SSK_DIR/.." && pwd)"
EMD_DIR="$REPO_DIR/event-mesh-deployment"
EMD_TFVARS="$EMD_DIR/terraform/terraform.tfvars"
RENDER_DIR="$SSK_DIR/.rendered"
NS=ssk-solace-lab
KCTX=rancher-desktop
VPN=default
FIELD_MANAGER=ssk-start
PART_OF_LABEL="app.kubernetes.io/part-of=ssk-deployment"
HOSTS_MARKER="# ssk-deployment"
NISSHI_HOSTS="kafka.solace.lab lake.solace.lab"
NISSHI_HOSTS_LINE="127.0.0.1 $NISSHI_HOSTS $HOSTS_MARKER"
# printed for the user (never run here); the leading \n keeps the line off
# a last line without a final newline (hosts.sh --apply checks that itself)
HOSTS_ADD_CMD="printf '\\n%s\\n' '$NISSHI_HOSTS_LINE' | sudo tee -a /etc/hosts"
# Fixed constants that code and manifests use literally; names.yaml lists
# them as the cleanup scope and check_fixed_names keeps both in sync.
PG_CONTAINER=postgres
PG_DB=nisshi
PG_ROLE=nisshi
# The one Nisshi broker (StatefulSet and Service nisshi, names.yaml
# kafka.clusters.nisshi): Kafka cluster id and fixed ClusterIP, which is
# also its advertised listener and the target of the sender to-nisshi.
NISSHI_CLUSTER_ID=mdm
NISSHI_IP=10.43.0.92
NISSHI_BOOTSTRAP="$NISSHI_IP:9092"
DEMO_DIR="$REPO_DIR/ssk-mdm-demo"
DEMO_NS=ssk-mdm-demo

# Lab rule: docker always through the Rancher Desktop socket.
export DOCKER_HOST="unix://$HOME/.rd/docker.sock"

STEP=${STEP:-0}
TOTAL=${TOTAL:-0}
WARN_LIST=""
EXIT_HOOKS=""
WORK=""

# --- Output ---------------------------------------------------------------
step() { STEP=$((STEP + 1)); echo "== $STEP/$TOTAL $1"; }
info() { echo "   $*"; }
warn() {
  echo "WARNING: $*" >&2
  WARN_LIST="${WARN_LIST}   - $*
"
  # A parent that runs this script through run_child collects the warning
  # for its own summary (one line per warning).
  if [ -n "${SSK_WARN_FILE:-}" ]; then
    printf '%s\n' "$*" | tr '\n' ' ' >>"$SSK_WARN_FILE" 2>/dev/null &&
      printf '\n' >>"$SSK_WARN_FILE" 2>/dev/null || true
  fi
}
note() { echo "NOTE: $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
indent() { sed 's/^/   /'; }

# A warning about the configuration would otherwise repeat in every child
# script of a run (each sources lib.sh and calls load_env); the exported
# key list silences the children, and a standalone run still warns.
warn_once() {   # warn_once KEY MSG
  case " ${SSK_WARNED_ONCE:-} " in
    *" $1 "*) return 0 ;;
  esac
  SSK_WARNED_ONCE="${SSK_WARNED_ONCE:+$SSK_WARNED_ONCE }$1"
  export SSK_WARNED_ONCE
  warn "$2"
}

run_child() {   # run_child CMD [ARGS] -> rc of CMD; its warnings join WARN_LIST
  local wf rc=0 line
  [ -n "$WORK" ] || work_init
  wf="$(mktemp "$WORK/child-warn.XXXXXX")"
  SSK_WARN_FILE="$wf" "$@" || rc=$?
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    WARN_LIST="${WARN_LIST}   - ${line% }
"
  done <"$wf"
  rm -f "$wf"
  return "$rc"
}

# --- Guards ---------------------------------------------------------------
need_cmd() {
  local c f
  for c in "$@"; do
    case "$c" in
      envsubst) f=gettext ;;
      terraform) f=hashicorp/tap/terraform ;;
      shasum) f=perl ;;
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
  kubectl cluster-info --request-timeout=10s >/dev/null 2>&1 ||
    die "Kubernetes API not reachable (is Rancher Desktop running?)."
}

docker_ok() {
  docker info >/dev/null 2>&1 ||
    die "docker daemon not reachable via $DOCKER_HOST (is Rancher Desktop running?)."
}

# registry_login HOST -- 0 when the docker config has an auths entry for
# HOST: docker login writes one (also with a credsStore), docker logout
# removes it. Keys match like docker matches them: exactly, or the host
# part of an http(s):// key. 1 otherwise, also for a missing or odd
# config. Only a hint: docker may still find a login in a credential
# store without an entry (on macOS the keychain is the default), so a
# caller can only warn. Reads key names only, never a value.
registry_login() {
  python3 - "${DOCKER_CONFIG:-$HOME/.docker}/config.json" "$1" <<'PY'
import json, sys
cfg, host = sys.argv[1], sys.argv[2]
def hostname(k):
    for p in ("http://", "https://"):
        if k.startswith(p):
            k = k[len(p):]
            break
    return k.split("/", 1)[0]
try:
    with open(cfg) as fh:
        auths = json.load(fh).get("auths")
    ok = isinstance(auths, dict) and any(
        isinstance(k, str) and hostname(k) == host for k in auths)
except Exception:
    ok = False
sys.exit(0 if host and ok else 1)
PY
}

# --- Env ----------------------------------------------------------------------
# Generated secrets: KEY:bytes (hex length = 2 x bytes).
GEN_KEYS="RUSTFS_ACCESS_KEY:10 RUSTFS_SECRET_KEY:20 NISSHI_PG_PASSWORD:24 SSK_SMOKE_PASSWORD:24"

# defaults.env keys that .env may override; an empty value in .env means
# the default (.env.example: "empty or commented = default").
ENV_OVERRIDES="NISSHI_GIT_URL NISSHI_IMAGE_REPO NISSHI_CHANNEL NISSHI_PIN_DIGEST NISSHI_PIN_REVISION NISSHI_RELEASE_FLOOR NISSHI_MIRROR_REPO NISSHI_MAINTENANCE_INTERVAL NISSHI_POOL_MAX_SIZE NISSHI_PRODUCE_DECODED_BYTES LAKE_MAINT_SCHEDULE"
# Names of the two-role layout (its retired lake broker) in an old .env:
# OLD:NEW, mapped with one WARNING each.
ENV_LEGACY="NISSHI_LAKE_MAINTENANCE_INTERVAL:NISSHI_MAINTENANCE_INTERVAL NISSHI_LAKE_POOL_MAX_SIZE:NISSHI_POOL_MAX_SIZE"

load_env() {
  local k pair old new
  # shellcheck source=../defaults.env
  . "$SSK_DIR/defaults.env"
  # Only .env may set the keys below from here on: remember the defaults,
  # then clear them (and the legacy names, also from the environment).
  for k in $ENV_OVERRIDES; do
    printf -v "_SSK_DEFAULT_$k" '%s' "${!k:-}"
    unset "$k"
  done
  for pair in $ENV_LEGACY; do unset "${pair%%:*}"; done
  unset NISSHI_VERSION
  if [ -f "$SSK_DIR/.env" ]; then
    # shellcheck source=/dev/null
    . "$SSK_DIR/.env"
  fi
  # A frozen release in an old .env would deploy a build below the release
  # floor (no per-topic lake switch). The value after sourcing counts, so
  # "NISSHI_VERSION=   # comment" is empty and passes.
  [ -z "${NISSHI_VERSION:-}" ] ||
    die "NISSHI_VERSION is no longer used: the Nisshi build is pinned in defaults.env (NISSHI_PIN_*); remove it from .env"
  unset NISSHI_VERSION
  for pair in $ENV_LEGACY; do
    old="${pair%%:*}"
    new="${pair#*:}"
    [ -n "${!old:-}" ] || continue
    if [ -n "${!new:-}" ]; then
      warn_once "legacy-$old" "$old in .env is ignored ($new is set there) -- remove it from .env."
    else
      printf -v "$new" '%s' "${!old}"
      warn_once "legacy-$old" "$old in .env is a name of the retired lake broker -- used as $new; rename it in .env."
    fi
    unset "$old"
  done
  for k in $ENV_OVERRIDES; do
    [ -n "${!k:-}" ] && continue
    old="_SSK_DEFAULT_$k"
    printf -v "$k" '%s' "${!old}"
  done
  # Defaults for optional overrides (set -u safe). The keys of the old
  # Kafbat login in an old .env are ignored (Kafbat has no login now).
  RUSTFS_ACCESS_KEY="${RUSTFS_ACCESS_KEY:-}"
  RUSTFS_SECRET_KEY="${RUSTFS_SECRET_KEY:-}"
  NISSHI_PG_PASSWORD="${NISSHI_PG_PASSWORD:-}"
  SSK_SMOKE_PASSWORD="${SSK_SMOKE_PASSWORD:-}"
  RUSTFS_IMAGE="${RUSTFS_IMAGE_REPO}:${RUSTFS_IMAGE_TAG}"
}

gen_hex() { openssl rand -hex "$1"; }

env_set() {   # env_set KEY -- the value comes from the shell variable VAL
  local key="$1" f="$SSK_DIR/.env"
  [ -f "$f" ] || { (umask 077 && : >"$f"); }
  # value on stdin: never in argv or in the environment of a child
  printf '%s' "${VAL:?env_set: VAL is empty}" | python3 -c '
import os, re, sys
path, key = sys.argv[1], sys.argv[2]
val = sys.stdin.read()
lines = open(path).read().splitlines()
pat = re.compile(r"^\s*" + re.escape(key) + r"\s*=")
out, done = [], False
for line in lines:
    if pat.match(line) and not done:
        out.append(key + "=" + val)
        done = True
    elif pat.match(line):
        continue
    else:
        out.append(line)
if not done:
    out.append(key + "=" + val)
tmp = path + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as fh:
    fh.write("\n".join(out) + "\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
' "$f" "$key"
}

ensure_env() {
  local f="$SSK_DIR/.env" pair key bytes cur
  if [ ! -f "$f" ]; then
    (umask 077 && cp "$SSK_DIR/.env.example" "$f")
    info ".env created from .env.example"
  fi
  chmod 600 "$f"
  load_env
  for pair in $GEN_KEYS; do
    key="${pair%%:*}"
    bytes="${pair#*:}"
    cur="${!key:-}"
    if [ -z "$cur" ]; then
      VAL="$(gen_hex "$bytes")"
      env_set "$key"
      VAL=""
      info "$key: generated (random, stored in .env, never printed)"
    fi
  done
  load_env
  for pair in $GEN_KEYS; do
    key="${pair%%:*}"
    bytes="${pair#*:}"
    printf '%s' "${!key}" | grep -Eq "^[0-9a-f]{$((bytes * 2))}\$" ||
      die "$key in .env must be $((bytes * 2)) lowercase hex characters (empty it to regenerate)."
  done
}

validate_tunables() {
  local n u secs b
  # The pinned build refuses to start on a maintenance interval without a
  # unit, of zero or above 365 days (nisshi-broker/src/broker/
  # maintenance.rs) and on a pool size outside 2..262143
  # (nisshi-storage-sql/src/pg.rs POOL_MAX_SIZE_RANGE), as 0.8.2 did.
  printf '%s' "$NISSHI_MAINTENANCE_INTERVAL" | grep -Eq '^[1-9][0-9]{0,8}(s|m|h|d)$' ||
    die "NISSHI_MAINTENANCE_INTERVAL must look like 30m or 1h (non-zero, at most 365d)."
  n="${NISSHI_MAINTENANCE_INTERVAL%?}"
  u="${NISSHI_MAINTENANCE_INTERVAL#"$n"}"
  case "$u" in
    s) secs=$n ;;
    m) secs=$((n * 60)) ;;
    h) secs=$((n * 3600)) ;;
    d) secs=$((n * 86400)) ;;
  esac
  [ "$secs" -le $((365 * 86400)) ] ||
    die "NISSHI_MAINTENANCE_INTERVAL must be at most 365d (Nisshi refuses to start above)."
  printf '%s' "$NISSHI_POOL_MAX_SIZE" | grep -Eq '^[1-9][0-9]{0,5}$' &&
    [ "$NISSHI_POOL_MAX_SIZE" -ge 2 ] && [ "$NISSHI_POOL_MAX_SIZE" -le 262143 ] ||
    die "NISSHI_POOL_MAX_SIZE must be an integer from 2 to 262143 (Nisshi's range)."
  # Decoded produce budget (PRODUCE_DECODED_BYTES): Nisshi takes any
  # positive value; its default (at least 1 GiB) is above the pod limit.
  b="$NISSHI_PRODUCE_DECODED_BYTES"
  printf '%s' "$b" | grep -Eq '^[1-9][0-9]{0,9}$' &&
    [ "$b" -ge 16777216 ] && [ "$b" -le 4294967296 ] ||
    die "NISSHI_PRODUCE_DECODED_BYTES must be an integer from 16777216 (16 MiB) to 4294967296 (4 GiB)."
  [ "$b" -le 805306368 ] ||
    warn_once decoded-bytes "NISSHI_PRODUCE_DECODED_BYTES=$b is above 768 MiB: decoded produce batches may exceed the memory limit of pod nisshi-0 (1Gi)."
  case "$NISSHI_CHANNEL" in
    edge | release) ;;
    *) die "NISSHI_CHANNEL must be edge or release." ;;
  esac
  printf '%s' "$NISSHI_PIN_DIGEST" | grep -Eq '^sha256:[0-9a-f]{64}$' ||
    die "NISSHI_PIN_DIGEST must be sha256: plus 64 lowercase hex characters (the ghcr index digest)."
  printf '%s' "$NISSHI_PIN_REVISION" | grep -Eq '^[0-9a-f]{40}$' ||
    die "NISSHI_PIN_REVISION must be a full commit id (40 lowercase hex characters)."
  printf '%s' "$NISSHI_RELEASE_FLOOR" | grep -Eq '^[0-9a-f]{40}$' ||
    die "NISSHI_RELEASE_FLOOR must be a full commit id (40 lowercase hex characters)."
  # The mirror lives in the lab registry, next to the own images; a tag or
  # digest in the name would break the tags pin-images.sh appends.
  case "$NISSHI_MIRROR_REPO" in
    "$REGISTRY/ssk/"*) ;;
    *) die "NISSHI_MIRROR_REPO must start with $REGISTRY/ssk/ (the lab registry)." ;;
  esac
  printf '%s' "${NISSHI_MIRROR_REPO#"$REGISTRY/ssk/"}" | grep -Eq '^[a-z0-9][a-z0-9._/-]*$' ||
    die "NISSHI_MIRROR_REPO must be a repository name below $REGISTRY/ssk/ (lowercase, no tag or digest)."
  [ "$(printf '%s' "$LAKE_MAINT_SCHEDULE" | awk '{print NF}')" = 5 ] ||
    die "LAKE_MAINT_SCHEDULE must be a five-field cron expression."
}

# --- Names (names.yaml) -----------------------------------------------------
names_get() {
  python3 - "$SSK_DIR/names.yaml" "$1" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    if not isinstance(d, dict) or k not in d:
        sys.exit("names.yaml: key not found: " + sys.argv[2])
    d = d[k]
if isinstance(d, list):
    for x in d:
        print(x)
elif isinstance(d, dict):
    sys.exit("names.yaml: key is a mapping: " + sys.argv[2])
else:
    print(d)
PY
}

ssk_owned_filter() {   # ssk_owned_filter TYPE < names  -> owned names
  python3 -c '
import fnmatch, sys, yaml
n = yaml.safe_load(open(sys.argv[1]))["solace"]
typ = sys.argv[2]
exact = set()
for sect in ("terraform", "smoke"):
    for v in (n.get(sect) or {}).values():
        if isinstance(v, str):
            exact.add(v)
pats = (n.get("cleanup_patterns") or {}).get(typ) or []
prot = n.get("protected") or {}
pnames = set(prot.get("names") or [])
pprefixes = prot.get("prefixes") or []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name:
        continue
    if name in pnames or any(name.startswith(p) for p in pprefixes):
        continue
    if name in exact or any(fnmatch.fnmatchcase(name, p) for p in pats):
        print(name)
' "$SSK_DIR/names.yaml" "$1"
}

ssk_owned() {   # ssk_owned TYPE NAME
  [ -n "$(printf '%s\n' "$2" | ssk_owned_filter "$1")" ]
}

ssk_tf_name() {   # ssk_tf_name NAME -> 0 when the Terraform root owns it
  python3 -c '
import sys, yaml
t = yaml.safe_load(open(sys.argv[1]))["solace"]["terraform"]
sys.exit(0 if sys.argv[2] in [v for v in t.values() if isinstance(v, str)] else 1)
' "$SSK_DIR/names.yaml" "$1"
}

check_fixed_names() {   # names.yaml must match the constants above
  python3 - "$SSK_DIR/names.yaml" "$NS" "$DEMO_NS" "$PG_CONTAINER" "$PG_DB" \
    "$PG_ROLE" "$HOSTS_MARKER" "$NISSHI_HOSTS" "$VPN" "$NISSHI_CLUSTER_ID" \
    "$NISSHI_IP" "$NISSHI_BOOTSTRAP" <<'PY'
import sys, yaml
n = yaml.safe_load(open(sys.argv[1]))
ns, demo_ns, pgc, pgdb, pgrole, marker, hosts, vpn, cid, ip, boot = sys.argv[2:13]
want = {
    "kubernetes.namespace": ns,
    "kubernetes.demo_namespace": demo_ns,
    "kubernetes.hosts_marker": marker,
    "kubernetes.hosts": hosts.split(),
    "kubernetes.cluster_ips": [ip],
    "postgres.container": pgc,
    "postgres.database": pgdb,
    "postgres.role": pgrole,
    "solace.vpn": vpn,
    # one broker: Service, StatefulSet and Kafka cluster key nisshi
    "kafka.clusters": {"nisshi": {"cluster_id": cid, "bootstrap": boot}},
}
bad = []
for key, exp in want.items():
    d = n
    for k in key.split("."):
        d = d.get(k) if isinstance(d, dict) else None
    if d != exp:
        bad.append(f"{key}={d!r} (fixed: {exp!r})")
if bad:
    sys.exit("names.yaml differs from the fixed constants in scripts/lib.sh and "
             "the manifests: " + "; ".join(bad) + " -- these names are not "
             "configurable; restore them in names.yaml.")
PY
}

# --- SEMP -----------------------------------------------------------------------
_tfvar() {   # _tfvar FILE KEY -> value on stdout (never printed by callers)
  python3 -c '
import re, sys
pat = re.compile(r"^\s*" + re.escape(sys.argv[2]) + r"\s*=\s*\"?([^\"\n]*)\"?\s*$")
for line in open(sys.argv[1]):
    m = pat.match(line)
    if m:
        print(m.group(1))
        break
' "$1" "$2"
}

semp_creds() {
  [ -f "$EMD_TFVARS" ] ||
    die "event mesh not started (event-mesh-deployment/terraform/terraform.tfvars missing)."
  SEMP_URL="$(_tfvar "$EMD_TFVARS" solace_1_url)"
  SEMP_USER="$(_tfvar "$EMD_TFVARS" solace_1_username)"
  SEMP_PASS="$(_tfvar "$EMD_TFVARS" solace_1_password)"
  SEMP_URL="${SEMP_URL%/}"
  [ -n "$SEMP_URL" ] && [ -n "$SEMP_USER" ] && [ -n "$SEMP_PASS" ] ||
    die "solace_1_url/_username/_password not found in the event-mesh tfvars."
}

semp_creds2() {
  [ -f "$EMD_TFVARS" ] ||
    die "event mesh not started (event-mesh-deployment/terraform/terraform.tfvars missing)."
  SEMP2_URL="$(_tfvar "$EMD_TFVARS" solace_2_url)"
  SEMP2_USER="$(_tfvar "$EMD_TFVARS" solace_2_username)"
  SEMP2_PASS="$(_tfvar "$EMD_TFVARS" solace_2_password)"
  SEMP2_URL="${SEMP2_URL%/}"
  [ -n "$SEMP2_URL" ] && [ -n "$SEMP2_USER" ] && [ -n "$SEMP2_PASS" ]
}

_curl_user_cfg() {   # curl config line "user = ..." with escaped quotes
  local u="$1" p="$2"
  u="${u//\\/\\\\}"; u="${u//\"/\\\"}"
  p="${p//\\/\\\\}"; p="${p//\"/\\\"}"
  printf 'user = "%s:%s"\n' "$u" "$p"
}

# semp METHOD PATH [BODYFILE]; SEMP_TARGET=2 switches to solace-2,
# SEMP_CTYPE overrides the content type (SEMP v1 uses XML).
semp() {
  local m="$1" p="$2" b="${3:-}" url user pass out
  if [ "${SEMP_TARGET:-1}" = 2 ]; then
    url="$SEMP2_URL"; user="$SEMP2_USER"; pass="$SEMP2_PASS"
  else
    url="$SEMP_URL"; user="$SEMP_USER"; pass="$SEMP_PASS"
  fi
  [ -n "$WORK" ] || work_init
  out="$WORK/semp.body"
  SEMP_HDR="$WORK/semp.hdr"
  : >"$out"
  : >"$SEMP_HDR"
  if [ -n "$b" ]; then
    SEMP_CODE="$(curl -s -m 10 -X "$m" \
      --config <(_curl_user_cfg "$user" "$pass") \
      -H "Content-Type: ${SEMP_CTYPE:-application/json}" \
      --data-binary "@$b" -D "$SEMP_HDR" -o "$out" -w '%{http_code}' \
      "$url$p" 2>/dev/null)" || true
  else
    SEMP_CODE="$(curl -s -m 10 -X "$m" \
      --config <(_curl_user_cfg "$user" "$pass") \
      -D "$SEMP_HDR" -o "$out" -w '%{http_code}' \
      "$url$p" 2>/dev/null)" || true
  fi
  SEMP_CODE="${SEMP_CODE:-000}"
  SEMP_BODY="$(cat "$out" 2>/dev/null || true)"
}

semp_missing() {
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
    000) die "SEMP of solace-1 not reachable (start the brokers by hand: docker start solace-1 solace-2)." ;;
    401 | 403) die "SEMP of solace-1 rejected the credentials from the event-mesh tfvars (HTTP $SEMP_CODE)." ;;
    5??) die "SEMP of solace-1 answered HTTP $SEMP_CODE: $(semp_err)" ;;
  esac
}

urlenc() {
  python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

semp_list() {   # semp_list PATH SELECT -> one JSON object per line
  local path="$1" sel="$2" next sep
  case "$path" in *\?*) sep='&' ;; *) sep='?' ;; esac
  path="${path}${sep}count=100&select=$sel"
  while [ -n "$path" ]; do
    semp GET "$path"
    semp_ok_or_die
    if [ "$SEMP_CODE" != 200 ]; then
      return 1
    fi
    printf '%s' "$SEMP_BODY" | jq -c '.data[]?'
    next="$(printf '%s' "$SEMP_BODY" | jq -r '.meta.paging.nextPageUri // empty')"
    if [ -n "$next" ]; then
      path="/SEMP/${next#*/SEMP/}"
    else
      path=""
    fi
  done
}

bridge_usage() {   # -> "<in use, SSK objects excluded> <max>"
  local max vpn v n used=0 sender recv
  semp GET "/SEMP/v2/monitor?select=maxKafkaBridgeCount"
  semp_ok_or_die
  max="$(printf '%s' "$SEMP_BODY" | jq -r '.data.maxKafkaBridgeCount // empty')"
  [ -n "$max" ] || return 1
  sender="$(names_get solace.terraform.kafka_sender)"
  recv="$(names_get solace.cleanup_patterns.kafka_receivers | head -1)"
  for vpn in $(semp_list /SEMP/v2/config/msgVpns msgVpnName | jq -r '.msgVpnName'); do
    v="$(urlenc "$vpn")"
    n="$(semp_list "/SEMP/v2/config/msgVpns/$v/kafkaSenders" kafkaSenderName |
      jq -r '.kafkaSenderName' | { if [ "$vpn" = "$VPN" ]; then grep -vx "$sender" || true; else cat; fi; } |
      grep -c . || true)"
    used=$((used + n))
    n="$(semp_list "/SEMP/v2/config/msgVpns/$v/kafkaReceivers" kafkaReceiverName |
      jq -r '.kafkaReceiverName' | { if [ "$vpn" = "$VPN" ]; then
        python3 -c '
import fnmatch, sys
for l in sys.stdin:
    if not fnmatch.fnmatchcase(l.strip(), sys.argv[1]):
        sys.stdout.write(l)' "$recv"
      else cat; fi; } | grep -c . || true)"
    used=$((used + n))
  done
  echo "$used $max"
}

# --- Postgres -----------------------------------------------------------------
psql_admin() {
  docker exec -i "$PG_CONTAINER" psql -X -q -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"
}

# Read-only queries (pin-images.sh, preflight.sh, status.sh): every
# transaction of the session is read-only, -q drops the "SET" tag, terse
# errors carry no statement text. psql exits non-zero when the database is
# missing (2) and docker exec when the container is down.
psql_db_ro() {   # psql_db_ro DB < SQL -> rows (-At) on stdout
  { printf '%s\n' 'SET default_transaction_read_only = on;'; cat; } |
    docker exec -i "$PG_CONTAINER" psql -X -q -At -U postgres -d "$1" \
      -v ON_ERROR_STOP=1 -v VERBOSITY=terse
}

# Kafka clusters in DB nisshi (table `cluster` of Nisshi's PostgreSQL
# engine, in whichever namespace the broker created it), one per line;
# empty output for a database without that table.
nisshi_db_clusters() {
  psql_db_ro "$PG_DB" <<'SQL'
SELECT format('SELECT name FROM %I.cluster ORDER BY name', n.nspname)
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relname = 'cluster' AND c.relkind IN ('r', 'p')
 ORDER BY n.nspname
 LIMIT 1 \gexec
SQL
}

pg_running() {
  [ "$(docker container inspect -f '{{.State.Running}}' "$PG_CONTAINER" 2>/dev/null || true)" = true ]
}

pg_wait_ready() {
  local i
  for i in $(seq 1 30); do
    if docker exec "$PG_CONTAINER" pg_isready -q -U postgres >/dev/null 2>&1; then
      return 0
    fi
    [ "$i" = 30 ] || sleep 2
  done
  return 1
}

# --- Kubernetes -----------------------------------------------------------------
kapply() {
  local f
  for f in "$@"; do
    kubectl apply --server-side --field-manager="$FIELD_MANAGER" --force-conflicts -f "$f" | indent
  done
}

k8s_exists() { kubectl -n "$NS" get "$1" >/dev/null 2>&1; }

have_crd() { kubectl get crd "$1" >/dev/null 2>&1; }

_labels_json() {   # "k=v,k=v" -> JSON object
  jq -cn --arg s "$1" '$s | split(",") | map(select(length > 0) | split("=") |
    {(.[0]): (.[1:] | join("="))}) | add // {}'
}

_rv() { kubectl -n "$NS" get "$1" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true; }

apply_secret() {   # apply_secret NAME ENVFILE -> SECRET_CHANGED=0|1
  local name="$1" f="$2" before after labels
  labels="$(_labels_json "$PART_OF_LABEL,app.kubernetes.io/name=$name,app.kubernetes.io/component=platform")"
  before="$(_rv "secret/$name")"
  kubectl -n "$NS" create secret generic "$name" --from-env-file="$f" \
    --dry-run=client -o json |
    jq --argjson l "$labels" '.metadata.labels = ((.metadata.labels // {}) + $l)' |
    kubectl apply --server-side --field-manager="$FIELD_MANAGER" --force-conflicts -f - >/dev/null
  after="$(_rv "secret/$name")"
  SECRET_CHANGED=0
  if [ -n "$before" ] && [ "$before" != "$after" ]; then
    SECRET_CHANGED=1
    info "secret/$name: changed"
  elif [ -z "$before" ]; then
    info "secret/$name: created"
  else
    info "secret/$name: unchanged"
  fi
}

cm_from_files() {   # cm_from_files NAME LABELS ANNOTATIONS FILE... -> CM_CHANGED
  local name="$1" labels annos before after f
  local args=()
  labels="$(_labels_json "$2")"
  annos="$(_labels_json "$3")"
  shift 3
  for f in "$@"; do args+=("--from-file=$f"); done
  [ "${#args[@]}" -gt 0 ] || die "cm_from_files $name: no files."
  before="$(_rv "configmap/$name")"
  kubectl -n "$NS" create configmap "$name" "${args[@]}" --dry-run=client -o json |
    jq --argjson l "$labels" --argjson a "$annos" \
      '.metadata.labels = ((.metadata.labels // {}) + $l) |
       .metadata.annotations = ((.metadata.annotations // {}) + $a)' |
    kubectl apply --server-side --field-manager="$FIELD_MANAGER" --force-conflicts -f - >/dev/null
  after="$(_rv "configmap/$name")"
  CM_CHANGED=0
  if [ -z "$before" ]; then
    info "configmap/$name: created"
  elif [ "$before" != "$after" ]; then
    CM_CHANGED=1
    info "configmap/$name: changed"
  else
    info "configmap/$name: unchanged"
  fi
}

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

wait_rollout() {   # wait_rollout KIND/NAME SECONDS
  if ! kubectl -n "$NS" rollout status "$1" --timeout="${2}s" 2>&1 | indent; then
    warn "$1 not ready after ${2} s (kubectl -n $NS describe $1)."
    return 1
  fi
}

wait_job() {   # wait_job NAME SECONDS -> 0 Complete, 1 Failed/timeout
  local name="$1" secs="$2" end conds
  end=$(($(date +%s) + secs))
  while [ "$(date +%s)" -lt "$end" ]; do
    conds="$(kubectl -n "$NS" get job "$name" \
      -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}' 2>/dev/null || true)"
    case " $conds " in
      *" Complete "*) return 0 ;;
      *" Failed "*) return 1 ;;
    esac
    sleep 2
  done
  return 1
}

# sts/nisshi crash-loops while Postgres is down (its Kafka log lives
# there), for example after a Rancher Desktop or Mac restart until
# preflight starts the container. A pod that waits out its
# CrashLoopBackOff (up to 5 min on this node) would make the rollout wait
# time out; restart it at once instead. The pod of a StatefulSet is
# deleted gracefully (never --force: one Delta writer, one PostgreSQL
# user of cluster mdm).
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

# --- Render ---------------------------------------------------------------------
# shellcheck disable=SC2016
RENDER_VARS='$NISSHI_IMAGE $NISSHI_REVISION $KAFBAT_IMAGE $OTELCOL_IMAGE $RUSTFS_IMAGE $LAKE_MAINT_IMAGE $KCAT_IMAGE $NISSHI_MAINTENANCE_INTERVAL $NISSHI_POOL_MAX_SIZE $NISSHI_PRODUCE_DECODED_BYTES $LAKE_MAINT_SCHEDULE $OTELCOL_CONFIG_SHA $RUSTFS_ROOT_SHA $NISSHI_PG_SHA $SCHEMAS_SHA'

render_one() {   # render_one SRC DST LIST (variables must be exported by the caller)
  envsubst "$3" <"$1" >"$2"
}

# Content hash for a pod-template annotation: a change of the Secret or
# schema content changes the template, so any later apply rolls the pods,
# even when the run that changed the Secret died before the restart. The
# values go through stdin (printf is a builtin); only 64 bits of a SHA-256
# over random hex secrets are kept, which reveals nothing usable.
content_sha() {   # content_sha LABEL VALUE...
  printf '%s\n' "$@" | shasum -a 256 | cut -c1-16
}

# NISSHI_IMAGE and NISSHI_REVISION come from .rendered/images.env
# (scripts/pin-images.sh), LAKE_MAINT_IMAGE and KCAT_IMAGE from
# .rendered/built-images.env; the caller sources both first.
render_all() {
  local v src dst bad=""
  OTELCOL_CONFIG_SHA="$(shasum -a 256 "$SSK_DIR/k8s/30-otel-collector.yaml" | cut -c1-16)"
  RUSTFS_ROOT_SHA="$(content_sha rustfs-root "$RUSTFS_ACCESS_KEY" "$RUSTFS_SECRET_KEY")"
  NISSHI_PG_SHA="$(content_sha nisshi-pg "$NISSHI_PG_PASSWORD")"
  SCHEMAS_SHA="$(cd "$SSK_DIR/k8s/schemas" &&
    for f in *.json; do printf '%s\n' "$f"; cat "$f"; done | shasum -a 256 | cut -c1-16)"
  for v in $RENDER_VARS; do
    v="${v#\$}"
    [ -n "${!v:-}" ] || die "render: $v is empty."
  done
  # The pod template carries the revision (annotation
  # ssk.solace.lab/nisshi-revision, read by the revision guard of
  # pin-images.sh) and pulls the build by digest only.
  printf '%s' "$NISSHI_REVISION" | grep -Eq '^[0-9a-f]{40}$' ||
    die "render: NISSHI_REVISION in .rendered/images.env is not a full commit id (re-run ./start.sh)."
  case "$NISSHI_IMAGE" in
    *@sha256:*) ;;
    *) die "render: NISSHI_IMAGE in .rendered/images.env is not pinned by digest ($NISSHI_IMAGE)." ;;
  esac
  rm -rf "$RENDER_DIR/k8s"
  mkdir -p "$RENDER_DIR/k8s"
  chmod 700 "$RENDER_DIR" "$RENDER_DIR/k8s"
  (
    for v in $RENDER_VARS; do export "${v#\$}"; done
    for src in "$SSK_DIR"/k8s/[0-9][0-9]-*.yaml; do
      render_one "$src" "$RENDER_DIR/k8s/$(basename "$src")" "$RENDER_VARS"
    done
  )
  bad="$(grep -l '\${' "$RENDER_DIR"/k8s/*.yaml 2>/dev/null || true)"
  [ -z "$bad" ] || die "render: leftover \${ in $(echo "$bad" | xargs -n1 basename | tr '\n' ' ')"
  if ! have_crd servicemonitors.monitoring.coreos.com; then
    _drop_kind ServiceMonitor "$RENDER_DIR"/k8s/*.yaml
    warn "CRD servicemonitors.monitoring.coreos.com missing: ServiceMonitor skipped."
  fi
}

_drop_kind() {   # _drop_kind KIND FILE... -- remove documents of KIND in place
  local kind="$1"
  shift
  python3 - "$kind" "$@" <<'PY'
import sys, yaml
kind = sys.argv[1]
for path in sys.argv[2:]:
    docs = list(yaml.safe_load_all(open(path)))
    keep = [d for d in docs if d and d.get("kind") != kind]
    if len(keep) != len([d for d in docs if d]):
        with open(path, "w") as fh:
            yaml.safe_dump_all(keep, fh, sort_keys=False)
PY
}

# --- Terraform --------------------------------------------------------------------
tf() (
  umask 077
  unset TF_LOG TF_LOG_CORE TF_LOG_PROVIDER TF_LOG_PATH
  case "${1:-} ${2:-}" in
    console\ * | "state pull") die "tf: never '$1 ${2:-}' (prints secrets)." ;;
  esac
  for a in "$@"; do
    case "$a" in
      -json | -json=* | --json | -out | -out=* | --out | --out=*)
        die "tf: never $a (prints or stores secrets)." ;;
    esac
  done
  case "${1:-}" in
    init | fmt | validate | version | providers | state) ;;
    *)
      semp_creds
      [ -n "${SSK_SMOKE_PASSWORD:-}" ] || die "tf: SSK_SMOKE_PASSWORD is empty."
      export TF_VAR_solace_1_url="$SEMP_URL"
      export TF_VAR_solace_1_username="$SEMP_USER"
      export TF_VAR_solace_1_password="$SEMP_PASS"
      export TF_VAR_ssk_smoke_password="$SSK_SMOKE_PASSWORD"
      ;;
  esac
  rc=0
  terraform -chdir="$SSK_DIR/terraform" "$@" || rc=$?
  for f in terraform.tfstate terraform.tfstate.backup errored.tfstate; do
    [ -f "$SSK_DIR/terraform/$f" ] && chmod 600 "$SSK_DIR/terraform/$f"
  done
  exit "$rc"
)

# terraform init asks registry.terraform.io for the version list even when
# the locked provider is installed, so it fails offline. validate starts the
# installed provider and fails without it, so it proves the fallback works.
tf_init() {
  tf init -input=false -no-color >"$WORK/tf-init.log" 2>&1 && return 0
  if tf validate -no-color >/dev/null 2>&1; then
    warn "terraform init failed (offline?) -- using the provider already installed in terraform/.terraform."
    return 0
  fi
  indent <"$WORK/tf-init.log"
  die "terraform init failed."
}

# Identifier per resource ("<type>.<name>=<identifier>"), read from the state
# file directly: only the name attributes below are printed, never others
# (the client username holds the smoke password). An unreadable state gives
# an empty list, so the adoption guard in start.sh checks every name.
tf_state_names() {
  local f="$SSK_DIR/terraform/terraform.tfstate"
  [ -f "$f" ] || return 0
  python3 - "$f" <<'PY'
import json, sys
ids = {
    "solacebroker_msg_vpn_client_profile": "client_profile_name",
    "solacebroker_msg_vpn_acl_profile": "acl_profile_name",
    "solacebroker_msg_vpn_client_username": "client_username",
    "solacebroker_msg_vpn_queue": "queue_name",
    "solacebroker_msg_vpn_kafka_sender": "kafka_sender_name",
}
try:
    res = json.load(open(sys.argv[1])).get("resources", [])
except (OSError, ValueError):
    res = []
for r in res:
    attr = ids.get(r.get("type"))
    if not attr or r.get("mode", "managed") != "managed":
        continue
    for i in r.get("instances") or []:
        val = (i.get("attributes") or {}).get(attr) or ""
        print("%s.%s=%s" % (r["type"], r["name"], val))
PY
}

# Terraform rewrites the local state in place (truncate, then write): a
# full disk or a host crash can leave it cut off or empty while
# terraform.tfstate.backup still lists the objects (a deleted state file
# looks the same). Exit 1 then (message on stderr, nothing on stdout), so
# stop.sh neither skips the destroy nor removes the backup; the same when
# the state cannot be read (permissions, no Terraform state JSON), or is
# empty or missing while the backup cannot be read. An empty or missing
# state with a backup that is empty, missing or lists no resources counts
# as "no state", as for Terraform itself.
tf_state_count() {
  python3 - "$SSK_DIR/terraform/terraform.tfstate" <<'PY'
import json, os, sys
f = sys.argv[1]
b = f + ".backup"
def size(p):   # None = absent; a permission error is raised, not "absent"
    try:
        return os.stat(p).st_size
    except FileNotFoundError:
        return None
def count(p):
    with open(p) as fh:
        s = json.load(fh)
    if not isinstance(s, dict) or "version" not in s:
        raise ValueError("not a Terraform state")
    return len(s.get("resources") or [])
try:
    n = size(f)
    if n:
        print(count(f))
        sys.exit(0)
except Exception as e:
    sys.exit("cannot read the SSK Terraform state terraform.tfstate: %s" % e)
what = "missing" if n is None else "empty"
try:
    nb = count(b) if size(b) else 0
except Exception as e:
    sys.exit("cannot read the SSK Terraform state: terraform.tfstate is %s and terraform.tfstate.backup cannot be read: %s" % (what, e))
if nb > 0:
    sys.exit("cannot read the SSK Terraform state: terraform.tfstate is %s, terraform.tfstate.backup lists %d resource(s)" % (what, nb))
print(0)
PY
}

# --- Misc -------------------------------------------------------------------------
on_exit() {
  local rc=$? h
  # A hook runs in a subshell: a die inside it (SEMP still down during the
  # smoke cleanup) ends only that subshell, and WORK is still removed.
  for h in $EXIT_HOOKS; do
    ("$h") || true
  done
  [ -n "$WORK" ] && rm -rf "$WORK"
  return "$rc"
}

work_init() {
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/ssk.XXXXXX")"
  chmod 700 "$WORK"
  trap on_exit EXIT
}

now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }

elapsed_since() {   # elapsed_since T0 -> seconds with one decimal
  local t1
  t1="$(now_ms)"
  awk -v a="$1" -v b="$t1" 'BEGIN { printf "%.1f", (b - a) / 1000 }'
}

with_demo_hook() {   # with_demo_hook install|uninstall [ARGS]
  local x="$1" s
  shift
  s="$REPO_DIR/ssk-mdm-demo/$x.sh"
  if [ -x "$s" ]; then
    echo "== Demo: ../ssk-mdm-demo/$x.sh $*"
    "$s" "$@"
  else
    note "../ssk-mdm-demo is not there yet -- infrastructure only."
  fi
}

demo_state_count() {   # resources in the demo's Terraform state (0 if none)
  local f="$DEMO_DIR/terraform/terraform.tfstate"
  [ -f "$f" ] || { echo 0; return 0; }
  # Unreadable (for example while the demo's terraform rewrites it): exit 1,
  # so the callers refuse instead of treating it as empty.
  python3 -c '
import json, sys
try:
    print(len(json.load(open(sys.argv[1])).get("resources", [])))
except Exception as e:
    sys.exit("cannot read the demo Terraform state: %s" % e)
' "$f"
}

# Pods of the demo namespace that are not finished. A failed query dies
# (fail-closed); a missing namespace is not a failure (kubectl exits 0).
demo_active_pods() {   # demo_active_pods [LABEL-SELECTOR]
  local out
  local sel=()
  [ -n "$WORK" ] || work_init
  [ -z "${1:-}" ] || sel=(-l "$1")
  out="$(kubectl -n "$DEMO_NS" get pods ${sel[@]+"${sel[@]}"} --request-timeout=10s \
    --field-selector=status.phase!=Succeeded,status.phase!=Failed \
    -o name 2>"$WORK/demo-pods.err")" || {
    indent <"$WORK/demo-pods.err" >&2
    die "cannot list the pods of namespace $DEMO_NS -- refusing to continue."
  }
  printf '%s' "$out" | grep -c . || true
}

demo_installed() {   # 0 = the demo holds broker state or its namespace exists
  local c
  c="$(demo_state_count 2>/dev/null)" || return 0   # unreadable: assume installed
  [ "$c" -gt 0 ] && return 0
  kubectl get namespace "$DEMO_NS" --request-timeout=10s >/dev/null 2>&1
}
