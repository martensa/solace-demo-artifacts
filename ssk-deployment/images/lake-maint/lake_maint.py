#!/usr/bin/env python3
"""lake-maint: maintenance for the Delta tables that the broker ssk writes.

Commands (one JSON log line per action on stdout):

  run
      Maintain one Delta table per lake topic. Every file <topic>.json in
      SCHEMA_DIR (the broker's schema files; names that start with "." are
      skipped, such as the "..data" entries of a ConfigMap volume) names
      the table <DELTA_DATABASE>.<topic> at LAKE_URI/<DELTA_DATABASE>.<topic>,
      the location the broker writes. Tables are processed in sorted order.
      Per table: VACUUM (lite, dry_run off), checkpoint, log cleanup. No
      OPTIMIZE: a second compactor can duplicate rows (deltalake 1.6.6
      lets a compaction commit over a concurrent one that removed the same
      files). Compaction is left to the broker's sweep, which compacts and
      Z-orders only the tables the broker has written since it started
      (and stops at the first table without nisshi.lake.z_order): a table
      not written since the last restart of ssk-0 keeps its small files
      until its next write. Missing tables are skipped (status=absent). A
      commit conflict with a concurrent transaction is status=conflict and
      not fatal (the next run retries); any other commit failure is
      status=error. Exit 1 if any table ended with status=error or the
      configuration is invalid (DELTA_DATABASE unset or not matching
      ^[a-z0-9_]+$, SCHEMA_DIR unreadable, a schema file that names no
      valid table), else 0.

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

Exit 2 on a usage error. Environment: LAKE_URI (default s3://lake),
AWS_ENDPOINT_URL, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_REGION,
AWS_ALLOW_HTTP; for run also DELTA_DATABASE (required), SCHEMA_DIR
(default /schema) and VACUUM_RETENTION_HOURS (default 1). Credentials
are never logged.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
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
DATABASE_RE = re.compile(r"^[a-z0-9_]+$")
DEFAULT_SCHEMA_DIR = "/schema"
SCHEMA_SUFFIX = ".json"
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


def lake_tables(schema_dir: str, database: str) -> list[str]:
    """The tables that run maintains: "<database>.<topic>" for every file
    "<topic>.json" in schema_dir, sorted.

    The schema files are the broker's lake topics (file name = topic name),
    and the broker writes the table of a topic to <DELTA_DATABASE>.<topic>.
    Names that start with "." are skipped: in a ConfigMap volume the keys
    are symlinks into a hidden "..data" directory next to a timestamped one.
    Raises ValueError for an invalid database or table name and OSError
    when schema_dir cannot be read."""
    if not database:
        raise ValueError("DELTA_DATABASE is not set")
    if not DATABASE_RE.match(database):
        raise ValueError(f"invalid DELTA_DATABASE {database!r} "
                         f"(expected {DATABASE_RE.pattern})")
    tables = []
    for name in sorted(os.listdir(schema_dir)):
        if name.startswith(".") or not name.endswith(SCHEMA_SUFFIX):
            continue
        if not os.path.isfile(os.path.join(schema_dir, name)):
            continue
        table = f"{database}.{name[:-len(SCHEMA_SUFFIX)]}"
        if not TABLE_RE.match(table):
            raise ValueError(f"schema file {name!r} gives the invalid table "
                             f"name {table!r}")
        tables.append(table)
    return tables


def maintain(table: str, opts: dict[str, str], retention_hours: int) -> str:
    uri = table_uri(table)
    started = time.monotonic()
    try:
        if not DeltaTable.is_deltatable(uri, storage_options=opts):
            log("table", table=table, status="absent")
            return "absent"
        dtab = DeltaTable(uri, storage_options=opts)
        version_before = dtab.version()
        # Lite vacuum deletes the files of every tombstone older than the
        # retention without listing the bucket. Tombstones stay in the log
        # until delta.deletedFileRetentionDuration (7 days) ends, so every
        # run deletes most of them again (a missing file counts as deleted)
        # and commits VACUUM START and END: the count is of expired
        # tombstones, not of files removed by this run.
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
            version_before=version_before,
            version_after=dtab.version(),
            expired_tombstones=len(removed),
            seconds=round(time.monotonic() - started, 3),
        )
        return "ok"
    except CommitFailedError as exc:
        # deltalake raises CommitFailedError for every transaction error.
        # Only a conflict with a concurrent commit is left to the next run;
        # anything else (all commit attempts lost, a table feature that
        # this deltalake lacks) is an error.
        msg = str(exc)
        status = ("conflict" if "concurrent transaction" in msg.lower()
                  or "changed since last commit" in msg else "error")
        log("table", table=table, status=status, error=redact(msg))
        return status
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
    schema_dir = os.environ.get("SCHEMA_DIR", "").strip() or DEFAULT_SCHEMA_DIR
    database = os.environ.get("DELTA_DATABASE", "").strip()
    try:
        tables = lake_tables(schema_dir, database)
    except ValueError as exc:
        log("done", status="error", error=str(exc))
        return 1
    except OSError as exc:
        log("done", status="error",
            error=f"cannot read SCHEMA_DIR {schema_dir}: "
            f"{type(exc).__name__}: {exc}")
        return 1
    if not tables:
        log("done", status="ok",
            message=f"no lake tables (no *{SCHEMA_SUFFIX} in {schema_dir})")
        return 0
    opts = storage_options()
    retention = env_int("VACUUM_RETENTION_HOURS", 1, 0)
    results = [maintain(t, opts, retention) for t in tables]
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
            # Only a data commit counts: CREATE TABLE, OPTIMIZE (the
            # broker's sweep) and VACUUM (lake-maint) also raise the version.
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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="lake-maint",
        description="Delta table maintenance for the SSK lake (s3://lake) "
        "and the commit watcher of the smoke test.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("run", help="vacuum, checkpoint and clean up the Delta "
                   "table of every lake topic (one per schema file)")

    wait = sub.add_parser("wait-commit",
                          help="wait for a new WRITE commit on one table")
    wait.add_argument("--table", required=True)
    wait.add_argument("--timeout", type=int, default=120)
    wait.add_argument("--expect-absent", action="append", metavar="TABLE",
                      help="after the commit, require that TABLE has no "
                      "Delta table (repeatable)")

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
        parser.error(f"unknown command {args.command!r}")
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
