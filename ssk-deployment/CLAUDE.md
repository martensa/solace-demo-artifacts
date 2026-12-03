# CLAUDE.md -- ssk-deployment

## Purpose and Scope

Step 1 of SSK: the infrastructure for Nisshi (Solace's open-source
Kafka-API broker) connected to the Solace event mesh, as a
one-click `./start.sh` / `./stop.sh` like `event-mesh-deployment`.
Since 2026-12-02 one broker, `nisshi`, carries the Solace bridge and
the Delta lake. The demo (data, cockpit) lives in `../ssk-mdm-demo/`
later, with its own Terraform root and state; `--with-demo` on start
and stop is only a hook today. Nothing in this folder knows demo
names.

## Owner Decisions That Shaped the Build

- **D1** Two folders, two Terraform roots: `ssk-deployment/terraform`
  (infra) and later `ssk-mdm-demo/terraform`; the event-mesh root
  is never extended.
- **D2** VPN `default` on solace-1, no own VPN. Consequences: DMR copies
  every guaranteed message into `q` on solace-2, tracing `>`,
  shared 10 GB quota. Counter-measures only after G0-00.
- **D3** (amended 2026-12-02) One Nisshi role: broker `nisshi` =
  StatefulSet `nisshi` (pod `nisshi-0`), `broker delta` on the
  PostgreSQL engine (DB and role `nisshi` through `lab-postgres`),
  lake = Delta on RustFS `s3://lake`, `DELTA_DATABASE` `nisshi`
  (tables `s3://lake/nisshi.<topic>`). It carries the Solace bridge
  and the lake. Retired: deploy/svc `nisshi-lake`, 10.43.0.93,
  cluster `mdm-lake`, bucket `nisshi`, `k8s/42-nisshi-lake.yaml`; the
  two-role lab was purged on 2026-12-02. Kafka from the Mac only via
  Kafbat or kcat in a pod; DuckDB via port-forward
  `127.0.0.1:19000`. The console host `lake.solace.lab` also serves
  the RustFS S3 and admin API (same server, second listener), guarded
  only by the root keys.
- **D4** Own demo world later; no Acme names here.
- **D5** On-screen text in English, spoken narration in German (demo
  concern).
- **D6** No `docker pull` / `compose pull` of event-mesh images; event-mesh
  files are never changed from here.
- **D7** (amended 2026-12-02) The broker runs a digest-pinned main
  build (`NISSHI_PIN_DIGEST` + `NISSHI_PIN_REVISION` in
  `defaults.env`, floor `NISSHI_RELEASE_FLOOR` = 2c5253b, #1295, the
  per-topic lake gate). `scripts/pin-images.sh` copies it to
  `registry.solace.lab/ssk/nisshi:edge-<rev12>` and guards revision
  (must descend from the deployed build, else
  `--allow-nisshi-downgrade`), floor and PostgreSQL schema. The pin
  changes only through `./scripts/pin-images.sh --propose-edge`,
  whose two printed lines the owner commits. `NISSHI_VERSION` in
  `.env` is refused. Back to releases (`NISSHI_CHANNEL=release`) once
  a release tag contains the floor: the newest such release with a
  published image (an image-less tag is skipped with a WARNING).
- **D8** (amended 2026-12-02) Kafbat UI always on, read-only, one
  cluster (`nisshi`), `https://kafka.solace.lab`, no login (O1).
- **D9** Role `nisshi-pod-delete` allows get, watch, list and delete
  only on pod `nisshi-0`; bound to ServiceAccount `cockpit` in
  `ssk-mdm-demo` (contract). Graceful delete only, never `--force` or
  grace period 0 (two writers on the same Delta tables and PostgreSQL
  data); the act interrupts the bridge and the lake writes together.
- **D10** The demo data volume is decided with the demo (demo concern).
- **D13** `postgres:18` is pinned in `~/docker-compose/postgres` (done; do
  not touch).
- **D15** The `ssk-*` names stay. Nothing is pushed without the owner's
  OK; `PROPOSAL.md` and `research/` stay local (gitignored here).
