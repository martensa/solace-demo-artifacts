#!/bin/bash
set -euo pipefail

# =============================================================
# pin-images.sh -- the Nisshi image (owner decision D7 as amended
# 2026-12-02): a digest-pinned build, copied to the lab registry and
# guarded by revision, release floor and PostgreSQL schema. A main
# build still reports 0.8.2: a build is its ghcr index digest plus the
# index annotation org.opencontainers.image.revision.
# =============================================================
# Inputs (defaults.env; .env may override): NISSHI_CHANNEL,
# NISSHI_PIN_DIGEST, NISSHI_PIN_REVISION, NISSHI_RELEASE_FLOOR,
# NISSHI_IMAGE_REPO, NISSHI_MIRROR_REPO, NISSHI_GIT_URL.
# 1. Build. edge: the pin. release: the newest vX.Y.Z tag whose
#    commit contains the floor and that has an image: digest and
#    revision of ghcr :X.Y.Z, or of the mirror copy when ghcr does not
#    serve it. A tag with an image on neither (its release run is pending
#    or was blocked) is skipped with a WARNING.
# 2. Image. The mirror tag <mirror>:edge-<revision 12> (release:
#    <mirror>:X.Y.Z) is read raw (docker buildx imagetools inspect
#    --raw; sha256 of the bytes = the digest), its revision annotation
#    must match. Same digest -> <mirror>@<digest>; another digest only
#    when its child manifests (digests, platforms) equal the verified
#    ghcr index. Tag missing -> the ghcr index is verified and copied
#    with docker buildx imagetools create (same bytes, same digest); a
#    failed copy -> WARNING, the pod pulls from ghcr. No verified
#    source -> error.
# 3. Revision guard. Deployed = pod template annotation
#    ssk.solace.lab/nisshi-revision of sts/nisshi, else NISSHI_REVISION
#    of .rendered/images.env (a plain ./stop.sh keeps it), else none.
#    Another revision must be an ancestor of the build; a deployment
#    without one (0.8.2, two-role layout) is refused.
#    --allow-nisshi-downgrade accepts both.
# 4. Floor. The build contains NISSHI_RELEASE_FLOOR; a positive result
#    is cached in .cache/nisshi-pin-verified ("<revision> <floor>").
#    Offline and not cached -> WARNING.
# 5. PostgreSQL. Revision changed and database nisshi present: its
#    nisshi_schema_version row must equal SCHEMA_VERSION of
#    nisshi-storage-sql/src/pg.rs at the build (main has no in-place
#    migration). Read-only (psql_db_ro). Offline -> WARNING.
# 6. Writes .rendered/images.env (NISSHI_CHANNEL, NISSHI_REVISION,
#    NISSHI_DIGEST, NISSHI_MIRROR_DIGEST, NISSHI_IMAGE, NISSHI_SOURCE).
#    Nothing secret.
# Git runs on a bare partial clone in .cache/nisshi.git (commits and
# trees, blobs on demand), fetched when a commit is missing.
# --check copies nothing and writes nothing outside .cache/ (the git
# clone, the floor cache) and its temporary work directory. One line
# per finding: a detail line, a WARNING: or an ERROR: (preflight maps
# them to [OK], [WARN], [FAIL]); exit 0 with a summary line last when
# start.sh would get an image and the lab registry can be read with the
# docker login (step 3 of start.sh also pushes lake-maint and kcat
# there), else 1. Two WARNINGs leave that open: no cluster access (the
# revision guard then reads .rendered/images.env only; start.sh stops
# there) and a copy that would change the digest (start.sh then needs
# the same child manifests).
# --propose-edge vets ghcr :edge against the pin and, when it proposes a
# new pin, prints the two defaults.env lines for the owner; it never
# edits defaults.env and never copies an image. A rebuild of the pinned
# revision is proposed only when the mirror tag already holds it, or
# when the pinned build is gone from ghcr and the mirror tag is missing
# (a mirror tag with another build or no image index then stops the
# run). It never answers "nothing to propose" for a pin whose digest and
# revision name different builds: it stops, as start.sh does.
#
#   ./scripts/pin-images.sh                           # resolve, copy to the mirror, write images.env
#   ./scripts/pin-images.sh --allow-nisshi-downgrade  # accept an older or revision-less deployed build
#   ./scripts/pin-images.sh --check                   # preflight; exit 0 = image resolvable, lab registry readable
#   ./scripts/pin-images.sh --propose-edge            # vet ghcr :edge, print new pin lines
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

MODE=start
ALLOW_DOWNGRADE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check | --propose-edge)
      [ "$MODE" = start ] || die "--check and --propose-edge exclude each other."
      MODE="${1#--}"
      ;;
    --allow-nisshi-downgrade) ALLOW_DOWNGRADE=1 ;;
    -h | --help) grep '^#   \./' "$0" | sed 's/^#   //'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
  shift
done
if [ "$MODE" = propose-edge ] && [ "$ALLOW_DOWNGRADE" = 1 ]; then
  die "--allow-nisshi-downgrade does not apply to --propose-edge."
fi

no_xtrace
load_env
work_init
if [ "$MODE" = propose-edge ]; then
  need_cmd docker git jq perl shasum
else
  need_cmd docker git jq kubectl perl shasum
fi
docker buildx version >/dev/null 2>&1 || die "docker buildx is missing (the docker CLI plugin)."

matches() { [[ $1 =~ $2 ]]; }   # whole-string ERE match (a newline never passes)
HEX40='^[0-9a-f]{40}$'
# validate_tunables (start.sh step 1) checks these formats; repeated here
# because the values reach git, docker and images.env.
case "$NISSHI_CHANNEL" in
  edge | release) ;;
  *) die "NISSHI_CHANNEL must be edge or release." ;;
esac
matches "$NISSHI_PIN_DIGEST" '^sha256:[0-9a-f]{64}$' || die "NISSHI_PIN_DIGEST must be sha256:<64 hex>."
matches "$NISSHI_PIN_REVISION" "$HEX40" || die "NISSHI_PIN_REVISION must be a full commit id (40 hex)."
matches "$NISSHI_RELEASE_FLOOR" "$HEX40" || die "NISSHI_RELEASE_FLOOR must be a full commit id (40 hex)."
for v in NISSHI_IMAGE_REPO NISSHI_MIRROR_REPO; do
  matches "${!v}" '^[a-z0-9][a-z0-9.-]*(:[0-9]+)?(/[a-z0-9._-]+)+$' ||
    die "$v must be a repository name without tag or digest."
done
case "$NISSHI_GIT_URL" in
  https://*) ;;
  *) die "NISSHI_GIT_URL must be an https:// URL." ;;
esac

GIT_CACHE="$SSK_DIR/.cache/nisshi.git"
VERIFIED="$SSK_DIR/.cache/nisshi-pin-verified"
REV_KEY=org.opencontainers.image.revision
POD_KEY=ssk.solace.lab/nisshi-revision
PG_RS=nisshi-storage-sql/src/pg.rs

