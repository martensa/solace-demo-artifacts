"""HTTP side: the static UI, one SSE stream (state + stream rows, broker
replay deliveries and log lines) and the commands of the demo script.
One replica: the state and the SSE fan-out live in this process.
"""

from __future__ import annotations

import asyncio
import json
import logging
from contextlib import asynccontextmanager
from datetime import datetime, timezone

from fastapi import FastAPI, HTTPException, Request
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from fastapi.staticfiles import StaticFiles

from .config import NEW_SYSTEM_PRESETS, SYSTEMS, load
from .hub import SWEEP_INTERVAL, Hub
from .lake import QUERIES
from .solace_io import why

logging.basicConfig(level=logging.INFO,
                    format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("mdd.server")
settings = load()
hub = Hub(settings)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    hub.start()
    yield
    hub.stop()


app = FastAPI(title="master-data-demo", docs_url=None, redoc_url=None,
              openapi_url=None, lifespan=lifespan)
app.mount("/static", StaticFiles(directory=settings.static_dir), name="static")


@app.middleware("http")
async def no_store(request: Request, call_next):
    resp = await call_next(request)
    resp.headers["Cache-Control"] = "no-store"
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["Content-Security-Policy"] = (
        "default-src 'self'; img-src 'self' data:; style-src 'self'; "
        "script-src 'self'; connect-src 'self'; frame-ancestors 'none'")
    return resp


@app.get("/")
async def index():
    return FileResponse(settings.static_dir / "index.html")


@app.get("/healthz")
async def healthz():
    return {"ok": True, "ready": hub.ready, "connected": hub.mesh.connected()}


@app.get("/api/meta")
async def meta():
    return {
        "systems": {n: v for n, v in SYSTEMS.items()},
        "queries": {k: {"title": q["title"], "params": q.get("params", [])}
                    for k, q in QUERIES.items()},
        "sweep_interval_s": int(SWEEP_INTERVAL.total_seconds()),
        "presets": [[t, label] for t, label in NEW_SYSTEM_PRESETS.items()],
    }


@app.get("/api/events")
async def events(request: Request):
    # Each batch of items carries the id <boot>-<seq>: a browser that
    # reconnects (Last-Event-ID) resumes after it instead of getting the
    # whole ring again; after an app restart the new ring comes whole.
    boot, _, last = request.headers.get("last-event-id", "").partition("-")
    start = (int(last) if boot == hub.boot_id and last.isascii() and last.isdigit()
             else 0)

    async def gen():
        seq = start
        tick = 0
        # the resume point first, so it holds even before the next items
        yield f"id: {hub.boot_id}-{start}\nretry: 2000\n\n"
        while not await request.is_disconnected():
            items = hub.since(seq)
            if items:
                seq = max(i["seq"] for i in items)
                yield (f"id: {hub.boot_id}-{seq}\nevent: items\n"
                       f"data: {json.dumps(items)}\n\n")
            if tick % 4 == 0:
                yield f"event: state\ndata: {json.dumps(hub.snapshot())}\n\n"
            tick += 1
            await asyncio.sleep(0.25)
    return StreamingResponse(gen(), media_type="text/event-stream",
                             headers={"X-Accel-Buffering": "no"})


def _parse_time(text: str) -> datetime:
    try:
        ts = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError as e:
        raise HTTPException(400, "invalid time") from e
    if ts.tzinfo is None:
        ts = ts.replace(tzinfo=timezone.utc)
    return ts


async def _body(request: Request) -> dict:
    try:
        body = await request.json() if await request.body() else {}
    except ValueError as e:
        raise HTTPException(400, "invalid JSON") from e
    if not isinstance(body, dict):
        raise HTTPException(400, "a JSON object is expected")
    return body


COMMANDS = frozenset({"burst", "traffic", "online", "onboard", "replay", "custom",
                      "reset", "offboard"})


def _run(name: str, body: dict) -> None:
    """One command of the page, in a worker thread. Refused while "Reset
    demo" runs, which first waits for those that got in before it (the
    gate stays held until the work is done, even if the page goes)."""
    with hub.command_gate():
        if name == "burst":
            n = int(body.get("count", 50))
            done = hub.publish_changes(max(1, min(n, 500)))
            hub.note(f"MDM hub published {done} change{'' if done == 1 else 's, each'} once.")
        elif name == "traffic":
            hub.set_traffic(float(body.get("rate", 0)))
        elif name == "online":
            hub.set_online(str(body.get("system")), bool(body.get("online")))
        elif name == "onboard":
            subs = body.get("subscriptions", [])
            hub.onboard(subs if isinstance(subs, list) else [])
        elif name == "replay":
            hub.replay(str(body.get("system")), _parse_time(str(body.get("start", ""))),
                       str(body.get("tier", "auto")))
        elif name == "custom":
            hub.set_custom(str(body.get("topic", "")).strip())
        elif name == "reset":
            hub.reset()
        elif name == "offboard":
            hub.offboard()


@app.post("/api/cmd/{name}")
async def command(name: str, request: Request):
    body = await _body(request)
    try:
        if name == "reset-demo":
            # (the page applies the reset at once: what it does after this
            # answer is not undone by the state that carries the reset)
            return {"ok": True, "reset_seq": await run_in_threadpool(hub.reset_demo)}
        if name not in COMMANDS:
            raise HTTPException(404, "unknown command")
        await run_in_threadpool(_run, name, body)
    except HTTPException:
        raise
    except (ValueError, TypeError, RuntimeError) as e:
        raise HTTPException(409, str(e)) from e
    except Exception as e:  # noqa: BLE001 - the broker refused, for one: show why
        log.exception("command %s", name)
        raise HTTPException(502, f"{type(e).__name__}: {why(e)}") from e
    return {"ok": True}


@app.post("/api/smoke")
async def smoke():
    """install.sh: one change through Solace, Nisshi and Delta."""
    try:
        return await run_in_threadpool(hub.smoke)
    except RuntimeError as e:
        raise HTTPException(409, str(e)) from e


@app.post("/api/query/{query_id}")
async def query(query_id: str, request: Request):
    if query_id not in QUERIES:
        raise HTTPException(404, "unknown query")
    body = await _body(request)
    try:
        return await run_in_threadpool(hub.lake.run, query_id,
                                       {k: str(v) for k, v in body.items()})
    except ValueError as e:
        raise HTTPException(400, str(e)) from e
    except Exception as e:  # noqa: BLE001 - show the lake error in the UI
        return JSONResponse({"error": f"{type(e).__name__}: {e}"}, status_code=502)


@app.get("/api/material/{material_id}")
async def material(material_id: str):
    import re
    if not re.fullmatch(r"M-[0-9]{6}", material_id):
        raise HTTPException(400, "invalid material id")
    try:
        return await run_in_threadpool(hub.inspect, material_id)
    except Exception as e:  # noqa: BLE001
        return JSONResponse({"error": f"{type(e).__name__}: {e}"}, status_code=502)
