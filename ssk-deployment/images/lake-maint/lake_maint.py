#!/usr/bin/env python3
"""lake-maint: maintenance for the Delta tables that the broker nisshi writes.

Commands (one JSON log line per action on stdout):

  run
      For every entry in LAKE_TABLES and LAKE_TABLES_DEMO (whitespace
      separated, duplicates dropped, "<table>" or
      "<table>@<year_col>,<month_col>,<day_col>"): OPTIMIZE compact (only
      today's UTC partition when partition columns are given, else the
      whole table), VACUUM (lite, dry_run off), checkpoint, log cleanup.
      Missing tables are skipped (status=absent). A commit conflict with
      the broker's own sweep is status=conflict and not fatal. Exit 1 if
      any table ended with status=error, else 0.

  wait-commit --table T --timeout S [--expect-absent TABLE ...]
      Print {"event":"baseline","table":T,"version":N} (N = -1 when the
      table does not exist yet), then poll every 2 s until the history
      holds a WRITE commit newer than N (CREATE TABLE, OPTIMIZE and VACUUM
      commits do not count); print {"event":"commit","version":M,
      "operation":"WRITE","files":K}. Then check that every
      --expect-absent table has no Delta table (a raw topic is never
      written to the lake) and print {"event":"absent","table":X,
      "ok":true|false} for each. Exit 0 when the commit came and every
      such table is absent, 1 on timeout or when the lake could not be
      read for the check, 3 when an --expect-absent table exists. Used by
      the smoke test.

  kafka-delete-groups --bootstrap HOST:PORT --pattern GLOB [--timeout S]
      Delete the Kafka consumer groups whose id matches GLOB (fnmatch,
      case-sensitive): ListGroups v0, then DeleteGroups v0 for the
      matching groups, over plaintext TCP (stdlib only, no TLS, no SASL).
      A group that still has members (NON_EMPTY_GROUP, 68) is retried
      every 2 s until the timeout (default 30 s), then kept;
      GROUP_ID_NOT_FOUND (69) counts as gone. Refuses a pattern that is
      empty, "*", or has a literal prefix shorter than 4 characters
      before the first * ? or [. Prints {"event":"group","group":G,
      "status":"deleted"|"gone"|"kept"|"error","error_code":C,
      "attempts":N} per matching group and a {"event":"done",
      "status":"ok"|"error","matched":M,"deleted":D,"gone":X,"kept":K,
      "failed":F,...} summary ("error" holds a connection or protocol
      failure). Exit 0 when every matching group is gone or kept as
      non-empty, 1 on a connection or protocol error or any other error
      code. Used by the smoke test for the consumer groups of its Kafka
      receiver.

  set-log-retention --table T [--interval "interval 2 days"]
                    --nisshi-stopped
      Set delta.logRetentionDuration. A table-property commit breaks the
      cached table handle of a running broker nisshi until it restarts,
      so the command refuses to run without --nisshi-stopped (scale
      sts/nisshi to 0 first, which also stops the Solace bridge).
      --nisshi-lake-stopped is a hidden alias from the two-broker layout.
      Never used by the CronJob.

Exit 2 on a usage error. Environment: LAKE_URI (default s3://lake),
AWS_ENDPOINT_URL, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_REGION,
AWS_ALLOW_HTTP, LAKE_TABLES (infrastructure), LAKE_TABLES_DEMO (optional,
ssk-mdm-demo), VACUUM_RETENTION_HOURS (default 1), MAX_CONCURRENT_TASKS
(default 1). kafka-delete-groups needs none of them. Credentials are
never logged.
"""

from __future__ import annotations

import argparse
import datetime as dt
import fnmatch
import json
import os
import re
import socket
import struct
import sys
import time

from deltalake import DeltaTable
from deltalake.exceptions import CommitFailedError

STORAGE_ENV_KEYS = (
    "AWS_ENDPOINT_URL",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_REGION",
    "AWS_ALLOW_HTTP",
)
SECRET_ENV_KEYS = ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY")
TABLE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
COLUMN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
INTERVAL_RE = re.compile(
    r"^interval [1-9][0-9]* (second|minute|hour|day|week)s?$"
)
POLL_SECONDS = 2.0
ABSENT_CHECK_ATTEMPTS = 3


def now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def redact(text: str) -> str:
    """Remove credential values from a message before it is logged."""
    for key in SECRET_ENV_KEYS:
        value = os.environ.get(key, "")
        if len(value) >= 4:
            text = text.replace(value, "***")
    return text