# --- Output -------------------------------------------------------------------
# A finding is a detail line, a WARNING or an ERROR. The default mode
# stops at the first ERROR; --check prints it, counts it and goes on.
FAILS=0
f_ok() { info "$*"; }
f_warn() { warn "$*"; }
f_fail() {
  [ "$MODE" = check ] || die "$*"
  echo "ERROR: $*" >&2
  FAILS=$((FAILS + 1))
}
s12() { printf '%s' "${1:0:12}"; }                          # revision -> 12 hex
d12() { local d="${1#sha256:}"; printf '%s' "${d:0:12}"; }   # digest -> 12 hex
why() { head -1 "$1.err" 2>/dev/null | sed 's/^ERROR: //' | cut -c1-300; }
lookup_state() {   # lookup_state RC FILE DIGEST -- a raw_index result as text
  case "$1" in
    0) printf 'holds digest %s' "$(d12 "$3")" ;;
    1) printf 'is missing' ;;
    3) printf 'is not a multi-platform image index' ;;
    *) printf 'is not readable (%s)' "$(why "$2")" ;;
  esac
}

# limited SECS CMD... -- CMD's exit status, or 124 when it ran longer than
# SECS: then SIGTERM (the docker CLI ends its buildx plugin), SIGKILL 5 s
# later. A registry that accepts a connection and never answers would
# otherwise hang the start.
limited() {
  perl -e '
    my ($t, @cmd) = @ARGV;
    my $pid = fork();
    defined $pid or die "fork: $!\n";
    if ($pid == 0) { exec { $cmd[0] } @cmd or exit 127; }
    my $late = 0;
    $SIG{ALRM} = sub { $late++; kill($late > 1 ? "KILL" : "TERM", $pid); alarm 5; };
    alarm $t;
    1 while waitpid($pid, 0) == -1 && $!{EINTR};
    alarm 0;
    exit 124 if $late;
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' "$@"
}

# --- Registries ---------------------------------------------------------------
# raw_index REF FILE -> 0 = FILE holds the exact index bytes, 1 = not
# found, 2 = registry not reachable or refused (why FILE), 3 = no index
raw_index() {
  local rc=0
  limited 60 docker buildx imagetools inspect --raw "$1" >"$2" 2>"$2.err" || rc=$?
  if [ "$rc" = 124 ]; then
    echo "no answer within 60 s" >"$2.err"
    return 2
  fi
  if [ "$rc" != 0 ]; then
    if grep -q ': not found$' "$2.err"; then return 1; fi
    return 2
  fi
  if ! jq -e '(.manifests | type) == "array"' "$2" >/dev/null 2>&1; then
    echo "not a multi-platform image index" >"$2.err"
    return 3
  fi
}
file_digest() { printf 'sha256:%s' "$(shasum -a 256 <"$1" | cut -d' ' -f1)"; }
index_rev() { jq -r --arg k "$REV_KEY" '.annotations[$k] // empty' "$1" 2>/dev/null || true; }
index_children() { jq -c '[.manifests[] | {digest, platform}] | sort_by(.digest)' "$1"; }
index_arm64() {
  jq -e 'any(.manifests[]; .platform.os == "linux" and .platform.architecture == "arm64")' \
    "$1" >/dev/null 2>&1
}
# buildx --dry-run prints the bytes it would push plus one newline.
dry_digest_is() {   # dry_digest_is FILE DIGEST
  local n
  n="$(wc -c <"$1" | tr -d ' ')"
  [ "$n" -gt 1 ] || return 1
  [ "sha256:$(head -c "$((n - 1))" "$1" | shasum -a 256 | cut -d' ' -f1)" = "$2" ] ||
    [ "$(file_digest "$1")" = "$2" ]
}
# --- Git (bare partial clone in .cache) -------------------------------------
GIT_FETCH=""   # "" = not tried in this run, ok, failed
gitc() {   # --git-dir, not -C: a broken cache never resolves to the repo around it
  GIT_TERMINAL_PROMPT=0 git --git-dir="$GIT_CACHE" \
    -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=15 "$@"
}
git_ready() {   # 0 = .cache/nisshi.git usable (cloned now when missing), 1 = offline
  local tmp
  if [ -e "$GIT_CACHE" ]; then
    [ "$(gitc rev-parse --is-bare-repository 2>/dev/null || true)" = true ] ||
      die "$GIT_CACHE is not a bare git repository -- remove it and re-run."
    [ "$(gitc config --get remote.origin.url 2>/dev/null || true)" = "$NISSHI_GIT_URL" ] ||
      gitc remote set-url origin "$NISSHI_GIT_URL"
    return 0
  fi
  [ "$GIT_FETCH" != failed ] || return 1
  mkdir -p "$SSK_DIR/.cache"
  chmod 700 "$SSK_DIR/.cache"
  info "git: cloning $NISSHI_GIT_URL into .cache/nisshi.git (commits and trees only)"
  tmp="$GIT_CACHE.tmp.$$"
  rm -rf "$tmp"
  if GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=15 \
    clone --quiet --bare --filter=blob:none "$NISSHI_GIT_URL" "$tmp" >"$WORK/git.err" 2>&1; then
    if [ -e "$GIT_CACHE" ]; then rm -rf "$tmp"; else mv "$tmp" "$GIT_CACHE"; fi
    GIT_FETCH=ok
    return 0
  fi
  rm -rf "$tmp"
  GIT_FETCH=failed
  return 1
}
git_fetch() {   # every branch and tag, once per run
  case "$GIT_FETCH" in
    ok) return 0 ;;
    failed) return 1 ;;
  esac
  if gitc fetch --quiet --prune origin '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' \
    >"$WORK/git.err" 2>&1; then
    GIT_FETCH=ok
    return 0
  fi
  GIT_FETCH=failed
  return 1
}
have_commit() { gitc cat-file -e "$1^{commit}" 2>/dev/null; }
need_commits() {   # need_commits SHA... -> 0 present, 2 offline, 3 not in NISSHI_GIT_URL
  local c miss=""
  git_ready || return 2
  for c in "$@"; do have_commit "$c" || miss="$miss $c"; done
  [ -n "$miss" ] || return 0
  git_fetch || return 2
  for c in $miss; do
    have_commit "$c" || gitc fetch --quiet origin "$c" >/dev/null 2>&1 || true
    have_commit "$c" || return 3
  done
}
is_ancestor() {   # is_ancestor A B -> 0 yes, 1 no, 2 offline, 3 a commit is not in the repo
  local rc=0
  need_commits "$1" "$2" || return $?
  gitc merge-base --is-ancestor "$1" "$2" 2>/dev/null || rc=$?
  case "$rc" in
    0 | 1) return "$rc" ;;
    *) return 2 ;;
  esac
}
git_text() {   # git_text RC -> why git could not answer
  local host="${NISSHI_GIT_URL#https://}"
  case "$1" in
    3) echo "a commit is not in $NISSHI_GIT_URL" ;;
    *) echo "${host%%/*} not reachable and .cache/nisshi.git lacks the commits" ;;
  esac
}
rust_const() {   # rust_const NAME FILE -> value of "const NAME: i32 = N;"
  awk -v p="const $1: i32 = " 'index($0, p) == 1 {
    s = substr($0, length(p) + 1); sub(/;.*/, "", s)
    if (s ~ /^[0-9]+$/) { print s; exit } }' "$2"
}
# schema_constants REV -> SCHEMA_V, SCHEMA_O = SCHEMA_VERSION and
# OLDEST_COMPATIBLE_SCHEMA_VERSION of pg.rs at REV; 2 offline, 3 commit
# not in the repo, 4 constants gone. Never inside $(...): the first git
# call may clone, and its state must stay in this shell.
schema_constants() {
  local f="$WORK/pg-$1.rs"
  SCHEMA_V=""
  SCHEMA_O=""
  need_commits "$1" || return $?
  [ -n "$(gitc ls-tree "$1" -- "$PG_RS" 2>/dev/null)" ] || return 4
  gitc show "$1:$PG_RS" >"$f" 2>/dev/null || return 2   # blob fetched on demand
  SCHEMA_V="$(rust_const SCHEMA_VERSION "$f")"
  SCHEMA_O="$(rust_const OLDEST_COMPATIBLE_SCHEMA_VERSION "$f")"
  [ -n "$SCHEMA_V" ] && [ -n "$SCHEMA_O" ] || return 4
}
const_text() {   # const_text RC
  case "$1" in
    4) echo "no SCHEMA_VERSION constants in $PG_RS" ;;
    *) git_text "$1" ;;
  esac
}

