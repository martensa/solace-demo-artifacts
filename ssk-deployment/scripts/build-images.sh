#!/bin/bash
set -euo pipefail

# =============================================================
# build-images.sh -- build the own images lake-maint and kcat, push
# them to registry.solace.lab/ssk/ and write their references
# (repo:tag@digest) to OUTFILE.
# =============================================================
# Tag = <version>-<srchash>; srchash = the first 12 hex of a sha256
# over the sorted files of images/<name>/ plus the build arguments, so
# a changed base image reference also gives a new tag. An image with
# that tag is reused, from the local store or else from the lab
# registry (no rebuild, which needs PyPI and the Alpine mirror); only a
# missing one is built. Push on every run (cheap; keeps the registry
# copy dependable when kubelet image GC drops the node copy). Base
# images are referenced by digest: docker build uses the local copy and
# fetches a missing one from Docker Hub.
# Pull and build name the platform of the cluster node (linux/<arch>,
# when the API answers), so DOCKER_DEFAULT_PLATFORM cannot make an image
# of another architecture. A local image of another architecture that
# is reused gives a WARNING; run by start.sh (SSK_WARN_FILE), it also
# reaches the start summary.
# OUTFILE gets two lines (not secret):
#   LAKE_MAINT_IMAGE=registry.solace.lab/ssk/lake-maint:<tag>@sha256:...
#   KCAT_IMAGE=registry.solace.lab/ssk/kcat:<tag>@sha256:...
# start.sh passes a file in its temp dir and sources it.
#
#   ./scripts/build-images.sh OUTFILE   # build if needed, push, write OUTFILE
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

case "${1:-}" in
  -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
  "" | -*) echo "Usage: ./scripts/build-images.sh OUTFILE" >&2; exit 1 ;;
esac
OUTFILE="$1"
[ $# = 1 ] || { echo "Usage: ./scripts/build-images.sh OUTFILE" >&2; exit 1; }

no_xtrace
need_cmd docker python3
load_defaults
work_init
docker_ok
# The images must run on the cluster node (arm64 on Rancher Desktop
# here); unknown when the API cannot be asked, then not checked.
NODE_ARCH="$(node_arch 2>/dev/null || true)"

srchash() {   # srchash DIR BUILDARG... -> 12 hex
  python3 -I - "$@" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
h = hashlib.sha256()
files = []
for d, dirs, names in os.walk(root):
    dirs[:] = sorted(x for x in dirs if x != "__pycache__")
    for n in names:
        if n == ".DS_Store" or n.endswith(".pyc"):
            continue
        files.append(os.path.relpath(os.path.join(d, n), root))
for rel in sorted(files):
    h.update(rel.encode() + b"\0")
    with open(os.path.join(root, rel), "rb") as fh:
        h.update(fh.read())
    h.update(b"\0")
for arg in sys.argv[2:]:
    h.update(b"arg\0" + arg.encode() + b"\0")
print(h.hexdigest()[:12])
PY
}

build_push() {   # build_push NAME VERSION BUILDARG=VALUE... -> REF (repo:tag@digest)
  local name="$1" ver="$2" dir repo tag hash arch log digest a
  local bargs=() plat=()
  shift 2
  dir="$SSK_DIR/images/$name"
  [ -f "$dir/Dockerfile" ] || die "images/$name/Dockerfile missing."
  repo="$REGISTRY/ssk/$name"
  hash="$(srchash "$dir" "$@")"
  tag="$ver-$hash"
  log="$WORK/build-$name.log"
  [ -z "$NODE_ARCH" ] || plat=(--platform "linux/$NODE_ARCH")
  if docker image inspect "$repo:$tag" >/dev/null 2>&1; then
    info "$name: $repo:$tag present locally"
  elif docker pull ${plat[@]+"${plat[@]}"} "$repo:$tag" >"$log" 2>&1; then
    info "$name: $repo:$tag pulled from $REGISTRY"
  else
    info "$name: building $repo:$tag"
    for a in "$@"; do bargs+=(--build-arg "$a"); done
    if ! docker build ${plat[@]+"${plat[@]}"} ${bargs[@]+"${bargs[@]}"} -t "$repo:$tag" "$dir" >"$log" 2>&1; then
      tail -30 "$log" | indent
      die "docker build of $name failed (log above)."
    fi
  fi
  arch="$(docker image inspect -f '{{.Architecture}}' "$repo:$tag" 2>/dev/null || true)"
  if [ -n "$NODE_ARCH" ] && [ "$arch" != "$NODE_ARCH" ]; then
    warn "$repo:$tag is '$arch', the cluster node is $NODE_ARCH."
  fi
  if ! docker push "$repo:$tag" >"$log" 2>&1; then
    tail -5 "$log" | indent
    die "docker push $repo:$tag failed -- run 'docker login $REGISTRY' once and re-run."
  fi
  digest="$(grep -Eo 'digest: sha256:[0-9a-f]{64}' "$log" | tail -1 | cut -d' ' -f2 || true)"
  if [ -z "$digest" ]; then
    digest="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$repo:$tag" |
      grep "^$repo@" | head -1 | cut -d@ -f2 || true)"
  fi
  printf '%s' "$digest" | grep -Eq '^sha256:[0-9a-f]{64}$' ||
    die "no registry digest for $repo:$tag after the push."
  REF="$repo:$tag@$digest"
  info "$name: pushed $repo:$tag@${digest:0:19}..."
}

build_push lake-maint "$LAKE_MAINT_VERSION" \
  "PYTHON_BASE_IMAGE=$PYTHON_BASE_IMAGE" "LAKE_MAINT_VERSION=$LAKE_MAINT_VERSION"
LAKE_MAINT_IMAGE="$REF"
build_push kcat "$KCAT_VERSION" \
  "ALPINE_BASE_IMAGE=$ALPINE_BASE_IMAGE" "KCAT_VERSION=$KCAT_VERSION"
KCAT_IMAGE="$REF"

{
  echo "LAKE_MAINT_IMAGE=$LAKE_MAINT_IMAGE"
  echo "KCAT_IMAGE=$KCAT_IMAGE"
} >"$OUTFILE"
