# Master Data Distribution Demo

An industry-neutral demo of master data distribution on the lab: an MDM
hub publishes material changes once to Solace, the broker filters them
to each system by topic subscription, and the SSK broker (Nisshi) keeps
every change for analytics, replay and bootstrap. A web UI in Solace
style at `https://mdd.solace.lab` drives the demo.

What the presenter shows from the UI:

- publish once, filter at the broker: each system gets only its slice
- outage without loss: a durable queue keeps a system's changes
- onboarding: a new system bootstraps from the compacted topics
- replay into one system: from the broker's replay log or from Nisshi
- long retention: 24 months of changes in a log that never expires
- analytics: SQL on the Delta tables that Nisshi writes itself
- compaction: the latest value per material, older versions swept

Presenter script: [talk-track.md](talk-track.md).

## Architecture

```text
 Browser https://mdd.solace.lab
   |
 mdd-app (namespace mdd-demo): MDM hub, the systems, the UI backend
   |  SMF 172.17.0.1:55558
 solace-2, VPN ssk (SSK's; the demo adds only its own mdd* objects)
   |-- queues mdd.<system>     wildcard subscriptions per system
   |-- replay log mdd          200 MB, topics mdm/>
   |-- Kafka sender mdd-to-ssk --> ssk-0 (10.43.0.92:9092)
         mdm/>               --> mdm.changes.v1        raw, forever
         mdm/material/>      --> mdm.material.v1       lake, compacted
         mdm/material-site/> --> mdm.material-site.v1  lake, compacted
 ssk-0: Kafka log in PostgreSQL; the lake topics also append to Delta:
   s3://lake/ssk.mdm.material.v1, s3://lake/ssk.mdm.material-site.v1
```

One stream, three views: the change log keeps every change in Kafka
(replay by date), the compacted topics hold the latest value per key
(bootstrap), and the Delta tables keep the full history (analytics),
because compaction never touches Delta.

## Prerequisites

- the event mesh (`event-mesh-deployment/`), solace-2 running
- SSK (`ssk-deployment/start.sh`): `ssk-0` Ready
- the cluster infrastructure of `solace-lab-infrastructure` (ingress,
  lab CA, trust bundle, Kyverno, the registry `registry.solace.lab`)
- `docker login registry.solace.lab`, once
- CLIs: kubectl, jq, docker, terraform, curl, python3, envsubst
  (gettext), openssl, timeout (coreutils)
- internet access when the image is built (Docker Hub for the Python
  base image, PyPI for the hash-pinned wheels) and for `terraform init`
  (the `solacebroker` provider)
- one free Kafka bridge on solace-2 (the preflight counts them)
- VPN `ssk` on solace-2 without a replay log of its own (SSK creates
  none)

## Install

```bash
cd master-data-demo
./preflight.sh   # read-only checks, each failure with its fix
./install.sh     # deploy or update, then a smoke test
```

`install.sh` runs in a terminal: it adds the line
`127.0.0.1 mdd.solace.lab # master-data-demo` to `/etc/hosts` with sudo
(it asks for your password; without a terminal it prints the command).
It is idempotent: a re-run on a healthy install changes nothing, and a
re-run is the recovery after a failure, with one exception: topics that
disagree stop it with "history inconsistent" (see Lifecycle). Its
steps:

1. environment and preflight
2. image `registry.solace.lab/mdd/app`, built only when its tag (version
   plus a hash of the sources) is missing, deployed by digest
3. namespace `mdd-demo` with the Secrets `mdd-solace` (the generated
   password of client username `mdd-app`) and `mdd-lake` (a copy of the
   RustFS login of SSK)
4. a bridge hold, only when a demo topic is missing while the Kafka
   sender `mdd-to-ssk` exists, after the seed's own check (see
   Lifecycle)
5. the schema keys of the lake topics in the ConfigMap `ssk-schemas` of
   SSK (own field manager; SSK's keys stay untouched)
6. the three topics, created with the Nisshi CLI in `ssk-0`
7. the history: 24 months of changes written through the Kafka API
   with their historic timestamps, labelled as an import from the legacy
   system (`changed_by` = `legacy-import`); an interrupted seed is
   finished, a complete history is never extended
8. the demo's objects in VPN `ssk` on solace-2 (Terraform,
   `terraform/`), the client username and the Kafka bridge
9. the app, then a smoke test: one change through Solace, the change
   log, the lake topic and its Delta table
10. registry tidy and a summary with the links

Links after the install:

