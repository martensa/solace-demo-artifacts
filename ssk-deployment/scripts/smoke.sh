#!/bin/bash
set -euo pipefail

# =============================================================
# smoke.sh -- end-to-end smoke test of the SSK infrastructure.
# =============================================================
# One broker, nisshi (pod nisshi-0), carries the Solace bridge and the
# Delta lake; every Kafka call runs inside that pod. Proves, per run
# (RUN_ID), with timings:
#   Solace -> Kafka   REST publish into VPN default -> queue
#                     ssk.smoke.in -> sender to-nisshi -> raw topic
#                     ssk.smoke.in.v1 (read with kcat)
#   Kafka -> Solace   record on raw topic ssk.smoke.out.v1 -> receiver
#                     ssk-smoke-rx -> queue ssk.smoke.out
#   Lake (Delta)      record on lake topic ssk.smoke.lake.v1 -> new
#                     WRITE commit on s3://lake/nisshi.ssk.smoke.lake.v1;
#                     the raw topics have no Delta table
#   Schema guard      topic ssk.smoke.noschema.v1, with neither a schema
#                     nor nisshi.schema.validation=false, refuses the
#                     produce: UNKNOWN_SERVER_ERROR, and the broker log
#                     names TopicWithoutSchema
# Topic contract: the raw topics are deleted and re-created per run with
# nisshi.schema.validation=false and retention.ms=3600000; the lake topic
# (schema file + nisshi.lake.z_order=key + retention.ms=3600000) and its
# Delta table are kept across runs (deleting the table would break the
# broker's cached table handle). A produce that answers REQUEST_TIMED_OUT
# or gets no answer in time may still be stored: it is never retried,
# the queue count or the Delta commit decides.
# Then removes every runtime object it created (receiver, bindings,
# queues, raw and guard topics) and the consumer groups of the smoke
# receiver (Job k8s/smoke/groups-job.yaml; a problem there is a
# warning). Every delete goes through the name list (names.yaml). Side
# effect (decision 2): the guaranteed smoke messages are also copied by
# DMR into queue q on solace-2.
#
#   ./scripts/smoke.sh               # full smoke test
#   ./scripts/smoke.sh --skip-lake   # bridge directions only (no lake, no guard)
#   ./scripts/smoke.sh --keep        # keep the objects for debugging
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

KEEP=0
SKIP_LAKE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP=1 ;;
    --skip-lake) SKIP_LAKE=1 ;;
    -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
  shift
done

no_xtrace
load_env
work_init
require_lab_context
semp_creds

# REST messaging port of VPN default on solace-1 (host port 9000).
REST_URL="http://127.0.0.1:9000"
BOOTSTRAP="nisshi.$NS.svc.cluster.local:9092"

RUN_ID="r$(date -u +%Y%m%d%H%M%S)-$(openssl rand -hex 2)"
V="/SEMP/v2/config/msgVpns/$(urlenc "$VPN")"
M="/SEMP/v2/monitor/msgVpns/$(urlenc "$VPN")"
SENDER="$(names_get solace.terraform.kafka_sender)"
DMQ="$(names_get solace.terraform.dmq)"
SMOKE_USER="$(names_get solace.terraform.client_username)"
Q_IN="$(names_get solace.smoke.queue_in)"
Q_OUT="$(names_get solace.smoke.queue_out)"
RX="$(names_get solace.smoke.kafka_receiver)"
TP_IN="$(names_get solace.smoke.topic_in_prefix)"
TP_OUT="$(names_get solace.smoke.topic_out_prefix)"
T_IN=ssk.smoke.in.v1
T_OUT=ssk.smoke.out.v1
T_LAKE=ssk.smoke.lake.v1
T_NOSCHEMA=ssk.smoke.noschema.v1
# Explicit Kafka retention of every smoke topic (topic contract).
RETENTION_MS=3600000
LAKE_JOB=ssk-smoke-lake-check
GROUPS_JOB=ssk-smoke-groups
GROUP_PATTERN=""
SE="$(urlenc "$SENDER")"

# Own images of the last start: lake-maint runs both smoke Jobs.
LAKE_MAINT_IMAGE="${LAKE_MAINT_IMAGE:-}"
if [ -f "$RENDER_DIR/built-images.env" ]; then
  # shellcheck source=/dev/null
  . "$RENDER_DIR/built-images.env"
fi

R_S2K="FAIL|not run"
R_K2S="FAIL|not run"
R_LAKE="FAIL|not run"
R_GUARD="FAIL|not run"
R_CLEAN="FAIL|not run"
[ "$SKIP_LAKE" = 0 ] || { R_LAKE="SKIP|--skip-lake"; R_GUARD="SKIP|--skip-lake"; }
CLEANED=0

