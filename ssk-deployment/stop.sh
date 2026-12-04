#!/bin/bash
# shellcheck disable=SC2329 # the steps and checks run by name through isolated
set -euo pipefail

# =============================================================
# stop.sh -- remove everything start.sh created, data included:
# VPN ssk on solace-2, namespace ssk-solace-lab (broker ssk, RustFS
# with bucket lake, Kafbat UI, kcat, lake-maint, Secret ssk-pg), the
# database and role ssk in the lab Postgres, the tags of ssk/ssk,
# ssk/lake-maint and ssk/kcat in the lab registry, the local docker
# images and build records of SSK, the /etc/hosts line and the local
# Terraform files.
# =============================================================
# It deletes by fixed names only, so it also works after a partial or
# failed start and with a lost Terraform state. Every step is
# idempotent and safe to re-run. Step 1 is a hard precondition:
# without the CLIs, defaults.env or the kube context rancher-desktop
# with a reachable API, stop exits 1 before anything is changed. From
# step 2 on, a step that fails does not stop the next one, and the
# final check lists what is left, each item with its fix.
# Never: terraform destroy, kubectl --force or --grace-period=0,
# finalizer patches, any prune, docker rm -f or rmi -f, compose
# up/down, other namespaces, other VPNs, the event mesh (its brokers,
# files and OTel collector).
#
# Steps:
#   1. Environment: CLIs, kube context rancher-desktop with a reachable
#      API (pinned for the run), defaults.env (a hard precondition)
#   2. Solace: VPN ssk on solace-2 deleted through SEMP, bottom-up;
#      then the local Terraform files (only when the VPN is gone)
#   3. Kubernetes: helm uninstall rustfs, delete namespace
#      ssk-solace-lab, wait until its volumes are gone
#   4. Postgres: drop database and role ssk (container postgres)
#   5. Registry: every tag of ssk/ssk, ssk/lake-maint and ssk/kcat
#   6. Local docker: exited containers of the namespace, SSK images
#      (any version), the build records of the SSK image builds
#   7. /etc/hosts: the ssk-deployment line (sudo, needs a terminal)
#   8. Final check: what was removed, what is kept on purpose, what
#      SSK cannot remove, what is left (with its fix)
# Exit 0 when nothing is left, else 1.
#
#   ./stop.sh   # remove everything (exit 0 = nothing left, 1 = see "Left over")
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
. "$SCRIPT_DIR/scripts/lib.sh"

if [ $# -gt 0 ]; then
  case "$1" in
    -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
    *) echo "Unknown argument: $1 (stop.sh takes none)" >&2; exit 1 ;;
  esac
fi

TOTAL=8
DOCKER_UP=0
SEMP_WHY=""
SEMP_FIX=""

# --- Bookkeeping ----------------------------------------------------------------
# Steps 2-7 and the checks of step 8 run in subshells, so what they
# removed, what is left and the notes for the summary go through files in
# $WORK.
removed() { printf '%s\n' "$1" >>"$WORK/removed"; }
left() { printf '%s\t%s\n' "$1" "$2" >>"$WORK/left"; }   # left ITEM FIX
later() { printf '%s\n' "$1" >>"$WORK/notes"; }   # a note for the summary, not a leftover

# isolated LABEL FUNC -- FUNC in a subshell with errexit: a die inside it
# ends only FUNC, the run goes on, and LABEL is reported as left over.
isolated() {
  local rc
  set +e
  ( set -e; "$2" )
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    left "$1 did not finish (exit $rc)" "fix the ERROR above, then re-run ./stop.sh"
  fi
}

# --- Solace helpers ----------------------------------------------------------------
# semp_reachable -> 0 when SEMP of solace-2 answers; else SEMP_WHY and
# SEMP_FIX say why not and what to do.
semp_reachable() {
  if ! _semp_creds_read; then
    SEMP_WHY="no solace_2_url/_username/_password in the event-mesh tfvars"
    SEMP_FIX="deploy the event mesh (event-mesh-deployment), then re-run ./stop.sh"
    return 1
  fi
  semp GET /SEMP/v2/config/about
  case "$SEMP_CODE" in
    200) return 0 ;;
    000)
      SEMP_WHY="SEMP of solace-2 not reachable"
      SEMP_FIX="start the brokers: docker start solace-1 solace-2, then re-run ./stop.sh" ;;
    401 | 403)
      SEMP_WHY="SEMP of solace-2 rejected the credentials of the event-mesh tfvars (HTTP $SEMP_CODE)"
      SEMP_FIX="check solace_2_username and solace_2_password in event-mesh-deployment/terraform/terraform.tfvars, then re-run ./stop.sh" ;;
    *)
      SEMP_WHY="SEMP of solace-2 answered HTTP $SEMP_CODE"
      SEMP_FIX="docker logs solace-2, then re-run ./stop.sh" ;;
  esac
  return 1
}

