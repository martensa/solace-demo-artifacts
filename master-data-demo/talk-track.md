# Master Data Distribution Demo - Talk Track

About 20 minutes for architects, integration and data teams. The demo is
industry-neutral: materials and sites of a generic manufacturer. The UI
at `https://mdd.solace.lab` follows the same eight steps: step 1 (Ready)
and "What just happened" on the left, the environment on top (MDM hub,
Solace, Nisshi, the systems; every change flows through it as it
happens, and a legend under the hub names the colours), and steps 2 to
8 as tabs below it. The hub holds the controls of the whole session:
"Start live data", "Publish 20" and "Reset demo". Each tab has its
buttons and the key point to say; the keys 2 to 8 switch the tabs (not
while a field has focus), and a finished step gets a green mark and a
"Next" button to the next step.

Key message: **publish once, filter at the broker, keep every change.**

## Before the Session

- Run `./preflight.sh`, then open `https://mdd.solace.lab`: the checks of
  step 1 are green except "Kafka bridge: waiting for the first change"
  (amber until the first change of step 2), and the connection dot in the
  header is green.
- Give the browser at least 1180 x 700 pixels of page area at 100% zoom
  (full screen on a laptop): then the page fits the screen. At 900
  pixels wide or less (zooming in narrows the page) it drops the wires,
  the moving changes, the amber queue markers and the legend. Keep
  Reduce motion off (macOS: System Settings, Accessibility, Display), or
  no change moves.
- Start step 5 at least 10 minutes after an install that created the
  replay log: the first install, and one after `./uninstall.sh`, an SSK
  redeploy or a recreated solace-2 (a re-run on a healthy install keeps
  the log). The log reaches back only to its creation, so until then
  "10 minutes ago" comes from Nisshi, not the broker log.
- Optional browser tabs: `https://kafka.solace.lab` (Kafbat UI, topics
  `mdm.*`) and `https://lake.solace.lab` (RustFS console, bucket
  `lake`).
- Look at tab 8 (Compaction): it shows the last sweep the app saw and
  the next one an hour later. A sweep counts only when it removed older
  versions, and an app restart forgets it (then no time shows). If the
  next sweep is due during the session, step 8 can show it live.
- Last (opening tabs 6 to 8 marks their steps done), click "Reset demo"
  and click it again within 4 seconds to confirm: live data off, every
  system online, the new system and the own subscription removed; then,
  once the queues delivered what they still held (at most 15 seconds),
  counters, stream and log cleared, the step marks gone and the page
  back on tab 2. Data is never reset: topics, Delta tables and the
  history stay.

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

Click nothing; walk through the environment from left to right.

- The MDM hub publishes every change once to Solace (Message VPN `ssk`
  on the broker solace-2).
- The topic carries the business context, level by level: entity,
  action, version, then type and group (materials) or region and site
  (site records), then the material id. Point at the Solace box: until
  the first change it shows these levels, then the last topic.
- Five systems each have a durable queue with their own subscription.
- The broker's built-in Kafka bridge copies every change into Nisshi,
  Solace's Kafka-API broker: a change log that is kept forever and two
  compacted topics that Nisshi also writes as Delta tables. No Kafka
  Connect cluster, no ETL job.

## 2. Publish Once, Filter at the Broker

Click "Publish 20 changes", then "Publish 100" (or "Start live data" in
the hub for a steady flow).

- The header counts: published once, deliveries, the share filtered at
  the broker, records retained in Nisshi.
- Each change travels from the hub into Solace, from there into the
  rows of the systems whose subscription matches, and over the Kafka
  bridge into Nisshi (its topics and then its Delta tables light up).
  Each system row counts what it received and what the broker filtered
  away from it (columns "received" and "filtered"). The event stream
  shows every change with a dot per receiving system; the payload of
  the first one shows by itself, click another (or use the arrow keys)
  for its payload.
- Say: no system receives what it does not need, and no system filters
  in its own code. A new need is a new subscription, not a new
  interface.
