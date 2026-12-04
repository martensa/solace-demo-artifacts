# CLAUDE.md -- ssk-deployment

## Scope

- SSK infrastructure only: one Nisshi broker `ssk` (PostgreSQL engine plus a
  Delta lake on RustFS) in the namespace `ssk-solace-lab`, bridged to solace-2
  through its own Message VPN `ssk`; no code, data or names of other projects,
  and a helper script only when start or stop needs it.
- `./start.sh` stays idempotent (a re-run is the recovery); `./stop.sh` removes
  everything `start.sh` created, data included.
- Every start deploys the latest published Nisshi main build (`edge`) by digest:
  no release has the per-topic lake gate (#1295).
- One broker carries the Solace bridge and the lake, so a restart of `ssk-0`
  interrupts both. Its sizing is an assumption until measured.
- Kafka without authentication, Kafbat UI without login (it stays read-only)
  and RustFS with its documented default login are open on purpose (README
  "Lab-Only Trade-offs"). `README.md` is the user guide; this file holds the
  rules for changing the code.

## Fixed Names

Literals in the scripts, `terraform/`, `helm/` and `k8s/` (in `defaults.env`
only `REGISTRY` and the third-party repositories). `stop.sh` deletes by them:
change a name everywhere or not at all (`grep -rn` it before and after).

- Kubernetes: namespace `ssk-solace-lab` (Pod Security `restricted`), context
  `rancher-desktop`, field manager `ssk-deployment` (the RustFS release: Helm),
  label `app.kubernetes.io/part-of: ssk-deployment` on every object, own
  selectors only on `app.kubernetes.io/name`
- Broker: StatefulSet, Service and container `ssk`, pod `ssk-0`, ClusterIP
  `10.43.0.92` (also the advertised listener and the Solace bootstrap), port
  `kafka` 9092, Secret `ssk-pg`, ConfigMaps `ssk-schemas` and `dashboard-ssk`;
  `ssk` is also `CLUSTER_ID`, `DELTA_DATABASE`, `OTEL_SERVICE_NAME` and the
  Postgres `application_name`
- Postgres: database and role `ssk`, Service `lab-postgres` with the
  EndpointSlice `lab-postgres-1` -> `172.17.0.1:5432`; the shared container
  `postgres` and its volume `postgres_postgresql` are not SSK's and never
  removed (only inspect, `docker start` and `docker exec`)
- RustFS: release `rustfs`, Service `rustfs-svc`, PVC `rustfs-data`, Secret
  `rustfs-secret`, bucket `lake`, Job `rustfs-buckets`, Ingress and Certificate
  `lake-console` (`lake.solace.lab`)
- Tools: `kafka-ui` (Deployment, Service, Ingress, Certificate;
  `kafka.solace.lab`), Deployment `kcat`, CronJob `lake-maint`, Jobs
  `lake-maint-start` and `ssk-smoke-lake-check`
- Images: `registry.solace.lab/ssk/ssk` (tag `<rev12>-<dig12>`),
  `.../ssk/lake-maint` and `.../ssk/kcat` (tag `<version>-<hash12>`),
  `rustfs/rustfs`, `ghcr.io/kafbat/kafka-ui`; build records
  `ssk-deployment/images/<name>`
- Solace: VPN `ssk`, queues `#DEAD_MSG_QUEUE` and `smoke` (subscription
  `smoke/>`), Kafka sender `to-ssk` (`smoke` -> `smoke.out.v1`), Kafka receiver
  and consumer group `from-ssk` (`smoke.in.v1` -> `smoke/v1`); lake topic
  `smoke.lake.v1` (table `s3://lake/ssk.smoke.lake.v1`)
- Dashboard uid `ssk`, title `SSK`, `k8s/dashboards/ssk.json`; beside it the
  upstream `LICENSE` (Apache-2.0) and `NOTICE` (attribution) stay with it
- `/etc/hosts` marker `# ssk-deployment`; lock `ssk-deployment.lock` and
  `<lock>.takeover` in the per-user temp directory
  (`getconf DARWIN_USER_TEMP_DIR`, else `${TMPDIR:-/tmp}`), so a run from
  an SSH session without `TMPDIR` takes the same lock

## Upstream Identifiers (never rename)

Everything of our own is named `ssk`; these names are upstream Nisshi's, and a
blanket rename breaks the broker, the topic configs and the dashboard:

- the image `ghcr.io/nisshi-io/solace-nisshi` (tag `edge`) and the repository
  `https://github.com/nisshi-io/solace-nisshi`
- the binary `/nisshi` and its CLI (`/nisshi topic list|create`,
  `/nisshi cat produce`, the arguments `broker delta`)
- the topic config keys `nisshi.schema.validation` and `nisshi.lake.*`
- the `RUST_LOG` targets `nisshi_broker` and `nisshi_otel`, the metrics
  `nisshi_*`, the table `nisshi_schema_version` and the log text "records schema
  version"
- the broker's environment names (`CLUSTER_ID`, `DATA_LAKE`, `OTEL_*` and the
  others) and storage URL options (`pool_max_size`, `maintenance_interval`):
  only their values are ours