# solace_gone -> 0 only when docker answers and there is no container
# solace-2 (the event mesh was removed): VPN ssk went with it.
solace_gone() {
  [ "$DOCKER_UP" = 1 ] && [ "$(obj_state container solace-2)" = missing ]
}

vpn_path() { printf '/SEMP/v2/config/msgVpns/%s\n' "$(urlenc "$VPN")"; }

names_of() {   # names_of PATH FIELD -> FIELD of every object under PATH, one per line
  semp_list "$1" "$2" | jq -r --arg f "$2" '.[$f] // empty'
}

vpn_disable() {   # vpn_disable PATH WHAT -- PATCH enabled false
  semp PATCH "$1" "$WORK/disable.json"
  semp_ok_or_die
  [ "$SEMP_CODE" = 200 ] || semp_missing ||
    warn "SEMP PATCH (disable) of $2 answered HTTP $SEMP_CODE: $(semp_err)"
}

vpn_delete() {   # vpn_delete PATH WHAT -- NOT_FOUND counts as gone
  semp_delete "$1" "$2" || return 0   # warned; the final check reports it
  [ "$SEMP_CODE" != 200 ] || removed "solace-2, VPN $VPN: $2"
}

# Bottom-up: Kafka receivers (disable, unbind, delete), Kafka senders
# (unbind, delete), queues and topic endpoints, then the VPN itself
# (disable, delete). SEMP refuses to delete a receiver with bindings.
purge_vpn() {
  local base n e b
  base="$(vpn_path)"
  names_of "$base/kafkaReceivers" kafkaReceiverName >"$WORK/receivers.txt"
  while IFS= read -r n <&3; do
    e="$base/kafkaReceivers/$(urlenc "$n")"
    vpn_disable "$e" "Kafka receiver $n"
    names_of "$e/topicBindings" topicName >"$WORK/bindings.txt"
    while IFS= read -r b <&4; do
      vpn_delete "$e/topicBindings/$(urlenc "$b")" "topic binding $b of Kafka receiver $n"
    done 4<"$WORK/bindings.txt"
    vpn_delete "$e" "Kafka receiver $n"
  done 3<"$WORK/receivers.txt"
  names_of "$base/kafkaSenders" kafkaSenderName >"$WORK/senders.txt"
  while IFS= read -r n <&3; do
    e="$base/kafkaSenders/$(urlenc "$n")"
    names_of "$e/queueBindings" queueName >"$WORK/bindings.txt"
    while IFS= read -r b <&4; do
      vpn_delete "$e/queueBindings/$(urlenc "$b")" "queue binding $b of Kafka sender $n"
    done 4<"$WORK/bindings.txt"
    vpn_delete "$e" "Kafka sender $n"
  done 3<"$WORK/senders.txt"
  names_of "$base/queues" queueName >"$WORK/queues.txt"
  while IFS= read -r n <&3; do
    vpn_delete "$base/queues/$(urlenc "$n")" "queue $n"
  done 3<"$WORK/queues.txt"
  names_of "$base/topicEndpoints" topicEndpointName >"$WORK/endpoints.txt"
  while IFS= read -r n <&3; do
    vpn_delete "$base/topicEndpoints/$(urlenc "$n")" "topic endpoint $n"
  done 3<"$WORK/endpoints.txt"
  vpn_disable "$base" "VPN $VPN"
  vpn_delete "$base" "VPN $VPN"
}

# -> " (still holds: queues 2, ...)" for the collections that the purge
# empties (a VPN GET returns no counts), or nothing.
vpn_contents() {
  local base c n out=""
  base="$(vpn_path)"
  for c in kafkaReceivers:kafkaReceiverName kafkaSenders:kafkaSenderName \
    queues:queueName topicEndpoints:topicEndpointName; do
    n="$(semp_list "$base/${c%%:*}" "${c#*:}" 2>/dev/null | grep -c . || true)"
    [ "${n:-0}" = 0 ] || out="${out:+$out, }${c%%:*} $n"
  done
  [ -z "$out" ] || printf ' (still holds: %s)' "$out"
}

remove_tf_files() {
  local f
  f="$(tf_files_present | tr '\n' ' ')"
  f="${f% }"
  tf_files_remove
  if [ -n "$f" ]; then
    info "removed the local Terraform files: $f"
    removed "Terraform files: $f"
  fi
}

# --- Kubernetes helpers ----------------------------------------------------------------
ns_phase() {   # "" when namespace NS does not exist, else its phase; non-zero on an API error
  kubectl get namespace "$NS" --ignore-not-found -o jsonpath='{.status.phase}' --request-timeout=10s
}

pvs_of_ns() {   # the PersistentVolumes whose claim is (was) in namespace NS
  kubectl get pv -o json --request-timeout=10s |
    jq -r --arg ns "$NS" '.items[] | select(.spec.claimRef.namespace == $ns) | .metadata.name'
}

delete_namespace() {   # up to 300 s, never forced
  if kubectl delete namespace "$NS" --wait=true --timeout=300s >"$WORK/ns-delete.log" 2>&1; then
    return 0
  fi
  # Already terminating (an earlier run): the API refuses the delete at once.
  if grep -q 'ensuring all content is removed' "$WORK/ns-delete.log"; then
    info "namespace $NS is already terminating -- waiting up to 300 s"
    kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1 || true
  else
    indent <"$WORK/ns-delete.log"
  fi
}

# --- Docker helpers ------------------------------------------------------------------------
# obj_state container|volume NAME -> present, missing or error. Only
# docker's own answer "No such container" or "no such volume" means
# missing; any other failure proves nothing (a dead socket, for example,
# says "no such file or directory"). obj_err prints its text.
obj_state() {
  if docker "$1" inspect "$2" >/dev/null 2>"$WORK/obj.err"; then
    echo present
  elif grep -Eqi "no such ($1|object)" "$WORK/obj.err"; then
    echo missing
  else
    echo error
  fi
}

obj_err() { tail -1 "$WORK/obj.err" 2>/dev/null | cut -c1-200 || true; }

# image_repo REF -> the repository of REF without tag and digest, as
# `docker image ls` prints it (Docker Hub names without docker.io/ and
# library/).
image_repo() {
  local r="${1%@*}"
  case "${r##*/}" in *:*) r="${r%:*}" ;; esac
  r="${r#docker.io/}"
  printf '%s\n' "${r#library/}"
}

