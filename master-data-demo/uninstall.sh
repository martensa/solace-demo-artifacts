#!/bin/bash
# shellcheck disable=SC2329 # the stop_* steps run through isolated
set -euo pipefail

# =============================================================
# uninstall.sh -- remove the Master Data Distribution demo.
# =============================================================
# Removes what install.sh created, by fixed names only:
#   - namespace mdd-demo (app, Secrets mdd-solace and mdd-lake, Ingress,
#     Certificate)
#   - the demo's objects in VPN ssk on solace-2, through SEMP and by
#     name only: the Kafka sender mdd-to-ssk with its queue bindings, the
#     queues mdd.*, the replay log mdd, the client username mdd-app, the
#     ACL and client profile mdd; then the local Terraform files. VPN ssk
#     and SSK's objects in it stay: they belong to ssk-deployment.
#   - the /etc/hosts line of mdd.solace.lab (sudo, only in a terminal)
#   - registry.solace.lab/mdd/app: local images and registry tags
# With --purge-data also the demo's data in SSK:
#   - the topics mdm.changes.v1, mdm.material.v1 and mdm.material-site.v1
#   - the demo's keys in ConfigMap ssk-schemas
# The Delta tables s3://lake/ssk.mdm.material.v1 and
# s3://lake/ssk.mdm.material-site.v1 always stay: deleting a table while
# ssk-0 runs breaks the broker's handle on it. ssk-deployment/stop.sh
# removes them with the whole lake.
# Nothing is forced: what cannot be removed is listed under "Left over",
# and the exit code is 1.
#
#   ./uninstall.sh                # remove the demo, keep its data in SSK
#   ./uninstall.sh --purge-data   # also delete its topics and schema keys
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

PURGE=0
case "${1:-}" in
  "") ;;
  --purge-data) PURGE=1 ;;
  -h | --help) grep '^#   \./uninstall' "$0" | sed 's/^#   //'; exit 0 ;;
  *) echo "Usage: ./uninstall.sh [--purge-data]" >&2; exit 1 ;;
esac
[ $# -le 1 ] || { echo "Usage: ./uninstall.sh [--purge-data]" >&2; exit 1; }

TOTAL=6
DOCKER_UP=0

removed() { printf '%s\n' "$1" >>"$WORK/removed"; }
left() { printf '%s\t%s\n' "$1" "$2" >>"$WORK/left"; }   # left ITEM FIX

# isolated LABEL FUNC -- FUNC in a subshell with errexit: a die inside it
# ends only FUNC, the run goes on, and LABEL is reported as left over.
isolated() {
  local rc
  set +e
  ( set -e; "$2" )
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    left "$1 did not finish (exit $rc)" "fix the ERROR above, then re-run ./uninstall.sh"
  fi
}

# --- 1. Environment ---------------------------------------------------------------
step_environment() {
  no_xtrace
  need_cmd kubectl jq docker curl python3 timeout
  load_defaults
  work_init
  : >"$WORK/removed"
  : >"$WORK/left"
  lock_acquire
  require_lab_context
  if docker info >/dev/null 2>&1; then DOCKER_UP=1; fi
  info "context $KCTX$([ "$PURGE" = 1 ] && echo ', --purge-data: topics and schema keys go too')"
}

# --- 2. Namespace ---------------------------------------------------------------------
stop_namespace() {
  local phase
  phase="$(kubectl get namespace "$NS" --ignore-not-found -o jsonpath='{.status.phase}' --request-timeout=10s)" ||
    die "cannot read namespace $NS."
  if [ -z "$phase" ]; then
    info "namespace $NS: not there"
    return 0
  fi
  info "deleting namespace $NS (up to 180 s)"
  if kubectl delete namespace "$NS" --wait=true --timeout=180s >/dev/null 2>&1 ||
    [ -z "$(kubectl get namespace "$NS" --ignore-not-found -o name --request-timeout=10s 2>/dev/null || true)" ]; then
    removed "namespace $NS (app, Secrets, Ingress, Certificate)"
    info "namespace $NS: deleted"
  else
    left "namespace $NS still terminating" "kubectl get namespace $NS -o yaml (never patch finalizers), then re-run"
  fi
}

# --- 3. Solace: the demo's objects in VPN ssk ----------------------------------------------------
# VPN ssk belongs to ssk-deployment. Only objects with the demo's names go,
# never the VPN and never one of SSK's objects (to-ssk, from-ssk, smoke,
# #DEAD_MSG_QUEUE, the default profiles).
names_of() {   # names_of PATH FIELD -> FIELD of every object under PATH, one per line
  semp_list "$1" "$2" | jq -r --arg f "$2" '.[$f] // empty'
}

DELETED=0
vpn_delete() {   # vpn_delete PATH WHAT -- NOT_FOUND counts as gone
  semp DELETE "$1"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    info "deleted $2"
    DELETED=$((DELETED + 1))
    return 0
  fi
  semp_missing && return 0
  warn "SEMP DELETE of $2 answered HTTP $SEMP_CODE: $(semp_err)"
}

obj_present() {   # obj_present PATH -> 0 present, 1 missing; dies on any other answer
  semp GET "$1"
  semp_ok_or_die
  [ "$SEMP_CODE" = 200 ] && return 0
  semp_missing && return 1
  die "SEMP GET $1 answered HTTP $SEMP_CODE: $(semp_err)"
}

demo_queues() {   # the demo's queues in VPN ssk (prefix mdd.), one per line
  local n
  names_of "$(vpn_path)/queues" queueName >"$WORK/queues.all" || return 1
  while IFS= read -r n; do
    case "$n" in "$QUEUE_PREFIX"?*) printf '%s\n' "$n" ;; esac
  done <"$WORK/queues.all"
}