# --- PostgreSQL (read-only) ---------------------------------------------------
# One row per nisshi_schema_version table of DB nisshi, in whichever
# namespace the broker created it: "nsv|<namespace>|<version>|<oldest>".
cat >"$WORK/versions.sql" <<'SQL'
SELECT format('SELECT %L || version || ''|'' || oldest_compatible_version FROM %I.nisshi_schema_version',
              'nsv|' || n.nspname || '|', n.nspname)
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relname = 'nisshi_schema_version' AND c.relkind IN ('r', 'p')
 ORDER BY n.nspname \gexec
SQL
# db_schema_read -> 0 = "<version> <oldest> <namespace>" lines in
# $WORK/versions.txt (none: no schema yet), 1 = DB nisshi absent,
# 2 = Postgres not reachable, 3 = DB nisshi not readable
db_schema_read() {
  local out
  out="$(printf "SELECT 'db:' || datname FROM pg_database WHERE datname = '%s';\n" "$PG_DB" |
    psql_db_ro postgres 2>/dev/null)" || return 2
  grep -qx "db:$PG_DB" <<<"$out" || return 1
  psql_db_ro "$PG_DB" <"$WORK/versions.sql" >"$WORK/versions.out" 2>"$WORK/versions.out.err" || return 3
  sed -n 's/^nsv|//p' "$WORK/versions.out" |
    awk -F'|' 'NF >= 3 && $(NF - 1) ~ /^[0-9]+$/ && $NF ~ /^[0-9]+$/ {
      ns = $1; for (i = 2; i <= NF - 2; i++) ns = ns "|" $i
      print $(NF - 1), $NF, ns }' >"$WORK/versions.txt"
}
# schema_misfit V O SV OV -> why a build of SCHEMA_VERSION SV (oldest
# compatible OV) must not start on a database that records V (oldest
# compatible O); empty when it may. As in the broker
# (nisshi-storage-sql/src/schema.rs), V below SV (no in-place migration)
# and O above SV are refused. Stricter than the broker, V above SV (a
# downgrade onto a newer schema) is refused as well.
schema_misfit() {
  if [ "$1" -lt "$4" ] || [ "$1" -lt "$3" ]; then
    echo "older than schema $3 of the build, which cannot upgrade it (main has no in-place migration)"
  elif [ "$1" -gt "$3" ]; then
    echo "newer than schema $3 of the build"
  elif [ "$2" -gt "$3" ]; then
    echo "whose oldest compatible schema $2 is newer than schema $3 of the build"
  fi
}

# --- 1. Build -----------------------------------------------------------------
CHANNEL="$NISSHI_CHANNEL"
REV=""
DIGEST=""
MTAG=""      # mirror tag of the build
RELEASE=""

release_tags() {   # release_tags FILE -> "X.Y.Z <commit>" newest first (no pre-releases)
  awk '{
      sha = $1; ref = $2; peeled = 0
      if (substr(ref, length(ref) - 2) == "^{}") { ref = substr(ref, 1, length(ref) - 3); peeled = 1 }
      sub(/^refs\/tags\//, "", ref)
      if (ref !~ /^v[0-9]+\.[0-9]+\.[0-9]+$/ || sha !~ /^[0-9a-f]+$/ || length(sha) != 40) next
      if (peeled || !(ref in c)) c[ref] = sha
    }
    END { for (r in c) print substr(r, 2), c[r] }' "$1" |
    sort -t. -k1,1nr -k2,2nr -k3,3nr
}

