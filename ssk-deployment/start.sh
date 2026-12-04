#!/bin/bash
set -euo pipefail

# =============================================================
# start.sh -- deploy the SSK infrastructure: one Nisshi broker
# (Kafka API; its Kafka log in the lab PostgreSQL, a Delta lake on
# RustFS) in namespace ssk-solace-lab, bridged to the Solace event
# mesh through Message VPN ssk on solace-2.
# =============================================================
# Every step is idempotent: a re-run on a healthy deployment changes
# nothing (no pod restart) unless edge carries a new main revision, and
# a re-run is also the recovery after a partial failure or a Rancher
# Desktop restart. Every start deploys the latest published Nisshi main
# build (ghcr.io tag edge), copied by digest into the lab registry and
# deployed by digest. Upstream also rebuilds edge without a new main
# commit (a new index digest): then the running copy stays.
#
# Prerequisites: the event mesh running (event-mesh-deployment);
# solace-lab-infrastructure installed (ingress-nginx, cert-manager with
# the lab CA, trust-manager, Kyverno, the lab registry); the lab
# Postgres container `postgres`; `docker login registry.solace.lab`;
# internet access to ghcr.io, Docker Hub, the RustFS chart repository,
# the Terraform registry with GitHub releases (the solacebroker provider
# at terraform init) and, when an own image is built, PyPI and the
# Alpine package mirror.
#
# Steps:
#    1. Environment: CLIs, kube context (pinned for the run),
#       defaults.env and its tunables
#    2. Preflight: read-only checks, each failure with its fix (it may
#       docker start postgres and add the /etc/hosts line with sudo)
#    3. Images: the broker image mirrored to registry.solace.lab/ssk/ssk
#       (a rebuilt edge of the running revision keeps the running copy);
#       lake-maint and kcat built when needed, pushed
#    4. Namespace ssk-solace-lab, admission dry run of every manifest
#    5. Postgres: Secret ssk-pg, database and role ssk
#    6. RustFS (Helm chart, sha256 verified; a release that an
#       interrupted run left pending is cleared first; without the chart
#       download a deployed release of this chart version and RustFS
#       image stays, with a WARNING), Service lab-postgres, bucket lake,
#       lake console
#    7. Broker ssk: StatefulSet ssk, pod ssk-0, Service 10.43.0.92:9092;
#       when the new build refuses the database or does not become Ready,
#       the build that served before runs again and start stops (exit 1)
#    8. Smoke topics: smoke.in.v1 and smoke.out.v1 (raw), smoke.lake.v1
#       (lake)
#    9. Kafbat UI, kcat, lake-maint, Grafana dashboard SSK
#   10. Solace: VPN ssk on solace-2 (Terraform), wait for the bridge
#   11. Smoke test (scripts/smoke.sh)
#   12. lake-maint: one run of the CronJob now (Job lake-maint-start); a
#       failure is a WARNING
#   13. Registry tidy: superseded tags of ssk/ssk, ssk/lake-maint and
#       ssk/kcat
#   14. Summary
# Exit 0 when everything is deployed and the smoke test passed, else 1.
#
#   ./start.sh   # deploy or update everything, then run the smoke test
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

if [ $# -gt 0 ]; then
  case "$1" in
    -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
    *) echo "Unknown argument: $1 (start.sh takes none)" >&2; exit 1 ;;
  esac
fi

TOTAL=14
# The Kafka bridge on solace-2: the same literals as terraform/locals.tf.
SENDER=to-ssk                  # Kafka sender: queue smoke -> smoke.out.v1
SENDER_QUEUE=smoke
RECEIVER=from-ssk              # Kafka receiver: smoke.in.v1 -> smoke/v1
RECEIVER_TOPIC=smoke.in.v1
R=""                           # manifests after render_all, $WORK/k8s
T0=""
LAKE_MAINT_TAG=""
KCAT_TAG=""
PREV_IMAGE=""                  # the build to go back to in step 7: a Ready
PREV_REV=""                    # ssk-0's, else the template's; its revision
LAKE_MAINT_JOB=lake-maint-start  # the lake-maint run of step 12
LAKE_MAINT_STATE="not run"

# --- 1. Environment -------------------------------------------------------------
step_environment() {
  work_init
  lock_acquire
  need_cmd docker kubectl helm jq curl shasum openssl envsubst terraform timeout python3
  T0="$(now_ms)"
  docker buildx version >/dev/null 2>&1 ||
    die "docker buildx not found (the docker CLI plugin of Rancher Desktop; it copies the broker image)."
  require_lab_context
  load_defaults
  validate_tunables
  R="$WORK/k8s"
  info "context $KCTX, namespace $NS"
}

