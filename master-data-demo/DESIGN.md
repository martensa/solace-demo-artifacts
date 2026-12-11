# Master Data Distribution Demo - Design

Status: agreed on 2026-12-09 (decisions below), installed on the lab
on 2026-12-10. Every item marked "spike" has a result from the running
lab under "Spikes Before the Build" (one question of spike 4 stays
open); the facts come from the upstream Nisshi source (main, December
2026), the Solace documentation and this repository.

## Goal

An industry- and customer-neutral demo of master data distribution with
a Solace-styled web UI. From the UI the presenter shows:

- publish once, filter at the broker: every system gets only its slice
- long retention: every change is kept, with no expiry
- replay: from a chosen date into one chosen system
- topic compaction: the latest value per material
- analytics: SQL on the Delta tables that Nisshi writes, without a
  connector or an ETL job

It runs on the existing lab and changes neither `event-mesh-deployment/`
nor `ssk-deployment/`:

- event mesh: broker solace-2, the demo's own objects inside VPN `ssk`
  of SSK (D5)
- SSK: Nisshi broker `ssk-0` (Kafka API, PostgreSQL log) and its Delta
  lake on RustFS
- lab Kubernetes: ingress-nginx, cert-manager with the lab CA, the
  registry `registry.solace.lab`, Kyverno

The look: dark navy, Solace green `#00c895`, header KPIs, a demo script
sidebar and a flow stage. No "diskless" claims: in this lab the Kafka
log lives in PostgreSQL; only the Delta tables are in object storage.

## Decisions (owner, 2026-12-09)

- **D1 schemas**: the demo adds its own keys (`<topic>.json`) to the
  ConfigMap `ssk-schemas` with its own field manager. `ssk-deployment/`
  stays unchanged and `ssk-0` is not restarted: the broker reads a
  schema file again on every validation, and the projected volume shows
  a new key after a minute or two (spike). The keys survive a re-run of
  `ssk-deployment/start.sh`; after `ssk-deployment/stop.sh` the demo is
  installed again.
- **D2 compaction cadence**: the sweep stays hourly
  (`SSK_MAINTENANCE_INTERVAL=1h`). The UI shows the superseded records
  as "older versions, gone at the next sweep" and offers an instant
  latest-value view next to it.
- **D3 replay**: two tiers, the Solace replay log `mdd` (recent
  changes, broker-native) and Nisshi (any date, Kafka API).
- **D4 history**: `install.sh` loads 24 months of changes with historic
  timestamps through the Kafka API once (labelled as an import from the
  legacy system).
- **D5 VPN** (2026-12-10): solace-2 runs PubSub+ Standard, which allows
  3 Message VPNs per broker; `default`, `amartens-test` and `ssk` use
  them (solace-1: `default`, `amartens-test`, `sam`). The demo adds its
  own objects to VPN `ssk` (names `mdd*`), like the SAM demos in VPN
  `sam`, and never changes an attribute of the VPN or deletes it. Its
  ACL profile limits topics only; queue binds are not ACL-controlled,
  so the login `mdd-app` could bind SSK's queues (README, Lab-Only
  Trade-offs).

## Demo Script

1. **Ready**: broker, consumers, Nisshi topics and Delta tables show
   green; the Kafka bridge turns green with the first change (step 2).
2. **Publish once, filter at the broker**: the MDM hub publishes a burst
   of mixed changes. Each system receives only what its subscription
   selects; the header shows deliveries and the share filtered at the
   broker.
3. **Outage without loss**: take the analytics loader offline (its
   durable queue keeps collecting), publish changes, bring it back: the
   queue drains, nothing is lost.
4. **Onboard a new system**: a new system bootstraps from the compacted
   topic (one record per material instead of the whole history), then
   continues live on its own subscription. No full reload from the
   source system.
5. **Replay**: pick a system and a start time. Recent changes come from
   the broker's replay log, any older date from Nisshi. Only the chosen
   system receives the replayed changes.
6. **Long retention**: the change log keeps every change forever: 24
   months of history, earliest record, record count, changes per month.