resolve_release() {   # sets RELEASE REV DIGEST MTAG; 1 when no release qualifies
  # Newest release tag that contains the floor AND has an image: a tag is
  # pushed before its release run publishes the image (a red run or a
  # Guardian block publishes nothing), so an image-less tag is skipped.
  local ver commit tagc="" rc rc2 found=0 gtext mtext mrev
  if ! GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=15 \
    ls-remote --tags "$NISSHI_GIT_URL" 'refs/tags/v*' >"$WORK/tags.txt" 2>"$WORK/tags.txt.err"; then
    f_fail "cannot list the Nisshi releases ($(why "$WORK/tags.txt")) -- NISSHI_CHANNEL=release needs $NISSHI_GIT_URL at every start"
    return 1
  fi
  release_tags "$WORK/tags.txt" >"$WORK/releases.txt"
  while read -r ver commit <&3; do
    rc=0
    is_ancestor "$NISSHI_RELEASE_FLOOR" "$commit" || rc=$?
    case "$rc" in
      0) found=1 ;;
      1) continue ;;
      *) f_fail "cannot check release $ver against NISSHI_RELEASE_FLOOR: $(git_text "$rc")"; return 1 ;;
    esac
    RELEASE="$ver"
    tagc="$commit"
    MTAG="$NISSHI_MIRROR_REPO:$RELEASE"
    rc=0
    raw_index "$NISSHI_IMAGE_REPO:$RELEASE" "$WORK/release.json" || rc=$?
    if [ "$rc" = 0 ]; then
      DIGEST="$(file_digest "$WORK/release.json")"
      REV="$(index_rev "$WORK/release.json")"
      if [ "$REV" != "$tagc" ]; then
        f_fail "$NISSHI_IMAGE_REPO:$RELEASE carries revision ${REV:-none}, but tag v$RELEASE is $tagc"
        REV=""
        return 1
      fi
      return 0
    fi
    # ghcr not readable: a mirror copy of the release still identifies it.
    rc2=0
    raw_index "$MTAG" "$WORK/mirror.json" || rc2=$?
    if [ "$rc2" = 0 ] && [ "$(index_rev "$WORK/mirror.json")" = "$tagc" ]; then
      DIGEST="$(file_digest "$WORK/mirror.json")"
      REV="$tagc"
      if [ "$rc" = 1 ]; then
        f_warn "$NISSHI_IMAGE_REPO:$RELEASE is not published (any more): its digest comes from the mirror copy $MTAG"
      else
        f_warn "$NISSHI_IMAGE_REPO:$RELEASE not readable ($(why "$WORK/release.json")): its digest comes from $MTAG"
      fi
      return 0
    fi
    if [ "$rc" = 1 ] && [ "$rc2" = 1 ]; then
      f_warn "release v$RELEASE has no image yet (its release run is pending or was blocked) -- trying the next older release"
      continue
    fi
    # Neither a usable image nor a clean "no image yet": name both reasons.
    case "$rc" in
      1) gtext="$NISSHI_IMAGE_REPO:$RELEASE is not published" ;;
      3) gtext="$NISSHI_IMAGE_REPO:$RELEASE is not a multi-platform image index" ;;
      *) gtext="cannot read $NISSHI_IMAGE_REPO:$RELEASE ($(why "$WORK/release.json"))" ;;
    esac
    case "$rc2" in
      0)
        mrev="$(index_rev "$WORK/mirror.json")"
        mtext="$MTAG carries revision ${mrev:-none}, not $(s12 "$tagc") -- remove or retag it in ${NISSHI_MIRROR_REPO%%/*}"
        ;;
      1)
        if [ "$rc" = 3 ]; then
          mtext="$MTAG is missing -- the release has no multi-platform image; keep NISSHI_CHANNEL=edge"
        else
          mtext="$MTAG is missing -- re-run when ${NISSHI_IMAGE_REPO%%/*} answers"
        fi
        ;;
      3) mtext="$MTAG is not a multi-platform image index -- remove it in ${NISSHI_MIRROR_REPO%%/*}" ;;
      *) mtext="$MTAG is not readable ($(why "$WORK/mirror.json")) -- check the network and docker login ${NISSHI_MIRROR_REPO%%/*}" ;;
    esac
    f_fail "release v$RELEASE cannot be verified: $gtext, and $mtext"
    return 1
  done 3<"$WORK/releases.txt"
  RELEASE=""
  MTAG=""
  if [ "$found" = 1 ]; then
    f_fail "no release that contains NISSHI_RELEASE_FLOOR $(s12 "$NISSHI_RELEASE_FLOOR") has an image yet; keep NISSHI_CHANNEL=edge"
  else
    f_fail "no release contains NISSHI_RELEASE_FLOOR $(s12 "$NISSHI_RELEASE_FLOOR") yet; keep NISSHI_CHANNEL=edge"
  fi
  return 1
}

# --- 2. Image -----------------------------------------------------------------
IMAGE=""
SOURCE=""
MIRROR_DIGEST=""
COPY=0       # 1 = start.sh copies the ghcr index to the mirror tag
GHCR=""      # ok | missing | down | bad (ghcr_verify)
GHCR_WHY=""

ghcr_verify() {   # read and verify the ghcr index of the build, once
  local rc=0 got rev
  [ -z "$GHCR" ] || return 0
  raw_index "$NISSHI_IMAGE_REPO@$DIGEST" "$WORK/ghcr.json" || rc=$?
  case "$rc" in
    0)
      got="$(file_digest "$WORK/ghcr.json")"
      rev="$(index_rev "$WORK/ghcr.json")"
      if [ "$got" != "$DIGEST" ]; then
        GHCR=bad
        GHCR_WHY="ghcr answered $NISSHI_IMAGE_REPO@$DIGEST with an index of digest $got"
      elif [ "$rev" != "$REV" ]; then
        GHCR=bad
        GHCR_WHY="the ghcr index $(d12 "$DIGEST") carries revision ${rev:-none}, not $REV (digest and revision of the pin do not belong together)"
      else
        GHCR=ok
      fi
      ;;
    1) GHCR=missing; GHCR_WHY="ghcr no longer serves $NISSHI_IMAGE_REPO@$DIGEST" ;;
    3) GHCR=bad; GHCR_WHY="$NISSHI_IMAGE_REPO@$DIGEST is not a multi-platform image index" ;;
    *) GHCR=down; GHCR_WHY="ghcr.io not reachable ($(why "$WORK/ghcr.json"))" ;;
  esac
}

# accept_mirror FILE NOTE -- the mirror index in FILE becomes the image
# when it is the build: same revision, and the same digest or the same
# child manifests as the verified ghcr index.
accept_mirror() {
  local md mrev
  md="$(file_digest "$1")"
  mrev="$(index_rev "$1")"
  if [ "$mrev" != "$REV" ]; then
    f_fail "$MTAG carries revision ${mrev:-none}, not $REV -- remove or retag it in ${NISSHI_MIRROR_REPO%%/*}"
    return 1
  fi
  if [ "$md" = "$DIGEST" ]; then
    IMAGE="$NISSHI_MIRROR_REPO@$md"
    SOURCE=mirror
    MIRROR_DIGEST="$md"
    f_ok "$MTAG: digest $(d12 "$md") and revision $(s12 "$REV") verified$2"
    return 0
  fi
  ghcr_verify
  if [ "$GHCR" = ok ] && [ "$(index_children "$1")" = "$(index_children "$WORK/ghcr.json")" ]; then
    IMAGE="$NISSHI_MIRROR_REPO@$md"
    SOURCE=mirror
    MIRROR_DIGEST="$md"
    f_ok "$MTAG: digest $(d12 "$md"), ghcr $(d12 "$DIGEST"): same child manifests and platforms, the mirror digest is used$2"
    return 0
  fi
  if [ "$GHCR" = ok ]; then
    f_fail "$MTAG (digest $(d12 "$md")) differs from the ghcr index $(d12 "$DIGEST") in its child manifests -- remove the mirror tag and re-run"
  else
    f_fail "$MTAG has digest $(d12 "$md"), not $(d12 "$DIGEST"), and the ghcr index cannot be compared: $GHCR_WHY"
  fi
  return 1
}

check_copy() {   # --check: what the copy of start.sh would do
  local rc=0
  limited 120 docker buildx imagetools create --dry-run -t "$MTAG" "$NISSHI_IMAGE_REPO@$DIGEST" \
    >"$WORK/dry.json" 2>"$WORK/dry.json.err" || rc=$?
  if [ "$rc" != 0 ]; then
    [ "$rc" != 124 ] || echo "no answer within 120 s" >"$WORK/dry.json.err"
    f_warn "$MTAG missing; a dry run of the copy failed ($(why "$WORK/dry.json")): start.sh would try it and fall back to ghcr"
  elif ! dry_digest_is "$WORK/dry.json" "$DIGEST"; then
    f_warn "$MTAG missing; the copy would get another digest than $(d12 "$DIGEST"), accepted only with the same child manifests"
  else
    f_ok "$MTAG missing: start.sh copies the build there (dry run: digest kept)"
  fi
}

