"""Solace side of the app (solace-pubsubplus): the MDM hub publisher, one
persistent receiver per system queue, the direct tap for the event
stream, and client-initiated replay from the demo's replay log.

Callbacks of the API run on its own threads: they only count and hand a
small dict to `sink`, which must be thread-safe and fast.
"""

from __future__ import annotations

import logging
import threading
import time
from collections.abc import Callable
from datetime import datetime

from solace.messaging.config.replay_strategy import ReplayStrategy
from solace.messaging.config.solace_properties import service_properties
from solace.messaging.errors.pubsubplus_client_error import (
    MessageReplayError, PubSubPlusClientError)
from solace.messaging.messaging_service import MessagingService, RetryStrategy
from solace.messaging.publisher.persistent_message_publisher import (
    MessagePublishReceiptListener)
from solace.messaging.receiver.message_receiver import MessageHandler
from solace.messaging.resources.queue import Queue
from solace.messaging.resources.topic import Topic
from solace.messaging.resources.topic_subscription import TopicSubscription
from solace.messaging.utils.life_cycle_control import TerminationNotificationListener

from .config import NEW_SYSTEM, REPLAY_ROOT, SYSTEMS, Settings

log = logging.getLogger("mdd.solace")
COUNTED_KEEP = 1024   # per system, see Mesh.counted
Sink = Callable[[dict], None]


def why(e) -> str:
    """The reason of an error, for the UI. An API error carries the info
    dict of the C core, whose str() is that dict; its text and sub code
    are what a reader needs ("Replay Start Time Not Available (143)")."""
    if e is None:
        return "no reason given"
    args = getattr(e, "args", ())
    info = args[0] if args and isinstance(args[0], dict) else None
    if not info:
        return str(e)
    text = info.get("error_info_contents") or info.get("sub_code") or "error"
    code = info.get("error_info_sub_code")
    return f"{text} ({code})" if code not in (None, 0) else str(text)


def _message_id(message) -> str | None:
    """The application message id: the hub publishes every change with
    its event id. None when unset (a callback must not raise)."""
    try:
        return message.get_application_message_id()
    except Exception:  # noqa: BLE001
        return None


def _spool_id(message) -> str | None:
    """The replication group message id the broker gives a message when
    it spools it: the same on every redelivery, never shared by two
    spooled messages. None when unset (a callback must not raise)."""
    try:
        r = message.get_replication_group_message_id()
        return None if r is None else str(r)
    except Exception:  # noqa: BLE001
        return None


def _sent(message) -> int | None:
    """The sender timestamp (ms): the app's session stamps every message
    it sends. None when unset or unreadable (a callback must not raise)."""
    try:
        return message.get_sender_timestamp()
    except Exception:  # noqa: BLE001
        return None

# The payload is published as bytes (bytearray): a str would become an
# SDT text payload, and SDT maps or streams never reach Kafka.


class _Receipts(MessagePublishReceiptListener):
    def __init__(self, mesh: "Mesh"):
        self.mesh = mesh

    def on_publish_receipt(self, receipt):
        self.mesh._on_receipt(receipt)


class _Handler(MessageHandler):
    def __init__(self, mesh: "Mesh", system: str):
        self.mesh, self.system = mesh, system

    def on_message(self, message):
        self.mesh._on_message(self.system, message)


class _Down(TerminationNotificationListener):
    """The broker ended the flow of a system queue (a replay that failed
    midway, the queue shut down, a rebind after a reconnect that failed).
    Not called for the app's own terminate()."""

    def __init__(self, mesh: "Mesh", system: str, receiver):
        self.mesh, self.system, self.receiver = mesh, system, receiver

    def on_termination(self, event):
        self.mesh._on_flow_down(self.system, self.receiver, event)