- **Sizing** (2026-12-02, assumptions until measured):
  `NISSHI_PRODUCE_DECODED_BYTES=268435456`, requests 100m/256Mi,
  limit 1Gi, pool 16, `TOKIO_WORKER_THREADS` 2.
- **Retention** (2026-12-02): every raw topic gets an explicit
  `retention.ms`.

## Fixed Names

- Namespace `ssk-solace-lab` (Pod Security restricted); demo
  namespace later `ssk-mdm-demo`
- Broker `nisshi`: StatefulSet `nisshi`, pod `nisshi-0`, Service
  `nisshi` 10.43.0.92:9092 (= advertised listener), Kafka cluster
  `mdm`
- `lab-postgres` -> 172.17.0.1:5432, DB and role `nisshi`
- RustFS release `rustfs`, Service `rustfs-svc` (9000, 9001), bucket
  `lake`, PVC `rustfs-data`; Secrets `rustfs-root`, `nisshi-pg`
- Hosts `kafka.solace.lab`, `lake.solace.lab`; `/etc/hosts` marker
  `# ssk-deployment`
- Solace (VPN `default`): `ssk-client`, `ssk-smoke` (ACL profile and
  client username), `dmq.bridge`, `to-nisshi`; smoke runtime objects
  `ssk.smoke.in`, `ssk.smoke.out`, `ssk-smoke-rx`
- Kafka smoke topics: raw `ssk.smoke.in.v1` and `ssk.smoke.out.v1`,
  lake `ssk.smoke.lake.v1` (kept), guard `ssk.smoke.noschema.v1`;
  consumer groups `ssk-smoke-*`; Jobs `ssk-smoke-lake-check` and
  `ssk-smoke-groups`
- Dashboard ConfigMap `dashboard-ssk-nisshi` (uid `ssk-nisshi`,
  folder `SSK`)
- `names.yaml` is the only cleanup scope on the brokers; Terraform
  reads it with `yamldecode`, scripts with python3 + PyYAML. Its
  `kubernetes`, `postgres`, `solace.vpn` and `kafka.clusters` keys
  are fixed constants (`check_fixed_names` refuses edits); Terraform
  preconditions refuse protected names, and `start.sh` refuses to
  adopt an existing broker object that is not in the SSK state

## Lab Safety Rules

- Never `docker container/volume/system prune`.
- Compose project `postgres` only via `docker exec` / `docker start`
  (never compose up/down/recreate).
- Never recreate solace-1/solace-2 or change their compose
  definition; never run `event-mesh-deployment/start.sh` from here.
- Never touch namespaces `mi-solace-lab` or `sam-*`.
- In VPN `default` only SSK objects: never VPN attributes, profiles
  or users `default` and `trace`, telemetry, DMR, queue `q` on
  solace-2.
- Never force-delete `nisshi-0` (two writers on one Delta table and
  one PostgreSQL cluster).
- Never print passwords or keys (not even a prefix).
- Docker always with `DOCKER_HOST=unix://$HOME/.rd/docker.sock`.
- SEMP credentials are read at runtime from
  `event-mesh-deployment/terraform/terraform.tfvars` (`solace_1_*`;
  `solace_2_*` only for the read-only hints of preflight and status);
  never copied, printed or committed.
- Generated secrets live only in gitignored files: `.env`, and for
  `SSK_SMOKE_PASSWORD` also the Terraform state files
  (`terraform/*.tfstate*`) and their copies in `state-archive/`. At
  runtime they sit in the Secrets `rustfs-root` and `nisshi-pg`, in
  the role `nisshi` of the lab Postgres and in the client username
  `ssk-smoke` on solace-1. Never force-add these files.

## Conventions

- macOS bash 3.2: `#!/bin/bash`, `set -euo pipefail` (preflight and
  status: `set -uo pipefail`), no `declare -A`, no `mapfile`, empty
  arrays as `${a[@]+"${a[@]}"}`, BSD `sed -i ''`, `shasum -a 256`.
- Output: `== n/N Title`, three-space detail lines, `WARNING:`,
  `NOTE:`, `ERROR:` (stderr, exit 1), no colours; preflight uses
  `[OK]`, `[FIXED]`, `[WARN]`, `[FAIL]`, `[SKIP]`.
