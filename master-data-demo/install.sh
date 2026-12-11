#!/bin/bash
set -euo pipefail

# =============================================================
# install.sh -- deploy the Master Data Distribution demo on the lab:
# its own objects in VPN ssk on solace-2 (profiles, queues, replay log,
# Kafka sender), three topics on the SSK broker (a change log kept
# forever, two compacted lake topics with Delta tables), 24 months of
# history, and the demo app at https://mdd.solace.lab.
# =============================================================
# Idempotent: a re-run on a healthy install changes nothing (the seed
# skips, Terraform plans no change, no pod restarts) and is the recovery
# after a failure, after an SSK redeploy (its stop.sh drops the topics,
# the schema keys, the Delta tables and VPN ssk with the demo's objects)
# or after solace-2 was recreated (run ssk-deployment/start.sh first).
# One exception: topics that disagree (one lost beside live changes,
# for one) stop the run with "history inconsistent"; only a fresh start
# (./uninstall.sh --purge-data, then ./install.sh) repairs them.
# Before a step changes what a running app depends on, it leaves a
# restart mark on deployment/mdd-app, which step 10 honours, in this run
# or the next (see "Restart mark" below).
#
# Prerequisites: the event mesh (solace-2), SSK (ssk-deployment/start.sh),
# solace-lab-infrastructure (ingress-nginx, cert-manager with the lab CA,
# trust-manager, Kyverno, the lab registry); `docker login
# registry.solace.lab`; internet access to Docker Hub and PyPI when the
# image is built, and to the Terraform registry and GitHub releases (the
# solacebroker provider at terraform init).
#
# Steps:
#    1. Environment: CLIs, kube context (pinned for the run), defaults.env
#    2. Preflight: read-only checks, each failure with its fix (it adds
#       the /etc/hosts line with sudo, only in a terminal)
#    3. Image: registry.solace.lab/mdd/app, built when its tag is missing,
#       pushed, deployed by digest
#    4. Namespace mdd-demo, Secrets mdd-solace and mdd-lake, admission
#       dry run of the manifests
#    5. Bridge hold, only when the demo's Kafka sender exists and a demo
#       topic is missing: the seed's check first (python -m mdd.seed
#       --check; a seed bound to stop stops the run here), then app
#       stopped, Kafka sender disabled, bridge queues emptied, so no
#       live change lands before the history
#    6. Schema keys of the lake topics in ConfigMap ssk-schemas
#    7. Topics mdm.changes.v1 (raw, forever), mdm.material.v1 and
#       mdm.material-site.v1 (lake, compacted, forever)
#    8. History seed: 24 months, oldest first (finishes an interrupted
#       seed; skips a complete history, any live change and, with a
#       warning, a history it cannot place)
#    9. Solace: the demo's objects in VPN ssk (Terraform; enables the
#       Kafka sender), client username mdd-app, wait for the bridge
#   10. App: Deployment, Service, Certificate and Ingress mdd-app
#   11. Smoke test: one change through Solace, Nisshi and Delta
#   12. Registry tidy: older tags of registry.solace.lab/mdd/app
#   13. Summary and links
# Exit 0 when everything is deployed and the smoke test passed, else 1.
#
#   ./install.sh   # deploy or update the demo, then run the smoke test
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

case "${1:-}" in
  "") ;;
  -h | --help) sed -n '/^# Steps:/,/^#   \.\/install/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "Usage: ./install.sh" >&2; exit 1 ;;
esac

TOTAL=13
SEED_STATE="not run"
SMOKE_STATE="not run"
FAILED=0
T_START=$(date +%s)

# --- 1. Environment -------------------------------------------------------------
step_environment() {
  no_xtrace
  need_cmd kubectl jq docker terraform curl python3 envsubst openssl timeout shasum
  load_defaults
  work_init
  lock_acquire
  require_lab_context
  docker_ok
  info "context $KCTX, registry $REGISTRY, app version $MDD_VERSION"
}

# --- 3. Image ----------------------------------------------------------------------
step_image() {
  build_push
}