resolve_image() {
  local rc=0 hint
  raw_index "$MTAG" "$WORK/mirror.json" || rc=$?
  case "$rc" in
    0) accept_mirror "$WORK/mirror.json" "" || true; return 0 ;;
    3) f_fail "$MTAG is not a multi-platform image index -- remove it in ${NISSHI_MIRROR_REPO%%/*}"; return 0 ;;
  esac
  # rc 1: tag missing; rc 2: mirror registry not reachable
  ghcr_verify
  if [ "$GHCR" != ok ]; then
    case "$GHCR:$CHANNEL" in
      missing:edge) hint="a pruned build needs a new pin (./scripts/pin-images.sh --propose-edge)" ;;
      down:*) hint="check the network" ;;
      bad:edge) hint="NISSHI_PIN_DIGEST and NISSHI_PIN_REVISION must name the same build" ;;
      *) hint="re-run later" ;;
    esac
    if [ "$rc" = 1 ]; then
      f_fail "$MTAG is missing and $GHCR_WHY -- $hint"
    else
      f_fail "no verified source: ${NISSHI_MIRROR_REPO%%/*} not readable ($(why "$WORK/mirror.json")) and $GHCR_WHY -- docker login ${NISSHI_MIRROR_REPO%%/*}; $hint"
    fi
    return 0
  fi
  f_ok "$NISSHI_IMAGE_REPO@sha256:$(d12 "$DIGEST")...: digest and revision $(s12 "$REV") verified"
  index_arm64 "$WORK/ghcr.json" || f_warn "the build has no linux/arm64 image (the lab node is arm64)"
  IMAGE="$NISSHI_IMAGE_REPO@$DIGEST"
  SOURCE=ghcr
  if [ "$rc" = 2 ]; then
    # build-images.sh pushes lake-maint and kcat to the same registry in
    # step 3, so a start cannot pass without it: --check fails here.
    if [ "$MODE" = check ]; then
      f_fail "${NISSHI_MIRROR_REPO%%/*} not readable ($(why "$WORK/mirror.json")) -- start.sh also pushes lake-maint and kcat there in step 3 and would stop: check the registry and docker login ${NISSHI_MIRROR_REPO%%/*}"
    else
      f_warn "${NISSHI_MIRROR_REPO%%/*} not readable ($(why "$WORK/mirror.json")): the Nisshi image comes from ghcr.io (build-images.sh still needs ${NISSHI_MIRROR_REPO%%/*})"
    fi
    return 0
  fi
  COPY=1
  if [ "$MODE" = check ]; then check_copy; fi
}

copy_to_mirror() {   # start: copy the verified ghcr index, then verify the copy
  local rc=0
  info "copying $NISSHI_IMAGE_REPO@sha256:$(d12 "$DIGEST")... to $MTAG"
  limited 900 docker buildx imagetools create -t "$MTAG" "$NISSHI_IMAGE_REPO@$DIGEST" \
    >"$WORK/copy.log" 2>"$WORK/copy.log.err" || rc=$?
  if [ "$rc" != 0 ]; then
    [ "$rc" != 124 ] || echo "no answer within 900 s" >"$WORK/copy.log.err"
    tail -1 "$WORK/copy.log.err" >"$WORK/copy.why.err" 2>/dev/null || true
    warn "copy to $MTAG failed ($(why "$WORK/copy.why")) -- the pod pulls $NISSHI_IMAGE_REPO@sha256:$(d12 "$DIGEST")... from ghcr.io (docker login ${NISSHI_MIRROR_REPO%%/*} for the mirror)."
    return 0
  fi
  rc=0
  raw_index "$MTAG" "$WORK/mirror.json" || rc=$?
  if [ "$rc" != 0 ]; then
    warn "$MTAG not readable after the copy ($(why "$WORK/mirror.json")) -- the pod pulls from ghcr.io."
    return 0
  fi
  accept_mirror "$WORK/mirror.json" " (copied)"
}

# --- 3. Revision guard --------------------------------------------------------
DEP_FROM=none
DEP_REV=""
DEP_IMAGE=""

deployed_revision() {   # sets DEP_FROM DEP_REV DEP_IMAGE
  local ctx api=1
  if [ "$MODE" = start ]; then
    require_lab_context
  else
    ctx="$(kubectl config current-context 2>/dev/null || true)"
    if [ "$ctx" != "$KCTX" ]; then
      api=0
      f_warn "kube context is '${ctx:-none}', not $KCTX: the deployed revision comes from .rendered/images.env only"
    fi
  fi
  if [ "$api" = 1 ]; then
    if kubectl -n "$NS" get sts nisshi --ignore-not-found --request-timeout=10s -o json \
      >"$WORK/sts.json" 2>"$WORK/sts.json.err"; then
      if [ -s "$WORK/sts.json" ]; then
        DEP_FROM=sts/nisshi
        DEP_REV="$(jq -r --arg k "$POD_KEY" '.spec.template.metadata.annotations[$k] // empty' "$WORK/sts.json")"
        DEP_IMAGE="$(jq -r '(.spec.template.spec.containers // []) |
          (map(select(.name == "nisshi")) + .)[0].image // empty' "$WORK/sts.json")"
        return 0
      fi
    elif [ "$MODE" = start ]; then
      die "cannot read sts/nisshi: $(why "$WORK/sts.json")"
    else
      f_warn "cannot read sts/nisshi ($(why "$WORK/sts.json")): the deployed revision comes from .rendered/images.env only"
    fi
  fi
  if [ -f "$RENDER_DIR/images.env" ]; then
    DEP_FROM=.rendered/images.env
    DEP_REV="$(sed -n 's/^NISSHI_REVISION=//p' "$RENDER_DIR/images.env" | tail -1)"
    DEP_IMAGE="$(sed -n 's/^NISSHI_IMAGE=//p' "$RENDER_DIR/images.env" | tail -1)"
  fi
}