# The local references of SSK images, "REF<tab>ID" per line (REF is
# repo:tag, repo@digest or the ID of a row without either): every image
# of registry.solace.lab/ssk/* and of the RustFS and Kafbat repositories
# of defaults.env in any tag or digest (so also one that an earlier
# defaults.env deployed). Chosen by name only: with the containerd image
# store the ID is the index digest, so another project's copy of the
# same image (docker tag, docker load, a mirror) shares it. That name
# stays, and docker removes the content only with its last name.
ssk_image_refs() {
  local repo tag dig id r r1 r2
  docker image ls --digests --no-trunc \
    --format '{{.Repository}}|{{.Tag}}|{{.Digest}}|{{.ID}}' >"$WORK/image-rows.txt"
  r1="$(image_repo "$RUSTFS_IMAGE")"
  r2="$(image_repo "$KAFBAT_IMAGE")"
  while IFS='|' read -r repo tag dig id <&3; do
    r="${repo#docker.io/}"
    r="${r#library/}"
    case "$r" in
      "$REGISTRY/ssk/"* | "$r1" | "$r2") ;;
      *) continue ;;
    esac
    if [ "$tag" != "<none>" ]; then
      printf '%s\t%s\n' "$repo:$tag" "$id"
    elif [ "$dig" != "<none>" ]; then
      printf '%s\t%s\n' "$repo@$dig" "$id"
    else
      printf '%s\t%s\n' "$id" "$id"
    fi
  done 3<"$WORK/image-rows.txt"
}

# foreign_user ID -> the name of one container outside namespace NS (any
# state) that uses image ID, empty when there is none; non-zero when
# docker cannot list the containers. Such an image belongs to that other
# user too: stop leaves it alone, and the final check notes it.
foreign_user() {
  docker ps -a --no-trunc --filter "ancestor=$1" \
    --format '{{.Label "io.kubernetes.pod.namespace"}}|{{.Names}}' >"$WORK/image-users.txt" || return 1
  awk -F'|' -v ns="$NS" '$1 != ns { print $2; exit }' "$WORK/image-users.txt"
}

ns_containers() {   # IDs of every container of namespace NS (any state)
  docker ps -aq --filter "label=io.kubernetes.pod.namespace=$NS"
}

# SSK's own build records outside the image store, from the lake-maint and
# kcat builds of build-images.sh: one BuildKit history record per build,
# named after the Dockerfile path in the git checkout
# (ssk-deployment/images/<name>; the current builder only), and one small
# file per build under the buildx refs directory whose LocalPath is the
# build context in images/. Both go one by one, never by a prune; records
# and files of other projects are never touched.
BUILD_NAME_PREFIX=ssk-deployment/images/

buildx_refs_dir() { printf '%s\n' "${BUILDX_CONFIG:-${DOCKER_CONFIG:-$HOME/.docker}/buildx}/refs"; }

# start.sh needs buildx (its preflight runs imagetools), so without it no
# SSK build ever ran.
have_buildx() { docker buildx version >/dev/null 2>&1; }

ssk_build_records() {   # -> refs of SSK's BuildKit history records; non-zero when unreadable
  local own
  docker buildx history ls --format '{{.Ref}}\t{{.Name}}' >"$WORK/history.txt" 2>"$WORK/history.err" ||
    return 1
  # A record is SSK's by its name, or by the refs file of the same ref
  # (the file name is the record ref): a build without git context is
  # named after its folder alone, but its refs file still points into
  # images/. So this must run before stop_build_records removes the files.
  own=" $(ssk_build_files | sed 's|.*/||' | tr '\n' ' ')"
  # Only a well-formed record ref (lowercase base36) goes to history rm:
  # an empty or odd field must never select a record of another project.
  awk -F'\t' -v p="$BUILD_NAME_PREFIX" -v own="$own" \
    '$1 ~ /^[a-z0-9]+$/ && (index($2, p) == 1 || index(own, " " $1 " ") > 0) { print $1 }' "$WORK/history.txt"
}

