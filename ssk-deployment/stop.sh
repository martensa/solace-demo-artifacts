#!/bin/bash
set -euo pipefail

# =============================================================
# stop.sh -- tear down the SSK infrastructure. By default the
# data stays: database nisshi (the Kafka log of the broker nisshi),
# the RustFS volume (bucket lake), the generated secrets (.env and
# their k8s Secrets) and the namespace. --purge removes those too,
# except .env (the next start reuses its secrets) and state-archive/
# (archived Terraform states, which hold the smoke password).
# =============================================================
# Never touched: other namespaces (ssk-mdm-demo only through its own
# uninstall with --with-demo), VPN default attributes and every
# event-mesh object, messages in q on solace-2, compose definitions,
# registry images. No prune of any kind.
#
# What it does:
#   1. Demo: --with-demo runs ../ssk-mdm-demo/uninstall.sh first (it
#      halts the cockpit, which would re-create Kafka receivers);
#      without it, stop refuses while the demo holds broker state or
#      runs pods
#   2. Solace runtime objects by the name list (scripts/solace-cleanup.sh)
#   3. terraform destroy of the SSK Terraform root
#   4. Kubernetes: first the RustFS writers (broker nisshi, lake-maint,
#      tools), then helm uninstall rustfs, then everything else labelled
#      app.kubernetes.io/part-of=ssk-deployment, the TLS Secrets.
#      Objects of the retired two-role layout (deploy/svc nisshi-lake)
#      carry the same labels and go with them.
#   5. --purge: namespace (incl. PVC), database and role nisshi,
#      Terraform state with .terraform/ and the lock file, /etc/hosts
#      line, .rendered/ (kept while the database is kept: it records
#      the build of the last start, which the revision guard of
#      scripts/pin-images.sh reads)
#
#   ./stop.sh                  # remove SSK workloads and broker objects, keep data
#   ./stop.sh --with-demo      # first ../ssk-mdm-demo/uninstall.sh
#   ./stop.sh --purge          # also DB/role nisshi, namespace (PVC), state
#   ./stop.sh --dry-run        # print what would be deleted
#   ./stop.sh --purge --yes    # no confirmation prompt
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

WITH_DEMO=0
PURGE=0
DRY_RUN=0
YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --with-demo) WITH_DEMO=1 ;;
    --purge) PURGE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --yes) YES=1 ;;
    -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
  shift
done

no_xtrace
need_cmd kubectl helm terraform jq python3 curl docker
work_init
load_env
check_fixed_names
require_lab_context

KINDS="deploy,sts,svc,endpointslice,ingress,job,cronjob,configmap,role,rolebinding"
# Writers of RustFS -- nisshi (Kafka log in PostgreSQL + Delta writer),
# lake-maint, tools -- go before RustFS; the RustFS chart objects carry
# component storage and are not matched. A leftover deploy/nisshi-lake of
# the two-role layout is a broker too and goes in the same pass.
WRITER_KINDS="sts,deploy,cronjob,job"
WRITER_SELECTOR="$PART_OF_LABEL,app.kubernetes.io/component in (broker,maintenance,tooling,ui,observability)"
have_crd certificates.cert-manager.io && KINDS="$KINDS,certificate"
have_crd servicemonitors.monitoring.coreos.com && KINDS="$KINDS,servicemonitor"
NS_EXISTS=0
kubectl get namespace "$NS" >/dev/null 2>&1 && NS_EXISTS=1
TF_DONE=0
PG_DROPPED=0
HOSTS_KEPT=0
TOTAL=5
# Read before anything is removed: an unreadable state must stop the run,
# or step 3 would skip the destroy and --purge delete the state AND its
# .backup while the SSK objects stay in VPN default.
TF_COUNT="$(tf_state_count)" ||
  die "the SSK Terraform state cannot be used (see the message above) -- nothing destroyed or removed; fix the permissions of the file it names (or of terraform/); or, when terraform/terraform.tfstate.backup (the state before the last Terraform run) lists the SSK objects, move the damaged terraform.tfstate into state-archive/ (mkdir -p -m 700 state-archive; a dated file name) and copy the backup in its place; if neither file is usable, see README.md, Recovery; then re-run ./stop.sh."