7. **Analytics on Delta**: SQL on the tables Nisshi writes: changes per
   month, most changed materials, the whole catalog as of a past date.
8. **Compaction**: per compacted topic the records in the log against
   the distinct keys, the records written since the last hourly sweep,
   and the time of the next one. A discontinued material keeps its last
   value (soft delete).
9. Optional, later: **versioned model**: v2 events side by side; only the
   pilot system subscribes to v2.

## Architecture

```text
 Browser https://mdd.solace.lab (ingress, lab CA)
   |  SSE (state; items: stream rows, log lines)  +  POST commands
 mdd-app (pod, namespace mdd-demo, Python 3.13, FastAPI, 1 replica)
   |-- MDM hub simulator --SMF 172.17.0.1:55558--> solace-2, VPN ssk
   |-- consumers: one flow per system queue, a direct tap mdm/>, mdd-replay/>
   |-- Kafka client --> ssk.ssk-solace-lab:9092 (offsets, replay, counts)
   |-- deltalake SQL --> rustfs-svc.ssk-solace-lab:9000, bucket lake
 solace-2, VPN ssk (SSK's; the demo's objects only):
   queues per system (wildcard subscriptions), replay log (mdm/>),
   Kafka sender mdd-to-ssk --> ssk-0 (10.43.0.92:9092):
     queue mdd.nisshi.changes       --> mdm.changes.v1   (raw, forever)
     queue mdd.nisshi.material      --> mdm.material.v1  (lake, compact)
     queue mdd.nisshi.material-site --> mdm.material-site.v1 (lake, compact)
 ssk-0: Kafka log in PostgreSQL; lake topics also append to Delta:
     s3://lake/ssk.mdm.material.v1, s3://lake/ssk.mdm.material-site.v1
```

One stream, three views: the raw change log keeps every change in Kafka
(replay by date), the compacted topics serve the latest value per key
(bootstrap), and the Delta tables keep the full history (analytics),
because compaction never touches Delta.

## Names

- directory `master-data-demo/`, short id `mdd`
- Kubernetes: namespace `mdd-demo`, Deployment and Service `mdd-app`,
  field manager and label `app.kubernetes.io/part-of: master-data-demo`
- UI host `mdd.solace.lab`; `/etc/hosts` marker `# master-data-demo`
- image `registry.solace.lab/mdd/app`, deployed by digest
- Solace, inside VPN `ssk` on solace-2: client username `mdd-app`,
  client and ACL profile `mdd`, Kafka sender `mdd-to-ssk`, queues
  `mdd.<system>`, `mdd.nisshi.<view>` and `mdd.dmq`, replay log `mdd`
- topic roots `mdm/` (master data management), `mdd-replay/` (replays
  into one system) and `mdd-probe/` (the SMF round trip of
  `python -m mdd.probe smf`); Kafka topics `mdm.*.v1`

## Data Model

Two entities, enough for filtering by type and by site:

- **material** (global record), key `M-100001` ...: name, type
  (`FIN`, `SEMI`, `RAW`, `TRD`), group (for example `ELEC`, `MECH`,
  `CHEM`, `PACK`), base unit, gross weight in grams, GTIN, status
  (`ACTIVE`, `BLOCKED`, `DISCONTINUED`), list price and currency
- **material-site** (site extension), key `DE01/M-100001`: region and
  site (`EU`: `DE01`, `NL01`; `AM`: `US01`, `MX01`; `AP`: `CN01`), site
  status, procurement (`MAKE`, `BUY`), safety stock, reorder point,
  lead time

Every event carries `event_id`, `entity`, `action` (`created`,
`updated`, `discontinued`), `version` (per key, increasing),
`changed_at` and `changed_by`. Rules forced by the lake writer (Arrow
types come from the values, and the first write fixes the Delta schema):

- every field always present, never `null`, no empty arrays
- one JSON type per field: integers for counts, strings for decimals
  (`"149.90"`), strings for timestamps (RFC 3339, UTC)
- a strict JSON Schema per lake topic: all fields required,
  `additionalProperties: false`, `pattern` or `enum` instead of `format`
  (`format` is not enforced); the key is a JSON string
