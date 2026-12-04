# syntax=docker/dockerfile:1.7

# ---- build stage: compiler and pip live here only ----
FROM python:3.12.7-alpine3.20 AS builder

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /build
COPY requirements.txt .
RUN python -m venv /opt/venv \
    && /opt/venv/bin/pip install --upgrade pip \
    && /opt/venv/bin/pip install -r requirements.txt

# ---- runtime stage: same base tag, no compiler, no pip cache ----
FROM python:3.12.7-alpine3.20 AS runtime

ARG APP_VERSION=1.0.0
ARG GIT_SHA=unknown

LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small FastAPI service with Prometheus metrics for the DevOps assessment" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${GIT_SHA}" \
      org.opencontainers.image.source="https://github.com/sheakimran/devops-task" \
      org.opencontainers.image.licenses="MIT"

ENV PATH="/opt/venv/bin:${PATH}" \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PORT=8080 \
    LOG_LEVEL=INFO \
    ENVIRONMENT=prod \
    APP_VERSION=${APP_VERSION}

# uid 10001 has no shell in this image and owns nothing except /app.
RUN addgroup -g 10001 app \
    && adduser -D -H -u 10001 -G app app

WORKDIR /app
COPY --from=builder /opt/venv /opt/venv
COPY --chown=10001:10001 app.py .

USER 10001:10001
EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
    CMD wget -q -O- http://127.0.0.1:8080/health || exit 1

# uvicorn handles SIGTERM and waits up to 10s for in-flight requests.
CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "8080", "--timeout-graceful-shutdown", "10"]