# --- 3. Images ---------------------------------------------------------------------
# built_tag NAME REF -> TAG of REF = <REGISTRY>/ssk/NAME:TAG@sha256:<64 hex>
built_tag() {
  local name="$1" ref="$2" tag
  tag="${ref%@sha256:*}"
  tag="${tag#"$REGISTRY/ssk/$name:"}"
  case "$ref" in
    "$REGISTRY/ssk/$name:"?*@sha256:*) ;;
    *) die "build-images.sh wrote no image reference for $name (got '${ref:-nothing}')." ;;
  esac
  printf '%s' "$tag" | grep -Eq '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' &&
    printf '%s' "${ref##*@sha256:}" | grep -Eq '^[0-9a-f]{64}$' ||
    die "build-images.sh wrote an invalid image reference for $name: $ref"
  printf '%s\n' "$tag"
}

step_images() {
  local d line
  resolve_ssk_image
  d="${SSK_IMAGE#*@sha256:}"
  info "broker: Nisshi main build ${SSK_REVISION:0:12} (index ${d:0:12}, created $SSK_IMAGE_CREATED)"
  # build-images.sh is a child process with a WARN_LIST of its own: its
  # warnings (an image of another CPU architecture than the node) come
  # back through SSK_WARN_FILE and join the summary. It printed them
  # already, so they are added here without warn.
  : >"$WORK/child-warnings"
  SSK_WARN_FILE="$WORK/child-warnings" "$SSK_DIR/scripts/build-images.sh" "$WORK/built-images.env" ||
    die "scripts/build-images.sh failed (see above)."
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] || WARN_LIST="${WARN_LIST}   - ${line% }
"
  done <"$WORK/child-warnings"
  # shellcheck source=/dev/null
  . "$WORK/built-images.env"
  LAKE_MAINT_TAG="$(built_tag lake-maint "${LAKE_MAINT_IMAGE:-}")" || exit 1
  KCAT_TAG="$(built_tag kcat "${KCAT_IMAGE:-}")" || exit 1
}

# --- 4. Namespace --------------------------------------------------------------------
# The hash of Secret ssk-pg exists only after step 5; the dry run does
# not depend on it, so this render uses a placeholder and step 5 renders
# again.
step_namespace() {
  local f
  SSK_PG_SHA=pending
  render_all
  kapply "$R/00-namespace.yaml"
  wait_ns_bootstrap
  info "registry-pull-secret and solace-lab-ca-trust-bundle present"
  # A Job is immutable: drop the finished bucket Job before its dry run.
  kubectl -n "$NS" delete job rustfs-buckets --ignore-not-found --wait=true >/dev/null ||
    die "could not delete the old Job rustfs-buckets."
  info "admission dry run (Kyverno, Pod Security restricted):"
  for f in "$R"/[0-9][0-9]-*.yaml; do
    case "$(basename "$f")" in 00-*) continue ;; esac
    dry_run_check "$(basename "$f")" "$f"
  done
}

# --- 5. Postgres ----------------------------------------------------------------------
# The password of role ssk lives only in Secret ssk-pg; its hash in the
# broker's pod template rolls the pod when it changes.
step_postgres() {
  ensure_pg_secret
  pg_ensure
  SSK_PG_SHA="$(secret_sha ssk-pg)" || die "cannot read Secret ssk-pg to hash it."
  printf '%s' "$SSK_PG_SHA" | grep -Eq '^[0-9a-f]{16}$' ||
    die "the hash of Secret ssk-pg is not 16 hex characters."
  render_all
}

# --- 6. RustFS ---------------------------------------------------------------------------
# Status of the newest revision of release rustfs; empty when there is
# none, or when the API did not answer (the upgrade then fails on its
# own). helm history carries no manifest: helm status -o json and helm
# get would carry the rendered Secret rustfs-secret.
rustfs_status() {
  local st
  st="$(helm -n "$NS" history rustfs --max 1 -o json 2>/dev/null |
    jq -r '.[-1].status // empty' 2>/dev/null)" || st=""
  printf '%s' "$st"
}

# The same newest revision as "<status> <chart>", for example
# "deployed rustfs-1.0.7"; empty as above.
rustfs_release() {
  local st
  st="$(helm -n "$NS" history rustfs --max 1 -o json 2>/dev/null |
    jq -r '.[-1] // empty | "\(.status) \(.chart)"' 2>/dev/null)" || st=""
  printf '%s' "$st"
}

