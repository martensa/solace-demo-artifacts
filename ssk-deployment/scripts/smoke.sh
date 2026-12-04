#!/bin/bash
set -euo pipefail

# =============================================================
# smoke.sh -- end-to-end smoke test of the SSK infrastructure.
# =============================================================
# start.sh runs it as its last check; it also runs alone on a started
# deployment. Two checks, each with its timing:
#   Bridge loop  one record on the raw topic smoke.in.v1 (broker ssk)
#                -> Kafka receiver from-ssk (VPN ssk on solace-2) ->
#                Solace topic smoke/v1 -> queue smoke -> Kafka sender
#                to-ssk -> raw topic smoke.out.v1, found there by its
#                run id (kcat in deploy/kcat, no consumer group)
#   Lake         one record on the lake topic smoke.lake.v1 -> a new
#                Delta WRITE commit on s3://lake/ssk.smoke.lake.v1, and
#                no Delta table for the two raw topics (Job
#                ssk-smoke-lake-check from k8s/smoke/lake-check-job.yaml,
#                with the image of CronJob lake-maint)
# Every object it uses is permanent: the topics (start.sh creates them),
# the Solace objects (terraform/) and the consumer group from-ssk. A run
# adds one record to each smoke topic (retention 1 h) and one row to the
# Delta table, and replaces the Job (removed 10 min after it finished).
# It creates nothing on solace-2 and changes no configuration.
# Records are produced with the broker's own CLI in pod ssk-0. A produce
# that answers REQUEST_TIMED_OUT, gets no broker answer (exit 1) or does
# not finish (no end within 60 s, a SIGKILL) may still be stored: it is
# never retried, the record on smoke.out.v1 or the Delta commit decides.
# A failed check prints read-only diagnostics (the record on smoke.in.v1
# as kcat reads it, the SEMP monitor of VPN ssk on solace-2, the Job
# log).
# Exit 0 when both checks pass, else 1.
#
#   ./scripts/smoke.sh   # run both checks
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

if [ $# -gt 0 ]; then
  case "$1" in
    -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
    *) echo "Unknown argument: $1 (smoke.sh takes none)" >&2; exit 1 ;;
  esac
fi

no_xtrace
need_cmd kubectl jq curl envsubst python3 openssl timeout
work_init
lock_acquire   # run by start.sh: shares its lock
require_lab_context

# Object names: the same literals as terraform/locals.tf and
# k8s/smoke/lake-check-job.yaml.
T_IN=smoke.in.v1           # raw topic, read by receiver from-ssk
T_OUT=smoke.out.v1         # raw topic, written by sender to-ssk
T_LAKE="$SSK_TOPIC_LAKE"   # lake topic, schema k8s/schemas/<topic>.json
LAKE_TABLE="$DELTA_DATABASE.$T_LAKE"
RX=from-ssk
TX=to-ssk
QUEUE=smoke
DMQ="#DEAD_MSG_QUEUE"
SOLACE_TOPIC=smoke/v1
LAKE_JOB=ssk-smoke-lake-check
BRIDGE_WAIT=90     # s until the record must be back on smoke.out.v1
BASELINE_WAIT=60   # s until the Job must have read the table version
LAKE_WAIT=150      # s for the Job after the lake produce

RUN_ID="r$(date -u +%Y%m%d%H%M%S)-$(openssl rand -hex 2)"
R_BRIDGE="FAIL|not run"
R_LAKE="FAIL|not run"
KCAT_ERR=""   # why the last kcat read failed (record_on)