# --- Up front: what goes, what stays --------------------------------------------------
if [ "$PURGE" = 1 ]; then
  note "--purge removes ALL SSK data: database and role nisshi (topics, offsets,"
  note "curated history), namespace $NS with the RustFS volume (bucket lake)"
  note "and the Secrets rustfs-root, nisshi-pg, the Terraform state, the /etc/hosts line."
  note "Kept: .env (secrets are reused), state-archive/, registry images, everything outside SSK."
  if [ "$DRY_RUN" = 0 ] && [ "$YES" = 0 ]; then
    if [ -t 0 ] && [ -t 1 ]; then
      read -r -p "Purge the SSK infrastructure and its data? [y/N] " ans
      case "$ans" in y | Y | yes) YES=1 ;; *) echo "Aborted."; exit 1 ;; esac
    else
      die "--purge needs a terminal for the confirmation or --yes."
    fi
  fi
else
  note "removes the SSK workloads, Services, Ingresses and the SSK objects on solace-1."
  note "Kept: database nisshi, RustFS volume (bucket lake), Secrets, namespace, .env."
fi

# --- 1. Demo ---------------------------------------------------------------------------------
step "Demo"
# Contract with ../ssk-mdm-demo/uninstall.sh: flags --purge, --dry-run,
# --yes (purge already confirmed here); it halts the cockpit (Deployment
# cockpit, pods app.kubernetes.io/name=cockpit in ssk-mdm-demo) before it
# removes its broker objects, because a running cockpit re-creates Kafka
# receivers that are not in names.yaml.
if [ "$WITH_DEMO" = 1 ]; then
  demo_args=()
  [ "$PURGE" = 0 ] || demo_args+=(--purge)
  [ "$PURGE" = 0 ] || [ "$DRY_RUN" = 1 ] || [ "$YES" = 0 ] || demo_args+=(--yes)
  [ "$DRY_RUN" = 0 ] || demo_args+=(--dry-run)
  with_demo_hook uninstall ${demo_args[@]+"${demo_args[@]}"}
  if [ "$DRY_RUN" = 0 ]; then
    # Both checks fail closed: an API error or an unreadable state refuses.
    n="$(demo_active_pods app.kubernetes.io/name=cockpit)"
    [ "$n" = 0 ] ||
      die "the demo cockpit still runs in $DEMO_NS after uninstall.sh ($n pod(s)) -- it would re-create Kafka receivers; halt it first."
    c="$(demo_state_count)" || die "the demo Terraform state is unreadable -- refusing to continue."
    [ "$c" = 0 ] ||
      die "the demo Terraform state still holds broker objects after uninstall.sh -- fix the demo uninstall first."
  fi
else
  c="$(demo_state_count)" || die "the demo Terraform state is unreadable -- refusing to continue."
  if [ "$c" -gt 0 ]; then
    die "the demo still holds broker objects bound to to-nisshi -- run ./stop.sh --with-demo"
  fi
  n="$(demo_active_pods)"
  if [ "$n" != 0 ]; then
    die "the demo runs $n pod(s) in namespace $DEMO_NS (the cockpit re-creates Kafka receivers) -- run ./stop.sh --with-demo"
  fi
  info "no demo state and no running demo pods -- nothing to do"
fi

# --- 2./3. Solace objects ----------------------------------------------------------------------
step "Solace runtime objects (name list)"
SOLACE_UP=0
if [ -f "$EMD_TFVARS" ]; then
  semp_creds
  semp GET /SEMP/v2/config/about
  [ "$SEMP_CODE" = 200 ] && SOLACE_UP=1
fi
if [ "$SOLACE_UP" = 1 ]; then
  if [ "$DRY_RUN" = 1 ]; then
    "$SSK_DIR/scripts/solace-cleanup.sh" --dry-run
  else
    # Exit 3 = SSK objects were kept (a bound consumer, a refused delete);
    # its warnings reach this summary through run_child.
    rc=0
    run_child "$SSK_DIR/scripts/solace-cleanup.sh" || rc=$?
    case "$rc" in
      0) ;;
      3) warn "SSK runtime objects were kept on solace-1 (see the WARNING lines above) -- release them, then re-run ./stop.sh" ;;
      *) exit "$rc" ;;
    esac
  fi
elif [ "$TF_COUNT" -gt 0 ]; then
  warn "event mesh not reachable -- Solace cleanup and terraform destroy skipped, state kept; re-run ./stop.sh when it is up."