- every record has a key: a lake topic takes keys always or never
- deletes are soft (status `DISCONTINUED`): a lake topic rejects a null
  value (tombstone)
- a new field means a new topic version (`.v2`); the Delta schema of a
  topic never changes
- the publisher validates every event against the same schema before it
  publishes, because one invalid record fails its whole Kafka batch

## Topics and Broker-Side Filtering

```text
mdm/material/{action}/v1/{type}/{group}/{materialId}
mdm/material-site/{action}/v1/{region}/{site}/{materialId}
```

Systems (durable exclusive queues, created by Terraform):

- E-commerce / PIM: `mdm/material/*/v1/FIN/>`
- Procurement: `mdm/material/*/v1/RAW/>`, `mdm/material/*/v1/TRD/>`
- Plant DE01: `mdm/material-site/*/v1/EU/DE01/>`
- Americas warehouses: `mdm/material-site/*/v1/AM/>`
- Analytics loader: `mdm/>` (the outage step)
- New system (step 4): a queue whose subscription is chosen in the UI.
  Queue subscriptions outlive the app, the new system does not: the
  app removes them when it stops, and at start it removes the UI's
  presets and what a crashed process of the same pod recorded in
  `/tmp` (an emptyDir), then keeps the queue bound while it is hidden,
  so nothing left on it can fill it. A subscription a call could not
  remove, or may have added before it failed, stays on record until a
  later call, the stop or the next start removes it
- Try your own subscription: a direct subscription, editable in the UI

Every system queue also subscribes `mdd-replay/<system>/>`. Replays
from Nisshi are published there, outside `mdm/`, so neither the bridge
queues nor the replay log copy them a second time.

## Solace: the Demo's Objects in VPN `ssk`

Own Terraform root in `master-data-demo/terraform/` (the ssk pattern:
provider `solacebroker` 1.3.0, local state, SEMP login read at runtime
from the event-mesh tfvars and never copied or printed). VPN `ssk`
belongs to `ssk-deployment` (D5): no resource of this root is the VPN or
one of SSK's objects, and no VPN attribute is set. SSK's VPN already
has basic authentication internal and SMF on.

- client profile `mdd` (guaranteed send and receive; no endpoint create)
  and ACL profile `mdd` (connect allowed; publish and subscribe only
  below `mdm/>`, `mdd-replay/>` and `mdd-probe/>`, so the app cannot
  publish or subscribe to SSK's `smoke/` topics; queue binds are not
  covered by ACLs); the VPN's `default` objects stay untouched (a
  Terraform PUT would reset them)
- client username `mdd-app`: created by `install.sh` through SEMP, not
  by Terraform, so the Terraform state holds no secret. Its password is
  generated once and kept only in the Kubernetes Secret `mdd-solace`.
- the system queues (40 MB each), the three bridge queues (40 MB each)
  and the dead message queue `mdd.dmq` (10 MB; `#DEAD_MSG_QUEUE` is
  SSK's). A full system queue drops only its own copy
  (`reject_msg_to_sender_on_discard_behavior` never), so one offline
  system never blocks the others. A full bridge queue (Nisshi down for
  hours) refuses the hub's publish (when-queue-enabled, the SEMP
  default, set explicitly): the change then reaches no one, so the
  change log never lacks a change that a system got.
- replay log `mdd`: 200 MB, ingress and egress on, topic filter
  `mdm/>`; a VPN holds at most one replay log, and the preflight fails
  when VPN `ssk` holds another
- spool: the demo's limits add up to 570 MB of the VPN's 1000 MB quota;
  SSK's own queues need at most 110 MB
- Kafka sender `mdd-to-ssk` (bootstrap `10.43.0.92:9092`, no TLS, no
  authentication, ack all, idempotence on (spike), explicit partition
  0) with three queue bindings:
  - `mdd.nisshi.changes` (`mdm/>`) to `mdm.changes.v1`, key = the whole
    Solace topic `${topic()}` (replay rebuilds the topic from it)
  - `mdd.nisshi.material` to `mdm.material.v1`, key = the JSON-quoted
    material id, `"${topic(-1)}"` (in Terraform `$${`)
  - `mdd.nisshi.material-site` to `mdm.material-site.v1`, key =
    `"${topic(-2)}/${topic(-1)}"`