- the product name Nisshi in prose and in the attribution

## Lab Safety Rules

- Never `docker container prune`, `volume prune`, `image prune` or
  `system prune`, and never a registry garbage collect with `--delete-untagged`
  (it destroys foreign multi-arch tags).
- The compose project `postgres` (`~/docker-compose/postgres`) is shared: only
  `docker exec` and `docker start`, never `compose up`, `down` or a recreate.
- Event mesh: never recreate solace-1/solace-2 or change their compose
  definition, never `docker pull` or `compose pull` its images, never run
  `event-mesh-deployment/start.sh` or change its files from here; never start,
  stop or change its OTel collector (it gets the metrics).
- On solace-2 only VPN `ssk` (never other VPNs, DMR, telemetry or broker-wide
  settings); in Kubernetes only `ssk-solace-lab` (never `mi-solace-lab`, `sam-*`
  or any other namespace).
- Never force: no `--force` or `--grace-period=0` (on `ssk-0` two brokers
  would write the same Delta tables and PostgreSQL data), no finalizer
  patches, no `docker rm -f` or `rmi -f`; what stays is a "Left over" item.
- Never print a password or key (not even a prefix), Secret data, docker
  credentials, the SEMP login or another tfvars value; only the SEMP URL and
  the documented RustFS default login may appear. The SEMP URL and login are
  read at runtime from `event-mesh-deployment/terraform/terraform.tfvars`,
  never copied or committed.
- The only generated secret is the password in the Secret `ssk-pg`; no secret
  file is written in this folder, and the gitignored Terraform state and tfvars
  files are never force-added.
- Docker always through `DOCKER_HOST=unix://$HOME/.rd/docker.sock`
  (`scripts/lib.sh` sets it when it is unset and the socket exists).
- Never as root: `scripts/lib.sh` exits on uid 0 (`sudo ./start.sh` fails at
  once). Only `hosts_add` and `hosts_remove` call `sudo`, and only when stdin
  and stdout are a terminal; otherwise the scripts print the command, and
  `stop.sh` lists the line under "Left over".
- `stop.sh` drops the database and role `ssk`, deletes VPN `ssk` and removes the
  local images of `registry.solace.lab/ssk/*`, `rustfs/rustfs` and
  `ghcr.io/kafbat/kafka-ui` in any version (unless a non-SSK container uses
  one): no other project may use these names.
