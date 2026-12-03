#!/bin/bash
set -euo pipefail

# =============================================================
# solace-cleanup.sh -- remove SSK runtime objects (not in any
# Terraform state) from VPN default on solace-1, strictly by the
# name list names.yaml.
# =============================================================
# Order: Kafka receivers (disabled first), queue bindings on the
# sender to-nisshi, queues. Only names that ssk_owned accepts
# (exact smoke names or cleanup_patterns, never protected names);
# objects of the SSK Terraform root are left to `terraform destroy`.
# A queue that still has consumers is kept and reported. Exit codes:
# 0 = clean, 3 = SSK objects were kept (WARNING lines say which),
# 1 = error (SEMP not reachable, credentials rejected).
#
#   ./scripts/solace-cleanup.sh            # delete SSK runtime objects
#   ./scripts/solace-cleanup.sh --dry-run  # print what would be deleted
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

DRY_RUN=0
case "${1:-}" in
  "") ;;
  --dry-run) DRY_RUN=1 ;;
  -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
  *) echo "Unknown argument: $1" >&2; exit 1 ;;
esac

no_xtrace
work_init
semp_creds

V="/SEMP/v2/config/msgVpns/$(urlenc "$VPN")"
M="/SEMP/v2/monitor/msgVpns/$(urlenc "$VPN")"
SENDER="$(names_get solace.terraform.kafka_sender)"
REMOVED=0
KEPT=0

semp GET "/SEMP/v2/config/about"
semp_ok_or_die

del() {   # del KIND PATH LABEL
  if [ "$DRY_RUN" = 1 ]; then
    echo "WOULD delete $1 $3"
    return 0
  fi
  semp DELETE "$2"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ] || semp_missing; then
    info "deleted $1 $3"
    REMOVED=$((REMOVED + 1))
  else
    warn "could not delete $1 $3: HTTP $SEMP_CODE $(semp_err)"
    KEPT=$((KEPT + 1))
  fi
}

# --- Kafka receivers ---------------------------------------------------------------
for r in $(semp_list "$V/kafkaReceivers" kafkaReceiverName | jq -r '.kafkaReceiverName' |
  ssk_owned_filter kafka_receivers); do
  ssk_tf_name "$r" && continue
  re="$(urlenc "$r")"
  if [ "$DRY_RUN" = 0 ]; then
    printf '{"enabled":false}' >"$WORK/disable.json"
    semp PATCH "$V/kafkaReceivers/$re" "$WORK/disable.json"
    semp_ok_or_die
  fi
  # SEMP refuses to delete a receiver that still has topic bindings
  # (HTTP 400); they are children of this SSK receiver, so they go first.
  for t in $(semp_list "$V/kafkaReceivers/$re/topicBindings" topicName | jq -r '.topicName'); do
    del "topic binding" "$V/kafkaReceivers/$re/topicBindings/$(urlenc "$t")" "$r/$t"
  done
  del "kafka receiver" "$V/kafkaReceivers/$re" "$r"
done

# --- Queue bindings on the SSK sender --------------------------------------------------
se="$(urlenc "$SENDER")"
semp GET "$V/kafkaSenders/$se?select=kafkaSenderName"
semp_ok_or_die
if [ "$SEMP_CODE" = 200 ]; then
  for b in $(semp_list "$V/kafkaSenders/$se/queueBindings" queueName | jq -r '.queueName' |
    ssk_owned_filter kafka_sender_queue_bindings); do
    del "queue binding" "$V/kafkaSenders/$se/queueBindings/$(urlenc "$b")" "$SENDER/$b"
  done
fi

# --- Queues -------------------------------------------------------------------------------
for q in $(semp_list "$V/queues" queueName | jq -r '.queueName' | ssk_owned_filter queues); do
  ssk_tf_name "$q" && continue
  qe="$(urlenc "$q")"
  semp GET "$M/queues/$qe?select=bindCount"
  semp_ok_or_die
  consumers="$(printf '%s' "$SEMP_BODY" | jq -r '.data.bindCount // 0' 2>/dev/null || echo 0)"
  if [ "${consumers:-0}" -gt 0 ]; then
    warn "queue $q kept: $consumers consumer(s) bound."
    KEPT=$((KEPT + 1))
    continue
  fi
  del queue "$V/queues/$qe" "$q"
done

if [ "$DRY_RUN" = 0 ]; then
  info "Solace runtime objects: $REMOVED removed, $KEPT kept"
  [ "$KEPT" = 0 ] || exit 3
fi