class Mesh:
    def __init__(self, settings: Settings, sink: Sink):
        self.s = settings
        self.sink = sink
        self.lock = threading.Lock()
        self.service = None
        self.publisher = None
        self.receivers: dict[str, object] = {}
        self.tap = None
        self.custom = None
        self.custom_topic = ""
        # the new system: its live subscriptions on mdd.new-system, and
        # those that may still be there and are to go (left by an earlier
        # process, or by a call that failed midway)
        self.new_subs: list[str] = []
        self.new_left: list[str] = []
        # system -> bind time (ms) of its last broker replay: the replay
        # bind empties the queue, so what it delivers afterwards with an
        # older sender timestamp comes from the replay log
        self.replay_before: dict[str, int] = {}
        # system -> (event id, sender time) of the live deliveries counted
        # last, oldest first: a delivery whose ack did not reach the broker
        # comes again with the next bind, flagged redelivered. That is the
        # one a queue's thread handles when terminate() runs ("Take
        # offline", a replay's rebind: its auto-ack is refused), and those
        # whose acks CCSMP still held back (it sends them in batches) when
        # the broker ended the flow. Keyed with the sender time as well:
        # two messages may carry one id.
        self.counted: dict[str, dict] = {n: {} for n in [*SYSTEMS, NEW_SYSTEM]}
        # the same for replay copies, by (topic, event id, sender time, spool
        # id): emptied when an accepted broker replay's bind empties the
        # queue (the copies of an earlier broker replay share all four)
        self.copies: dict[str, dict] = {n: {} for n in [*SYSTEMS, NEW_SYSTEM]}
        self.stats = {"published": 0, "persisted": 0, "failed": 0,
                      "received": {n: 0 for n in [*SYSTEMS, NEW_SYSTEM]},
                      "replayed": {n: 0 for n in [*SYSTEMS, NEW_SYSTEM]},
                      "custom": 0}

    # --- connection ----------------------------------------------------
    def connect(self) -> None:
        props = {
            "solace.messaging.transport.host": self.s.solace_host,
            "solace.messaging.service.vpn-name": self.s.solace_vpn,
            "solace.messaging.authentication.scheme.basic.username": self.s.solace_user,
            "solace.messaging.authentication.scheme.basic.password": self.s.solace_password,
            service_properties.GENERATE_SEND_TIMESTAMPS: True,
        }
        self.service = (MessagingService.builder().from_properties(props)
                        .with_reconnection_retry_strategy(
                            RetryStrategy.forever_retry(3000))
                        .build())
        self.service.connect()
        self.publisher = self.service.create_persistent_message_publisher_builder().build()
        self.publisher.start()
        self.publisher.set_message_publish_receipt_listener(_Receipts(self))
        self.tap = (self.service.create_direct_message_receiver_builder()
                    .with_subscriptions([TopicSubscription.of("mdm/>"),
                                         TopicSubscription.of(f"{REPLAY_ROOT}/>")])
                    .build())
        self.tap.start()
        self.tap.receive_async(_Handler(self, "#tap"))
        log.info("connected to %s, VPN %s", self.s.solace_host, self.s.solace_vpn)

    def connected(self) -> bool:
        return bool(self.service and self.service.is_connected)

    def close(self) -> None:
        """Terminate every flow and the session; connect() starts afresh
        (a boot retry must not leave a second session or tap behind)."""
        for name in list(self.receivers):
            self.stop_system(name)
        for r in (self.tap, self.custom, self.publisher):
            try:
                if r is not None:
                    r.terminate(0)
            except PubSubPlusClientError:
                pass
        self.tap = self.custom = self.publisher = None
        self.custom_topic = ""
        service, self.service = self.service, None
        if service is not None:
            try:
                service.disconnect()
            except PubSubPlusClientError:
                pass

    def counts(self) -> tuple[dict, dict]:
        """Copies of the received and the replayed counters, taken together."""
        with self.lock:
            return dict(self.stats["received"]), dict(self.stats["replayed"])

    # --- publishing ----------------------------------------------------
    def publish(self, topic: str, payload: bytes, event_id: str,
                context: object = None) -> None:
        msg = (self.service.message_builder()
               .with_application_message_id(event_id)
               .build(bytearray(payload)))
        self.publisher.publish(msg, Topic.of(topic), user_context=context)
        with self.lock:
            self.stats["published"] += 1

    def _on_receipt(self, receipt) -> None:
        with self.lock:
            if receipt.exception is None:
                self.stats["persisted"] += 1
            else:
                self.stats["failed"] += 1
        if receipt.exception is not None:
            self.sink({"kind": "publish-failed", "error": why(receipt.exception)})

    # --- receiving -------------------------------------------------------
    def _on_message(self, system: str, message) -> None:
        topic = message.get_destination_name() or ""
        if system == "#tap":
            self.sink({"kind": "tap", "topic": topic,
                       "payload": message.get_payload_as_bytes() or b"",
                       "sent": _sent(message)})
            return
        if system == "#custom":
            with self.lock:
                self.stats["custom"] += 1
            self.sink({"kind": "custom", "topic": topic})
            return
        # A Nisshi replay arrives below mdd-replay/, a broker replay on its
        # mdm/ topic but with a sender timestamp older than its bind.
        sent = _sent(message)
        mid = _message_id(message)
        try:
            again = message.is_redelivered()
        except Exception:  # noqa: BLE001 - a callback must not raise
            again = False
        with self.lock:
            before = self.replay_before.get(system)
            if before is not None and before > time.time() * 1000 + 60_000:
                # the clock went back since that bind: no longer a usable mark
                self.replay_before.pop(system, None)
                before = None
            replay = (topic.startswith(REPLAY_ROOT + "/")
                      or (before is not None and sent is not None and sent < before))
            if mid is not None:
                # (copies: with the spool id, as one change log may hold
                # one change twice, re-published in one millisecond)
                seen, key = ((self.copies[system], (topic, mid, sent, _spool_id(message)))
                             if replay else (self.counted[system], (mid, sent)))
                if again and key in seen:
                    return   # counted already, its ack was lost: the auto-ack settles it
                seen[key] = None
                if len(seen) > COUNTED_KEEP:
                    del seen[next(iter(seen))]
            self.stats["received"][system] += 1
            if replay:
                self.stats["replayed"][system] += 1
        # sender time and message id (the change's event id): the hub sees
        # by them when a queue has delivered the changes counted ahead
        self.sink({"kind": "delivery", "system": system, "topic": topic,
                   "replay": replay, "sent": sent, "id": mid})

    def start_system(self, name: str, replay: ReplayStrategy | None = None) -> None:
        """Bind the queue mdd.<name> (an optional replay starts first).
        A plain bind keeps the mark of an earlier broker replay: its queue
        may still hold part of that replay (a rebind after "Take offline",
        for one), and live changes are newer than the mark anyway."""
        self.stop_system(name)
        b = (self.service.create_persistent_message_receiver_builder()
             .with_message_auto_acknowledgement())
        if replay is not None:
            b = b.with_message_replay(replay)
        r = b.build(Queue.durable_exclusive_queue(f"mdd.{name}"))
        r.set_termination_notification_listener(_Down(self, name, r))
        if replay is not None:
            with self.lock:
                self.replay_before[name] = int(time.time() * 1000)
        r.start()
        if replay is not None:
            with self.lock:
                self.copies[name].clear()   # accepted: the bind emptied the queue
        r.receive_async(_Handler(self, name))
        with self.lock:
            self.receivers[name] = r

    def stop_system(self, name: str) -> None:
        with self.lock:
            r = self.receivers.pop(name, None)
        if r is not None:
            try:
                r.terminate(0)
            except PubSubPlusClientError as e:
                log.warning("unbind mdd.%s: %s", name, e)

    def online(self, name: str) -> bool:
        with self.lock:
            r = self.receivers.get(name)
        return r is not None and not r.is_terminated()

    def _on_flow_down(self, name: str, receiver, event) -> None:
        with self.lock:
            gone = self.receivers.get(name) is receiver
            if gone:
                del self.receivers[name]
        if gone:
            log.warning("mdd.%s: the broker ended the flow: %s", name, event.cause)
            self.sink({"kind": "flow-down", "system": name, "error": why(event.cause)})

    def replay_system(self, name: str, start: datetime | None) -> str | None:
        """Client-initiated replay into mdd.<name>; None on success, else
        the reason (for example sub code 143: start before the log). A
        refused replay binds the queue again only when it was bound."""
        strategy = (ReplayStrategy.all_messages() if start is None
                    else ReplayStrategy.time_based(start))
        was_online = self.online(name)
        with self.lock:
            prev = self.replay_before.get(name)
        try:
            self.start_system(name, strategy)
            return None
        except MessageReplayError as e:
            log.info("replay into mdd.%s refused: %s", name, e)
            reason = f"replay refused: {why(e)}"
        except PubSubPlusClientError as e:
            log.info("replay bind of mdd.%s failed: %s", name, e)
            reason = f"bind failed: {why(e)}"
        # refused: the queue was not emptied, so what it still holds of an
        # earlier broker replay keeps that replay's mark
        with self.lock:
            if prev is None:
                self.replay_before.pop(name, None)
            else:
                self.replay_before[name] = prev
        if was_online:
            try:
                self.start_system(name)
            except PubSubPlusClientError as e:
                log.warning("rebind mdd.%s: %s", name, e)
        return reason

    # --- the new system (demo step 4) -----------------------------------
    def set_new_system_subscriptions(self, topics: list[str],
                                     stale: list[str] | tuple = ()) -> list[str]:
        """Bind mdd.new-system and make `topics` its live subscriptions.
        Removes the earlier ones, new_left and `stale` (what an earlier
        process may have left on the queue: queue subscriptions outlive
        the app). Afterwards, also after an error, new_subs and new_left
        say what may be on the queue. Returns new_left."""
        self.new_left = list(dict.fromkeys([*self.new_left, *stale]))
        if not self.online(NEW_SYSTEM):
            self.start_system(NEW_SYSTEM)
        with self.lock:
            r = self.receivers[NEW_SYSTEM]
        live = [t for t in self.new_subs if t in topics]
        maybe = list(dict.fromkeys([*self.new_subs, *self.new_left]))
        try:
            for t in [t for t in maybe if t not in topics]:
                try:
                    r.remove_subscription(TopicSubscription.of(t))
                    maybe.remove(t)
                except PubSubPlusClientError as e:
                    log.info("mdd.%s: remove %s: %s", NEW_SYSTEM, t, e)
            for t in topics:
                if t in live:
                    continue
                if t not in maybe:
                    maybe.append(t)   # on the queue if the call reached the broker
                r.add_subscription(TopicSubscription.of(t))
                live.append(t)
        finally:
            self.new_subs = [t for t in topics if t in live]
            self.new_left = [t for t in maybe if t not in live]
        return list(self.new_left)

    # --- try your own subscription (direct) -----------------------------
    def set_custom(self, topic: str) -> None:
        if self.custom is None:
            self.custom = self.service.create_direct_message_receiver_builder().build()
            self.custom.start()
            self.custom.receive_async(_Handler(self, "#custom"))
        if self.custom_topic:
            self.custom.remove_subscription(TopicSubscription.of(self.custom_topic))
        self.custom_topic = topic
        with self.lock:
            self.stats["custom"] = 0
        if topic:
            self.custom.add_subscription(TopicSubscription.of(topic))
