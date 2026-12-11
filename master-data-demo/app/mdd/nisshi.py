"""Kafka API access to the Nisshi broker ssk (confluent-kafka).

Facts this module relies on (Nisshi main, PostgreSQL engine):
- librdkafka needs a group.id even for assign(); the reader group never
  joins (no subscribe) and never commits, so the broker keeps no state.
- ListOffsets by timestamp returns the first offset at or after the time,
  or -1 when there is none (nothing to replay; -1 also means OFFSET_END).
- A compacted topic keeps gaps in its offsets: read to the high
  watermark, never count high - low.
"""

from __future__ import annotations

from collections.abc import Iterator

from confluent_kafka import (Consumer, KafkaError, KafkaException, Producer,
                             TopicPartition)
from confluent_kafka.admin import AdminClient, ConfigResource, ResourceType

READER_GROUP = "mdd-app-reader"
CONFIG_KEYS = ("cleanup.policy", "retention.ms", "max.message.bytes",
               "message.timestamp.type")


def reader(bootstrap: str, client_id: str = "mdd-app") -> Consumer:
    return Consumer({
        "bootstrap.servers": bootstrap,
        "client.id": client_id,
        "group.id": READER_GROUP,
        "enable.auto.commit": False,
        "enable.auto.offset.store": False,
        "auto.offset.reset": "earliest",
        "enable.partition.eof": True,
        "fetch.wait.max.ms": 200,
        "topic.metadata.refresh.interval.ms": 60000,
    })


def producer(bootstrap: str, client_id: str) -> Producer:
    # Idempotent: a retried batch is stored once. One batch below the
    # topic's max.message.bytes (1048588) makes one Delta commit.
    return Producer({
        "bootstrap.servers": bootstrap,
        "client.id": client_id,
        "enable.idempotence": True,
        "acks": "all",
        "linger.ms": 200,
        "batch.size": 900000,
        "batch.num.messages": 10000,
        "compression.type": "none",
    })


def admin(bootstrap: str) -> AdminClient:
    return AdminClient({"bootstrap.servers": bootstrap, "client.id": "mdd-app"})


def watermarks(c: Consumer, topic: str) -> tuple[int, int]:
    return c.get_watermark_offsets(TopicPartition(topic, 0), timeout=15,
                                   cached=False)


def offset_for_time(c: Consumer, topic: str, ts_ms: int) -> int:
    """First offset with a timestamp at or after ts_ms; -1 if none."""
    res = c.offsets_for_times([TopicPartition(topic, 0, ts_ms)], timeout=20)
    return res[0].offset


def read(c: Consumer, topic: str, start: int, end: int,
         idle_s: float = 10.0) -> Iterator:
    """Records of partition 0 from offset start up to end (exclusive)."""
    if end <= start:
        return
    c.assign([TopicPartition(topic, 0, start)])
    idle = 0.0
    try:
        while True:
            msgs = c.consume(num_messages=1000, timeout=1.0)
            if not msgs:
                idle += 1.0
                if idle >= idle_s:
                    raise TimeoutError(f"{topic}: no record for {idle_s:.0f} s "
                                       f"before offset {end}")
                continue
            idle = 0.0
            for m in msgs:
                err = m.error()
                if err is not None:
                    if err.code() == KafkaError._PARTITION_EOF:
                        return
                    raise KafkaException(err)
                if m.offset() >= end:
                    return
                yield m
                if m.offset() + 1 >= end:
                    return
    finally:
        c.unassign()


def topic_configs(a: AdminClient, topics: list[str]) -> dict[str, dict]:
    """Applied keys (set on the topic) plus the Kafka keys Nisshi honours."""
    res = [ConfigResource(ResourceType.TOPIC, t) for t in topics]
    out: dict[str, dict] = {}
    for r, fut in a.describe_configs(res, request_timeout=15).items():
        try:
            entries = fut.result(timeout=20)
        except KafkaException as e:
            out[r.name] = {"error": str(e.args[0])}
            continue
        cfg = {}
        for name, entry in entries.items():
            if name.startswith("nisshi.") or (name in CONFIG_KEYS
                                              and not entry.is_default):
                cfg[name] = entry.value
            elif name in CONFIG_KEYS:
                cfg[name] = f"{entry.value} (default)"
        out[r.name] = cfg
    return out
