import subprocess
import sys
from pathlib import Path


def test_first_backend_request_does_not_load_optional_folio_client():
    # Use a fresh interpreter so other tests cannot warm Django's URL resolver.
    subprocess.run(
        [
            sys.executable,
            "-c",
            """
import sys
from readerpod.wsgi import application
from django.test import Client

response = Client().get("/v1/health", HTTP_HOST="localhost")
assert response.status_code == 200 and response.json()["service"] == "readerpod-backend"
assert "openai" not in sys.modules
""",
        ],
        cwd=Path(__file__).resolve().parents[1],
        check=True,
        timeout=30,
    )