revision_guard() {
  local rc=0 what
  if [ "$DEP_FROM" = none ]; then
    f_ok "revision guard: no deployed or started build (fresh)"
    return 0
  fi
  what="$DEP_FROM, ${DEP_IMAGE:-image unknown}"
  if ! matches "$DEP_REV" "$HEX40"; then
    if [ "$ALLOW_DOWNGRADE" = 1 ]; then
      f_warn "the deployed Nisshi ($what) has no revision: accepted by --allow-nisshi-downgrade"
    else
      f_fail "the deployed Nisshi ($what) has no revision and counts as below the release floor -- run ./stop.sh --purge first (0.8.2 data, two-role layout), or accept it with --allow-nisshi-downgrade"
    fi
    return 0
  fi
  if [ "$DEP_REV" = "$REV" ]; then
    f_ok "revision guard: $DEP_FROM has revision $(s12 "$REV") already"
    return 0
  fi
  is_ancestor "$DEP_REV" "$REV" || rc=$?
  case "$rc" in
    0) f_ok "revision guard: $(s12 "$DEP_REV") ($DEP_FROM) -> $(s12 "$REV"), a descendant" ;;
    1 | 3)
      if [ "$ALLOW_DOWNGRADE" = 1 ]; then
        f_warn "revision $(s12 "$DEP_REV") ($DEP_FROM) is not an ancestor of $(s12 "$REV"): accepted by --allow-nisshi-downgrade"
      else
        f_fail "the deployed revision $(s12 "$DEP_REV") ($DEP_FROM) is not an ancestor of $(s12 "$REV") (an older build or another branch) -- accept it with --allow-nisshi-downgrade"
      fi
      ;;
    *) f_warn "revision guard: cannot check that $(s12 "$DEP_REV") ($DEP_FROM) is an ancestor of $(s12 "$REV"): $(git_text "$rc")" ;;
  esac
}

# --- 4. Release floor ---------------------------------------------------------
floor_check() {
  local rc=0
  if [ -f "$VERIFIED" ] && [ "$(head -1 "$VERIFIED")" = "$REV $NISSHI_RELEASE_FLOOR" ]; then
    f_ok "release floor $(s12 "$NISSHI_RELEASE_FLOOR"): in revision $(s12 "$REV") (cached)"
    return 0
  fi
  is_ancestor "$NISSHI_RELEASE_FLOOR" "$REV" || rc=$?
  case "$rc" in
    0)
      # Best effort: a cache that cannot be written only costs git later.
      { printf '%s %s\n' "$REV" "$NISSHI_RELEASE_FLOOR" >"$VERIFIED.tmp.$$" &&
        mv "$VERIFIED.tmp.$$" "$VERIFIED"; } 2>/dev/null || rm -f "$VERIFIED.tmp.$$"
      f_ok "release floor $(s12 "$NISSHI_RELEASE_FLOOR"): in revision $(s12 "$REV")"
      ;;
    1) f_fail "revision $(s12 "$REV") does not contain NISSHI_RELEASE_FLOOR $(s12 "$NISSHI_RELEASE_FLOOR") -- pick a newer build" ;;
    3) f_fail "cannot check the release floor: $(git_text 3)" ;;
    *) f_warn "release floor $(s12 "$NISSHI_RELEASE_FLOOR") not checked ($(git_text "$rc"), not cached): revision $(s12 "$REV") is assumed to contain it" ;;
  esac
}

# --- 5. PostgreSQL schema -----------------------------------------------------
pg_guard() {
  local rc=0 sv ov v o ns misfit
  if [ "$DEP_REV" = "$REV" ]; then
    f_ok "PostgreSQL: revision unchanged, no schema check"
    return 0
  fi
  if ! declare -F psql_db_ro >/dev/null; then
    f_fail "scripts/lib.sh has no psql_db_ro (out of date?)"
    return 0
  fi
  db_schema_read || rc=$?
  case "$rc" in
    0) ;;
    1) f_ok "PostgreSQL: database $PG_DB absent (the broker creates its schema)"; return 0 ;;
    2) f_warn "PostgreSQL not reachable: database $PG_DB not checked against revision $(s12 "$REV")"; return 0 ;;
    *) f_warn "cannot read nisshi_schema_version in database $PG_DB ($(why "$WORK/versions.out")): not checked"; return 0 ;;
  esac
  if [ ! -s "$WORK/versions.txt" ]; then
    f_ok "PostgreSQL: database $PG_DB records no schema version (the broker creates its schema)"
    return 0
  fi
  rc=0
  schema_constants "$REV" || rc=$?
  if [ "$rc" != 0 ]; then
    f_warn "PostgreSQL schema of revision $(s12 "$REV") unknown ($(const_text "$rc")): database $PG_DB not checked"
    return 0
  fi
  sv="$SCHEMA_V"
  ov="$SCHEMA_O"
  while read -r v o ns <&3; do
    misfit="$(schema_misfit "$v" "$o" "$sv" "$ov")"
    if [ -z "$misfit" ]; then
      f_ok "PostgreSQL: database $PG_DB schema $v (oldest compatible $o) fits revision $(s12 "$REV") ($sv/$ov)"
    else
      f_fail "database $PG_DB records schema version $v ($ns.nisshi_schema_version), $misfit -- the broker would refuse to start: ./stop.sh --purge (drops database $PG_DB) is needed"
    fi
  done 3<"$WORK/versions.txt"
}

# --- 6. images.env ------------------------------------------------------------
write_images_env() {
  mkdir -p "$RENDER_DIR"
  chmod 700 "$RENDER_DIR"
  (
    umask 077
    {
      echo "# generated by scripts/pin-images.sh -- not secret"
      echo "NISSHI_CHANNEL=$CHANNEL"
      echo "NISSHI_REVISION=$REV"
      echo "NISSHI_DIGEST=$DIGEST"
      echo "NISSHI_MIRROR_DIGEST=$MIRROR_DIGEST"
      echo "NISSHI_IMAGE=$IMAGE"
      echo "NISSHI_SOURCE=$SOURCE"
    } >"$RENDER_DIR/images.env.tmp"
  )
  mv "$RENDER_DIR/images.env.tmp" "$RENDER_DIR/images.env"
}