# Bottom-up: the sender (disabled, its queue bindings, the sender), the
# queues mdd.*, the replay log (disabled first), the client username,
# then the ACL profile (with its exceptions) and the client profile.
purge_demo_objects() {
  local base e n
  base="$(vpn_path)"
  e="$base/kafkaSenders/$(urlenc "$SENDER")"
  if obj_present "$e?select=kafkaSenderName"; then
    printf '{"enabled":false}\n' >"$WORK/disable.json"
    semp PATCH "$e" "$WORK/disable.json"
    semp_ok_or_die
    [ "$SEMP_CODE" = 200 ] || warn "disabling Kafka sender $SENDER answered HTTP $SEMP_CODE: $(semp_err)"
    names_of "$e/queueBindings" queueName >"$WORK/bindings.txt"
    while IFS= read -r n <&4; do
      vpn_delete "$e/queueBindings/$(urlenc "$n")" "queue binding $n of Kafka sender $SENDER"
    done 4<"$WORK/bindings.txt"
    vpn_delete "$e" "Kafka sender $SENDER"
  fi
  demo_queues >"$WORK/queues.txt"
  while IFS= read -r n <&3; do
    vpn_delete "$base/queues/$(urlenc "$n")" "queue $n"
  done 3<"$WORK/queues.txt"
  e="$base/replayLogs/$(urlenc "$REPLAY_LOG")"
  if obj_present "$e?select=replayLogName"; then
    printf '{"egressEnabled":false,"ingressEnabled":false}\n' >"$WORK/replay-off.json"
    semp PATCH "$e" "$WORK/replay-off.json"
    semp_ok_or_die
    [ "$SEMP_CODE" = 200 ] || warn "disabling replay log $REPLAY_LOG answered HTTP $SEMP_CODE: $(semp_err)"
    vpn_delete "$e" "replay log $REPLAY_LOG"
  fi
  vpn_delete "$base/clientUsernames/$(urlenc "$CLIENT_USER")" "client username $CLIENT_USER"
  vpn_delete "$base/aclProfiles/$(urlenc "$PROFILE")" "ACL profile $PROFILE"
  vpn_delete "$base/clientProfiles/$(urlenc "$PROFILE")" "client profile $PROFILE"
}