- Secrets never in argv: curl credentials via `--config <(...)`,
  SQL on stdin, Secrets from a 600 env file in the `mktemp -d` WORK
  dir, `env_set` writes `.env` with the value on stdin.
- Kubernetes: server-side apply, field manager `ssk-start`; every
  object carries `app.kubernetes.io/part-of: ssk-deployment`
  (stop.sh deletes by it); selectors only `app.kubernetes.io/name`.
- Render contract: `k8s/NN-*.yaml` are templates with `${NAME}`
  placeholders from the explicit list `RENDER_VARS` in
  `scripts/lib.sh`, rendered with GNU envsubst into `.rendered/k8s/`;
  a leftover `${` fails the run. Kubernetes env expansion is `$(X)`,
  container shell variables are `$X` -- both pass envsubst.
  `render_all` also needs a 40-hex `NISSHI_REVISION` and an
  `@sha256` Nisshi image (from `.rendered/images.env`, which
  `start.sh` sources first) and drops the ServiceMonitor when its CRD
  is missing.
- Image and chart pins only in `defaults.env`; RustFS images reach
  Helm via `--set-string`. Own image tags are `<version>-<srchash>`.
  Other pins: the lake-maint wheels (hashes, linux/arm64 only) in
  `images/lake-maint/requirements.txt`, the solacebroker provider in
  `terraform/provider.tf`.
- Nisshi pin rule: a digest pin (`NISSHI_PIN_DIGEST` +
  `NISSHI_PIN_REVISION`), changed only through the propose step
  `./scripts/pin-images.sh --propose-edge`: it vets ghcr `:edge`
  (descent from the pin, release floor, PostgreSQL schema constants
  and the live database), lists the commits with BREAKING marks and,
  when it proposes a new pin, prints the two lines; it never edits
  `defaults.env` and never copies an image. A rebuild of the pinned
  commit (same revision, new digest) is proposed only when the mirror
  tag already holds it, or when the pin is gone from ghcr.io and the
  mirror tag is missing (README, "Nisshi Image Pin"). Identify a build by
  digest and revision, never by `--version`.
- `.cache/` holds disposable caches: the verified RustFS chart,
  `nisshi.git` (bare partial clone, about 4 MB, fetched from
  github.com once) and `nisshi-pin-verified` (floor check result).
- `load_env` sources `defaults.env`, then `.env`. Only `.env` sets
  the keys of `ENV_OVERRIDES` (Nisshi pin keys and tunables; empty =
  default); the legacy names `NISSHI_LAKE_MAINTENANCE_INTERVAL` and
  `NISSHI_LAKE_POOL_MAX_SIZE` map to the new ones with one WARNING; a
  non-empty `NISSHI_VERSION` dies; the old Kafbat login keys are
  ignored.
- `validate_tunables` mirrors Nisshi's ranges and the pin formats:
  interval with a unit, non-zero, at most 365d; pool 2..262143;
  decoded bytes 16 MiB..4 GiB (WARNING above 768 MiB); channel `edge`
  or `release`; digest, revision and floor formats; mirror repo below
  `registry.solace.lab/ssk/`; a five-field cron schedule.
- `warn_once` (exported `SSK_WARNED_ONCE`) prints a configuration
  warning once per run, so child scripts stay silent.
- `psql_db_ro` runs read-only Postgres queries
  (`default_transaction_read_only`, `docker exec -i postgres psql`)
  for `pin-images.sh`, `preflight.sh` and `status.sh`.
- `postgres-init.sh` sets `log_min_error_statement = panic` (and
  statement logging off) before the role statements, so the password
  never reaches the server log.
- Helm 4: no `--atomic` (`--rollback-on-failure`), `--wait` is the
  watcher; never print NOTES, values or `--debug` output.
- Terraform only through `tf` (lib.sh): `umask 077`, TF_VAR_* in a
  subshell, refuses `-json`, `-out`, `console`, `state pull`.
  `tf_init` falls back to the provider already in
  `terraform/.terraform` when the registry is unreachable (warning;
  `terraform validate` must pass).