# --- 4. Namespace, Secrets, admission ------------------------------------------------
# mdd-solace: the password of client username mdd-app, 48 hex, generated
# once and kept while valid (step 9 sets it on solace-2).
ensure_solace_secret() {
  local state
  state="$(kubectl -n "$NS" get secret mdd-solace --ignore-not-found -o json --request-timeout=10s |
    jq -r 'if ((.data.MDD_SOLACE_PASSWORD // "") | @base64d | test("^[0-9a-f]{48}$")) then "valid" else "invalid" end')" ||
    die "cannot read Secret mdd-solace in namespace $NS."
  if [ "$state" = valid ]; then
    info "secret/mdd-solace: present (password kept)"
    return 0
  fi
  (umask 077 && { printf 'MDD_SOLACE_PASSWORD='; openssl rand -hex 24; } >"$WORK/mdd-solace.env")
  grep -Eq '^MDD_SOLACE_PASSWORD=[0-9a-f]{48}$' "$WORK/mdd-solace.env" ||
    { rm -f "$WORK/mdd-solace.env"; die "openssl rand did not return 48 hex characters."; }
  apply_secret mdd-solace "$WORK/mdd-solace.env" app
  rm -f "$WORK/mdd-solace.env"
}

# mdd-lake: the RustFS login of SSK (Secret rustfs-secret), copied through
# a mode-600 file; the Delta reader of the app uses it.
ensure_lake_secret() {
  (
    umask 077
    {
      printf 'MDD_S3_ACCESS_KEY='
      secret_value "$SSK_NS" "$RUSTFS_SECRET" RUSTFS_ACCESS_KEY
      printf '\nMDD_S3_SECRET_KEY='
      secret_value "$SSK_NS" "$RUSTFS_SECRET" RUSTFS_SECRET_KEY
      printf '\n'
    } >"$WORK/mdd-lake.env"
  ) || true
  if [ "$(grep -c . "$WORK/mdd-lake.env" 2>/dev/null || true)" != 2 ] ||
    ! grep -Eq '^MDD_S3_ACCESS_KEY=.' "$WORK/mdd-lake.env" ||
    ! grep -Eq '^MDD_S3_SECRET_KEY=.' "$WORK/mdd-lake.env"; then
    rm -f "$WORK/mdd-lake.env"
    die "Secret $RUSTFS_SECRET in $SSK_NS lacks RUSTFS_ACCESS_KEY or RUSTFS_SECRET_KEY (cd ssk-deployment && ./start.sh)."
  fi
  apply_secret mdd-lake "$WORK/mdd-lake.env" app
  rm -f "$WORK/mdd-lake.env"
}

step_namespace() {
  kapply "$MDD_DIR/k8s/00-namespace.yaml"
  wait_ns_bootstrap
  ensure_solace_secret
  ensure_lake_secret
  # shellcheck disable=SC2034 # render_all reads it (RENDER_VARS)
  SECRETS_SHA="$(secret_sha mdd-solace mdd-lake)"
  render_all
  dry_run_check "10-app.yaml" "$WORK/k8s/10-app.yaml"
  dry_run_check "20-seed-job.yaml" "$WORK/k8s/20-seed-job.yaml"
}

# --- Restart mark -----------------------------------------------------------------------
# A lasting mark on deployment/mdd-app, set BEFORE a step changes what the
# running pod depends on, so no exit in between can lose it:
# - step 7, before it creates a topic (the history follows). The seed
#   writes only into topics step 7 created, in this run or an earlier
#   one, or to finish an interrupted seed of such topics; a complete
#   history is never extended. Step 8 marks again after "seed written:"
#   as a second net.
# - step 9, when the login mdd-app is gone (VPN ssk was purged, and with
#   it the pod's session and flows), and when the Terraform plan creates
#   a system queue (the pod has no flow on it); after the apply, also a
#   failed one, the log is checked again as a second net.
# Step 10 restarts the pod while the mark is set and clears it after the
# rollout. Every check fails closed: when the Kubernetes API does not
# answer, the run stops. A Deployment created by step 10 starts fresh and
# needs no mark.
RESTART_KEY="master-data-demo/restart"