# --- Preconditions -----------------------------------------------------------------
semp GET /SEMP/v2/config/about
semp_ok_or_die
[ "$SEMP_CODE" = 200 ] || die "SEMP of solace-1 answered HTTP $SEMP_CODE."
[ -n "$SSK_SMOKE_PASSWORD" ] || die "SSK_SMOKE_PASSWORD empty (run ./start.sh)."
for o in pod/nisshi-0 deploy/kcat; do
  k8s_exists "$o" || die "$o missing in $NS (run ./start.sh)."
done
semp GET "$V/kafkaSenders/$SE?select=kafkaSenderName"
semp_ok_or_die
[ "$SEMP_CODE" = 200 ] || die "Kafka sender $SENDER missing in VPN $VPN (run ./start.sh)."

# --- Helpers -------------------------------------------------------------------------
# Every Kafka call runs in the broker pod against its own listener: topic
# commands default to tcp://127.0.0.1:9092, cat produce defaults to the
# advertised address and gets --broker. The CLI prints results on stdout
# and its logs on stderr; exit 4 = the broker refused (its error code is
# in the --output json answer), and an existing topic is refused too.
nisshi_x() { kubectl -n "$NS" exec nisshi-0 -- /nisshi "$@" </dev/null; }

topic_list() {   # -> topic names on nisshi (non-zero when the list fails)
  local out
  out="$(nisshi_x topic list --output json 2>/dev/null)" || return 1
  # Readers that stop early would break the pipe under pipefail: grep and
  # jq read everything, jq keeps the first JSON array line.
  grep '^\[' <<<"$out" | jq -rs '.[0] | .[].name // empty'
}

topic_present() {   # topic_present NAME -> 0 listed, 1 not listed, 2 list failed
  local list
  list="$(topic_list)" || return 2
  grep -Fqx -- "$1" <<<"$list"
}

topic_owned() {   # topic_owned NAME -- listed in names.yaml kafka.smoke_topics.nisshi
  local list
  list="$(names_get kafka.smoke_topics.nisshi)" || return 1
  grep -Fqx -- "$1" <<<"$list"
}

topic_create() {   # topic_create NAME [--config k=v ...] -- one partition
  local name="$1"
  shift
  nisshi_x topic create "$name" --partitions 1 \
    --config max.message.bytes=1048588 "$@" >"$WORK/topic.out" 2>&1 || {
    sed 's/^/      /' "$WORK/topic.out" | tail -5 >&2
    return 1
  }
}

TOPICS_REMOVED=0
topic_delete() {   # topic_delete NAME
  local rc=0
  topic_owned "$1" || { warn "topic $1 not in the name list -- not deleted"; return 1; }
  topic_present "$1" || rc=$?
  case "$rc" in
    0)
      nisshi_x topic delete "$1" >/dev/null 2>&1 ||
        { warn "delete topic $1 on nisshi failed"; return 1; }
      TOPICS_REMOVED=$((TOPICS_REMOVED + 1))
      ;;
    1) ;;
    *) warn "topic list on nisshi-0 failed -- topic $1 not deleted"; return 1 ;;
  esac
}

# produce TOPIC JSONLINE -- one record through `nisshi cat produce --output
# json`. Sets PRODUCE_RC (exit status), PRODUCE_CODE (error_code of the
# broker's answer, empty without one) and PRODUCE_ERR (the last stderr line
# that names an error, else the last stderr line).
produce() {
  local out="$WORK/produce-$1.out" err="$WORK/produce-$1.err" lines
  PRODUCE_RC=0
  printf '%s\n' "$2" |
    kubectl -n "$NS" exec -i nisshi-0 -- /nisshi cat produce "$1" \
      --broker tcp://127.0.0.1:9092 --output json >"$out" 2>"$err" || PRODUCE_RC=$?
  PRODUCE_CODE="$(grep -m1 '^\[' "$out" 2>/dev/null |
    jq -r '.[0].error_code // empty' 2>/dev/null || true)"
  lines="$(grep -v -e '^command terminated with exit code' -e '^[[:space:]]*$' \
    "$err" 2>/dev/null || true)"
  PRODUCE_ERR="$(grep -i 'error' <<<"$lines" | tail -1 || true)"
  [ -n "$PRODUCE_ERR" ] || PRODUCE_ERR="$(tail -1 <<<"$lines")"
}