# --- Helpers -------------------------------------------------------------------
smoke_cond() {   # smoke_cond KIND/NAME TYPE -> 0 when condition TYPE is True
  [ "$(kubectl -n "$NS" get "$1" --request-timeout=10s \
    -o jsonpath="{.status.conditions[?(@.type==\"$2\")].status}" 2>/dev/null || true)" = True ]
}

# Both kubectl exec calls run under `timeout --foreground`: without it,
# timeout moves kubectl into a process group of its own, and Ctrl-C (or a
# closed terminal) waits until the call ends. kubectl is one process, so
# --foreground loses nothing on a time-out.
#
# exec_reason RC ERRFILE SECS WHO -- why such a call ended with RC, for a
# result line. 124 is the time-out (--foreground returns 124 also after
# the KILL); 137 is a SIGKILL from elsewhere: of WHO in the pod when
# kubectl names the remote exit status on stderr, else of kubectl itself.
# Otherwise the last stderr line that names an error, else the last
# stderr line (empty when there is none).
exec_reason() {
  local err="$2" lines reason
  case "$1" in
    124) echo "kubectl exec did not end within $3 s"; return 0 ;;
    137)
      if grep -q '^command terminated with exit code 137' "$err" 2>/dev/null; then
        echo "$4 was killed (SIGKILL)"
      else
        echo "kubectl was killed (SIGKILL)"
      fi
      return 0
      ;;
  esac
  lines="$(grep -v -e '^command terminated with exit code' -e '^[[:space:]]*$' \
    "$err" 2>/dev/null || true)"
  reason="$(grep -i 'error' <<<"$lines" | tail -1 || true)"
  [ -n "$reason" ] || reason="$(tail -1 <<<"$lines")"
  printf '%s\n' "$reason"
}

# produce_record TOPIC JSONLINE -- one record through `/nisshi cat produce
# --output json` in pod ssk-0, against the pod's own listener (cat produce
# defaults to the advertised address). The CLI gives the broker 1.5 s;
# exit 4 = the broker refused (its error code is in the JSON answer). Sets
# PRODUCE_RC (exit status), PRODUCE_CODE (error_code of the answer, empty
# without one) and PRODUCE_ERR (exec_reason).
produce_record() {
  local out="$WORK/produce-$1.out" err="$WORK/produce-$1.err"
  PRODUCE_RC=0
  printf '%s\n' "$2" |
    timeout --foreground -k 5 60 kubectl -n "$NS" exec -i "$SSK_POD" -- \
      /nisshi cat produce "$1" --broker tcp://127.0.0.1:9092 --output json \
      >"$out" 2>"$err" || PRODUCE_RC=$?
  PRODUCE_CODE="$(grep -m1 '^\[' "$out" 2>/dev/null |
    jq -r '.[0].error_code // empty' 2>/dev/null || true)"
  PRODUCE_ERR="$(exec_reason "$PRODUCE_RC" "$err" 60 "the CLI in $SSK_POD")"
}

# REQUEST_TIMED_OUT (exit 4, error_code 7) means the write may still
# complete. Exit 1 is any other failure: no answer in time or a closed
# connection (the record may be stored), but also a local CLI error or a
# failed kubectl exec (nothing sent); the status cannot tell them apart.
# Exit 124 or 137 (the exec did not end within 60 s, or a SIGKILL) may
# hide a stored record as well. Never retry any of them: the later check
# decides, so a definite failure fails after the wait, with its error
# line. Anything else fails at once.
produce_verdict() {   # -> ok | pending | fail
  case "$PRODUCE_RC:$PRODUCE_CODE" in
    0:*) echo ok ;;
    4:7 | 1:* | 124:* | 137:*) echo pending ;;
    *) echo fail ;;
  esac
}

produce_detail() {   # the produce outcome for a result line
  printf 'exit %s%s: %s' "$PRODUCE_RC" "${PRODUCE_CODE:+, error_code $PRODUCE_CODE}" \
    "${PRODUCE_ERR:-no message}"
}

# produce_note -- why a pending produce was not retried. It never repeats
# PRODUCE_ERR: produce_detail prints that next to it.
produce_note() {
  case "$PRODUCE_RC" in
    4) echo "produce answered REQUEST_TIMED_OUT" ;;
    124 | 137) echo "produce did not finish" ;;
    *) echo "produce got no broker answer" ;;
  esac
}