app_deployed() {   # app_deployed [FIX] -> APP_DEPLOYED 1 or 0; dies when the API does not answer
  local out
  out="$(kubectl -n "$NS" get "deployment/$APP" --ignore-not-found -o name --request-timeout=10s)" ||
    die "could not read deployment/$APP; ${1:-re-run ./install.sh}."
  APP_DEPLOYED=0
  [ -z "$out" ] || APP_DEPLOYED=1
}

mark_restart() {   # mark_restart REASON
  local fix="once the Kubernetes API answers: kubectl -n $NS rollout restart deployment/$APP, then ./install.sh"
  app_deployed "$fix"
  [ "$APP_DEPLOYED" = 1 ] || return 0
  kubectl -n "$NS" annotate "deployment/$APP" "$RESTART_KEY=$1" --overwrite \
    --request-timeout=10s >/dev/null ||
    die "could not mark deployment/$APP for a restart ($1); $fix."
  info "deployment/$APP marked for a restart ($1)"
}

restart_mark() {   # -> the pending reason, empty when none
  kubectl -n "$NS" get "deployment/$APP" -o json --request-timeout=10s |
    jq -r --arg k "$RESTART_KEY" '.metadata.annotations[$k] // empty'
}

# --- 5. Bridge hold ---------------------------------------------------------------------
# A missing topic while the demo's Kafka sender exists means the topics
# were dropped under a running bridge. The sender would write the changes
# queued meanwhile (and any new ones) into the new topics within seconds,
# before the history: the history must come first (oldest first keeps
# time lookups and compaction right). First the seed decides, without
# writing, in a Job of the new image (python -m mdd.seed --check): a run
# bound to stop ("history inconsistent", "clock behind") stops here,
# before it holds anything, so the app keeps running.
_wait_no_app_pod() {   # up to 90 s; an API error counts as "not yet"
  local i out
  # Finished pods (Failed after an eviction, Succeeded) hold no session
  # and may linger: only the others are waited for.
  for i in $(seq 1 45); do
    if out="$(kubectl -n "$NS" get pods -l "app.kubernetes.io/name=$APP" \
      --field-selector=status.phase!=Failed,status.phase!=Succeeded -o name \
      --request-timeout=10s 2>/dev/null)"; then
      [ -z "$out" ] && return 0
    fi
    sleep 2
  done
  return 1
}

seed_check() {
  local job="$SEED_JOB-check" ok=1
  kubectl -n "$NS" delete job "$job" --ignore-not-found --cascade=foreground \
    --wait=true --timeout=90s >/dev/null 2>&1 || true
  kubectl create --dry-run=client -o json -f "$WORK/k8s/20-seed-job.yaml" |
    jq --arg n "$job" '.metadata.name = $n | .spec.template.spec.containers[0].args = ["--check"]' \
      >"$WORK/seed-check.json" || die "could not render the seed check Job."
  kapply "$WORK/seed-check.json"
  wait_job "$job" 240 || ok=0
  kubectl -n "$NS" logs "job/$job" --tail=30 >"$WORK/seed-check.log" 2>&1 || true
  kubectl -n "$NS" delete job "$job" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  indent <"$WORK/seed-check.log"
  grep -q 'history inconsistent' "$WORK/seed-check.log" &&
    die "the demo topics disagree (log above); nothing was held, the app keeps running. Start over: ./uninstall.sh --purge-data, then ./install.sh."
  grep -q 'clock behind' "$WORK/seed-check.log" &&
    die "the clock is behind the stored history (log above); nothing was held, the app keeps running. Re-run ./install.sh after the time named there."
  [ "$ok" = 1 ] || die "the seed check failed or timed out (log above); nothing was held. Re-run ./install.sh."
  return 0
}

