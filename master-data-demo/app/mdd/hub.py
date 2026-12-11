"""The demo's state and its workers: the MDM hub publisher, the Nisshi
and Delta pollers, replay and onboarding jobs.

Solace callbacks and the workers run on threads; everything they share
sits behind one lock. The SSE clients pull from a sequence-numbered ring
(stream rows, log lines) plus a state snapshot.

Counters per system, since the last reset (the new system: since its
onboarding): received (every message its flow got), replayed (the
replays among them), held (the live changes its queue keeps while it is
offline), undrained (what it kept and has not delivered yet after "Bring
online": that comes first) and needed = received - replayed + held +
undrained, the live changes the broker routed to it. The header's
deliveries are the sum of needed. At start the queues first deliver what
they kept from before it; the counters begin after that.
"""

from __future__ import annotations

import json
import logging
import os
import random
import threading
import time
import uuid
from collections import deque
from datetime import datetime, timedelta, timezone

from . import nisshi
from .catalog import encode, iso_ms, key_of, topic_of
from .config import (LAKE_TOPICS, NEW_SYSTEM, NEW_SYSTEM_PRESETS, REPLAY_ROOT,
                     SYSTEMS, TOPIC_CHANGES, Settings)
from .lake import Lake
from .restore import read_latest, restore_catalog
from .schemas import Schemas
from .solace_io import Mesh, why
from .topics import any_match, valid_subscription

log = logging.getLogger("mdd.hub")

ALL_SYSTEMS = [*SYSTEMS, NEW_SYSTEM]
STREAM_KEEP = 400
LOG_KEEP = 60
SWEEP_INTERVAL = timedelta(hours=1)  # ssk-deployment SSK_MAINTENANCE_INTERVAL
TIERS = ("auto", "broker", "nisshi")
# What a Nisshi replay may leave on the queue of an offline system:
# about half of its 40 MB (terraform/locals.tf system_queue_mb, ~0.5 KB a
# change); the rest stays free for the live changes of the outage. A full
# queue discards without telling the publisher.
OFFLINE_KEEP_MAX = 30_000
# At start: the queues deliver what they kept from before it, until no
# delivery for SETTLE_QUIET_S (at most SETTLE_MAX_S).
SETTLE_QUIET_S = 1.0
SETTLE_MAX_S = 15.0
# What this pod added to mdd.new-system and may have left there: /tmp is
# an emptyDir, so a restart of the container finds it and removes it.
NEW_SYSTEM_STATE = "mdd-new-system.json"


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _event_id(value: bytes | None) -> str:
    """The event id of a change-log record; empty when it is no change."""
    try:
        ev = json.loads(value) if value else None
    except ValueError:
        return ""
    return str(ev.get("event_id", "")) if isinstance(ev, dict) else ""


def _key(ev: dict) -> str:
    try:
        return key_of(ev) if "entity" in ev else ""
    except (KeyError, TypeError):
        return ""