- Child scripts run through `run_child`: their `warn` lines reach the
  parent's summary through `SSK_WARN_FILE`.
- Restarts come from content hashes, not bookkeeping: pod templates
  carry `ssk.solace.lab/*-sha` annotations (Secret values, schema
  files, collector config, computed in `render_all`), so any later
  apply rolls the consumers of a changed Secret. The broker's pod
  template also carries `ssk.solace.lab/nisshi-revision`.
- `kick_crashloop` deletes or restarts a broker pod that sits in
  CrashLoopBackOff before a rollout wait (after a Rancher restart or a
  Postgres outage).
- `scripts/solace-cleanup.sh` exits 3 when it had to keep objects
  (stop.sh turns that into a warning).
- The adoption guard in step 10 of `start.sh` compares
  `address=identifier` pairs from the Terraform state, so a renamed
  object in `names.yaml` counts as foreign.

## Contract with ssk-mdm-demo

- `with_demo_hook` runs `../ssk-mdm-demo/install.sh` (after a green
  smoke test only) and `uninstall.sh`. `uninstall.sh` takes
  `--purge`, `--dry-run` and `--yes` (stop.sh passes `--yes` when
  the purge is already confirmed).
- `uninstall.sh` halts the cockpit (Deployment `cockpit`, pods
  labelled `app.kubernetes.io/name=cockpit` in `ssk-mdm-demo`)
  before it removes its broker objects, because a running cockpit
  re-creates Kafka receivers that are not in `names.yaml`. stop.sh
  verifies this and refuses to continue otherwise; without
  `--with-demo` it refuses while the demo holds Terraform state or
  runs pods. It never scales the cockpit itself.
- Demo lake tables: own ConfigMaps `nisshi-schemas-demo` (key
  `<topic>.json`) and `lake-maint-config-demo` (key
  `LAKE_TABLES_DEMO`); never edit `nisshi-schemas` or
  `lake-maint-config` (start.sh re-applies them).
- Topic contract (README "Topic Contract"): every demo topic is
  created explicitly (auto-create is off) with `--partitions 1`.
  Raw topics (sender targets, changelog, rejects):
  `nisshi.schema.validation=false` + an explicit `retention.ms`
  (history `-1`). Lake topics: a schema file +
  `nisshi.lake.z_order` (non-empty, not a partition column) + an
  explicit `retention.ms`. Curated topic: a lake topic +
  `cleanup.policy=compact`. Configs change only through
  IncrementalAlterConfigs; a `z_order` change, a Delta table delete or
  a table-property commit needs a broker restart, which also restarts
  the Solace bridge.
- `lake-maint set-log-retention` runs only with `sts/nisshi` scaled to
  0 (`--nisshi-stopped`), which stops the Solace bridge.
- The live pod-delete act of the demo deletes `nisshi-0` gracefully
  only (D9).

## Known Facts and Pitfalls

- SEMP answers a missing object with HTTP 400 and
  `meta.error.status` `NOT_FOUND`, not 404 (`semp_missing`).
- Nisshi CLI of the pinned build: exit 0 ok, 1 other (also no answer
  in time: the request may still apply), 2 usage, 3 unreachable, 4
  broker refused. `topic create` defaults to 3 partitions and exits 4
  on an existing topic: always `--partitions 1`, check
  `topic list --output json` first; `--output json` echoes
  `configs:[]` even when configs were stored. There is no alter or
  describe command. Topic
  commands default to `--broker tcp://127.0.0.1:9092`; client logs go
  to stderr (scripts still keep only the JSON line, `grep '^\['`).
- `nisshi cat produce/consume` default to the advertised address;
  pass `--broker tcp://127.0.0.1:9092` inside the pod.
  `nisshi cat produce` gives the broker 1500 ms.
