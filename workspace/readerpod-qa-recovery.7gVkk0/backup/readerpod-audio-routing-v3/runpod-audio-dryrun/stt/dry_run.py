"""Synthetic-only proof: no network, production DB, media URLs, API keys or GPU."""

from __future__ import annotations

import hashlib
import json
import socket
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

import httpx
from apps.extraction.transcripts import TranscriptResolver

from common.media import Lease
from stt.adapter import (
    MODEL,
    PARAMS,
    PLAN,
    RATE,
    RPC,
    _ffmpeg,
    as_track,
    checked_key,
    multipart,
    native_result,
    pages,
    parse_page,
    private_slot,
    verify_lease,
)


def synthetic_job(source: Path, language: str = "en") -> dict:
    with source.open("rb") as media:
        identity = hashlib.file_digest(media, "sha256").hexdigest()
    return {
        "operation": "stt",
        "owner_id": "00000000-0000-4000-8000-000000000001",
        "article_id": "00000000-0000-4000-8000-000000000002",
        "content_version": 7,
        "source_sha256": identity,
        "model_id": MODEL["id"],
        "model_revision": MODEL["revision"],
        "language": language,
        "params": dict(PARAMS),
    }


def profile(key: str) -> dict:
    selected = PLAN["profiles"][key]
    return {
        "name": f"readerpod-stt-{key}",
        **PLAN["worker_template"],
        "gpu": selected["gpu"],
    }


def smoke_schema(path: Path) -> dict:
    """Optional. Read an already downloaded official OpenAPI extract, never call it."""
    import jsonschema
    import yaml

    raw = path.read_bytes()
    sha = hashlib.sha256(raw).hexdigest()
    if sha != "e3db7976104a8be57e7f49d7321f2f5db65b60fdd1460890d922a368ff6ec865":
        raise ValueError("Runpod create endpoint contract changed; review and re-pin")
    body = raw.decode().split("yaml post /v2/serverless\n", 1)[1].split("\n" + chr(96) * 4, 1)[0]
    spec = yaml.safe_load(body)
    validator = jsonschema.Draft202012Validator(
        {"$ref": "#/components/schemas/CreateEndpointRequest", "components": spec["components"]}
    )
    for gpu in PLAN["profiles"]:
        req = profile(gpu)
        validator.validate(req)
        assert not validator.is_valid(req | {"gpuTypeIds": ["NVIDIA H100"]})
        assert not validator.is_valid(req | {"scaling": {"type": "QUEUE_DELAY", "queueDelay": 1}})
        assert not validator.is_valid(req | {"model": MODEL["id"]})
    return {"source_sha256": sha, "positive": 2, "negative": 6}