# -> the buildx refs files whose LocalPath is in images/ of this folder.
# One python3 pass over the files of every project; a file that is not
# such JSON is skipped, never touched.
ssk_build_files() {
  python3 -I - "$(buildx_refs_dir)" "$SSK_DIR/images/" <<'PY'
import glob, json, os, sys
refs, prefix = sys.argv[1], sys.argv[2]
for f in sorted(glob.glob(os.path.join(glob.escape(refs), "*", "*", "*"))):
    try:
        with open(f) as fh:
            lp = json.load(fh).get("LocalPath")
    except Exception:
        continue
    if isinstance(lp, str) and lp.startswith(prefix):
        print(f)
PY
}

# --- 2. Solace --------------------------------------------------------------------------------
stop_solace() {
  local v
  if ! semp_reachable; then
    if solace_gone; then
      info "container solace-2 does not exist (event mesh removed): VPN $VPN went with it"
      remove_tf_files
    else
      warn "VPN $VPN not checked: $SEMP_WHY -- the Terraform files stay until it is gone."
    fi
    return 0
  fi
  v="$(vpn_path)"
  semp GET "$v?select=msgVpnName"
  semp_ok_or_die
  if [ "$SEMP_CODE" = 200 ]; then
    purge_vpn
    semp GET "$v?select=msgVpnName"
    semp_ok_or_die
  fi
  if semp_missing; then
    info "VPN $VPN: not on solace-2"
    remove_tf_files
  elif [ "$SEMP_CODE" = 200 ]; then
    warn "VPN $VPN is still on solace-2 -- the Terraform files stay until it is gone."
  else
    die "SEMP GET of VPN $VPN answered HTTP $SEMP_CODE: $(semp_err)"
  fi
}

# --- 3. Kubernetes -----------------------------------------------------------------------------
stop_kubernetes() {
  local phase pvs pv rest="" i
  phase="$(ns_phase)" || die "cannot read namespace $NS (kubectl get namespace $NS)."
  pvs="$(pvs_of_ns)" || die "cannot list the PersistentVolumes (kubectl get pv)."
  if [ -z "$phase" ]; then
    info "namespace $NS not there"
  else
    if helm status rustfs -n "$NS" >/dev/null 2>&1; then
      if helm uninstall rustfs -n "$NS" --wait --timeout 5m >"$WORK/helm-uninstall.log" 2>&1; then
        info "Helm release rustfs uninstalled"
        removed "Helm release rustfs"
      else
        tail -5 "$WORK/helm-uninstall.log" | indent
        warn "helm uninstall rustfs failed -- the namespace delete removes its objects."
      fi
    fi
    info "deleting namespace $NS (up to 300 s)"
    delete_namespace
    phase="$(ns_phase)" || die "cannot read namespace $NS (kubectl get namespace $NS)."
    if [ -z "$phase" ]; then
      info "namespace $NS deleted"
      removed "namespace $NS (broker ssk, RustFS with bucket lake, Kafbat UI, kcat, lake-maint, Secret ssk-pg)"
    else
      warn "namespace $NS is still there (phase $phase); it is never forced from here."
    fi
  fi
  # The local-path provisioner deletes a volume and its host directory
  # once the claim is gone.
  for i in $(seq 1 60); do
    rest="$(pvs_of_ns)" || die "cannot list the PersistentVolumes (kubectl get pv)."
    [ -n "$rest" ] || break
    [ "$i" = 60 ] || sleep 2
  done
  for pv in $pvs; do
    grep -Fqx -- "$pv" <<<"$rest" || removed "volume $pv (with its host directory)"
  done
  if [ -n "$rest" ]; then
    warn "volume(s) of namespace $NS still there after 120 s: $(printf '%s' "$rest" | paste -s -d ' ' -)"
  elif [ -n "$pvs" ]; then
    info "volumes of namespace $NS deleted"
  fi
}