- the publisher sends payloads as bytes (a Python `bytearray`): a `str`
  becomes an SDT text payload, and SDT maps never reach Kafka. Its
  messaging service generates sender timestamps, which become the Kafka
  record timestamps (spike).

The demo uses one Kafka bridge; solace-2 has 10, SSK uses 2. The
preflight counts the senders and receivers of every VPN except the
demo's own sender. Avoid `userPropertyAsString` in keys: 10.25.0.208 has a
known corrupt-key bug that 10.26.5 fixed.

## Nisshi Topics

All with 1 partition and `max.message.bytes=1048588`, created by
`install.sh` with the Nisshi CLI in `ssk-0` (auto-create is off; an
existing topic is kept):

- `mdm.changes.v1`: raw (`nisshi.schema.validation=false`),
  `cleanup.policy=delete`, `retention.ms=-1` (keep forever). Byte-exact,
  any payload shape, never in Delta.
- `mdm.material.v1` and `mdm.material-site.v1`: lake topics with their
  schema in `ssk-schemas` (D1), `cleanup.policy=compact`,
  `retention.ms=-1`, `nisshi.lake.z_order=key`,
  `nisshi.lake.normalize=true` and
  `nisshi.lake.normalize.separator=_`. Delta columns: `meta_day`,
  `meta_month`, `meta_partition`, `meta_timestamp` (RFC 3339 string with
  `+00:00`), `meta_year`, `key` (the id without quotes) and
  `value_<field>` in alphabetical order.

Nisshi behaviour the design relies on:

- compaction keeps the newest record per key at the hourly sweep; the
  survivors keep their offsets, so the compacted log has gaps; the
  sweep cannot be triggered
- compaction, retention and DeleteRecords change only the Kafka log;
  the Delta table only grows
- a schema violation answers INVALID_RECORD for the whole batch; a
  changed value shape fails the produce (UNKNOWN_SERVER_ERROR)
- lake rows are at-least-once, without an offset column: queries
  deduplicate by `event_id` and order by `version`
- Delta time travel lasts only about 1 to 2.5 h (the sweep rewrites
  files, lake-maint vacuums): "as of" queries filter on `changed_at`
- ListOffsets by timestamp returns the first offset at or after the
  time, or -1 (nothing to replay); history is written oldest first, so
  timestamps never go back in offset order
- a timestamp more than 1 h in the future is rejected; there is no lower
  bound, so the history seed can use timestamps two years back

## How Each Feature Works

- **Filtering**: real Solace subscriptions; every consumer card counts
  received and filtered messages, the stage animates each delivery.
  Since the last reset (the new system: since its onboarding) a card
  counts what its flow received, the replays among them (Nisshi's by
  their `mdd-replay/` topic, the broker's by a sender timestamp older
  than the bind of its last broker replay) and the live changes its
  queue keeps: while the system is offline, and after "Bring online"
  until the queue has delivered them. A live change routed while the
  queue still delivers what it kept or what a broker replay put in it
  counts when routed; that drain ends when the queue delivers the
  newest such change (by its message id, the event id) or one sent
  later. Its live share is received minus replayed plus those kept
  live changes; the header's deliveries add up these shares, filtered
  is the rest of what each system could have received. At start the
  queues first deliver what they kept from before it (at most 15 s;
  the header reads "starting", the commands that act on the broker
  answer 409 and live traffic starts once it ends), and the counters
  begin after that.
- **Long retention**: `retention.ms=-1` on the change log. The panel
  reads the topic configs (DescribeConfigs), the earliest and latest
  offsets and the first record's timestamp, and plots changes per month
  from Delta.
