"""Settings of the app, from the environment (Deployment and Secrets).

The names of the Solace and Kafka objects are fixed: terraform/locals.tf
and install.sh use the same literals.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path


def _env(name: str, default: str | None = None) -> str:
    value = os.environ.get(name, default)
    if value is None or value == "":
        raise SystemExit(f"environment variable {name} is not set")
    return value


# Systems and their live subscriptions (as on the queues, locals.tf).
SYSTEMS = {
    "ecommerce": {"label": "E-commerce / PIM",
                  "subscriptions": ["mdm/material/*/v1/FIN/>"]},
    "procurement": {"label": "Procurement",
                    "subscriptions": ["mdm/material/*/v1/RAW/>",
                                      "mdm/material/*/v1/TRD/>"]},
    "plant-de01": {"label": "Plant DE01",
                   "subscriptions": ["mdm/material-site/*/v1/EU/DE01/>"]},
    "americas": {"label": "Americas warehouses",
                 "subscriptions": ["mdm/material-site/*/v1/AM/>"]},
    "analytics": {"label": "Analytics loader",
                  "subscriptions": ["mdm/>"]},
}
NEW_SYSTEM = "new-system"
# Subscriptions the UI offers for the new system (step 4). The app
# removes them from mdd.new-system at start: a subscription added by an
# earlier process outlives it on the queue.
NEW_SYSTEM_PRESETS = {
    "mdm/material/*/v1/FIN/>": "Finished goods (FIN)",
    "mdm/material-site/*/v1/AP/CN01/>": "Site CN01",
    "mdm/material/discontinued/>": "Discontinued materials",
    "mdm/material/*/v1/*/ELEC/>": "Electronics, every type",
}
REPLAY_ROOT = "mdd-replay"

TOPIC_CHANGES = "mdm.changes.v1"
TOPIC_MATERIAL = "mdm.material.v1"
TOPIC_SITE = "mdm.material-site.v1"
LAKE_TOPICS = {"material": TOPIC_MATERIAL, "material-site": TOPIC_SITE}


@dataclass(frozen=True)
class Settings:
    solace_host: str
    solace_vpn: str
    solace_user: str
    solace_password: str = field(repr=False)
    kafka_bootstrap: str
    lake_root: str
    delta_database: str
    s3_endpoint: str
    s3_region: str
    s3_access_key: str = field(repr=False)
    s3_secret_key: str = field(repr=False)
    schema_dir: Path
    static_dir: Path
    state_dir: Path = Path("/tmp")   # an emptyDir in the pod

    def storage_options(self) -> dict:
        return {
            "AWS_ENDPOINT_URL": self.s3_endpoint,
            "AWS_REGION": self.s3_region,
            "AWS_ACCESS_KEY_ID": self.s3_access_key,
            "AWS_SECRET_ACCESS_KEY": self.s3_secret_key,
            "AWS_ALLOW_HTTP": "true",
        }

    def table_uri(self, topic: str) -> str:
        return f"{self.lake_root.rstrip('/')}/{self.delta_database}.{topic}"


def _schema_dir(here: Path) -> Path:
    """The image copies the schemas next to the package (/app/schemas),
    the repository keeps them at the top of master-data-demo/."""
    for p in (here.parent / "schemas", here.parent.parent / "schemas"):
        if p.is_dir():
            return p
    return here.parent / "schemas"


def load(require_solace: bool = True, require_lake: bool = True) -> Settings:
    here = Path(__file__).resolve().parent
    return Settings(
        solace_host=_env("MDD_SOLACE_HOST", "tcp://172.17.0.1:55558"),
        solace_vpn=_env("MDD_SOLACE_VPN", "ssk"),
        solace_user=_env("MDD_SOLACE_USER", "mdd-app"),
        solace_password=(_env("MDD_SOLACE_PASSWORD") if require_solace
                         else os.environ.get("MDD_SOLACE_PASSWORD", "")),
        kafka_bootstrap=_env("MDD_KAFKA_BOOTSTRAP",
                             "ssk.ssk-solace-lab.svc.cluster.local:9092"),
        lake_root=_env("MDD_LAKE_ROOT", "s3://lake"),
        delta_database=_env("MDD_DELTA_DATABASE", "ssk"),
        s3_endpoint=_env("MDD_S3_ENDPOINT",
                         "http://rustfs-svc.ssk-solace-lab.svc.cluster.local:9000"),
        s3_region=_env("MDD_S3_REGION", "us-east-1"),
        s3_access_key=(_env("MDD_S3_ACCESS_KEY") if require_lake
                       else os.environ.get("MDD_S3_ACCESS_KEY", "")),
        s3_secret_key=(_env("MDD_S3_SECRET_KEY") if require_lake
                       else os.environ.get("MDD_S3_SECRET_KEY", "")),
        schema_dir=Path(os.environ.get("MDD_SCHEMA_DIR") or _schema_dir(here)),
        static_dir=Path(os.environ.get("MDD_STATIC_DIR", here.parent / "static")),
        state_dir=Path(os.environ.get("MDD_STATE_DIR") or "/tmp"),
    )