# --- 4. Postgres --------------------------------------------------------------------------------
# SSK never creates the container postgres. Its data lives in the named
# volume PG_DATA_VOLUME, which outlives the container: without the
# container, database and role ssk can still be in that volume. Only
# when both are gone can nothing of SSK remain there.
stop_postgres() {
  local st
  if [ "$DOCKER_UP" != 1 ]; then
    warn "docker not reachable -- database $PG_DB and role $PG_ROLE not checked."
    return 0
  fi
  case "$(obj_state container "$PG_CONTAINER")" in
    missing)
      case "$(obj_state volume "$PG_DATA_VOLUME")" in
        missing)
          info "container $PG_CONTAINER and its data volume $PG_DATA_VOLUME do not exist:" \
            "no database $PG_DB or role $PG_ROLE can remain" ;;
        present)
          warn "container $PG_CONTAINER does not exist, but its data volume $PG_DATA_VOLUME does --" \
            "database $PG_DB and role $PG_ROLE may remain there; the final check lists them." ;;
        *)
          warn "container $PG_CONTAINER does not exist, and docker volume inspect $PG_DATA_VOLUME failed:" \
            "$(obj_err) -- database $PG_DB and role $PG_ROLE not checked." ;;
      esac
      return 0
      ;;
    error)
      warn "docker container inspect $PG_CONTAINER failed: $(obj_err) -- database $PG_DB and role $PG_ROLE not checked."
      return 0
      ;;
  esac
  if ! pg_running; then
    docker start "$PG_CONTAINER" >/dev/null || die "docker start $PG_CONTAINER failed (docker logs $PG_CONTAINER)."
    info "container $PG_CONTAINER was stopped -- started it (docker start $PG_CONTAINER)"
  fi
  pg_wait_ready || die "Postgres in container $PG_CONTAINER not ready after 60 s (docker logs $PG_CONTAINER)."
  st="$(pg_exists)" || die "cannot query Postgres in container $PG_CONTAINER."
  if [ "$st" = "0 0" ]; then
    info "database $PG_DB and role $PG_ROLE: not there"
    return 0
  fi
  pg_drop || die "could not drop database $PG_DB and role $PG_ROLE in container $PG_CONTAINER."
  info "database $PG_DB and role $PG_ROLE dropped"
  removed "database $PG_DB and role $PG_ROLE (container $PG_CONTAINER)"
}

# --- 5. Registry ------------------------------------------------------------------------------------
ssk_repos() { printf '%s\n' "${SSK_MIRROR_REPO#"$REGISTRY/"}" ssk/lake-maint ssk/kcat; }

stop_registry() {
  local repo
  for repo in $(ssk_repos); do
    registry_purge "$repo" || true   # warned; the final check names the fix
    [ "$REG_DELETED" = 0 ] || removed "$REG_DELETED tag(s) of $REGISTRY/$repo"
  done
}

# --- 6. Local docker -----------------------------------------------------------------------------------
stop_docker() {
  local i ids id n=0 ref who err
  if [ "$DOCKER_UP" != 1 ]; then
    warn "docker not reachable -- local containers and images not checked."
    return 0
  fi
  # kubelet removes the containers of deleted pods by itself, after a while.
  for i in $(seq 1 90); do
    ids="$(ns_containers)"
    [ -n "$ids" ] || break
    [ "$i" = 90 ] || sleep 2
  done
  # -v also removes the container's anonymous volumes, as kubelet does:
  # the RustFS image declares VOLUME /data, which the Job rustfs-buckets
  # does not mount. Named volumes and the bind mounts of the pod stay.
  ids="$(docker ps -aq --filter "label=io.kubernetes.pod.namespace=$NS" --filter status=exited)"
  for id in $ids; do
    if docker rm -v "$id" >/dev/null 2>"$WORK/docker-rm.err"; then
      n=$((n + 1))
    else
      warn "docker rm -v $id failed: $(tail -1 "$WORK/docker-rm.err")"
    fi
  done
  if [ "$n" -gt 0 ]; then
    info "removed $n exited container(s) of namespace $NS"
    removed "$n exited container(s) of namespace $NS"
  fi
  ssk_image_refs >"$WORK/image-refs.txt"
  if ! grep -q . "$WORK/image-refs.txt"; then
    info "no SSK image in the local docker store"
    return 0
  fi
  while IFS=$'\t' read -r ref id <&3; do
    # docker image rm (never -f) refuses only the last reference of an
    # image in use and would still untag the others: an image that a
    # container of another user runs is not touched at all.
    who="$(foreign_user "$id")" || who=""
    if [ -n "$who" ]; then
      info "kept image $ref: container $who (not SSK) uses it"
      continue
    fi
    if docker image rm "$ref" >/dev/null 2>"$WORK/rmi.err"; then
      info "removed image $ref"
      removed "local image $ref"
    elif ! grep -qi 'no such image' "$WORK/rmi.err"; then   # else gone with an earlier one
      err="$(tail -1 "$WORK/rmi.err" | cut -c1-200)"
      printf '%s\t%s\n' "$ref" "$err" >>"$WORK/refused"
      warn "docker image rm $ref refused: $err"
    fi
  done 3<"$WORK/image-refs.txt"
}

