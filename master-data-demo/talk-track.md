# Master Data Distribution Demo - Talk Track

About 20 minutes for architects, integration and data teams. The demo is
industry-neutral: materials and sites of a generic manufacturer. The UI
at `https://mdd.solace.lab` lists the same eight steps in its sidebar;
each step has its buttons, and "What just happened" below the script
explains every action in one line.

Key message: **publish once, filter at the broker, keep every change.**

## Before the Session

- Run `./preflight.sh`, then open `https://mdd.solace.lab`: the checks of
  step 1 are green except "Kafka bridge: waiting for the first change"
  (amber until the first change of step 2), and the connection dot in the
  header is green.
- Optional tabs: `https://kafka.solace.lab` (Kafbat UI, topics `mdm.*`)
  and `https://lake.solace.lab` (RustFS console, bucket `lake`).
- Rehearsed step 4? Restart the app
  (`kubectl -n mdd-demo rollout restart deployment/mdd-app`): the new
  system starts hidden again, and the open page reloads by itself.
- Click "Reset counters" (UI counters only, never data).
- Look at the compaction panel: it shows the last sweep the app saw and
  the next one an hour later. A sweep counts only when it removed older
  versions, and an app restart forgets it (then no time shows). If the
  next sweep is due during the session, step 8 can show it live.

## Opening (1 minute)

Master data changes in one place, the MDM hub, and many systems need it:
e-commerce, procurement, plants, warehouses, analytics. The usual
answers are nightly files, point-to-point APIs or every system polling
the hub. Each new system then means a new interface and a full reload,
and nobody keeps the history of the changes.

This demo shows one stream instead: the hub publishes each change once,
the broker gives every system exactly its slice, and the same stream is
kept forever for replay, bootstrap and analytics.

## 1. Ready

Click nothing; walk through the stage from left to right.

- The MDM hub publishes every change once to Solace (Message VPN `ssk`
  on the broker solace-2).
- The topic carries the business context, level by level: entity,
  action, version, then type and group (materials) or region and site
  (site records), then the material id. Point at the topic anatomy.
- Five systems each have a durable queue with their own subscription.
- The broker's built-in Kafka bridge copies every change into Nisshi,
  Solace's Kafka-API broker: a change log that is kept forever and two
  compacted topics that Nisshi also writes as Delta tables. No Kafka
  Connect cluster, no ETL job.

## 2. Publish Once, Filter at the Broker

Click "Publish 20 changes", then "Publish 100".

- The header counts: published once, deliveries, the share filtered at
  the broker, records retained in Nisshi.
- Each system card counts what it received and what the broker kept
  away from it. The event stream shows every change; click one for its
  payload.
- Say: no system receives what it does not need, and no system filters
  in its own code. A new need is a new subscription, not a new
  interface.
- Optional: in "Try your own subscription" type
  `mdm/material/*/v1/*/ELEC/>` and click "Subscribe": wildcards on any
  level, live.
- Optional, at the end: the bandwidth card compares every system taking
  the full feed against broker filtering, with the share measured here.

## 3. Outage Without Loss

Pick a system (the default is the analytics loader), click "Take
offline", then "Publish 20" a few times.

- The card shows the backlog growing in its durable queue.
- Click "Bring online": the queue drains in order, nothing is lost.
- Say: a maintenance window of one system needs no resend from the
  source and does not slow down the others.

## 4. Onboard a New System

Pick a preset (for example "Finished goods (FIN)") or "Custom
subscription", then click "Bootstrap and go live".

- The new card first loads the latest value of every matching material
  from the compacted topic, then continues live on its subscription.
- Say: no extract file, no full reload from the MDM hub. The latest
  state comes from the compacted topic (one record per key, read with
  the Kafka API), the live changes from the broker, with the same
  subscription language.

## 5. Replay Into One System

Pick a system and a start time, then click "Replay". "Auto tier" picks
the source: try "10 minutes ago" first, then "6 months ago".

- Recent changes come from the broker's replay log (broker-native, no
  extra infrastructure). Any older date comes from Nisshi.
- Only the chosen system's card counts replayed messages: the others
  and the Kafka bridge do not see them a second time.
- Say: a system that lost data, or a new version of a consumer, gets a
  replay on its own, from a date, without touching the source.