- Per-topic lake gate (#1295, main only, in no release):
  `validates_schema = nisshi.schema.validation || nisshi.lake.sink`,
  default true; only the value `false` turns validation and the Delta
  write off (the deprecated `tansu.` alias works too). One WARN per
  topic per process ("the topic is not written to the data lake").
- `nisshi` writes every topic that has `/schema/<topic>.json` to
  Delta; raw topics carry `nisshi.schema.validation=false` and never
  reach the lake. A topic with neither fails every produce with
  UNKNOWN_SERVER_ERROR (-1); the reason `TopicWithoutSchema` appears
  only in the broker log (ERROR `produce failed`), which the smoke
  Schema guard reads with `kubectl logs --since`.
- `AUTO_CREATE_TOPICS_ENABLE` defaults to true, and an auto-created
  topic has no configs, so it fails every produce: the broker sets it
  to false. There is no broker-wide default for `nisshi.*` keys or
  retention.
- A schema violation answers INVALID_RECORD (87) for the whole batch
  and uses no offset; librdkafka says "Broker failed to validate
  record". `nisshi.lake.sink=true` keeps records only in the lake (a
  fetch returns none): never on a topic read through Kafka.
- Every lake topic on `nisshi` needs `nisshi.lake.z_order` (smoke:
  `key`): the sweep runs Delta compact + Z-order per cached table in
  HashMap order and stops at the first table without it ("Z-order
  requires at least one column"), so later tables get no OPTIMIZE.
  The WARN repeats at most every 5 min;
  `nisshi_storage_maintenance_sweeps_total{outcome="error"}` counts
  every failed sweep; on PostgreSQL retention and compaction still
  run in that sweep. Z-order rewrites every lake table on every sweep
  (one OPTIMIZE commit and one Parquet file per table, even without
  new data), in-process: recheck the 1Gi limit once it runs.
- The sweep interval (`maintenance_interval`, Nisshi default 10 min)
  needs a unit, must be non-zero and at most 365d; `pool_max_size`
  must be 2..262143 (`validate_tunables` mirrors both).
- Only PostgreSQL (and SQLite) apply `cleanup.policy` and retention.
  Without `retention.ms` PostgreSQL deletes after 7 days; compaction
  keeps the newest record per non-null key at the next sweep.
  Retention and DeleteRecords do not touch the Delta table.
- PostgreSQL commits the Delta write inside the produce transaction:
  a lake failure rolls the produce back (no offset gap). A produce
  holds its pool connection through the Delta commit. Pool (default
  16): produce writes max(pool/4, 1), Fetch and ListOffsets pool/2
  each; pool wait 10 s, `statement_timeout` 30 s.
- The produce deadline is min(20 s, request timeout): a slow lake
  write answers REQUEST_TIMED_OUT (exit 4, error_code 7) although the
  record is stored (spike: the first write after a restart took
  4818 ms and was stored at offset 10 with Delta WRITE v18). Check
  the WRITE commit; never retry.
- `PRODUCE_DECODED_BYTES` defaults to max(1 GiB, workers x 100 MiB),
  above the pod limit, so it is set explicitly; a request waits at
  most 10 s for budget, then REQUEST_TIMED_OUT.
- A main build reports 0.8.2 (`--version`, banner,
  `otel_scope_version`): identify it by digest and revision. ghcr
  `:edge` moves at 06:17 and 18:17 UTC; upstream main is already past
  the pin.
- Main's CLI expands every `${VAR}` and fails on an unset one; the
  render contract never leaves a `${`, and the Postgres password goes
  through Kubernetes `$(NISSHI_PG_PASSWORD)`.
- On SIGTERM main drains for 5 s, then aborts after 1 s; it fits
  `terminationGracePeriodSeconds` 15.
- Metrics: OTLP push only, and only port 9092 listens. Names
  `deltalake_optimize_files_skipped_total`,
  `deltalake_optimize_considered_files_total`; labels `api_key` and
  `api_version` (no `api_name`). Never emitted:
  `nisshi_storage_channel_*`, `batch_*`. S3 only:
  `nisshi_object_store_*`, `nisshi_objectstore_cache_*`,
  `nisshi_opticon_*`, `nisshi_fetch_gap_skipped_total`; PostgreSQL
  only: `nisshi_sql_*`. New on main, among others:
  `nisshi_produce_decoded_bytes_in_use`,
  `nisshi_produce_decoded_budget_wait_duration_milliseconds`,
  `nisshi_produce_deadline_exceeded_total`; since 0.8.2:
  `nisshi_storage_maintenance_sweeps_total{outcome}` (main adds the
  outcome `panic`), `registry_validation_error_total`.
- Dashboard (`k8s/dashboards/ssk-nisshi.json`, uid `ssk-nisshi`):
  every query selects `job="nisshi"`; counters get `_total` (for
  example `nisshi_storage_maintenance_sweeps_total`,
  `deltalake_optimize_files_skipped_total`), histograms
  `_bucket`. Only meters of the PostgreSQL engine plus
  `broker delta` are shown; the Optimize, validation error, deadline
  and consumer coordinator panels stay empty until the event happens.
- PostgreSQL schema version 1, oldest compatible 1 at the pin. Main
  has no in-place migration: a database with an older version
  refuses to start (OutdatedSchema), so `pin-images.sh` compares the
  versions before a pin change.
- The revision guard of `scripts/pin-images.sh` reads the pod
  annotation `ssk.solace.lab/nisshi-revision`, else
  `.rendered/images.env` (a plain stop keeps it); a deployment
  without a revision (0.8.2, two-role layout) counts as below the
  floor.
- Delta table URI `{DATA_LAKE}/{DELTA_DATABASE}.{topic}` (no cluster
  id), no offset column: lake rows are at-least-once. delta-rs 0.32.4
  is unchanged since 0.8.2. The lake location is not checked at
  start: a RustFS outage fails lake-topic produces (rolled back), not
  raw topics.
- Arrow types come from the record values, not from the schema file:
  mixed types in a batch, or a type change after the first batch,
  fail the produce with UNKNOWN_SERVER_ERROR.
- Deleting a Delta table, committing table properties or changing
  `nisshi.lake.z_order` breaks the cached table handle of `nisshi`
  until a restart (smoke keeps `ssk.smoke.lake.v1`;
  `lake-maint set-log-retention` refuses without `--nisshi-stopped`,
  which means scaling sts/nisshi to 0 and therefore stopping the
  Solace bridge; `--nisshi-lake-stopped` remains a hidden alias).
- Pod Security `enforce` rejects Pods only; for workload objects a
  server dry run returns success plus `would violate PodSecurity`
  (start.sh `dry_run_check` fails on that warning).
- Kyverno certificate rules are inert in practice: request ECDSA
  explicitly (explicit Certificate with `privateKey`).
- The Nisshi image is FROM scratch without USER: it runs as 65532
  with a read-only root and a `/tmp` emptyDir. Kafbat (100:101) and
  RustFS (10001) need numeric UIDs.
- The RustFS PVC survives `helm uninstall` (`resource-policy: keep`).
  stop.sh deletes the workloads (broker, lake-maint, tools) before it
  uninstalls RustFS.
- Queue depth is `collections.msgs.count`, not `spooledMsgCount`,
  and only a GET without `?select` returns it. The DMR link queue
  name (`#cluster:...`) comes from the link channel
  `dmrClusters/<c>/links/<remote>/channels/<vpn>` (`queueName`).
- Nisshi logs with ANSI colours unless `NO_COLOR` is set (the
  tracing-subscriber default); the broker pod sets `NO_COLOR=1`
  (spike: 29 coloured lines without it, 0 ESC bytes with it). Main
  no longer prints span lifecycle lines (#1459).
- Nisshi records a lake write as a Delta `WRITE` commit (mode
  Append); the table is created with `CREATE TABLE`, and maintenance
  adds `OPTIMIZE`, `VACUUM START` and `VACUUM END`. The smoke check
  (`lake-maint wait-commit`) counts only `WRITE`; with
  `--expect-absent` it then requires that the raw smoke topics have
  no Delta table (exit 3 if one exists).
- SEMP refuses to delete a Kafka receiver that still has topic
  bindings (HTTP 400 "Cannot delete Kafka Receiver when there are
  Kafka Receiver Topic Bindings present"): delete the bindings
  first (`smoke.sh` `rx_unbind`, `solace-cleanup.sh`). Found in the
  first lab run on 2026-12-02.
- Consumer groups outlive their Kafka receiver (rows in DB `nisshi`).
  After deleting `ssk-smoke-rx`, smoke.sh removes `ssk-smoke-*`
  through the Job `ssk-smoke-groups`
  (`lake-maint kafka-delete-groups`, ListGroups v0 + DeleteGroups
  v0, stdlib only). A group still NON_EMPTY after 30 s is kept with a
  warning and removed by the next run.
- Free Kafka bridges = `maxKafkaBridgeCount` (10) minus all senders
  and receivers of all VPNs (no in-use counter in SEMP).
- Engine status at the pin: PostgreSQL "Suitable for production",
  S3 "Experimental"; switching engines moves no data.
- `KCAT_VERSION` names an Alpine package release (`1.7.1-r3`); a
  branch keeps only its newest release, so a fresh build fails once a
  newer one ships (bump `KCAT_VERSION` in `defaults.env`). Labs that
  have the image in the lab registry reuse it.

## Gate 0 and Open Items

Spikes: `spikes/g0/README.md`; the single-role spike of 2026-12-02
is recorded there. Open owner decisions, only two are left:

- Counter-measures at the event mesh (queue `q`, link queue, trace
  filter), decided right after G0-00
- Details of the own demo world (company, plants, materials, ECO
  names, a topic prefix without `acme/`)

Resolved on 2026-12-02 (final values):

- O1 Kafbat login: none (`AUTH_TYPE` DISABLED; `KAFBAT_USER`,
  `KAFBAT_PASSWORD` and `KAFBAT_AUTH_SHA` are no longer used, and an
  old Secret `kafka-ui-auth` goes with `--purge`)
- O2 minor-upgrade guard: replaced by the revision guard
  (`--allow-nisshi-downgrade`; `--allow-nisshi-upgrade` is gone)
- O3 permanent `deploy/kcat`: yes
- O4 broker sweep: `NISSHI_MAINTENANCE_INTERVAL=1h`
- O5 root README/CLAUDE.md registration: done
- O6 adapted Grafana dashboard: yes (uid `ssk-nisshi`)
- O7 region: `us-east-1`
- O8 smoke on every start: yes
- O9 Solace names: unchanged (`names.yaml`)
- O10 a plain stop deletes the fixed-IP Service: yes
- O11 `/etc/hosts`: `start.sh` adds the line with sudo from a
  terminal (`hosts.sh --apply --yes`), else prints the command as a
  WARNING

Checked on the first single-role run (2026-12-02, several starts and
a plain stop): the mirror digest equals the pin; `status.sh` finds
the pin digest in the imageID of `nisshi-0`; the smoke schema guard
(log match, exit 4) and the consumer-group cleanup (DeleteGroups);
Kafbat v1.5.1 against the main build (cluster online, read-only); the
dashboard in the live Grafana; the server-side admission dry run.
Still open: memory of `nisshi-0` under Z-order, of the groups Job and
of the otel-collector (peak 255 MiB at a 256Mi limit; 97 MiB 17 h
after a start, no restart).

## Verification Checklist

```bash
npx --yes markdownlint-cli ssk-deployment/README.md \
  ssk-deployment/CLAUDE.md ssk-deployment/spikes/g0/README.md
for f in ssk-deployment/*.sh ssk-deployment/scripts/*.sh; do
  bash -n "$f"; done
python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' \
  ssk-deployment/images/lake-maint/lake_maint.py
jq empty ssk-deployment/k8s/dashboards/ssk-nisshi.json
terraform -chdir=ssk-deployment/terraform fmt -check
terraform -chdir=ssk-deployment/terraform validate   # after init
ssk-deployment/scripts/pin-images.sh --check         # exit 0
ssk-deployment/preflight.sh                          # READY
kubectl apply --dry-run=client -f ssk-deployment/.rendered/k8s/
helm template rustfs <tgz> -n ssk-solace-lab \
  -f ssk-deployment/helm/rustfs-values.yaml
grep -rn 'nisshi-lake\|10\.43\.0\.93' ssk-deployment/k8s \
  ssk-deployment/terraform ssk-deployment/names.yaml   # no match
# after ./start.sh: ./status.sh exits 0 and shows "pod nisshi-0 runs
# it"; every smoke row is OK
```
