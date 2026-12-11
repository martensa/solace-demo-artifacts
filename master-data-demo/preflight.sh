#!/bin/bash
set -euo pipefail

# =============================================================
# preflight.sh -- read-only checks before ./install.sh: the lab platform,
# SSK (no SSK script running, ssk-0 Ready, Service ssk at
# 10.43.0.92:9092, its schema ConfigMap and RustFS login), docker and
# the registry login, solace-2 (SEMP, a free Kafka bridge, VPN ssk with
# no foreign replay log, the demo's objects in it only with the local
# Terraform state), the ingress host, the clock and the /etc/hosts line.
# Changes nothing (install.sh runs the same checks and adds the
# /etc/hosts line).
#
#   ./preflight.sh   # exit 0 when install.sh can run
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

case "${1:-}" in
  "") ;;
  -h | --help) grep '^#   \./preflight' "$0" | sed 's/^#   //'; exit 0 ;;
  *) echo "Usage: ./preflight.sh" >&2; exit 1 ;;
esac

TOTAL=2
no_xtrace
need_cmd kubectl jq docker curl python3 timeout shasum
step "Environment"
load_defaults
work_init
lock_acquire
require_lab_context
info "context $KCTX, registry $REGISTRY"
step "Preflight"
PF_FIX=0
preflight
if [ -n "$WARN_LIST" ]; then
  echo "Warnings:"
  printf '%s' "$WARN_LIST"
fi
