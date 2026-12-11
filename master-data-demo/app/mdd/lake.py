"""SQL on the Delta tables that Nisshi writes for the lake topics
(deltalake QueryBuilder, DataFusion).

- The tables are append-only: compaction and retention change only the
  Kafka log. Rows are at-least-once without an offset column, so every
  query deduplicates by event_id and orders by version.
- Columns are normalized with '_': key, meta_timestamp, value_<field>.
- A table is reloaded for every query: lake-maint vacuums replaced files
  after an hour, and register() takes a snapshot.
- QueryBuilder also runs DDL, so only the fixed queries below run here.
"""

from __future__ import annotations

import re
from datetime import datetime, timezone

from deltalake import DeltaTable, QueryBuilder
from deltalake.exceptions import TableNotFoundError

from .config import TOPIC_MATERIAL, TOPIC_SITE, Settings

TABLES = {"material": TOPIC_MATERIAL, "material_site": TOPIC_SITE}

# Distinct changes per key: the newest row per event_id.
_DEDUP = ("(SELECT * FROM {t} QUALIFY row_number() OVER "
          "(PARTITION BY value_event_id ORDER BY meta_timestamp) = 1)")

QUERIES = {
    "changes_per_month": {
        "title": "Changes per month",
        "sql": (
            "SELECT substr(value_changed_at, 1, 7) AS month, "
            "count(DISTINCT value_event_id) FILTER (WHERE entity = 'material') AS material, "
            "count(DISTINCT value_event_id) FILTER (WHERE entity = 'material-site') AS material_site "
            "FROM (SELECT value_changed_at, value_event_id, value_entity AS entity FROM material "
            "UNION ALL SELECT value_changed_at, value_event_id, value_entity FROM material_site) "
            "GROUP BY 1 ORDER BY 1"),
    },
    "most_changed": {
        "title": "Most changed materials",
        "sql": (
            "SELECT key AS material, count(DISTINCT value_event_id) AS changes, "
            "max(value_version) AS version, max(value_changed_at) AS last_change "
            "FROM material GROUP BY key ORDER BY changes DESC, material LIMIT 10"),
    },
    "catalog_as_of": {
        "title": "Catalog as of a date",
        "params": ["as_of"],
        "sql": (
            "SELECT value_status AS status, value_type AS type, count(*) AS materials "
            "FROM (SELECT * FROM material WHERE value_changed_at <= '{as_of}' "
            "QUALIFY row_number() OVER (PARTITION BY key ORDER BY value_version DESC) = 1) "
            "GROUP BY 1, 2 ORDER BY 1, 2"),
    },
    "material_history": {
        "title": "History of one material",
        "params": ["material_id"],
        "sql": (
            "SELECT value_version AS version, value_changed_at AS changed_at, "
            "value_action AS action, value_status AS status, value_list_price AS list_price, "
            "value_changed_by AS changed_by FROM " + _DEDUP.format(t="material") +
            " WHERE key = '{material_id}' ORDER BY value_version"),
    },
    "sites_by_region": {
        "title": "Active site records by region",
        "sql": (
            "SELECT value_region AS region, value_site AS site, value_procurement AS procurement, "
            "count(*) AS records FROM (SELECT * FROM material_site "
            "QUALIFY row_number() OVER (PARTITION BY key ORDER BY value_version DESC) = 1) "
            "WHERE value_site_status = 'ACTIVE' GROUP BY 1, 2, 3 ORDER BY 1, 2, 3"),
    },
}


def _check_param(name: str, value: str) -> str:
    """Parameters are fixed shapes; anything else is refused."""
    shapes = {"as_of": r"^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9:.]+Z)?$",
              "material_id": r"^M-[0-9]{6}$"}
    if not re.fullmatch(shapes[name], value or ""):
        raise ValueError(f"invalid {name}")
    if name == "as_of" and "T" not in value:
        value += "T23:59:59.999Z"
    return value


class Lake:
    def __init__(self, settings: Settings):
        self.s = settings

    def _table(self, topic: str) -> DeltaTable:
        return DeltaTable(self.s.table_uri(topic),
                          storage_options=self.s.storage_options())

    def stats(self) -> dict:
        out = {}
        for name, topic in TABLES.items():
            try:
                dt = self._table(topic)
            except TableNotFoundError:
                out[name] = {"uri": self.s.table_uri(topic), "exists": False}
                continue
            last = dt.history(1)
            ts = last[0].get("timestamp") if last else None
            out[name] = {
                "uri": self.s.table_uri(topic), "exists": True,
                "version": dt.version(), "files": len(dt.file_uris()),
                "last_commit": (datetime.fromtimestamp(ts / 1000, timezone.utc)
                                .isoformat() if ts else None),
                "last_operation": last[0].get("operation") if last else None,
            }
        return out

    def run(self, query_id: str, params: dict | None = None,
            limit: int = 200) -> dict:
        q = QUERIES[query_id]
        values = {p: _check_param(p, (params or {}).get(p, ""))
                  for p in q.get("params", [])}
        sql = q["sql"].format(**values)
        qb = QueryBuilder()
        for name, topic in TABLES.items():
            if re.search(rf"\b{name}\b", sql):
                qb.register(name, self._table(topic))
        table = qb.execute(sql).read_all()
        cols = list(table.column_names)
        data = [table.column(c).to_pylist() for c in cols]
        rows = [list(r) for r in zip(*data)][:limit]
        return {"id": query_id, "title": q["title"], "sql": sql,
                "columns": cols, "rows": rows}

    def count_rows(self) -> dict:
        out = {}
        for name, topic in TABLES.items():
            try:
                qb = QueryBuilder().register(name, self._table(topic))
            except TableNotFoundError:
                out[name] = None
                continue
            t = qb.execute(f"SELECT count(*) AS n, count(DISTINCT value_event_id) AS d "
                           f"FROM {name}").read_all()
            out[name] = {"rows": t.column("n").to_pylist()[0],
                         "distinct_events": t.column("d").to_pylist()[0]}
        return out

    def has_event(self, entity: str, event_id: str) -> bool:
        """True once the Delta table of the entity holds the change."""
        if not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",
                            event_id):
            raise ValueError("invalid event_id")
        name = "material" if entity == "material" else "material_site"
        try:
            qb = QueryBuilder().register(name, self._table(TABLES[name]))
        except TableNotFoundError:
            return False
        t = qb.execute(f"SELECT count(*) AS n FROM {name} "
                       f"WHERE value_event_id = '{event_id}'").read_all()
        return t.column("n").to_pylist()[0] > 0