stop_build_records() {
  local r f n=0 found checked=0
  : >"$WORK/build-rm-failed"
  if [ "$DOCKER_UP" != 1 ]; then
    warn "docker not reachable -- BuildKit build records of SSK not checked."
  elif ! have_buildx; then
    info "docker buildx not installed: no BuildKit build record of SSK"
    checked=1
  elif ! ssk_build_records >"$WORK/build-records.txt"; then
    warn "docker buildx history ls failed: $(tail -1 "$WORK/history.err" | cut -c1-200) --" \
      "BuildKit build records of SSK not checked."
  else
    checked=1
    found="$(grep -c . "$WORK/build-records.txt" || true)"
    while IFS= read -r r <&3; do
      if docker buildx history rm "$r" >/dev/null 2>"$WORK/history-rm.err"; then
        n=$((n + 1))
      elif ! grep -qi 'not found' "$WORK/history-rm.err"; then   # else gone already
        printf '%s\n' "$r" >>"$WORK/build-rm-failed"
        warn "docker buildx history rm $r failed: $(tail -1 "$WORK/history-rm.err" | cut -c1-200)"
      fi
    done 3<"$WORK/build-records.txt"
    if [ "$found" = 0 ]; then
      info "no BuildKit build record of SSK"
    elif [ "$n" -gt 0 ]; then
      info "removed $n BuildKit build record(s) of the SSK image builds"
      removed "$n BuildKit build record(s) of the SSK image builds (docker buildx history)"
    fi
  fi
  # The refs files are bookkeeping of the buildx client (no daemon
  # needed), but a record built without git context is recognized as
  # SSK's only by its refs file: a file goes only once its record is gone.
  if [ "$checked" != 1 ]; then
    [ -z "$(ssk_build_files)" ] ||
      info "buildx refs files of the SSK image builds kept until their build records are checked"
    return 0
  fi
  ssk_build_files >"$WORK/build-files.txt"
  n=0
  while IFS= read -r f <&3; do
    if grep -Fqx -- "${f##*/}" "$WORK/build-rm-failed"; then
      continue
    fi
    if rm -f -- "$f"; then
      n=$((n + 1))
    else
      warn "could not remove the buildx refs file $f"
    fi
  done 3<"$WORK/build-files.txt"
  if [ "$n" -gt 0 ]; then
    info "removed $n buildx refs file(s) of the SSK image builds"
    removed "$n buildx refs file(s) of the SSK image builds ($(buildx_refs_dir))"
  fi
}

# --- 7. /etc/hosts ----------------------------------------------------------------------------------------
stop_hosts() {
  if ! hosts_marker_present; then
    info "no '$HOSTS_MARKER' line in /etc/hosts"
    return 0
  fi
  if hosts_remove; then
    info "/etc/hosts line removed"
    removed "/etc/hosts line: $SSK_HOSTS_LINE"
  else
    warn "/etc/hosts line not removed (no terminal for sudo, or sudo refused)."
  fi
}

# --- 8. Final check ----------------------------------------------------------------------------------------------
check_solace() {
  local f kept
  f="$(tf_files_present | tr '\n' ' ')"
  f="${f% }"
  kept="${f:+; Terraform files kept: $f}"
  if ! semp_reachable; then
    if solace_gone; then
      [ -z "$f" ] || left "Terraform files: $f" "re-run ./stop.sh"
    else
      left "VPN $VPN on solace-2 (not checked: $SEMP_WHY)$kept" "$SEMP_FIX"
    fi
    return 0
  fi
  semp GET "$(vpn_path)?select=msgVpnName"
  if semp_missing; then
    [ -z "$f" ] || left "Terraform files: $f" "re-run ./stop.sh"
  elif [ "$SEMP_CODE" = 200 ]; then
    left "VPN $VPN on solace-2$(vpn_contents)$kept" \
      "re-run ./stop.sh; if it stays, read the WARNING lines of step 2 (SEMP errors)"
  else
    left "VPN $VPN on solace-2 (not checked: HTTP $SEMP_CODE $(semp_err))$kept" \
      "docker logs solace-2, then re-run ./stop.sh"
  fi
}

check_kubernetes() {
  local phase pv pvs
  phase="$(ns_phase)" || {
    left "namespace $NS (not checked: Kubernetes API error)" "kubectl get namespace $NS, then re-run ./stop.sh"
    return 0
  }
  [ -z "$phase" ] ||
    left "namespace $NS (phase $phase)" \
      "kubectl get namespace $NS -o jsonpath='{.status.conditions}' (what blocks it; never force), then re-run ./stop.sh"
  # Not `for pv in $(pvs_of_ns)`: bash ignores a failed substitution there.
  pvs="$(pvs_of_ns)" || {
    left "volumes of namespace $NS (not checked: kubectl get pv failed)" "kubectl get pv, then re-run ./stop.sh"
    return 0
  }
  for pv in $pvs; do
    left "volume $pv (claim in namespace $NS)" \
      "kubectl describe pv $pv; the local-path provisioner deletes it (kubectl -n kube-system logs deploy/local-path-provisioner), then re-run ./stop.sh"
  done
}

