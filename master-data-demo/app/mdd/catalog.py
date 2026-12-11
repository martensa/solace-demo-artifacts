"""Master data of a neutral manufacturer: materials and their site
extensions, and a generator of plausible changes.

Everything is deterministic for a given random.Random, so the history
seed and a fresh catalog always agree. One change is one event: a dict
that matches schemas/mdm.<entity>.v1.json exactly (every field present,
no nulls, integers as int, decimals as strings).
"""

from __future__ import annotations

import json
import random
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone

TYPES = ("FIN", "SEMI", "RAW", "TRD")
TYPE_WEIGHTS = (35, 20, 30, 15)
GROUPS = ("ELEC", "MECH", "CHEM", "PACK")
SITES = {"DE01": "EU", "NL01": "EU", "US01": "AM", "MX01": "AM", "CN01": "AP"}
SEED_MATERIALS = 200
FIRST_ID = 100001
CURRENCY = "EUR"

NOUNS = {
    "ELEC": ("Sensor", "Controller", "Cable harness", "Power supply", "Relay",
             "Motor driver", "Display", "Connector"),
    "MECH": ("Bearing", "Shaft", "Housing", "Gear", "Bracket", "Valve",
             "Spring", "Coupling"),
    "CHEM": ("Adhesive", "Coating", "Solvent", "Lubricant", "Resin",
             "Cleaner", "Sealant", "Primer"),
    "PACK": ("Carton", "Pallet", "Stretch film", "Label", "Crate", "Insert",
             "Tape", "Foam tray"),
}
VARIANTS = ("A", "B", "C", "S", "M", "L", "XL", "100", "200", "400", "Pro",
            "Eco")
PRICE_RANGE = {"FIN": (50, 900), "SEMI": (10, 200), "RAW": (1, 50),
               "TRD": (5, 300)}
WEIGHT_RANGE = {"ELEC": (20, 4000), "MECH": (50, 25000), "CHEM": (250, 25000),
                "PACK": (10, 15000)}

# Change mix of the live hub and the history: (weight, operation).
OPERATIONS = (
    (26, "material.price"),
    (9, "material.attributes"),
    (5, "material.block"),
    (1, "material.discontinue"),
    (1, "material.create"),
    (46, "site.planning"),
    (5, "site.procurement"),
    (4, "site.create"),
    (3, "site.discontinue"),
)

HUB = "mdm-hub"
LEGACY = "legacy-import"


def iso_ms(ts: datetime) -> str:
    """UTC RFC 3339 with exactly three fraction digits and Z."""
    ts = ts.astimezone(timezone.utc)
    return ts.strftime("%Y-%m-%dT%H:%M:%S.") + f"{ts.microsecond // 1000:03d}Z"


def parse_iso(text: str) -> datetime:
    return datetime.strptime(text, "%Y-%m-%dT%H:%M:%S.%fZ").replace(
        tzinfo=timezone.utc)


def gtin13(body12: str) -> str:
    total = sum(int(d) * (3 if i % 2 else 1) for i, d in enumerate(body12))
    return body12 + str((10 - total % 10) % 10)


def topic_of(event: dict) -> str:
    """The Solace topic of an event; the levels drive broker filtering."""
    if event["entity"] == "material":
        return (f"mdm/material/{event['action']}/v1/{event['type']}/"
                f"{event['group']}/{event['material_id']}")
    return (f"mdm/material-site/{event['action']}/v1/{event['region']}/"
            f"{event['site']}/{event['material_id']}")


def key_of(event: dict) -> str:
    """The compaction key: material id, or site/material id."""
    if event["entity"] == "material":
        return event["material_id"]
    return f"{event['site']}/{event['material_id']}"


def encode(event: dict) -> bytes:
    """Canonical JSON bytes: the Solace payload and the Kafka value."""
    return json.dumps(event, separators=(",", ":"), sort_keys=True).encode()


@dataclass
class Change:
    event: dict
    topic: str
    key: str