# The cat client gives the broker 1.5 s. REQUEST_TIMED_OUT (exit 4,
# error_code 7) means the write may still complete, and no answer in time
# (exit 1) may also hide a stored record: never retry either, the later
# check (queue count, Delta commit) decides. Anything else fails.
produce_verdict() {   # -> ok | pending | fail
  case "$PRODUCE_RC:$PRODUCE_CODE" in
    0:*) echo ok ;;
    4:7 | 1:*) echo pending ;;
    *) echo fail ;;
  esac
}

produce_detail() {   # the produce outcome for a result line
  printf 'exit %s%s: %s' "$PRODUCE_RC" "${PRODUCE_CODE:+, error_code $PRODUCE_CODE}" \
    "${PRODUCE_ERR:-no message}"
}

produce_note() {   # why a pending produce was not retried
  if [ "$PRODUCE_RC" = 4 ]; then
    echo "produce answered REQUEST_TIMED_OUT"
  else
    echo "produce got no answer in time"
  fi
}

SEMP_REMOVED=""
sdel() {   # sdel TYPE NAME PATH -- delete one SEMP object, tolerate NOT_FOUND
  ssk_owned "$1" "$2" || { warn "$1 $2 not in the name list -- not deleted"; return 1; }
  semp DELETE "$3"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    SEMP_REMOVED="$SEMP_REMOVED $1"
    return 0
  fi
  semp_missing && return 0
  warn "delete $1 $2: HTTP $SEMP_CODE $(semp_err)"
  return 1
}

spost() {   # spost PATH BODYFILE WHAT
  semp POST "$1" "$2"
  semp_ok_or_die
  [ "$SEMP_CODE" = 200 ] && return 0
  SPOST_ERR="$3: HTTP $SEMP_CODE $(semp_err)"
  return 1
}

rx_disable() {
  printf '{"enabled":false}' >"$WORK/rx-off.json"
  semp PATCH "$V/kafkaReceivers/$(urlenc "$RX")" "$WORK/rx-off.json"
  semp_ok_or_die
}

# SEMP refuses to delete a Kafka receiver that still has topic bindings
# (HTTP 400 "Cannot delete Kafka Receiver when there are Kafka Receiver
# Topic Bindings present"), so they go first. Only bindings of topics in
# the name list (kafka.smoke_topics.nisshi) are deleted.
rx_unbind() {
  local rxe t fail=0
  rxe="$(urlenc "$RX")"
  semp GET "$V/kafkaReceivers/$rxe?select=kafkaReceiverName"
  semp_ok_or_die
  semp_missing && return 0
  [ "$SEMP_CODE" = 200 ] || { warn "kafka receiver $RX: HTTP $SEMP_CODE $(semp_err)"; return 1; }
  for t in $(semp_list "$V/kafkaReceivers/$rxe/topicBindings" topicName | jq -r '.topicName'); do
    if ! topic_owned "$t"; then
      warn "topic binding $RX/$t not in the name list -- not deleted"
      fail=1
      continue
    fi
    semp DELETE "$V/kafkaReceivers/$rxe/topicBindings/$(urlenc "$t")"
    semp_ok_or_die
    if [ "$SEMP_CODE" = 200 ]; then
      SEMP_REMOVED="$SEMP_REMOVED kafka_receiver_topic_bindings"
    elif ! semp_missing; then
      warn "delete topic binding $RX/$t: HTTP $SEMP_CODE $(semp_err)"
      fail=1
    fi
  done
  return "$fail"
}

queue_body() {   # queue_body NAME > file
  jq -n --arg q "$1" --arg dmq "$DMQ" \
    '{queueName: $q, accessType: "exclusive", ingressEnabled: true,
      egressEnabled: true, permission: "consume", maxMsgSpoolUsage: 10,
      deadMsgQueue: $dmq}'
}

# render_job TEMPLATE VARLIST -- k8s/smoke/TEMPLATE into
# .rendered/k8s/smoke/TEMPLATE with the Job's own variable list (not
# RENDER_VARS); fails on a leftover ${.
render_job() {
  local dst="$RENDER_DIR/k8s/smoke/$1"
  mkdir -p "$RENDER_DIR/k8s/smoke"
  chmod 700 "$RENDER_DIR" "$RENDER_DIR/k8s" "$RENDER_DIR/k8s/smoke"
  (
    export LAKE_MAINT_IMAGE SMOKE_RUN_ID="$RUN_ID" SMOKE_GROUP_PATTERN="$GROUP_PATTERN"
    render_one "$SSK_DIR/k8s/smoke/$1" "$dst" "$2"
  ) || return 1
  ! grep -q '\${' "$dst"
}

