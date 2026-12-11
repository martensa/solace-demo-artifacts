"""Validation against the same JSON Schema files that Nisshi enforces on
the lake topics (schemas/<topic>.json, ConfigMap ssk-schemas).

Nisshi compiles the key and the value sub-schema on their own (draft
2020-12, `format` not enforced) and rejects the whole produce batch when
one record fails. So the publisher checks every event first.
"""

from __future__ import annotations

import json
from pathlib import Path

from jsonschema import Draft202012Validator

from .catalog import key_of
from .config import LAKE_TOPICS


class Schemas:
    def __init__(self, schema_dir: Path):
        self.validators: dict[str, tuple] = {}
        for entity, topic in LAKE_TOPICS.items():
            doc = json.loads((schema_dir / f"{topic}.json").read_text())
            props = doc["properties"]
            self.validators[entity] = (
                Draft202012Validator(props["key"]),
                Draft202012Validator(props["value"]),
            )

    def errors(self, event: dict) -> list[str]:
        """Every violation of the event and its compaction key; [] if valid."""
        pair = self.validators.get(event.get("entity"))
        if pair is None:
            return [f"unknown entity {event.get('entity')!r}"]
        key_v, value_v = pair
        out = [f"value: {e.message}" for e in value_v.iter_errors(event)]
        if not out:
            out += [f"key: {e.message}" for e in key_v.iter_errors(key_of(event))]
        return out