# record_on TOPIC -- 0 when the record of this run is on TOPIC (partition
# 0, read from the start with kcat, which joins no consumer group), 1 when
# kcat read the partition to its end without it, 2 when kcat could not
# read it (KCAT_ERR says why): a failed read proves nothing about the
# record, so the callers never blame the produce for it.
record_on() {
  local rc=0 err="$WORK/consume.err"
  KCAT_ERR=""
  timeout --foreground -k 5 30 kubectl -n "$NS" exec deploy/kcat -- \
    kcat -C -b "$SSK_DNS_BOOTSTRAP" -t "$1" -p 0 -o beginning -e -q -f '%s\n' \
    </dev/null >"$WORK/consume.out" 2>"$err" || rc=$?
  grep -Fq -- "$RUN_ID" "$WORK/consume.out" && return 0
  [ "$rc" != 0 ] || return 1
  KCAT_ERR="$(exec_reason "$rc" "$err" 30 "kcat in deploy/kcat")"
  KCAT_ERR="exit $rc: ${KCAT_ERR:-no message}"
  return 2
}

# diag_up LABEL PATH -- up and failureReason of one bridge object (SEMP
# monitor, read-only)
diag_up() {
  semp GET "$2?select=up,failureReason"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    info "   $1: $(printf '%s' "$SEMP_BODY" | jq -r '"up=\(.data.up)" +
      (if (.data.failureReason // "") == "" then ""
       else ", failureReason: \(.data.failureReason)" end)' 2>/dev/null)"
  else
    info "   $1: HTTP $SEMP_CODE $(semp_err)"
  fi
}

# diag_queue NAME -- messages in the queue now and spooled in total. The
# depth is collections.msgs.count, which only a GET without ?select returns.
diag_queue() {
  semp GET "/SEMP/v2/monitor/msgVpns/$(urlenc "$VPN")/queues/$(urlenc "$1")"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    info "   queue $1: $(printf '%s' "$SEMP_BODY" |
      jq -r '"\(.collections.msgs.count // "?") message(s) now, " +
        "\(.data.spooledMsgCount // "?") spooled in total"' 2>/dev/null)"
  else
    info "   queue $1: HTTP $SEMP_CODE $(semp_err)"
  fi
}

diag_semp() {   # the SEMP monitor view of the loop in VPN ssk on solace-2
  local m rx tx
  m="/SEMP/v2/monitor/msgVpns/$(urlenc "$VPN")"
  rx="$m/kafkaReceivers/$(urlenc "$RX")"
  tx="$m/kafkaSenders/$(urlenc "$TX")"
  diag_up "receiver $RX" "$rx"
  diag_up "receiver binding $RX/$T_IN" "$rx/topicBindings/$(urlenc "$T_IN")"
  diag_up "sender $TX" "$tx"
  diag_up "sender binding $TX/$QUEUE" "$tx/queueBindings/$(urlenc "$QUEUE")"
  diag_queue "$QUEUE"
  diag_queue "$DMQ"
  return 0
}

diag_bridge() {   # read-only diagnostics of a failed bridge loop
  local reason rc=0
  info "Bridge loop diagnostics (read-only):"
  # Whether the produce stored the record at all. Whether it came back on
  # smoke.out.v1 is in the result line: when those reads failed, nothing
  # here may claim that it was not bridged.
  record_on "$T_IN" || rc=$?
  case "$rc" in
    0) info "   record on $T_IN: yes (the produce stored it)" ;;
    1) info "   record on $T_IN: no (the produce did not store it)" ;;
    *) info "   record on $T_IN: unknown (kcat could not read it: $KCAT_ERR)" ;;
  esac
  # A subshell: a die in semp_creds or semp_ok_or_die (SEMP down, login
  # refused) ends only the diagnostics.
  if ! (semp_creds && diag_semp) 2>"$WORK/diag.err"; then
    reason="$(sed -n 's/^ERROR: //p' "$WORK/diag.err" | tail -1)"
    info "   SEMP monitor of solace-2 not readable: ${reason:-no answer}"
  fi
}

