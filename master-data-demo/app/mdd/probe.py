"""Checks of the demo path, run in the app image (lab checks, install smoke).

  python -m mdd.probe smf                      SMF login, direct round trip
  python -m mdd.probe kafka                    topics: watermarks, configs
  python -m mdd.probe tail TOPIC [N]           last N records of a topic
  python -m mdd.probe at TOPIC ISO             ListOffsets by timestamp
  python -m mdd.probe compaction               records vs keys per lake topic
  python -m mdd.probe publish N                N live changes via Solace
  python -m mdd.probe raw TOPIC PAYLOAD        one raw message via Solace
  python -m mdd.probe replay SYSTEM ISO|all S  broker replay, count S seconds
  python -m mdd.probe lake [QUERY [k=v ...]]   Delta stats or a canned query
  python -m mdd.probe smoke                    one change through to Delta

raw sends the payload unchecked: never an invalid one below mdm/, since
what the Kafka sender does with a record a lake topic rejects is untested.
"""

from __future__ import annotations

import json
import random
import sys
import threading
import time
from datetime import datetime, timezone

from .catalog import encode, iso_ms
from .config import LAKE_TOPICS, TOPIC_CHANGES, load


def _mesh(sink=None):
    from .solace_io import Mesh
    m = Mesh(load(require_lake=False), sink or (lambda e: None))
    m.connect()
    return m


def cmd_smf() -> int:
    got = threading.Event()

    def sink(e):
        if e.get("kind") == "custom":
            got.set()

    m = _mesh(sink)
    try:
        m.set_custom("mdd-probe/>")
        t0 = time.monotonic()
        msg = m.service.message_builder().build(bytearray(b"ping"))
        pub = m.service.create_direct_message_publisher_builder().build()
        pub.start()
        from solace.messaging.resources.topic import Topic
        pub.publish(msg, Topic.of("mdd-probe/ping"))
        ok = got.wait(5)
        print(f"smf: connected={m.connected()} round trip "
              f"{'%.1f ms' % ((time.monotonic() - t0) * 1000) if ok else 'TIMEOUT'}")
        pub.terminate(0)
        return 0 if ok else 1
    finally:
        m.close()


def cmd_kafka() -> int:
    from . import nisshi
    s = load(require_solace=False, require_lake=False)
    c = nisshi.reader(s.kafka_bootstrap)
    topics = [TOPIC_CHANGES, *LAKE_TOPICS.values()]
    try:
        for t in topics:
            lo, hi = nisshi.watermarks(c, t)
            print(f"{t}: low={lo} high={hi}")
    finally:
        c.close()
    for t, cfg in nisshi.topic_configs(nisshi.admin(s.kafka_bootstrap), topics).items():
        print(f"{t}: {json.dumps(cfg, sort_keys=True)}")
    return 0


def _fmt(m) -> str:
    ts_type, ts = m.timestamp()
    when = (datetime.fromtimestamp(ts / 1000, timezone.utc).isoformat()
            if ts > 0 else "-")
    hdrs = m.headers() or []
    return (f"offset={m.offset()} ts={when} (type {ts_type}) key={m.key()!r} "
            f"headers={[(k, v) for k, v in hdrs]} value={(m.value() or b'')[:160]!r}")


def cmd_tail(topic: str, n: int = 5) -> int:
    from . import nisshi
    s = load(require_solace=False, require_lake=False)
    c = nisshi.reader(s.kafka_bootstrap)
    try:
        lo, hi = nisshi.watermarks(c, topic)
        print(f"{topic}: low={lo} high={hi}")
        for m in nisshi.read(c, topic, max(lo, hi - n), hi):
            print(_fmt(m))
    finally:
        c.close()
    return 0


def cmd_at(topic: str, iso: str) -> int:
    from . import nisshi
    s = load(require_solace=False, require_lake=False)
    ts = datetime.fromisoformat(iso.replace("Z", "+00:00"))
    c = nisshi.reader(s.kafka_bootstrap)
    try:
        t0 = time.monotonic()
        off = nisshi.offset_for_time(c, topic, int(ts.timestamp() * 1000))
        print(f"{topic} at {ts.isoformat()}: offset {off} "
              f"({(time.monotonic() - t0) * 1000:.0f} ms)")
        if off >= 0:
            for m in nisshi.read(c, topic, off, off + 1):
                print(_fmt(m))
    finally:
        c.close()
    return 0


def cmd_compaction() -> int:
    from .restore import read_latest
    s = load(require_solace=False, require_lake=False)
    for topic in LAKE_TOPICS.values():
        _, st = read_latest(s.kafka_bootstrap, topic)
        print(json.dumps(st))
    return 0


def cmd_publish(n: int) -> int:
    from .restore import restore_catalog
    from .schemas import Schemas
    s = load(require_lake=False)
    cat, stats = restore_catalog(s.kafka_bootstrap, random.Random())
    print("restored:", json.dumps(stats))
    schemas = Schemas(s.schema_dir)
    m = _mesh()
    try:
        for _ in range(n):
            ch = cat.change(datetime.now(timezone.utc))
            errs = schemas.errors(ch.event)
            if errs:
                print("INVALID", errs)
                return 1
            m.publish(ch.topic, encode(ch.event), ch.event["event_id"])
            print(f"published {ch.topic} v{ch.event['version']} {ch.event['event_id']}")
        t_end = time.monotonic() + 10
        while time.monotonic() < t_end and m.stats["persisted"] + m.stats["failed"] < n:
            time.sleep(0.1)
        print("receipts:", {k: m.stats[k] for k in ("published", "persisted", "failed")})
    finally:
        m.close()
    return 0