# Same decisions as step 4: a missing container whose data volume is gone
# too is a note, everything that cannot be checked is left over.
check_postgres() {
  local st
  if [ "$DOCKER_UP" != 1 ]; then
    left "database $PG_DB and role $PG_ROLE (not checked: docker not reachable)" "start Rancher Desktop, then re-run ./stop.sh"
    return 0
  fi
  case "$(obj_state container "$PG_CONTAINER")" in
    missing)
      case "$(obj_state volume "$PG_DATA_VOLUME")" in
        missing)
          later "container $PG_CONTAINER and its data volume $PG_DATA_VOLUME do not exist: no database $PG_DB or role $PG_ROLE can remain" ;;
        present)
          left "database $PG_DB and role $PG_ROLE (not checked: container $PG_CONTAINER does not exist; they may remain in the volume $PG_DATA_VOLUME)" \
            "start the lab Postgres (compose project postgres), then re-run ./stop.sh" ;;
        *)
          left "database $PG_DB and role $PG_ROLE (not checked: container $PG_CONTAINER does not exist, docker volume inspect $PG_DATA_VOLUME failed)" \
            "docker volume inspect $PG_DATA_VOLUME, then re-run ./stop.sh" ;;
      esac
      return 0
      ;;
    error)
      left "database $PG_DB and role $PG_ROLE (not checked: docker container inspect $PG_CONTAINER failed)" \
        "docker container inspect $PG_CONTAINER, then re-run ./stop.sh"
      return 0
      ;;
  esac
  if ! pg_running; then
    left "database $PG_DB and role $PG_ROLE (not checked: container $PG_CONTAINER not running)" \
      "docker start $PG_CONTAINER, then re-run ./stop.sh"
    return 0
  fi
  st="$(pg_exists 2>/dev/null)" || st="?"
  case "$st" in
    "0 0") ;;
    "?") left "database $PG_DB and role $PG_ROLE (not checked: query failed)" "docker logs $PG_CONTAINER, then re-run ./stop.sh" ;;
    *) left "database $PG_DB and/or role $PG_ROLE in container $PG_CONTAINER" "re-run ./stop.sh" ;;
  esac
}

check_registry() {
  local repo n fix
  if ! _reg_login; then
    left "tags of $REGISTRY/ssk/* (not checked: no docker login for $REGISTRY)" \
      "docker login $REGISTRY, then re-run ./stop.sh"
    return 0
  fi
  for repo in $(ssk_repos); do
    if ! _reg_tags "$repo"; then
      case "$REG_CODE" in
        401 | 403) fix="docker login $REGISTRY, then re-run ./stop.sh" ;;
        000) fix="no complete answer from the registry (curl -sS https://$REGISTRY/v2/ shows whether it answers), then re-run ./stop.sh" ;;
        200) fix="the answer of the registry was not readable: re-run ./stop.sh" ;;
        *) fix="the registry answered HTTP $REG_CODE: check it (solace-lab-infrastructure), then re-run ./stop.sh" ;;
      esac
      left "tags of $REGISTRY/$repo (not checked: HTTP $REG_CODE)" "$fix"
    elif [ -n "$REG_TAGS" ]; then
      n="$(printf '%s\n' "$REG_TAGS" | grep -c .)"
      left "$n tag(s) of $REGISTRY/$repo" "docker login $REGISTRY if a WARNING asked for it, then re-run ./stop.sh"
    fi
  done
}

check_docker() {
  local n ref id why who ids
  if [ "$DOCKER_UP" != 1 ]; then
    left "local containers, images and build records of SSK (not checked: docker not reachable)" \
      "start Rancher Desktop, then re-run ./stop.sh"
    return 0
  fi
  if ids="$(ns_containers)"; then
    n="$(printf '%s\n' "$ids" | grep -c . || true)"
    [ "$n" = 0 ] ||
      left "$n container(s) of namespace $NS" \
        "docker ps -a --filter label=io.kubernetes.pod.namespace=$NS; re-run ./stop.sh once they have exited"
  else
    left "containers of namespace $NS (not checked: docker ps failed)" \
      "docker ps -a --filter label=io.kubernetes.pod.namespace=$NS, then re-run ./stop.sh"
  fi
  ssk_image_refs >"$WORK/image-refs-left.txt"
  while IFS=$'\t' read -r ref id <&3; do
    who="$(foreign_user "$id")" || who=""
    if [ -n "$who" ]; then
      later "local image $ref stays: container $who (not SSK) uses it"
      continue
    fi
    why="$(awk -F'\t' -v r="$ref" '$1 == r {w = $2} END {print w}' "$WORK/refused" 2>/dev/null || true)"
    left "local image $ref${why:+ ($why)}" "docker image rm $ref"
  done 3<"$WORK/image-refs-left.txt"
}