# A run that Helm could not finish (terminal closed, SIGKILL, API gone
# when --wait ended, an interrupted stop.sh) leaves release rustfs
# pending or uninstalling, and Helm then refuses every upgrade. This run
# holds the SSK lock, so that state is stale unless a helm process still
# works on the release. pending-upgrade and pending-rollback go back to
# the newest revision that was deployed. pending-install, uninstalling
# and a release that never deployed are uninstalled: the PVC rustfs-data
# has resource-policy keep, so its data stays and the install adopts it.
rustfs_unstick() {
  local st rev=""
  local cmd=()
  st="$(rustfs_status)"
  case "$st" in
    pending-install | pending-upgrade | pending-rollback | uninstalling) ;;
    *) return 0 ;;
  esac
  if pgrep -f 'helm .*(upgrade|install|rollback|uninstall) .*rustfs' >/dev/null 2>&1; then
    die "Helm release rustfs is $st and a helm process still works on it -- wait until it ends, then re-run ./start.sh."
  fi
  case "$st" in
    pending-upgrade | pending-rollback)
      rev="$(helm -n "$NS" history rustfs -o json 2>/dev/null |
        jq -r '[.[] | select(.status == "deployed" or .status == "superseded") | .revision] | max // empty' \
          2>/dev/null)" || rev=""
      ;;
  esac
  if [ -n "$rev" ]; then
    cmd=(rollback rustfs "$rev")
    info "Helm release rustfs is $st (an interrupted run) -- rolling it back to revision $rev (the PVC rustfs-data stays)"
  else
    cmd=(uninstall rustfs)
    info "Helm release rustfs is $st (an interrupted run) -- uninstalling it (the PVC rustfs-data stays; the install adopts it)"
  fi
  helm -n "$NS" "${cmd[@]}" --wait --timeout 5m >"$WORK/helm-unstick.log" 2>&1 ||
    { tail -20 "$WORK/helm-unstick.log" | indent
      die "helm ${cmd[*]} failed (see above). By hand: helm -n $NS ${cmd[*]} --wait (a release that never deployed: helm -n $NS uninstall rustfs --wait), then re-run ./start.sh."; }
}