- **History (D4)**: a one-shot Job of the app image writes 24 months of
  changes oldest first through the Kafka API: the change log gets the
  Solace topic as key, the lake topics the JSON-quoted ids, all with
  historic record timestamps, in large batches (one Delta commit per
  batch). The timeline is deterministic per anchor month: it starts 24
  months before it (the first change exactly at that month's start, so
  the change log's first record names the anchor) and runs to the
  anchor month's end, cut one hour before now. The seed decides for the
  three topics together, from their newest records: all empty, write
  this month's history; a live change in one (any record the seed did
  not write), leave all three alone; only seeded records, place them in
  the anchor's timeline: the lake topics hold exactly the changes up to
  the change log's newest one (a complete history, never extended, so a
  running app stays current) or a seed was interrupted, and every topic
  is finished up to the cut, in any later month too. Records the seed
  cannot place (another anchor or generator) are left alone when no
  topic is empty, and `install.sh` warns. An empty topic beside a live
  change, or beside records the seed cannot place, stops it ("history
  inconsistent", exit 1): only a fresh start repairs that. History lies
  in the past: should an interrupted seed have to write a record dated
  after the clock (it went back more than an hour since), the seed
  stops without writing ("clock behind", exit 1) and names the time
  after which a re-run finishes. `--check` decides without writing;
  `install.sh` runs it before a bridge hold.
- **Replay from Nisshi**: the backend uses a throwaway consumer group
  (librdkafka needs a `group.id`) and never commits. It looks up the
  start offset by timestamp, assigns partition 0 at that offset, reads
  up to the end offset taken at the start, keeps the records whose
  topic (the key) matches the target's subscriptions, and republishes
  them to `mdd-replay/<system>/...`. While the system is offline (at
  the start, or from the moment it goes offline), the replay fills its
  queue only up to about 30,000 changes in all (what the queue keeps
  already counts), about half of its 40 MB: the queue also keeps the
  live changes of the outage, and a full queue discards without
  telling the publisher. It then stops and names where it stopped;
  once the system is online, a replay from that day goes on.
- **Replay from the broker (D3)**: client-initiated replay on the
  system's exclusive queue (Python API `ReplayStrategy.time_based`, whole
  seconds). The bind first empties the queue, then the log replays what
  the queue's subscriptions select. A start before the log's creation
  is refused (sub code 143) and shown as such. Only for a system that
  is online: the queue of an offline system keeps changes the bind
  would delete, so "Broker log" is refused there and "Auto tier" takes
  Nisshi, whose replay waits on the queue behind them.
- **Compaction (D2)**: per compacted topic the panel counts the records
  in the log and the distinct keys, detects a sweep when the record
  count drops, and shows the next one an hour later. A material
  inspector shows its latest value (compacted topic) next to its full
  history (Delta). Bootstrap (step 4) reads the compacted topic from the
  beginning.
- **Delta analytics**: SQL through deltalake's QueryBuilder (DataFusion)
  on the two tables, reloaded for every query (vacuum removes replaced
  files). The UI offers parameterised canned queries. QueryBuilder also
  accepts DDL, so free SQL is offered only behind a strict guard (one
  read-only SELECT on the two tables) or not at all.

## Backend

One Python 3.13 pod (`mdd-app`), FastAPI on port 8080, one replica (the
SSE fan-out is in process). Pinned like SSK: `python:3.13-slim` by
digest (solace-pubsubplus has no musl wheel), binary wheels
hash-locked (solace-pubsubplus, confluent-kafka, deltalake with
arro3-core as in lake-maint, fastapi, uvicorn, jsonschema), non-root,
read-only root file system, `enableServiceLinks: false` (deltalake
reads every environment name). Parts:

- MDM hub simulator: the golden records (restored from the compacted
  topics at start; 200 materials at the initial load, about 380 at
  go-live, 5 sites), change and burst generators, persistent publish
  with acknowledgements
- consumers: one flow per system queue (online/offline = bind/unbind;
  a flow the broker ends, a broker replay that fails midway for one,
  turns the system offline with a note, and so does a refused broker
  replay whose queue cannot be bound again), a direct tap on `mdm/>`
  and `mdd-replay/>` for the event stream
- Nisshi: offsets, configs, counts, replay reader, bootstrap reader,
  history seed (D4)
