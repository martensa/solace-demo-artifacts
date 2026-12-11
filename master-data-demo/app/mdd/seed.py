"""History seed (decision D4): 24 months of master data changes, written
through the Kafka API with historic record timestamps, oldest first, as
the import from the legacy system.

Every change goes to the change log (key: the Solace topic) and to the
lake topic of its entity (key: the JSON-quoted id), byte for byte what
the Kafka sender mdd-to-ssk writes for a live change.

The timeline is deterministic per anchor month: it starts 24 months
before it (its first change exactly at that month's start) and runs to
the anchor month's end; written, it is cut one hour before now (history
lies in the past; Nisshi refuses timestamps more than 1 h ahead, so the
cut keeps a margin). Every run with one anchor writes a prefix of the
same changes with the same event ids, and the first record of the
change log names the anchor, so an interrupted seed resumes in any
later month. Stored records are placed in the whole timeline, and the
cut never falls below them, so a clock that went back since they were
written does not hide them. The three topics are decided together, from
the newest record of each:
- all empty: write this month's history
- one holds a live change (any record the seed did not write): leave
  all three alone; an empty topic beside it stops the seed
- only seeded records: complete when the lake topics hold exactly the
  changes up to the change log's newest one (a history cut there; it is
  never extended, so a running app stays current); otherwise a seed was
  interrupted: every topic is finished up to the cut (the anchor
  month's end, or one hour before now)
- seeded records the seed cannot place (another anchor or generator):
  leave all three alone; an empty topic beside them stops the seed
A stop prints "history inconsistent" and exits 1: only a fresh start
(uninstall.sh --purge-data, then install.sh) repairs it. History lies in
the past: the seed never writes a record dated after its clock. Should
an interrupted seed have to (the clock went back more than an hour since
it was written), it prints "clock behind", writes nothing and exits 1;
a run after the time it names finishes the history. In practice the
seed writes once: the smoke change of install.sh is a live change, and
every later run skips.
install.sh reads the line "seed written:" to restart the app, which
restores its golden records from the compacted topics. --check decides
without writing, a missing topic counting as empty (install.sh runs it
before a bridge hold).
"""

from __future__ import annotations

import argparse
import json
import math
import random
import sys
import time
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

from . import nisshi
from .catalog import LEGACY, Catalog, Change, encode, iso_ms, parse_iso
from .config import LAKE_TOPICS, TOPIC_CHANGES, load
from .schemas import Schemas

MONTHS = 24
CHANGES_PER_MONTH = 780
LOAD_DAYS = 10


def month_start(ts: datetime, back: int = 0) -> datetime:
    y, m = ts.year, ts.month - back
    while m <= 0:
        y, m = y - 1, m + 12
    return datetime(y, m, 1, tzinfo=timezone.utc)


def next_month(ts: datetime) -> datetime:
    return month_start(month_start(ts) + timedelta(days=32))


def timeline(anchor: datetime, months: int = MONTHS,
             per_month: int = CHANGES_PER_MONTH) -> list[Change]:
    """Every change from `months` months before the anchor month to the
    end of the anchor month, in time order."""
    rng = random.Random(f"mdd-history-{anchor:%Y-%m}")
    cat = Catalog(rng)
    start = month_start(anchor, months)
    end = next_month(anchor)
    span = timedelta(days=LOAD_DAYS)
    changes = cat.initial_load(lambda i, n: start + span * (i / n))
    # One slot per month, with a seasonal swing and a yearly price round
    # in January.
    bounds, weights = [], []
    cur, k = start + span, 0
    while cur < end:
        nxt = min(next_month(cur), end)
        w = 1 + 0.35 * math.sin(2 * math.pi * k / 12) + (0.6 if cur.month == 1 else 0)
        bounds.append((cur, nxt))
        weights.append(w * (nxt - cur).total_seconds())
        cur, k = nxt, k + 1
    scale = per_month * (months + 1) / sum(weights)
    for (a, b), w in zip(bounds, weights):
        n = max(1, round(w * scale))
        step = (b - a) / n
        for i in range(n):
            at = a + step * (i + 0.05 + 0.9 * rng.random())
            changes.append(cat.change(at, by=LEGACY))
    return changes


def history(now: datetime) -> list[Change]:
    """This month's timeline up to one hour before now."""
    cut = iso_ms(now - timedelta(hours=1))
    return [c for c in timeline(month_start(now)) if c.event["changed_at"] < cut]


def records(changes: list[Change]) -> dict[str, list[tuple]]:
    """Per topic, in write order: (key, value, timestamp ms, event_id)."""
    out: dict[str, list[tuple]] = {TOPIC_CHANGES: []}
    for t in LAKE_TOPICS.values():
        out[t] = []
    for ch in changes:
        value = encode(ch.event)
        ts = int(parse_iso(ch.event["changed_at"]).timestamp() * 1000)
        ev_id = ch.event["event_id"]
        out[TOPIC_CHANGES].append((ch.topic.encode(), value, ts, ev_id))
        out[LAKE_TOPICS[ch.event["entity"]]].append(
            (json.dumps(ch.key).encode(), value, ts, ev_id))
    return out