def cmd_raw(topic: str, payload: str) -> int:
    m = _mesh()
    try:
        m.publish(topic, payload.encode(), f"probe-{time.time_ns()}")  # unique
        t_end = time.monotonic() + 10
        while time.monotonic() < t_end and m.stats["persisted"] + m.stats["failed"] < 1:
            time.sleep(0.1)
        print("receipts:", {k: m.stats[k] for k in ("published", "persisted", "failed")})
    finally:
        m.close()
    return 0


def cmd_replay(system: str, start: str, seconds: int) -> int:
    seen, ends = [], []

    def sink(e):
        if e.get("kind") == "delivery":
            seen.append(e)
        elif e.get("kind") == "flow-down":
            ends.append(e.get("error"))

    m = _mesh(sink)
    try:
        when = None if start == "all" else datetime.fromisoformat(
            start.replace("Z", "+00:00"))
        t0 = time.monotonic()
        reason = m.replay_system(system, when)
        what = reason or ("began, then the broker ended the flow" if ends else "started")
        print(f"replay {system} from {start}: {what} "
              f"({(time.monotonic() - t0) * 1000:.0f} ms)")
        time.sleep(seconds)
        print(f"deliveries in {seconds} s: {len(seen)}; first topics: "
              f"{[e['topic'] for e in seen[:3]]}")
        if ends:
            print(f"the broker ended the flow: {'; '.join(map(str, ends))}")
    finally:
        m.close()
    return 0


def cmd_lake(args: list[str]) -> int:
    from .lake import Lake
    lake = Lake(load(require_solace=False))
    if not args:
        print(json.dumps(lake.stats(), indent=1))
        print(json.dumps(lake.count_rows(), indent=1))
        return 0
    params = dict(a.split("=", 1) for a in args[1:])
    t0 = time.monotonic()
    res = lake.run(args[0], params)
    print(res["sql"])
    print(res["columns"])
    for r in res["rows"][:30]:
        print(r)
    print(f"{len(res['rows'])} rows in {(time.monotonic() - t0) * 1000:.0f} ms")
    return 0


def cmd_smoke() -> int:
    """One material change: Solace -> change log -> lake topic -> Delta."""
    from . import nisshi
    from .lake import Lake
    from .restore import restore_catalog
    s = load()
    cat, _ = restore_catalog(s.kafka_bootstrap, random.Random())
    ch = None
    while ch is None or ch.event["entity"] != "material":
        ch = cat.change(datetime.now(timezone.utc))
    ev = ch.event
    c = nisshi.reader(s.kafka_bootstrap)
    try:
        start = {t: nisshi.watermarks(c, t)[1] for t in (TOPIC_CHANGES, LAKE_TOPICS["material"])}
        m = _mesh()
        try:
            m.publish(ch.topic, encode(ev), ev["event_id"])
            t0 = time.monotonic()
        finally:
            pass
        found = {}
        while time.monotonic() - t0 < 60 and len(found) < 2:
            for t, off in start.items():
                if t in found:
                    continue
                hi = nisshi.watermarks(c, t)[1]
                for rec in nisshi.read(c, t, off, hi):
                    if ev["event_id"].encode() in (rec.value() or b""):
                        found[t] = (time.monotonic() - t0, rec.key())
            time.sleep(0.5)
        m.close()
    finally:
        c.close()
    for t in start:
        print(f"{t}: " + (f"after {found[t][0]:.1f} s, key {found[t][1]!r}"
                          if t in found else "NOT FOUND within 60 s"))
    if len(found) < 2:
        return 1
    lake = Lake(s)
    t1 = time.monotonic()
    while time.monotonic() - t1 < 60:
        rows = lake.run("material_history", {"material_id": ev["material_id"]})["rows"]
        if any(r[0] == ev["version"] for r in rows):
            print(f"delta: version {ev['version']} of {ev['material_id']} after "
                  f"{time.monotonic() - t0:.1f} s")
            return 0
        time.sleep(2)
    print("delta: NOT FOUND within 60 s")
    return 1


def main() -> None:
    a = sys.argv[1:] or ["help"]
    cmd, rest = a[0], a[1:]
    try:
        if cmd == "smf":
            rc = cmd_smf()
        elif cmd == "kafka":
            rc = cmd_kafka()
        elif cmd == "tail":
            rc = cmd_tail(rest[0], int(rest[1]) if len(rest) > 1 else 5)
        elif cmd == "at":
            rc = cmd_at(rest[0], rest[1])
        elif cmd == "compaction":
            rc = cmd_compaction()
        elif cmd == "publish":
            rc = cmd_publish(int(rest[0]))
        elif cmd == "raw":
            rc = cmd_raw(rest[0], rest[1])
        elif cmd == "replay":
            rc = cmd_replay(rest[0], rest[1], int(rest[2]))
        elif cmd == "lake":
            rc = cmd_lake(rest)
        elif cmd == "smoke":
            rc = cmd_smoke()
        else:
            print(__doc__)
            rc = 0 if cmd == "help" else 2
    except (IndexError, ValueError) as e:
        print(f"usage error: {e}\n{__doc__}", file=sys.stderr)
        rc = 2
    sys.exit(rc)


if __name__ == "__main__":
    main()
