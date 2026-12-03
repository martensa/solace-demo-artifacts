# SSK Deployment

One-click infrastructure for SSK: Nisshi, Solace's open-source broker
with the Apache Kafka API, connected to the Solace event mesh of
`event-mesh-deployment`. This folder holds step 1, the
infrastructure only. The demo (data, cockpit, talk track) lives in
`ssk-mdm-demo/` later and is layered on top with its own Terraform
root and state.

Everything runs in the local Rancher Desktop lab: one Nisshi broker
that carries both the Solace bridge and the Delta lake, an S3 store
(RustFS), the Kafbat UI, an OTel collector and a Delta Lake
maintenance job in the Kubernetes namespace `ssk-solace-lab`, plus a
few objects in VPN `default` on solace-1.

## Architecture Overview

```text
 Mac browser:  https://kafka.solace.lab        https://lake.solace.lab
                        |                               |
               ingress-nginx (TLS, lab CA)              |
                        |                               |
                 +------+------+                 +------+------+
                 |  Kafbat UI  |                 |   RustFS    |
                 |  read-only  |                 |   console   |
                 +------+------+                 +------+------+
                        |                               |
 solace-1, VPN default  |                               |
 queue -> Kafka sender  |                               |
 to-nisshi              |                               |
      |                 |                               |
      v                 v                               |
 +----------------------------------+            +------+-------+
 | nisshi  (StatefulSet, nisshi-0)  |            | RustFS S3    |
 | 10.43.0.92:9092, cluster mdm     |            | rustfs-svc   |
 | raw topics: Kafka log only       |            |              |
 | lake topics: Delta writer -------+----------->| bucket lake  |
 | PostgreSQL storage engine        |            +------+-------+
 +----------------+-----------------+                   ^
                  |                                     |
                  v                                     |
      lab-postgres -> 172.17.0.1:5432                   |
      (compose container postgres, DB nisshi)           |
                                                        |
 lake-maint CronJob (OPTIMIZE, VACUUM) -----------------+
 otel-collector (OTLP 4318) -> ServiceMonitor -> Prometheus, Grafana
 DMR (event mesh): guaranteed messages of VPN default -> q on solace-2
```