start_job() {   # start_job NAME FILE -- replaces a Job of the same name
  kubectl -n "$NS" delete job "$1" --ignore-not-found --wait=true >/dev/null 2>&1 || return 1
  kubectl apply --server-side --field-manager="$FIELD_MANAGER" --force-conflicts \
    -f "$2" >/dev/null 2>"$WORK/apply.err" || {
    sed 's/^/      /' "$WORK/apply.err" | tail -5 >&2
    return 1
  }
}

job_log() {   # job_log NAME FILE -- the Job's log so far (empty before its pod runs)
  kubectl -n "$NS" logs "job/$1" >"$2" 2>/dev/null || : >"$2"
}

# Removes every runtime object of the smoke test; echoes nothing.
cleanup_objects() {
  local fail=0
  SEMP_REMOVED=""
  TOPICS_REMOVED=0
  rx_disable
  rx_unbind || fail=1
  sdel kafka_receivers "$RX" "$V/kafkaReceivers/$(urlenc "$RX")" || fail=1
  sdel kafka_sender_queue_bindings "$Q_IN" \
    "$V/kafkaSenders/$SE/queueBindings/$(urlenc "$Q_IN")" || fail=1
  sdel queues "$Q_IN" "$V/queues/$(urlenc "$Q_IN")" || fail=1
  sdel queues "$Q_OUT" "$V/queues/$(urlenc "$Q_OUT")" || fail=1
  topic_delete "$T_IN" || fail=1
  topic_delete "$T_OUT" || fail=1
  topic_delete "$T_NOSCHEMA" || fail=1
  return "$fail"
}

trap_cleanup() {
  if [ "$KEEP" = 0 ] && [ "$CLEANED" = 0 ]; then
    cleanup_objects >/dev/null 2>&1 || true
  fi
}
EXIT_HOOKS="trap_cleanup"

# --- 0. Leftovers of an earlier run --------------------------------------------------
cleanup_objects || warn "leftovers of an earlier smoke run could not all be removed."

# --- 1. Topics ------------------------------------------------------------------------
# Raw topics (bridge in and out): never validated, never in the lake,
# explicit retention. Leftovers were deleted above; a topic that is still
# there makes the create fail (the CLI refuses an existing topic).
TOPICS_OK=1
for t in "$T_IN" "$T_OUT"; do
  topic_create "$t" --config nisshi.schema.validation=false \
    --config retention.ms="$RETENTION_MS" || TOPICS_OK=0
done
LAKE_TOPIC_OK=1
LAKE_TOPIC_ERR=""
if [ "$SKIP_LAKE" = 0 ]; then
  # Lake topic, kept across runs: schema file /schema/ssk.smoke.lake.v1.json
  # plus nisshi.lake.z_order, which every lake topic needs (the broker's
  # sweep runs compact + Z-order per table and stops at the first table
  # without Z-order columns). `key` exists in every smoke record.
  rc=0
  topic_present "$T_LAKE" || rc=$?
  case "$rc" in
    0) ;;
    1)
      topic_create "$T_LAKE" --config nisshi.lake.z_order=key \
        --config retention.ms="$RETENTION_MS" ||
        { LAKE_TOPIC_OK=0; LAKE_TOPIC_ERR="could not create $T_LAKE on nisshi (output above)"; }
      ;;
    *) LAKE_TOPIC_OK=0; LAKE_TOPIC_ERR="topic list on nisshi-0 failed" ;;
  esac
fi