# The chart is downloaded on every run into $WORK and must match
# RUSTFS_CHART_SHA256. --repository-config names a file that does not
# exist and is never created: Helm 4 would otherwise look up every
# repository of the user's repositories.yaml in the empty
# --repository-cache and fail. Helm deletes the temporary index of --repo
# itself. The chart renders Secret rustfs-secret with the documented
# default login (helm/rustfs-values.yaml). Offline (or with the chart
# host down) a release that runs exactly this chart version and the
# RustFS image of defaults.env (the bucket Job runs that image too) stays
# as it is, with a WARNING, so that a re-run still reaches the later
# steps; a first start needs the chart.
step_rustfs() {
  local tgz="$WORK/rustfs-$RUSTFS_CHART_VERSION.tgz" sum rc=0 why="" run_img
  local helm_set=(
    --set-string "image.rustfs.repository=$RUSTFS_IMAGE_REPO"
    --set-string "image.rustfs.tag=$RUSTFS_IMAGE_TAG"
    --set-string "image.initImage.repository=$BUSYBOX_IMAGE_REPO"
    --set-string "image.initImage.tag=$BUSYBOX_IMAGE_TAG"
  )
  timeout --foreground -k 5 120 helm pull rustfs --repo "$RUSTFS_CHART_REPO" --version "$RUSTFS_CHART_VERSION" \
    --repository-config "$WORK/helm-repositories.yaml" --repository-cache "$WORK/helm-cache" \
    -d "$WORK" >/dev/null 2>"$WORK/helm-pull.err" || rc=$?
  if [ "$rc" != 0 ]; then
    indent <"$WORK/helm-pull.err"
    [ "$rc" != 124 ] || why=" (no answer within 120 s)"
    [ "$(rustfs_release)" = "deployed rustfs-$RUSTFS_CHART_VERSION" ] ||
      die "helm pull of the RustFS chart $RUSTFS_CHART_VERSION from $RUSTFS_CHART_REPO failed$why."
    run_img="$(kubectl -n "$NS" get deploy rustfs --request-timeout=10s \
      -o jsonpath='{.spec.template.spec.containers[?(@.name=="rustfs")].image}' 2>/dev/null || true)"
    [ "$run_img" = "$RUSTFS_IMAGE" ] ||
      die "helm pull of the RustFS chart $RUSTFS_CHART_VERSION from $RUSTFS_CHART_REPO failed$why, and the deployed RustFS runs ${run_img:-an unreadable image}, not $RUSTFS_IMAGE (defaults.env): re-run once the chart host answers."
    warn "could not download the RustFS chart $RUSTFS_CHART_VERSION from $RUSTFS_CHART_REPO$why -- keeping the deployed release rustfs; changes to helm/rustfs-values.yaml are not applied."
  else
    [ -f "$tgz" ] || die "helm pull wrote no rustfs-$RUSTFS_CHART_VERSION.tgz."
    sum="$(shasum -a 256 "$tgz" | cut -d' ' -f1)"
    [ "$sum" = "$RUSTFS_CHART_SHA256" ] ||
      die "the RustFS chart $RUSTFS_CHART_VERSION has sha256 $sum; defaults.env expects $RUSTFS_CHART_SHA256 (RUSTFS_CHART_SHA256)."
    info "RustFS chart $RUSTFS_CHART_VERSION downloaded, sha256 verified"
    helm template rustfs "$tgz" -n "$NS" -f "$SSK_DIR/helm/rustfs-values.yaml" \
      "${helm_set[@]}" --skip-tests >"$WORK/rustfs-chart.yaml" 2>"$WORK/helm-template.err" ||
      { indent <"$WORK/helm-template.err"; die "helm template of the RustFS chart failed."; }
    dry_run_check "RustFS chart" "$WORK/rustfs-chart.yaml"
    rustfs_unstick
    helm upgrade --install rustfs "$tgz" -n "$NS" -f "$SSK_DIR/helm/rustfs-values.yaml" \
      "${helm_set[@]}" --wait --timeout 5m >"$WORK/helm.log" 2>&1 ||
      { tail -20 "$WORK/helm.log" | indent; die "helm upgrade --install rustfs failed (see above)."; }
    # NOTES are never printed (a chart may echo credentials there).
    grep -E '^(STATUS|REVISION):' "$WORK/helm.log" | indent || true
  fi
  kapply "$R/10-lab-postgres.yaml"
  kubectl -n "$NS" delete job rustfs-buckets --ignore-not-found --wait=true >/dev/null ||
    die "could not delete the old Job rustfs-buckets."
  kapply "$R/20-rustfs-buckets-job.yaml"
  if wait_job rustfs-buckets 180; then
    kubectl -n "$NS" logs job/rustfs-buckets --tail=10 2>/dev/null | indent || true
    info "bucket lake: present"
  else
    kubectl -n "$NS" logs job/rustfs-buckets --tail=20 2>/dev/null | indent || true
    die "bucket Job rustfs-buckets did not complete within 180 s (log above; kubectl -n $NS describe job rustfs-buckets)."
  fi
  kapply "$R/21-lake-console.yaml"
}

# --- 7. Broker ------------------------------------------------------------------------------
# The build to go back to when the new build does not start
# (broker_rollback). A Ready ssk-0 has opened database ssk (its listener
# binds only after the schema check): its build. An absent or not-Ready
# ssk-0 (after a Rancher Desktop restart it waits out its CrashLoopBackOff
# until Postgres answers): the build in the StatefulSet template, which
# the rollback proves, since it succeeds only once that build is Ready.
prev_build_capture() {
  local js img="" rev=""
  PREV_IMAGE=""
  PREV_REV=""
  js="$(kubectl -n "$NS" get pod "$SSK_POD" --ignore-not-found -o json --request-timeout=10s 2>/dev/null || true)"
  if [ -n "$js" ] && [ "$(jq -r '[.status.containerStatuses[]? | select(.name == "ssk") | .ready] | first // false' \
    <<<"$js" 2>/dev/null || true)" = true ]; then
    img="$(jq -r '.spec.containers[]? | select(.name == "ssk") | .image' <<<"$js" 2>/dev/null || true)"
    rev="$(jq -r '.metadata.annotations["ssk.solace.lab/revision"] // empty' <<<"$js" 2>/dev/null || true)"
  elif _running_ssk_image; then
    img="$RUN_IMAGE"
    rev="$RUN_REV"
  fi
  if [ -n "$img" ] && [ "$img" != "$SSK_IMAGE" ] && is_mirror_ref "$img" &&
    printf '%s' "$rev" | grep -Eq '^[0-9a-f]{40}$'; then
    PREV_IMAGE="$img"
    PREV_REV="$rev"
  fi
}