# --- --propose-edge -----------------------------------------------------------
propose_edge() {
  local rc=0 rc2=0 nd nr pc="" nc="" v o ns misfit n nb=0 line mark mt="" md="" where="" pt="" ph="" pr=""
  raw_index "$NISSHI_IMAGE_REPO:edge" "$WORK/edge.json" || rc=$?
  case "$rc" in
    0) ;;
    1) die "$NISSHI_IMAGE_REPO:edge not found." ;;
    *) die "cannot read $NISSHI_IMAGE_REPO:edge: $(why "$WORK/edge.json")" ;;
  esac
  nd="$(file_digest "$WORK/edge.json")"
  nr="$(index_rev "$WORK/edge.json")"
  matches "$nr" "$HEX40" || die "$NISSHI_IMAGE_REPO:edge has no $REV_KEY annotation."
  info "ghcr :edge  $nd  revision $nr  (built $(jq -r '.annotations["org.opencontainers.image.created"] // "?"' "$WORK/edge.json"))"
  info "pinned      $NISSHI_PIN_DIGEST  revision $NISSHI_PIN_REVISION"
  [ "$NISSHI_CHANNEL" = edge ] || note "NISSHI_CHANNEL=$NISSHI_CHANNEL: start.sh does not use the edge pin."
  if [ "$nd" = "$NISSHI_PIN_DIGEST" ]; then
    # start.sh refuses a pin whose digest and revision name different
    # builds (ghcr_verify, accept_mirror), so that is no "nothing to do".
    [ "$nr" = "$NISSHI_PIN_REVISION" ] ||
      die "ghcr :edge is the pinned digest $(d12 "$nd"), but it carries revision $(s12 "$nr"), not NISSHI_PIN_REVISION $(s12 "$NISSHI_PIN_REVISION") -- NISSHI_PIN_DIGEST and NISSHI_PIN_REVISION must name the same build (start.sh refuses this pin)."
    note "ghcr :edge is the pinned build -- nothing to propose."
    return 0
  fi
  index_arm64 "$WORK/edge.json" || warn "ghcr :edge has no linux/arm64 image (the lab node is arm64)."

  rc=0
  is_ancestor "$NISSHI_PIN_REVISION" "$nr" || rc=$?
  case "$rc" in
    0)
      # A rebuild of the pinned commit: upstream republishes an unchanged
      # tip with a new created stamp (new digest, usually new child
      # manifests). start.sh accepts another digest under the existing
      # mirror tag edge-<rev12> only with the same child manifests, and
      # the pinned build stays usable while that tag or the pinned ghcr
      # index holds it. So the rebuild is proposed only when the mirror
      # tag already holds it (copied for a trial pin in .env), or when
      # the pinned build is gone from ghcr.io and the mirror tag is
      # missing. Otherwise nothing is proposed while the mirror tag or
      # ghcr.io still holds the pinned build (a failed lookup is then
      # only a WARNING). Every other case stops the run: a mirror tag with
      # another build or no image index (remove it, then re-run), a pinned
      # digest that is no image index or carries another revision than
      # NISSHI_PIN_REVISION, or a failed lookup that leaves open whether
      # the pinned build is still available.
      if [ "$nr" = "$NISSHI_PIN_REVISION" ]; then
        mt="$NISSHI_MIRROR_REPO:edge-$(s12 "$nr")"
        pt="$NISSHI_IMAGE_REPO@sha256:$(d12 "$NISSHI_PIN_DIGEST")..."
        rc=0
        raw_index "$mt" "$WORK/mirror.json" || rc=$?
        rc2=0
        raw_index "$NISSHI_IMAGE_REPO@$NISSHI_PIN_DIGEST" "$WORK/pin.json" || rc2=$?
        [ "$rc" != 0 ] || md="$(file_digest "$WORK/mirror.json")"
        if [ "$md" = "$nd" ]; then
          [ "$rc2" = 0 ] || [ "$rc2" = 1 ] ||
            warn "$pt $(lookup_state "$rc2" "$WORK/pin.json" "") -- not needed: $mt already holds the rebuild."
          note "ghcr :edge is a rebuild of the pinned revision $(s12 "$nr") (same commit, new index digest) and $mt already holds it, so the rebuild is proposed."
        elif [ "$md" = "$NISSHI_PIN_DIGEST" ] || [ "$rc2" = 0 ]; then
          # The pinned build is still available -- if its index carries
          # NISSHI_PIN_REVISION; start.sh refuses a pin that mixes two
          # builds. Say what start.sh does with the mirror tag
          # (accept_mirror), and report a lookup that failed although it
          # did not decide anything.
          if [ "$rc2" = 0 ]; then pr="$(index_rev "$WORK/pin.json")"; else pr="$(index_rev "$WORK/mirror.json")"; fi
          [ "$pr" = "$NISSHI_PIN_REVISION" ] ||
            die "the pinned digest $(d12 "$NISSHI_PIN_DIGEST") carries revision $(s12 "${pr:-none}"), not NISSHI_PIN_REVISION $(s12 "$NISSHI_PIN_REVISION") -- NISSHI_PIN_DIGEST and NISSHI_PIN_REVISION must name the same build (start.sh refuses this pin)."
          if [ "$md" = "$NISSHI_PIN_DIGEST" ]; then
            where="$mt"
          elif [ "$rc" = 0 ] && [ "$(index_rev "$WORK/mirror.json")" = "$nr" ] &&
            [ "$(index_children "$WORK/mirror.json")" = "$(index_children "$WORK/pin.json")" ]; then
            note "$mt holds digest $(d12 "$md") with the child manifests of the pin: start.sh uses it."
          elif [ "$rc" = 0 ]; then
            warn "$mt holds digest $(d12 "$md"), neither the pin nor ghcr :edge, with another revision or other child manifests: start.sh refuses it -- remove the tag, start.sh then copies the pinned build from ghcr.io."
          elif [ "$rc" = 3 ]; then
            warn "$mt is not a multi-platform image index: start.sh refuses it -- remove the tag, start.sh then copies the pinned build from ghcr.io."
          elif [ "$rc" != 1 ]; then
            warn "$mt $(lookup_state "$rc" "$WORK/mirror.json" "") -- not needed here, but start.sh needs ${NISSHI_MIRROR_REPO%%/*} (check it and docker login ${NISSHI_MIRROR_REPO%%/*})."
          fi
          [ "$rc2" != 0 ] || where="${where:+$where and }ghcr.io"
          [ "$rc2" = 0 ] || [ "$rc2" = 1 ] ||
            warn "$pt $(lookup_state "$rc2" "$WORK/pin.json" "") -- not needed: $mt holds the pinned build."
          note "ghcr :edge is a rebuild of the pinned revision $(s12 "$nr") (same commit, new index digest) -- nothing to propose: the pinned build is still available ($where)."
          return 0
        elif [ "$rc" = 1 ] && [ "$rc2" = 1 ]; then
          note "ghcr :edge is a rebuild of the pinned revision $(s12 "$nr"); the pinned index is gone from ghcr.io and $mt is missing, so the rebuild is proposed."
        elif [ "$rc" = 0 ] && [ "$rc2" = 1 ]; then
          die "ghcr :edge is a rebuild of the pinned revision $(s12 "$nr"); the pinned index is gone from ghcr.io and $mt holds another build (digest $(d12 "$md")) -- remove that tag, then re-run --propose-edge (it proposes the rebuild once the tag is gone)."
        elif [ "$rc" = 3 ] && [ "$rc2" = 1 ]; then
          die "ghcr :edge is a rebuild of the pinned revision $(s12 "$nr"); the pinned index is gone from ghcr.io and $mt is not a multi-platform image index -- remove that tag, then re-run --propose-edge (it proposes the rebuild once the tag is gone)."
        else
          case "$rc" in
            0 | 1) ;;
            3) ph="remove $mt (not an image index)" ;;
            *) ph="check ${NISSHI_MIRROR_REPO%%/*} and docker login ${NISSHI_MIRROR_REPO%%/*}" ;;
          esac
          [ "$rc" != 0 ] || ph="a mirror tag with another build: remove it"
          case "$rc2" in
            0 | 1) ;;
            3) ph="${ph:+$ph; }the pinned digest is no image index on ${NISSHI_IMAGE_REPO%%/*} (check NISSHI_PIN_DIGEST)" ;;
            *) ph="${ph:+$ph; }check the network to ${NISSHI_IMAGE_REPO%%/*}" ;;
          esac
          die "ghcr :edge is a rebuild of the pinned revision $(s12 "$nr"), but whether the pinned build is still available cannot be read: $mt $(lookup_state "$rc" "$WORK/mirror.json" "$md"); $pt $(lookup_state "$rc2" "$WORK/pin.json" "") -- $ph, then re-run."
        fi
        rc2=0
      fi
      ;;
    1) die "ghcr :edge (revision $(s12 "$nr")) is older than the pin $(s12 "$NISSHI_PIN_REVISION") (not a descendant) -- keep the pin." ;;
    *) die "cannot compare ghcr :edge with the pin: $(git_text "$rc")." ;;
  esac
  rc=0
  is_ancestor "$NISSHI_RELEASE_FLOOR" "$nr" || rc=$?
  case "$rc" in
    0) info "release floor $(s12 "$NISSHI_RELEASE_FLOOR"): in $(s12 "$nr")" ;;
    1) die "ghcr :edge (revision $(s12 "$nr")) does not contain NISSHI_RELEASE_FLOOR $(s12 "$NISSHI_RELEASE_FLOOR")." ;;
    *) die "cannot check the release floor: $(git_text "$rc")." ;;
  esac

  rc=0
  schema_constants "$NISSHI_PIN_REVISION" || rc=$?
  [ "$rc" != 0 ] || pc="$SCHEMA_V/$SCHEMA_O"
  schema_constants "$nr" || rc2=$?
  [ "$rc2" != 0 ] || nc="$SCHEMA_V/$SCHEMA_O"
  if [ "$rc" = 0 ] && [ "$rc2" = 0 ]; then
    info "PostgreSQL schema in $PG_RS (SCHEMA_VERSION/OLDEST_COMPATIBLE_SCHEMA_VERSION): pin $pc, edge $nc"
    [ "$pc" = "$nc" ] ||
      warn "PURGE NEEDED: the PostgreSQL schema changes ($pc -> $nc) and main has no in-place migration -- adopting this pin needs ./stop.sh --purge (drops database $PG_DB with every Kafka record)."
  else
    warn "PostgreSQL schema constants unknown (pin: ${pc:-$(const_text "$rc")}; edge: ${nc:-$(const_text "$rc2")}) -- compare $PG_RS by hand before adopting this pin."
  fi
  if [ "$rc2" = 0 ] && declare -F psql_db_ro >/dev/null; then
    rc=0
    db_schema_read || rc=$?
    case "$rc" in
      0)
        [ -s "$WORK/versions.txt" ] || info "database $PG_DB records no schema version yet"
        while read -r v o ns <&3; do
          misfit="$(schema_misfit "$v" "$o" "${nc%/*}" "${nc#*/}")"
          if [ -z "$misfit" ]; then
            info "database $PG_DB records schema $v (oldest compatible $o): the edge build can use it"
          else
            warn "PURGE NEEDED: database $PG_DB records schema $v ($ns.nisshi_schema_version), $misfit -- adopting this pin needs ./stop.sh --purge."
          fi
        done 3<"$WORK/versions.txt"
        ;;
      1) info "database $PG_DB absent" ;;
      *) note "database $PG_DB not readable (PostgreSQL down?): not compared." ;;
    esac
  fi

  # Breaking: a conventional-commit '!:' in the subject or a BREAKING
  # CHANGE footer (dependabot bodies quote upstream notes mid-line).
  gitc log --format=%h -E --grep='^BREAKING[ -]CHANGE' "$NISSHI_PIN_REVISION..$nr" \
    >"$WORK/footer.txt" 2>/dev/null || : >"$WORK/footer.txt"
  gitc log --format='%h %s' "$NISSHI_PIN_REVISION..$nr" >"$WORK/log.txt"
  n="$(grep -c . "$WORK/log.txt" || true)"
  : >"$WORK/log.out"
  while IFS= read -r line <&3; do
    mark=""
    case "$line" in *'!:'*) mark=BREAKING ;; esac
    if grep -qx "${line%% *}" "$WORK/footer.txt"; then mark=BREAKING; fi
    [ -z "$mark" ] || nb=$((nb + 1))
    printf '   %-9s%s\n' "$mark" "$line" >>"$WORK/log.out"
  done 3<"$WORK/log.txt"
  info "commits $(s12 "$NISSHI_PIN_REVISION")..$(s12 "$nr"): $n, $nb marked breaking ('!:' in the subject or a BREAKING CHANGE footer)"
  cat "$WORK/log.out"
  echo
  echo "Proposed pin -- review the commits above, then put both lines into defaults.env"
  if [ -n "$md" ] && [ "$md" = "$nd" ]; then
    echo "(the owner commits them; ./start.sh then uses the copy in $mt):"
  else
    echo "(the owner commits them; ./start.sh then copies the build to $NISSHI_MIRROR_REPO:edge-$(s12 "$nr")):"
  fi
  echo "NISSHI_PIN_DIGEST=$nd"
  echo "NISSHI_PIN_REVISION=$nr"
}

