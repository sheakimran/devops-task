"""Small demo service for the DevOps assessment.

Three endpoints only: /, /health and /metrics. All configuration comes from
environment variables so the same image runs on my laptop, in CI and on EC2.
"""

import json
import logging
import os
import sys
import time
from contextlib import asynccontextmanager

import uvicorn
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

APP_VERSION = os.getenv("APP_VERSION", "1.0.0")
ENVIRONMENT = os.getenv("ENVIRONMENT", "local")
LOG_LEVEL = os.getenv("LOG_LEVEL", "INFO").upper()
PORT = int(os.getenv("PORT", "8080"))


class JsonFormatter(logging.Formatter):
    """One JSON object per line so Loki can parse fields without regex."""

    def format(self, record: logging.LogRecord) -> str:
        payload = {
            "time": self.formatTime(record, "%Y-%m-%dT%H:%M:%S%z"),
            "level": record.levelname.lower(),
            "logger": record.name,
            "message": record.getMessage(),
            "env": ENVIRONMENT,
            "version": APP_VERSION,
        }
        for key in ("method", "path", "status", "duration_ms", "client"):
            value = getattr(record, key, None)
            if value is not None:
                payload[key] = value
        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)
        return json.dumps(payload)


handler = logging.StreamHandler(sys.stdout)
handler.setFormatter(JsonFormatter())
logging.basicConfig(level=LOG_LEVEL, handlers=[handler], force=True)
log = logging.getLogger("app")

REQUESTS = Counter(
    "http_requests_total", "HTTP requests handled", ["method", "path", "status"]
)
ERRORS = Counter("http_errors_total", "HTTP responses with status >= 500", ["path"])
LATENCY = Histogram(
    "http_request_duration_seconds", "Request latency in seconds", ["method", "path"]
)


@asynccontextmanager
async def lifespan(_: FastAPI):
    log.info("service starting", extra={"version": APP_VERSION, "port": PORT})
    yield
    log.info("service stopped, in-flight requests finished")


app = FastAPI(title="devops-task", version=APP_VERSION, lifespan=lifespan)


@app.middleware("http")
async def observe(request: Request, call_next):
    started = time.perf_counter()

    try:
        response = await call_next(request)
    except Exception:
        # A handler blew up. Count it, record it once, and answer with JSON so
        # the client gets the same shape as every other error.
        elapsed = time.perf_counter() - started
        path = getattr(request.scope.get("route"), "path", "unmatched")
        REQUESTS.labels(request.method, path, 500).inc()
        ERRORS.labels(path=path).inc()
        LATENCY.labels(request.method, path).observe(elapsed)
        log.exception(
            "unhandled error",
            extra={
                "method": request.method,
                "path": path,
                "status": 500,
                "duration_ms": round(elapsed * 1000, 2),
            },
        )
        return JSONResponse(status_code=500, content={"detail": "internal server error"})

    # Use the route template, never the raw URL, so /items/123 does not create
    # a new label value per id. The route is only known after routing, which is
    # why this runs after call_next.
    route = request.scope.get("route")
    path = getattr(route, "path", "unmatched")
    elapsed = time.perf_counter() - started

    REQUESTS.labels(request.method, path, response.status_code).inc()
    LATENCY.labels(request.method, path).observe(elapsed)
    if response.status_code >= 500:
        ERRORS.labels(path=path).inc()

    log.info(
        "request",
        extra={
            "method": request.method,
            "path": path,
            "status": response.status_code,
            "duration_ms": round(elapsed * 1000, 2),
        },
    )
    return response


@app.get("/")
async def index():
    return {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": APP_VERSION,
    }


@app.get("/health")
async def health():
    # One endpoint for liveness and readiness: the service has no external
    # dependency, so "the process answers" is the whole health story.
    return {"status": "ok", "version": APP_VERSION, "env": ENVIRONMENT}


@app.get("/metrics")
async def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/boom")
async def boom():
    # Deliberate failure. I use it to check that the error counter, the log
    # pipeline and the HighErrorRate alert actually fire. Swagger and the
    # README both say it is a demo endpoint, so nobody mistakes it for real.
    raise RuntimeError("deliberate failure for alert testing")


@app.exception_handler(404)
async def not_found(request: Request, exc: Exception):
    return JSONResponse(status_code=404, content={"detail": "not found"})


if __name__ == "__main__":
    uvicorn.run(
        "app:app",
        host="0.0.0.0",
        port=PORT,
        log_level=LOG_LEVEL.lower(),
        timeout_graceful_shutdown=10,
    )