- Optional: in "Try your own subscription" click
  `mdm/material/*/v1/*/ELEC/>` (or type one and click "Subscribe"):
  wildcards on any level, live. The row "Your subscription" counts its
  changes; the stream marks them with a ring. "Remove" takes it away.
- To type your own subscription (step 4's "Custom subscription" takes
  the same): `mdm/material/<action>/v1/<type>/<group>/<id>` and
  `mdm/material-site/<action>/v1/<region>/<site>/<id>`. Actions
  created, updated, discontinued; types FIN, SEMI, RAW, TRD; groups
  ELEC, MECH, CHEM, PACK; region and site EU/DE01, EU/NL01, AM/US01,
  AM/MX01, AP/CN01; ids M-100001 and up.
- Optional, at the end: "Bandwidth" (the right pane of tab 2, below "Try
  your own subscription"; scroll that pane if needed) compares every
  system taking the full feed against broker filtering, with the share
  measured here.

## 3. Outage Without Loss

Pick a system (the default is the analytics loader), click "Take
offline", then "Publish 20" a few times.

- Its row turns amber: the copies for it stop in its durable queue. The
  row counts what the queue keeps, and so does an amber marker on its
  wire, where the copies stop.
- Click "Bring online" (the same system picked): the kept changes flow
  into the row, in order, and nothing is lost.
- Say: a maintenance window of one system needs no resend from the
  source and does not slow down the others.

## 4. Onboard a New System

Pick a preset (for example "Finished goods (FIN)") or "Custom
subscription" (the topic levels are in step 2), then click
"Bootstrap and go live".

- The row "New system" first loads the latest value of every matching
  material from the compacted topic, then continues live on its
  subscription. The bars compare the full change log, the records read
  for the bootstrap and the current records that match.
- "Remove new system" undoes the step ("Reset demo" does too), so it
  can be shown again.
- Say: no extract file, no full reload from the MDM hub. The latest
  state comes from the compacted topic (one record per key, read with
  the Kafka API), the live changes from the broker, with the same
  subscription language.

## 5. Replay Into One System

Pick a system and a start time, then click "Replay". "Auto tier" picks
the source: try "10 minutes ago" first, then "6 months ago".

- Recent changes come from the broker's replay log (broker-native, no
  extra infrastructure). Any older date comes from Nisshi: the broker
  refuses a start before its log, and the result says that Nisshi took
  over.
- The replay log reaches back only to its creation: in the first 10
  minutes after an install that created it, Nisshi serves "10 minutes
  ago" too (see Before the Session).
- The time line shows the two tiers; its marker follows the start you
  pick (dates in UTC). Replayed changes flow only into the chosen
  system's row, as pale rings (from Nisshi back up the Kafka bridge
  through Solace, or straight from the broker's log); the row's
  "replayed" pill counts them, and they are listed beside the time
  line: the others and the Kafka bridge do not see them a second time.
- Say: a system that lost data, or a new version of a consumer, gets a
  replay on its own, from a date, without touching the source.