demo_objects_left() {   # sets DEMO_LEFT: the demo's objects still in VPN ssk, comma separated
  local base n
  base="$(vpn_path)"
  DEMO_LEFT=""
  if obj_present "$base/kafkaSenders/$(urlenc "$SENDER")?select=kafkaSenderName"; then
    DEMO_LEFT="$DEMO_LEFT, Kafka sender $SENDER"
  fi
  if obj_present "$base/replayLogs/$(urlenc "$REPLAY_LOG")?select=replayLogName"; then
    DEMO_LEFT="$DEMO_LEFT, replay log $REPLAY_LOG"
  fi
  if obj_present "$base/clientUsernames/$(urlenc "$CLIENT_USER")?select=clientUsername"; then
    DEMO_LEFT="$DEMO_LEFT, client username $CLIENT_USER"
  fi
  if obj_present "$base/aclProfiles/$(urlenc "$PROFILE")?select=aclProfileName"; then
    DEMO_LEFT="$DEMO_LEFT, ACL profile $PROFILE"
  fi
  if obj_present "$base/clientProfiles/$(urlenc "$PROFILE")?select=clientProfileName"; then
    DEMO_LEFT="$DEMO_LEFT, client profile $PROFILE"
  fi
  demo_queues >"$WORK/queues-left.txt"
  n="$(grep -c . "$WORK/queues-left.txt" || true)"
  [ "$n" = 0 ] || DEMO_LEFT="$DEMO_LEFT, $n queue(s) $QUEUE_PREFIX*"
  DEMO_LEFT="${DEMO_LEFT#, }"
}

stop_solace() {
  local f
  if ! _semp_creds_read; then
    left "demo objects in VPN $VPN on solace-2 (not checked: no SEMP login in the event-mesh tfvars)" \
      "deploy the event mesh, then re-run ./uninstall.sh"
    return 0
  fi
  semp GET /SEMP/v2/config/about
  if [ "$SEMP_CODE" != 200 ]; then
    left "demo objects in VPN $VPN on solace-2 (SEMP $SEMP_URL answered HTTP $SEMP_CODE)" \
      "docker start solace-1 solace-2, then re-run ./uninstall.sh"
    return 0
  fi
  if vpn_exists; then
    purge_demo_objects
    demo_objects_left
    if [ -n "$DEMO_LEFT" ]; then
      left "in VPN $VPN on solace-2: $DEMO_LEFT" "see the WARNING above, then re-run ./uninstall.sh"
      return 0
    fi
    if [ "$DELETED" -gt 0 ]; then
      removed "solace-2, VPN $VPN: the demo's $DELETED object(s) (sender $SENDER, queues $QUEUE_PREFIX*, replay log $REPLAY_LOG, client username $CLIENT_USER, profiles $PROFILE); the VPN stays"
    else
      info "no demo objects in VPN $VPN"
    fi
  else
    info "VPN $VPN not on solace-2 (SSK not deployed): no demo objects there either"
  fi
  f="$(tf_files_present | tr '\n' ' ')"
  tf_files_remove
  if [ -n "$f" ]; then
    info "removed the local Terraform files: ${f% }"
    removed "Terraform files: ${f% }"
  fi
}

