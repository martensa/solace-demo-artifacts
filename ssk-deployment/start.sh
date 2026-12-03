#!/bin/bash
set -euo pipefail

# =============================================================
# start.sh -- one-click SSK infrastructure: Nisshi (Kafka-API
# broker) connected to the Solace event mesh. Idempotent; a re-run
# is the recovery after an event-mesh restart, a Rancher Desktop
# restart or a partial failure.
# =============================================================
# Prerequisites: event-mesh-deployment running, solace-lab-
# infrastructure installed (ingress, PKI, registry, Kyverno), lab
# Postgres container `postgres`, docker login registry.solace.lab.
#
# What it does:
#   1. Environment: CLIs, .env (generated secrets), tunables,
#      /etc/hosts line (added with sudo when run from a terminal)
#   2. Preflight (preflight.sh; may docker start postgres)
#   3. Images: Nisshi pin (pin-images.sh, mirror), own images, render
#   4. Postgres database and role nisshi (docker exec)
#   5. Namespace ssk-solace-lab, Secrets (rustfs-root, nisshi-pg),
#      RBAC, lab-postgres, server-side admission dry run of
#      everything else
#   6. RustFS (Helm), bucket lake, console ingress
#   7. OTel collector, ServiceMonitor, Grafana dashboard
#   8. Broker nisshi (PostgreSQL engine + Delta lake, 10.43.0.92)
#   9. Kafbat UI (one cluster, no login), kcat toolbox, lake-maint
#      CronJob
#  10. Solace objects in VPN default (own Terraform root)
#  11. End-to-end smoke test (scripts/smoke.sh)
#
#   ./start.sh                           # infrastructure + smoke test
#   ./start.sh --with-demo               # plus ../ssk-mdm-demo/install.sh (after a green smoke test)
#   ./start.sh --skip-smoke              # skip the end-to-end smoke test (not with --with-demo)
#   ./start.sh --allow-nisshi-downgrade  # accept a Nisshi pin that does not descend from the deployed build
#
# Secrets and schemas reach the pod templates as content hashes
# (annotations ssk.solace.lab/*-sha), so a changed value rolls its
# consumers on any later run, also after a run that died half-way.
# The Nisshi build is the digest pin in defaults.env (NISSHI_PIN_*);
# the pod template carries its revision, which the revision guard of
# scripts/pin-images.sh compares with the pin. A layout with the
# retired second broker is refused by preflight (run ./stop.sh first).
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

WITH_DEMO=0
SKIP_SMOKE=0
PIN_ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --with-demo) WITH_DEMO=1 ;;
    --skip-smoke) SKIP_SMOKE=1 ;;
    --allow-nisshi-downgrade) PIN_ARGS+=(--allow-nisshi-downgrade) ;;
    -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
  shift
done
# The demo is installed only after a green smoke test (contract with
# ../ssk-mdm-demo), so the two flags exclude each other.
if [ "$WITH_DEMO" = 1 ] && [ "$SKIP_SMOKE" = 1 ]; then
  die "--with-demo installs the demo only after a green smoke test -- drop --skip-smoke."
fi

TOTAL=11
R="$RENDER_DIR/k8s"
SENDER_STATE="not checked"
SMOKE_RC=0
SMOKE_STATE="skipped (--skip-smoke)"
DEMO_RC=0
DEMO_STATE="not requested (--with-demo)"
REBUILT=0    # 1 = sender missing on solace-1 although the state had objects

dry_run_check() {   # dry_run_check LABEL FILE -- server-side admission dry run
  kubectl apply --dry-run=server --server-side --field-manager="$FIELD_MANAGER" \
    --force-conflicts -f "$2" >"$WORK/dryrun.out" 2>&1 ||
    { indent <"$WORK/dryrun.out"; die "admission dry run of $1 failed (see above)."; }
  if grep -qi 'would violate PodSecurity' "$WORK/dryrun.out"; then
    grep -i 'warning' "$WORK/dryrun.out" | indent || true
    die "admission dry run of $1: Pod Security restricted would reject its pods (see above)."
  fi
  info "  $1: admitted"
}