- Note: a replay from the broker log restarts the system's queue from
  the log, so it runs only while the system is online. One still
  "catching up" drops what its queue still had to deliver (the broker
  log brings back only the changes since the start; "What just
  happened" says up to how many), so wait until its row says "online"
  and the "replayed" count of a Nisshi replay into it stops rising
  (the bind drops copies not delivered yet, unnamed). For a system
  that is offline, "Auto tier" takes Nisshi: its queue keeps the replay
  behind the changes it already holds until the system is back. To
  leave room for the live changes of the outage, that replay stops
  once the queue keeps about 30,000 changes (the outage's live changes
  and earlier replays count). It names where it stopped: once the
  system is back, replay again from that day.

## 6. Long Retention

Open the tab: the chart loads by itself ("Refresh" loads it again).

- The chart shows the changes per month over two years, the current
  month in green; above it the record count, the earliest record and the
  retention setting (`retention.ms=-1`: never expires).
- Say: the history before go-live was imported once from the legacy
  system with its original timestamps (`changed_by` is `legacy-import`);
  since go-live every change has gone through Solace.
- Careful: in this lab the Kafka log of Nisshi lives in PostgreSQL; only
  the Delta tables are in object storage. Do not call it diskless.

## 7. Analytics on Delta

Opening the tab runs "Changes per month"; then try "Most changed
materials", "Catalog as of a date" with a date a year ago, and "History
of one material".

- The SQL statement is shown above the result.
- Say: the tables are written by Nisshi itself while it accepts the
  records: no connector, no second pipeline. Any Delta reader (Spark,
  Databricks, DuckDB, Trino) reads the same tables.
- Say: compaction never touches Delta, so the full history stays
  queryable while the topic keeps only the latest value.
- If asked about time travel: "Catalog as of a date" needs none. It
  counts each material in its latest version up to that date
  (`changed_at`, in the SQL `value_changed_at`), so any date of the two
  years works. Delta time travel itself reaches back only about 1 to
  2.5 hours in this lab: besides compacting the topics, the hourly
  sweep rewrites the Delta files (same rows, none removed), and the
  replaced files are vacuumed after an hour (a lab value; Delta's
  default is 7 days).

## 8. Compaction

Opening the tab inspects M-100001; type another id and click
"Inspect".

- Top: the latest value from the compacted topic. Below it: every
  version of the material from Delta.
- The left side compares the records in each compacted topic with its
  distinct keys, shows the records that go at the next sweep, and the
  time of the last sweep it saw.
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
- **How long can a system stay offline?** As long as its queue has
  room: 40 MB in this lab, tens of thousands of changes. That is more
  than an hour at the fastest live rate (10 changes per second), even
  for the Analytics loader, which takes every change. A full queue
  drops any further change for that system, but Nisshi still keeps
  every change: once the system is back, a replay (step 5) from the
  start of the outage fills the gap. A production queue is sized for
  the longest outage.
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
- No change moves along the wires, or the wires are gone: the page is
  900 pixels wide or less (zooming in narrows it), or Reduce motion is
  on (macOS: System Settings, Accessibility, Display). Rows and
  counters still update; widen the window, zoom back to 100% or turn
  Reduce motion off.
- A system shows offline: click "Bring online" in step 3. The broker can
  end a system's flow too (a broker replay that fails midway, for one):
  the log then says so, and "Bring online" binds it again. If the
  broker ends the new flow at once, "Bring online" shows its reason and
  the system stays offline; try again a little later. The new system
  has no "Bring online": onboard it again in step 4.
- "replay refused" from the broker tier: the broker did not replay from
  that start (sub code 143: the start is before the replay log was
  created; another code names its own reason). Pick "Nisshi" as the
  tier ("Auto tier" does so by itself).
- "bind failed" from the broker tier: the app could not bind the queue
  for the replay. It binds it plainly again, or the system shows
  offline (bring it online in step 3). Try again a little later; if the
  connection dot turns red, see the first entry.
- "is offline" from the broker tier: its queue keeps changes that a
  broker replay would delete; bring the system online and let it catch
  up first (its row says "online" again), or pick "Auto tier" or
  "Nisshi".
- The new system is gone after the app restarted (`./install.sh` with
  a new image, for one): the page reloads by itself; onboard it again
  in step 4.
- The counters are confusing, or a step should run again: "Reset demo"
  (click twice) goes back to the start of the script, never touching
  data. It refuses while an onboarding or a replay still runs; wait for
  it to end. While it runs, the page dims its other command controls
  and ignores clicks on them (another open page gets "the demo resets;
  try again in a moment").
- A step stays red in "Ready": run `./install.sh` again; it repairs what
  is missing and ends with a smoke test. One exception: when it stops
  with "history inconsistent" (demo topics that disagree, such as one
  lost beside live changes), only `./uninstall.sh --purge-data`, then
  `./install.sh` repairs it, which takes minutes: not during a
  session.
