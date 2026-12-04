"""Endpoint tests. Run from the repo root: python -m pytest app/tests"""

import os
import re

os.environ["APP_VERSION"] = "0.0.0-test"
os.environ["ENVIRONMENT"] = "test"

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from fastapi.testclient import TestClient  # noqa: E402

import app as service  # noqa: E402

client = TestClient(service.app)


def test_index_returns_message_and_version():
    response = client.get("/")
    assert response.status_code == 200
    body = response.json()
    assert body["message"] == "Hello from DevOps Task!"
    assert body["status"] == "running"
    assert body["version"] == "0.0.0-test"


def test_health_is_ok():
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json()["status"] == "ok"


def test_metrics_exposes_required_series():
    client.get("/")
    response = client.get("/metrics")
    assert response.status_code == 200
    text = response.text
    assert "http_requests_total" in text
    assert "http_errors_total" in text
    assert "http_request_duration_seconds_bucket" in text


def test_metrics_counts_requests_by_route_not_by_url():
    client.get("/")
    text = client.get("/metrics").text
    sample = re.search(r'http_requests_total\{[^}]*path="/"[^}]*', text)
    assert sample is not None


def test_unknown_path_is_404_and_not_labelled_per_url():
    assert client.get("/does-not-exist-123").status_code == 404
    text = client.get("/metrics").text
    assert "/does-not-exist-123" not in text


def test_boom_returns_json_500_and_increments_the_error_counter():
    response = client.get("/boom")
    assert response.status_code == 500
    assert response.json() == {"detail": "internal server error"}

    text = client.get("/metrics").text
    assert re.search(r'http_errors_total\{path="/boom"\} [1-9]', text)
    # The failing request is still counted as a request and a latency sample.
    assert re.search(
        r'http_requests_total\{[^}]*path="/boom"[^}]*status="500"\} [1-9]', text
    )