# --- 2. Solace -> Kafka -----------------------------------------------------------------
phase_s2k() {
  local body t0 i code up line
  queue_body "$Q_IN" >"$WORK/q-in.json"
  spost "$V/queues" "$WORK/q-in.json" "queue $Q_IN" || { R_S2K="FAIL|$SPOST_ERR"; return 1; }
  jq -n --arg s "$TP_IN/>" '{subscriptionTopic: $s}' >"$WORK/sub-in.json"
  spost "$V/queues/$(urlenc "$Q_IN")/subscriptions" "$WORK/sub-in.json" "subscription" ||
    { R_S2K="FAIL|$SPOST_ERR"; return 1; }
  # remoteKey is a broker substitution expression, not shell.
  # shellcheck disable=SC2016
  jq -n --arg q "$Q_IN" --arg t "$T_IN" --arg k '${topic(-1)}' \
    '{queueName: $q, remoteTopic: $t, remoteKey: $k, ackMode: "all",
      partitionScheme: "explicit", partitionExplicitNumber: 0, enabled: true}' \
    >"$WORK/bind.json"
  spost "$V/kafkaSenders/$SE/queueBindings" "$WORK/bind.json" "queue binding" ||
    { R_S2K="FAIL|$SPOST_ERR"; return 1; }
  up=false
  for i in $(seq 1 15); do
    semp GET "$M/kafkaSenders/$SE/queueBindings/$(urlenc "$Q_IN")?select=up,failureReason"
    up="$(printf '%s' "$SEMP_BODY" | jq -r '.data.up // false' 2>/dev/null || echo false)"
    [ "$up" = true ] && break
    sleep 2
  done
  if [ "$up" != true ]; then
    R_S2K="FAIL|binding $SENDER/$Q_IN not up after 30 s: $(printf '%s' "$SEMP_BODY" |
      jq -r '.data.failureReason // "unknown"' 2>/dev/null)"
    return 1
  fi
  body="{\"smoke\":\"$RUN_ID\",\"dir\":\"in\"}"
  t0="$(now_ms)"
  code="$(curl -s -m 10 -o "$WORK/rest.out" -w '%{http_code}' \
    --config <(_curl_user_cfg "$SMOKE_USER" "$SSK_SMOKE_PASSWORD") \
    -H 'Content-Type: application/octet-stream' \
    -H 'Solace-Delivery-Mode: Persistent' \
    --data-binary "$body" \
    "$REST_URL/TOPIC/$TP_IN/$RUN_ID" 2>/dev/null)" || true
  [ "$code" = 200 ] || { R_S2K="FAIL|REST publish as $SMOKE_USER answered HTTP ${code:-000}"; return 1; }
  line="$RUN_ID"$'\t'"$body"
  for i in $(seq 1 15); do
    kubectl -n "$NS" exec deploy/kcat -- kcat -C -b "$BOOTSTRAP" \
      -t "$T_IN" -p 0 -o beginning -e -q -f '%k\t%s\n' </dev/null \
      >"$WORK/s2k.out" 2>/dev/null || true
    if grep -Fxq -- "$line" "$WORK/s2k.out"; then
      R_S2K="OK|1 record on $T_IN in $(elapsed_since "$t0") s"
      return 0
    fi
    sleep 2
  done
  R_S2K="FAIL|no record with key $RUN_ID on $T_IN after 30 s"
  return 1
}

# --- 3. Kafka -> Solace -----------------------------------------------------------------
phase_k2s() {
  local t0 i n rxe note="" why=""
  t0="$(now_ms)"
  produce "$T_OUT" "{\"key\":\"$RUN_ID\",\"value\":{\"smoke\":\"$RUN_ID\",\"dir\":\"out\"}}"
  case "$(produce_verdict)" in
    ok) ;;
    pending)
      note=" ($(produce_note), the record arrived anyway)"
      why="; $(produce_note): $(produce_detail)"
      ;;
    *) R_K2S="FAIL|produce on $T_OUT failed ($(produce_detail))"; return 1 ;;
  esac
  queue_body "$Q_OUT" >"$WORK/q-out.json"
  spost "$V/queues" "$WORK/q-out.json" "queue $Q_OUT" || { R_K2S="FAIL|$SPOST_ERR"; return 1; }
  jq -n --arg s "$TP_OUT/>" '{subscriptionTopic: $s}' >"$WORK/sub-out.json"
  spost "$V/queues/$(urlenc "$Q_OUT")/subscriptions" "$WORK/sub-out.json" "subscription" ||
    { R_K2S="FAIL|$SPOST_ERR"; return 1; }
  jq -n --arg r "$RX" --arg b "$(names_get kafka.clusters.nisshi.bootstrap)" \
    --arg g "ssk-smoke-$RUN_ID" \
    '{kafkaReceiverName: $r, bootstrapAddressList: $b, authenticationScheme: "none",
      transportTlsEnabled: false, groupId: $g, enabled: false}' >"$WORK/rx.json"
  spost "$V/kafkaReceivers" "$WORK/rx.json" "kafka receiver $RX" ||
    { R_K2S="FAIL|$SPOST_ERR"; return 1; }
  rxe="$(urlenc "$RX")"
  jq -n --arg t "$T_OUT" --arg l "$TP_OUT/$RUN_ID" \
    '{topicName: $t, localTopic: $l, initialOffset: "beginning", enabled: true}' \
    >"$WORK/tb.json"
  spost "$V/kafkaReceivers/$rxe/topicBindings" "$WORK/tb.json" "topic binding" ||
    { R_K2S="FAIL|$SPOST_ERR"; return 1; }
  printf '{"enabled":true}' >"$WORK/rx-on.json"
  semp PATCH "$V/kafkaReceivers/$rxe" "$WORK/rx-on.json"
  semp_ok_or_die
  [ "$SEMP_CODE" = 200 ] || { R_K2S="FAIL|enable receiver: HTTP $SEMP_CODE $(semp_err)"; return 1; }
  n=0
  for i in $(seq 1 23); do
    semp GET "$M/queues/$(urlenc "$Q_OUT")"
    n="$(printf '%s' "$SEMP_BODY" |
      jq -r '.collections.msgs.count // .data.spooledMsgCount // 0' 2>/dev/null || echo 0)"
    [ "${n:-0}" -ge 1 ] && break
    sleep 2
  done
  if [ "${n:-0}" -ge 1 ]; then
    R_K2S="OK|$n message(s) in queue $Q_OUT in $(elapsed_since "$t0") s$note"
    [ "$n" -eq 1 ] || warn "queue $Q_OUT holds $n messages (expected 1)."
    return 0
  fi
  semp GET "$M/kafkaReceivers/$rxe?select=up,failureReason"
  R_K2S="FAIL|queue $Q_OUT empty after 45 s (receiver: $(printf '%s' "$SEMP_BODY" |
    jq -r '"up=" + (.data.up | tostring) + " " + (.data.failureReason // "")' 2>/dev/null))$why"
  return 1
}