step_bridge_hold() {
  local t q missing=""
  semp_creds
  topics_read
  for t in $TOPIC_RAW $TOPICS_LAKE; do
    has_topic "$t" || missing="$missing $t"
  done
  if [ -z "$missing" ]; then
    info "every demo topic exists: nothing to hold"
    return 0
  fi
  if ! sender_exists; then
    info "Kafka sender $SENDER not in VPN $VPN yet: no live change can reach the new topics"
    return 0
  fi
  info "topic(s)$missing missing while Kafka sender $SENDER exists"
  seed_check
  info "holding the bridge"
  app_deployed
  if [ "$APP_DEPLOYED" = 1 ]; then
    kubectl -n "$NS" scale "deployment/$APP" --replicas=0 >/dev/null ||
      die "could not scale deployment/$APP to 0."
    _wait_no_app_pod || die "the pod of deployment/$APP did not stop within 90 s."
    info "deployment/$APP scaled to 0 (step 10 starts it again)"
  fi
  printf '{"enabled":false}\n' >"$WORK/disable.json"
  semp PATCH "$(vpn_path)/kafkaSenders/$SENDER" "$WORK/disable.json"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    info "Kafka sender $SENDER disabled (step 9 enables it again)"
  elif ! semp_missing; then
    die "SEMP PATCH of Kafka sender $SENDER answered HTTP $SEMP_CODE: $(semp_err)"
  fi
  printf '{}\n' >"$WORK/empty.json"
  for q in $BRIDGE_QUEUES; do
    semp PUT "/SEMP/v2/action/msgVpns/$VPN/queues/$(urlenc "$q")/deleteMsgs" "$WORK/empty.json"
    semp_ok_or_die
    if [ "$SEMP_CODE" = 200 ]; then
      info "queue $q emptied (its changes were meant for the dropped topics)"
    elif ! semp_missing; then
      warn "emptying queue $q answered HTTP $SEMP_CODE: $(semp_err)"
    fi
  done
}

# --- 6. Schema keys ------------------------------------------------------------------------
step_schemas() {
  schema_keys_apply
}

# --- 7. Topics ---------------------------------------------------------------------------------
step_topics() {
  local t missing=""
  topics_read
  for t in $TOPIC_RAW $TOPICS_LAKE; do
    has_topic "$t" || missing="$missing $t"
  done
  # A new topic gets the history (step 8), which a running pod has to
  # restore: marked before the topic exists.
  [ -z "$missing" ] || mark_restart "new topics"
  ensure_topic "$TOPIC_RAW" raw
  for t in $TOPICS_LAKE; do
    ensure_topic "$t" lake
  done
}