# --- 1. Environment ---------------------------------------------------------------
step "Environment"
no_xtrace
need_cmd kubectl helm terraform jq python3 openssl curl docker git envsubst shasum perl
python3 -c 'import yaml' 2>/dev/null || die "python3 module yaml missing (pip3 install pyyaml)."
work_init
ensure_env
validate_tunables
check_fixed_names
require_lab_context
info "context $KCTX, namespace $NS"
# The /etc/hosts line (open decision O11, changed 2026-12-02): added with
# sudo when stdin and stdout are a terminal (sudo asks for the password),
# else only printed as a WARNING. It never fails the run. hosts.sh needs
# the terminal itself, so its output is not piped.
if "$SSK_DIR/scripts/hosts.sh" --check; then
  info "/etc/hosts maps $NISSHI_HOSTS"
elif [ -t 0 ] && [ -t 1 ]; then
  if ! "$SSK_DIR/scripts/hosts.sh" --apply --yes || ! "$SSK_DIR/scripts/hosts.sh" --check; then
    warn "/etc/hosts line not added -- run: $HOSTS_ADD_CMD"
  fi
else
  warn "/etc/hosts does not map $NISSHI_HOSTS (no terminal for sudo) -- run: $HOSTS_ADD_CMD"
fi

# --- 2. Preflight -------------------------------------------------------------------
step "Preflight"
if ! "$SSK_DIR/preflight.sh" --from-start 2>&1 | indent; then
  die "preflight NOT READY -- fix the [FAIL] items and re-run ./start.sh."
fi

# --- 3. Images ------------------------------------------------------------------------
step "Images"
# Child scripts run through run_child: their warnings (the ghcr fallback
# when the mirror push failed, an image of the wrong architecture) reach
# the summary of this run. pin-images.sh writes .rendered/images.env
# (NISSHI_CHANNEL, NISSHI_REVISION, NISSHI_DIGEST, NISSHI_MIRROR_DIGEST,
# NISSHI_IMAGE, NISSHI_SOURCE).
run_child "$SSK_DIR/scripts/pin-images.sh" ${PIN_ARGS[@]+"${PIN_ARGS[@]}"}
# shellcheck source=/dev/null
. "$RENDER_DIR/images.env"
run_child "$SSK_DIR/scripts/build-images.sh"
# shellcheck source=/dev/null
. "$RENDER_DIR/built-images.env"
render_all
info "rendered $(find "$R" -name '*.yaml' | wc -l | tr -d ' ') manifests into .rendered/k8s"

# --- 4. Postgres ------------------------------------------------------------------------
step "Postgres database and role nisshi"
run_child "$SSK_DIR/scripts/postgres-init.sh"

# --- 5. Namespace and base -----------------------------------------------------------------
step "Namespace, Secrets, RBAC, lab-postgres"
kapply "$R/00-namespace.yaml"
wait_ns_bootstrap
info "registry-pull-secret and solace-lab-ca-trust-bundle present"

# A changed Secret rolls its consumers through the content-hash annotations
# of their pod templates (render_all), not through a restart in this run.
(umask 077 && printf 'RUSTFS_ACCESS_KEY=%s\nRUSTFS_SECRET_KEY=%s\n' \
  "$RUSTFS_ACCESS_KEY" "$RUSTFS_SECRET_KEY" >"$WORK/rustfs-root.env")