lake_job_start() {   # replace the Job: delete the old one with its pod, then apply
  if kubectl -n "$NS" delete job "$LAKE_JOB" --ignore-not-found --cascade=foreground \
    --wait=true --timeout=60s >/dev/null 2>"$WORK/job.err" &&
    kubectl apply --server-side --field-manager="$FIELD_MANAGER" --force-conflicts \
      -f "$WORK/lake-check-job.yaml" >/dev/null 2>>"$WORK/job.err"; then
    return 0
  fi
  tail -5 "$WORK/job.err" | sed 's/^/      /'
  return 1
}

# The Job's log so far into $WORK/lake.log (empty before its pod runs). A
# failed read keeps the last copy: at activeDeadlineSeconds the Job
# controller deletes the pod, and its log with it.
lake_job_log() {
  if kubectl -n "$NS" logs "job/$LAKE_JOB" --request-timeout=10s >"$WORK/lake.log.new" 2>/dev/null; then
    mv -f "$WORK/lake.log.new" "$WORK/lake.log"
  else
    rm -f "$WORK/lake.log.new"
    [ -f "$WORK/lake.log" ] || : >"$WORK/lake.log"
  fi
}

# wait_job for the lake Job, with its log read on every poll (see above).
lake_job_wait() {   # lake_job_wait SECONDS -> 0 Complete, 1 Failed or timeout
  local end conds
  end=$(($(date +%s) + $1))
  while [ "$(date +%s)" -lt "$end" ]; do
    lake_job_log
    conds="$(kubectl -n "$NS" get job "$LAKE_JOB" --request-timeout=10s \
      -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}' 2>/dev/null || true)"
    case " $conds " in
      *" Complete "*) return 0 ;;
      *" Failed "*) return 1 ;;
    esac
    sleep 2
  done
  return 1
}

lake_job_failed() {   # 0 when the Job has the condition Failed
  local conds
  conds="$(kubectl -n "$NS" get job "$LAKE_JOB" --request-timeout=10s \
    -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{" "}{end}' \
    2>/dev/null || true)"
  case " $conds " in
    *" Failed "*) return 0 ;;
  esac
  return 1
}

lake_job_exit() {   # exit code of the Job's container, empty while it runs
  kubectl -n "$NS" get pods -l "app.kubernetes.io/name=$LAKE_JOB" --request-timeout=10s \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[0].state.terminated.exitCode}{"\n"}{end}' \
    2>/dev/null | grep -E '^[0-9]+$' | tail -1 || true
}

diag_lake() {   # the end of the Job log (read-only)
  lake_job_log
  info "Lake diagnostics: kubectl -n $NS logs job/$LAKE_JOB (last 20 lines)"
  if [ -s "$WORK/lake.log" ]; then
    tail -20 "$WORK/lake.log" | sed 's/^/      /'
  else
    info "   no log (kubectl -n $NS describe job/$LAKE_JOB)"
  fi
}