# --- 8. History seed -------------------------------------------------------------------------------
step_seed() {
  local ok=1 reason
  schema_keys_wait
  kubectl -n "$NS" delete job "$SEED_JOB" --ignore-not-found --cascade=foreground \
    --wait=true --timeout=90s >/dev/null 2>&1 || true
  kapply "$WORK/k8s/20-seed-job.yaml"
  wait_job "$SEED_JOB" 660 || ok=0
  kubectl -n "$NS" logs "job/$SEED_JOB" >"$WORK/seed.log" 2>&1 || true
  if [ "$ok" = 0 ] && ! grep -q '^seed written:' "$WORK/seed.log"; then
    tail -30 "$WORK/seed.log" | indent
    # DeadlineExceeded: the Job's 600 s deadline deleted its pod and log.
    reason="$(kubectl -n "$NS" get job "$SEED_JOB" --request-timeout=10s \
      -o jsonpath='{.status.conditions[?(@.type=="Failed")].reason}' 2>/dev/null || true)"
    [ -z "$reason" ] || info "job/$SEED_JOB failed: $reason"
    grep -q 'history inconsistent' "$WORK/seed.log" &&
      die "the demo topics disagree (log above): start over with ./uninstall.sh --purge-data, then ./install.sh."
    grep -q 'clock behind' "$WORK/seed.log" &&
      die "the clock is behind the stored history (log above); nothing was written. Re-run ./install.sh after the time named there."
    die "the history seed failed or timed out (log above); a re-run finishes the history."
  fi
  indent <"$WORK/seed.log"
  if grep -q '^seed written:' "$WORK/seed.log"; then
    SEED_STATE="$(grep '^seed written:' "$WORK/seed.log" | tail -1)"
    mark_restart history
  elif grep -q '^history present' "$WORK/seed.log"; then
    SEED_STATE="present (skipped)"
    if grep -q 'no history the seed can place' "$WORK/seed.log"; then
      SEED_STATE="present (not placed, left alone)"
      warn "the seed cannot place the stored history (another generator or anchor) and left it alone; to rebuild it: ./uninstall.sh --purge-data, then ./install.sh"
    fi
  else
    SEED_STATE="unknown (see the log above)"
    mark_restart history
  fi
  kubectl -n "$NS" delete job "$SEED_JOB" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

# --- 9. Solace ---------------------------------------------------------------------------------------
# Client username mdd-app: created through SEMP, not Terraform, so the
# Terraform state holds no password. The SEMP bodies with the password
# are mode-600 files in $WORK, removed after use.
ensure_client_username() {
  local path
  path="$(vpn_path)/clientUsernames/$CLIENT_USER"
  if ! (umask 077 && secret_value "$NS" mdd-solace MDD_SOLACE_PASSWORD | python3 -I -c '
import json, re, sys
pw = sys.stdin.read()
if not re.fullmatch(r"[0-9a-f]{48}", pw):
    sys.exit(1)
user, profile, post, patch = sys.argv[1:5]
body = {"clientProfileName": profile, "aclProfileName": profile,
        "enabled": True, "password": pw}
with open(patch, "w") as fh:
    json.dump(body, fh)
with open(post, "w") as fh:
    json.dump(dict(body, clientUsername=user), fh)
' "$CLIENT_USER" "$PROFILE" "$WORK/cu-post.json" "$WORK/cu-patch.json"); then
    rm -f "$WORK/cu-post.json" "$WORK/cu-patch.json"
    die "cannot read the password of Secret mdd-solace."
  fi
  semp GET "$path?select=clientUsername"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    semp PATCH "$path" "$WORK/cu-patch.json"
  elif semp_missing; then
    semp POST "$(vpn_path)/clientUsernames" "$WORK/cu-post.json"
  fi
  rm -f "$WORK/cu-post.json" "$WORK/cu-patch.json"
  semp_ok_or_die
  [ "$SEMP_CODE" = 200 ] ||
    die "SEMP of client username $CLIENT_USER answered HTTP $SEMP_CODE: $(semp_err)"
  info "client username $CLIENT_USER: enabled, password from Secret mdd-solace"
}

bridge_objects() {   # the four bridge objects as "label|monitor path", one per line
  local v q
  v="/SEMP/v2/monitor/msgVpns/$VPN/kafkaSenders/$SENDER"
  printf '%s\n' "Kafka sender $SENDER|$v"
  for q in $BRIDGE_QUEUES; do
    printf '%s\n' "queue binding $q|$v/queueBindings/$(urlenc "$q")"
  done
}

bridge_down() {   # -> the lines of $WORK/bridge.txt whose object is not up
  local label path
  while IFS='|' read -r label path <&3; do
    semp GET "$path?select=up,failureReason"
    semp_ok_or_die
    [ "$(printf '%s' "$SEMP_BODY" | jq -r '.data.up // false' 2>/dev/null || true)" = true ] ||
      printf '%s|%s\n' "$label" "$path"
  done 3<"$WORK/bridge.txt"
}

wait_bridge() {   # up to 60 s; on timeout the failureReason of each object, then die
  local i down label path why
  bridge_objects >"$WORK/bridge.txt"
  for i in $(seq 1 30); do
    down="$(bridge_down)" || exit 1
    if [ -z "$down" ]; then
      info "Kafka sender $SENDER and its three queue bindings: up"
      return 0
    fi
    [ "$i" = 30 ] || sleep 2
  done
  printf '%s\n' "$down" >"$WORK/bridge-down.txt"
  while IFS='|' read -r label path <&3; do
    semp GET "$path?select=up,failureReason"
    why="$(printf '%s' "$SEMP_BODY" | jq -r '.data.failureReason // empty' 2>/dev/null || true)"
    info "$label: not up -- ${why:-no failure reason (HTTP $SEMP_CODE)}"
  done 3<"$WORK/bridge-down.txt"
  die "the Kafka bridge of VPN $VPN is not up after 60 s (reasons above). It connects to $SSK_IP:9092: check pod $SSK_POD, then re-run ./install.sh."
}

step_solace() {
  local rc=0
  semp_creds
  # The login gone means VPN ssk was purged (SSK redeployed, solace-2
  # recreated): a running pod lost its session and its flows. Marked
  # before anything is created again.
  semp GET "$(vpn_path)/clientUsernames/$CLIENT_USER?select=clientUsername"
  semp_ok_or_die
  if semp_missing; then
    mark_restart solace
  elif [ "$SEMP_CODE" != 200 ]; then
    die "SEMP GET of client username $CLIENT_USER answered HTTP $SEMP_CODE: $(semp_err)"
  fi
  tf_init
  # A system queue Terraform creates (again) has no flow in a running pod:
  # marked from the plan, before the apply, and from the apply log (also
  # of a failed apply) as a second net.
  if ! tf plan -input=false -no-color >"$WORK/tf-plan.log" 2>&1; then
    tail -30 "$WORK/tf-plan.log" | indent
    die "terraform plan failed (see above); re-run ./install.sh."
  fi
  if grep -q -E 'solacebroker_msg_vpn_queue\.system\[.*\] (will be created|must be replaced)' "$WORK/tf-plan.log"; then
    mark_restart solace
  fi
  tf apply -auto-approve -input=false -no-color >"$WORK/tf-apply.log" 2>&1 || rc=$?
  if grep -q -E '^[[:space:]]*solacebroker_msg_vpn_queue\.system\[.*\]: Creation complete' "$WORK/tf-apply.log"; then
    mark_restart solace
  fi
  if [ "$rc" != 0 ]; then
    tail -30 "$WORK/tf-apply.log" | indent
    die "terraform apply failed (see above); re-run ./install.sh."
  fi
  grep -E '^(Apply complete|No changes)|: (Creation|Modifications|Destruction) complete' \
    "$WORK/tf-apply.log" | indent || true
  _tf_state_probe solacebroker_msg_vpn_kafka_sender.mdd ||
    die "terraform apply left no Kafka sender $SENDER in the state."
  ensure_client_username
  wait_bridge
}

# --- 10. App ---------------------------------------------------------------------------------------------
# A pending restart mark (steps 7 to 9, this run or an earlier one)
# restarts the running pod: it restores its golden records and binds its
# queues again. Not needed when the apply changed the pod template or the
# Deployment comes back from 0 replicas (bridge hold): a new pod starts
# anyway. Other changes (replicas 2 to 1, fields outside the template)
# keep the old pod, so they restart it too. The mark goes once the
# rollout is done.
_app_shape() {   # -> {"r": replicas, "t": pod template} as JSON
  kubectl -n "$NS" get "deployment/$APP" -o json --request-timeout=10s |
    jq -c '{r: (.spec.replicas // 1), t: .spec.template}'
}

step_app() {
  local before="" after why=""
  app_deployed
  if [ "$APP_DEPLOYED" = 1 ]; then
    before="$(_app_shape)" || die "could not read deployment/$APP."
    why="$(restart_mark)" || die "could not read deployment/$APP."
  fi
  kapply "$WORK/k8s/10-app.yaml"
  after="$(_app_shape)" || die "could not read deployment/$APP."
  if [ -n "$why" ] && [ -n "$before" ] &&
    jq -en --argjson b "$before" --argjson a "$after" '$b.t == $a.t and $b.r != 0' >/dev/null; then
    kubectl -n "$NS" rollout restart "deployment/$APP" >/dev/null ||
      die "could not restart deployment/$APP."
    info "deployment/$APP restarted ($why): it restores its golden records and binds its queues again"
  fi
  wait_rollout "deployment/$APP" 240 || die "deployment/$APP did not become ready (kubectl -n $NS logs deploy/$APP)."
  if [ -n "$why" ]; then
    kubectl -n "$NS" annotate "deployment/$APP" "$RESTART_KEY-" >/dev/null ||
      warn "could not clear the restart mark $RESTART_KEY of deployment/$APP"
  fi
}

# --- 11. Smoke test ---------------------------------------------------------------------------------------
# Through the app (POST /api/smoke): the hub publishes one change, which
# must reach the change log, the lake topic of its entity and its Delta
# table. The app answers 409 until it is connected; retried for 120 s.
SMOKE_PY='
import json, sys, time, urllib.error, urllib.request
deadline = time.monotonic() + 120
while True:
    req = urllib.request.Request("http://127.0.0.1:8080/api/smoke", data=b"{}",
                                 method="POST", headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=150) as r:
            sys.stdout.write(r.read().decode())
            sys.exit(0)
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="replace")[:300]
        if e.code == 409 and time.monotonic() < deadline:
            time.sleep(3)
            continue
        sys.stdout.write(json.dumps({"ok": False, "error": "HTTP %d: %s" % (e.code, body)}))
        sys.exit(1)
    except OSError as e:
        if time.monotonic() < deadline:
            time.sleep(3)
            continue
        sys.stdout.write(json.dumps({"ok": False, "error": str(e)}))
        sys.exit(1)
'

step_smoke() {
  timeout --foreground -k 5 330 kubectl -n "$NS" exec "deployment/$APP" -c app -- \
    python3 -I -c "$SMOKE_PY" >"$WORK/smoke.json" 2>"$WORK/smoke.err" || true
  if jq -e '.ok == true' "$WORK/smoke.json" >/dev/null 2>&1; then
    jq -r '"change \(.event_id) on \(.topic)", (.steps | to_entries[] |
      "\(.key): after \(.value.seconds) s" + (if .value.key then ", key \(.value.key)" else "" end))' \
      "$WORK/smoke.json" | indent
    SMOKE_STATE="passed"
    return 0
  fi
  FAILED=1
  SMOKE_STATE="FAILED"
  if jq -e . "$WORK/smoke.json" >/dev/null 2>&1; then
    jq -r '(.error // empty), (.steps // {} | to_entries[] | "\(.key): after \(.value.seconds) s")' \
      "$WORK/smoke.json" | indent
  else
    tail -5 "$WORK/smoke.err" | indent
  fi
  warn "smoke test failed: the change did not reach every stage (above); kubectl -n $NS logs deploy/$APP"
}