check_build_records() {
  local n refs
  ssk_build_files >"$WORK/build-files-left.txt"
  n="$(grep -c . "$WORK/build-files-left.txt" || true)"
  if [ "$n" != 0 ] && [ "$DOCKER_UP" != 1 ]; then
    # stop_build_records keeps them until their records can be checked
    left "$n buildx refs file(s) of the SSK image builds in $(buildx_refs_dir) (kept until their build records are checked)" \
      "start Rancher Desktop, then re-run ./stop.sh"
  elif [ "$n" != 0 ]; then
    left "$n buildx refs file(s) of the SSK image builds in $(buildx_refs_dir)" "re-run ./stop.sh"
  fi
  # Without docker, check_docker lists the docker store as not checked.
  if [ "$DOCKER_UP" != 1 ] || ! have_buildx; then
    return 0
  fi
  if ! ssk_build_records >"$WORK/build-records-left.txt"; then
    left "BuildKit build records of SSK (not checked: docker buildx history ls failed)" \
      "docker buildx history ls, then re-run ./stop.sh"
    return 0
  fi
  refs="$(tr '\n' ' ' <"$WORK/build-records-left.txt")"
  refs="${refs% }"
  [ -z "$refs" ] ||
    left "BuildKit build record(s) of SSK: $refs" "docker buildx history rm $refs, then re-run ./stop.sh"
}

check_hosts() {
  hosts_marker_present || return 0
  left "/etc/hosts line: $SSK_HOSTS_LINE" "$HOSTS_REMOVE_CMD"
}

# Called as a plain statement (never in `if`): bash would ignore errexit
# inside the isolated checks then.
final_check() {
  local item fix
  isolated "the check of VPN $VPN" check_solace
  isolated "the check of namespace $NS" check_kubernetes
  isolated "the check of database $PG_DB" check_postgres
  isolated "the check of the registry" check_registry
  isolated "the check of the local docker store" check_docker
  isolated "the check of the build records" check_build_records
  isolated "the check of /etc/hosts" check_hosts
  echo "Removed:"
  if [ -s "$WORK/removed" ]; then
    sed 's/^/   - /' "$WORK/removed"
  elif [ -s "$WORK/left" ] || grep -q '^local image ' "$WORK/notes" 2>/dev/null; then
    # an SSK image that another container uses stays (a note, not left over)
    info "- nothing"
  else
    info "- nothing (nothing of SSK was there)"
  fi
  echo "Kept on purpose (shared with the rest of the lab):"
  info "- the docker build cache, with the layers of the lake-maint and kcat builds and the"
  info "  python and alpine base layers (docker buildx du shows them): SSK never prunes"
  info "- the shared images busybox (also used by namespace sam-solace-lab-shared), python,"
  info "  alpine, the otel collector and rancher/*"
  info "- the event mesh and the lab Postgres container"
  echo "Not removable by SSK:"
  info "- registry blobs of ssk/*: they stay until the registry owner runs a plain garbage collect"
  info "- the repository names ssk/ssk, ssk/lake-maint and ssk/kcat: they stay in the registry"
  info "  catalog (/v2/_catalog) for good; the registry cannot delete a repository, not even in"
  info "  a garbage collect"
  info "- untagged manifests of a broker copy or image push that was cut off, or of a tag that"
  info "  was pushed again with another build: no tag leads to them, so stop cannot see them,"
  info "  and a plain garbage collect keeps them and their blobs"
  info "- Prometheus series and Loki logs of SSK: they go with their retention"
  if [ -s "$WORK/notes" ]; then
    echo "Notes:"
    sed 's/^/   - /' "$WORK/notes"
  fi
  if [ ! -s "$WORK/left" ]; then
    echo "Nothing left: SSK is removed."
    return 0
  fi
  echo "Left over:"
  while IFS=$'\t' read -r item fix; do
    echo "   - $item"
    echo "     fix: $fix"
  done <"$WORK/left"
  echo "SSK is not fully removed: fix the items above, then re-run ./stop.sh."
}

# --- Main ---------------------------------------------------------------------------------------------------------
no_xtrace
step "Environment"
work_init
lock_acquire
need_cmd docker kubectl helm jq curl python3
require_lab_context
load_defaults
: >"$WORK/removed"
: >"$WORK/left"
: >"$WORK/notes"
: >"$WORK/refused"
printf '{"enabled":false}\n' >"$WORK/disable.json"
if docker info >/dev/null 2>&1; then
  DOCKER_UP=1
else
  warn "docker daemon not reachable via ${DOCKER_HOST:-the default socket} (is Rancher Desktop running?)."
fi
info "context $KCTX, namespace $NS"

step "Solace: VPN $VPN on solace-2";            isolated "step 2 (Solace)" stop_solace
step "Kubernetes: namespace $NS";               isolated "step 3 (Kubernetes)" stop_kubernetes
step "Postgres: database and role $PG_DB";      isolated "step 4 (Postgres)" stop_postgres
step "Registry: $REGISTRY/ssk/*";               isolated "step 5 (registry)" stop_registry
step "Local docker: containers, images, build records"
isolated "step 6 (local docker)" stop_docker
isolated "step 6 (build records)" stop_build_records
step "/etc/hosts";                              isolated "step 7 (/etc/hosts)" stop_hosts
step "Final check"
final_check
if [ -s "$WORK/left" ]; then
  exit 1
fi
exit 0