# --- 1. Bridge loop --------------------------------------------------------------
check_bridge() {
  local t0 end note="" why="" rc=1
  t0="$(now_ms)"
  produce_record "$T_IN" "{\"key\":\"$RUN_ID\",\"value\":{\"smoke\":\"$RUN_ID\"}}"
  case "$(produce_verdict)" in
    ok) ;;
    pending)
      note=" ($(produce_note), the record arrived anyway)"
      why="; $(produce_note): $(produce_detail)"
      ;;
    *)
      R_BRIDGE="FAIL|produce on $T_IN failed ($(produce_detail))"
      diag_bridge
      return 1
      ;;
  esac
  info "Bridge loop: produced on $T_IN, waiting up to $BRIDGE_WAIT s for the record on $T_OUT"
  end=$(($(date +%s) + BRIDGE_WAIT))
  # A failed kcat read (2) is polled again like an absent record (1); only
  # the last read at the deadline decides the text. rc=$? must stay the
  # first command of the body: there it is the status of record_on.
  until record_on "$T_OUT"; do
    rc=$?
    if [ "$(date +%s)" -ge "$end" ]; then
      if [ "$rc" = 2 ]; then
        R_BRIDGE="FAIL|record not found on $T_OUT after $BRIDGE_WAIT s,"
        R_BRIDGE="$R_BRIDGE the last kcat read failed ($KCAT_ERR)$why"
      else
        R_BRIDGE="FAIL|record not on $T_OUT after $BRIDGE_WAIT s$why"
      fi
      diag_bridge   # after R_BRIDGE: its own kcat read resets KCAT_ERR
      return 1
    fi
    sleep 2
  done
  R_BRIDGE="OK|$T_IN -> $RX -> $SOLACE_TOPIC -> queue $QUEUE -> $TX -> $T_OUT"
  R_BRIDGE="$R_BRIDGE in $(elapsed_since "$t0") s$note"
}

# --- 2. Lake -----------------------------------------------------------------------
check_lake() {
  local t0 end now ver rc present deadline note="" why=""
  # The Job's own variable list: LAKE_MAINT_IMAGE only.
  # shellcheck disable=SC2016
  if ! (export LAKE_MAINT_IMAGE &&
    render_one "$SSK_DIR/k8s/smoke/lake-check-job.yaml" "$WORK/lake-check-job.yaml" \
      '$LAKE_MAINT_IMAGE'); then
    R_LAKE="FAIL|envsubst of k8s/smoke/lake-check-job.yaml failed"
    return 1
  fi
  # shellcheck disable=SC2016 # a literal ${: a variable envsubst left
  if grep -q '\${' "$WORK/lake-check-job.yaml"; then
    R_LAKE="FAIL|leftover \${ in k8s/smoke/lake-check-job.yaml after envsubst"
    return 1
  fi
  lake_job_start || { R_LAKE="FAIL|Job $LAKE_JOB could not be started (output above)"; return 1; }
  info "Lake: Job $LAKE_JOB started, waiting up to $BASELINE_WAIT s for its baseline"
  end=$(($(date +%s) + BASELINE_WAIT))
  until lake_job_log && grep -Eq '"event": ?"baseline"' "$WORK/lake.log"; do
    if lake_job_failed; then
      R_LAKE="FAIL|Job $LAKE_JOB failed before it printed its baseline"
      diag_lake
      return 1
    fi
    if [ "$(date +%s)" -ge "$end" ]; then
      R_LAKE="FAIL|Job $LAKE_JOB printed no baseline within $BASELINE_WAIT s"
      diag_lake
      return 1
    fi
    sleep 2
  done
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  t0="$(now_ms)"
  produce_record "$T_LAKE" \
    "{\"key\":\"$RUN_ID\",\"value\":{\"run_id\":\"$RUN_ID\",\"sent_at\":\"$now\"}}"
  case "$(produce_verdict)" in
    ok) ;;
    pending)
      note=" ($(produce_note), the commit came anyway)"
      why="; $(produce_note): $(produce_detail)"
      ;;
    *) R_LAKE="FAIL|produce on $T_LAKE failed ($(produce_detail))"; return 1 ;;
  esac
  info "Lake: produced on $T_LAKE, waiting up to $LAKE_WAIT s for the Delta WRITE commit"
  if lake_job_wait "$LAKE_WAIT"; then
    lake_job_log
    ver="$(jq -rR 'fromjson? | select(.event == "commit") | .version' "$WORK/lake.log" |
      tail -1 || true)"
    R_LAKE="OK|WRITE commit v${ver:-?} on s3://lake/$LAKE_TABLE in $(elapsed_since "$t0") s;"
    R_LAKE="$R_LAKE the raw topics have no Delta table$note"
    return 0
  fi
  # Job exit: 3 = a raw topic has a Delta table, 1 = no commit in time or
  # the absence check could not read the lake; the log says which.
  lake_job_log
  rc="$(lake_job_exit)"
  # FailureTarget carries the reason DeadlineExceeded from the deadline on;
  # Failed follows only once the pod has stopped (after its grace period).
  deadline="$(kubectl -n "$NS" get job "$LAKE_JOB" --request-timeout=10s \
    -o jsonpath='{.status.conditions[?(@.reason=="DeadlineExceeded")].type}' 2>/dev/null || true)"
  present="$(jq -rR 'fromjson? | select(.event == "absent" and .ok == false and .error == null) |
    .table' "$WORK/lake.log" | tr '\n' ' ' || true)"
  present="${present% }"
  if [ "$rc" = 3 ] || [ -n "$present" ]; then
    R_LAKE="FAIL|raw topic table(s) in the lake: ${present:-see the Job log}"
    R_LAKE="$R_LAKE (a raw topic needs nisshi.schema.validation=false)"
  elif [ -n "$deadline" ]; then
    R_LAKE="FAIL|Job $LAKE_JOB hit its activeDeadlineSeconds before it finished"
    if jq -eR 'fromjson? | select(.event == "commit")' "$WORK/lake.log" >/dev/null 2>&1; then
      R_LAKE="$R_LAKE (after the WRITE commit, in the raw-topic check)"
    fi
    R_LAKE="$R_LAKE$why"
  elif jq -eR 'fromjson? | select(.event == "commit")' "$WORK/lake.log" >/dev/null 2>&1; then
    R_LAKE="FAIL|WRITE commit seen, but the raw-topic check could not read the lake"
  elif jq -eR 'fromjson? | select(.event == "timeout")' "$WORK/lake.log" >/dev/null 2>&1; then
    R_LAKE="FAIL|no Delta WRITE commit on $LAKE_TABLE within the Job's 120 s$why"
  elif [ -n "$rc" ]; then
    R_LAKE="FAIL|Job $LAKE_JOB ended with exit $rc before a commit$why"
  else
    R_LAKE="FAIL|Job $LAKE_JOB not finished after $LAKE_WAIT s$why"
  fi
  diag_lake
  return 1
}