class Catalog:
    """The golden records: the latest event per key, per entity."""

    def __init__(self, rng: random.Random):
        self.rng = rng
        self.materials: dict[str, dict] = {}
        self.sites: dict[str, dict] = {}
        self.next_id = FIRST_ID

    # --- building -----------------------------------------------------
    def apply(self, event: dict) -> None:
        """Take over an event as the latest value of its key."""
        if event["entity"] == "material":
            self.materials[event["material_id"]] = event
            n = int(event["material_id"][2:])
            self.next_id = max(self.next_id, n + 1)
        else:
            self.sites[key_of(event)] = event

    def _uuid(self) -> str:
        return str(uuid.UUID(int=self.rng.getrandbits(128), version=4))

    def _base(self, entity: str, action: str, version: int, at: datetime,
              by: str) -> dict:
        return {"event_id": self._uuid(), "entity": entity, "action": action,
                "version": version, "changed_at": iso_ms(at),
                "changed_by": by}

    def _price(self, mtype: str) -> str:
        lo, hi = PRICE_RANGE[mtype]
        return f"{self.rng.uniform(lo, hi):.2f}"

    def new_material(self, at: datetime, by: str) -> Change:
        rng = self.rng
        n = self.next_id
        self.next_id += 1
        mtype = rng.choices(TYPES, TYPE_WEIGHTS)[0]
        group = rng.choice(GROUPS)
        unit = "EA"
        if group == "CHEM":
            unit = rng.choice(("L", "KG"))
        elif group == "PACK" and rng.random() < 0.3:
            unit = "M"
        lo, hi = WEIGHT_RANGE[group]
        ev = self._base("material", "created", 1, at, by)
        ev.update({
            "material_id": f"M-{n:06d}",
            "name": f"{rng.choice(NOUNS[group])} {rng.choice(VARIANTS)}",
            "type": mtype,
            "group": group,
            "base_unit": unit,
            "gross_weight_g": rng.randint(lo, hi),
            "gtin": gtin13(f"29{n:010d}"),
            "status": "ACTIVE",
            "list_price": self._price(mtype),
            "currency": CURRENCY,
        })
        self.apply(ev)
        return Change(ev, topic_of(ev), key_of(ev))

    def new_site(self, material: dict, site: str, at: datetime,
                 by: str) -> Change:
        rng = self.rng
        make = material["type"] in ("FIN", "SEMI") and rng.random() < 0.8
        safety = rng.randrange(0, 2000, 10)
        ev = self._base("material-site", "created", 1, at, by)
        ev.update({
            "material_id": material["material_id"],
            "region": SITES[site],
            "site": site,
            "site_status": "ACTIVE",
            "procurement": "MAKE" if make else "BUY",
            "safety_stock": safety,
            "reorder_point": safety + rng.randrange(10, 1000, 10),
            "lead_time_days": rng.randint(2, 10) if make else rng.randint(5, 60),
        })
        self.apply(ev)
        return Change(ev, topic_of(ev), key_of(ev))

    def initial_load(self, at_of, by: str = LEGACY):
        """The first load: SEED_MATERIALS materials with 1 to 3 sites each.
        at_of(i, n) gives the timestamp of change i of n."""
        plan = []
        for _ in range(SEED_MATERIALS):
            plan.append(None)
            plan.extend([0] * self.rng.randint(1, 3))
        out, last = [], None
        for i, step in enumerate(plan):
            at = at_of(i, len(plan))
            if step is None:
                change = self.new_material(at, by)
                last = change.event
                free = list(SITES)
                self.rng.shuffle(free)
                pending = free
            else:
                change = self.new_site(last, pending.pop(), at, by)
            out.append(change)
        return out

    # --- changes ------------------------------------------------------
    def _next(self, prev: dict, action: str, at: datetime, by: str) -> dict:
        ev = dict(prev)
        ev.update(self._base(prev["entity"], action, prev["version"] + 1, at,
                             by))
        return ev

    def change(self, at: datetime, by: str = HUB) -> Change:
        rng = self.rng
        weights, ops = zip(*OPERATIONS)
        op = rng.choices(ops, weights)[0]
        live = [m for m in self.materials.values()
                if m["status"] != "DISCONTINUED"]
        if op == "material.create" or not live:
            return self.new_material(at, by)
        if op.startswith("material."):
            m = rng.choice(live)
            ev = self._next(m, "updated", at, by)
            if op == "material.price":
                factor = rng.uniform(0.9, 1.12)
                ev["list_price"] = f"{max(0.5, float(m['list_price']) * factor):.2f}"
            elif op == "material.attributes":
                lo, hi = WEIGHT_RANGE[m["group"]]
                ev["gross_weight_g"] = rng.randint(lo, hi)
                ev["name"] = f"{rng.choice(NOUNS[m['group']])} {rng.choice(VARIANTS)}"
            elif op == "material.block":
                ev["status"] = "ACTIVE" if m["status"] == "BLOCKED" else "BLOCKED"
            else:
                ev["action"] = "discontinued"
                ev["status"] = "DISCONTINUED"
            self.apply(ev)
            return Change(ev, topic_of(ev), key_of(ev))
        # site operations
        live_ids = {m["material_id"] for m in live}
        sites = [s for s in self.sites.values()
                 if s["site_status"] != "DISCONTINUED"
                 and s["material_id"] in live_ids]
        if op == "site.create" or not sites:
            m = rng.choice(live)
            free = [s for s in SITES if f"{s}/{m['material_id']}" not in self.sites]
            if free:
                return self.new_site(m, rng.choice(free), at, by)
            op = "site.planning"
            sites = sites or [self.sites[f"{s}/{m['material_id']}"] for s in SITES]
        s = rng.choice(sites)
        ev = self._next(s, "updated", at, by)
        if op == "site.planning":
            safety = max(0, s["safety_stock"] + rng.randrange(-200, 210, 10))
            ev["safety_stock"] = safety
            ev["reorder_point"] = safety + rng.randrange(10, 1000, 10)
            ev["lead_time_days"] = max(1, s["lead_time_days"] + rng.randint(-3, 3))
        elif op == "site.procurement":
            ev["procurement"] = "BUY" if s["procurement"] == "MAKE" else "MAKE"
            ev["lead_time_days"] = (rng.randint(2, 10) if ev["procurement"] == "MAKE"
                                    else rng.randint(5, 60))
        else:
            ev["action"] = "discontinued"
            ev["site_status"] = "DISCONTINUED"
        self.apply(ev)
        return Change(ev, topic_of(ev), key_of(ev))
