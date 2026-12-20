"""Competing podcast transcript completions must publish one coherent winner."""

from concurrent.futures import ThreadPoolExecutor
from threading import Barrier, local

import pytest
from django.db import connection, connections

from apps.accounts.models import UserProfile
from apps.audio import transcript_store
from apps.extraction.models import TranscriptDocument
from apps.library.models import CanonicalArticle
from apps.library.storage import TenantIsolationError, content_store


def episode_with_owner(*, private):
    owner = UserProfile.objects.create(clerk_user_id="listener", email="listener@example.org")
    zone = CanonicalArticle.VisibilityZone
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.PODCAST,
        canonical_url="https://podcasts.example.org/series/18",
        source_domain="podcasts.example.org",
        url_hash="episode-18",
        title="Conversations",
        visibility_zone=zone.PRIVATE if private else zone.PUBLIC,
        owner_user=owner if private else None,
    )
    return article, owner


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("private", [False, True])
@pytest.mark.parametrize("writers", [2, 3, 5])
def test_simultaneous_first_transcripts_publish_one_body(monkeypatch, private, writers):
    if connection.vendor != "postgresql":
        pytest.skip("Row-level concurrency needs PostgreSQL")
    article, owner = episode_with_owner(private=private)

    # Every contender observes the initial miss before any can publish.
    first_reads = Barrier(writers, timeout=15)
    state = local()
    read = transcript_store.load_completed_transcript
    put = content_store.put_json
    writes = []

    def read_together(*args, **kwargs):
        result = read(*args, **kwargs)
        if result is None and not getattr(state, "started", False):
            state.started = True
            first_reads.wait()
        return result

    def record_write(key, payload):
        writes.append((key, payload))
        return put(key, payload)

    def finish(i):
        try:
            return transcript_store.persist_completed_transcript(
                article=article,
                requesting_user_id=owner.pk,
                source_kind="rss_transcript" if i % 2 else "stt",
                provider=f"provider-{i}",
                transcript_language="en" if i % 2 else "fr",
                segments=[{"start_ms": 0, "end_ms": 500 * (i + 1), "text": f"Edition {i}"}],
            )
        finally:
            connections.close_all()

    monkeypatch.setattr(transcript_store, "load_completed_transcript", read_together)
    monkeypatch.setattr(content_store, "put_json", record_write)
    with ThreadPoolExecutor(max_workers=writers) as pool:
        results = list(pool.map(finish, range(writers)))

    assert len(writes) == 1
    assert sum(not r["reused"] for r in results) == 1
    doc = TranscriptDocument.objects.get(article=article)
    key, payload = writes[0]
    assert key == doc.r2_transcript_key
    assert doc.owner_user_id == (owner.pk if private else None)
    assert doc.source_kind == payload["source_kind"]
    assert doc.transcript_language == payload["transcript_language"]
    saved = read(article, requesting_user_id=owner.pk)
    for outcome in [*results, saved]:
        for field in ("provider", "source_kind", "transcript_language", "text", "segments"):
            assert outcome[field] == payload[field]


@pytest.mark.django_db
@pytest.mark.parametrize("change", ["version", "scope", "owner"])
def test_stale_completion_never_publishes_into_a_changed_episode(monkeypatch, change):
    article, owner = episode_with_owner(private=True)
    current = CanonicalArticle.objects.filter(pk=article.pk)
    if change == "version":
        current.update(content_version=article.content_version + 1)
    elif change == "scope":
        current.update(visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC, owner_user=None)
    else:
        peer = UserProfile.objects.create(clerk_user_id="peer", email="peer@example.org")
        current.update(owner_user=peer)

    def stale_result():
        return transcript_store.persist_completed_transcript(
            article=article,
            requesting_user_id=owner.pk,
            source_kind="stt",
            segments=[{"start_ms": 0, "end_ms": 500, "text": "Original"}],
        )

    monkeypatch.setattr(content_store, "put_json", lambda *_: pytest.fail("stale object write"))
    if change == "owner":
        with pytest.raises(TenantIsolationError):
            stale_result()
    else:
        assert stale_result() is None
    assert not TranscriptDocument.objects.filter(article=article).exists()


@pytest.mark.django_db
@pytest.mark.parametrize("failures", [1, 3])
def test_interrupted_first_write_remains_retryable(monkeypatch, failures):
    article, owner = episode_with_owner(private=True)
    writes = []
    put = content_store.put_json

    def interrupted(key, payload):
        writes.append(payload["text"])
        if len(writes) <= failures:
            raise OSError("storage unavailable")
        return put(key, payload)

    def finish(text):
        return transcript_store.persist_completed_transcript(
            article=article,
            requesting_user_id=owner.pk,
            source_kind="stt",
            segments=[{"start_ms": 0, "end_ms": 500, "text": text}],
        )

    monkeypatch.setattr(content_store, "put_json", interrupted)
    for _ in range(failures):
        with pytest.raises(OSError, match="storage unavailable"):
            finish("failed")
        assert not TranscriptDocument.objects.filter(article=article).exists()

    assert finish("recovered")["reused"] is False
    assert finish("later")["text"] == "recovered"
    assert writes == ["failed"] * failures + ["recovered"]