- lake: table stats (version, files, rows), canned queries
- API: `GET /` (static UI), `GET /api/meta` (systems, queries, sweep
  interval, the step 4 presets), `GET /api/events` (SSE; the stream
  opens with the id `<boot>-<seq>` of its start and each batch has
  one, so a reconnect resumes after `Last-Event-ID` instead of
  resending the ring; after an app restart the page reloads),
  `POST /api/cmd/*` (demo script), `POST /api/query/<id>` (canned lake
  queries), `GET /api/material/<id>` (inspector), `POST /api/smoke`
  (install check: one change through Solace, Nisshi and Delta),
  `GET /healthz` (probes)

No SEMP from the pod: queue backlog, bridge lag and replay state come
from the backend's own counters, the Kafka offsets and the replay
errors, so the SEMP login stays on the Mac.

## UI

Static HTML, CSS and vanilla JavaScript, served by the backend: no build
step, no CDN, no web fonts, DOM built with `textContent` only.

- header: mark, title, subtitle "Publish once - filter at the broker -
  keep every change", KPIs (published once, deliveries, filtered at the
  broker, retained in Nisshi), connection dot (green connected, amber
  starting, red connecting or, once the broker session ended for good,
  "broker session lost: restart the app")
- sidebar: demo script with action buttons, live traffic, reset (UI
  counters only, never data), "What just happened"
- stage: MDM hub, Solace (VPN, topic anatomy, last topic), the systems;
  below the broker the Kafka bridge and the Nisshi node with its three
  topics
- panels: latest value (compaction), long retention, Delta analytics,
  event stream with payload view, and a neutral version of the business
  value calculator ("Bandwidth": assumptions as inputs, no currency
  presets); the replay result shows under step 5 in the sidebar

## Install, Uninstall, Preflight

bash 3.2, `set -euo pipefail`, shellcheck clean, idempotent, numbered
steps, never prune or force, deletes only by fixed names, no root (sudo
only for the `/etc/hosts` line, only in a terminal).

- `preflight.sh`: platform (ClusterIssuer `solace-lab-ca-issuer`,
  IngressClass `nginx`, node architecture); SSK (no SSK script running,
  `ssk-0` Ready, Service `ssk` at `10.43.0.92:9092`, ConfigMap
  `ssk-schemas`, Secret `rustfs-secret`); docker and the registry
  login; solace-2 (SEMP, one free Kafka bridge, VPN `ssk` present
  without a foreign replay log, the demo's sender only with the local
  Terraform state); the ingress host; the clock of solace-2; the hosts
  line