# --- Main ---------------------------------------------------------------------
# A pin key in .env (a trial build) overrides defaults.env silently in
# load_env; say so, or a later pin commit seems to have no effect.
for _k in NISSHI_CHANNEL NISSHI_PIN_DIGEST NISSHI_PIN_REVISION NISSHI_RELEASE_FLOOR; do
  _d="_SSK_DEFAULT_$_k"
  [ "${!_k}" = "${!_d:-${!_k}}" ] ||
    f_warn "$_k comes from .env (${!_k:0:19}), not from defaults.env -- remove it from .env after the trial"
done
unset _k _d

if [ "$MODE" = propose-edge ]; then
  propose_edge
  exit 0
fi

if [ "$CHANNEL" = edge ]; then
  REV="$NISSHI_PIN_REVISION"
  DIGEST="$NISSHI_PIN_DIGEST"
  MTAG="$NISSHI_MIRROR_REPO:edge-$(s12 "$REV")"
  f_ok "build: edge pin, revision $(s12 "$REV"), ghcr index $(d12 "$DIGEST")"
elif resolve_release; then
  f_ok "build: release $RELEASE (newest with the floor and an image), revision $(s12 "$REV"), ghcr index $(d12 "$DIGEST")"
fi

if [ -n "$REV" ]; then
  resolve_image
  deployed_revision
  revision_guard
  floor_check
  pg_guard
fi

if [ "$MODE" = check ]; then
  # Every failure printed its ERROR: line already.
  [ "$FAILS" = 0 ] || exit 1
  [ -n "$IMAGE" ] || die "Nisshi $CHANNEL: no image resolved."
  if [ "$COPY" = 1 ]; then
    info "Nisshi $CHANNEL rev $(s12 "$REV") $(d12 "$DIGEST"): start.sh copies it to $MTAG (ghcr if that fails)"
  else
    info "Nisshi $CHANNEL rev $(s12 "$REV") $(d12 "$DIGEST") ($SOURCE)"
  fi
  exit 0
fi

[ "$COPY" = 0 ] || copy_to_mirror
write_images_env
info "Nisshi $CHANNEL rev $(s12 "$REV") $(d12 "$DIGEST") ($SOURCE)"