- Build records only one by one (`docker buildx history rm` with the refs of
  SSK's own records, never `--all` or a prune); a buildx refs file only when its
  `LocalPath` is in `images/` of this folder and its record is gone (the file is
  how a record built without git context is known as SSK's).
- Nothing is pushed without the repository owner's OK; the repository is public.

## Conventions

- macOS bash 3.2: `#!/bin/bash`, `set -euo pipefail`, no `declare -A` or
  `mapfile`, empty arrays as `${a[@]+"${a[@]}"}`, BSD `sed -i ''`,
  `shasum -a 256`. Every script sources `scripts/lib.sh`.
- shellcheck stays clean (CI, README "Static Checks"; settings in
  `.shellcheckrc`). An exception is `# shellcheck disable=SCnnnn # why` on the
  line before the code; file-wide on the line after the shebang (`stop.sh`,
  `scripts/lib.sh`; in `defaults.env` before the first setting). One value
  is tested with `grep -Eq RE <<<"$v"`, never `printf ... | grep -q`: when
  `grep -q` stops early, the writer can die of SIGPIPE and fail the pipe
  under pipefail (SC2337). grep tests each line; a value that may hold a
  newline needs `[[ $v =~ $RE ]]` (RE in a variable, as in `smoke.sh`).
- errexit does not reach into a function called from `if`, `&&` or `||`,
  and the status of a command substitution is lost in a `for` list and in
  `local x="$(cmd)"`: assign first (`x="$(cmd)" || ...`), then loop.
- `python3 -I` everywhere (standard library only): the scripts run from any
  directory, and without `-I` a module there or `PYTHONPATH` would load into
  the helpers that see the SEMP login or the Postgres password.
- Output: `== n/N Title`, three-space detail lines, `NOTE:`, `WARNING:` (stderr,
  repeated in the summary; a child script hands them over through
  `$SSK_WARN_FILE`), `ERROR:` (stderr, exit 1), no colours; preflight `[OK]`,
  `[FIXED]`, `[WARN]`, `[FAIL]` plus `fix:`, `[SKIP]`.
- Settings only in `defaults.env`: a new key also goes into `DEFAULT_KEYS`;
  `validate_tunables` mirrors the limits outside which the broker refuses to
  start. Third-party versions are pinned (digests, chart and wheel hashes,
  provider `= 1.3.0`); only the broker image follows a moving tag.
- `work_init` makes a private `mktemp -d` (mode 700, removed with the lock by
  the EXIT trap) for rendered manifests, the chart, logs and secret files; in
  this folder the scripts write only `terraform/`.
- `require_lab_context` pins the context `rancher-desktop` for the run
  (`$WORK/kube-pin.yaml` first in `KUBECONFIG`, `HELM_KUBECONTEXT`).
- Every `timeout` is `timeout --foreground -k 5 <s>` (else Ctrl-C waits for it);
  a time-out returns 124 even after the KILL, so 137 is a foreign SIGKILL.
- Secrets never in argv: curl credentials through `--config <(...)`, SQL and the
  password on stdin, Secrets from a mode-600 env file (`apply_secret`), the
  registry login only piped. `pg_ensure` sets the role password from `ssk-pg`
  (kept by `ensure_pg_secret` while valid) with statement logging off, also
  for failing statements (`log_min_error_statement = panic`). `semp` writes
  no response headers to disk (they carry the admin session cookies):
  `-w '%{http_code} %header{date}'` (curl 7.84 or later) gives `SEMP_CODE`
  and `SEMP_DATE`, and `pf_clock` uses the Date of solace-2 (`SOLACE_DATE`).
- Kubernetes: server-side apply with the field manager and `--force-conflicts`.
  Every pod: no service account token, non-root with a numeric UID, seccomp
  `RuntimeDefault`, a read-only root with a `/tmp` emptyDir,
  `enableServiceLinks: false` (the Delta writer reads every environment name;
  the RustFS chart does not render it).
- Render contract: `render_all` fills `k8s/*.yaml` with GNU envsubst from the
  explicit list `RENDER_VARS` (add new variables there) and refuses an empty
  variable, a leftover `${` (the broker's CLI fails on an unset `${VAR}`; the
  password goes through `$(SSK_PG_PASSWORD)`), a revision that is not 40 hex and
  a broker image other than `registry.solace.lab/ssk/ssk@sha256:<64 hex>`.
  `dry_run_check` (server-side admission) runs on every `k8s/NN-*.yaml` but
  `00-namespace.yaml` and on the chart before their apply.
- Broker image (`resolve_ssk_image`): one `imagetools inspect --raw` of `edge`
  per start; digest = sha256 of the raw index, build = its
  `org.opencontainers.image.revision`. The whole index is copied by digest to
  `ssk/ssk:<rev12>-<dig12>`, verified and deployed by digest; a running build of
  the same revision stays while the registry serves it. Identify a build by
  digest and revision, never by `--version`.
- `registry_purge` deletes the child manifests of an index first, never a
  digest that a kept tag uses, and keeps a tag whose child DELETE failed (no
  manifest without a tag that leads to it; the next run retries). What the
  registry API cannot delete: README "Stop".
- `ssk-0` restarts only on content: the image digest, the `defaults.env`
  tunables in its environment and the pod-template annotations
  `ssk.solace.lab/pg-sha`, `.../schemas-sha` and `.../revision`.
  Before the rollout wait `kick_crashloop` deletes an `ssk-0` in
  CrashLoopBackOff and `kick_stale_pod` a not-Ready one of a superseded template
  (OrderedReady never replaces it), gracefully.
- Helm 4: `helm upgrade --install rustfs ... --wait --timeout 5m`, no
  `--atomic`; `helm pull` gets a `--repository-config` file that never exists
  (else it looks up all the user's repositories in an empty cache and fails), a
  `timeout ... 120` (Helm has no pull timeout) and a sha256 check. When the pull
  fails, the release stays with a WARNING only if `rustfs_release` reads
  `deployed rustfs-<chart version>` and `deploy/rustfs` runs `RUSTFS_IMAGE`
  (the bucket Job runs that image too); otherwise the start dies. Never print
  NOTES, values or `--debug`, and never `helm get` or `helm status -o json`
  (they carry the rendered Secret): `rustfs_unstick` reads the status with
  `helm history`.
- The CronJob's `concurrencyPolicy: Forbid` does not count the Job
  `lake-maint-start` (step 12): a scheduled run can overlap it, which is
  harmless as long as lake-maint only vacuums.
- Terraform only through `tf` (a subshell with `umask 077` and
  `TF_VAR_solace_2_*` from the event-mesh tfvars; it refuses `-json`, `-out`,
  `console` and `state pull`); `tf_state_has` fails closed. `start.sh` accepts
  an existing VPN `ssk` only when the local state holds
  `solacebroker_msg_vpn.ssk`. `stop.sh` never runs `terraform destroy`:
  `purge_vpn` deletes the VPN through SEMP, and the Terraform files go only once
  the VPN is gone.
- `stop.sh` runs steps 2 to 7 and each final check in `isolated` (a subshell): a
  die ends only that part and becomes a "Left over" item; the final check sets
  the exit code.

## Known Facts and Pitfalls

### Broker and Lake

- Topic rules: README "Topic Contract". `start.sh` creates only the smoke topics
  (`ensure_topic`: `--partitions 1`, `max.message.bytes=1048588`), and
  `AUTO_CREATE_TOPICS_ENABLE` stays false. Only the exact value `false` of
  `nisshi.schema.validation` (default true) turns validation and the Delta
  write off (#1295).
- CLI exit codes: 0 ok, 1 other (also no answer in time: the request may still
  apply), 2 usage, 3 unreachable, 4 broker refused. `topic create` exits 4 on an
  existing topic (check `topic list --output json` first) and echoes
  `configs:[]` even when configs were stored; client logs go to stderr (keep
  only the JSON line).
- The Delta write runs inside the produce transaction, whose deadline is the
  request timeout (at most 20 s; `cat produce` sets 1.5 s): a slow lake write
  (4.8 s, the first after a restart) answers REQUEST_TIMED_OUT (exit 4, code 7)
  although the record is stored. Never retry a produce: `produce_verdict`
  treats that, exit 1 and an exec ending in 124 or 137 as pending.
- The smoke Job `ssk-smoke-lake-check` has `activeDeadlineSeconds: 240`,
  counted from its start: up to 60 s until the baseline, 120 s for the commit,
  then the absence check. At the deadline the Job controller sets
  `FailureTarget` (reason `DeadlineExceeded`), which `smoke.sh` reports as a
  deadline kill, deletes the pod and its log, and sets `Failed` once the pod
  has stopped (the python PID 1 ignores SIGTERM: after the 30 s grace period).
  `lake_job_wait` reads the log on every poll; a failed read keeps the last
  copy.
- `PRODUCE_DECODED_BYTES` defaults to max(1 GiB, workers x 100 MiB), above the
  pod limit, so it is set. Z-order rewrites every cached lake table on every
  sweep inside the broker: recheck the 1Gi limit under load.
- Deleting a Delta table or committing table properties breaks the broker's
  cached table handle until a restart; lake-maint never commits them.
- Never compact a lake table outside the broker: the conflict checker of
  deltalake 1.6.6 (lake-maint) ignores removes with `data_change=false`, so a
  compaction can commit over a concurrent one that removed the same files and
  duplicate rows. lake-maint only vacuums (lite), checkpoints and cleans up
  the log. The broker's sweep compacts and Z-orders only the tables written
  since `ssk-0` started (it caches a table at its first write) and stops at
  the first table without `nisshi.lake.z_order`; the others keep their small
  files until their next write.
- Tombstones stay in the log until `delta.deletedFileRetentionDuration` (7
  days) ends, so every vacuum deletes them again (a missing file counts as
  deleted) and commits VACUUM START and END; `full=True` does not change
  that, and the logged `expired_tombstones` is no count of removed files.
- deltalake raises `CommitFailedError` for every transaction error: only
  "concurrent transaction" or "changed since last commit" is
  `status=conflict` (the next run retries); the rest is `status=error`,
  and the run exits 1.
- Never change `CLUSTER_ID` on an existing database (it keys the data).
- Keep the PostgreSQL engine: the S3 engine applies no retention or
  `cleanup.policy` (upstream: "Experimental"), and a switch moves no data.
- A main build reports the release version 0.8.2 (`--version`, banner,
  `otel_scope_version`). Upstream publishes `edge` twice a day after CI: it can
  trail main by 12 h or more and get a new index digest without a new commit
  (hence the same-revision rule). `latest` lacks #1295; `main` is deprecated.
- PostgreSQL schema version 1 today (table `nisshi_schema_version`), no in-place
  migration: a newer build refuses a database of an older version
  (OutdatedSchema, "records schema version" in the log), an older build one of a
  newer version (IncompatibleSchema).
- Before step 7 applies a new build, `prev_build_capture` remembers the build
  of a Ready `ssk-0` (it has passed that check: its listener binds only after
  it), else the build in the StatefulSet template (after a Mac restart `ssk-0`
  crash-loops until Postgres answers). When the new build is not Ready within
  180 s, for a refusal or any other reason, `broker_rollback` applies the
  previous build again, waits for it, and `start.sh` dies naming both builds.
  While Postgres does not answer, no build can start: the previous build only
  goes back into the template (`nowait`) and `start.sh` dies with
  `docker start postgres`; the next start finds it there, as after a way back
  that failed in its rollout wait. A way back whose render or apply fails
  leaves the new build in the template, as a Ctrl-C during the rollout wait
  does, so the next start has no previous build to go back to; the messages
  after a failed way back name the build in the template (`template_build`).
  User texts: README "Troubleshooting".

### Kubernetes and the Lab

- Pod Security `enforce` rejects Pods only: a workload's server dry run passes
  with a `would violate PodSecurity` warning, which `dry_run_check` fails on.
- The Kyverno certificate rules are inert in practice: request ECDSA in each
  Certificate (`privateKey`).
- RustFS chart 1.0.7 renders the default keys into `rustfs-secret` only with
  `secret.allowInsecureDefaults: true` and empty keys; every consumer reads them
  from that Secret. The console calls the S3 and admin API on its own origin:
  never path-restrict `lake.solace.lab`.
- The chart gives PVC `rustfs-data` `helm.sh/resource-policy: keep`:
  `helm uninstall` (also in `rustfs_unstick`) keeps the lake data; only the
  namespace delete removes it. Recheck it on a chart bump.
- The node uses the Docker image store: `docker image rm` (never `-f`) refuses
  only the last reference of an image in use and untags the rest, so `stop.sh`
  skips images used outside the namespace. With the containerd store the image
  ID is the index digest, which another project's copy of the same image
  shares: `ssk_image_refs` selects by name only, never by ID.
- The volume `postgres_postgresql` outlives the container: database and role
  `ssk` can remain without it. Only docker's own "No such container" or "no such
  volume" means missing (`obj_state`).
- Drop the database only after the broker is gone (`stop.sh` deletes the
  namespace first); `DROP DATABASE ... WITH (FORCE)` ends the rest.
- Metrics: OTLP/HTTP push only (only 9092 listens), cumulative (Prometheus
  remote write takes no delta sums), to `172.17.0.1:4318`; `service.name` ->
  `job="ssk"`, `service.instance.id` -> `instance="ssk-0"`. Never add
  `service.namespace` (job `<ns>/ssk`).
- Dashboard queries select `job="ssk"`, except the row "Pod ssk-0" (the lab
  Prometheus: cAdvisor at pod level, its series carry no `container` label
  here, and kube-state-metrics); counters end in `_total`, histograms in
  `_bucket`, labels are `api_key` and `api_version` (no `api_name`). Never
  emitted here: `nisshi_storage_channel_*`, `batch_*`, the S3-engine families.

### Solace (solace-2)

- solace-2 runs SEMP 2.48: never set a newer attribute (for example the queue
  attribute `respect_dmq_eligible_enabled`, 2.49).
- A missing object answers HTTP 400 with `meta.error.status` `NOT_FOUND`
  (`semp_missing` accepts that and 404).
- The provider creates an object with a PUT of only the attributes it sets, so
  SEMP defaults apply to the rest (a VPN would be disabled, with basic auth
  `radius`, spool quota 0): `terraform/vpn.tf` sets them explicitly.
- SEMP refuses to delete a Kafka receiver with topic bindings: `purge_vpn`
  deletes the bindings first.
- No in-use counter for Kafka bridges: free = `maxKafkaBridgeCount` minus every
  sender and receiver of every VPN.
- Queue depth is `collections.msgs.count` (not `spooledMsgCount`), only in a GET
  without `?select`; only DMQ-eligible messages reach the DMQ.

## Verification Checklist

Static checks, from the repository root (they change nothing in the lab):
the five of README "Static Checks" (the CI runs them when a push to
`master` or a pull request touches this folder; a push to another branch
alone starts no run; `gh run list --workflow ssk-deployment.yml -L 1`
shows the last run), then:

```bash
# ast, not py_compile (that would write __pycache__ into the image dir)
python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' \
  ssk-deployment/images/lake-maint/lake_maint.py
# every python3 call is isolated (prints nothing)
grep -rnE 'python3 (-c|-)( |$)' ssk-deployment
# the product name in lowercase only in upstream identifiers; prints
# nothing (the brackets and the nisshi-io/ filters skip these lines)
grep -rn --exclude-dir=.terraform --exclude='*.tfstate*' 'n[i]sshi' \
  ssk-deployment | grep -vE 'nisshi-io/|/nisshi[ "`]|nisshi (cat|topic)' |
  grep -vE 'nisshi-io/|nisshi\.(schema|lake|\*)|nisshi_[a-z*]'
# retired names; expected hits only: the fixes that start the two event-mesh
# brokers (scripts/lib.sh, stop.sh), the safety rules about them (README.md,
# CLAUDE.md) and the repository URL in images/lake-maint/Dockerfile
grep -rniE --exclude-dir=.terraform --exclude='*.tfstate*' \
  -e 'm[d]m|d[e]mo|c[o]ckpit|solace[-_]1|v[p]n .?default' \
  -e 'p[i]n-images|st[a]tus\.sh|pr[e]flight\.sh|n[a]mes\.yaml' \
  -e '-[-]purge|sp[i]ke|r[e]search|PR[O]POSAL|\bG[0]\b' \
  -e 'state-[a]rchive|[^s]\.[e]nv\b' ssk-deployment
```

Chart render without a cluster (`start.sh` deletes its copy on exit): pull
the chart as `step_rustfs` does, then `helm template rustfs <chart tgz> -n
ssk-solace-lab --skip-tests -f ssk-deployment/helm/rustfs-values.yaml` with
the four `--set-string` image flags of `step_rustfs`.

After `./start.sh`: exit 0, both smoke rows `OK`, and the summary names the
build (revision, index digest, creation date) and says `run at start: ok` for
lake-maint. After `./stop.sh`: exit 0 and "Nothing left: SSK is removed."