# broker_rollback WHY [nowait] -- ssk-0 back to the build that served
# before this start (PREV_IMAGE, PREV_REV), through the normal path:
# render_all checks the image and the revision, kapply keeps the field
# manager. The new pod is not Ready, and OrderedReady never replaces such a
# pod: kick_stale_pod deletes it (gracefully). In a subshell, so that a die
# in it ends only the rollback; 0 once the previous build is Ready again,
# with nowait once it is back in the template.
broker_rollback() {
  info "build ${SSK_REVISION:0:12} $1 -- $SSK_POD goes back to the previous build ${PREV_REV:0:12}"
  if (
    SSK_IMAGE="$PREV_IMAGE"
    SSK_REVISION="$PREV_REV"
    render_all
    kapply "$R/40-ssk.yaml"
    kick_stale_pod "$SSK_STS" "$SSK_POD"
    [ "${2:-}" != nowait ] || exit 0
    kubectl -n "$NS" rollout status "sts/$SSK_STS" --timeout=180s >"$WORK/rollout-prev.out" 2>&1 ||
      { indent <"$WORK/rollout-prev.out"; exit 1; }
    indent <"$WORK/rollout-prev.out"
  ); then
    return 0
  fi
  info "the way back to the previous build ${PREV_REV:0:12} did not work (see above)"
  return 1
}

# The build in the StatefulSet template (12 characters of its revision),
# for the messages after a way back that did not work.
template_build() {
  if _running_ssk_image; then
    printf '%s' "${RUN_REV:0:12}"
  else
    printf '(unreadable)'
  fi
}

# The last 30 log lines of ssk-0 (else of its previous container), then
# die with the likely cause.
broker_not_ready() {
  local cur="$WORK/ssk-0.log" prev="$WORK/ssk-0.previous.log" new_rev="$SSK_REVISION" why schema=0
  local seen="no container log yet"
  kubectl -n "$NS" logs "$SSK_POD" -c ssk --tail=30 >"$cur" 2>/dev/null || true
  kubectl -n "$NS" logs "$SSK_POD" -c ssk --previous --tail=30 >"$prev" 2>/dev/null || true
  if grep -q . "$cur"; then
    info "last 30 log lines of $SSK_POD:"
    indent <"$cur"
    seen="log above"
  elif grep -q . "$prev"; then
    info "last 30 log lines of the previous container of $SSK_POD:"
    indent <"$prev"
    seen="log above"
  fi
  # Why the container does not run (CrashLoopBackOff, ImagePullBackOff,
  # OOMKilled, ...), read before a rollback replaces the pod.
  why="$(kubectl -n "$NS" get pod "$SSK_POD" --request-timeout=10s \
    -o jsonpath='{.status.containerStatuses[?(@.name=="ssk")].state.waiting.reason} {.status.containerStatuses[?(@.name=="ssk")].lastState.terminated.reason}' \
    2>/dev/null || true)"
  why="$(printf '%s' "$why" | tr -s ' ' | sed 's/^ //; s/ $//')"
  # A main build without an in-place migration refuses a database that
  # an older build created; an older build (edge after an upstream
  # revert) refuses one that a newer build created.
  if grep -qh 'records schema version' "$cur" "$prev"; then
    schema=1
  fi
  # The build that served before this start runs again, and start stops
  # here with both builds named: for a refused database, and for a new
  # build that does not start at all (an unreleased main build can crash,
  # hang or not fit in its memory limit). While Postgres does not answer,
  # no build can start: the previous build then only goes back into the
  # template (no wait), where the next start finds it (prev_build_capture),
  # as after a way back that fails in its rollout wait. A way back whose
  # render or apply fails leaves the new build in the template, as a Ctrl-C
  # in the rollout wait does; the messages name the build it holds.
  if [ -n "$PREV_IMAGE" ]; then
    if ! { pg_running && pg_wait_ready; }; then
      if broker_rollback "did not become Ready${why:+ ($why)} while Postgres does not answer" nowait; then
        die "sts/$SSK_STS not ready after 180 s${why:+ ($why)} -- $seen; container $PG_CONTAINER does not answer. docker start $PG_CONTAINER, then re-run ./start.sh: the StatefulSet holds the previous build ${PREV_REV:0:12} again, and the start tries the latest main build ${new_rev:0:12} again."
      fi
      die "sts/$SSK_STS not ready after 180 s${why:+ ($why)} -- $seen; container $PG_CONTAINER does not answer, and the StatefulSet holds build $(template_build) (the way back did not work, see above). docker start $PG_CONTAINER, then re-run ./start.sh."
    elif [ "$schema" = 1 ]; then
      if broker_rollback "refuses database $PG_DB"; then
        die "the latest main build cannot open the existing database $PG_DB: build ${new_rev:0:12} needs a fresh database (no in-place migration). $SSK_POD runs the previous build ${PREV_REV:0:12} again, with the data. ./stop.sh && ./start.sh moves to the new build and deletes the data; until then every start tries the new build again and stops here."
      fi
    elif broker_rollback "did not become Ready${why:+ ($why)}"; then
      die "the latest main build ${new_rev:0:12} did not become Ready within 180 s${why:+ ($why)}; $seen. $SSK_POD runs the previous build ${PREV_REV:0:12} again, with the data. Every start tries the latest main build again and stops here until a newer edge build starts."
    fi
  fi
  if [ "$schema" = 1 ]; then
    [ -z "$PREV_IMAGE" ] ||
      die "the latest main build cannot open the existing database $PG_DB, and the way back to the previous build ${PREV_REV:0:12} did not work (see above); the StatefulSet holds build $(template_build). Re-run ./start.sh first: it brings the previous build back with the data while the StatefulSet holds it. ./stop.sh && ./start.sh moves to the new build and deletes the data."
    die "the latest main build cannot open the existing database $PG_DB: run ./stop.sh && ./start.sh (this deletes the data)."
  fi
  die "sts/$SSK_STS not ready after 180 s${why:+ ($why)} -- $seen; ssk-0 also needs Postgres (container $PG_CONTAINER, database $PG_DB). Log: kubectl -n $NS logs $SSK_POD -c ssk"
}