else
  warn "event mesh not reachable -- Solace runtime cleanup skipped (smoke leftovers, if any, stay on solace-1: ./scripts/solace-cleanup.sh once it is up)."
fi

step "Solace objects (terraform destroy)"
if [ "$TF_COUNT" = 0 ]; then
  # Checked before the reachability: an empty state needs no event mesh.
  info "Terraform state empty -- nothing to destroy"
  TF_DONE=1
elif [ "$SOLACE_UP" = 1 ]; then
  if [ "$DRY_RUN" = 1 ]; then
    tf state list 2>/dev/null | sed 's/^/WOULD delete /'
  else
    # destroy needs a valid value for the smoke password variable even
    # when .env was removed; its value does not matter for a delete.
    if ! printf '%s' "$SSK_SMOKE_PASSWORD" | grep -Eq '^[0-9a-f]{48}$'; then
      SSK_SMOKE_PASSWORD="$(gen_hex 24)"
    fi
    tf_init
    if ! tf destroy -auto-approve -input=false -no-color >"$WORK/tf-destroy.log" 2>&1; then
      tail -30 "$WORK/tf-destroy.log" | indent
      die "terraform destroy failed (see above; state kept)."
    fi
    grep -E '^(Destroy complete)|: Destruction complete' "$WORK/tf-destroy.log" | indent || true
    TF_DONE=1
  fi
else
  info "skipped (event mesh not reachable; state kept)"
fi

# --- 4. Kubernetes ---------------------------------------------------------------------------------
step "Kubernetes ($NS)"
if [ "$NS_EXISTS" = 0 ]; then
  info "namespace $NS not there -- nothing to do"
elif [ "$DRY_RUN" = 1 ]; then
  kubectl -n "$NS" get "$WRITER_KINDS" -l "$WRITER_SELECTOR" -o name 2>/dev/null |
    sed 's/^/WOULD delete (writers first) /' || true
  helm status rustfs -n "$NS" >/dev/null 2>&1 && echo "WOULD delete helm release rustfs (PVC rustfs-data kept)"
  # Listed like the real run deletes them: Helm objects go with the release,
  # controller-made EndpointSlices with their Service.
  kubectl -n "$NS" get "$KINDS" -o name 2>/dev/null \
    -l "$PART_OF_LABEL,app.kubernetes.io/managed-by!=Helm,endpointslice.kubernetes.io/managed-by!=endpointslice-controller.k8s.io" |
    grep -vxF -f <(kubectl -n "$NS" get "$WRITER_KINDS" -l "$WRITER_SELECTOR" -o name 2>/dev/null) |
    sed 's/^/WOULD delete /' || true
  for s in kafka-ui-tls lake-console-tls; do
    k8s_exists "secret/$s" && echo "WOULD delete secret/$s"
  done
else
  kubectl -n "$NS" delete "$WRITER_KINDS" -l "$WRITER_SELECTOR" --ignore-not-found \
    --cascade=foreground --wait=true 2>&1 | indent
  if helm status rustfs -n "$NS" >/dev/null 2>&1; then
    helm uninstall rustfs -n "$NS" --wait --timeout 5m >/dev/null
    info "helm release rustfs uninstalled (PVC rustfs-data kept by resource-policy)"
  fi
  kubectl -n "$NS" delete "$KINDS" -l "$PART_OF_LABEL" --ignore-not-found --wait=true 2>&1 | indent
  kubectl -n "$NS" delete secret kafka-ui-tls lake-console-tls --ignore-not-found 2>&1 | indent
fi

# --- 5. Purge --------------------------------------------------------------------------------------------
step "Purge"
if [ "$PURGE" = 0 ]; then
  info "not requested (--purge)"
elif [ "$DRY_RUN" = 1 ]; then
  [ "$NS_EXISTS" = 0 ] || echo "WOULD delete namespace $NS (PVC rustfs-data with bucket lake, Secrets rustfs-root, nisshi-pg)"
  echo "WOULD delete database $PG_DB and role $PG_ROLE in container $PG_CONTAINER"
  [ ! -f "$SSK_DIR/terraform/terraform.tfstate" ] || echo "WOULD delete terraform/terraform.tfstate*, .terraform/, .terraform.lock.hcl"
  echo "WOULD delete the /etc/hosts line tagged $HOSTS_MARKER (sudo, asks)"
  [ ! -d "$RENDER_DIR" ] || echo "WOULD delete .rendered/"
