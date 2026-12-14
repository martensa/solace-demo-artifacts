"""The demo's state and its workers: the MDM hub publisher, the Nisshi
and Delta pollers, replay and onboarding jobs.

Solace callbacks and the workers run on threads; everything they share
sits behind one lock. The SSE clients pull sequence-numbered items
(stream rows, broker replay deliveries, log lines) plus a state snapshot.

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
from contextlib import contextmanager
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
REPLAYED_KEEP = 200   # the deliveries of a broker replay, for the UI
SWEEP_INTERVAL = timedelta(hours=1)  # ssk-deployment SSK_MAINTENANCE_INTERVAL
TIERS = ("auto", "broker", "nisshi")
# a job in the notes and errors: one of its kind, and its name
JOB_NAMES = {"onboard": ("an onboarding", "Onboarding"), "replay": ("a replay", "Replay")}
# What a Nisshi replay may leave on the queue of an offline system:
# about half of its 40 MB (terraform/locals.tf system_queue_mb, ~0.5 KB a
# change); the rest stays free for the live changes of the outage. A full
# queue discards without telling the publisher.
OFFLINE_KEEP_MAX = 30_000
# At start: the queues deliver what they kept from before it, until no
# delivery for SETTLE_QUIET_S (at most SETTLE_MAX_S).
SETTLE_QUIET_S = 1.0
SETTLE_MAX_S = 15.0
# A queue that goes offline ("Take offline", a flow the broker ends):
# what the tap routed to it in the last LATELY_S may still be on its way
# to the flow, and a delivery the queue's thread was handling as "Take
# offline" ended the flow lands up to UNBIND_SETTLE_S later.
LATELY_S = 2.0
UNBIND_SETTLE_S = 0.1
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


def _count(k: int, noun: str) -> str:
    """A count for a note: "1 record", "1,234 records"."""
    return f"{k:,} {noun}" + ("" if k == 1 else "s")


def _changes(k: int) -> str:
    """A count of changes for a note: "1 change", "1,234 changes"."""
    return _count(k, "change")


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
        self.replays: deque = deque(maxlen=REPLAYED_KEEP)
        # seq of the last "Reset demo": the UI drops what it shows from
        # before it (stream rows, log lines, the steps it marked done)
        self.reset_seq = 0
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
        # system -> the changes tapped while "Take offline" unbinds its
        # queue: kept unless the queue delivered them before the unbind
        # ended, which is known only then
        self.unbinding: dict[str, list] = {}
        # systems whose queue a broker replay binds anew: online for the UI
        self.rebinding: set[str] = set()
        # system -> what the tap routed to its queue lately while it was
        # online and not draining (live changes; replays also while it
        # drains), or while a broker replay binds the queue anew (replay,
        # event id, sender time, monotonic time): a queue that goes offline
        # keeps what its flow had not delivered yet, and _rebound counts
        # what came while it rebound
        self.lately: dict[str, deque] = {n: deque(maxlen=2048) for n in ALL_SYSTEMS}
        # offline system -> what it was counted to keep at its unbind (or
        # tapped in the LATELY_S after it, or while a flow binds its queue
        # all the same) that its ended flow may still deliver: ([(event
        # id, sent)] live, [...] copies, monotonic time of the unbind);
        # "Bring online" drops it before the new bind
        self.in_flight: dict[str, tuple[list, list, float]] = {}
        self.resetting = False            # reset_demo runs
        self.inflight = 0                 # commands of the page running (command_gate)
        # system -> its live count (received - replayed) once the changes
        # its queue kept are delivered: they come first after "Bring online"
        # (or an accepted broker replay), and the live changes routed
        # meanwhile wait behind them, so those count when routed too
        self.kept_until: dict[str, int] = {}
        # system -> its count of Nisshi copies received (Mesh.copy_counts)
        # once the copies its queue kept are delivered: set by "Bring online"
        # like kept_until, so a queue that goes offline again before still
        # counts the rest as kept; an accepted broker replay empties the
        # queue, and the end of the live drain shows them delivered (FIFO)
        self.copies_until: dict[str, int] = {}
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
                              f"{len(cat.materials):,} materials, {len(cat.sites):,} site records "
                              f"({sum(s['records'] for s in stats):,} records read).")
                with self.lock:
                    # a flow the broker ended in a failed attempt must not
                    # outlive it: this attempt binds every queue afresh
                    self.offline_since.clear()
                    self.in_flight.clear()
                    self.copies_until.clear()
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

    def _wait_quiet(self, max_s: float) -> bool:
        """Wait until the queues have delivered nothing for SETTLE_QUIET_S,
        none that is bound still owes changes it kept (an offline one
        delivers nothing until "Bring online") and nothing new was pushed
        to the UI (at most max_s; no lock held while waiting). True when
        quiet."""
        t0 = quiet_from = time.monotonic()
        last = None
        while not self._stop.is_set():
            received, replayed = self.mesh.counts()
            copies = self.mesh.copy_counts()
            with self.lock:
                owed = any(self._undrained(n, received, replayed)
                           or self._owed_copies(n, copies)
                           for n in ALL_SYSTEMS if n not in self.offline_since)
                mark = (sum(received.values()), self.seq)
            now = time.monotonic()
            if mark != last or owed:
                last, quiet_from = mark, now
            elif now - quiet_from >= SETTLE_QUIET_S:
                return True
            if now - t0 >= max_s:
                return False
            time.sleep(0.2)
        return False

    def _settle(self) -> None:
        """Before the first publish: let the queues deliver what they kept
        from before this start (a system left offline by the earlier pod,
        for one), then begin the counters after it."""
        settled = self._wait_quiet(SETTLE_MAX_S)
        with self.lock:
            received, replayed = self.mesh.counts()
            for n in ALL_SYSTEMS:
                self._baseline(n, received, replayed)
            self.base_published = self.published
        kept = sum(received.values())
        if kept:
            self.note(f"The queues delivered {_changes(kept)} they kept from before this "
                      f"start; the counters begin after {'it' if kept == 1 else 'them'}."
                      + ("" if settled else " They still deliver: Reset demo once "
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
            (self.logs if kind == "log" else self.replays if kind == "replayed"
             else self.ring).append(item)

    def note(self, text: str) -> None:
        log.info("%s", text)
        self._push("log", {"t": iso_ms(_now()), "text": text})

    def since(self, seq: int) -> list[dict]:
        """The items after seq, in the order they happened."""
        with self.lock:
            return sorted((i for i in (*self.ring, *self.replays, *self.logs)
                           if i["seq"] > seq), key=lambda i: i["seq"])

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
                # (stamped with the lock: a broker replay takes its t0 before
                # it marks the queue rebinding, so no change lately takes
                # while it rebinds is older than its t0)
                now = time.monotonic()
                # the own subscription of step 2 (direct, below mdm/ only):
                # the UI animates its copy too
                own = self.custom.get("topic") or ""
                custom = bool(own) and not replay and any_match([own], topic)
                for n in who:
                    mark = self.replay_mark.get(n)
                    # (only while solace_io keeps its mark too: it drops it
                    # after a clock step back of more than 60 s)
                    if (mark is not None and sent is not None
                            and sent < mark <= time.time() * 1000 + 60_000
                            and self.mesh.replay_before.get(n) is not None):
                        continue
                    if n in self.unbinding:
                        self.unbinding[n].append((replay, eid, sent))
                        continue
                    if n in self.offline_since:
                        # (right after the unbind the ended flow may still
                        # deliver it: then it comes off again; so does what
                        # a flow that binds its queue all the same delivers:
                        # a broker replay's flow, bound as the broker ended
                        # the old one, leaves the system booked offline;
                        # nothing is known to trigger that)
                        pend = self.in_flight.get(n)
                        if (pend is not None and now - pend[2] > LATELY_S
                                and not self.mesh.online(n)):
                            pend = None
                        if replay:
                            if not self._delivered(n, eid, sent, self.last_copy):
                                self.held_replay[n] += 1
                                if pend is not None:
                                    pend[1].append((eid, sent))
                        elif not self._delivered(n, eid, sent):
                            # (a late tap of a change delivered before the
                            # system went offline: its queue keeps nothing)
                            self.held[n] += 1
                            if pend is not None:
                                pend[0].append((eid, sent))
                    elif not replay and n in self.kept_until and n not in self.rebinding:
                        # (while a broker replay binds the queue anew, lately
                        # takes the change: _rebound counts it once it knows
                        # whether the bind emptied the queue)
                        if self._delivered(n, eid, sent):
                            # the queue delivered it already, so all it kept
                            # came before (FIFO): the drain is over
                            self.kept_until.pop(n)
                            self.behind.pop(n, None)
                            self.copies_until.pop(n, None)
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
                    else:
                        # online: its flow delivers it in a moment, unless
                        # the queue goes offline first (or rebinds)
                        self.lately[n].append((replay, eid, sent, now))
            self._push("stream", {
                "t": iso_ms(_now()), "topic": topic, "replay": replay,
                "entity": ev.get("entity", ""), "action": ev.get("action", ""),
                "key": _key(ev),
                "version": ev.get("version", 0), "event_id": ev.get("event_id", ""),
                "by": ev.get("changed_by", ""), "size": len(e["payload"]),
                "who": who, "custom": custom,
                "payload": e["payload"].decode(errors="replace")[:2000],
            })
        elif kind == "delivery":
            n = e["system"]
            if e.get("replay") and not e["topic"].startswith(REPLAY_ROOT + "/"):
                # a delivery from the broker's replay log: the tap never sees
                # it (the log fills only the queue), so the UI learns of it here
                self._push("replayed", {"t": iso_ms(_now()), "system": n,
                                        "topic": e["topic"]})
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
                pend = self.in_flight.get(n) if n in self.offline_since else None
                if pend is not None and table is not None:
                    # the queue's thread was still handling it as the flow
                    # ended: delivered after all, not kept
                    which = 1 if table is self.last_copy else 0
                    key = (e.get("id"), e.get("sent"))
                    if key in pend[which]:
                        pend[which].remove(key)
                        if which:
                            self.held_replay[n] = max(0, self.held_replay[n] - 1)
                        else:
                            self.held[n] = max(0, self.held[n] - 1)
                mark = self.behind.get(n)
                if (mark and not e.get("replay") and n not in self.offline_since
                        and ((mark[0] is not None and e.get("id") == mark[0])
                             or (mark[1] is not None and e.get("sent") is not None
                                 and e["sent"] > mark[1]))):
                    # the newest change counted ahead, or one sent after it
                    # (same millisecond: not enough): the queue has drained
                    self.kept_until.pop(n, None)
                    self.behind.pop(n, None)
                    self.copies_until.pop(n, None)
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
                        # what its flow had not delivered stays on the queue
                        self._keep(n, self._routed_lately(n, time.monotonic() - LATELY_S))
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
        rate = self.traffic_rate
        self.note("Live data " + (f"on, {rate:g} change{'' if rate == 1 else 's'}/s"
                                  if rate else "off") + ".")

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
                with self.lock:
                    # unbound: its counts stay put until the bind. What the
                    # new flow delivers before the step below is no late
                    # delivery of the ended one (long landed by now): it
                    # must not come off what the queue kept.
                    received, replayed = self.mesh.counts()
                    copies = self.mesh.copy_counts()
                    live0 = received.get(name, 0) - replayed.get(name, 0)
                    was_offline = name in self.offline_since
                    self.in_flight.pop(name, None)
                up = bound = False
                try:
                    self.mesh.start_system(name)
                    bound = True
                finally:
                    with self.lock:
                        # (one step with the check: an end of the new flow
                        # handled after it takes the system offline again,
                        # and notes so after this note)
                        up = bound and self.mesh.online(name)
                        if up:
                            self._booked_online(name, label, received, replayed,
                                                copies, live0)
                        elif was_offline and name in self.offline_since:
                            # (not when the end of the new flow took offline
                            # a system that was not: _keep counted that)
                            self._bind_failed(name, live0, copies.get(name, 0))
                if not up:
                    # the broker ended the new flow at once (its note comes
                    # too, but a reset clears the log): the system stays
                    # offline
                    raise RuntimeError(f"the broker ended the flow of mdd.{name} right "
                                       f"after the bind: {self.mesh.end_reason(name)}")
            else:
                if name in self.offline_since:
                    # booked offline already. A flow bound all the same (a
                    # broker replay bound the queue again as the broker
                    # ended the old flow; nothing is known to trigger that)
                    # goes, so that "Bring online" binds the queue anew and
                    # books what it kept
                    if self.mesh.online(name):
                        self.mesh.stop_system(name)
                        self.note(f"{label} is offline. Its durable queue keeps collecting "
                                  f"its slice.")
                    return
                # A change routed just before or while the flow unbinds is
                # kept by the queue unless the flow still delivered it: the
                # taps of that moment are counted once the unbind is over.
                with self.lock:
                    self.unbinding[name] = self._routed_lately(
                        name, time.monotonic() - LATELY_S)
                try:
                    self.mesh.stop_system(name)
                    time.sleep(UNBIND_SETTLE_S)
                finally:
                    with self.lock:
                        taps = self.unbinding.pop(name, [])
                        self.offline_since[name] = self.published
                        self._keep(name, taps)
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
                       - self._undrained(n, received, replayed)
                       - self._owed_copies(n, self.mesh.copy_counts()))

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

    def _booked_online(self, n: str, label: str, received: dict, replayed: dict,
                       copies: dict, live0: int) -> None:
        """The new flow of n is up: book it ("Bring online"; received,
        replayed, copies, live0: the counts before the bind) and note what
        its queue delivers first: what it still owed from before, and the
        changes it kept while offline (call with the lock)."""
        waiting = self._undrained(n, received, replayed) + self._owed_copies(n, copies)
        if n in self.offline_since:
            waiting += self.held[n] + self.held_replay[n]
            # the kept changes count as routed until delivered; an earlier
            # mark lies in front of them now
            self.kept_until[n] = max(self.kept_until.get(n, 0), live0) + self.held[n]
            self.copies_until[n] = (max(self.copies_until.get(n, 0), copies.get(n, 0))
                                    + self.held_replay[n])
            self.behind.pop(n, None)
            self.offline_since.pop(n)
        self.note(f"{label} is back: its queue mdd.{n} delivers the "
                  f"{_changes(waiting)} it kept, in order." if waiting else
                  f"{label} is back: its queue mdd.{n} kept nothing meanwhile, "
                  f"so it goes on with the next change.")

    def _bind_failed(self, n: str, live0: int, cop0: int) -> None:
        """The broker ended the new flow of offline system n before "Bring
        online" booked it (live0, cop0: its live and copy counts before the
        bind). What its queue kept goes on counting by kept_until and
        copies_until, as after a booking: what that flow delivered comes
        off as the mesh counts it, also when the count lands only after
        this (first what a drain still owed, then the kept changes: FIFO).
        A change whose tap comes only after this comes off again (call
        with the lock)."""
        self.kept_until[n] = max(self.kept_until.get(n, 0), live0) + self.held[n]
        self.copies_until[n] = (max(self.copies_until.get(n, 0), cop0)
                                + self.held_replay[n])
        self.held[n] = self.held_replay[n] = 0
        self.in_flight[n] = ([], [], time.monotonic())

    def _owed_copies(self, n: str, copies: dict) -> int:
        """The Nisshi copies the queue of n kept and has not delivered yet
        since "Bring online", by its copy count (call with the lock)."""
        return max(0, self.copies_until.get(n, 0) - copies.get(n, 0))

    def _keep(self, n: str, taps) -> None:
        """n goes offline: of these taps (replay, event id, sender time)
        routed to its queue, what its flow has not delivered counts as kept
        (held, held_replay). One of them whose delivery still lands (its
        queue's thread was handling it as the flow ended) comes off again,
        as does one the tap brings in the LATELY_S after. What a drain
        still owed from "Bring online" goes on counting by kept_until and
        copies_until (call with the lock)."""
        live = [(eid, sent) for rep, eid, sent in taps
                if not rep and not self._delivered(n, eid, sent)]
        copies = [(eid, sent) for rep, eid, sent in taps
                  if rep and not self._delivered(n, eid, sent, self.last_copy)]
        self.held[n], self.held_replay[n] = len(live), len(copies)
        self.in_flight[n] = (live, copies, time.monotonic())

    def _rebound(self, n: str, t0: float, reason) -> tuple[bool, bool]:
        """The accounting after a broker replay into the queue of online
        system n, begun at the monotonic time t0, in one step with the end
        of rebinding (call with the lock). While the queue rebound, the tap
        put what it routed there in lately. reason: None when the broker
        accepted the replay, else why not (a replay that failed with an
        error counts as refused). Returns (ended, unbound): the broker
        accepted the replay but ended the flow; it refused it and the
        queue could not be bound again."""
        if reason is None:
            received, replayed, seen = self.mesh.counts_seen(n)
            live = received.get(n, 0) - replayed.get(n, 0)
            # The queue starts over: of the kept changes the last reset left
            # behind (base_held), only those delivered since (they come
            # first) still count; the rest is gone.
            since = live - (self.base[n] - self.base_replayed[n])
            self.base_held[n] = min(self.base_held[n], max(0, since))
            # The replay log fills the queue: live changes routed from now on
            # wait behind it, as behind kept ones, and so do those routed
            # while it rebound and sent after its bind (before it: the bind
            # emptied them from the queue, the log brings them again). A
            # flow the broker ended at once took them as kept already.
            self.behind.pop(n, None)
            self.copies_until.pop(n, None)
            self._drain_behind(n, live, t0, seen=seen)
            mark = self.mesh.replay_before.get(n)
            if mark is not None:
                self.replay_mark[n] = mark
            return not self.mesh.online(n), False
        if not self.mesh.online(n):
            # refused, and the queue could not be bound again: it keeps
            # collecting, as for "Take offline", with what was routed to it
            # since the attempt began (and just before)
            if n not in self.offline_since:
                self.offline_since[n] = self.published
                self._keep(n, self._routed_lately(n, t0 - LATELY_S))
            return False, True
        if n in self.kept_until:
            # refused and bound again: the queue was not emptied, so its
            # drain goes on, with the live changes routed meanwhile behind
            # it; the Nisshi copies routed to it stay on record (a "Take
            # offline" or the end of its flow counts those not delivered).
            # (From the live count if more: a drain that is over keeps its
            # entry until the next tap, and what the flow delivered while
            # the queue rebound is delivered, not owed.)
            received, replayed, seen = self.mesh.counts_seen(n)
            live = received.get(n, 0) - replayed.get(n, 0)
            self._drain_behind(n, max(self.kept_until[n], live), t0, keep_copies=True,
                               seen=seen)
        return False, False

    def _drain_behind(self, n: str, until: int, since: float,
                      keep_copies: bool = False, seen=()) -> None:
        """The drain of n owes up to the live count `until`, and then the
        live changes routed to it from the monotonic time `since` on that
        it has not delivered yet; the newest of them ends it (keep_copies:
        see _routed_lately; seen: the keys of the live deliveries the mesh
        counted, taken with `until`: a delivery is counted before its sink
        runs, so one that `until` holds may not be known here yet; call
        with the lock)."""
        waiting = [(eid, sent) for rep, eid, sent
                   in self._routed_lately(n, since, keep_copies)
                   if not rep and (eid, sent) not in seen
                   and not self._delivered(n, eid, sent)]
        self.kept_until[n] = until + len(waiting)
        if waiting:
            last = self.last_live.get(n)
            back = (last is not None and last[0] is not None
                    and last[0] > time.time() * 1000)
            self.behind[n] = (waiting[-1][0], None if back else waiting[-1][1])

    def _routed_lately(self, n: str, since: float, keep_copies: bool = False) -> list:
        """The taps (replay, event id, sender time) the queue of n may still
        hold of what was routed to it, online, from the monotonic time
        `since` on: not those sent before the mark of a broker replay bound
        since (its bind emptied the queue; the replay log brings them
        again). Their record goes: n goes offline, or a drain takes them
        over. With keep_copies (a queue that was not emptied) the drain
        takes over only the live changes routed since: the Nisshi copies
        and the taps before `since` stay on record (call with the lock)."""
        mark = self.mesh.replay_before.get(n)
        taps = [x[:3] for x in self.lately[n] if x[3] >= since
                and (mark is None or x[2] is None or x[2] >= mark)]
        rest = ([x for x in self.lately[n] if x[0] or x[3] < since]
                if keep_copies else [])
        self.lately[n].clear()
        self.lately[n].extend(rest)
        return taps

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

    def offboard(self) -> tuple[list[str], list[str]]:
        """Undo step 4: the new system's subscriptions leave mdd.new-system
        and its row goes. The queue stays bound, as at start, so it can
        deliver what it still holds and nothing new reaches it. Returns
        (removed, left): the subscriptions that left the queue and those
        still on it (both empty: nothing to remove)."""
        self._require_ready()
        with self.lock:
            job = self.jobs.get("onboard")
            if job and job.get("state") == "running":
                raise RuntimeError("the onboarding still runs; try again once it is done")
        with self.bind_lock:
            self._require_ready()
            subs = list(self.new_subs)
            if not subs and not self.mesh.new_left:
                return [], []
            try:
                self._set_new_subs([])
            finally:
                with self.lock:
                    if self.new_subs != subs:
                        # the row goes: its counters start over at the
                        # next onboarding (not when nothing was removed)
                        received, replayed = self.mesh.counts()
                        self._baseline(NEW_SYSTEM, received, replayed)
                        self.last_topic[NEW_SYSTEM] = ""
                    # (an onboarding started meanwhile keeps its job: it
                    # runs after this, the last command wins)
                    job = self.jobs.get("onboard")
                    if not self.new_subs and not (job and job.get("state") == "running"):
                        self.jobs.pop("onboard", None)
            left = list(self.mesh.new_left)
        gone = [t for t in subs if t not in left]
        if gone:
            self.note(f"New system removed: {', '.join(gone)} left mdd.{NEW_SYSTEM}. "
                      f"Onboard it again in step 4.")
        if left:
            self.note(f"Not removed from mdd.{NEW_SYSTEM} yet: {', '.join(left)}; "
                      f"the next reset and the next stop try again.")
        return gone, left

    def reset_demo(self) -> int:
        """Back to the start of the demo script: live data off, every
        system online, no new system, no own subscription, the counters
        at zero, the stream and the log empty. The data stays: topics,
        Delta tables and the history are never reset. Returns the
        reset_seq it set (the page that asked applies it at once). The
        other commands are refused meanwhile (require_no_reset): live
        data started during its quiet wait would never let it end."""
        self._require_ready()
        with self.lock:
            if self.resetting:
                raise RuntimeError("a reset already runs")
            self.resetting = True
        try:
            # the commands that got in before it end first; a replay or an
            # onboarding one of them started is a job: no reset meanwhile
            self._wait_commands(SETTLE_MAX_S)
            with self.lock:
                busy = sorted(k for k, j in self.jobs.items()
                              if j.get("state") == "running")
            if busy:
                what = {"onboard": "onboarding"}.get(busy[0], busy[0])
                raise RuntimeError(f"the {what} still runs; reset once it is done")
            return self._reset_demo()
        finally:
            with self.lock:
                self.resetting = False

    def require_no_reset(self) -> None:
        """For the jobs (in _job, with their busy check); the commands of
        the page go through command_gate."""
        if self.resetting:
            raise RuntimeError("the demo resets; try again in a moment")

    @contextmanager
    def command_gate(self):
        """Around each command of the page except reset-demo: refused while
        reset_demo runs, which first waits for those that got in before it
        (not for reset_demo's own calls: they do not pass here)."""
        with self.lock:
            self.require_no_reset()
            self.inflight += 1
        try:
            yield
        finally:
            with self.lock:
                self.inflight -= 1

    def _wait_commands(self, max_s: float) -> None:
        """Until the commands of the page that got in before the reset are
        done (at most max_s), so it sees what they did."""
        t0 = time.monotonic()
        while time.monotonic() - t0 < max_s:
            with self.lock:
                if not self.inflight:
                    return
            time.sleep(0.02)
        log.warning("reset demo: commands of the page still run after %.0f s", max_s)

    def _reset_demo(self) -> int:
        done, failed = [], []

        def attempt(what: str, fn, *args):
            # one part failing (a bind the broker refuses) leaves the others
            try:
                return True, fn(*args)
            except Exception as e:  # noqa: BLE001 - reported in the note
                log.warning("reset demo: %s: %s", what, e)
                failed.append(f"{what} ({type(e).__name__}: {why(e)})")
                return False, None

        if self.traffic_rate:
            self.traffic_rate = 0.0
            done.append("live data off")
        back = [n for n in SYSTEMS if n in self.offline_since or not self.mesh.online(n)]
        back = [n for n in back
                if attempt(f"{SYSTEMS[n]['label']} online", self.set_online, n, True)[0]]
        if back:
            done.append("back online: " + ", ".join(SYSTEMS[n]["label"] for n in back)
                        + (" (its queue delivers" if len(back) == 1 else " (each queue delivers")
                        + " what it kept)")
        ok, res = attempt("new system removed", self.offboard)
        if ok:
            gone, left = res
            if gone:
                done.append("new system removed")
            if left:
                failed.append(f"subscriptions left on mdd.{NEW_SYSTEM}: {', '.join(left)} "
                              f"(the next reset and the next stop try again)")
        if self.custom.get("topic") and attempt("own subscription removed",
                                                self.set_custom, "")[0]:
            done.append("own subscription removed")
        # What the queues still deliver (the changes a system kept while
        # offline, the rest of a broker replay, the last live changes) must
        # not count after the zero: wait until they are quiet.
        quiet = self._wait_quiet(SETTLE_MAX_S)
        with self.lock:
            received, replayed = self.mesh.counts()
            for n in ALL_SYSTEMS:
                self._baseline(n, received, replayed)
            self.base_published = self.published
            self.custom["count"] = 0
            for k in [k for k, j in self.jobs.items() if j.get("state") != "running"]:
                del self.jobs[k]
            self.ring.clear()
            self.replays.clear()
            self.logs.clear()
            self.reset_seq = seq = self.seq
        self.note("Demo reset: " + "; ".join([*done, "counters at zero"]) + ". Topics, "
                  "Delta tables and the history are untouched."
                  + (" Not done: " + "; ".join(failed) + "." if failed else "")
                  + ("" if quiet else " The queues still deliver: Reset demo again once "
                     "they are done."))
        return seq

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
        self.note(f"New system bootstrapped {_count(current, 'current record')} from the "
                  f"compacted topics ({_count(read, 'record')} read, not the "
                  f"{_changes(changes)} of the full log) in {job['seconds']} s, and is live "
                  f"on {', '.join(subs)}.")

    # --- replay (demo step 5) -----------------------------------------------------
    def replay(self, system: str, start: datetime, tier: str) -> None:
        if system not in SYSTEMS:
            raise ValueError("unknown system")
        if tier not in TIERS:
            raise ValueError("unknown tier: auto, broker or nisshi")
        if start > _now():
            raise ValueError("start lies in the future")
        self._require_ready()
        with self.lock:
            rebinding = system in self.rebinding   # (a replay runs: _job says so)
        if tier == "broker" and not rebinding and not self.mesh.online(system):
            raise ValueError(f"{SYSTEMS[system]['label']} is offline: a broker replay "
                             f"restarts its queue and would drop the changes it keeps. "
                             f"Bring it online and let it catch up first, or replay "
                             f"from Nisshi.")
        self._job("replay", self._replay, system, start, tier)

    def _replay(self, job: dict, system: str, start: datetime, tier: str) -> None:
        label = SYSTEMS[system]["label"]
        job.update(system=system, start=iso_ms(start))
        if tier in ("auto", "broker"):
            # A broker replay first empties the queue: never for a system
            # whose queue keeps changes (offline), so checked and bound in
            # one step against a concurrent "Take offline".
            unbound = ended = False
            owed = 0
            t0 = time.monotonic()
            with self.bind_lock:
                self._require_ready()
                online = self.mesh.online(system)
                reason, failed, error = None, True, None
                try:   # (from here on, whatever stops it, the finally ends rebinding)
                    if online:
                        with self.lock:
                            self.rebinding.add(system)   # (not offline for the UI)
                            # what a queue still catching up has to deliver
                            # of what it kept: an accepted replay's bind
                            # empties it (less what the flow delivers before
                            # its unbind)
                            received, replayed = self.mesh.counts()
                            copies = self.mesh.copy_counts()
                            owed = (self._undrained(system, received, replayed)
                                    + self._owed_copies(system, copies))
                    reason = (self.mesh.replay_system(system, start) if online else
                              "offline: a broker replay would empty the queue it keeps")
                    failed = False
                except Exception as e:  # noqa: BLE001 - the replay fails with it below
                    error = e
                finally:
                    with self.lock:
                        # (one step: the tap's next change counts as before)
                        self.rebinding.discard(system)
                        if online:
                            # (a replay that failed with an error counts as
                            # refused: its queue is bound again, or offline)
                            ended, unbound = self._rebound(
                                system, t0, "failed" if failed else reason)
            if unbound:
                # (refused: the broker said no; failed: the bind, or an error)
                said = ("refused" if not failed and reason.startswith("replay refused")
                        else "failed")
                self.note(f"mdd.{system} could not be bound again after the {said} replay: "
                          f"{label} is offline, its queue keeps collecting. Bring it online "
                          f"in step 3.")
            if error is not None:
                raise error
            if reason is None:
                job.update(tier="broker")
                if ended:
                    raise RuntimeError(f"the broker ended the replay flow of mdd.{system} once "
                                       f"the replay began ({self.mesh.end_reason(system)}); "
                                       f"{label} is offline"
                                       + (f"; its queue still had up to {_changes(owed)} it "
                                          f"kept to deliver, which the replay's bind dropped"
                                          if owed else ""))
                self.note(f"Broker replay: the replay log of VPN {self.s.solace_vpn} "
                          f"re-delivers every change since {iso_ms(start)} that {label} "
                          f"subscribes to."
                          + (f" Its queue still had up to {_changes(owed)} it kept to "
                             f"deliver: the replay emptied it first, and the log brings "
                             f"back only the changes since then." if owed else ""))
                return
            job.update(broker=reason)
            if tier == "broker":
                raise RuntimeError(reason)
            if online:
                # (only sub code 143 says the start lies before the log)
                self.note((f"Replay log does not reach back to {iso_ms(start)}"
                           if reason.endswith("(143)") else
                           f"Broker log not used for the replay from {iso_ms(start)}")
                          + f" ({reason}); Nisshi takes over.")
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
            self.note(f"Nisshi replay stopped at {resume} after {_changes(sent)}: while {label} "
                      f"is offline, a replay fills its queue only up to about "
                      f"{OFFLINE_KEEP_MAX:,} changes (what it keeps already counts), so room "
                      f"for the live changes of the outage stays. Bring {label} online, then "
                      f"replay again from that day (\"A date...\").")
            return
        self.note(f"Nisshi replay: {sent:,} of {_changes(scanned)} since {iso_ms(start)} "
                  f"matched {label} and {'was' if sent == 1 else 'were'} re-published to "
                  f"{REPLAY_ROOT}/{system}/>.")

    # --- jobs -------------------------------------------------------------------
    def _job(self, kind: str, fn, *args) -> None:
        one, name = JOB_NAMES.get(kind, (f"a {kind}", kind.capitalize()))
        with self.lock:
            self.require_no_reset()   # (checked with its busy check: one lock)
            cur = self.jobs.get(kind)
            if cur and cur.get("state") == "running":
                raise RuntimeError(f"{one} is already running")
            job = {"state": "running", "started": iso_ms(_now())}
            self.jobs[kind] = job

        def run():
            try:
                fn(job, *args)
                job["state"] = "done"
            except Exception as e:  # noqa: BLE001
                job.update(state="failed", error=f"{type(e).__name__}: {why(e)}")
                self.note(f"{name} failed: {job['error']}")
            finally:
                # an exit of another kind must not leave it running for good
                # (no later job of its kind, no Reset demo); its note stands
                # for those it skipped
                if job.get("state") == "running":
                    job.update(state="failed", error="interrupted")
                    self.note(f"{name} failed: interrupted")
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
                self.note(f"Compaction sweep seen on {topic}: {prev['records']:,} -> "
                          f"{st['records']:,} records for {st['keys']:,} keys.")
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
            copies = self.mesh.copy_counts()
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
                    "online": self.mesh.online(n) or n in self.rebinding,
                    "received": got,
                    "replayed": rep,
                    "backlog": held + held_rep + undrained + self._owed_copies(n, copies),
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
                "reset_seq": self.reset_seq,
                "now": iso_ms(_now()),
            }