step_broker() {
  prev_build_capture
  # The projected /schema volume needs ConfigMap ssk-schemas (that source
  # is not optional); a changed schema rolls the pod (schemas-sha).
  cm_from_files ssk-schemas app.kubernetes.io/component=broker "$SSK_DIR"/k8s/schemas/*.json
  kapply "$R/40-ssk.yaml"
  # A crash-looping pod (Postgres was down) and a not-Ready pod of a
  # superseded template would both hold the rollout up.
  kick_crashloop app.kubernetes.io/name=ssk "sts/$SSK_STS"
  kick_stale_pod "$SSK_STS" "$SSK_POD"
  if ! kubectl -n "$NS" rollout status "sts/$SSK_STS" --timeout=180s >"$WORK/rollout-ssk.out" 2>&1; then
    indent <"$WORK/rollout-ssk.out"
    broker_not_ready
  fi
  indent <"$WORK/rollout-ssk.out"
}

# --- 8. Topics ----------------------------------------------------------------------------------
step_topics() {
  local t
  for t in $SSK_TOPICS_RAW; do
    ensure_topic "$t" raw
  done
  ensure_topic "$SSK_TOPIC_LAKE" lake
}

# --- 9. Tools and UI ----------------------------------------------------------------------------
step_tools() {
  kapply "$R/50-kafka-ui.yaml" "$R/51-kcat.yaml" "$R/60-lake-maint.yaml"
  # Picked up by the Grafana dashboard sidecar (label only, no folder).
  cm_from_files dashboard-ssk "app.kubernetes.io/component=observability,grafana_dashboard=1" \
    "$SSK_DIR/k8s/dashboards/ssk.json"
  wait_rollout deploy/kafka-ui 240 || true
  wait_rollout deploy/kcat 120 || true
  if kubectl -n "$NS" wait --for=condition=Ready certificate/kafka-ui certificate/lake-console \
    --timeout=120s >/dev/null 2>&1; then
    info "certificates kafka-ui, lake-console: Ready"
  else
    warn "certificates kafka-ui / lake-console not Ready after 120 s (kubectl -n $NS describe certificate)."
  fi
}

# --- 10. Solace -----------------------------------------------------------------------------------
# Terraform would take over an existing VPN ssk, and ./stop.sh deletes
# it: only a VPN that the local state holds is accepted (the preflight
# checks the same; this is the last check before the apply).
vpn_owner_check() {
  semp GET "/SEMP/v2/config/msgVpns/$(urlenc "$VPN")?select=msgVpnName"
  semp_ok_or_die
  if semp_missing; then
    info "VPN $VPN not on solace-2 yet -- Terraform creates it"
    return 0
  fi
  [ "$SEMP_CODE" = 200 ] || die "SEMP GET of VPN $VPN answered HTTP $SEMP_CODE: $(semp_err)"
  tf_state_has solacebroker_msg_vpn.ssk ||
    die "VPN $VPN exists on solace-2, but the local Terraform state does not hold it -- run ./stop.sh first; it deletes VPN $VPN."
}

# The four bridge objects as "label|monitor path", one per line.
bridge_objects() {
  local v s r
  v="/SEMP/v2/monitor/msgVpns/$(urlenc "$VPN")"
  s="$v/kafkaSenders/$(urlenc "$SENDER")"
  r="$v/kafkaReceivers/$(urlenc "$RECEIVER")"
  printf '%s\n' \
    "Kafka sender $SENDER|$s" \
    "queue binding $SENDER_QUEUE of $SENDER|$s/queueBindings/$(urlenc "$SENDER_QUEUE")" \
    "Kafka receiver $RECEIVER|$r" \
    "topic binding $RECEIVER_TOPIC of $RECEIVER|$r/topicBindings/$(urlenc "$RECEIVER_TOPIC")"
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
      info "Kafka sender $SENDER, receiver $RECEIVER and their bindings: up"
      return 0
    fi
    [ "$i" = 30 ] || sleep 2
  done
  printf '%s\n' "$down" >"$WORK/bridge-down.txt"
  while IFS='|' read -r label path <&3; do
    semp GET "$path?select=up,failureReason"
    if semp_missing; then
      why="missing on solace-2"
    else
      why="$(printf '%s' "$SEMP_BODY" | jq -r '.data.failureReason // empty' 2>/dev/null || true)"
    fi
    info "$label: not up -- ${why:-no failure reason (HTTP $SEMP_CODE)}"
  done 3<"$WORK/bridge-down.txt"
  die "the Kafka bridge of VPN $VPN is not up after 60 s (reasons above). Sender $SENDER connects to $SSK_BOOTSTRAP: check pod $SSK_POD (kubectl -n $NS get pod $SSK_POD), then re-run ./start.sh."
}

step_solace() {
  semp_creds
  vpn_owner_check
  tf_init
  if ! tf apply -auto-approve -input=false -no-color >"$WORK/tf-apply.log" 2>&1; then
    tail -30 "$WORK/tf-apply.log" | indent
    die "terraform apply failed (see above); re-run ./start.sh."
  fi
  grep -E '^(Apply complete|No changes)|: (Creation|Modifications|Destruction) complete' \
    "$WORK/tf-apply.log" | indent || true
  tf_state_has solacebroker_msg_vpn.ssk || die "terraform apply left no VPN $VPN in the state."
  wait_bridge
}

# --- 11. Smoke test --------------------------------------------------------------------------------
step_smoke() {
  "$SSK_DIR/scripts/smoke.sh" ||
    die "smoke test failed -- see its diagnostics above; after a fix, re-run ./start.sh (or ./scripts/smoke.sh alone)."
}

# --- 12. lake-maint run -----------------------------------------------------------------------------
# lake-maint is a CronJob: it has a pod only while a run lasts (seconds,
# at every LAKE_MAINT_SCHEDULE, UTC), and a new CronJob first runs at the
# next scheduled time. One run now, after the smoke test wrote the lake
# table, shows that the maintenance works. The Job is replaced on every
# start (a second create would hit AlreadyExists); it inherits labels and
# TTL from the CronJob and goes with the namespace. The old one goes
# first with its pod (foreground), so two runs never overlap here. A
# failure is a WARNING: the deployment works, the next scheduled run
# retries.
step_lake_maint() {
  local tables
  kubectl -n "$NS" delete job "$LAKE_MAINT_JOB" --ignore-not-found --cascade=foreground \
    --wait=true --timeout=60s >/dev/null 2>&1 || true
  if ! kubectl -n "$NS" create job "$LAKE_MAINT_JOB" --from=cronjob/lake-maint \
    --field-manager="$FIELD_MANAGER" >"$WORK/lake-maint.out" 2>&1; then
    indent <"$WORK/lake-maint.out"
    warn "could not create Job $LAKE_MAINT_JOB from CronJob lake-maint (see above); its first run is the next scheduled one."
    return 0
  fi
  if wait_job "$LAKE_MAINT_JOB" 300; then
    kubectl -n "$NS" logs "job/$LAKE_MAINT_JOB" --tail=20 >"$WORK/lake-maint.log" 2>/dev/null || true
    # The last line of a run: {"event":"done","status":...,"tables":{"ok":1}}
    tables="$(jq -rR 'fromjson? | objects | select(.event == "done") | (.tables // {}) | to_entries
      | map("\(.value) \(.key)") | join(", ")' "$WORK/lake-maint.log" 2>/dev/null | tail -1 || true)"
    LAKE_MAINT_STATE="ok${tables:+ (tables: $tables)}"
    info "Job $LAKE_MAINT_JOB: complete${tables:+ (tables: $tables)}"
  else
    kubectl -n "$NS" logs "job/$LAKE_MAINT_JOB" --tail=20 2>/dev/null | indent || true
    # wait_job does not tell a failed run from a slow one; the Job does.
    if [ "$(kubectl -n "$NS" get job "$LAKE_MAINT_JOB" --request-timeout=10s \
      -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || true)" = True ]; then
      LAKE_MAINT_STATE="failed"
      warn "lake-maint run $LAKE_MAINT_JOB failed (log above; kubectl -n $NS describe job $LAKE_MAINT_JOB); the next scheduled run retries."
    else
      LAKE_MAINT_STATE="still running after 300 s"
      warn "lake-maint run $LAKE_MAINT_JOB did not finish within 300 s; it goes on in the cluster (kubectl -n $NS logs -f job/$LAKE_MAINT_JOB)."
    fi
  fi
}

# --- 13. Registry tidy ------------------------------------------------------------------------------
# Only after a passed smoke test: every other tag of the three repos goes
# (a failure is a WARNING; the deployment stays as it is).
step_registry_tidy() {
  registry_purge "${SSK_MIRROR_REPO#"$REGISTRY/"}" "$SSK_IMAGE_TAG" || true
  registry_purge ssk/lake-maint "$LAKE_MAINT_TAG" || true
  registry_purge ssk/kcat "$KCAT_TAG" || true
}

# --- 14. Summary ---------------------------------------------------------------------------------------
row() { printf '   %-20s %s\n' "$1" "$2"; }

step_summary() {
  local d="${SSK_IMAGE#*@sha256:}"
  row "Broker" "Nisshi main build ${SSK_REVISION:0:12} (index ${d:0:12}, created $SSK_IMAGE_CREATED)"
  row "Broker image" "$SSK_MIRROR_REPO:$SSK_IMAGE_TAG (deployed by digest)"
  row "Kafka (in cluster)" "$SSK_DNS_BOOTSTRAP or $SSK_BOOTSTRAP (plaintext, no auth)"
  row "Kafbat UI" "https://kafka.solace.lab (read-only, no login)"
  row "Lake console" "https://lake.solace.lab/rustfs/console/ (login rustfsadmin / rustfsadmin)"
  row "Solace" "solace-2, VPN $VPN: Kafka sender $SENDER, Kafka receiver $RECEIVER"
  row "Grafana" "dashboard SSK"
  row "lake-maint" "CronJob, schedule $LAKE_MAINT_SCHEDULE (UTC); run at start: $LAKE_MAINT_STATE"
  row "Metrics collector" "$OTEL_CONTAINER: $COLLECTOR_STATE"
  row "/etc/hosts" "$HOSTS_STATE"
  row "Elapsed" "$(elapsed_since "$T0") s"
  if [ -n "$WARN_LIST" ]; then
    echo "SSK infrastructure deployed, smoke test passed, with warnings:"
    printf '%s' "$WARN_LIST"
  else
    echo "SSK infrastructure deployed, smoke test passed."
  fi
}

# --- Main ------------------------------------------------------------------------------------------------
no_xtrace
step "Environment";                         step_environment
step "Preflight";                           preflight
step "Images";                              step_images
step "Namespace $NS";                       step_namespace
step "Postgres: database and role $PG_DB";  step_postgres
step "RustFS and bucket lake";              step_rustfs
step "Broker $SSK_STS ($SSK_BOOTSTRAP)";    step_broker
step "Smoke topics";                        step_topics
step "Kafbat UI, kcat, lake-maint, dashboard"; step_tools
step "Solace: VPN $VPN on solace-2";        step_solace
step "Smoke test";                          step_smoke
step "lake-maint: one run now (Job $LAKE_MAINT_JOB)"; step_lake_maint
step "Registry tidy";                       step_registry_tidy
step "Summary";                             step_summary
exit 0