- Note: a replay from the broker log restarts the system's queue from
  the log, so it runs only while the system is online. For a system
  that is offline, "Auto tier" takes Nisshi: its queue keeps the replay
  behind the changes it already holds until the system is back. To
  leave room for the live changes of the outage, that replay stops
  once the queue keeps about 30,000 changes (the outage's live changes
  and earlier replays count). It names where it stopped: once the
  system is back, replay again from that day.

## 6. Long Retention

Click "Show".

- The chart shows the changes per month over two years; the panel shows
  the earliest record, the record count and the retention setting
  (`retention.ms=-1`: never expires).
- Say: the history before go-live was imported once from the legacy
  system with its original timestamps (`changed_by` is `legacy-import`);
  since go-live every change has gone through Solace.
- Careful: in this lab the Kafka log of Nisshi lives in PostgreSQL; only
  the Delta tables are in object storage. Do not call it diskless.

## 7. Analytics on Delta

Click "Run a query" (changes per month), then try "Most changed
materials", "Catalog as of a date" with a date a year ago, and "History
of one material".

- The SQL statement is shown above the result.
- Say: the tables are written by Nisshi itself while it accepts the
  records: no connector, no second pipeline. Any Delta reader (Spark,
  Databricks, DuckDB, Trino) reads the same tables.
- Say: compaction never touches Delta, so the full history stays
  queryable while the topic keeps only the latest value.

## 8. Compaction

Click "Inspect M-100001".

- Top: the latest value from the compacted topic. Below it: every
  version of the material from Delta.
- The compaction panel compares the records in each compacted topic
  with its distinct keys, shows the records that go at the next sweep,
  and the time of the last sweep it saw.
- Say: the compacted topic is the bootstrap source of step 4. A
  discontinued material keeps its last value (soft delete); the lake
  topics take no tombstones.

## Closing (1 minute)

One publish from the source, three views of the same stream:

- the systems: live, filtered at the broker, durable (Solace)
- the latest state: compacted topics, for bootstrap (Nisshi)
- the history: the change log for replay and Delta for analytics
  (Nisshi)

## Questions You May Get

- **Why not Kafka alone?** Hierarchical topics with wildcards filter at
  the broker, each system has its own durable queue, and the replay log
  serves recent replays. The Kafka API serves the consumers of history
  and analytics.
- **Exactly once?** The bridge delivers at least once. Every event
  carries an `event_id` and a per-key `version`; consumers deduplicate
  by `event_id`, as the Delta queries do.
- **Schema changes?** A new field means a new topic version (`.v2`)
  next to `.v1`; the Delta schema of a topic never changes, and a pilot
  system subscribes to v2 first.
- **How fast is compaction?** The broker sweeps hourly in this lab; the
  interval is a broker setting.
- **Deletes?** Master data is discontinued, not deleted: status
  `DISCONTINUED`, the last value stays.
- **Security?** The lab has no login on the UI, and all systems of the
  demo share one client username (`mdd-app`) and one ACL profile
  (`mdd`), inside VPN `ssk`, which the demo shares with SSK. A
  production setup gives each system its own client username and ACL
  profile, TLS, and single sign-on.

## If Something Goes Wrong

- The connection dot turns red (step 1: "no answer from the app"):
  the UI reconnects by itself within seconds, and after an app restart
  it reloads the page; reload it yourself if the dot stays red. Yellow
  "starting" after a restart: the queues first deliver what they kept
  (at most 15 s), then it turns green. Red "broker session lost:
  restart the app": the app gave up its broker session; restart it
  (`kubectl -n mdd-demo rollout restart deployment/mdd-app`).
- A system shows offline: click "Bring online" in step 3. The broker can
  end a system's flow too (a broker replay that fails midway, for one):
  the log then says so, and "Bring online" binds it again. The new
  system has no "Bring online": onboard it again in step 4.
- "Replay refused" from the broker tier (the start is before the replay
  log was created): pick "Nisshi" as the tier.
- "is offline" from the broker tier: its queue keeps changes that a
  broker replay would delete; bring the system online first, or pick
  "Auto tier" or "Nisshi".
- The new system is gone after the app restarted (`./install.sh` with
  a new image, for one): the page reloads by itself; onboard it again
  in step 4.
- The counters are confusing: "Reset counters" (UI only).
- A step stays red in "Ready": run `./install.sh` again; it repairs what
  is missing and ends with a smoke test. One exception: when it stops
  with "history inconsistent" (demo topics that disagree, such as one
  lost beside live changes), only `./uninstall.sh --purge-data`, then
  `./install.sh` repairs it, which takes minutes: not during a
  session.