- demo UI: `https://mdd.solace.lab`
- topics: `https://kafka.solace.lab` (Kafbat UI of SSK, topics `mdm.*`)
- Delta tables: `https://lake.solace.lab` (RustFS console of SSK,
  bucket `lake`)

## Run the Demo

The UI keeps the environment in view: the MDM hub, Solace, Nisshi and
the systems on top, where each change flows as it happens. Step 1
(Ready) and "What just happened" sit on the left, steps 2 to 8 are tabs
below the environment (the keys 2 to 8 switch them). Each tab has its
buttons and the key point to say; the talk track has the rest:
[talk-track.md](talk-track.md).

1. Ready: broker, system queues, Kafka bridge, topics and Delta tables
2. Publish once, filter at the broker: a burst of mixed changes
3. Outage without loss: take a system offline, publish, bring it back
4. Onboard a new system: bootstrap from the compacted topics, then live
5. Replay into one system: from a start time, broker log or Nisshi
6. Long retention: changes per month over two years
7. Analytics on Delta: canned SQL, the statement is shown
8. Compaction: records against keys, the next sweep, one material's
   latest value next to its full history

"Start live data" publishes a steady trickle of changes (1 to 10 per
second), "Publish 20" a burst. "Reset demo" (click twice within 4
seconds) goes back to the start of the script: live data off, every
system online, the new system and the own subscription removed, then,
once the queues delivered what they still held (at most 15 s),
counters, stream and log cleared and the page back on tab 2. It never
touches data: topics, Delta tables and the history stay.

The page fits the screen from 1180 x 700 pixels of page area at 100%
zoom (on a laptop, full screen helps); smaller windows scroll as a
whole. At 900 pixels wide or less (zooming in narrows the page) it
shows one column, without the wires, the moving changes, the queue
markers and the legend. With Reduce motion on (macOS: System Settings,
Accessibility, Display) no change moves either; rows and counters still
update.

Compaction runs at the broker's hourly maintenance sweep
(`SSK_MAINTENANCE_INTERVAL` of SSK, 1 h). Until the next sweep a
compacted topic still holds older versions; tab 8 shows them as "gone
at the next sweep" and the time of the last sweep it saw.

## Uninstall

```bash
./uninstall.sh                # remove the demo, keep its data in SSK
./uninstall.sh --purge-data   # also delete its topics and schema keys
```