else
  if [ "$TF_DONE" = 1 ]; then
    rm -rf "$SSK_DIR/terraform/.terraform" "$SSK_DIR/terraform/.terraform.lock.hcl"
    rm -f "$SSK_DIR/terraform/terraform.tfstate" "$SSK_DIR"/terraform/terraform.tfstate.*
    info "Terraform state removed (state-archive/ kept)"
  else
    warn "Terraform state kept (destroy did not run) -- re-run ./stop.sh --purge when the event mesh is up."
  fi
  if [ "$NS_EXISTS" = 1 ]; then
    if kubectl delete namespace "$NS" --wait=true --timeout=180s 2>&1 | indent; then
      info "namespace $NS deleted (PVC and PV via reclaim policy Delete)"
    else
      warn "namespace $NS still terminating -- check finalizers: kubectl get ns $NS -o jsonpath='{.spec.finalizers}' (no force-delete from here)."
    fi
  fi
  # PG_DB / PG_ROLE are the fixed names of names.yaml (check_fixed_names).
  PG_DROPPED=0
  if docker info >/dev/null 2>&1 && docker container inspect "$PG_CONTAINER" >/dev/null 2>&1; then
    if ! pg_running; then
      docker start "$PG_CONTAINER" >/dev/null
      info "container $PG_CONTAINER started (docker start)"
    fi
    if pg_wait_ready; then
      printf '%s\n' "DROP DATABASE IF EXISTS $PG_DB WITH (FORCE);" "DROP ROLE IF EXISTS $PG_ROLE;" |
        psql_admin
      info "database $PG_DB and role $PG_ROLE dropped"
      PG_DROPPED=1
    else
      warn "Postgres not ready -- database $PG_DB kept; re-run ./stop.sh --purge when it is up."
    fi
  else
    warn "container $PG_CONTAINER not reachable -- database $PG_DB kept; re-run ./stop.sh --purge when it is up."
  fi
  "$SSK_DIR/scripts/hosts.sh" --remove || true
  HOSTS_KEPT=0
  if grep -q "$HOSTS_MARKER\$" /etc/hosts 2>/dev/null; then
    HOSTS_KEPT=1
    warn "/etc/hosts line tagged '$HOSTS_MARKER' kept -- remove it: sudo sed -i '' '/$HOSTS_MARKER\$/d' /etc/hosts"
  fi
  # .rendered/images.env records the build of the last start
  # (NISSHI_REVISION); while the database is kept, the revision guard of
  # scripts/pin-images.sh still needs it.
  if [ "$PG_DROPPED" = 1 ]; then
    rm -rf "$RENDER_DIR"
    info ".rendered/ removed"
  else
    info ".rendered/ kept (database $PG_DB is kept; the revision guard reads .rendered/images.env)"
  fi
fi

# --- Summary ------------------------------------------------------------------------------------------------
if [ "$DRY_RUN" = 1 ]; then
  echo "Dry run - nothing was changed."
  exit 0
fi
echo "== Kept"
if [ "$PURGE" = 1 ]; then
  info ".env (generated secrets, overrides), registry images ssk/*, state-archive/,"
  info "messages in q on solace-2 (decision 2)"
  [ "$TF_DONE" = 1 ] || info "Terraform state and provider cache (destroy did not run)"
  [ "$PG_DROPPED" = 1 ] || info "database $PG_DB and .rendered/ (Postgres was not reachable)"
  [ "$HOSTS_KEPT" = 0 ] || info "/etc/hosts line tagged '$HOSTS_MARKER'"
else
  info "database nisshi (topics, offsets, curated history), RustFS volume rustfs-data"
  info "(bucket lake), Secrets rustfs-root / nisshi-pg, .rendered/images.env,"
  info "namespace $NS, .env, /etc/hosts line, registry images ssk/*, Terraform provider cache"
fi
if [ -n "$WARN_LIST" ]; then
  echo "SSK infrastructure teardown finished with warnings:"
  printf '%s' "$WARN_LIST"
else
  echo "SSK infrastructure teardown complete."
fi