# --- 4. Lake ---------------------------------------------------------------------------------
phase_lake() {
  local t0 i ver now note="" why="" present
  [ -n "$LAKE_MAINT_IMAGE" ] || { R_LAKE="FAIL|LAKE_MAINT_IMAGE unknown (run ./start.sh)"; return 1; }
  # shellcheck disable=SC2016
  render_job lake-check-job.yaml '$LAKE_MAINT_IMAGE $SMOKE_RUN_ID' ||
    { R_LAKE="FAIL|lake-check Job not rendered (leftover \${?)"; return 1; }
  start_job "$LAKE_JOB" "$RENDER_DIR/k8s/smoke/lake-check-job.yaml" ||
    { R_LAKE="FAIL|Job $LAKE_JOB could not be started"; return 1; }
  for i in $(seq 1 30); do
    job_log "$LAKE_JOB" "$WORK/lake.log"
    grep -Eq '"event": ?"baseline"' "$WORK/lake.log" && break
    [ "$i" = 30 ] && { R_LAKE="FAIL|lake-check Job printed no baseline within 60 s"; return 1; }
    sleep 2
  done
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  t0="$(now_ms)"
  produce "$T_LAKE" "{\"key\":\"$RUN_ID\",\"value\":{\"run_id\":\"$RUN_ID\",\"sent_at\":\"$now\"}}"
  case "$(produce_verdict)" in
    ok) ;;
    pending)
      note=" ($(produce_note), the commit came anyway)"
      why="; $(produce_note): $(produce_detail)"
      ;;
    *) R_LAKE="FAIL|produce on $T_LAKE failed ($(produce_detail))"; return 1 ;;
  esac
  if wait_job "$LAKE_JOB" 150; then
    job_log "$LAKE_JOB" "$WORK/lake.log"
    ver="$(jq -rR 'fromjson? | select(.event == "commit") | .version' "$WORK/lake.log" |
      tail -1 || true)"
    R_LAKE="OK|commit v${ver:-?} on s3://lake/nisshi.$T_LAKE in $(elapsed_since "$t0") s;"
    R_LAKE="$R_LAKE raw topics not in the lake$note"
    return 0
  fi
  job_log "$LAKE_JOB" "$WORK/lake.log"
  tail -20 "$WORK/lake.log" | sed 's/^/      /' >&2 || true
  present="$(jq -rR 'fromjson? | select(.event == "absent" and .ok == false and .error == null) |
    .table' "$WORK/lake.log" | tr '\n' ' ' || true)"
  present="${present% }"
  if [ -n "$present" ]; then
    R_LAKE="FAIL|raw topic table(s) in the lake: $present (they need nisshi.schema.validation=false)"
  elif jq -eR 'fromjson? | select(.event == "commit")' "$WORK/lake.log" >/dev/null 2>&1; then
    R_LAKE="FAIL|commit seen, but the raw-topic check could not read the lake (Job log above)"
  else
    R_LAKE="FAIL|no Delta WRITE commit on nisshi.$T_LAKE within the Job's 120 s (Job log above)$why"
  fi
  return 1
}