apply_secret rustfs-root "$WORK/rustfs-root.env"
(umask 077 && printf 'password=%s\n' "$NISSHI_PG_PASSWORD" >"$WORK/nisshi-pg.env")
apply_secret nisshi-pg "$WORK/nisshi-pg.env"
rm -f "$WORK"/*.env

kapply "$R/05-rbac.yaml" "$R/10-lab-postgres.yaml"

# Jobs are immutable: drop the finished bucket Job before the dry run.
kubectl -n "$NS" delete job rustfs-buckets --ignore-not-found --wait=true >/dev/null
# PSA `enforce` rejects only Pods; for Deployments, StatefulSets, Jobs and
# CronJobs the API answers success plus a "would violate PodSecurity"
# warning (warn label), so dry_run_check also fails on that warning.
info "admission dry run (Kyverno + Pod Security restricted):"
for f in "$R"/[0-9][0-9]-*.yaml; do
  case "$(basename "$f")" in 00-* | 05-* | 10-*) continue ;; esac
  dry_run_check "$(basename "$f")" "$f"
done

# --- 6. RustFS -------------------------------------------------------------------------------
step "RustFS (S3 store) and bucket lake"
# The verified chart is cached in .cache/ (gitignored), so a re-run
# without internet (the documented recovery) still gets past this step.
CACHE_DIR="$SSK_DIR/.cache"
TGZ="$CACHE_DIR/rustfs-$RUSTFS_CHART_VERSION.tgz"
chart_ok() { [ -f "$1" ] && [ "$(shasum -a 256 "$1" | cut -d' ' -f1)" = "$RUSTFS_CHART_SHA256" ]; }
if chart_ok "$TGZ"; then
  info "RustFS chart $RUSTFS_CHART_VERSION from .cache/ (sha256 verified)"
else
  helm pull rustfs --repo "$RUSTFS_CHART_REPO" --version "$RUSTFS_CHART_VERSION" \
    -d "$WORK" >/dev/null 2>"$WORK/helm-pull.err" ||
    { indent <"$WORK/helm-pull.err"; die "helm pull of the RustFS chart $RUSTFS_CHART_VERSION failed and .cache/ holds no verified copy."; }
  chart_ok "$WORK/rustfs-$RUSTFS_CHART_VERSION.tgz" ||
    die "RustFS chart $RUSTFS_CHART_VERSION missing or its checksum differs from RUSTFS_CHART_SHA256 (defaults.env)."
  mkdir -p "$CACHE_DIR"
  chmod 700 "$CACHE_DIR"
  mv "$WORK/rustfs-$RUSTFS_CHART_VERSION.tgz" "$TGZ"
  chmod 600 "$TGZ"
  info "RustFS chart $RUSTFS_CHART_VERSION pulled, verified and cached in .cache/"
fi
HELM_SET=(
  --set-string "image.rustfs.repository=$RUSTFS_IMAGE_REPO"
  --set-string "image.rustfs.tag=$RUSTFS_IMAGE_TAG"
  --set-string "image.initImage.repository=$BUSYBOX_IMAGE_REPO"
  --set-string "image.initImage.tag=$BUSYBOX_IMAGE_TAG"
  # RustFS reads rustfs-root only at start: a key change rolls it.
  --set-string "podAnnotations.ssk\.solace\.lab/rustfs-root-sha=$RUSTFS_ROOT_SHA"
)
helm template rustfs "$TGZ" -n "$NS" -f "$SSK_DIR/helm/rustfs-values.yaml" \
  "${HELM_SET[@]}" --skip-tests >"$WORK/rustfs-rendered.yaml" 2>"$WORK/helm-template.err" ||
  { indent <"$WORK/helm-template.err"; die "helm template of the RustFS chart failed."; }
dry_run_check "RustFS chart" "$WORK/rustfs-rendered.yaml"
helm upgrade --install rustfs "$TGZ" -n "$NS" \
  -f "$SSK_DIR/helm/rustfs-values.yaml" \
  "${HELM_SET[@]}" \
  --wait --timeout 5m >"$WORK/helm.log" 2>&1 ||
  { tail -20 "$WORK/helm.log" | indent; die "helm upgrade --install rustfs failed (see above)."; }
# NOTES are not printed (a chart may echo credentials there).
grep -E '^(STATUS|REVISION):' "$WORK/helm.log" | indent || true
kubectl -n "$NS" delete job rustfs-buckets --ignore-not-found --wait=true >/dev/null
kapply "$R/20-rustfs-buckets-job.yaml"
if wait_job rustfs-buckets 180; then
  kubectl -n "$NS" logs job/rustfs-buckets --tail=10 2>/dev/null | indent || true
  info "bucket lake: present"
else
  kubectl -n "$NS" logs job/rustfs-buckets --tail=20 2>/dev/null | indent || true
  die "bucket Job rustfs-buckets failed (log above; G0-03 fallback: curl --aws-sigv4 via port-forward)."
fi
kapply "$R/21-lake-console.yaml"

# --- 7. Observability ---------------------------------------------------------------------------
step "Observability (OTel collector, dashboard)"
kapply "$R/30-otel-collector.yaml"
cm_from_files dashboard-ssk-nisshi \
  "$PART_OF_LABEL,app.kubernetes.io/name=dashboard-ssk-nisshi,app.kubernetes.io/component=observability,grafana_dashboard=1" \
  "grafana_folder=SSK" \
  "$SSK_DIR/k8s/dashboards/ssk-nisshi.json"
wait_rollout deploy/otel-collector 120 || true

# --- 8. Broker ---------------------------------------------------------------------------------------
step "Broker nisshi (PostgreSQL engine + Delta lake, $NISSHI_IP)"
# The projected /schema volume needs ConfigMap nisshi-schemas (that source
# is not optional), so it goes before the StatefulSet; a schema change
# rolls the pod through the SCHEMAS_SHA annotation.
cm_from_files nisshi-schemas \
  "$PART_OF_LABEL,app.kubernetes.io/name=nisshi-schemas,app.kubernetes.io/component=broker" "" \
  "$SSK_DIR"/k8s/schemas/*.json
kapply "$R/41-nisshi.yaml"
# After a Rancher Desktop or Mac restart Postgres stays down until
# preflight starts it; the crash-looping pod would otherwise wait out up
# to 5 min of back-off.
kick_crashloop app.kubernetes.io/name=nisshi sts/nisshi
kubectl -n "$NS" rollout status sts/nisshi --timeout=180s 2>&1 | indent ||
  die "sts/nisshi not ready after 180 s -- it starts only when Postgres answers (container postgres, DB nisshi); log: kubectl -n $NS logs nisshi-0"

# --- 9. Tools and UI ------------------------------------------------------------------------------------
step "Kafbat UI, kcat, lake-maint"
kapply "$R/50-kafka-ui.yaml" "$R/51-kcat.yaml" "$R/60-lake-maint.yaml"
wait_rollout deploy/kafka-ui 240 || true
wait_rollout deploy/kcat 60 || true
if ! kubectl -n "$NS" wait --for=condition=Ready certificate/kafka-ui certificate/lake-console \
  --timeout=120s >/dev/null 2>&1; then
  warn "certificates kafka-ui / lake-console not Ready after 120 s (kubectl -n $NS describe certificate)."
else
  info "certificates kafka-ui, lake-console: Ready"
fi

# --- 10. Solace objects ------------------------------------------------------------------------------------
step "Solace objects in VPN default (Terraform)"
semp_creds
SENDER="$(names_get solace.terraform.kafka_sender)"
SE="$(urlenc "$SENDER")"
TF_N="$(tf_state_count)" ||
  die "the SSK Terraform state cannot be used (see the message above) -- fix the permissions of the file it names (or of terraform/); or, when terraform/terraform.tfstate.backup (the state before the last Terraform run) lists the SSK objects, move the damaged terraform.tfstate into state-archive/ (mkdir -p -m 700 state-archive; a dated file name) and copy the backup in its place; if neither file is usable, see README.md, Recovery; then re-run ./start.sh."
if [ "$TF_N" -gt 0 ]; then
  semp GET "/SEMP/v2/config/msgVpns/$VPN/kafkaSenders/$SE?select=kafkaSenderName"
  semp_ok_or_die
  if semp_missing; then
    mkdir -p "$SSK_DIR/state-archive"
    chmod 700 "$SSK_DIR/state-archive"
    ARCH="$SSK_DIR/state-archive/$(date -u +%Y%m%dT%H%M%SZ)-ssk.tfstate"
    (umask 077 && cp "$SSK_DIR/terraform/terraform.tfstate" "$ARCH")
    chmod 600 "$ARCH"
    note "sender $SENDER missing on solace-1 (rebuilt?) -- state archived to state-archive/$(basename "$ARCH")."
    REBUILT=1
  fi
fi
tf_init
# The provider creates with SEMP PUT (create-or-replace): an object of the
# same name that is not in the SSK state would be adopted and overwritten,
# and later destroyed by stop.sh. VPN default is shared, so refuse that.
# The check compares address AND name: after a rename in names.yaml the
# address is still in the state, but the new name is not, so it is checked.
tf_state_names >"$WORK/tf-state.names"
for pair in \
  "solacebroker_msg_vpn_client_profile.ssk_client:clientProfiles:solace.terraform.client_profile" \
  "solacebroker_msg_vpn_acl_profile.ssk_smoke:aclProfiles:solace.terraform.acl_profile" \
  "solacebroker_msg_vpn_client_username.ssk_smoke:clientUsernames:solace.terraform.client_username" \
  "solacebroker_msg_vpn_queue.dmq_bridge:queues:solace.terraform.dmq" \
  "solacebroker_msg_vpn_kafka_sender.to_nisshi:kafkaSenders:solace.terraform.kafka_sender"; do
  addr="${pair%%:*}"
  rest="${pair#*:}"
  coll="${rest%%:*}"
  name="$(names_get "${rest#*:}")"
  grep -qxF "$addr=$name" "$WORK/tf-state.names" && continue
  semp GET "/SEMP/v2/config/msgVpns/$VPN/$coll/$(urlenc "$name")"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    die "$coll/$name already exists in VPN $VPN but is not in the SSK Terraform state -- terraform would adopt and overwrite it, and ./stop.sh would delete it. Rename it in names.yaml; import it (terraform import) only if it is an SSK leftover, for example after a lost state."
  elif ! semp_missing; then
    die "SEMP GET $coll/$name answered HTTP $SEMP_CODE: $(semp_err)"
  fi
done
if ! tf apply -auto-approve -input=false -no-color >"$WORK/tf-apply.log" 2>&1; then
  tail -30 "$WORK/tf-apply.log" | indent
  die "terraform apply failed (see above; re-run ./start.sh)."
fi
grep -E '^(Apply complete|No changes)|: (Creation|Modifications|Destruction) complete' \
  "$WORK/tf-apply.log" | indent || true
TF_N="$(tf_state_count)" || die "terraform apply left an unreadable state (see above)."
[ "$TF_N" -gt 0 ] || die "terraform apply left an empty state."
SENDER_STATE="down"
for i in $(seq 1 30); do
  semp GET "/SEMP/v2/monitor/msgVpns/$VPN/kafkaSenders/$SE?select=up,failureReason,lastNotice"
  if [ "$(printf '%s' "$SEMP_BODY" | jq -r '.data.up // false' 2>/dev/null)" = true ]; then
    SENDER_STATE="up"
    break
  fi
  [ "$i" = 30 ] || sleep 2
done
if [ "$SENDER_STATE" = up ]; then
  info "Kafka sender $SENDER: up"
else
  REASON="$(printf '%s' "$SEMP_BODY" |
    jq -r '(.data.failureReason // "") + " " + (.data.lastNotice // "")' 2>/dev/null || true)"
  SENDER_STATE="down (${REASON:-unknown})"
  warn "Kafka sender $SENDER not up after 60 s: ${REASON:-unknown}"
fi

# --- 11. Smoke test --------------------------------------------------------------------------------------------
step "Smoke test"
if [ "$SKIP_SMOKE" = 0 ]; then
  W0="$WARN_LIST"
  if run_child "$SSK_DIR/scripts/smoke.sh"; then
    SMOKE_STATE="passed"
    [ "$WARN_LIST" = "$W0" ] || SMOKE_STATE="passed with warnings"
  else
    SMOKE_RC=1
    SMOKE_STATE="FAILED"
    warn "smoke test failed -- after a fix: ./scripts/smoke.sh"
  fi
else
  info "skipped (--skip-smoke)"
fi
if [ "$WITH_DEMO" = 1 ]; then
  if [ "$SMOKE_RC" != 0 ]; then
    DEMO_STATE="not installed (smoke test failed)"
    warn "demo not installed: the smoke test failed -- fix it, then ./start.sh --with-demo"
  elif [ ! -x "$DEMO_DIR/install.sh" ]; then
    with_demo_hook install
    DEMO_STATE="not there yet (../ssk-mdm-demo)"
  elif with_demo_hook install; then
    DEMO_STATE="installed"
  else
    DEMO_RC=1
    DEMO_STATE="FAILED"
    warn "demo install failed -- after a fix: ../ssk-mdm-demo/install.sh (or ./start.sh --with-demo)"
  fi
elif demo_installed; then
  DEMO_STATE="installed, not refreshed"
  if [ "$REBUILT" = 1 ]; then
    warn "solace-1 was rebuilt and the demo is installed -- run ./start.sh --with-demo to restore its broker objects"
  else
    warn "the demo is installed -- run ./start.sh --with-demo to restore or refresh its broker objects"
  fi
fi

# --- Summary ------------------------------------------------------------------------------------------------------
row() { printf "   %-30s %s\n" "$1" "$2"; }
echo "== Endpoints"
row "Kafbat UI" "https://kafka.solace.lab (read-only, no login)"
row "RustFS console" "https://lake.solace.lab/rustfs/console/ (keys: RUSTFS_ACCESS_KEY / RUSTFS_SECRET_KEY in .env)"
row "Grafana" "https://monitoring.solace.lab (folder SSK)"
row "Kafka (in cluster)" "$NISSHI_BOOTSTRAP  nisshi.$NS.svc.cluster.local:9092"
row "Postgres (in cluster)" "lab-postgres.$NS.svc.cluster.local:5432, DB nisshi (Kafka log + lake writer)"
row "kcat" "kubectl -n $NS exec deploy/kcat -- kcat -b nisshi:9092 -L"
row "S3 for DuckDB on the Mac" "kubectl -n $NS port-forward --address 127.0.0.1 svc/rustfs-svc 19000:9000"
echo "== Versions"
# The binary of a main build reports 0.8.2: the build is identified by
# channel, revision and index digest (.rendered/images.env).
DIGEST_HEX="${NISSHI_DIGEST:-}"
DIGEST_HEX="${DIGEST_HEX#sha256:}"
row "Nisshi" "${NISSHI_CHANNEL:-?} rev ${NISSHI_REVISION:0:12} ${DIGEST_HEX:0:12} (${NISSHI_SOURCE:-?})"
row "Solace Kafka sender" "$SENDER ($SENDER_STATE)"
row "Smoke test" "$SMOKE_STATE"
row "Demo (ssk-mdm-demo)" "$DEMO_STATE"
echo "== /etc/hosts"
"$SSK_DIR/scripts/hosts.sh" --print
if [ -n "$WARN_LIST" ]; then
  echo "SSK infrastructure deployed with warnings:"
  printf '%s' "$WARN_LIST"
  echo "   Follow-up: fix the items above, then re-run ./start.sh (status: ./status.sh)."
else
  echo "SSK infrastructure deployment complete."
fi
[ "$DEMO_RC" -le "$SMOKE_RC" ] || SMOKE_RC=$DEMO_RC
exit "$SMOKE_RC"