It removes, by fixed names: the namespace `mdd-demo`, the demo's
objects in VPN `ssk` on solace-2 (bottom-up through SEMP, then the local
Terraform files; the VPN and SSK's objects stay), the `/etc/hosts` line,
and the local images and registry tags of `registry.solace.lab/mdd/app`.
Nothing is forced; what cannot be removed is listed under "Left over"
and the exit code is 1.

The Delta tables always stay: deleting a table while `ssk-0` runs breaks
the broker's handle on it. `ssk-deployment/stop.sh` removes them with
the whole lake.

## Lifecycle

- **Order**: the demo lives inside SSK (its topics, schema keys and VPN
  `ssk`). Remove the demo first (`./uninstall.sh`), then SSK
  (`ssk-deployment/stop.sh`).
- **SSK redeployed** (`ssk-deployment/stop.sh`, then `start.sh`): the
  topics, the schema keys, the Delta tables and VPN `ssk` with the
  demo's objects are gone. Run `./install.sh` again: Terraform creates
  the missing objects, and the app restarts once (it lost its queues
  and its login). Should SSK's `stop.sh` report VPN `ssk` as left
  over (a demo object such as the replay log can block the delete), run
  `./uninstall.sh`, then SSK's `stop.sh` again.
- **Topics dropped under a running bridge** (Nisshi's data lost while
  VPN `ssk` kept the demo's objects): `./install.sh` first runs the
  seed's check (`python -m mdd.seed --check` in a Job). When the seed
  would stop (topics that disagree, or a clock behind the stored
  history; see History), the run stops there, and the app keeps
  running. Otherwise it stops the app, disables the Kafka sender and
  empties the bridge queues before it creates the topics, so the
  history lands first; Terraform then enables the sender again.
- **solace-2 recreated**: VPN `ssk` is gone. Run
  `ssk-deployment/start.sh`, then `./install.sh`.
- **History**: the seed is deterministic per anchor month (the month of
  the first seed; the change log's first record names it) and decides
  for the three topics together. It finishes an interrupted seed in any
  later month and never extends a complete history. As soon as one
  topic holds a live change (the smoke change, for one), all three are
  left alone, and so are seeded records the seed cannot place (written
  by another version of it, for one; the run warns). An empty topic
  beside either (deleted by hand, or an empty change log beside seeded
  lake topics) stops the seed with "history inconsistent": start over
  with `./uninstall.sh --purge-data`, then `./install.sh`. The seed
  never writes a record dated after its clock: should an interrupted
  seed have to (the clock went back since its records were written), it
  stops with "clock behind", writes nothing and names the time after
  which a re-run finishes the history.
- **Restart mark**: before a step changes what the running app depends
  on, it marks `deployment/mdd-app`: before topics are created, when the
  login `mdd-app` is gone (VPN `ssk` purged), when the Terraform plan
  creates a system queue. After the seed wrote and after the apply, the
  marks are checked again as a second net. The app step restarts the
  pod while the mark is set, in the same run or the next. When the
  Kubernetes API does not answer, the run stops rather than lose a
  mark.
- **Reinstall after `--purge-data`** in another month: the Delta tables
  keep the rows of the earlier history, so the analytics count two
  histories until SSK is redeployed.

## Names

- directory `master-data-demo/`, short id `mdd`
- Kubernetes: namespace `mdd-demo`, Deployment, Service, Certificate and
  Ingress `mdd-app`, Jobs `mdd-seed` (deleted after a successful seed;
  a failed one stays until the next run, with its log unless its
  10-minute deadline stopped it) and `mdd-seed-check` (deleted after
  use), Secrets `mdd-solace` and
  `mdd-lake`, field manager and label
  `app.kubernetes.io/part-of: master-data-demo`
- image `registry.solace.lab/mdd/app` (tag `<version>-<source hash>`)
- Solace (solace-2, inside VPN `ssk`): client username `mdd-app`,
  client and ACL profile `mdd`, queues `mdd.<system>`,
  `mdd.nisshi.<view>` and `mdd.dmq`, Kafka sender `mdd-to-ssk`, replay
  log `mdd`; topic roots `mdm/`, `mdd-replay/` and `mdd-probe/`
- topics `mdm.changes.v1`, `mdm.material.v1`, `mdm.material-site.v1`
- `/etc/hosts` marker `# master-data-demo`

## Lab-Only Trade-offs

- The UI has no login: anyone who reaches the ingress can drive the
  demo (Rancher Desktop forwards port 443 on every interface of the
  Mac).
- The app reads the RustFS login of SSK (a copy in Secret `mdd-lake`)
  and SSK's Kafka listener has no authentication.
- The demo shares VPN `ssk` with SSK: PubSub+ Standard allows 3 Message
  VPNs per broker, and solace-2 has no free one. The demo changes no
  setting of the VPN; its ACL profile `mdd` allows only the demo's topic
  roots, and its spool limits (570 MB in all) leave SSK room in the
  VPN's 1000 MB quota.
- ACL profiles cover topics, not queue binds: a client logged in as
  `mdd-app` could bind and consume SSK's queues `smoke` and
  `#DEAD_MSG_QUEUE`, which grant consume to every client. The app binds
  only `mdd.*`, and the password stays in the Secret `mdd-solace`.
  Closing the gap needs an owner and permission `no-access` on SSK's
  queues, a change in `ssk-deployment/`.
- Each system queue keeps up to 40 MB, tens of thousands of changes:
  more than an hour of live data at 10 changes per second even for the
  Analytics loader, which takes every change. Once full, the queue
  drops every further change for its system without telling the hub
  (no NACK: the publish still reaches the other queues and Nisshi), and
  the system's row still counts the dropped changes as kept. Once the
  system is back online, a replay (step 5) from the start of the outage
  fills the gap.
- Delta time travel reaches back only about 1 to 2.5 hours: besides
  compacting the topics, the hourly maintenance sweep rewrites the
  Delta files (same rows, none removed), and SSK's CronJob `lake-maint`
  (every 30 minutes) vacuums the files replaced more than an hour ago
  (a lab value; Delta's default is 7 days). "Catalog as of a date"
  (step 7) needs no time travel: it filters on `changed_at` and so
  reaches back through the whole history.

## Files

- `install.sh`, `uninstall.sh`, `preflight.sh`, `scripts/lib.sh`,
  `defaults.env` (versions; no secrets)
- `terraform/`: the demo's objects in VPN `ssk` on solace-2 (local
  state, SEMP login read at runtime from the event-mesh tfvars)
- `schemas/`: the JSON Schemas of the lake topics
- `k8s/`: namespace, app, seed Job
- `app/`: the backend (`mdd/`), the UI (`static/`), `Dockerfile` and the
  hash-pinned `requirements.txt`
