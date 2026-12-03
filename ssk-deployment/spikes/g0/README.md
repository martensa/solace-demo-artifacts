# Gate 0 -- SSK Infrastructure Spikes

Infra-relevant spikes for SSK. Since 2026-12-02 the design has one
broker, `nisshi` (PostgreSQL storage engine plus `broker delta` with
the Delta lake on RustFS). It replaced the two-broker design: `nisshi`
(bridge, S3 storage engine on RustFS) plus the lake broker
`nisshi-lake` (PostgreSQL storage engine plus Delta writer). Entries
written for two brokers carry a "Single role" line that names what
the change supersedes. Each open spike writes its result to
`spikes/g0/<id>/RESULT.md`; all of them start with status open.

## Single-role spike (2026-12-02) -- done

- Question: can one broker carry both the Solace bridge (raw topics,
  byte-exact) and the Delta lake, and on which storage engine?
- Setup: Docker on the lab Mac (arm64), Nisshi main build
  `sha256:d9fc5cf9...` (revision 77c6ca2, v0.8.2-131-g77c6ca2), RustFS
  1.0.7, PostgreSQL 18.3; both engines (S3 and PostgreSQL) with
  `broker delta`. Host load average about 156, so the latencies are
  upper bounds.
- Results:
  - T1, T1-pg (pass): a topic with `nisshi.schema.validation=false`
    keeps text and binary records byte-exact, gets no Delta table and
    logs one lake-skip WARN per topic.
  - T2, T2-pg (pass): a schema topic with `nisshi.lake.z_order` gets
    CREATE TABLE and WRITE commits; a violation answers
    INVALID_RECORD (87), `nisshi cat` exits 4, and no offset is used.
  - T3 (S3) and T3-pg: a topic with neither the flag nor a schema
    refuses every produce with UNKNOWN_SERVER_ERROR (-1), exit 4;
    `TopicWithoutSchema` appears only in the broker log. On S3 every
    failure used an offset and a consumer never reached EOF (1767
    fetch gap skips); on PostgreSQL the end offset stayed 0.
  - T4 (S3, hazard): auto-create makes a topic without configs, and
    every produce to it fails; hence `AUTO_CREATE_TOPICS_ENABLE=false`.
  - T5a (S3, pass): one OPTIMIZE commit and one Parquet file per lake
    table per sweep, even without new data; the next write logs a
    stale-handle WARN, but its commit succeeds.
  - T5b (S3) and T5b-pg (fail): a lake table without the key
    `nisshi.lake.z_order` fails every sweep ("Z-order requires at
    least one column"); on S3 the good table got no OPTIMIZE for
    7 min; on PostgreSQL Kafka compaction still ran in that sweep.
  - T6 (S3, fail) and T6-pg (pass): `cleanup.policy=compact` is stored
    but not applied on S3; PostgreSQL compacts at the next sweep.
  - T7 (both, pass): only port 9092 listens, metrics are OTLP push
    only (40 metric families through the collector); with
    `NO_COLOR=1` the log has 0 ESC bytes (29 coloured lines without
    it).
  - T8 (S3, pass): ApiVersions 44:[0,1] and 32:[0,4]; setting or
    deleting the flag with IncrementalAlterConfigs takes effect on
    the next produce. T8c: the flag `false` on a schema topic let an
    invalid record in and kept it out of the lake.
  - R-s3 (S3, pass): graceful restart, ready in 403 ms; the first lake
    write took 4818 ms and answered REQUEST_TIMED_OUT, yet the record
    was stored at offset 10 with Delta WRITE v18.
- Not tested: a PostgreSQL restart, the main build on Kubernetes, the
  Solace sender and receiver, Kafbat, memory under load.
- Decision (owner, 2026-12-02): one broker on the PostgreSQL engine,
  because only PostgreSQL compacts and leaves no offset gaps; the
  digest pin d9fc5cf9 (revision 77c6ca2) until a release contains
  #1295.
- Pointers: `README.md` ("Topic Contract", "Nisshi Image Pin"),
  `CLAUDE.md` ("Known Facts and Pitfalls"), `k8s/41-nisshi.yaml`,
  `scripts/smoke.sh` (lake check and schema guard),
  `scripts/pin-images.sh`; upstream Nisshi at revision 77c6ca2:
  `nisshi-storage/src/service/produce/topic_configuration.rs`,
  `nisshi-storage/src/lake_skip.rs`, `nisshi-schema/src/lake/delta.rs`,
  `nisshi-storage-sql/src/pg.rs`,
  `nisshi-broker/src/broker/sweep_failures.rs`,
  `docs/topic-configuration.md`, `docs/storage.md`. The raw spike logs
  are not part of this repository.

## G0-00 VPN default side effects

- Checks: DMR copy of every guaranteed SSK message into `q` on
  solace-2, the tracing filter `>` on both brokers, the shared 10 GB
  quota of VPN `default`; measures what one smoke run adds.
- Passes when: the numbers are on the table and the owner has
  agreed to the counter-measures (or to none).
- Result: `spikes/g0/G0-00/RESULT.md` -- status: open

## G0-01 Network paths

- Checks: solace-1 (docker) reaches ClusterIP `10.43.0.92:9092`;
  the sender `to-nisshi` comes up; pods reach `lab-postgres`
  (selectorless Service -> `172.17.0.1:5432`).
- Passes when: sender monitor `up == true` and `nisshi-0` connects
  to Postgres.
- Single role: the Postgres connection moves from `nisshi-lake` to
  `nisshi-0`, which starts only when Postgres answers.
- Result: `spikes/g0/G0-01/RESULT.md` -- status: open

## G0-02 Postgres for the broker

- Checks: database and role `nisshi` in PostgreSQL 18.3, scram
  login, connection budget with `pool_max_size`, the schema the
  broker creates on first start (version 1 at the pin).
- Passes when: `nisshi-0` starts clean twice in a row and holds at
  most `NISSHI_POOL_MAX_SIZE` connections.
- Single role: supersedes "nisshi-lake only" and
  `NISSHI_LAKE_POOL_MAX_SIZE`. A PostgreSQL restart on the main build
  is still untested.
- Result: `spikes/g0/G0-02/RESULT.md` -- status: open

## G0-03 RustFS

- Checks: RustFS chart 1.0.7 values pass Kyverno and Pod Security
  (server dry run of the rendered chart in step 6, including the
  PodSecurity warnings), console at `https://lake.solace.lab` (the
  console listener 9001 also serves the S3 and admin API, guarded
  only by the root keys), `rc mb` of bucket `lake` in the bucket Job
  with a read-only root filesystem, the Delta writer of `nisshi` on
  `s3://lake`.
- Passes when: `start.sh` steps 5 and 6 are green, and the rows
  Lake (Delta) and Schema guard of the smoke test are OK.
- Single role: supersedes the S3 storage engine checks (bucket
  `nisshi`, conditional PUT for the Nisshi S3 engine, the bridge
  broker after a pod restart); the schema-less produce is now the
  smoke Schema guard on `nisshi`.
- Result: `spikes/g0/G0-03/RESULT.md` -- status: open

## G0-09 Lake maintenance next to the broker

- Checks: lake-maint OPTIMIZE, VACUUM and checkpoint while `nisshi`
  appends and runs its own sweep compaction and Z-order (smoke topic
  with `nisshi.lake.z_order=key`); no `lake maintenance failed` in
  the broker log; frequency of `CommitFailedError`; memory of
  `nisshi-0` while Z-order runs (limit 1Gi).
- Passes when: no Delta corruption, conflicts are rare and retried
  by the next run, readers (DuckDB) see consistent snapshots.
- Single role: the sweep now runs in the pod that also carries the
  Solace bridge (was `nisshi-lake`); Z-order rewrites every lake
  table on every sweep (single-role spike, T5a).
- Result: `spikes/g0/G0-09/RESULT.md` -- status: open

## G0-10 Kafbat

- Checks: Kafbat shows the cluster `nisshi` online (describeFeatures
  path) against the main build, read-only and without login, topics
  and messages browsable.
- Passes when: the cluster is online and no write action is offered.
- Single role: supersedes "Two clusters in Kafbat" (`nisshi` and
  `nisshi-lake`) and the login form (O1). Kafbat v1.5.1 showed the
  cluster online and read-only against the main build on 2026-12-02
  (deploy check; upstream #1416, #1422); the spike run is still open.
- Result: `spikes/g0/G0-10/RESULT.md` -- status: open

## G0-11 Delete nisshi-0 under load

- Checks: a graceful `kubectl delete pod nisshi-0` while the sender
  pushes messages; sender reconnect, no loss, duplicates counted
  (idempotence is off); the first lake write after the restart.
- Passes when: the StatefulSet brings `nisshi-0` back, the sender is
  up again, every message arrives at least once, and lake writes
  resume.
- Single role: the delete now also interrupts Delta commits and
  sweeps; the first lake write after a restart can exceed short
  client deadlines (spike R-s3: REQUEST_TIMED_OUT, record stored).
  Never a forced delete.
- Result: `spikes/g0/G0-11/RESULT.md` -- status: open

## G0-13 Pod Security and footprint

- Checks: Nisshi as UID 65532 and Kafbat as 100:101 with a read-only
  root filesystem under PSA `restricted`; memory and CPU of all SSK
  pods against the node budget.
- Passes when: all pods are admitted and stable for an hour; the
  measured footprint fits the free node memory.
- Single role: one broker pod (requests 100m and 256Mi, limit 1Gi;
  sizing assumptions until measured).
- Result: `spikes/g0/G0-13/RESULT.md` -- status: open

## G0-14 Terraform lifecycle

- Checks: apply, second apply ("No changes"), destroy, the recovery
  after a solace-1 rebuild (state archive), event-mesh
  `terraform plan` unchanged before and after.
- Passes when: all four hold without state surgery.
- Result: `spikes/g0/G0-14/RESULT.md` -- status: open

## G0-15 Metrics and dashboard

- Checks: exporter metric names of the broker `nisshi` through the
  OTel collector match the adapted upstream dashboard (every query
  selects `job="nisshi"`).
- Passes when: every dashboard panel shows data once its event has
  happened (Optimize panels and Lake Maintenance Duration after the
  first maintain sweep with lake data; Validation Error Rate,
  Produce Deadline Exceeded and Consumer Coordinator Rate only after
  the event), and the maintenance sweep panels show only outcome
  `ok`.
- Single role: supersedes the `job` split between `nisshi` and
  `nisshi-lake` and the S3-only panels.
- Result: `spikes/g0/G0-15/RESULT.md` -- status: open
