import logging
import subprocess
import sys
from pathlib import Path

from django.http import HttpResponse
from django.test import Client, RequestFactory

from readerpod.middleware import RequestIdMiddleware, extract_safe_request_id


def test_first_backend_request_does_not_load_optional_heavy_sdks():
    # Use a fresh interpreter so other tests cannot warm Django's URL resolver.
    subprocess.run(
        [
            sys.executable,
            "-c",
            """
import sys
from readerpod.wsgi import application
from django.test import Client

response = Client().get("/v1/health", HTTP_HOST="localhost", HTTP_X_REQUEST_ID="req-cold-start-001")
assert response.status_code == 200 and response.json()["service"] == "readerpod-backend"
assert response["X-Request-Id"] == "req-cold-start-001"
for deferred in ("openai", "boto3", "botocore", "bs4", "markdownify", "typesafe_sdk", "httpx2", "feedparser"):
    assert deferred not in sys.modules, f"{deferred} must not be imported during cold /v1/health"
""",
        ],
        cwd=Path(__file__).resolve().parents[1],
        check=True,
        timeout=30,
    )


def test_request_id_middleware_echoes_safe_id_and_rejects_unsafe_values():
    client = Client()
    safe_resp = client.get("/v1/health", HTTP_HOST="localhost", HTTP_X_REQUEST_ID="op_12345678-abcd-ef01")
    assert safe_resp.status_code == 200
    assert safe_resp["X-Request-Id"] == "op_12345678-abcd-ef01"

    for unsafe in (
        "https://evil.example/secret?token=1",
        "eyJhbGciOiJIUzI1NiJ9.payload.sig",
        "short",
        "has spaces inside",
    ):
        assert extract_safe_request_id(unsafe) == ""
        resp = client.get("/v1/health", HTTP_HOST="localhost", HTTP_X_REQUEST_ID=unsafe)
        assert resp.status_code == 200
        assert "X-Request-Id" not in resp


def test_request_id_middleware_logs_correlated_hop_on_5xx_without_query(caplog):
    factory = RequestFactory()
    request = factory.get("/v1/health?secret=never-log-me", HTTP_X_REQUEST_ID="req-trace-503-01")
    middleware = RequestIdMiddleware(lambda _req: HttpResponse("unavailable", status=503))

    with caplog.at_level(logging.WARNING, logger="readerpod.http"):
        response = middleware(request)

    assert response.status_code == 503
    assert response["X-Request-Id"] == "req-trace-503-01"
    assert getattr(request, "request_id", "") == "req-trace-503-01"
    assert any(
        "readerpod_django_http" in rec.message
        and "request_id=req-trace-503-01" in rec.message
        and "path=/v1/health" in rec.message
        and "status=503" in rec.message
        and "never-log-me" not in rec.message
        for rec in caplog.records
    )