The broker `nisshi` keeps its Kafka log in the database `nisshi` of
the lab Postgres (PostgreSQL storage engine) and runs `broker delta`:
a lake topic (one with a JSON schema) is validated and also written as
a Delta table `s3://lake/nisshi.<topic>` to RustFS. The Delta commit
runs inside the produce transaction, so a failed lake write rolls the
produce back. A raw topic (`nisshi.schema.validation=false`) stays
byte-exact in the Kafka log and never reaches the lake. The rules are
in [Topic Contract](#topic-contract).

## Components

**nisshi** -- `ghcr.io/nisshi-io/nisshi` (digest-pinned main build,
mirrored to `registry.solace.lab/ssk/nisshi`)

- The only broker: StatefulSet `nisshi` with one pod `nisshi-0`
  (target of the live pod-delete act of the demo, graceful delete
  only). It carries the Solace bridge and writes the lake, so a
  restart interrupts both.
- Service `nisshi`, fixed ClusterIP `10.43.0.92` (also the advertised
  listener), port 9092, Kafka cluster id `mdm`, no authentication,
  plaintext
- Storage engine PostgreSQL ("Suitable for production" in Nisshi) on
  database and role `nisshi` of the lab Postgres; retention and
  compaction apply. The broker starts only when Postgres answers.
- `broker delta`: Delta lake `s3://lake` on RustFS, tables
  `nisshi.<topic>`; JSON schemas from ConfigMap `nisshi-schemas` (and
  the optional `nisshi-schemas-demo`) mounted at `/schema`
- Topic auto-creation is off; every topic is created with its configs
- Sizing (assumptions until measured): requests 100m CPU and 256Mi,
  limit 1Gi, 2 Tokio worker threads, PostgreSQL pool 16, decoded
  produce budget 256 MiB, maintenance sweep every hour
- Fed by the Solace Kafka sender `to-nisshi`

**rustfs** -- `rustfs/rustfs` (Helm chart 1.0.7, standalone)

- Service `rustfs-svc`: S3 9000, console 9001; volume `rustfs-data`
  (20Gi, `local-path`, survives `helm uninstall`)
- Bucket `lake`, created by the Job `rustfs-buckets`
- Console `https://lake.solace.lab/rustfs/console/`; in RustFS 1.0.7
  the console listener also serves the S3 and admin API, so this
  host exposes them too, guarded only by the RustFS root keys (lab
  trade-off, reachable from the LAN like every lab ingress host)

**kafka-ui** -- `ghcr.io/kafbat/kafka-ui` (v1.5.1)

- Always on, read-only, one cluster (`nisshi`), no login
- `https://kafka.solace.lab`; anyone who reaches the ingress (Rancher
  Desktop forwards 443 on all Mac interfaces) can browse topics and
  read messages
- Expected gaps with Nisshi: no topic sizes, broker version
  "Unknown", no ACL tab

**otel-collector** -- `otel/opentelemetry-collector-contrib`

- Receives the OTLP metrics of the broker nisshi (4318), exposes them on
  8889 for the lab Prometheus (ServiceMonitor), Grafana dashboard
  "SSK - Nisshi" in folder `SSK`

**kcat** -- own image `registry.solace.lab/ssk/kcat`

- Small toolbox pod for Kafka from the command line

**lake-maint** -- own image `registry.solace.lab/ssk/lake-maint`

- CronJob every 30 minutes: Delta OPTIMIZE compact (today's UTC
  partition for tables with partition columns, else the whole table;
  the smoke table has none), VACUUM, checkpoint, log cleanup
- Smoke helpers: `wait-commit` (Job `ssk-smoke-lake-check`) and
  `kafka-delete-groups` (Job `ssk-smoke-groups`)

**lab-postgres** -- selectorless Service + EndpointSlice

- Points to `172.17.0.1:5432`, the compose container `postgres`
  (PostgreSQL 18); managed from here only by `docker exec` and
  `docker start`
- Holds the Kafka log of `nisshi`: while Postgres is down, the broker,
  the Solace bridge and the lake are down

## Solace Side

VPN `default` on solace-1 belongs to the event mesh. SSK adds only
its own objects, from its own Terraform root `terraform/` with a
local state:

- Client profile `ssk-client`, ACL profile `ssk-smoke`, client
  username `ssk-smoke` (REST publish of the smoke test)
- Queue `dmq.bridge` (dead message queue of the bridge queues)
- Kafka sender `to-nisshi` -> `10.43.0.92:9092` (plaintext, no
  authentication, idempotence off)

Every SSK name and cleanup pattern is in `names.yaml`; Terraform and
the scripts read it, and cleanup never touches anything else.

Side effects of using VPN `default` (owner decision 2):

- Every guaranteed message in VPN `default` is copied by DMR into
  queue `q` on solace-2 (no consumer, no TTL), including the two
  smoke messages per run
- The tracing filter `>` of the event mesh covers SSK traffic
- SSK shares the 10 GB spool quota of VPN `default`

Counter-measures are decided after spike G0-00.

## Topic Contract

Every topic on `nisshi` is created explicitly with its configs.
`AUTO_CREATE_TOPICS_ENABLE` is `false`: Nisshi's default auto-creates
topics without configs, and such a topic fails every produce. There
is no broker-wide default for the `nisshi.*` keys or for retention.

- **Raw topics** (targets of Solace Kafka senders, smoke in and out,
  later changelog and rejects): `--partitions 1`,
  `nisshi.schema.validation=false` and an explicit `retention.ms`
  (smoke: `3600000`; a history topic of the demo: `-1`). No schema
  file; records stay byte-exact, are never validated and never reach
  the lake. The broker logs one WARN per topic and process: "the
  topic is not written to the data lake".
- **Lake topics**: a schema file `/schema/<topic>.json` (ConfigMap
  `nisshi-schemas`, for the demo `nisshi-schemas-demo`),
  `nisshi.lake.z_order=<column>` (a non-empty column that is not a
  partition column; smoke: `key`) and an explicit `retention.ms`.
  Records are validated and written to `s3://lake/nisshi.<topic>`; a
  schema violation answers INVALID_RECORD (87) for the whole batch and
  uses no offset.
- **Curated topic** (later demo): a lake topic plus
  `cleanup.policy=compact`; compaction keeps the newest record per
  non-null key at the next sweep.

```bash
# raw topic
kubectl -n ssk-solace-lab exec nisshi-0 -- /nisshi topic create <topic> \
  --partitions 1 --config nisshi.schema.validation=false \
  --config retention.ms=<ms>
# lake topic (the schema file must be in /schema first)
kubectl -n ssk-solace-lab exec nisshi-0 -- /nisshi topic create <topic> \
  --partitions 1 --config nisshi.lake.z_order=<column> \
  --config retention.ms=<ms>
```

Rules and traps:

- The UNKNOWN_SERVER_ERROR trap: a topic with neither the flag nor a
  schema file fails every produce with UNKNOWN_SERVER_ERROR (-1). The
  client sees only a generic text (`nisshi cat` exits 4, librdkafka
  reports "Unknown broker error"); the reason `TopicWithoutSchema` is
  only in the broker log (`produce failed ... TopicWithoutSchema`),
  and the topic create itself succeeds. The smoke test proves this
  guard on every run.
- Without `retention.ms`, PostgreSQL deletes records after 7 days.
  Retention and DeleteRecords trim the Kafka log only, not the Delta
  table.
- Every lake topic needs `nisshi.lake.z_order`: the broker's sweep
  runs Delta compact and Z-order per table and stops at the first
  table without it ("Z-order requires at least one column"), so later
  tables get no OPTIMIZE. Z-order rewrites every lake table on every
  sweep (one OPTIMIZE commit and one Parquet file per table), even
  without new data.
- Never `nisshi.lake.sink=true` on a topic that is read through Kafka
  (it keeps the records only in the lake table, a fetch returns
  none). Never `nisshi.schema.validation=false` on a lake topic (it
  silently admits invalid records and keeps them out of the lake).
- Configs change only through IncrementalAlterConfigs: the Nisshi CLI
  has no alter or describe command, and AlterConfigs is unsupported.
  `nisshi.lake.z_order` is cached until a broker restart, and that
  restart also stops the Solace bridge.
- Lake rows are at-least-once and carry no offset column. Arrow types
  come from the record values, not from the schema: mixed types in
  one batch fail the produce with UNKNOWN_SERVER_ERROR.
- The topic create of the CLI defaults to 3 partitions and refuses an
  existing topic (exit 4); always pass `--partitions 1`.

## Prerequisites

- `event-mesh-deployment` running (`terraform/terraform.tfvars` of
  the event mesh present; SEMP of solace-1 reachable)
- [`solace-lab-infrastructure`](https://github.com/martensa/solace-lab-infrastructure)
  installed: NGINX Ingress, cert-manager with the lab CA, Kyverno,
  trust-manager, registry `registry.solace.lab`, monitoring stack
  (optional: without the ServiceMonitor CRD the ServiceMonitor is
  left out)
- Lab Postgres, managed outside this repo (here the compose project
  in `~/docker-compose/postgres`): a Docker container named
  `postgres` running PostgreSQL (tested with 18), port 5432 published
  on the docker0 gateway `172.17.0.1`, the superuser `postgres`
  usable through `docker exec postgres psql -U postgres` without a
  password, password logins over TCP allowed in `pg_hba.conf` (the
  image default), and at least `NISSHI_POOL_MAX_SIZE` + 10 free
  connections (preflight checks that it runs and answers, and the
  free connections)
- An arm64 host (Apple silicon with Rancher Desktop): the lake-maint
  wheels are hash-pinned for linux/arm64, so a build on another
  architecture fails in `pip --require-hashes`
- CLIs: kubectl, helm (tested with v4), terraform, jq, python3 with PyYAML,
  openssl, curl, docker (with buildx), git, envsubst, shasum, perl
- `docker login registry.solace.lab` once
- Network on the first start: github.com (git cache of the Nisshi
  pin), ghcr.io (first copy of the Nisshi image to the lab mirror;
  Kafbat), Docker Hub (RustFS, busybox, the OTel collector and the
  base images of the own images), the RustFS chart repository, PyPI
  and the Alpine mirror (own images), the Terraform registry and
  GitHub releases (provider download at the first `terraform init`)
- `/etc/hosts` line (`start.sh` adds it with sudo when it runs from a
  terminal, else it prints the command):

```text
127.0.0.1 kafka.solace.lab lake.solace.lab # ssk-deployment
```

## Quick Start

### Start

```bash
./start.sh
```

This script performs the following steps (each one idempotent; a
re-run is the documented recovery):

1. Environment: checks the CLIs and PyYAML, creates `.env` from
   `.env.example` on the first run and fills the generated secrets,
   validates the tunables, the pin and `names.yaml`. Adds the
   `/etc/hosts` line with sudo when stdin and stdout are a terminal
   (`scripts/hosts.sh --apply --yes`; sudo asks for the password);
   otherwise, or when that fails, a WARNING prints the command. This
   never fails the run.
2. Preflight (`preflight.sh`); starts a stopped `postgres` container,
   nothing else; NOT READY stops the run
3. Images: the Nisshi pin (`scripts/pin-images.sh`: mirror copy and
   guards, see [Nisshi Image Pin](#nisshi-image-pin)), builds the own
   images `lake-maint` and `kcat` (only when neither a local image nor
   the lab registry has the tag) and pushes them, renders `k8s/` into
   `.rendered/k8s/`
4. Database and role `nisshi` in the lab Postgres (docker exec)
5. Namespace `ssk-solace-lab` (Pod Security `restricted`), Secrets
   `rustfs-root` and `nisshi-pg`, RBAC, `lab-postgres`, then a
   server-side admission dry run of all other manifests (a Pod
   Security warning fails it too)
6. RustFS (Helm, chart cached in `.cache/`, rendered chart dry-run
   first), bucket `lake`, console ingress
7. OTel collector, ServiceMonitor, Grafana dashboard
8. Broker `nisshi` (PostgreSQL engine and Delta lake, `10.43.0.92`)
   with the schema ConfigMap; a pod that waits out a CrashLoopBackOff
   (Postgres was down) is restarted, then the rollout gets 180 s
9. Kafbat UI (one cluster, no login), kcat, lake-maint CronJob
10. Solace objects in VPN `default` (Terraform; refuses to adopt an
    existing object that is not in the SSK state), waits for the
    sender `to-nisshi` to come up
11. End-to-end smoke test; with `--with-demo` the demo install runs
    only after a green smoke test; then the summary with all
    endpoints, the Nisshi build and the `/etc/hosts` state (always
    printed)

The exit code is the one of the smoke test (or of the demo install
when that failed).

Flags:

- `--with-demo` -- also runs `../ssk-mdm-demo/install.sh` after a
  green smoke test (a note until the demo exists)
- `--skip-smoke` -- skips the smoke test (not together with
  `--with-demo`)
- `--allow-nisshi-downgrade` -- accepts a pin that does not descend
  from the deployed build, or a deployment without revision (0.8.2)

### Preflight

`./preflight.sh` (exit 0 = READY, 1 = NOT READY) runs 14 checks and
fixes only one thing, a stopped `postgres` container:

1. CLIs, PyYAML, the fixed names of `names.yaml`, tunables, Nisshi pin
   and overrides
2. Kubernetes context `rancher-desktop`, API reachable
3. Lab platform: Kyverno, IngressClass `nginx`, ClusterIssuer
   `solace-lab-ca-issuer`, StorageClass `local-path`, trust Bundle,
   ServiceMonitor CRD (a warning only)
4. Docker daemon, and a `docker login` entry for
   `registry.solace.lab` in the docker config (step 3 of `start.sh`
   pushes lake-maint and kcat there): `[WARN]` without one, since a
   credential store can hold the login without an entry. The real
   test is the authenticated registry read: step 12 fails without a
   login (401). `start.sh` skips step 12; there the pin step only
   warns while ghcr.io serves the build (else it stops with "no
   verified source"), and `build-images.sh` stops the run at its push
   (or earlier, at a rebuild that cannot run)
5. Event mesh: SEMP of solace-1
6. VPN `default` up (spool usage as a hint)
7. Kafka bridge budget: two free (sender and smoke receiver)
8. Lab Postgres: running (else `docker start`, `[FIXED]`), ready, and
   at least `NISSHI_POOL_MAX_SIZE` + 10 free connections
9. Fixed ClusterIP `10.43.0.92` free or held by Service `nisshi`
10. Retired two-role layout: `[FAIL]` while `deploy/nisshi-lake` or
    `svc/nisshi-lake` exists (run `./stop.sh` first, or
    `./stop.sh --purge`); a NOTE when database `nisshi` still holds the
    old cluster `mdm-lake`
11. Ingress hosts not used by another namespace
12. Nisshi image pin (`scripts/pin-images.sh --check`: a WARNING line
    becomes `[WARN]`, an ERROR line `[FAIL]`, the others `[OK]`;
    skipped when `start.sh` calls preflight, step 3 resolves it)
13. Node resources (skipped while `nisshi-0` runs): at least 2 GiB
    available memory (SSK requests 976 MiB, 1168 MiB while lake-maint
    runs; below 3 GiB a warning) and 25 GiB disk unless the PVC exists
14. Clock of solace-1 against the Mac

Hints follow: solace-1 version, DMR link and link queue, queue `q` on
solace-2, event-mesh containers and the `/etc/hosts` line.

### Stop

```bash
./stop.sh            # keeps the data
./stop.sh --purge    # removes the data too
```

`./stop.sh` removes the Solace runtime objects (by the name list),
destroys the SSK Terraform objects, deletes the workloads first (the
broker `nisshi`, lake-maint, Kafbat, kcat, the collector), uninstalls
RustFS and deletes every other Kubernetes object labelled
`app.kubernetes.io/part-of=ssk-deployment`, plus the TLS Secrets. It
keeps the database `nisshi` (topics, offsets), the RustFS volume
(bucket `lake`), the Secrets `rustfs-root` and `nisshi-pg`,
`.rendered/images.env` (the build of the last start, read by the
revision guard), the namespace, `.env`, the `/etc/hosts` line, the
registry images and the Terraform provider cache.

`./stop.sh --purge` (asks first; `--yes` without a terminal)
additionally deletes the Terraform state (with `.terraform/` and the
lock file, only after a destroy), the namespace with the volume and
the Secrets, the database and role `nisshi`, the `/etc/hosts` line
(`scripts/hosts.sh --remove` asks again; sudo) and `.rendered/` (only
once the database is gone). `.env` stays so that a fresh start
reuses the secrets, and so does `state-archive/`: its archived states
hold the smoke password, so delete it by hand when it is no longer
needed. What a purge could not remove (Postgres down: the
database and `.rendered/`; no terminal for sudo: the hosts line; event
mesh down: the Terraform state) is listed under `== Kept` with a
warning.

A Solace object that `stop.sh` could not remove (for example a smoke
queue with a bound consumer) ends the run with a warning;
`scripts/solace-cleanup.sh` alone exits 3 in that case.

Further flags: `--with-demo` (runs `../ssk-mdm-demo/uninstall.sh`
first, with `--purge --yes` when the purge is confirmed, and checks
that the cockpit is halted; without it, stop refuses while the demo
state still holds broker objects or demo pods run) and `--dry-run`
(prints `WOULD delete ...` only).

Objects of the retired two-role layout (`deploy/nisshi-lake`,
`svc/nisshi-lake`) carry the same labels and go with a plain stop. The
bucket `nisshi` on the volume and the Secret `kafka-ui-auth` stay until
`--purge`.

### Status

```bash
./status.sh       # read-only; exit 0 = core healthy
./preflight.sh    # checks only; exit 0 = READY
```

`status.sh` shows the workloads, the topic count of `nisshi (mdm)`,
the row `Nisshi build` (channel, revision, index digest and source of
the last start, and whether pod `nisshi-0` runs that digest), the
PVC, the Postgres row `DB nisshi (Kafka log + lake writer)` with
size, connections and the Kafka clusters in the database, the Solace
side (VPN, sender, `dmq.bridge`, Kafka bridges, DMR hints) and the
endpoints. Core = broker `nisshi`, RustFS, database `nisshi`, SEMP
and the sender `to-nisshi` up.

## Configuration

### Environment Variables

`.env` (gitignored, mode 600) is created by `start.sh` from
`.env.example`. Generated secrets (random hex, never printed):

- **RUSTFS_ACCESS_KEY**, **RUSTFS_SECRET_KEY** -- RustFS root keys
  (also the console login)
- **NISSHI_PG_PASSWORD** -- password of the Postgres role `nisshi`
- **SSK_SMOKE_PASSWORD** -- Solace client username `ssk-smoke`

Overrides belong in `.env`, which may override any key of
`defaults.env` (a value in the shell environment does not). For the
Nisshi keys (`NISSHI_CHANNEL`, `NISSHI_PIN_DIGEST`,
`NISSHI_PIN_REVISION`, `NISSHI_RELEASE_FLOOR`, `NISSHI_MIRROR_REPO`,
`NISSHI_IMAGE_REPO`, `NISSHI_GIT_URL`) and the tunables below, an
empty value means the default. A pin key (`NISSHI_CHANNEL`,
`NISSHI_PIN_DIGEST`, `NISSHI_PIN_REVISION`, `NISSHI_RELEASE_FLOOR`)
in `.env` with another value than `defaults.env` is a trial override:
`pin-images.sh` warns on every run until it is removed. An old
`.env`:

- a non-empty `NISSHI_VERSION` stops every script that reads `.env`
  (the build is pinned in `defaults.env`); remove the line
- `NISSHI_LAKE_MAINTENANCE_INTERVAL` and `NISSHI_LAKE_POOL_MAX_SIZE`
  (names of the retired lake broker) are used as the new names with
  one WARNING each; the new name wins when both are set
- `KAFBAT_USER` and `KAFBAT_PASSWORD` are ignored (Kafbat has no
  login)

Empty a generated key to rotate it; the next `start.sh` writes a new
value and updates the Secret, the Postgres role or the Solace user.
The pod templates carry a content hash of each Secret (annotations
`ssk.solace.lab/*-sha`), so the consumers roll on that run, or on
the next one if that run died half-way.

### Tunables

Defaults in `defaults.env`, checked by `validate_tunables` before
anything runs:

- **NISSHI_MAINTENANCE_INTERVAL** (`1h`) -- the broker's sweep: Kafka
  retention and compaction plus Delta compact and Z-order of every
  lake table; a number with the unit `s`, `m`, `h` or `d`, non-zero,
  at most 365d
- **NISSHI_POOL_MAX_SIZE** (`16`) -- PostgreSQL pool of the broker,
  2 to 262143; preflight needs the pool plus 10 free connections
- **NISSHI_PRODUCE_DECODED_BYTES** (`268435456`, 256 MiB) -- decoded
  produce budget, 16 MiB to 4 GiB, a WARNING above 768 MiB (pod limit
  1Gi); Nisshi's own default (at least 1 GiB) is above the pod limit
- **LAKE_MAINT_SCHEDULE** (`*/30 * * * *`) -- the lake-maint CronJob,
  five cron fields

The sizing values are assumptions until measured; the numbers of the
first single-role run go to the Status section at the end.

### Pinned Versions

`defaults.env` (tracked, no secrets) holds every image and chart pin:
the Nisshi build (next section), the RustFS chart 1.0.7 (with its
sha256), the RustFS, busybox, Kafbat (v1.5.1), OTel collector
(0.149.0) and base images (all by digest), the own image versions
(`LAKE_MAINT_VERSION`, `KCAT_VERSION`), the tunables and
`SOLACE_TESTED_VERSION` (a preflight hint). Two pins live elsewhere:
the lake-maint wheels with their hashes (linux/arm64) in
`images/lake-maint/requirements.txt` and the solacebroker provider in
`terraform/provider.tf`. `KCAT_VERSION` names an Alpine package
release; an Alpine branch keeps only the newest release, so when a
fresh build cannot find it, set `KCAT_VERSION` in `defaults.env` to
the release the Alpine mirror offers.

A re-run works offline: the RustFS chart is pulled once, verified
against `RUSTFS_CHART_SHA256` and cached in `.cache/` (gitignored);
the Nisshi image comes from the lab mirror once it is copied there;
the own images come from the lab registry when the local copy is gone
(a rebuild would need PyPI and the Alpine mirror); and when
`terraform init` cannot reach the registry, Terraform uses the
provider already installed in `terraform/.terraform` (warning). Not
offline: the first start after a purge (the purge removes that
provider), a missing mirror tag (ghcr.io), the first floor check
(github.com) and `NISSHI_CHANNEL=release` (github.com at every
start). The third-party images (RustFS, busybox, Kafbat, the OTel
collector, the base images of a rebuild) come from the node's image
cache; a node without them needs Docker Hub and ghcr.io.

### Nisshi Image Pin

No Nisshi release contains the per-topic lake gate (#1295, commit
`2c5253b`), which `nisshi.schema.validation=false` needs to keep a
raw topic out of the lake; without it every raw topic fails with
UNKNOWN_SERVER_ERROR. So the broker runs a main build pinned by
digest in `defaults.env` (owner decision D7 as amended 2026-12-02):

- `NISSHI_CHANNEL=edge` -- the pinned build: `NISSHI_PIN_DIGEST` (the
  ghcr index digest, today `sha256:d9fc5cf9...`) and
  `NISSHI_PIN_REVISION` (today `77c6ca2`, v0.8.2-131-g77c6ca2)
- `NISSHI_RELEASE_FLOOR` -- `2c5253b` (#1295); every build must
  contain it
- A main build still reports 0.8.2: a build is its digest and its
  revision. The start summary and `status.sh` show
  `<channel> rev <revision> <digest> (<source>)`.

On every start `scripts/pin-images.sh` (step 3):

1. Mirror: copies the verified ghcr index to
   `registry.solace.lab/ssk/nisshi:edge-<revision 12>` with
   `docker buildx imagetools create` (same bytes, same digest) and
   checks the revision annotation of the copy. The copy runs only
   after the guards 2 to 4 pass. A mirror tag with another digest is
   accepted only with the same child manifests and platforms. A failed
   copy gives a WARNING and the pod pulls from ghcr.io; no verified
   source stops the run. A lab registry that cannot be read (down, or
   401 without a `docker login`) fails `--check` (preflight `[FAIL]`),
   because step 3 also pushes lake-maint and kcat there.
2. Revision guard: the deployed revision (pod template annotation
   `ssk.solace.lab/nisshi-revision` of `sts/nisshi`, else
   `.rendered/images.env` of the last start) must be an ancestor of
   the pin. An older build, another branch or a deployment without a
   revision (0.8.2, two-role layout) stops the run unless
   `--allow-nisshi-downgrade`. Git offline without the commits in the
   cache: a WARNING.
3. Release floor: the build must contain `NISSHI_RELEASE_FLOOR`; a
   positive result is cached in `.cache/nisshi-pin-verified`; offline
   and not cached: a WARNING.
4. PostgreSQL guard (revision changed, database `nisshi` present):
   the `nisshi_schema_version` row must equal the schema version of
   the build, because main has no in-place migration (a database with
   an older version refuses to start). Otherwise the run stops:
   `./stop.sh --purge` (drops database `nisshi`) is needed. Postgres
   down: a WARNING.
5. Writes `.rendered/images.env` (channel, revision, digest, mirror
   digest, image, source; mode 600).

Git runs on a bare partial clone `.cache/nisshi.git` (about 4 MB,
fetched from github.com once). Registry reads time out after 60 s,
the copy after 900 s.

```bash
./scripts/pin-images.sh --check          # read-only; exit 0 = image and registry OK
./scripts/pin-images.sh --propose-edge   # vet ghcr :edge, print new pin lines
```

`--check` copies nothing and writes only to `.cache/`; preflight
step 12 runs it. The pin changes only through the propose step:
`--propose-edge` checks that ghcr `:edge` descends from the pin and
contains the floor, compares the PostgreSQL schema of both builds and
of the live database (`PURGE NEEDED` warnings), lists the commits
since the pin with BREAKING marks and prints `NISSHI_PIN_DIGEST=` and
`NISSHI_PIN_REVISION=` for `defaults.env`. It never edits
`defaults.env` and never copies an image; the owner commits the two
lines. `:edge` moves at 06:17 and 18:17 UTC. A rebuild of the pinned
commit (same revision, new digest) is proposed only when the mirror
tag already holds that rebuild (a trial pin copied it), or when the
pinned build is gone from ghcr.io and the mirror tag is missing.
Otherwise nothing is proposed while the mirror tag or ghcr.io still
holds the pinned build; a WARNING then names a mirror tag that
`start.sh` would refuse, or a registry that cannot be read. In every
other case `--propose-edge` stops: on a mirror tag with another build
or no image index (remove it, then re-run), on a pinned digest that
is no image index (check `NISSHI_PIN_DIGEST`), or when a registry
cannot be read and so it stays open whether the pinned build is still
there. It never answers "nothing to propose" for a pin whose digest
and revision name different builds (a typo in a trial pin): it stops,
as `start.sh` does.

Exit path to releases: once a release tag contains the floor, set
`NISSHI_CHANNEL=release`; `pin-images.sh` then takes the newest
`vX.Y.Z` that contains the floor and has a published image (a tag
whose release run has not published yet is skipped with a WARNING)
and pins its digest at deploy time. When ghcr.io does not serve that
image, a mirror copy with the revision of the tag is used (a
WARNING). Without such a copy the tag is skipped only when both
registries answer that the image is missing; any other answer (a
read error, no image index, a mirror copy of another revision) stops
the run with "release vX.Y.Z cannot be verified: ...".
Until a release tag contains the floor, `NISSHI_CHANNEL=release`
stops with "no release contains NISSHI_RELEASE_FLOOR ... yet; keep
NISSHI_CHANNEL=edge"; while the tags that contain it have no image
yet, it stops with "no release that contains NISSHI_RELEASE_FLOOR
... has an image yet; keep NISSHI_CHANNEL=edge".

### Terraform

The root `terraform/` has no tfvars file. The `tf` wrapper in
`scripts/lib.sh` reads `solace_1_url`, `solace_1_username` and
`solace_1_password` at runtime from
`event-mesh-deployment/terraform/terraform.tfvars` and passes them,
with `SSK_SMOKE_PASSWORD`, as `TF_VAR_*`. It refuses `-json`, `-out`,
`console` and `state pull`, and keeps the state files at mode 600.

- **solace_1_url** -- SEMP URL of solace-1
- **solace_1_username**, **solace_1_password** -- SEMP admin
  (sensitive)
- **ssk_smoke_password** -- 48 hex characters (sensitive)

## Smoke Test

`scripts/smoke.sh` runs at the end of every `start.sh` (and alone).
It proves both bridge directions, the lake (raw topics stay out of
it) and the schema guard, then removes what it created. Shape of the
report (`<t>` and `<n>` are the values of the run):

```text
== Smoke test (run r<UTC time>-<hex>)
   Solace -> Kafka    OK   1 record on ssk.smoke.in.v1 in <t> s
   Kafka -> Solace    OK   1 message(s) in queue ssk.smoke.out in <t> s
   Lake (Delta)       OK   commit v<n> on s3://lake/nisshi.ssk.smoke.lake.v1 in <t> s; raw topics not in the lake
   Schema guard       OK   produce on ssk.smoke.noschema.v1 refused (UNKNOWN_SERVER_ERROR, TopicWithoutSchema in the broker log)
   Cleanup            OK   1 receiver, 1 topic binding, 1 queue binding, 2 queues, 2 topics, <n> consumer groups removed
   NOTE: the guaranteed smoke messages were also copied by DMR into q on
         solace-2 (VPN default, decision 2); they stay until consumed.
```

The two guaranteed smoke messages are also copied by DMR into queue
`q` on solace-2 and stay there until consumed. The raw topics
`ssk.smoke.in.v1` and `ssk.smoke.out.v1`
(`nisshi.schema.validation=false`) are recreated on every run and
never reach the lake. The lake topic `ssk.smoke.lake.v1` and its Delta
table are kept: deleting the table would break the cached table
handle of `nisshi` until a restart. The Job `ssk-smoke-lake-check`
(`lake-maint wait-commit --expect-absent`) waits up to 120 s, counted
from its baseline (read before the produce; `smoke.sh` gives the Job
150 s), for a new Delta WRITE commit and then checks that the raw
topics have no Delta table. The schema guard creates
`ssk.smoke.noschema.v1` without flag and schema, expects exit 4 with
UNKNOWN_SERVER_ERROR and the `TopicWithoutSchema` line in the log of
`nisshi-0`, then deletes it. A
produce that answers REQUEST_TIMED_OUT or gets no answer in time is
never retried; the queue count or the Delta commit decides. The Job
`ssk-smoke-groups` removes the consumer groups `ssk-smoke-*` of the
smoke receiver; a group still in use after 30 s is kept with a
warning and removed by the next run. Flags: `--skip-lake` (skips the
lake and the schema guard), `--keep` (leaves all objects, consumer
groups included, for debugging). Any FAIL row makes the exit code 1.

## Accessing the Broker

- Kafbat UI: `https://kafka.solace.lab` (read-only, no login)
- kcat in the cluster (there is no Kafka path from the Mac):

```bash
kubectl -n ssk-solace-lab exec deploy/kcat -- kcat -b nisshi:9092 -L
kubectl -n ssk-solace-lab exec deploy/kcat -- \
  kcat -C -b nisshi:9092 -t ssk.smoke.lake.v1 -e
```

- Topics with the Nisshi CLI inside the broker pod (topic commands
  default to `tcp://127.0.0.1:9092`; `cat produce` needs
  `--broker tcp://127.0.0.1:9092`, it defaults to the advertised
  address):

```bash
kubectl -n ssk-solace-lab exec nisshi-0 -- /nisshi topic list
```

- Delta tables with DuckDB on the Mac through a port-forward:

```bash
kubectl -n ssk-solace-lab port-forward --address 127.0.0.1 \
  svc/rustfs-svc 19000:9000
```

```sql
CREATE SECRET lake (TYPE s3, KEY_ID '<RUSTFS_ACCESS_KEY>',
  SECRET '<RUSTFS_SECRET_KEY>', ENDPOINT '127.0.0.1:19000',
  URL_STYLE 'path', USE_SSL false, REGION 'us-east-1');
SELECT * FROM delta_scan('s3://lake/nisshi.ssk.smoke.lake.v1');
```

The DuckDB CLI records typed statements in `~/.duckdb_history`, keys
included: put the `CREATE SECRET` statement in a file outside the
repository (for example in your home directory, mode 600) and run it
with `.read <file>`, or remove those lines from the history.

- RustFS console: `https://lake.solace.lab/rustfs/console/` (the
  RustFS keys from `.env`; the same host also answers S3 and admin
  API calls signed with those keys)
- Grafana: `https://monitoring.solace.lab`, folder `SSK`, dashboard
  "SSK - Nisshi"

## Recovery

- After an event-mesh stop/start: run `./start.sh` again. When the
  sender `to-nisshi` is gone from solace-1, the old Terraform state
  is copied to `state-archive/` and the objects are created again.
  When the demo is installed, run `./start.sh --with-demo` instead,
  so its broker objects are restored as well (`start.sh` warns).
- `start.sh` refuses to create a Solace object that already exists
  in VPN `default` but is not in the SSK state under that name (the
  provider would adopt and overwrite it); rename it in `names.yaml`.
  Import it only when it is an SSK leftover (for example after a
  lost state): `./stop.sh` deletes every object in the SSK state.
- Postgres down means broker down: `nisshi-0` starts only when the
  container `postgres` answers, and while it is down the Solace
  bridge (the queues of the sender `to-nisshi` spool in VPN
  `default`) and the lake stop too. After a Rancher Desktop restart:
  start the compose containers by hand if needed
  (`docker start solace-1 solace-2`); preflight starts `postgres`
  itself. Then `./start.sh`; it restarts a `nisshi-0` that waits out
  a CrashLoopBackOff instead of waiting for it.
- Legacy two-role layout (`nisshi-lake` still deployed): preflight
  fails; run `./stop.sh` (keeps the data) or `./stop.sh --purge`. The
  revision guard refuses a deployment without revision (0.8.2): purge
  first, or accept it with `--allow-nisshi-downgrade`.
- `pin-images.sh` stops on a PostgreSQL schema mismatch between the
  build and database `nisshi`: `./stop.sh --purge` (drops every Kafka
  record), or keep the old pin.
- `start.sh` and `stop.sh` stop with "cannot read the SSK Terraform
  state" when `terraform/terraform.tfstate` cannot be read, or is
  empty or missing while `terraform.tfstate.backup` lists objects (a
  cut-off rewrite or a deleted file) or cannot be read itself.
  Nothing is destroyed. Fix the permissions of the named file (or of
  `terraform/`); or, when the backup (the state before the last
  Terraform run) lists the SSK objects, move the damaged state into
  `state-archive/` and copy the backup in its place; then re-run.
  When neither file is usable, move both into `state-archive/` and
  run `./start.sh`: the adoption guard (see above) stops at each SSK
  object still on solace-1, which is then a leftover to import. Do
  not run `./stop.sh` first: without a state it destroys nothing and
  leaves those objects. `state-archive/` is gitignored (a state holds
  the smoke password); create it with `mkdir -p -m 700 state-archive`
  and give each file a dated name, for example
  `state-archive/20261203T1200Z-damaged.tfstate`.
- `NISSHI_VERSION` in an old `.env` stops every script: remove the
  line (the build is pinned in `defaults.env`).
- A produce that answers REQUEST_TIMED_OUT may still be stored (a
  slow lake write, for example the first one after a restart): check
  the Delta WRITE commit or the offsets, never retry blindly.
- A StatefulSet rollout stuck behind a crashing `nisshi-0`: delete
  the pod once (`kubectl -n ssk-solace-lab delete pod nisshi-0`),
  gracefully, never with `--force`.

## Lab Safety Rules

- Never `docker container prune`, `volume prune` or `system prune`.
- The compose project `postgres` only via `docker exec` and
  `docker start`; never `compose up`, `down` or a recreate.
- Never recreate solace-1 or solace-2 or change their service
  definitions in the compose file; never call
  `event-mesh-deployment/start.sh` from here.
- Namespaces `mi-solace-lab` and `sam-*` are never touched.
- In VPN `default` only SSK objects from `names.yaml`; never VPN
  attributes, the profiles and users `default` and `trace`,
  telemetry, DMR or queue `q` on solace-2.
- Never force-delete `nisshi-0`: a forced delete can run two writers
  on the same Delta tables and PostgreSQL data.
- Docker always with `DOCKER_HOST=unix://$HOME/.rd/docker.sock`.
- SEMP credentials are read at runtime from the event-mesh tfvars,
  never copied, printed or committed.
- Generated secrets live only in gitignored files: `.env`, and for
  `SSK_SMOKE_PASSWORD` also the Terraform state files
  (`terraform/*.tfstate*`) and their copies in `state-archive/`. At
  runtime they sit in the Secrets `rustfs-root` and `nisshi-pg`, in
  the role `nisshi` of the lab Postgres and in the client username
  `ssk-smoke` on solace-1. Never force-add these files.

## Directory Structure

```text
ssk-deployment/
  start.sh                  one click, idempotent
  stop.sh                   teardown (--purge, --with-demo, --dry-run)
  status.sh                 read-only status
  preflight.sh              checks, called by start.sh
  defaults.env              pins and tunables (tracked, no secrets)
  .env.example              generated secrets and overrides
  names.yaml                the SSK name list (cleanup scope)
  scripts/
    lib.sh                  shared helpers
    pin-images.sh           Nisshi digest pin: mirror copy, revision/floor/schema guards
    build-images.sh         build/push lake-maint and kcat
    postgres-init.sh        database and role nisshi
    hosts.sh                /etc/hosts line
    smoke.sh                end-to-end smoke test
    solace-cleanup.sh       runtime SEMP cleanup by name list
  terraform/                SSK objects in VPN default (own state)
  k8s/                      manifests, rendered into .rendered/k8s/
    schemas/                JSON schemas of lake topics
    dashboards/             Grafana dashboard
    smoke/                  smoke Job templates (lake check, groups)
  helm/rustfs-values.yaml   RustFS chart values
  images/lake-maint/        own image: Delta maintenance, smoke helpers
  images/kcat/              own image: kcat toolbox
  spikes/g0/                Gate 0 spike list
```

Generated and gitignored: `.env`, `.rendered/` (rendered manifests,
`images.env`, `built-images.env`), `.cache/` (RustFS chart,
`nisshi.git`, `nisshi-pin-verified`; disposable), `state-archive/`,
and in `terraform/` the state, its backup, `.terraform/` and the lock
file.

## Status

First deployed 2026-12-02 with two Nisshi roles on release 0.8.2: a
bridge broker `nisshi` on the S3 storage engine and a lake broker
`nisshi-lake` on PostgreSQL. The same day the owner amended decisions
D3, D7 and D8: the two-role lab was purged, and the folder switched to
one broker on a digest-pinned main build.

Measured on the first single-role run (2026-12-02, Rancher Desktop):

- fresh `./start.sh` after the purge: 4 min 40 s; a second run
  changed nothing (no pod restart, Terraform: no changes)
- smoke: Solace to Kafka 0.8 to 1.0 s, Kafka to Solace 7.2 to 7.3 s,
  new Delta WRITE commit after about 5 s (flush and commit in the
  broker: 14 ms)
- memory: `nisshi-0` 54 to 147 MiB (CPU at most 11m), Kafbat 362 to
  518 MiB (limit 768Mi), RustFS 118 to 224 MiB, otel-collector 116
  to 255 MiB (limit 256Mi; 97 MiB 17 h after a start, no restart)
- the mirror copy keeps the digest of the pin; Kafbat v1.5.1 works
  with the main build; one lake-maint run: 5 s
- the first Prometheus scrape of a new ServiceMonitor comes about
  3 min after the apply, so the dashboard is empty until then

Demo-only values -- not for production: plaintext Kafka without
authentication, Kafbat without login, the RustFS root keys as the
only credential of every client and of the console, S3 and admin API
at `lake.solace.lab`, one broker replica, an unreleased Nisshi main
build pinned by digest.

## Attribution

`k8s/dashboards/ssk-nisshi.json` is adapted from the upstream Nisshi
dashboard `etc/grafana/dashboards/home.json` (repository
`https://github.com/nisshi-io/nisshi`, revision 77c6ca2); its text
panel lists the changes. Nisshi, Copyright 2024-2026 The Nisshi
Authors. This product includes software developed by The Nisshi
Authors (`https://github.com/nisshi-io/solace-nisshi`). Licensed under
the Apache License, Version 2.0
(`https://www.apache.org/licenses/LICENSE-2.0`).