class Hub:
    def __init__(self, settings: Settings):
        self.s = settings
        self.schemas = Schemas(settings.schema_dir)
        self.lake = Lake(settings)
        self.lock = threading.RLock()
        self.publish_lock = threading.Lock()   # one change at a time, versions in order
        self.bind_lock = threading.Lock()      # binds, unbinds, subscription changes
        self.boot_id = uuid.uuid4().hex[:12]   # SSE event ids are <boot>-<seq>
        self.seq = 0
        self.ring: deque = deque(maxlen=STREAM_KEEP)
        self.logs: deque = deque(maxlen=LOG_KEEP)
        self.catalog = None
        self.mesh = Mesh(settings, self._sink)
        self.ready = False
        self.error = ""
        self.traffic_rate = 0.0
        self.published = 0
        self.base_published = 0
        zero = {n: 0 for n in ALL_SYSTEMS}
        self.base = dict(zero)            # received at the last reset (UI only)
        self.base_replayed = dict(zero)   # replayed at the last reset
        self.base_pub = dict(zero)        # published at the last reset or onboarding
        self.base_held = dict(zero)       # live changes held at the last reset
        self.offline_since: dict[str, int] = {}       # system -> published count
        self.held = dict(zero)            # live changes kept on an offline queue
        self.held_replay = dict(zero)     # replays kept there
        # system -> its live count (received - replayed) once the changes
        # its queue kept are delivered: they come first after "Bring online"
        # (or an accepted broker replay), and the live changes routed
        # meanwhile wait behind them, so those count when routed too
        self.kept_until: dict[str, int] = {}
        # system -> (event id, sender time) of the newest live change so
        # counted: once its queue delivers it, or a live change sent later,
        # nothing kept is left in front (FIFO) and the drain is over
        self.behind: dict[str, tuple] = {}
        # system -> (sender time, event ids sent in that millisecond) of the
        # last live change its queue delivered: the tap is one thread for
        # all copies and can see a change after its queue delivered it
        self.last_live: dict[str, tuple] = {}
        # system -> bind time (ms) of its last accepted broker replay: a
        # change sent before it was delivered before the bind or deleted
        # by it, so its queue neither keeps it nor has it ahead of anything
        self.replay_mark: dict[str, int] = {}
        self.last_copy: dict[str, tuple] = {}   # the same as last_live, Nisshi copies
        # system -> (event id, sender time) of its last live deliveries: a
        # late tap of one of them counts as delivered, whatever the clock did
        # meanwhile (a copy of its payload sent again, probe raw, does not)
        self.recent: dict[str, deque] = {n: deque(maxlen=256) for n in ALL_SYSTEMS}
        self.last_topic: dict[str, str] = {n: "" for n in ALL_SYSTEMS}
        self.new_subs: list[str] = []     # the card's; mesh.new_subs is the queue's
        self.custom = {"topic": "", "count": 0}
        self.kafka: dict = {}
        self.compaction: dict = {}
        self.sweeps: dict[str, str] = {}
        self.lake_stats: dict = {}
        self.jobs: dict[str, dict] = {}
        self._stop = threading.Event()

    # --- start and stop --------------------------------------------------
    def start(self) -> None:
        threading.Thread(target=self._boot, name="boot", daemon=True).start()

    def _boot(self) -> None:
        while not self._stop.is_set():
            try:
                if self.catalog is None:
                    cat, stats = restore_catalog(self.s.kafka_bootstrap, random.Random())
                    with self.lock:
                        self.catalog = cat
                    self.note(f"Golden records restored from the compacted topics: "
                              f"{len(cat.materials)} materials, {len(cat.sites)} site records "
                              f"({sum(s['records'] for s in stats)} records read).")
                with self.lock:
                    # a flow the broker ended in a failed attempt must not
                    # outlive it: this attempt binds every queue afresh
                    self.offline_since.clear()
                    for n in ALL_SYSTEMS:
                        self.held[n] = self.held_replay[n] = 0
                self.mesh.connect()
                for name in SYSTEMS:
                    self.mesh.start_system(name)
                self._reset_new_system()
                self._settle()
                if self._stop.is_set():
                    return
                self.ready, self.error = True, ""
                self.note(f"Connected to VPN {self.s.solace_vpn}; every system queue is bound.")
                break
            except Exception as e:  # noqa: BLE001 - keep retrying, show why
                self.error = f"{type(e).__name__}: {why(e)}"
                log.warning("boot: %s", self.error)
                try:
                    self.mesh.close()   # the retry starts with a fresh session
                except Exception as ce:  # noqa: BLE001
                    log.warning("boot: close: %s", ce)
                self._stop.wait(5)
        for target, name in ((self._traffic, "traffic"), (self._poll_kafka, "kafka"),
                             (self._poll_lake, "lake")):
            threading.Thread(target=target, name=name, daemon=True).start()

    def stop(self) -> None:
        self._stop.set()
        self.ready = False   # commands refuse from here on, also under bind_lock
        # The queue outlives the pod, the new system does not: its
        # subscriptions go with it (a container restart removes what is
        # left, see NEW_SYSTEM_STATE).
        try:
            with self.bind_lock:
                if self.mesh.connected() and (self.mesh.new_subs or self.mesh.new_left):
                    self._set_new_subs([])
        except Exception as e:  # noqa: BLE001
            log.warning("stop: new system: %s", e)
        try:
            self.mesh.close()
        except Exception:  # noqa: BLE001
            pass

    def _require_ready(self) -> None:
        if self.ready:
            return
        if self._stop.is_set():
            raise RuntimeError("the app is stopping")
        if self.mesh.connected():
            raise RuntimeError("starting: the queues deliver what they kept; "
                               "try again in a few seconds")
        raise RuntimeError("not connected yet")

    def _settle(self) -> None:
        """Before the first publish: let the queues deliver what they kept
        from before this start (a system left offline by the earlier pod,
        for one), then begin the counters after it."""
        t0 = quiet_from = time.monotonic()
        last, settled = None, False
        while not self._stop.is_set():
            received, _ = self.mesh.counts()
            total, now = sum(received.values()), time.monotonic()
            if total != last:
                last, quiet_from = total, now
            elif now - quiet_from >= SETTLE_QUIET_S:
                settled = True
                break
            if now - t0 >= SETTLE_MAX_S:
                break
            time.sleep(0.2)
        with self.lock:
            received, replayed = self.mesh.counts()
            for n in ALL_SYSTEMS:
                self._baseline(n, received, replayed)
            self.base_published = self.published
        kept = sum(received.values())
        if kept:
            self.note(f"The queues delivered {kept} changes they kept from before this "
                      f"start; the counters begin after them."
                      + ("" if settled else " They still deliver: Reset counters once "
                         "they are done."))

    # --- the new system's queue -------------------------------------------
    def _state_path(self):
        return self.s.state_dir / NEW_SYSTEM_STATE

    def _save_new_subs(self, subs: list[str]) -> None:
        path = self._state_path()
        try:
            if subs:
                tmp = path.with_name(path.name + ".tmp")
                tmp.write_text(json.dumps(list(dict.fromkeys(subs))))
                os.replace(tmp, path)
            else:
                path.unlink(missing_ok=True)
        except OSError as e:
            log.warning("new system state %s: %s", path, e)

    def _saved_new_subs(self) -> list[str]:
        try:
            subs = json.loads(self._state_path().read_text())
        except (OSError, ValueError):
            return []
        if not isinstance(subs, list):
            return []
        return [t for t in subs if isinstance(t, str) and valid_subscription(t)]

    def _set_new_subs(self, topics: list[str], stale=()) -> None:
        """Make `topics` the new system's subscriptions (bind_lock held).
        The card and the state file follow what may be on the queue, also
        when the call fails midway."""
        try:
            self.mesh.set_new_system_subscriptions(topics, stale)
        finally:
            self._save_new_subs([*self.mesh.new_subs, *self.mesh.new_left])
            with self.lock:
                self.new_subs = list(self.mesh.new_subs)

    def _reset_new_system(self) -> None:
        """Bind mdd.new-system while it is hidden, so a subscription left
        on it cannot fill it, and remove the subscriptions an earlier
        process of this pod added, and the presets of the UI."""
        with self.bind_lock:
            saved = self._saved_new_subs()
            try:
                self._set_new_subs([], stale=[*NEW_SYSTEM_PRESETS, *saved])
            except Exception as e:  # noqa: BLE001 - step 4 and the stop try again
                log.warning("mdd.%s: %s", NEW_SYSTEM, e)
                self.note(f"Queue mdd.{NEW_SYSTEM} not bound yet ({type(e).__name__}: {why(e)}); "
                          f"step 4 binds it and removes what an earlier start left there.")
                return
            left = list(self.mesh.new_left)
        removed = [t for t in saved if t not in left]
        if removed:
            self.note(f"Subscriptions of the earlier new system removed from "
                      f"mdd.{NEW_SYSTEM}: {', '.join(removed)}.")
        if left:
            self.note(f"Not removed from mdd.{NEW_SYSTEM} yet: {', '.join(left)}; "
                      f"step 4 and the next stop try again.")

    # --- ring and log ------------------------------------------------------
    def _push(self, kind: str, item: dict) -> None:
        with self.lock:
            self.seq += 1
            item = {"seq": self.seq, "kind": kind, **item}
            (self.logs if kind == "log" else self.ring).append(item)

    def note(self, text: str) -> None:
        log.info("%s", text)
        self._push("log", {"t": iso_ms(_now()), "text": text})

    def since(self, seq: int) -> list[dict]:
        with self.lock:
            return [i for i in (*self.ring, *self.logs) if i["seq"] > seq]

    # --- Solace callbacks (API threads) -------------------------------------
    def _sink(self, e: dict) -> None:
        kind = e.get("kind")
        if kind == "tap":
            topic = e["topic"]
            try:
                ev = json.loads(e["payload"])
            except ValueError:
                ev = {}
            if not isinstance(ev, dict):
                ev = {}
            replay = topic.startswith(REPLAY_ROOT + "/")
            if replay:
                # mdd-replay/<system>/<live topic>: only that system's queue
                parts = topic.split("/", 2)
                who = [parts[1]] if len(parts) == 3 and parts[1] in ALL_SYSTEMS else []
            else:
                who = [n for n in SYSTEMS if any_match(SYSTEMS[n]["subscriptions"], topic)]
                if self.new_subs and any_match(self.new_subs, topic):
                    who.append(NEW_SYSTEM)
            eid, sent = ev.get("event_id"), e.get("sent")
            eid = eid if isinstance(eid, str) and eid else None
            with self.lock:
                for n in who:
                    mark = self.replay_mark.get(n)
                    # (only while solace_io keeps its mark too: it drops it
                    # after a clock step back of more than 60 s)
                    if (mark is not None and sent is not None
                            and sent < mark <= time.time() * 1000 + 60_000
                            and self.mesh.replay_before.get(n) is not None):
                        continue
                    if n in self.offline_since:
                        if replay:
                            if not self._delivered(n, eid, sent, self.last_copy):
                                self.held_replay[n] += 1
                        elif not self._delivered(n, eid, sent):
                            # (a late tap of a change delivered before the
                            # system went offline: its queue keeps nothing)
                            self.held[n] += 1
                    elif not replay and n in self.kept_until:
                        if self._delivered(n, eid, sent):
                            # the queue delivered it already, so all it kept
                            # came before (FIFO): the drain is over
                            self.kept_until.pop(n)
                            self.behind.pop(n, None)
                        else:
                            # its queue may still deliver what it kept (live
                            # changes or replays): this change waits behind
                            # it, so it counts as routed now, like the kept
                            # ones (a reset meanwhile leaves it behind); the
                            # drain ends when the queue delivers it
                            self.kept_until[n] += 1
                            # after a clock step back the millisecond order
                            # no longer holds: end the drain by the id only
                            last = self.last_live.get(n)
                            back = (last is not None and last[0] is not None
                                    and last[0] > time.time() * 1000)
                            self.behind[n] = (eid, None if back else sent)
            self._push("stream", {
                "t": iso_ms(_now()), "topic": topic, "replay": replay,
                "entity": ev.get("entity", ""), "action": ev.get("action", ""),
                "key": _key(ev),
                "version": ev.get("version", 0), "event_id": ev.get("event_id", ""),
                "by": ev.get("changed_by", ""), "size": len(e["payload"]),
                "who": who, "payload": e["payload"].decode(errors="replace")[:2000],
            })
        elif kind == "delivery":
            n = e["system"]
            with self.lock:
                self.last_topic[n] = e["topic"]
                table = (self.last_copy if e["topic"].startswith(REPLAY_ROOT + "/")
                         else None if e.get("replay") else self.last_live)
                if table is not None:
                    mid, sent = e.get("id"), e.get("sent")
                    if table is self.last_live and mid is not None:
                        self.recent[n].append((mid, sent))
                    last = table.get(n)
                    if sent is not None and last is not None and last[0] == sent:
                        last[1].add(mid)              # the same millisecond
                    else:
                        table[n] = (sent, {mid})
                mark = self.behind.get(n)
                if (mark and not e.get("replay") and n not in self.offline_since
                        and ((mark[0] is not None and e.get("id") == mark[0])
                             or (mark[1] is not None and e.get("sent") is not None
                                 and e["sent"] > mark[1]))):
                    # the newest change counted ahead, or one sent after it
                    # (same millisecond: not enough): the queue has drained
                    self.kept_until.pop(n, None)
                    self.behind.pop(n, None)
        elif kind == "custom":
            with self.lock:
                self.custom["count"] += 1
        elif kind == "publish-failed":
            self.note(f"Publish failed: {e.get('error')}")
        elif kind == "flow-down":
            n = e.get("system", "")
            if n in SYSTEMS:
                with self.lock:
                    if n not in self.offline_since:
                        self.offline_since[n] = self.published
                        self.held[n] = self.held_replay[n] = 0
                self.note(f"The broker ended the flow of mdd.{n} ({e.get('error')}): "
                          f"{SYSTEMS[n]['label']} is offline, its queue keeps collecting. "
                          f"Bring it online in step 3.")
            else:
                self.note(f"The broker ended the flow of mdd.{n} ({e.get('error')}); "
                          f"step 4 binds it again.")

    # --- publishing (MDM hub) -------------------------------------------------
    def _publish_one(self):
        """One change of the hub; None on a schema violation. The publish
        lock keeps the versions of a key in order on the wire: the traffic
        thread and a burst publish at the same time."""
        with self.publish_lock:
            with self.lock:
                ch = self.catalog.change(_now())
            errs = self.schemas.errors(ch.event)
            if errs:
                self.note(f"Not published, schema violation: {errs[0]}")
                return None
            self.mesh.publish(ch.topic, encode(ch.event), ch.event["event_id"])
            with self.lock:
                self.published += 1
        return ch

    def publish_changes(self, count: int) -> int:
        self._require_ready()
        done = 0
        for _ in range(count):
            try:
                ch = self._publish_one()
            except Exception as e:  # noqa: BLE001 - session down, for one
                raise RuntimeError(f"publish failed after {done} of {count} "
                                   f"changes: {type(e).__name__}: {e}") from e
            done += ch is not None
        return done

    def _traffic(self) -> None:
        credit = 0.0
        while not self._stop.wait(0.2):
            rate = self.traffic_rate
            if rate <= 0 or not self.ready:
                credit = 0.0
                continue
            credit += rate * 0.2
            n = int(credit)
            if n:
                credit -= n
                try:
                    self.publish_changes(n)
                except Exception as e:  # noqa: BLE001
                    log.warning("traffic: %s", e)

    def set_traffic(self, rate: float) -> None:
        self.traffic_rate = max(0.0, min(rate, 50.0))
        self.note(f"Live traffic {'on, %g changes/s' % self.traffic_rate if rate else 'off'}.")

    # --- systems ------------------------------------------------------------
    def set_online(self, name: str, online: bool) -> None:
        if name not in SYSTEMS:
            raise ValueError("unknown system")
        self._require_ready()
        label = SYSTEMS[name]["label"]
        with self.bind_lock:
            self._require_ready()
            if online:
                if name not in self.offline_since and self.mesh.online(name):
                    return
                # unbound: its live count stays put until the bind
                received, replayed = self.mesh.counts()
                live0 = received.get(name, 0) - replayed.get(name, 0)
                self.mesh.start_system(name)
                with self.lock:
                    waiting = 0
                    if name in self.offline_since:
                        waiting = self.held[name] + self.held_replay[name]
                        # the kept changes count as routed until delivered;
                        # an earlier mark lies in front of them now
                        self.kept_until[name] = (max(self.kept_until.get(name, 0), live0)
                                                 + self.held[name])
                        self.behind.pop(name, None)
                        self.offline_since.pop(name)
                self.note(f"{label} is back: its queue mdd.{name} delivers the "
                          f"{waiting} changes it kept, in order.")
            else:
                if name in self.offline_since:
                    return
                self.mesh.stop_system(name)
                with self.lock:
                    self.offline_since[name] = self.published
                    self.held[name] = self.held_replay[name] = 0
                self.note(f"{label} is offline. Its durable queue keeps collecting its slice.")

    def set_custom(self, topic: str) -> None:
        if topic and not valid_subscription(topic):
            raise ValueError("invalid subscription: levels below mdm/, * and > as wildcards")
        self._require_ready()
        with self.bind_lock:
            self._require_ready()
            self.mesh.set_custom(topic)
            with self.lock:
                self.custom = {"topic": topic, "count": 0}

    def _offline_room(self, n: str) -> int:
        """How many more changes the queue of offline system n may keep
        from a replay (OFFLINE_KEEP_MAX in all)."""
        with self.lock:
            received, replayed = self.mesh.counts()
            return max(0, OFFLINE_KEEP_MAX - self.held[n] - self.held_replay[n]
                       - self._undrained(n, received, replayed))

    def _delivered(self, n: str, event_id, sent, table=None) -> bool:
        """Whether the queue of n delivered this live change already: it
        did, or one sent in a later millisecond (FIFO). Call with the lock."""
        if table is None and event_id is not None and (
                (event_id, sent) in self.recent[n] if sent is not None
                else any(m == event_id for m, _ in self.recent[n])):
            return True    # one of its last live deliveries (clock independent)
        last = (self.last_live if table is None else table).get(n)
        if last is None:
            return False
        if (event_id is not None and event_id in last[1]
                and (sent is None or sent == last[0])):
            return True    # (Nisshi copies of one change share its id: same ms only)
        return (sent is not None and last[0] is not None and last[0] > sent
                and last[0] <= time.time() * 1000)   # not after a clock step back

    def _undrained(self, n: str, received: dict, replayed: dict) -> int:
        """Changes the queue of n kept and has not delivered yet since
        "Bring online" (call with the lock)."""
        live = received.get(n, 0) - replayed.get(n, 0)
        return max(0, self.kept_until.get(n, 0) - live)

    def _baseline(self, n: str, received: dict, replayed: dict) -> None:
        """The counters of system n start at zero (call with the lock)."""
        self.base[n] = received.get(n, 0)
        self.base_replayed[n] = replayed.get(n, 0)
        self.base_pub[n] = self.published
        self.base_held[n] = ((self.held[n] if n in self.offline_since else 0)
                             + self._undrained(n, received, replayed))

    def reset(self) -> None:
        with self.lock:
            received, replayed = self.mesh.counts()
            for n in ALL_SYSTEMS:
                self._baseline(n, received, replayed)
            self.base_published = self.published
            self.custom["count"] = 0
        self.note("Counters reset (UI only; queues, topics and tables are untouched).")

    # --- onboarding (demo step 4) ---------------------------------------------
    def onboard(self, subscriptions: list) -> None:
        subs = list(dict.fromkeys(s.strip() for s in subscriptions
                                  if isinstance(s, str) and s.strip()))
        if not subs or not all(valid_subscription(s) for s in subs):
            raise ValueError("invalid subscription: levels below mdm/, * and > as wildcards")
        self._require_ready()
        self._job("onboard", self._onboard, subs)

    def _onboard(self, job: dict, subs: list[str]) -> None:
        t0 = time.monotonic()
        current, read = 0, 0
        for topic in LAKE_TOPICS.values():
            latest, st = read_latest(self.s.kafka_bootstrap, topic)
            read += st["records"]
            current += sum(1 for ev in latest.values()
                           if any_match(subs, topic_of(ev)))
        with self.lock:
            changes = self.kafka.get(TOPIC_CHANGES, {}).get("records", 0)
        job.update(current=current, read=read, changes=changes,
                   seconds=round(time.monotonic() - t0, 1))
        with self.bind_lock:
            self._require_ready()   # not after stop() removed the subscriptions
            before, ok = list(self.new_subs), False
            try:
                self._set_new_subs(subs)
                ok = True
            finally:
                if ok or self.new_subs != before:
                    with self.lock:
                        received, replayed = self.mesh.counts()
                        self._baseline(NEW_SYSTEM, received, replayed)
                        self.last_topic[NEW_SYSTEM] = ""
        self.note(f"New system bootstrapped {current} current records from the compacted "
                  f"topics ({read} records read, not the {changes} changes of the full "
                  f"log) in {job['seconds']} s, and is live on {', '.join(subs)}.")

    # --- replay (demo step 5) -----------------------------------------------------
    def replay(self, system: str, start: datetime, tier: str) -> None:
        if system not in SYSTEMS:
            raise ValueError("unknown system")
        if tier not in TIERS:
            raise ValueError("unknown tier: auto, broker or nisshi")
        if start > _now():
            raise ValueError("start lies in the future")
        self._require_ready()
        if tier == "broker" and not self.mesh.online(system):
            raise ValueError(f"{SYSTEMS[system]['label']} is offline: a broker replay "
                             f"restarts its queue and would drop the changes it keeps. "
                             f"Bring it online first, or replay from Nisshi.")
        self._job("replay", self._replay, system, start, tier)

    def _replay(self, job: dict, system: str, start: datetime, tier: str) -> None:
        label = SYSTEMS[system]["label"]
        job.update(system=system, start=iso_ms(start))
        if tier in ("auto", "broker"):
            # A broker replay first empties the queue: never for a system
            # whose queue keeps changes (offline), so checked and bound in
            # one step against a concurrent "Take offline".
            unbound = False
            with self.bind_lock:
                self._require_ready()
                online = self.mesh.online(system)
                reason = (self.mesh.replay_system(system, start) if online else
                          "offline: a broker replay would empty the queue it keeps")
                if reason is None:
                    with self.lock:
                        # The queue starts over: of the kept changes the last
                        # reset left behind (base_held), only those delivered
                        # since (they come first) still count; the rest is gone.
                        received, replayed = self.mesh.counts()
                        since = ((received.get(system, 0) - replayed.get(system, 0))
                                 - (self.base[system] - self.base_replayed[system]))
                        self.base_held[system] = min(self.base_held[system], max(0, since))
                        # the replay log fills the queue: live changes routed
                        # meanwhile wait behind it, as behind kept ones
                        self.kept_until[system] = (received.get(system, 0)
                                                   - replayed.get(system, 0))
                        self.behind.pop(system, None)
                        mark = self.mesh.replay_before.get(system)
                        if mark is not None:
                            self.replay_mark[system] = mark
                elif online and not self.mesh.online(system):
                    # refused, and the queue could not be bound again: it
                    # keeps collecting, as for "Take offline"
                    with self.lock:
                        if system not in self.offline_since:
                            self.offline_since[system] = self.published
                            self.held[system] = self.held_replay[system] = 0
                    unbound = True
            if unbound:
                self.note(f"mdd.{system} could not be bound again after the refused replay: "
                          f"{label} is offline, its queue keeps collecting. Bring it online "
                          f"in step 3.")
            if reason is None:
                job.update(tier="broker")
                self.note(f"Broker replay: the replay log of VPN {self.s.solace_vpn} "
                          f"re-delivers every change since {iso_ms(start)} that {label} "
                          f"subscribes to.")
                return
            job.update(broker=reason)
            if tier == "broker":
                raise RuntimeError(reason)
            if online:
                self.note(f"Replay log does not reach back to {iso_ms(start)} ({reason}); "
                          f"Nisshi takes over.")
            else:
                self.note(f"{label} is offline: a broker replay would empty the queue that "
                          f"keeps its changes, so Nisshi replays into it; the queue holds "
                          f"the replay until {label} is back.")
        job.update(tier="nisshi")
        subs = SYSTEMS[system]["subscriptions"]
        c = nisshi.reader(self.s.kafka_bootstrap, "mdd-app-replay")
        sent = scanned = 0
        room = None   # `sent` at which an offline queue is full enough
        stopped_at = None
        t0 = time.monotonic()
        try:
            off = nisshi.offset_for_time(c, TOPIC_CHANGES, int(start.timestamp() * 1000))
            low, high = nisshi.watermarks(c, TOPIC_CHANGES)
            job.update(first_offset=off, end_offset=high)
            if off >= 0:
                for m in nisshi.read(c, TOPIC_CHANGES, off, high):
                    topic = (m.key() or b"").decode(errors="replace")
                    value = m.value()
                    if value and topic and any_match(subs, topic):
                        # An offline queue keeps the replay: within its room
                        # only, from the moment the system is offline (at the
                        # start, or since: "Take offline", a flow that ended).
                        if system not in self.offline_since:
                            room = None
                        else:
                            if room is None:
                                room = sent + self._offline_room(system)
                            if sent >= room:
                                stopped_at = m.timestamp()[1]
                                break
                        self.mesh.publish(f"{REPLAY_ROOT}/{system}/{topic}", value,
                                          _event_id(value))
                        sent += 1
                    scanned += 1
                    if scanned % 500 == 0:
                        job.update(scanned=scanned, sent=sent)
        finally:
            c.close()
        job.update(scanned=scanned, sent=sent, seconds=round(time.monotonic() - t0, 1))
        if stopped_at is not None:
            resume = iso_ms(datetime.fromtimestamp(stopped_at / 1000, timezone.utc))
            job.update(capped=True, resume=resume, cap=OFFLINE_KEEP_MAX)
            self.note(f"Nisshi replay stopped at {resume} after {sent} changes: while {label} "
                      f"is offline, a replay fills its queue only up to about "
                      f"{OFFLINE_KEEP_MAX:,} changes (what it keeps already counts), so room "
                      f"for the live changes of the outage stays. Bring {label} online, then "
                      f"replay again from that day (\"A date...\").")
            return
        self.note(f"Nisshi replay: {sent} of {scanned} changes since {iso_ms(start)} "
                  f"matched {label} and were re-published to {REPLAY_ROOT}/{system}/>.")

    # --- jobs -------------------------------------------------------------------
    def _job(self, kind: str, fn, *args) -> None:
        with self.lock:
            cur = self.jobs.get(kind)
            if cur and cur.get("state") == "running":
                raise RuntimeError(f"a {kind} is already running")
            job = {"state": "running", "started": iso_ms(_now())}
            self.jobs[kind] = job

        def run():
            try:
                fn(job, *args)
                job["state"] = "done"
            except Exception as e:  # noqa: BLE001
                job.update(state="failed", error=f"{type(e).__name__}: {why(e)}")
                self.note(f"{kind.capitalize()} failed: {job['error']}")
        threading.Thread(target=run, name=kind, daemon=True).start()

    # --- install smoke test (install.sh, last step) --------------------------------
    def smoke(self, timeout_s: float = 90.0) -> dict:
        """One change of the hub through Solace into the change log, the
        lake topic of its entity and the Delta table behind it."""
        self._require_ready()
        c = nisshi.reader(self.s.kafka_bootstrap, "mdd-app-smoke")
        try:
            # end offsets before the change: its records lie at or after them
            ends = {t: nisshi.watermarks(c, t)[1]
                    for t in (TOPIC_CHANGES, *LAKE_TOPICS.values())}
            t0 = time.monotonic()
            ch = self._publish_one()
            if ch is None:
                raise RuntimeError("schema violation (see the log)")
            ev = ch.event
            out = {"event_id": ev["event_id"], "topic": ch.topic, "entity": ev["entity"],
                   "steps": {}}
            needle = ev["event_id"].encode()
            pending = {t: ends[t] for t in (TOPIC_CHANGES, LAKE_TOPICS[ev["entity"]])}
            while pending and time.monotonic() - t0 < timeout_s:
                for t, off in list(pending.items()):
                    high = nisshi.watermarks(c, t)[1]
                    try:
                        for m in nisshi.read(c, t, off, high, idle_s=5):
                            pending[t] = m.offset() + 1
                            if needle in (m.value() or b""):
                                out["steps"][t] = {
                                    "seconds": round(time.monotonic() - t0, 1),
                                    "key": (m.key() or b"").decode(errors="replace")}
                                pending.pop(t)
                                break
                    except TimeoutError:
                        pass
                if pending:
                    time.sleep(0.5)
        finally:
            c.close()
        while not pending and time.monotonic() - t0 < timeout_s:
            if self.lake.has_event(ev["entity"], ev["event_id"]):
                out["steps"]["delta"] = {"seconds": round(time.monotonic() - t0, 1)}
                break
            time.sleep(2)
        out["ok"] = len(out["steps"]) == 3
        self.note(f"Smoke test {'passed' if out['ok'] else 'FAILED'}: change "
                  f"{ev['event_id'][:8]} reached " + (", ".join(out["steps"]) or "nothing")
                  + f" within {timeout_s:.0f} s.")
        return out

    # --- inspector ----------------------------------------------------------------
    def inspect(self, material_id: str) -> dict:
        latest, st = read_latest(self.s.kafka_bootstrap, LAKE_TOPICS["material"])
        hist = self.lake.run("material_history", {"material_id": material_id})
        return {"material_id": material_id, "latest": latest.get(material_id),
                "compacted": st, "history": hist}

    # --- pollers ------------------------------------------------------------------
    def _poll_kafka(self) -> None:
        c = nisshi.reader(self.s.kafka_bootstrap, "mdd-app-stats")
        a = nisshi.admin(self.s.kafka_bootstrap)
        topics = [TOPIC_CHANGES, *LAKE_TOPICS.values()]
        configs: dict = {}
        first_ts: dict = {}
        next_cfg = next_comp = 0.0
        while not self._stop.is_set():
            now = time.monotonic()
            try:
                if now >= next_cfg:
                    configs = nisshi.topic_configs(a, topics)
                    next_cfg = now + 300
                stats = {}
                for t in topics:
                    low, high = nisshi.watermarks(c, t)
                    if t not in first_ts and high > low:
                        for m in nisshi.read(c, t, low, low + 1):
                            first_ts[t] = m.timestamp()[1]
                    stats[t] = {"low": low, "high": high, "config": configs.get(t, {}),
                                "first_ts": first_ts.get(t)}
                stats[TOPIC_CHANGES]["records"] = (stats[TOPIC_CHANGES]["high"]
                                                   - stats[TOPIC_CHANGES]["low"])
                with self.lock:
                    self.kafka = stats
            except Exception as e:  # noqa: BLE001
                log.warning("kafka poll: %s", e)
            # its own schedule: a failing compaction read must neither stop
            # the offsets above nor run every 5 s
            if now >= next_comp:
                try:
                    self._compaction()
                    next_comp = now + 120
                except Exception as e:  # noqa: BLE001
                    log.warning("compaction read: %s", e)
                    next_comp = now + 30
            self._stop.wait(5)
        c.close()

    def _compaction(self) -> None:
        out = {}
        for entity, topic in LAKE_TOPICS.items():
            _, st = read_latest(self.s.kafka_bootstrap, topic)
            prev = self.compaction.get(topic)
            if prev and st["records"] < prev["records"] and st["high"] >= prev["high"]:
                self.sweeps[topic] = iso_ms(_now())
                self.note(f"Compaction sweep seen on {topic}: {prev['records']} -> "
                          f"{st['records']} records for {st['keys']} keys.")
            st["last_sweep"] = self.sweeps.get(topic)
            out[topic] = st
        with self.lock:
            self.compaction = out

    def _poll_lake(self) -> None:
        while not self._stop.is_set():
            try:
                stats = self.lake.stats()
                rows = self.lake.count_rows()
                for name, r in rows.items():
                    if r is not None:
                        stats[name].update(r)
                with self.lock:
                    self.lake_stats = stats
            except Exception as e:  # noqa: BLE001
                log.warning("lake poll: %s", e)
            self._stop.wait(30)

    # --- snapshot ---------------------------------------------------------------------
    def snapshot(self) -> dict:
        with self.lock:
            received, replayed = self.mesh.counts()
            systems = []
            deliveries = naive = 0
            for n in ALL_SYSTEMS:
                if n == NEW_SYSTEM and not self.new_subs:
                    continue
                offline = n in self.offline_since
                got = received.get(n, 0) - self.base[n]
                rep = replayed.get(n, 0) - self.base_replayed[n]
                held = self.held[n] if offline else 0
                held_rep = self.held_replay[n] if offline else 0
                undrained = self._undrained(n, received, replayed)
                needed = max(0, got - rep + held + undrained - self.base_held[n])
                pub = self.published - self.base_pub[n]
                deliveries += needed
                naive += pub
                systems.append({
                    "name": n,
                    "label": SYSTEMS[n]["label"] if n in SYSTEMS else "New system",
                    "subscriptions": (SYSTEMS[n]["subscriptions"] if n in SYSTEMS
                                      else self.new_subs),
                    "queue": f"mdd.{n}",
                    "online": self.mesh.online(n),
                    "received": got,
                    "replayed": rep,
                    "backlog": held + held_rep + undrained,
                    "needed": needed,
                    "published": pub,
                    "last_topic": self.last_topic.get(n, ""),
                })
            return {
                "ready": self.ready, "error": self.error,
                "connected": self.mesh.connected(),
                "broker": {"host": self.s.solace_host, "vpn": self.s.solace_vpn},
                "kpi": {"published": self.published - self.base_published,
                        "deliveries": deliveries, "naive": naive,
                        "persisted": self.mesh.stats["persisted"],
                        "failed": self.mesh.stats["failed"]},
                "traffic": self.traffic_rate,
                "systems": systems,
                "custom": dict(self.custom),
                "kafka": self.kafka,
                "compaction": self.compaction,
                "sweep_interval_s": int(SWEEP_INTERVAL.total_seconds()),
                "lake": self.lake_stats,
                "jobs": {k: dict(v) for k, v in self.jobs.items()},
                "catalog": ({"materials": len(self.catalog.materials),
                             "sites": len(self.catalog.sites)} if self.catalog else None),
                "now": iso_ms(_now()),
            }