TOPICS = (TOPIC_CHANGES, *LAKE_TOPICS.values())


class Inconsistent(RuntimeError):
    """The topics disagree in a way no write can repair."""


class ClockBehind(RuntimeError):
    """Records still to write are dated after the clock, which went back
    since the stored ones were written; a later run writes them."""

    def __init__(self, at: str, now: str):
        super().__init__(f"the records still to write reach {at}, after "
                         f"this clock ({now})")
        self.at = at


EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)


@dataclass
class Plan:
    changes: list[Change]
    recs: dict[str, list[tuple]]
    # per topic: (first record to write, or None for nothing, why)
    todo: dict[str, tuple[int | None, str]]

    def work(self) -> dict[str, list[tuple]]:
        return {t: self.recs[t][start:] for t, (start, _) in self.todo.items()
                if start is not None and start < len(self.recs[t])}


def _names(topics: list[str]) -> str:
    return ", ".join(topics)


def _hold(topics: list[str]) -> str:
    return "hold" if len(topics) > 1 else "holds"


def _event(c, topic: str, offset: int) -> dict | None:
    """The event at offset; None when the record is not a JSON object."""
    for m in nisshi.read(c, topic, offset, offset + 1):
        try:
            ev = json.loads(m.value() or b"null")
        except ValueError:
            return None
        return ev if isinstance(ev, dict) else None
    raise RuntimeError(f"{topic}: the record at offset {offset} is not readable")


def anchor_of(first: dict | None) -> datetime | None:
    """The anchor month of a seeded history from its first change, which
    the timeline puts exactly at month_start(anchor, MONTHS)."""
    if not first or first.get("changed_by") != LEGACY:
        return None
    try:
        start = parse_iso(str(first.get("changed_at")))
    except ValueError:
        return None
    if start != month_start(start):
        return None
    anchor = start
    for _ in range(MONTHS):
        anchor = next_month(anchor)
    return anchor


def _alone(why: dict[str, str]) -> Plan:
    return Plan([], {}, {t: (None, why[t]) for t in TOPICS})


def plan(c, now: datetime, present: set[str]) -> Plan:
    """The joint decision for the three topics (see the module
    docstring); a topic not in `present` counts as empty."""
    low: dict[str, int] = {}
    high: dict[str, int] = {}
    newest: dict[str, dict | None] = {}
    for t in TOPICS:
        low[t], high[t] = nisshi.watermarks(c, t) if t in present else (0, 0)
        if high[t]:
            newest[t] = _event(c, t, high[t] - 1)
    empty = [t for t in TOPICS if not high[t]]
    if len(empty) == len(TOPICS):
        changes = history(now)
        recs = records(changes)
        return Plan(changes, recs,
                    {t: (0, f"empty, writing {len(recs[t])} records") for t in TOPICS})

    live = [t for t in TOPICS
            if high[t] and (newest[t] or {}).get("changed_by") != LEGACY]
    if live:
        if empty:
            raise Inconsistent(f"{_names(empty)} empty, while {_names(live)} "
                               f"{_hold(live)} live changes")
        return _alone({t: "holds live changes: left alone" if t in live
                       else f"left alone like {_names(live)}" for t in TOPICS})

    # Only seeded records, maybe beside empty topics: place them in the
    # history the change log starts with.
    anchor = None
    if high[TOPIC_CHANGES]:
        anchor = anchor_of(_event(c, TOPIC_CHANGES, low[TOPIC_CHANGES]))
    changes: list[Change] = []
    recs: dict[str, list[tuple]] = {}
    stored: dict[str, int] = {}
    if anchor is not None:
        full = timeline(anchor)
        full_recs = records(full)
        index = {ch.event["event_id"]: i for i, ch in enumerate(full)}
        cut = iso_ms(min(now - timedelta(hours=1), next_month(anchor)))
        k = sum(1 for ch in full if ch.event["changed_at"] < cut)
        for t in TOPICS:
            if not high[t]:
                stored[t] = 0
                continue
            eid = (newest[t] or {}).get("event_id")
            pos = {r[3]: i for i, r in enumerate(full_recs[t])}.get(eid)
            if pos is not None:
                stored[t] = pos + 1
                k = max(k, index[eid] + 1)
        changes = full[:k]
        recs = records(changes)
    unplaced = [t for t in TOPICS if high[t] and t not in stored]
    if unplaced:
        if empty:
            raise Inconsistent(f"{_names(empty)} empty, while {_names(unplaced)} "
                               f"{_hold(unplaced)} records of no history the seed "
                               "can place")
        return _alone({t: "holds records of no history the seed can place: "
                          "left alone" for t in TOPICS})

    month = f"{anchor:%Y-%m}"
    n = stored[TOPIC_CHANGES]
    expected = {t: 0 for t in LAKE_TOPICS.values()}
    for ch in changes[:n]:
        expected[LAKE_TOPICS[ch.event["entity"]]] += 1
    if all(stored[t] == expected[t] for t in expected):
        upto = changes[n - 1].event["changed_at"]
        return Plan(changes, recs,
                    {t: (None, f"history of {month} complete up to {upto} "
                               f"({stored[t]} records)") for t in TOPICS})
    todo: dict[str, tuple[int | None, str]] = {}
    for t in TOPICS:
        if stored[t] >= len(recs[t]):
            todo[t] = (None, f"history of {month} complete ({stored[t]} records)")
        else:
            todo[t] = (stored[t], f"history of {month} interrupted after "
                                  f"{stored[t]} of {len(recs[t])} records, "
                                  f"writing the rest")
    # History lies in the past: a record to write dated after the clock
    # means the clock went back since the stored records were written.
    ahead = max((recs[t][-1][2] for t, (start, _) in todo.items()
                 if start is not None), default=0)
    if ahead > now.timestamp() * 1000:
        raise ClockBehind(iso_ms(EPOCH + timedelta(milliseconds=ahead)),
                          iso_ms(now))
    return Plan(changes, recs, todo)