# --- 12. Registry tidy ----------------------------------------------------------------------------------------
step_registry_tidy() {
  registry_purge mdd/app "$MDD_IMAGE_TAG" || true
}

# --- 13. Summary --------------------------------------------------------------------------------------------------
step_summary() {
  info "demo UI:   https://$MDD_HOST"
  info "topics:    https://kafka.solace.lab (Kafbat UI, mdm.*)"
  info "lake:      https://lake.solace.lab (bucket lake, $DELTA_DATABASE.mdm.material.v1, $DELTA_DATABASE.mdm.material-site.v1)"
  info "broker:    solace-2, VPN $VPN shared with SSK, demo objects mdd* (SEMP $SEMP_URL)"
  info "image:     $IMAGE_REPO:$MDD_IMAGE_TAG"
  info "history:   $SEED_STATE"
  info "smoke:     $SMOKE_STATE"
  hosts_ok || info "hosts:     $MDD_HOST is not in /etc/hosts -- run: $HOSTS_ADD_CMD"
  if [ -n "$WARN_LIST" ]; then
    echo "Warnings:"
    printf '%s' "$WARN_LIST"
  fi
  info "done in $(($(date +%s) - T_START)) s"
}

step "Environment";                          step_environment
step "Preflight";                            PF_FIX=1; preflight
step "Image $IMAGE_REPO";                    step_image
step "Namespace $NS";                        step_namespace
step "Bridge hold (only for topics lost under a live sender)"; step_bridge_hold
step "Schema keys in $SSK_NS/$SCHEMA_CM";    step_schemas
step "Topics";                               step_topics
step "History seed";                         step_seed
step "Solace: demo objects in VPN $VPN";     step_solace
step "App $APP";                             step_app
step "Smoke test";                           step_smoke
step "Registry tidy";                        step_registry_tidy
step "Summary";                              step_summary
exit "$FAILED"