# --- 5. Schema guard ---------------------------------------------------------------------
# A topic with neither a schema file nor nisshi.schema.validation=false
# refuses every produce: the client gets only UNKNOWN_SERVER_ERROR (-1);
# the reason, TopicWithoutSchema, is only in the broker log ("produce
# failed topic=... error=Schema(TopicWithoutSchema(...))"). All three must
# hold; then the topic goes (with --keep it stays until the next run).
phase_guard() {
  local t0 secs i logged=0
  if ! topic_create "$T_NOSCHEMA" --config retention.ms="$RETENTION_MS"; then
    R_GUARD="FAIL|could not create $T_NOSCHEMA: $(grep . "$WORK/topic.out" 2>/dev/null | tail -1 || true)"
    return 1
  fi
  t0="$(now_ms)"
  produce "$T_NOSCHEMA" "{\"key\":\"$RUN_ID\",\"value\":{\"smoke\":\"$RUN_ID\"}}"
  # The log line matters only after the expected refusal. --since counts
  # back from the node's clock, so a clock difference between this Mac and
  # the VM cannot hide the line; the window starts 1-2 s before the
  # produce (the topic is new, nothing older can match).
  for i in 1 2 3 4 5; do
    [ "$PRODUCE_RC:$PRODUCE_CODE" = "4:-1" ] || break
    secs=$((($(now_ms) - t0) / 1000 + 2))
    if kubectl -n "$NS" logs nisshi-0 --since="${secs}s" >"$WORK/guard-broker.log" 2>/dev/null &&
      awk -v reason="TopicWithoutSchema(\"$T_NOSCHEMA\")" \
        'index($0, "produce failed") && index($0, reason) { found = 1 } END { exit !found }' \
        "$WORK/guard-broker.log"; then
      logged=1
      break
    fi
    sleep 1
  done
  if [ "$KEEP" = 0 ]; then
    topic_delete "$T_NOSCHEMA" || warn "topic $T_NOSCHEMA could not be deleted (the next run retries)."
  fi
  if [ "$PRODUCE_RC" = 4 ] && [ "$PRODUCE_CODE" = "-1" ] && [ "$logged" = 1 ]; then
    R_GUARD="OK|produce on $T_NOSCHEMA refused (UNKNOWN_SERVER_ERROR,"
    R_GUARD="$R_GUARD TopicWithoutSchema in the broker log)"
    return 0
  fi
  if [ "$PRODUCE_RC" = 0 ]; then
    R_GUARD="FAIL|produce on $T_NOSCHEMA succeeded (a topic with neither schema"
    R_GUARD="$R_GUARD nor nisshi.schema.validation=false must refuse it)"
  elif [ "$PRODUCE_RC" != 4 ] || [ "$PRODUCE_CODE" != "-1" ]; then
    R_GUARD="FAIL|produce on $T_NOSCHEMA failed, but not with UNKNOWN_SERVER_ERROR"
    R_GUARD="$R_GUARD ($(produce_detail))"
  else
    R_GUARD="FAIL|UNKNOWN_SERVER_ERROR on $T_NOSCHEMA, but no 'produce failed"
    R_GUARD="$R_GUARD ... TopicWithoutSchema' line for it in the nisshi-0 log"
  fi
  return 1
}

if [ "$TOPICS_OK" = 1 ]; then
  phase_s2k || true
  phase_k2s || true
else
  R_S2K="FAIL|could not create $T_IN / $T_OUT on nisshi (output above)"
  R_K2S="FAIL|could not create $T_IN / $T_OUT on nisshi (output above)"
fi
if [ "$SKIP_LAKE" = 0 ]; then
  if [ "$LAKE_TOPIC_OK" = 1 ]; then
    phase_lake || true
  else
    R_LAKE="FAIL|$LAKE_TOPIC_ERR"
  fi
  phase_guard || true
fi