def _valid(schemas: Schemas, changes: list[Change]) -> bool:
    for ch in changes:
        errs = schemas.errors(ch.event)
        if errs:
            print(f"ERROR: generated event {ch.event['event_id']} violates the "
                  f"schema: {errs[0]}", file=sys.stderr)
            return False
    return True


def _summary(changes: list[Change]) -> None:
    materials = len({c.key for c in changes if c.event["entity"] == "material"})
    sites = len({c.key for c in changes if c.event["entity"] == "material-site"})
    print(f"history: {len(changes)} changes from {changes[0].event['changed_at']} "
          f"to {changes[-1].event['changed_at']}, {materials} materials, "
          f"{sites} site records")


def seed(dry_run: bool = False, check: bool = False) -> int:
    s = load(require_solace=False, require_lake=False)
    now = datetime.now(timezone.utc)
    if dry_run:
        changes = history(now)
        if not _valid(Schemas(s.schema_dir), changes):
            return 1
        _summary(changes)
        return 0

    c = nisshi.reader(s.kafka_bootstrap, "mdd-seed")
    try:
        present = set(c.list_topics(timeout=15).topics)
        missing = [t for t in TOPICS if t not in present]
        if missing and not check:
            print(f"ERROR: topic(s) {_names(missing)} missing; ./install.sh "
                  f"creates them", file=sys.stderr)
            return 1
        pl = plan(c, now, present)
    except Inconsistent as e:
        print(f"ERROR: history inconsistent: {e}. Start over: ./uninstall.sh "
              f"--purge-data, then ./install.sh", file=sys.stderr)
        return 1
    except ClockBehind as e:
        print(f"ERROR: clock behind the stored history: {e}, which went back "
              f"since the history was written. Nothing was written; re-run "
              f"./install.sh after {e.at}, or start over: ./uninstall.sh "
              f"--purge-data, then ./install.sh", file=sys.stderr)
        return 1
    finally:
        c.close()
    for t, (_, why) in pl.todo.items():
        print(f"{t}: {why}")
    work = pl.work()
    if check:
        print("check passed: the seed would "
              + ("write" if work else "write nothing"))
        return 0
    if not work:
        print("history present, seed skipped")
        return 0
    if not _valid(Schemas(s.schema_dir), pl.changes):
        return 1
    _summary(pl.changes)

    p = nisshi.producer(s.kafka_bootstrap, "mdd-seed")
    errors: list[str] = []

    def report(err, msg):
        if err is not None:
            errors.append(f"{msg.topic()}: {err}")

    t0 = time.monotonic()
    n = 0
    for topic, rs in work.items():
        for key, value, ts, _ in rs:
            while True:
                try:
                    p.produce(topic, value=value, key=key, timestamp=ts,
                              on_delivery=report)
                    break
                except BufferError:
                    p.poll(0.5)
            n += 1
            if n % 2000 == 0:
                p.poll(0)
                if errors:
                    break
        if errors:
            break
    left = p.flush(180)
    took = time.monotonic() - t0
    if errors or left:
        print(f"ERROR: seed failed after {took:.0f} s ({len(errors)} errors, {left} "
              f"undelivered; a re-run finishes the history): {errors[:3]}",
              file=sys.stderr)
        return 1
    print(f"seed written: {n} records in {took:.1f} s")
    return 0


def main() -> None:
    ap = argparse.ArgumentParser(prog="python -m mdd.seed")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true",
                      help="generate and validate this month's history only; "
                           "read and write nothing")
    mode.add_argument("--check", action="store_true",
                      help="decide as the seed would and write nothing; exit 1 "
                           "when the seed would stop (topics that disagree, a "
                           "clock behind the stored history)")
    a = ap.parse_args()
    sys.exit(seed(a.dry_run, a.check))


if __name__ == "__main__":
    main()