def emit(obj: dict) -> None:
    """Print one compact JSON line and flush (the smoke test greps it)."""
    print(json.dumps(obj, separators=(",", ":"), default=str), flush=True)


def log(event: str, **fields) -> None:
    emit({"ts": now_iso(), "event": event, **fields})


def storage_options() -> dict[str, str]:
    return {k: os.environ[k] for k in STORAGE_ENV_KEYS if os.environ.get(k)}


def lake_uri() -> str:
    return os.environ.get("LAKE_URI", "s3://lake").rstrip("/")


def table_uri(table: str) -> str:
    if not TABLE_RE.match(table):
        raise ValueError(f"invalid table name: {table!r}")
    return f"{lake_uri()}/{table}"


def env_int(name: str, default: int, minimum: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        value = int(raw)
    except ValueError:
        raise SystemExit(f"error: {name} must be an integer") from None
    if value < minimum:
        raise SystemExit(f"error: {name} must be >= {minimum}")
    return value


def parse_entries(spec: str) -> list[tuple[str, list[str]]]:
    """Parse LAKE_TABLES into (table, [year_col, month_col, day_col])."""
    entries = []
    for token in spec.split():
        table, _, cols = token.partition("@")
        columns = [c for c in cols.split(",") if c] if cols else []
        if not TABLE_RE.match(table):
            raise ValueError(f"invalid table name in LAKE_TABLES: {table!r}")
        if columns and (
            len(columns) != 3 or not all(COLUMN_RE.match(c) for c in columns)
        ):
            raise ValueError(
                f"invalid partition columns for {table!r}: expected "
                "<year_col>,<month_col>,<day_col>"
            )
        if any(table == seen for seen, _ in entries):
            continue  # the first entry of a table wins
        entries.append((table, columns))
    return entries


def maintain(table: str, columns: list[str], opts: dict[str, str],
             retention_hours: int, tasks: int) -> str:
    uri = table_uri(table)
    started = time.monotonic()
    try:
        if not DeltaTable.is_deltatable(uri, storage_options=opts):
            log("table", table=table, status="absent")
            return "absent"
        dtab = DeltaTable(uri, storage_options=opts)
        filters = None
        if columns:
            missing = [c for c in columns
                       if c not in dtab.metadata().partition_columns]
            if missing:
                raise ValueError(f"not partition columns: {missing}")
            today = dt.datetime.now(dt.timezone.utc).date()
            filters = [
                (columns[0], "=", today.year),
                (columns[1], "=", today.month),
                (columns[2], "=", today.day),
            ]
        version_before = dtab.version()
        metrics = dtab.optimize.compact(
            partition_filters=filters, max_concurrent_tasks=tasks
        )
        removed = dtab.vacuum(
            retention_hours=retention_hours,
            dry_run=False,
            enforce_retention_duration=False,
            full=False,
        )
        dtab.create_checkpoint()
        dtab.cleanup_metadata()
        log(
            "table",
            table=table,
            status="ok",
            partition=None if filters is None else
            {c: v for c, _, v in filters},
            version_before=version_before,
            version_after=dtab.version(),
            files_added=metrics.get("numFilesAdded"),
            files_removed=metrics.get("numFilesRemoved"),
            vacuumed=len(removed),
            seconds=round(time.monotonic() - started, 3),
        )
        return "ok"
    except CommitFailedError as exc:
        log("table", table=table, status="conflict", error=redact(str(exc)))
        return "conflict"
    except Exception as exc:  # noqa: BLE001 -- one table must not stop the run
        log(
            "table",
            table=table,
            status="error",
            error_type=type(exc).__name__,
            error=redact(str(exc)),
        )
        return "error"


def cmd_run(_args: argparse.Namespace) -> int:
    try:
        spec = " ".join(
            os.environ.get(name, "") for name in ("LAKE_TABLES", "LAKE_TABLES_DEMO")
        )
        entries = parse_entries(spec)
    except ValueError as exc:
        log("done", status="error", error=str(exc))
        return 1
    if not entries:
        log("done", status="ok", message="no tables configured")
        return 0
    opts = storage_options()
    retention = env_int("VACUUM_RETENTION_HOURS", 1, 0)
    tasks = env_int("MAX_CONCURRENT_TASKS", 1, 1)
    results = [maintain(t, c, opts, retention, tasks) for t, c in entries]
    counts = {s: results.count(s) for s in sorted(set(results))}
    failed = "error" in counts
    log("done", status="error" if failed else "ok", tables=counts)
    return 1 if failed else 0


def current_version(uri: str, opts: dict[str, str]) -> int:
    if not DeltaTable.is_deltatable(uri, storage_options=opts):
        return -1
    return DeltaTable(uri, storage_options=opts).version()


def check_absent(tables: list[tuple[str, str]], opts: dict[str, str]) -> int:
    """Check that each (table, uri) has no Delta table: 0, 3 if one exists,
    1 if the lake could not be read for a table (after a few attempts)."""
    present, unreadable = [], []
    for table, uri in tables:
        error = None
        for attempt in range(ABSENT_CHECK_ATTEMPTS):
            if attempt:
                time.sleep(POLL_SECONDS)
            try:
                exists = DeltaTable.is_deltatable(uri, storage_options=opts)
                error = None
                break
            except Exception as exc:  # noqa: BLE001 -- retried, then reported
                error = f"{type(exc).__name__}: {redact(str(exc))}"
        if error is not None:
            emit({"event": "absent", "table": table, "ok": False,
                  "error": error})
            unreadable.append(table)
            continue
        emit({"event": "absent", "table": table, "ok": not exists})
        if exists:
            present.append(table)
    if present:
        print("error: these tables must not exist in the lake, but do: "
              + ", ".join(present)
              + " (a raw topic, nisshi.schema.validation=false, must never"
              " reach Delta)", file=sys.stderr)
        return 3
    if unreadable:
        print("error: could not check the absence of: "
              + ", ".join(unreadable), file=sys.stderr)
        return 1
    return 0


def cmd_wait_commit(args: argparse.Namespace) -> int:
    opts = storage_options()
    uri = table_uri(args.table)
    absent = [(t, table_uri(t)) for t in args.expect_absent or []]
    baseline = current_version(uri, opts)
    emit({"event": "baseline", "table": args.table, "version": baseline})
    deadline = time.monotonic() + args.timeout
    last_error = None
    while time.monotonic() < deadline:
        time.sleep(POLL_SECONDS)
        try:
            if not DeltaTable.is_deltatable(uri, storage_options=opts):
                continue
            dtab = DeltaTable(uri, storage_options=opts)
            version = dtab.version()
            if version <= baseline:
                continue
            # Only a data commit counts: CREATE TABLE, OPTIMIZE (broker
            # sweep or CronJob) and VACUUM also raise the version.
            writes = [h.get("version") for h in dtab.history(version - baseline)
                      if h.get("operation") == "WRITE"
                      and isinstance(h.get("version"), int)
                      and h["version"] > baseline]
            if writes:
                emit({"event": "commit", "version": max(writes),
                      "operation": "WRITE", "files": len(dtab.file_uris())})
                return check_absent(absent, opts)
        except Exception as exc:  # noqa: BLE001 -- keep polling until timeout
            last_error = f"{type(exc).__name__}: {redact(str(exc))}"
    fields = {"event": "timeout", "table": args.table, "version": baseline}
    if last_error:
        fields["last_error"] = last_error
    emit(fields)
    return 1


# --- Kafka consumer groups (stdlib only) ---------------------------------
# Wire format of the Apache Kafka protocol, checked against the message
# definitions of Nisshi's codec (nisshi-sans-io/message/*.json). Every
# request and response is framed by an int32 size. Request header v1
# (non-flexible): api_key int16, api_version int16, correlation_id int32,
# client_id NULLABLE_STRING. Response header v0: correlation_id int32.
# STRING = int16 length + UTF-8 bytes (-1 = null where nullable), ARRAY =
# int32 count + elements, integers big-endian.
#   ListGroups v0 (key 16)    request {}; response {error_code int16,
#                             groups [{group_id STRING,
#                             protocol_type STRING}]}
#   DeleteGroups v0 (key 42)  request {groups_names [STRING]}; response
#                             {throttle_time_ms int32, results
#                             [{group_id STRING, error_code int16}]}
# Nisshi's FindCoordinator names the broker that receives the request, so
# both calls go to the bootstrap broker.
KAFKA_CLIENT_ID = "lake-maint"
API_LIST_GROUPS = 16
API_DELETE_GROUPS = 42
ERR_NONE = 0
ERR_NON_EMPTY_GROUP = 68
ERR_GROUP_ID_NOT_FOUND = 69
# Retriable in Kafka: COORDINATOR_LOAD_IN_PROGRESS (14),
# COORDINATOR_NOT_AVAILABLE (15, Nisshi's answer to a storage failure
# that may clear) and NOT_COORDINATOR (16).
RETRIABLE_ERRORS = frozenset((14, 15, 16))
KAFKA_SOCKET_TIMEOUT = 10.0
MAX_RESPONSE_BYTES = 16 * 1024 * 1024
MIN_PATTERN_PREFIX = 4
BOOTSTRAP_RE = re.compile(
    r"^(?P<host>[A-Za-z0-9][A-Za-z0-9.-]*|\[[0-9A-Fa-f:.]+\]):(?P<port>[0-9]{1,5})$"
)


class KafkaError(Exception):
    """A connection or protocol failure of a Kafka call."""


def kafka_string(value: str | None) -> bytes:
    """Encode a STRING (NULLABLE_STRING when None is allowed)."""
    if value is None:
        return struct.pack(">h", -1)
    raw = value.encode("utf-8")
    if len(raw) > 0x7FFF:
        raise ValueError(f"string too long for the Kafka protocol: {value[:40]!r}")
    return struct.pack(">h", len(raw)) + raw


def encode_request(api_key: int, api_version: int, correlation_id: int,
                   body: bytes, client_id: str | None = KAFKA_CLIENT_ID) -> bytes:
    """Frame one request: int32 size, request header v1, body."""
    message = (struct.pack(">hhi", api_key, api_version, correlation_id)
               + kafka_string(client_id) + body)
    return struct.pack(">i", len(message)) + message


def encode_delete_groups_v0(groups: list[str]) -> bytes:
    """DeleteGroups v0 body: groups_names, an ARRAY of STRING."""
    return struct.pack(">i", len(groups)) + b"".join(
        kafka_string(group) for group in groups)


class KafkaReader:
    """Reads the fields of one response body; every read is bounds-checked."""

    def __init__(self, data: bytes) -> None:
        self.data = data
        self.pos = 0

    def take(self, size: int) -> bytes:
        if size < 0 or self.pos + size > len(self.data):
            raise KafkaError(f"truncated response: {size} bytes wanted at "
                             f"offset {self.pos} of {len(self.data)}")
        chunk = self.data[self.pos:self.pos + size]
        self.pos += size
        return chunk

    def int16(self) -> int:
        return struct.unpack(">h", self.take(2))[0]

    def int32(self) -> int:
        return struct.unpack(">i", self.take(4))[0]

    def string(self) -> str:
        size = self.int16()
        if size < 0:
            raise KafkaError("null string in a non-nullable field")
        try:
            return self.take(size).decode("utf-8")
        except UnicodeDecodeError as exc:
            raise KafkaError(f"string is not UTF-8: {exc}") from None

    def count(self, min_element_size: int) -> int:
        """The element count of a non-nullable ARRAY."""
        count = self.int32()
        if count < 0:
            raise KafkaError("null array in a non-nullable field")
        if count * min_element_size > len(self.data) - self.pos:
            raise KafkaError(f"array of {count} elements exceeds the response")
        return count

    def end(self) -> None:
        if self.pos != len(self.data):
            raise KafkaError(f"{len(self.data) - self.pos} unexpected bytes "
                             "after the last field")


def decode_list_groups_v0(body: bytes) -> tuple[int, list[tuple[str, str]]]:
    """ListGroups v0 response body -> (error_code, [(group_id, protocol_type)])."""
    reader = KafkaReader(body)
    error_code = reader.int16()
    groups = []
    for _ in range(reader.count(4)):
        group_id = reader.string()
        groups.append((group_id, reader.string()))
    reader.end()
    return error_code, groups


def decode_delete_groups_v0(body: bytes) -> tuple[int, list[tuple[str, int]]]:
    """DeleteGroups v0 response body -> (throttle_time_ms, [(group_id, error_code)])."""
    reader = KafkaReader(body)
    throttle_time_ms = reader.int32()
    results = []
    for _ in range(reader.count(4)):
        group_id = reader.string()
        results.append((group_id, reader.int16()))
    reader.end()
    return throttle_time_ms, results


def recv_exact(sock, size: int) -> bytes:
    chunks = []
    while size > 0:
        chunk = sock.recv(min(size, 65536))
        if not chunk:
            raise KafkaError("the broker closed the connection")
        chunks.append(chunk)
        size -= len(chunk)
    return b"".join(chunks)


def parse_bootstrap(bootstrap: str) -> tuple[str, int]:
    match = BOOTSTRAP_RE.match(bootstrap)
    if not match or not 0 < int(match.group("port")) < 65536:
        raise ValueError(f"invalid --bootstrap {bootstrap!r} (expected HOST:PORT)")
    return match.group("host").strip("[]"), int(match.group("port"))


class KafkaClient:
    """One request per plaintext TCP connection to one broker."""

    def __init__(self, host: str, port: int,
                 timeout: float = KAFKA_SOCKET_TIMEOUT, connect=None) -> None:
        self.address = (host, port)
        self.timeout = timeout
        self.connect = connect or socket.create_connection
        self.correlation_id = 0

    def call(self, api_key: int, api_version: int, body: bytes) -> bytes:
        """Send one request, return the response body (header checked)."""
        self.correlation_id += 1
        request = encode_request(api_key, api_version, self.correlation_id, body)
        try:
            with self.connect(self.address, timeout=self.timeout) as sock:
                sock.sendall(request)
                size = struct.unpack(">i", recv_exact(sock, 4))[0]
                if not 4 <= size <= MAX_RESPONSE_BYTES:
                    raise KafkaError(f"response size {size} out of range")
                frame = recv_exact(sock, size)
        except OSError as exc:
            raise KafkaError(f"{type(exc).__name__}: {exc} "
                             f"({self.address[0]}:{self.address[1]})") from None
        correlation_id = struct.unpack(">i", frame[:4])[0]
        if correlation_id != self.correlation_id:
            raise KafkaError(f"correlation id {correlation_id} in the response, "
                             f"{self.correlation_id} expected")
        return frame[4:]


def check_group_pattern(pattern: str) -> None:
    """Refuse a pattern that could match groups of others."""
    prefix = re.split(r"[*?\[]", pattern, maxsplit=1)[0]
    if pattern in ("", "*") or len(prefix) < MIN_PATTERN_PREFIX:
        raise ValueError(
            f"refusing --pattern {pattern!r}: it needs a literal prefix of at "
            f"least {MIN_PATTERN_PREFIX} characters before any * ? or [")
    if any(ch.isspace() or not ch.isprintable() for ch in pattern):
        raise ValueError(f"refusing --pattern {pattern!r}: space or control "
                         "character")
    try:
        re.compile(fnmatch.translate(pattern))
    except re.error as exc:
        raise ValueError(f"refusing --pattern {pattern!r}: {exc}") from None


def list_group_ids(client: KafkaClient, deadline: float) -> list[str]:
    while True:
        error_code, groups = decode_list_groups_v0(
            client.call(API_LIST_GROUPS, 0, b""))
        if error_code == ERR_NONE:
            return [group_id for group_id, _ in groups]
        if (error_code not in RETRIABLE_ERRORS
                or time.monotonic() + POLL_SECONDS > deadline):
            raise KafkaError(f"ListGroups answered error code {error_code}")
        time.sleep(POLL_SECONDS)


def cmd_kafka_delete_groups(args: argparse.Namespace) -> int:
    check_group_pattern(args.pattern)
    host, port = parse_bootstrap(args.bootstrap)
    client = KafkaClient(host, port)
    started = time.monotonic()
    deadline = started + args.timeout
    matching: list[str] = []
    # group -> [status, error_code, attempts]; status deleted | gone |
    # kept (non-empty) | error
    outcome: dict[str, list] = {}
    failure = None
    try:
        matching = sorted({group for group in list_group_ids(client, deadline)
                           if fnmatch.fnmatchcase(group, args.pattern)})
        pending = matching
        while pending:
            _, results = decode_delete_groups_v0(client.call(
                API_DELETE_GROUPS, 0, encode_delete_groups_v0(pending)))
            answers = dict(results)
            retry = []
            for group in pending:
                attempts = outcome.get(group, [None, None, 0])[2] + 1
                code = answers.get(group)
                if code == ERR_NONE:
                    status = "deleted"
                elif code == ERR_GROUP_ID_NOT_FOUND:
                    status = "gone"
                elif code == ERR_NON_EMPTY_GROUP or code in RETRIABLE_ERRORS:
                    status = "kept" if code == ERR_NON_EMPTY_GROUP else "error"
                    retry.append(group)
                else:  # another error code, or no result for the group
                    status = "error"
                outcome[group] = [status, code, attempts]
            if not retry or time.monotonic() + POLL_SECONDS > deadline:
                break
            time.sleep(POLL_SECONDS)
            pending = retry
    except KafkaError as exc:
        failure = str(exc)
    # Summary counts per status; "failed" counts the groups with status
    # error, "error" is reserved for the connection or protocol failure.
    counts = {"deleted": 0, "gone": 0, "kept": 0, "failed": 0}
    for group in matching:
        status, code, attempts = outcome.get(group, ["error", None, 0])
        counts["failed" if status == "error" else status] += 1
        fields = {"group": group, "status": status, "error_code": code,
                  "attempts": attempts}
        if status == "error" and code is None and failure is None:
            fields["error"] = "no result for the group in the response"
        log("group", **fields)
    ok = failure is None and counts["failed"] == 0
    summary = {"status": "ok" if ok else "error", "pattern": args.pattern,
               "matched": len(matching), **counts,
               "seconds": round(time.monotonic() - started, 3)}
    if failure is not None:
        summary["error"] = failure
    log("done", **summary)
    return 0 if ok else 1


def cmd_set_log_retention(args: argparse.Namespace) -> int:
    if not args.nisshi_stopped:
        print(
            "error: refusing to change table properties while the broker "
            "nisshi may be running (the commit would break its cached table "
            "handle until it restarts). Scale sts/nisshi to 0 (this also "
            "stops the Solace bridge), then re-run with --nisshi-stopped.",
            file=sys.stderr,
        )
        return 2
    if not INTERVAL_RE.match(args.interval):
        print(f"error: invalid interval {args.interval!r} "
              "(expected e.g. 'interval 2 days')", file=sys.stderr)
        return 2
    opts = storage_options()
    uri = table_uri(args.table)
    if not DeltaTable.is_deltatable(uri, storage_options=opts):
        log("set-log-retention", table=args.table, status="absent")
        return 1
    dtab = DeltaTable(uri, storage_options=opts)
    dtab.alter.set_table_properties(
        {"delta.logRetentionDuration": args.interval}
    )
    log("set-log-retention", table=args.table, status="ok",
        interval=args.interval, version=dtab.version())
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="lake-maint",
        description="Delta table maintenance for the SSK lake (s3://lake) "
        "and the consumer-group cleanup of the smoke test.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("run", help="optimize, vacuum and clean up LAKE_TABLES")

    wait = sub.add_parser("wait-commit",
                          help="wait for a new WRITE commit on one table")
    wait.add_argument("--table", required=True)
    wait.add_argument("--timeout", type=int, default=120)
    wait.add_argument("--expect-absent", action="append", metavar="TABLE",
                      help="after the commit, require that TABLE has no "
                      "Delta table (repeatable)")

    groups = sub.add_parser("kafka-delete-groups",
                            help="delete the Kafka consumer groups that "
                            "match a pattern")
    groups.add_argument("--bootstrap", required=True, metavar="HOST:PORT")
    groups.add_argument("--pattern", required=True, metavar="GLOB")
    groups.add_argument("--timeout", type=int, default=30,
                        help="seconds to retry a non-empty group")

    ret = sub.add_parser("set-log-retention",
                         help="set delta.logRetentionDuration on one table")
    ret.add_argument("--table", required=True)
    ret.add_argument("--interval", default="interval 2 days")
    ret.add_argument("--nisshi-stopped", action="store_true",
                     help="confirm that sts/nisshi is scaled to 0")
    # Name from the two-broker layout (deploy/nisshi-lake), hidden.
    ret.add_argument("--nisshi-lake-stopped", dest="nisshi_stopped",
                     action="store_true", help=argparse.SUPPRESS)

    args = parser.parse_args(argv)
    try:
        if args.command == "run":
            return cmd_run(args)
        if args.command == "wait-commit":
            if args.timeout < 1:
                parser.error("--timeout must be >= 1")
            if args.table in (args.expect_absent or []):
                parser.error("--expect-absent must name another table than --table")
            return cmd_wait_commit(args)
        if args.command == "kafka-delete-groups":
            if args.timeout < 1:
                parser.error("--timeout must be >= 1")
            return cmd_kafka_delete_groups(args)
        return cmd_set_log_retention(args)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