# --- 6. Cleanup ------------------------------------------------------------------------------
# Consumer groups of the smoke receiver: each run's receiver joins group
# ssk-smoke-<RUN_ID>, which outlives the receiver. Once the receiver is
# gone, a Job deletes every group that matches names.yaml
# kafka.smoke_group_pattern (lake-maint kafka-delete-groups). Best
# effort: a problem is a warning, never a smoke failure.
GROUPS_REMOVED=0
cleanup_groups() {
  local ok=0 kept reason
  local skip="-- smoke consumer groups not removed."
  GROUP_PATTERN="$(names_get kafka.smoke_group_pattern 2>/dev/null)" ||
    { warn "names.yaml has no kafka.smoke_group_pattern $skip"; return 0; }
  # The pattern lands in the Job's args: a literal prefix of 4+ characters
  # and nothing but letters, digits and . _ - * ? (lake-maint checks the
  # prefix again).
  grep -Eq '^[A-Za-z0-9._-]{4,}[A-Za-z0-9._*?-]*$' <<<"$GROUP_PATTERN" || {
    warn "kafka.smoke_group_pattern '$GROUP_PATTERN' refused (a literal prefix" \
      "of 4+ characters, only letters, digits and . _ - * ?) $skip"
    return 0
  }
  [ -n "$LAKE_MAINT_IMAGE" ] || { warn "LAKE_MAINT_IMAGE unknown (run ./start.sh) $skip"; return 0; }
  # shellcheck disable=SC2016
  render_job groups-job.yaml '$LAKE_MAINT_IMAGE $SMOKE_RUN_ID $SMOKE_GROUP_PATTERN' ||
    { warn "consumer-group Job not rendered (leftover \${?) $skip"; return 0; }
  start_job "$GROUPS_JOB" "$RENDER_DIR/k8s/smoke/groups-job.yaml" ||
    { warn "Job $GROUPS_JOB could not be started $skip"; return 0; }
  wait_job "$GROUPS_JOB" 120 && ok=1
  job_log "$GROUPS_JOB" "$WORK/groups.log"
  GROUPS_REMOVED="$(jq -rR 'fromjson? | select(.event == "done") | .deleted' "$WORK/groups.log" |
    tail -1 || true)"
  case "$GROUPS_REMOVED" in '' | *[!0-9]*) GROUPS_REMOVED=0 ;; esac
  kept="$(jq -rR 'fromjson? | select(.event == "group" and .status == "kept") | .group' \
    "$WORK/groups.log" | tr '\n' ' ' || true)"
  kept="${kept% }"
  [ -z "$kept" ] ||
    warn "consumer group(s) still in use after 30 s, kept: $kept (the next smoke run removes them)."
  if [ "$ok" = 0 ]; then
    reason="$(jq -rR 'fromjson? | select(.event == "done") |
      .error // "\(.failed) of \(.matched) group(s) not deleted"' "$WORK/groups.log" |
      tail -1 || true)"
    [ -n "$reason" ] || reason="$(grep . "$WORK/groups.log" | tail -1 || true)"
    warn "consumer-group cleanup (Job $GROUPS_JOB) failed: ${reason:-no log} --" \
      "groups '$GROUP_PATTERN' may remain (kubectl -n $NS logs job/$GROUPS_JOB)."
  fi
}

if [ "$KEEP" = 1 ]; then
  R_CLEAN="SKIP|--keep: receiver, bindings, queues, topics and consumer groups left in place"
else
  CLEAN_OK=1
  cleanup_objects 2>"$WORK/cleanup.err" || CLEAN_OK=0
  CLEANED=1
  cleanup_groups || true
  if [ "$CLEAN_OK" = 1 ]; then
    nrx=0; ntb=0; nb=0; nq=0
    for t in $SEMP_REMOVED; do
      case "$t" in
        kafka_receivers) nrx=$((nrx + 1)) ;;
        kafka_receiver_topic_bindings) ntb=$((ntb + 1)) ;;
        kafka_sender_queue_bindings) nb=$((nb + 1)) ;;
        queues) nq=$((nq + 1)) ;;
      esac
    done
    R_CLEAN="OK|$nrx receiver, $ntb topic binding, $nb queue binding, $nq queues,"
    R_CLEAN="$R_CLEAN $TOPICS_REMOVED topics, $GROUPS_REMOVED consumer groups removed"
  else
    R_CLEAN="FAIL|$(tail -1 "$WORK/cleanup.err" | sed 's/^WARNING: //')"
  fi
fi

# --- 7. Report ----------------------------------------------------------------------------------
echo "== Smoke test (run $RUN_ID)"
RC=0
for pair in "Solace -> Kafka:$R_S2K" "Kafka -> Solace:$R_K2S" "Lake (Delta):$R_LAKE" \
  "Schema guard:$R_GUARD" "Cleanup:$R_CLEAN"; do
  label="${pair%%:*}"
  res="${pair#*:}"
  st="${res%%|*}"
  txt="${res#*|}"
  printf '   %-18s %-4s %s\n' "$label" "$st" "$txt"
  [ "$st" != FAIL ] || RC=1
done
echo "   NOTE: the guaranteed smoke messages were also copied by DMR into q on"
echo "         solace-2 (VPN default, decision 2); they stay until consumed."
exit "$RC"
