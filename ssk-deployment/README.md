# SSK Deployment

One-click infrastructure for SSK: Nisshi, Solace's open-source broker
with the Apache Kafka API, connected to the Solace event mesh of
`event-mesh-deployment` through its own Message VPN `ssk` on solace-2.
This folder holds the infrastructure only: `./start.sh` deploys it on
top of the [prerequisites](#prerequisites), and `./stop.sh` removes
everything that `start.sh` created, data included.

## Architecture Overview

```text
 Mac browser, through ingress-nginx (TLS with the lab CA):
   https://kafka.solace.lab                -> Kafbat UI (read-only)
   https://lake.solace.lab/rustfs/console/ -> RustFS console
 solace-2, VPN ssk                 ssk (StatefulSet, pod ssk-0,
   Kafka sender to-ssk ----------> namespace ssk-solace-lab):
   Kafka receiver from-ssk <------ 10.43.0.92:9092, Kafka cluster ssk,
                                   plaintext, no authentication
 ssk  Kafka log of every topic --> lab-postgres -> 172.17.0.1:5432
                                   (compose container postgres, DB ssk)
      lake topics --> Delta writer --> RustFS S3 (rustfs-svc), bucket lake
 lake-maint CronJob (VACUUM, checkpoint) --> bucket lake
 metrics  OTLP -> 172.17.0.1:4318 (otel-collector of the event mesh)
          -> lab Prometheus -> Grafana dashboard "SSK"
```

## Components

- **ssk**: the only broker (StatefulSet `ssk`, pod `ssk-0`, Service
  `ssk` at the fixed ClusterIP `10.43.0.92`, also the advertised
  listener); it carries the Solace bridge and writes the lake, so a
  restart interrupts both. Image: the latest published Nisshi main
  build (`ghcr.io/nisshi-io/solace-nisshi:edge`), copied to
  `registry.solace.lab/ssk/ssk` and deployed by digest; no Nisshi
  release has the per-topic lake gate yet (upstream #1295), without
  which a raw topic fails every produce.
- **rustfs**: RustFS 1.0.7 (Helm chart, standalone), Service
  `rustfs-svc` (S3 9000, console 9001), volume `rustfs-data` (20Gi),
  bucket `lake`, the documented default login `rustfsadmin` /
  `rustfsadmin` (Secret `rustfs-secret`; RustFS cannot turn it off)
- **kafka-ui**: Kafbat UI v1.5.1, always on, read-only, no login; with
  Nisshi it shows no topic sizes, broker version "Unknown", no ACL tab.
- **kcat**: the toolbox pod `deploy/kcat` (own image `ssk/kcat`)
- **lake-maint**: CronJob (own image `ssk/lake-maint`), every 30
  minutes (UTC): VACUUM (files removed more than 1 h ago), checkpoint
  and log cleanup of the Delta table of every lake topic. The broker's
  sweep compacts and Z-orders the tables it has written since its start
  (others keep their small files until their next write) but never
  vacuums; lake-maint never compacts (a second compactor can duplicate
  rows). A run lasts seconds: between runs no lake-maint pod runs (the
  pod of the last run shows `Completed`).
- **VPN `ssk`** on solace-2, from the Terraform root `terraform/` (local
  state there): basic authentication (internal), spool quota 1000 MB,
  DMR and the AMQP, MQTT and REST listeners off; queues
  `#DEAD_MSG_QUEUE` and `smoke`, Kafka sender `to-ssk` and Kafka
  receiver `from-ssk` (the loop of the [smoke test](#smoke-test)). No
  client can log in, so only the Kafka bridge moves messages in it.
  `./stop.sh` deletes the whole VPN, also objects that you add to it.

## Topic Contract

Every topic on `ssk` is created explicitly with its configs:
auto-creation is off (an auto-created topic has no configs and fails
every produce), and the broker has no setting for a broker-wide
default of the `nisshi.*` keys or of retention.

- **Raw topics** (targets and sources of the Solace Kafka bridge):
  `--partitions 1`, `nisshi.schema.validation=false`, an explicit
  `retention.ms`, no schema file. Records stay byte-exact and never
  reach the lake.
- **Lake topics**: a schema file `k8s/schemas/<topic>.json`,
  `nisshi.lake.z_order=<column>` (a non-empty, non-partition column)
  and an explicit `retention.ms`. Records are validated and also
  written to `s3://lake/ssk.<topic>` inside the produce transaction (a
  failed lake write rolls the produce back); a schema violation
  answers INVALID_RECORD (87) for the whole batch.
- **Compacted topics**: a lake topic plus `cleanup.policy=compact`; the
  next sweep keeps the newest record per non-null key.

`start.sh` creates the smoke topics so: raw `smoke.in.v1` and
`smoke.out.v1`, lake `smoke.lake.v1` (Z-order `key`), retention 1 h.
More (the CLI defaults to 3 partitions and refuses an existing topic):

```bash
kubectl -n ssk-solace-lab exec ssk-0 -- /nisshi topic create <topic> \
  --partitions 1 --config nisshi.schema.validation=false \
  --config retention.ms=<ms>                        # a raw topic
# a lake topic: first add k8s/schemas/<topic>.json and run ./start.sh
# (it restarts ssk-0 with the new schema; the Solace bridge pauses)
kubectl -n ssk-solace-lab exec ssk-0 -- /nisshi topic create <topic> \
  --partitions 1 --config nisshi.lake.z_order=<column> \
  --config retention.ms=<ms>
```

- A topic with neither the flag nor a schema file is created, but
  every produce fails with UNKNOWN_SERVER_ERROR (-1; librdkafka says
  "Unknown broker error"); the reason `TopicWithoutSchema` is only in
  the broker log (`kubectl -n ssk-solace-lab logs ssk-0 -c ssk`).
- Without `retention.ms` PostgreSQL deletes records after 7 days;
  retention and DeleteRecords never touch the Delta table. Never delete
  a Delta table by hand (RustFS console or S3 API): the broker's cached
  handle of it stays broken until `ssk-0` restarts.
- A lake topic without `nisshi.lake.z_order` stops the broker's sweep
  at its table ("Z-order requires at least one column"), so later
  tables get no OPTIMIZE.
- Never `nisshi.lake.sink=true` on a topic read through Kafka (a fetch
  returns nothing), never `nisshi.schema.validation=false` on a lake
  topic (it keeps the records out of the lake, unvalidated).
- Configs change only through IncrementalAlterConfigs of a Kafka admin
  client (not the CLI); `nisshi.lake.z_order` is cached until a restart.
- Lake rows are at-least-once, without an offset column. Arrow types
  come from the record values, not the schema: mixed types in one batch,
  or a type change after the first batch, fail the produce with
  UNKNOWN_SERVER_ERROR.

## Prerequisites

- `event-mesh-deployment` running: `solace_2_url`, `solace_2_username`
  and `solace_2_password` in its `terraform/terraform.tfvars` (read at
  runtime, never copied), SEMP of solace-2 reachable and two free Kafka
  bridges on solace-2 (it allows 10 senders plus receivers over all
  VPNs). Its OTel collector `otel-collector` is needed for metrics only.
- `solace-lab-infrastructure`
  (<https://github.com/martensa/solace-lab-infrastructure>): NGINX
  Ingress, cert-manager with the lab CA, trust-manager, Kyverno and the
  registry `registry.solace.lab`; its monitoring stack is optional.
- Rancher Desktop on an arm64 Mac (the lake-maint wheels are locked for
  linux/arm64), kube context `rancher-desktop`, StorageClass
  `local-path`. A first start needs 2 GiB available memory and 25 GiB
  free disk on the node; the ClusterIP `10.43.0.92` and the hosts
  `kafka.solace.lab` and `lake.solace.lab` must be free.
- The lab Postgres, managed outside this repo (here the compose project
  in `~/docker-compose/postgres`): a container `postgres` (tested with
  PostgreSQL 18), port 5432 on the docker0 gateway `172.17.0.1`, the
  superuser `postgres` through `docker exec` without a password,
  password logins over TCP (the image default) and `SSK_POOL_MAX_SIZE`
  plus 10 free connections. `start.sh` starts it but never creates it.
- CLIs: docker with buildx, kubectl, helm (tested with v4), terraform
  (1.5 or later), jq, curl, openssl, python3, GNU envsubst (gettext),
  shasum and timeout; `docker login registry.solace.lab` once.
- Network: ghcr.io, `charts.rustfs.com` and `registry.terraform.io` on
  every start; offline, a running deployment keeps its broker build, its
  RustFS release (same chart version and image in `defaults.env`) and
  the installed provider, each with a WARNING. Docker Hub, PyPI and the
  Alpine mirror for missing images, and `github.com` (the provider) on
  the first start and after every `./stop.sh`.
- The `/etc/hosts` line (`start.sh` adds it, see [Start](#start)):

```text
127.0.0.1 kafka.solace.lab lake.solace.lab # ssk-deployment
```

## Start

```bash
./start.sh
```

Run the scripts as your own user in a terminal: they refuse root (for
example `sudo ./start.sh`) and call sudo, which asks for your password,
only for the `/etc/hosts` line. Without a terminal on stdin and stdout
(also behind a pipe such as `| tee`) they print that command instead,
and `./stop.sh` then lists the line under "Left over".

`start.sh` takes no arguments (`-h` prints the usage) and is
idempotent: it is the recovery after a partial failure or a Rancher
Desktop restart, and a re-run restarts nothing unless `edge` carries a
new main revision, a schema file changed or a value in `defaults.env`
changed (a new revision, a schema or a broker tunable rolls `ssk-0`,
which pauses the Solace bridge and the lake). Only one `start.sh`,
`stop.sh` or `scripts/smoke.sh` runs at a time.

1. **Environment**: the CLIs, the kube context, `defaults.env`.
2. **Preflight**: read-only checks, each failure with its fix; it may
   start a stopped `postgres` and add the `/etc/hosts` line.
3. **Images**: the newest `edge` build copied by digest to the lab
   registry; `lake-maint` and `kcat` built only when missing.
4. **Namespace** `ssk-solace-lab`, admission dry run of all manifests.
5. **Postgres**: Secret `ssk-pg`, role and database `ssk`.
6. **RustFS**: Helm chart (sha256 checked; without the chart host a
   deployed release of the same chart version and image stays), bucket
   `lake`, console.
7. **Broker** `ssk`: rollout up to 180 s; a new build that does not
   become Ready makes way for the previous build again
   ([Troubleshooting](#troubleshooting)).
8. **Smoke topics**, each created when missing.
9. **Kafbat UI, kcat, lake-maint, dashboard**.
10. **Solace**: `terraform apply`, then up to 60 s for the Kafka bridge.
11. **Smoke test**: a failure fails the run.
12. **lake-maint**: one run now (Job `lake-maint-start`, up to 300 s).
13. **Registry tidy**: superseded tags of the three `ssk/*` repositories.
14. **Summary**: the broker build (revision, index digest, creation
    date), the endpoints, the lake-maint result and every WARNING.

Exit 0 when everything is deployed and the smoke test passed, else 1;
timeouts in step 9 and failures in steps 12 and 13 are WARNINGs.

## Stop

```bash
./stop.sh
```

`stop.sh` takes no arguments and removes everything that `start.sh`
created, data included, by fixed names (no `terraform destroy`), so it
also works after a failed start or with a lost Terraform state, and a
re-run is always safe. It never forces a Kubernetes or docker delete,
never prunes and never touches other namespaces, VPNs or the event mesh.

1. **Environment**: the CLIs, the kube context, `defaults.env`; without
   them it exits 1 before any change. Later steps go on after a failure.
2. **Solace**: deletes VPN `ssk` through SEMP, bottom-up: each Kafka
   receiver (disable, delete its topic bindings, delete), each Kafka
   sender (delete its queue bindings, delete), each queue and topic
   endpoint, then the VPN (disable, delete). The local Terraform files
   go once the VPN is gone.
3. **Kubernetes**: `helm uninstall rustfs`, the namespace with all in
   it, then the RustFS volume with its host directory.
4. **Postgres**: drops the database (`WITH (FORCE)`, which ends its open
   sessions) and the role `ssk`; a stopped container `postgres` is started
   first and stays running.
5. **Registry**: every tag of `ssk/ssk`, `ssk/lake-maint` and `ssk/kcat`.
6. **Local docker**: the exited containers of the namespace, the build
   records of the own images, and the images of
   `registry.solace.lab/ssk/*`, `rustfs/rustfs` and
   `ghcr.io/kafbat/kafka-ui`, chosen by name in any tag or digest, unless
   a container outside the namespace uses one; build cache and base
   images stay.
7. **/etc/hosts**: removes the `# ssk-deployment` line with sudo.
8. **Final check**: "Removed", "Kept on purpose", "Not removable by
   SSK", "Notes", then "Nothing left: SSK is removed." (exit 0) or
   "Left over" with a fix for each item (exit 1).

Most "Left over" items come from a missing piece: SEMP of solace-2, the
container `postgres` (its volume `postgres_postgresql` may still hold
the database), the registry login, the docker daemon or a terminal for
sudo. Follow the fix of each item, then run `./stop.sh` again.

The registry API cannot delete blobs or repository names: the blobs of
`ssk/*` stay until the registry owner runs a plain garbage collect
(never `--delete-untagged`; the lab registry caches blob descriptors in
memory, so restart it afterwards), and the three repository names stay
in the catalog (`/v2/_catalog`) for good.
Untagged manifests of a cut-off copy or push, or of a tag pushed again
with another build, stay too: no tag leads to them, so `stop.sh` cannot
see them, and a plain garbage collect keeps them.

## Configuration

`defaults.env` (tracked, no secrets) holds every setting as a
`KEY=value` line; a missing or empty key stops the scripts.

- `SSK_SOURCE_REPO`, `SSK_SOURCE_TAG`: the broker build,
  `ghcr.io/nisshi-io/solace-nisshi:edge` (the only upstream tag that
  follows main; `latest` is release 0.8.2, without the lake gate)
- `RUSTFS_*`, `BUSYBOX_IMAGE_*`, `KAFBAT_IMAGE`: third-party versions
  (images by digest, the chart by sha256). `./stop.sh` removes the local RustFS
  and Kafbat images in any version, so change those repositories only after it.
- `REGISTRY`, `LAKE_MAINT_VERSION`, `KCAT_VERSION` (an Alpine package
  release), `PYTHON_BASE_IMAGE`, `ALPINE_BASE_IMAGE`: the own images,
  tagged `<version>-<hash of their sources>`
- `SSK_MAINTENANCE_INTERVAL` (`1h`, unit `s`, `m`, `h` or `d`, at most
  365d): the broker's sweep (retention, compaction, Delta compact, Z-order)
- `SSK_POOL_MAX_SIZE` (`16`, 2 to 262143): the PostgreSQL pool
- `SSK_PRODUCE_DECODED_BYTES` (256 MiB, 16 MiB to 4 GiB, a WARNING
  above 768 MiB with the pod limit 1Gi): the decoded produce budget
- `LAKE_MAINT_SCHEDULE` (`*/30 * * * *`, UTC): the lake-maint CronJob
- `SOLACE_TESTED_VERSION`: the tested solace-2 version (a hint only)

Pinned elsewhere: the lake-maint wheels with hashes in
`images/lake-maint/requirements.txt`, the solacebroker provider in
`terraform/provider.tf`. The only generated secret, the password of the
Postgres role `ssk`, lives only in the Secret `ssk-pg`.

## Smoke Test

`scripts/smoke.sh` runs at the end of every `start.sh`, and alone on a
started deployment:

- **Bridge loop**: a record with the run id on `smoke.in.v1` ->
  receiver `from-ssk` -> Solace topic `smoke/v1` -> queue `smoke` ->
  sender `to-ssk` -> `smoke.out.v1`, where kcat must find it in 90 s.
- **Lake**: a record on `smoke.lake.v1` must give a new Delta WRITE
  commit on `s3://lake/ssk.smoke.lake.v1` within 120 s (Job
  `ssk-smoke-lake-check`), and the raw topics must have no Delta table.

It prints one line per check, `OK` or `FAIL` with the time or the
reason, and read-only diagnostics for a failed check; exit 0 when both
pass, else 1. A run adds one record per smoke topic and one Delta row,
changes no configuration and never retries a produce without a clear
answer (it may still be stored; the later check decides).

## Accessing the Broker

Kafka in the cluster: `ssk.ssk-solace-lab.svc.cluster.local:9092` or
`10.43.0.92:9092`; from the Mac only through the Kafbat UI or the pods.

```bash
kubectl -n ssk-solace-lab exec deploy/kcat -- kcat -b ssk:9092 -L
kubectl -n ssk-solace-lab exec deploy/kcat -- \
  kcat -C -b ssk:9092 -t smoke.lake.v1 -o beginning -e
# the Nisshi CLI (cat produce needs --broker tcp://127.0.0.1:9092)
kubectl -n ssk-solace-lab exec ssk-0 -- /nisshi topic list
# the S3 API of RustFS at 127.0.0.1:19000 on the Mac, for DuckDB
kubectl -n ssk-solace-lab port-forward --address 127.0.0.1 \
  svc/rustfs-svc 19000:9000
```

```sql
CREATE SECRET lake (TYPE s3, KEY_ID 'rustfsadmin',
  SECRET 'rustfsadmin', ENDPOINT '127.0.0.1:19000',
  URL_STYLE 'path', USE_SSL false, REGION 'us-east-1');
SELECT * FROM delta_scan('s3://lake/ssk.smoke.lake.v1');
```

Grafana: `https://monitoring.solace.lab/d/ssk` (dashboard "SSK": the
broker metrics, plus the memory and restarts of pod `ssk-0`).
Solace: PubSub+ Manager of solace-2 at `http://localhost:8090`, Message
VPN `ssk`, with the admin login of the event mesh.

## Lab-Only Trade-offs

- RustFS: the documented default login is the only credential, and
  `https://lake.solace.lab` serves the console, the S3 API and the admin
  API with it (RustFS 1.0.7 serves both APIs on the console listener).
- Kafka: plaintext without authentication, in the cluster and from
  solace-2; anyone who reaches the Kafbat UI can read messages.
- LAN: Rancher Desktop forwards port 443 on all Mac interfaces, so
  anyone on the LAN reaches both hosts, without a DNS entry (for
  example `curl --resolve`); on a shared network turn on the macOS
  firewall.
- One broker replica, its Kafka log in a shared lab Postgres, and an
  unreleased Nisshi main build that can change with every start.

## Troubleshooting

Most messages name their fix; after it, re-run the script.

- **"the latest main build cannot open the existing database ssk"**: a
  newer `edge` build refuses the database of an older build (no in-place
  migration), or the reverse after an upstream revert. The previous
  build (that of the Ready `ssk-0`, else the one in the StatefulSet)
  runs again with the data and the start exits 1; every later start
  tries the new build again (the bridge pauses twice).
  `./stop.sh && ./start.sh` moves on and deletes the data. Without a
  previous build (for example after a Ctrl-C in step 7) the message ends
  with "run ./stop.sh && ./start.sh (this deletes the data)" and `ssk-0`
  stays down. When the way back fails, the message says so and names the
  build in the StatefulSet: re-run `./start.sh` first, it brings the
  previous build back with the data while the StatefulSet holds it.
- **"the latest main build ... did not become Ready within 180 s"**: the
  new `edge` build crashes, hangs or exceeds its memory limit (the
  reason in brackets, the log above if the container wrote one). The
  previous build runs again with the data and the start exits 1; every
  later start tries the latest build again, until upstream publishes a
  newer `edge` build.
- **"cannot read the broker image"** (a first start, also after
  `./stop.sh`) or the WARNING "could not check the latest main build"
  (a running deployment keeps its build): the reason follows the image
  name. For "access denied" an old ghcr.io login can be the cause:
  `docker logout ghcr.io`, then re-run. The full error:
  `docker buildx imagetools inspect ghcr.io/nisshi-io/solace-nisshi:edge`
- **A preflight failure**: its `fix:` line names the action, for
  example `docker login registry.solace.lab`, starting the event-mesh
  brokers ([Lab Safety Rules](#lab-safety-rules)), freeing Kafka bridges
  in other VPNs, or restarting Rancher Desktop for a clock that is off.
- **No metrics in Grafana**: the event-mesh collector `otel-collector`
  is stopped (also after a Rancher Desktop restart; the preflight warns).
  SSK never starts it: `docker start otel-collector` (event-mesh side);
  the metrics of the time without it are lost.
- **"VPN ssk exists on solace-2, but the local Terraform state does not
  hold it"**: run `./stop.sh` (it deletes VPN `ssk` through SEMP), then
  `./start.sh`.
- **solace-2 was recreated or VPN `ssk` is gone**: `./start.sh` alone
  suffices; Terraform creates the missing objects again.
- **"sts/ssk not ready after 180 s"** (with the reason, for example
  `CrashLoopBackOff`, and the log above if there is one): most often the
  container `postgres` is down, so `ssk-0` cannot start, and the bridge
  and the lake stop. A re-run starts `postgres` and replaces a
  crash-looping or stale `ssk-0`; by hand
  `kubectl -n ssk-solace-lab delete pod ssk-0` (never `--force`). With
  "container postgres does not answer" during an update, the message
  names the build the StatefulSet holds now (the previous one, unless the
  way back failed): `docker start postgres`, then re-run.
- **"helm pull of the RustFS chart ... failed"** (the start stops) or the
  WARNING **"could not download the RustFS chart"** (the deployed release
  stays when it runs the chart version and the RustFS image of
  `defaults.env`; changes to `helm/rustfs-values.yaml` are not applied):
  `charts.rustfs.com` cannot be reached; re-run once it can.
- **"lake-maint run lake-maint-start failed"** or **"... did not
  finish"**: the deployment works, and the next scheduled run retries (a
  run may take up to 900 s). The log, up to 1 h after the run ends:
  `kubectl -n ssk-solace-lab logs job/lake-maint-start` (none after the
  900 s limit: the Job controller deletes the pod, and
  `kubectl -n ssk-solace-lab describe job lake-maint-start` shows
  `DeadlineExceeded`); a table with `"status":"error"` names the error
  there (`"conflict"`, a concurrent commit of the broker, only waits for
  the next run).
- **A produce answered REQUEST_TIMED_OUT** (in the smoke result also
  "produce got no broker answer" or "produce did not finish"): the
  record may still be stored (a slow lake write, for example the first
  after a restart); check the Delta WRITE commit or the offsets.
- **"kcat could not read it"** or **"the last kcat read failed"**: this
  proves nothing about the record; check `deploy/kcat` and the
  in-cluster DNS (in the smoke test only kcat uses the Service name
  `ssk`; the produce uses `127.0.0.1` in `ssk-0`, solace-2 the
  ClusterIP).
- **A fresh kcat build fails**: Alpine no longer offers `KCAT_VERSION`;
  set it in `defaults.env` to the release that the mirror offers.

## Lab Safety Rules

- Never `docker container prune`, `volume prune`, `image prune` or
  `system prune`, and never a registry garbage collect with
  `--delete-untagged` (it destroys foreign multi-arch tags).
- The compose project `postgres` only via `docker exec` and
  `docker start`; never `compose up`, `down` or a recreate.
- Never recreate solace-1 or solace-2 or change their compose
  definitions, and never call `event-mesh-deployment/start.sh` from
  here; after a Rancher Desktop restart: `docker start solace-1 solace-2`.
- From here only VPN `ssk` on solace-2 and the namespace
  `ssk-solace-lab`; never the OTel collector of the event mesh.
- Never force-delete `ssk-0`: two broker processes would write the
  same Delta tables and PostgreSQL data.
- Docker always with `DOCKER_HOST=unix://$HOME/.rd/docker.sock`.

## Static Checks

The GitHub Actions workflow `.github/workflows/ssk-deployment.yml` checks
this folder whenever a push to `master` or a pull request changes it, the
workflow or the root markdownlint settings, and on demand (Run workflow).
It needs no secrets and touches no lab. One job per check; pinned are the
actions (by commit), shellcheck and Terraform (by version and sha256) and
markdownlint-cli (by version); Node 26 and jq come with the runner image:

- markdownlint: markdownlint-cli 0.50.1 with the root
  `.markdownlint.json`, on every `*.md`.
- bash -n: the `/bin/bash` 3.2 of a macOS runner (the shell the scripts
  run on), on every `*.sh` and `defaults.env`.
- shellcheck: 0.12.0 on the same files, with the settings in
  `.shellcheckrc` (it follows `scripts/lib.sh` and `defaults.env`, so a
  misspelled setting name is found).
- terraform: 1.14.8 (the version of the lab Mac, bump both together):
  `fmt -check`, `init -backend=false`, `validate`.
- jq: `jq empty` on every `*.json`.

By hand, from the repository root (`validate` runs in a copy, so the lab
state stays untouched):

```bash
npx --yes markdownlint-cli@0.50.1 $(git ls-files 'ssk-deployment/*.md')
for f in $(git ls-files 'ssk-deployment/*.sh') ssk-deployment/defaults.env
do /bin/bash -n "$f"; done
shellcheck $(git ls-files 'ssk-deployment/*.sh') ssk-deployment/defaults.env
terraform fmt -check -recursive ssk-deployment/terraform
d="$(mktemp -d)"; cp ssk-deployment/terraform/*.tf "$d"
terraform -chdir="$d" init -backend=false -input=false >/dev/null &&
  terraform -chdir="$d" validate; rm -rf "$d"
for f in $(git ls-files 'ssk-deployment/*.json'); do jq empty "$f"; done
```

## Directory Structure

```text
ssk-deployment/
  start.sh                  deploy everything (idempotent), smoke test
  stop.sh                   remove everything start.sh created
  defaults.env              versions and tunables (tracked, no secrets)
  .shellcheckrc             shellcheck settings (local runs and the CI)
  CLAUDE.md                 rules for changing the code
  scripts/lib.sh            shared helpers, preflight, image copy
  scripts/build-images.sh   build and push lake-maint and kcat
  scripts/smoke.sh          end-to-end smoke test (also runs alone)
  terraform/                VPN ssk on solace-2 (own root, local state)
  k8s/                      manifests (rendered into a temp dir per run)
  k8s/schemas/              JSON schemas of the lake topics
  k8s/dashboards/           dashboard "SSK" (ssk.json), LICENSE, NOTICE
  k8s/smoke/                smoke Job template (lake check)
  helm/rustfs-values.yaml   RustFS chart values
  images/lake-maint/        own image: Delta maintenance, commit watcher
  images/kcat/              own image: kcat toolbox
```

## Attribution

The broker is Nisshi, deployed as the unmodified upstream image
`ghcr.io/nisshi-io/solace-nisshi` (it carries `/LICENSE`, `/NOTICE` and
`/THIRD-PARTY-LICENSE.html`). `k8s/dashboards/ssk.json` is adapted from
the upstream Nisshi dashboard `etc/grafana/dashboards/home.json`; its
text panel lists the changes. Nisshi, Copyright 2024-2026 The Nisshi
Authors (`https://github.com/nisshi-io/solace-nisshi`), licensed under
the Apache License, Version 2.0: see `k8s/dashboards/LICENSE` and the
upstream attribution in `k8s/dashboards/NOTICE`.