# Only the local fault-injection harness has a SQLite journal. In service,
# persist this fence with existing authenticated job state and private R2 CAS.
class Journal:
    def __init__(self, db: sqlite3.Connection, job: dict, lease: Lease, count: int):
        self.db, self.job, self.count = db, job, count
        assert checked_key(job) == lease.key
        with db:
            db.execute("CREATE TABLE IF NOT EXISTS runs(k TEXT PRIMARY KEY, id, attempt, state, n)")
            db.execute(
                "CREATE TABLE IF NOT EXISTS pages(k, id, idx, digest, data, PRIMARY KEY(k,id,idx))"
            )
            db.execute(
                "INSERT OR IGNORE INTO runs VALUES(?,?,?,'running',?)",
                (lease.key, lease.job_id, lease.attempt, count),
            )

    def _lock(self, callback: Lease, allowed: bool = True) -> str:
        self.db.execute("BEGIN IMMEDIATE")
        row = self.db.execute(
            "SELECT id, attempt, state, n FROM runs WHERE k=?", (callback.key,)
        ).fetchone()
        if not row or row[3] != self.count:
            raise PermissionError("Stale manifest")
        verify_lease(Lease(callback.key, row[0], row[1]), callback, row[2], self.job, allowed)
        return row[2]

    def checkpoint(
        self,
        lease: Lease,
        index: int,
        digest: str,
        result: dict | None = None,
        allowed: bool = True,
    ) -> dict | None:
        # Returns a hit only for the same work/source, job and chunk. Prevent
        # conflicting duplicate callbacks from replacing approved content.
        if not 0 <= index < self.count:
            raise ValueError("Page is not in the manifest")
        key = (lease.key, lease.job_id, index)
        with self.db:
            self._lock(lease, allowed)
            previous = self.db.execute(
                "SELECT digest, data FROM pages WHERE k=? AND id=? AND idx=?", key
            ).fetchone()
            if previous:
                prior = json.loads(previous[1])
                if digest != previous[0] or (result is not None and result != prior):
                    raise ValueError("Conflicting checkpoint")
                return prior
            if result is not None:
                self.db.execute(
                    "INSERT INTO pages VALUES(?,?,?,?,?)",
                    (*key, digest, json.dumps(result, allow_nan=False)),
                )
                self.db.execute("UPDATE runs SET state='partial' WHERE k=?", (lease.key,))
            return None

    def finish(self, lease: Lease, state: str, allowed: bool = True):
        with self.db:
            self._lock(lease, allowed)
            if state == "ready":
                n = self.db.execute(
                    "SELECT COUNT(*) FROM pages WHERE k=? AND id=?", (lease.key, lease.job_id)
                ).fetchone()[0]
                if n != self.count:
                    raise ValueError("Incomplete transcript")
            elif state == "cancelled":
                self.db.execute("DELETE FROM pages WHERE k=? AND id=?", (lease.key, lease.job_id))
            elif state != "failed":
                raise ValueError("Unsupported transition")
            self.db.execute("UPDATE runs SET state=? WHERE k=?", (state, lease.key))

    def resume(self, old: Lease) -> Lease:
        new = old.retry("failed")
        with self.db:
            result = self.db.execute(
                "UPDATE runs SET state='running', attempt=? "
                "WHERE k=? AND id=? AND attempt=? AND state='failed'",
                (new.attempt, old.key, old.job_id, old.attempt),
            )
            if result.rowcount != 1:
                raise PermissionError("Stale retry")
        return new


def fixture_words(language="en"):
    return {
        "text": "A synthetic reading test.",
        "language": language,
        "words": [
            {"word": "A", "start": 0.02, "end": 0.12},
            {"word": "synthetic", "start": 0.14, "end": 0.51},
            {"word": "reading", "start": 0.6, "end": 0.85},
            {"word": "test.", "start": 0.86, "end": 1.10},
        ],
    }


class CompleteFixture:
    """Uses ReaderPod's own transcript-track protocol. No I/O/provider."""

    provider_name = "runpod-cohere-dryrun"

    def __init__(self, job: dict, results: list):
        self.job, self.results = job, results

    def transcribe(self, audio_url, *, audio_language_hint=None):
        # TranscriptResolver already validated this locator. It never becomes
        # an upstream field, authentication input or cache identity.
        return as_track(self.job, self.results)


