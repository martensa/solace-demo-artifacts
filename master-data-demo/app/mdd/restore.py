"""Bootstrap from the compacted topics: the latest value of every key.

This is what a new system does in demo step 4, and what the app does at
start to continue the versions of the golden records. Before the first
hourly sweep a compacted topic still holds older versions too; reading
in offset order keeps the newest one per key either way.
"""

from __future__ import annotations

import json
import random
import time

from . import nisshi
from .catalog import Catalog
from .config import LAKE_TOPICS


def read_latest(bootstrap: str, topic: str) -> tuple[dict, dict]:
    """{key: event} plus read statistics of one compacted topic."""
    c = nisshi.reader(bootstrap, "mdd-app-bootstrap")
    t0 = time.monotonic()
    latest: dict[str, dict] = {}
    records = 0
    first = None
    try:
        low, high = nisshi.watermarks(c, topic)
        for m in nisshi.read(c, topic, low, high):
            records += 1
            if first is None:
                first = m.offset()
            key = json.loads(m.key()) if m.key() else None
            if key is not None and m.value():
                latest[key] = json.loads(m.value())
    finally:
        c.close()
    return latest, {"topic": topic, "low": low, "high": high,
                    "first_offset": first, "records": records,
                    "keys": len(latest),
                    "seconds": round(time.monotonic() - t0, 2)}


def restore_catalog(bootstrap: str, rng: random.Random) -> tuple[Catalog, list]:
    cat = Catalog(rng)
    stats = []
    for topic in LAKE_TOPICS.values():
        latest, st = read_latest(bootstrap, topic)
        for ev in latest.values():
            cat.apply(ev)
        stats.append(st)
    return cat, stats