# --- Preconditions (read-only) ---------------------------------------------------
smoke_cond "pod/$SSK_POD" Ready || die "pod $SSK_POD in $NS is not Ready (run ./start.sh)."
smoke_cond deploy/kcat Available || die "deploy/kcat in $NS is not Available (run ./start.sh)."
LAKE_MAINT_IMAGE="$(kubectl -n "$NS" get cronjob lake-maint --request-timeout=10s \
  -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
[ -n "$LAKE_MAINT_IMAGE" ] ||
  die "CronJob lake-maint missing in $NS (run ./start.sh); the lake check runs its image."
IMAGE_RE='^[A-Za-z0-9][A-Za-z0-9._/:@-]*$'
[[ $LAKE_MAINT_IMAGE =~ $IMAGE_RE ]] ||
  die "CronJob lake-maint has an unexpected image reference: $LAKE_MAINT_IMAGE"

info "Smoke run $RUN_ID: bridge loop, then lake"
check_bridge || true
check_lake || true

# --- Report ------------------------------------------------------------------------
echo "== Smoke test (run $RUN_ID)"
RC=0
for pair in "Bridge loop:$R_BRIDGE" "Lake:$R_LAKE"; do
  label="${pair%%:*}"
  res="${pair#*:}"
  st="${res%%|*}"
  printf '   %-12s %-4s %s\n' "$label" "$st" "${res#*|}"
  [ "$st" = OK ] || RC=1
done
exit "$RC"