- `install.sh`: preflight, image build and push, namespace and
  Secrets, a bridge hold (only when the demo's sender exists but a topic
  is missing: after the seed's check, app stopped, sender disabled,
  bridge queues emptied, so the history lands first), schema keys (D1),
  topics,
  history seed (D4; after the kubelet has refreshed `/schema`, judged by
  the time the keys changed, since the broker image has no shell),
  Terraform (the demo's objects in VPN `ssk`, enables the sender),
  client username, app (restarted while a lasting restart mark is set:
  written before topics are created, when the login is gone (VPN `ssk`
  purged) and when the Terraform plan creates a system queue, checked
  again after the seed wrote and after the apply; the checks fail
  closed),
  smoke test through the app (one change into the change log, the lake
  topic and Delta), registry tidy, links
- `uninstall.sh`: namespace, the demo's objects in VPN `ssk` (by name,
  bottom-up through SEMP; never the VPN or SSK's objects), hosts line,
  local images and registry tags; `--purge-data` also deletes the
  topics and the schema keys. The Delta tables stay (deleting one while
  `ssk-0` runs breaks the broker's table handle); a new install appends
  to them, and a history of another month then doubles the analytics
  counts until `ssk-deployment/stop.sh` clears the lake.

Lifecycle: `ssk-deployment/stop.sh` wipes the Nisshi topics, schemas,
Delta tables and VPN `ssk` with the demo's objects, and a recreated
solace-2 loses VPN `ssk`; after `ssk-deployment/start.sh`, `install.sh`
re-creates everything. Remove the demo before SSK: whether a remaining
demo object (the replay log, the client username) blocks SSK's VPN
delete is not tested.

## Spikes Before the Build

1. Lab up: Rancher Desktop, solace-1 and solace-2, `ssk-0` Ready; free
   Kafka bridges on solace-2; a fourth VPN on solace-2 is accepted.
   Result (2026-12-10): refused, `MAX_NUM_EXCEEDED` (PubSub+ Standard,
   3 VPNs); hence D5.
2. A pod reaches solace-2 SMF at `172.17.0.1:55558`.
   Result (2026-12-10): yes; the app's session runs there (install,
   smoke test, live UI).
3. Sender into the raw change log with key `${topic()}`: the payload
   bytes and the sender timestamp arrive unchanged.
   Result (2026-12-11, read only, the last 250 live changes): every
   value is byte for byte the canonical JSON the hub published, every
   key the whole Solace topic, no headers. The record timestamps are
   CreateTime, 0 to 27 ms after `changed_at`, and equal for the same
   change in the change log and its lake topic (two bindings): the
   sender timestamp, not the bridge's clock.
4. Sender into a lake topic with the JSON-quoted key: a Delta row
   appears; what the sender does with a rejected record (does the queue
   stall?); idempotence on. Fallback: bridge only into raw topics, the
   backend loads the lake topics.
   Result: a Delta row appears (smoke test 2026-12-10: change log
   1.5 s, lake topic 2.5 s, Delta 2.6 s); all 1,389 records of the two
   lake topics carry the JSON-quoted key, the Delta column `key` the
   bare id, and the live ones the change log's bytes and timestamp
   (2026-12-11). Idempotence on works. A rejected record was not
   provoked: the hub validates every event first, and only the
   diagnostic `python -m mdd.probe raw` could send an invalid payload
   below `mdm/`, so the sender's answer stays open. No fallback needed.
5. D1: a demo key in `ssk-schemas` reaches a running `ssk-0` and
   survives a re-run of `ssk-deployment/start.sh`.
   Result: the demo's keys (field manager `master-data-demo`, applied
   2026-12-10) reached `ssk-0` without a restart (running since
   2026-12-09). `start.sh` was not re-run; a server-side dry run of
   its apply (field manager `ssk-deployment`, only its own key) keeps
   both demo keys (2026-12-11).
6. Reading a compacted log (offset gaps) and counting its keys.
   Result (2026-12-11): yes; `mdm.material.v1` holds 384 records for
   384 keys across 8,147 offsets (284 gaps), `mdm.material-site.v1`
   1,005 for 1,005 across 11,465 (851 gaps); before the last sweep
   (2026-12-10) the first held 402 records for its 384 keys.
7. ListOffsets by timestamp and assign from a pod; historic timestamps.
   Result (2026-12-11): yes; the change log starts at
   2024-12-01T00:00:00Z (the history seed), lookups 30, 365 and 700
   days later return the first offset at or after the time, a time
   tomorrow returns -1. A replay from Nisshi ran live (2026-12-10).
8. deltalake QueryBuilder against RustFS from a pod (window functions,
   `to_timestamp` on `meta_timestamp`).
   Result (2026-12-11): yes; the five canned queries run (`QUALIFY
   row_number() OVER`, `FILTER`, `UNION ALL`), and
   `date_trunc('month', to_timestamp(meta_timestamp))` reads the
   `+00:00` strings. The queries group by the `changed_at` string.
9. D3: replay log and client-initiated replay on 10.25.
   Result (2026-12-10): yes; a broker replay into E-commerce from ten
   minutes back delivered 8 changes, to that system only.

## Out of Scope for Now

- DMR to solace-1 (a two-site story), MQTT or REST publishers (VPN
  `ssk` has its MQTT and REST listeners off, and the demo changes no VPN
  attribute, D5)
- Event Portal model, Grafana dashboard, slides, CI for this directory

## Build Plan

1. spikes (above), each with a recorded result
2. platform: Terraform, schemas, topics, scripts, Kubernetes manifests
3. backend
4. UI
5. README and talk track
6. end-to-end run on the lab and an independent review; commit and push
   only on the owner's OK