def simulate(root: Path, seconds: str = "10801.25", fail_index: int = 8) -> dict:
    """Crash/reopen after a failed HTTP status. The response is fabricated, not model output."""
    synthetic = root / "fixture.flac"
    _ffmpeg(
        "-f",
        "lavfi",
        "-i",
        f"anullsrc=r={RATE}:cl=mono:d={seconds}",
        "-ac",
        "1",
        "-ar",
        str(RATE),
        "-map_metadata",
        "-1",
        "-flags:a",
        "+bitexact",
        "-fflags",
        "+bitexact",
        "-c:a",
        "flac",
        str(synthetic),
    )
    job = synthetic_job(synthetic)
    lease = Lease(checked_key(job), "00000000-0000-4000-8000-000000000003", 1)
    manifest = pages(synthetic, root / "parts", job)
    total = sum(page.frames for page in manifest)
    assert total == round(float(seconds) * RATE)
    assert 0 <= fail_index < len(manifest)
    calls, sizes, sent_pages, results = [], [], [], []
    first_unconfirmed = None

    def fake(req: httpx.Request) -> httpx.Response:
        assert req.method == "POST" and req.url.path == RPC["request_path"]
        assert req.url.host == "offline123.api.runpod.ai" and not req.url.query
        assert req.headers["Authorization"] == "Bearer fixture-only"
        body = req.read()
        assert len(body) <= RPC["max_body_bytes"]
        for forbidden in (
            "https://",
            "audio_url",
            job["owner_id"],
            job["article_id"],
            lease.key,
            str(root),
            "fixture-only",
        ):
            assert forbidden.encode() not in body
        sizes.append(len(body))
        calls.append(page.index)
        if page.index == fail_index and lease.attempt == 1:
            return httpx.Response(503, json={"error": "simulated unavailable"})
        sent_pages.append(page.index)
        return httpx.Response(200, json=fixture_words())

    with httpx.Client(
        transport=httpx.MockTransport(fake),
        trust_env=False,
        follow_redirects=False,
        timeout=RPC["read_timeout_seconds"],
    ) as client:
        for cycle in (0, 1):
            with closing(sqlite3.connect(root / "fixture.sqlite3")) as db:
                journal = Journal(db, job, lease, len(manifest))
                if cycle:
                    lease = journal.resume(lease)
                    results = []
                for page in manifest:
                    digest = hashlib.sha256(page.source.read_bytes()).hexdigest()
                    result = journal.checkpoint(lease, page.index, digest)
                    if result is None:
                        if cycle and first_unconfirmed is None:
                            first_unconfirmed = page.index
                        with tempfile.TemporaryDirectory(dir=root) as folder:
                            wav = page.wav(Path(folder) / "clip.wav")
                            req = multipart(job, wav, "offline123", "fixture-only")
                            response = client.send(req)
                        if response.status_code != 200:
                            journal.finish(lease, "failed")
                            break
                        result = parse_page(page, response.json(), job["language"])
                        journal.checkpoint(lease, page.index, digest, result)
                    results.append(result)
                else:
                    assert cycle == 1
                    resolved, status = TranscriptResolver(
                        stt_provider=CompleteFixture(job, results)
                    ).resolve_with_status(
                        canonical_url="https://media.example.org/story",
                        audio_url="https://media.example.org/episode",
                        audio_lawfully_accessible=True,
                        audio_language_hint="en",
                        audio_version_hash=job["source_sha256"],
                    )
                    assert status.value == "exists"
                    completed = native_result(resolved, results, total)
                    assert completed["duration_seconds"] == float(seconds)
                    assert [x["start_ms"] for x in completed["segments"]] == [
                        round(p.offset * 1000 / RATE) + 20 for p in manifest
                    ]
                    assert len({s.locator_id for s in resolved.segments}) == len(manifest)
                    journal.finish(lease, "ready")
    assert sent_pages == list(range(len(manifest)))
    assert first_unconfirmed == fail_index
    assert len(calls) == len(manifest) + 1
    return {
        "fixture": "synthetic silence; mock word timestamps, NOT an ASR benchmark",
        "duration_seconds": float(seconds),
        "sample_count": total,
        "page_count": len(manifest),
        "largest_request_bytes": max(sizes),
        "injected_failure_zero_based_page": fail_index,
        "first_retry_page": first_unconfirmed,
        "mock_requests": len(calls),
        "prior_pages_resent": 0,
        "provider_requests": 0,
        "charges_usd": 0,
        "source_sha256": job["source_sha256"],
        "lease_key": lease.key,
        "private_key_sha256": hashlib.sha256(private_slot(job).encode()).hexdigest(),
        "last_segment_start_ms": completed["segments"][-1]["start_ms"],
        "stable_locators": len(resolved.segments),
        "state": "ready",
    }


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Run with assertions enabled")
    with (
        tempfile.TemporaryDirectory() as temp,
        patch.object(socket.socket, "connect", side_effect=AssertionError("No live connection")),
        patch.object(socket, "getaddrinfo", side_effect=AssertionError("No DNS")),
    ):
        evidence = simulate(Path(temp))
        if len(sys.argv) > 1:
            evidence["v2_schema"] = smoke_schema(Path(sys.argv[1]))
    evidence["ffmpeg"] = subprocess.check_output(["ffmpeg", "-version"], text=True).splitlines()[0]
    print(json.dumps(evidence, indent=2))