# --- 4. Data in SSK (--purge-data) --------------------------------------------------------------
stop_data() {
  local t rc
  if [ "$PURGE" != 1 ]; then
    info "kept: topics $TOPIC_RAW $TOPICS_LAKE and the schema keys (--purge-data removes them)"
    return 0
  fi
  if ! k8s_exists "pod/$SSK_POD" "$SSK_NS"; then
    info "SSK is not deployed: no demo topics or schema keys left"
    return 0
  fi
  topics_read
  for t in $TOPIC_RAW $TOPICS_LAKE; do
    has_topic "$t" || continue
    rc=0
    ssk_cli topic delete "$t" >"$WORK/topic-delete.out" 2>&1 || rc=$?
    topics_read
    if has_topic "$t"; then
      tail -3 "$WORK/topic-delete.out" | indent
      left "topic $t (delete failed, exit $rc)" "see the output above"
    else
      info "topic $t: deleted"
      removed "topic $t"
    fi
  done
  if schema_keys_remove; then
    info "configmap/$SCHEMA_CM: demo keys removed"
    removed "the demo's keys in ConfigMap $SSK_NS/$SCHEMA_CM"
  else
    left "the demo's keys in ConfigMap $SSK_NS/$SCHEMA_CM" "see the output above, then re-run"
  fi
}

# --- 5. Images ---------------------------------------------------------------------------------------
stop_images() {
  local ref n=0
  if [ "$DOCKER_UP" = 1 ]; then
    docker image ls "$IMAGE_REPO" --format '{{.Repository}}:{{.Tag}}' 2>/dev/null |
      grep -v ':<none>$' >"$WORK/tags.txt" || true
    docker image ls --digests "$IMAGE_REPO" --format '{{.Repository}}@{{.Digest}}' 2>/dev/null |
      grep -v '@<none>$' >>"$WORK/tags.txt" || true
    while IFS= read -r ref <&3; do
      if docker image rm "$ref" >/dev/null 2>&1; then
        n=$((n + 1))
      elif docker image inspect "$ref" >/dev/null 2>&1; then
        left "local image $ref (in use by a container?)" "docker ps -a --filter ancestor=$ref, then re-run"
      fi
    done 3<"$WORK/tags.txt"
    [ "$n" = 0 ] || removed "$n local image reference(s) of $IMAGE_REPO"
    info "local images of $IMAGE_REPO: $n reference(s) removed"
  else
    left "local images of $IMAGE_REPO (docker not reachable)" "start Rancher Desktop, then re-run"
  fi
  if registry_purge mdd/app; then
    [ "$REG_DELETED" = 0 ] || removed "$REG_DELETED registry tag(s) of $IMAGE_REPO"
  else
    left "registry tags of $IMAGE_REPO" "docker login $REGISTRY, then re-run"
  fi
}

# --- 6. /etc/hosts --------------------------------------------------------------------------------------
stop_hosts() {
  if ! hosts_marker_present; then
    info "/etc/hosts: no $HOSTS_MARKER line"
  elif hosts_remove; then
    removed "/etc/hosts line of $MDD_HOST"
  else
    left "/etc/hosts line of $MDD_HOST" "run in a terminal: $HOSTS_REMOVE_CMD"
  fi
}

summary() {
  echo "Removed:"
  if [ -s "$WORK/removed" ]; then sed 's/^/   - /' "$WORK/removed"; else info "nothing (it was not installed)"; fi
  echo "Kept by design:"
  info "- the Delta tables s3://lake/$DELTA_DATABASE.mdm.material.v1 and .../$DELTA_DATABASE.mdm.material-site.v1"
  info "  (they go with ssk-deployment/stop.sh; a new install appends to them)"
  info "- VPN $VPN on solace-2 with SSK's own objects (ssk-deployment's)"
  if [ -s "$WORK/left" ]; then
    echo "Left over:"
    while IFS="$(printf '\t')" read -r item fix; do
      info "- $item"
      info "  fix: $fix"
    done <"$WORK/left"
    return 1
  fi
  echo "Nothing left: the demo is removed."
}

step "Environment";              step_environment
step "Namespace $NS";            isolated "step 2 (namespace)" stop_namespace
step "Solace: demo objects in VPN $VPN"; isolated "step 3 (VPN $VPN)" stop_solace
step "Data in SSK";              isolated "step 4 (topics and schema keys)" stop_data
step "Images";                   isolated "step 5 (images)" stop_images
step "/etc/hosts";               isolated "step 6 (/etc/hosts)" stop_hosts
summary || exit 1
exit 0
