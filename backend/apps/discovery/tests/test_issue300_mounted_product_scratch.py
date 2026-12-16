"""Exact held Worker–Django junction, synthetic data only, no third-party requests."""
import json
import os
import subprocess
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread
from unittest.mock import Mock

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from django.db import connections
from django.test import Client

from apps.accounts.models import UserProfile
from apps.discovery.models import CatalogItem
from apps.discovery.tests.test_reading_candidates import make_articles
from apps.extraction.models import ImportJob
from apps.library.models import LibraryItem
from apps.sync.models import ReadingHistoryEvent

SECRET = "bound-synthetic-product-mount"
ARTIFACT = "b" * 64
ISSUER = "https://issuer.example.invalid"


@pytest.mark.django_db(transaction=True)
def test_guarded_save_and_link_only_real_product_mount(settings, monkeypatch, tmp_path):
    settings.WORKER_SHARED_SECRET = SECRET
    settings.CLERK_ISSUER = ISSUER
    settings.CLERK_JWKS_URL = ISSUER + "/.well-known/jwks.json"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    settings.CLERK_AUTHORIZED_PARTIES = ()
    settings.READERPOD_CLERK_SOURCE_ISSUER = ISSUER
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: ARTIFACT)
    signing = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    jwks = Mock()
    jwks.get_signing_key_from_jwt.return_value.key = signing.public_key()
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: jwks)
    tokens = {}
    actors = {}
    for name in ("alpha", "beta"):
        actor = "user_fixture" + name
        actors[name] = UserProfile.objects.create(clerk_user_id=actor)
        now = int(time.time())
        tokens[actor] = jwt.encode({
            "iss":ISSUER, "aud":"readerpod-fixture", "sub":actor, "sid":"sess_fixture"+name,
            "sts":"active", "iat":now-2, "nbf":now-2, "exp":now+300,
        }, signing, algorithm="RS256", headers={"kid":"synthetic"})
    source = make_articles(2, domain="journal.example.org")
    articles = list(CatalogItem.objects.filter(source=source).order_by("id"))
    for row, basis in zip(articles, ("edge_discover_metadata_only", "author_feed_or_archive_metadata_only")):
        row.rights_state = CatalogItem.RightsState.METADATA_ONLY
        row.rights_basis = basis
        row.save(update_fields=["rights_basis", "rights_state"])
    validation = Client().post("/v1/discover/catalog/reading-candidates", content_type="application/json",
        data=json.dumps({"lane":"verify", "ids":[str(row.pk) for row in articles], "exclude_domains":[]}),
        HTTP_X_WORKER_SECRET=SECRET)
    assert validation.status_code == 200, validation.content
    qualified = validation.json()["items"]
    assert len(qualified) == 2
    assert [row["guarded_reader_copy"] for row in qualified] == [True, False]
    from apps.library.models import CanonicalArticle

    # A legitimately retained private body supports rich owner anchors. The
    # guarded public reader above remains a different kind of saved work.
    copied = CanonicalArticle.objects.create(
        source_type="web", canonical_url="https://copy.example.org/synthetic", source_domain="copy.example.org",
        url_hash="7"*64, visibility_zone="private", owner_user=actors["alpha"], access_state="authorized_full",
        title="Synthetic ordinary saved copy", content_json={"content_version":1,"blocks":[{
            "locator_id":"blk_v1_0000_a1b2c3d4","position":0,"block_type":"paragraph","plain_text":"前文 🙂!",
        }]},
    )
    ordinary = LibraryItem.objects.create(user=actors["alpha"], article=copied, state="archive", import_status="ready")
    state = tmp_path / "trusted-synthetic-wire.json"
    state.write_text(json.dumps({"rows":[row | {"source_slug":"synthetic"} for row in qualified],
        "tokens":tokens,"ordinary":str(ordinary.pk)}))

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def handle_request(self):
            try:
                headers = {k:v for k,v in self.headers.items()
                           if k.lower() not in {"host", "connection", "content-length", "content-type"}}
                if self.path == "/fixture-control/withdraw":
                    CatalogItem.objects.filter(pk=articles[0].pk).update(rights_state="withdrawn")
                    from django.http import JsonResponse

                    outcome = JsonResponse({"ok":True})
                elif self.path == "/fixture-control/check-no-visits":
                    from django.http import JsonResponse

                    value = LibraryItem.objects.get(user=actors["alpha"], article_id=articles[0].article_id)
                    outcome = JsonResponse({"count":ReadingHistoryEvent.objects.count(),
                                            "revision":value.read_revision,"completed":value.read_completed})
                elif self.command == "POST":
                    body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                    outcome = Client().generic("POST", self.path, data=body, content_type="application/json", headers=headers)
                else:
                    outcome = Client().generic("GET", self.path, headers=headers)
                self.send_response(outcome.status_code)
                for key, val in outcome.items():
                    if key.lower() not in {"content-length", "connection"}:
                        self.send_header(key,val)
                self.send_header("Content-Length", str(len(outcome.content)))
                self.end_headers()
                self.wfile.write(outcome.content)
            finally:
                connections.close_all()

        do_POST = handle_request
        do_GET = handle_request

    server = ThreadingHTTPServer(("127.0.0.1",0), Handler)
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        root = Path(__file__).resolve().parents[4]
        w = root/"infra/workers"
        done = subprocess.run([
            os.environ["TEST_NODE"], "--import", str(w/"__tests__/ts-loader.mjs"),
            str(root/"proof-lab/issue300/guarded-library.mjs"), str(w),
            f"http://127.0.0.1:{server.server_port}", str(state),
        ], capture_output=True, text=True, check=False, timeout=25)
        assert done.returncode == 0, done.stdout + done.stderr
        receipt = json.loads(done.stdout)
        assert receipt["io"]["external"] == 0 and receipt["mounts"] >= 12
        assert LibraryItem.objects.filter(user=actors["alpha"]).count() == 3
        assert not LibraryItem.objects.filter(user=actors["beta"]).exists()
        assert ImportJob.objects.count() == 2
        visit = ReadingHistoryEvent.objects.get()
        assert str(visit.pk) == receipt["visit"] and visit.user == actors["alpha"]
        assert visit.library_item_id is None and visit.verified_article_id == articles[0].article_id
        item = LibraryItem.objects.get(pk=receipt["item"])
        assert item.read_revision == receipt["beforeReading"]["revision"]
        assert item.read_completed == receipt["beforeReading"]["completed"]
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=1)


@pytest.mark.django_db(transaction=True)
def test_publisher_caption_reuse_and_non_dispatch_real_worker(settings, monkeypatch, tmp_path):
    from datetime import timedelta
    from hashlib import sha256

    from django.http import JsonResponse
    from django.utils import timezone

    from apps.audio.tts_providers import FishAudioSTTService
    from apps.discovery.catalog_seed import CuratedSource
    from apps.discovery.management.commands.sync_discovery_supply import seed_curated_sources
    from apps.discovery.models import DiscoverySource
    from apps.discovery.service import _upsert_public_catalog_item
    from apps.extraction import publisher_intake
    from apps.extraction.models import TranscriptDocument
    from apps.extraction.reader_transcripts import current_episode
    from apps.library.storage import content_store

    settings.WORKER_SHARED_SECRET = SECRET
    settings.CLERK_ISSUER = ISSUER
    settings.CLERK_JWKS_URL = ISSUER + "/.well-known/jwks.json"
    settings.CLERK_AUDIENCE = "readerpod-fixture"
    settings.CLERK_AUTHORIZED_PARTIES = ()
    settings.READERPOD_CLERK_SOURCE_ISSUER = ISSUER
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: ARTIFACT)
    signing = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    jwks = Mock()
    jwks.get_signing_key_from_jwt.return_value.key = signing.public_key()
    monkeypatch.setattr("apps.accounts.auth._get_jwks_client", lambda _: jwks)
    tokens = {}
    actors = {}
    for name in ("alpha", "beta"):
        actor = "user_fixture" + name
        actors[name] = UserProfile.objects.create(clerk_user_id=actor)
        now = int(time.time())
        tokens[actor] = jwt.encode({
            "iss":ISSUER, "aud":"readerpod-fixture", "sub":actor, "sid":"sess_fixture"+name,
            "sts":"active", "iat":now-2, "nbf":now-2, "exp":now+300,
        }, signing, algorithm="RS256", headers={"kid":"synthetic"})
    forbidden = Mock(side_effect=AssertionError("must not enter provider"))
    monkeypatch.setattr(FishAudioSTTService, "transcribe_bytes", forbidden)
    monkeypatch.setattr(FishAudioSTTService, "transcribe_audio_url", forbidden)
    monkeypatch.setattr(FishAudioSTTService, "download_audio_url", forbidden)
    monkeypatch.setenv("LOCAL_R2_DIR", str(tmp_path/"synthetic-caption-storage"))
    monkeypatch.setattr(content_store,"_r2_enabled",lambda:False)
    feed, media, canonical, track = (
        "https://podcast.example.org/feed.xml", "https://podcast.example.org/episode.mp3",
        "https://podcast.example.org/episodes/voice", "https://podcast.example.org/captions/voice.vtt",
    )
    vtt = "\ufeffWEBVTT\r\n\r\n00:00.125 --> 00:01.300\r\n<v Sam>Synthetic opening\r\n\r\n00:01.360 --> 00:02.680\r\n<v Jo>Synthetic response\r\n"
    guid = "approved-local-episode-007"
    source = DiscoverySource.objects.create(
        name="Publisher Series", source_kind="rss", site_domain="podcast.example.org", feed_url=feed,
        source_category="podcast_episodes", display_scope="public_full_authorized",
        feed_verified_at=timezone.now()-timedelta(hours=1),
    )
    row = _upsert_public_catalog_item(raw_url=canonical, source=source, title="Two voices",
        published_at=timezone.now(), content_kind="podcast_episode", audio_enclosure_url=media,
        article_access_state="metadata_only", initial_rights_basis="edge_discover_metadata_only")
    row.rights_state=CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL
    row.external_guid=guid
    row.save(update_fields=["rights_state","external_guid"])
    article = row.article
    article.access_state="public_full"
    article.content_json={"blocks":[],"content_version":article.content_version}
    article.save(update_fields=["access_state","content_json"])
    owned = LibraryItem.objects.create(user=actors["alpha"], article=article, import_status="ready")
    episode = current_episode(owned)
    assert episode is not None
    grant = publisher_intake.PublisherCaptionGrant(
        article_id=str(article.pk), source_id=str(source.pk), canonical_url=canonical, feed_url=feed,
        revision="licensed-synthetic-only", valid_until=timezone.now()+timedelta(hours=1), work=episode.work,
        tracks=(publisher_intake.ApprovedTrack(track,"en","text/vtt",sha256(vtt.encode()).hexdigest()),),
    )
    monkeypatch.setattr(publisher_intake,"APPROVED_CAPTION_GRANTS",(grant,))
    original_put = content_store.put_json
    controls = {"drop_first_write": True, "stored_writes": 0, "broken": None}

    def write(key, value):
        if key.startswith(publisher_intake.PREFIX):
            if controls["drop_first_write"]:
                controls["drop_first_write"] = False
                raise OSError("synthetic first storage write failed")
            controls["stored_writes"] += 1
        return original_put(key, value)

    monkeypatch.setattr(content_store, "put_json", write)
    state = tmp_path/"contained-caption.json"
    state.write_text(json.dumps({
        "tokens":tokens,"item":str(owned.pk),"article":str(article.pk),"edition":article.content_version,
        "canonical":canonical,"feed":feed,"media":media,"track":track,"vtt":vtt,"guid":guid,
    }))

    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*_):
            pass

        def handle_request(self):
            try:
                headers = {k:v for k,v in self.headers.items()
                           if k.lower() not in {"host","connection","content-length","content-type"}}
                if self.path == "/fixture-control/podcast-state":
                    doc = TranscriptDocument.objects.filter(article=article).first()
                    response = JsonResponse({
                        "rows": int(doc is not None),
                        "writes": controls["stored_writes"],
                        "sha256": sha256(content_store.get_text(doc.r2_transcript_key).encode()).hexdigest()
                        if doc else None,
                    })
                elif self.path == "/fixture-control/omit-publisher-track":
                    # Later RSS/ingestion no longer declares a track or current
                    # enclosure. Keep recording rights unchanged; this is not a takedown.
                    CatalogItem.objects.filter(pk=row.pk).update(
                        audio_enclosure_url="", external_guid="new-feed-guid",
                    )
                    monkeypatch.setattr(publisher_intake, "APPROVED_CAPTION_GRANTS", ())
                    article.refresh_from_db()
                    article.content_version += 1
                    article.save(update_fields=["content_version"])
                    response = JsonResponse({"edition": article.content_version})
                elif self.path == "/fixture-control/replace-podcast-feed":
                    replacement = "https://podcast.example.org/replacement.xml"
                    seeded, _ = seed_curated_sources([CuratedSource(
                        slug="publisher-podcast-fixture", name="Publisher Series", domain="podcast.example.org",
                        feed_url=replacement, kind="publisher", topics=("culture",), replaces_feed_urls=(feed,),
                    )])
                    source.refresh_from_db()
                    row.refresh_from_db()
                    response = JsonResponse({
                        "replaced": seeded[0][1].feed_url == replacement and seeded[0][1].pk != source.pk,
                        "old_is_withdrawn": source.is_withdrawn,
                        "item_rights": row.rights_state,
                    })
                elif self.path == "/fixture-control/withdraw-podcast":
                    CatalogItem.objects.filter(pk=row.pk).update(rights_state="withdrawn")
                    response = JsonResponse({"ok":True})
                elif self.path == "/fixture-control/verify-bad-commit":
                    doc = TranscriptDocument.objects.get(article=article)
                    key = doc.r2_transcript_key
                    valid = content_store.get_json(key)
                    # In-place corruption is a simulation, never a repair request.
                    original_put(key, {**valid, "sha256": "z" * 64})
                    try:
                        response = JsonResponse(publisher_intake.plan(article.pk))
                    finally:
                        original_put(key, valid)
                elif self.command == "POST":
                    body = self.rfile.read(int(self.headers.get("Content-Length","0")))
                    response = Client().generic("POST",self.path,data=body,content_type="application/json",headers=headers)
                else:
                    response = Client().generic("GET",self.path,headers=headers)
                self.send_response(response.status_code)
                for key,value in response.items():
                    if key.lower() not in {"content-length","connection"}:
                        self.send_header(key,value)
                self.send_header("Content-Length",str(len(response.content)))
                self.end_headers()
                self.wfile.write(response.content)
            finally:
                connections.close_all()

        do_POST = handle_request
        do_GET = handle_request

    server = ThreadingHTTPServer(("127.0.0.1",0),Handler)
    thread = Thread(target=server.serve_forever,daemon=True)
    thread.start()
    try:
        root = Path(__file__).resolve().parents[4]
        w = root/"infra/workers"
        done = subprocess.run([os.environ["TEST_NODE"],"--import",str(w/"__tests__/ts-loader.mjs"),
            str(root/"proof-lab/issue300/publisher-captions.mjs"),str(w),
            f"http://127.0.0.1:{server.server_port}",str(state)],
            capture_output=True,text=True,check=False,timeout=25)
        assert done.returncode == 0, done.stdout + done.stderr
        counts = json.loads(done.stdout)
        assert counts["feed"] == counts["track"] == counts["commit"] == 2
        assert counts["lost"] == counts["retry"] == 1
        assert counts["ack"] == 5
        assert counts["unexpected"] == 0
        assert TranscriptDocument.objects.filter(article=article,source_kind="rss_transcript").count() == 1
        assert not TranscriptDocument.objects.filter(article=article,source_kind="stt").exists()
        assert not ReadingHistoryEvent.objects.exists()
        forbidden.assert_not_called()
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=1)


@pytest.mark.django_db
def test_accepted_generated_caption_uses_owned_completed_receipt_without_current_episode(monkeypatch):
    from apps.audio.episode_transcript import transcript_presence
    from apps.audio.transcript_cache import (
        ConditionalReceipt,
        FishTranscript,
        Segment,
        Snapshot,
        State,
    )
    from apps.extraction.models import TranscriptDocument
    from apps.library.models import CanonicalArticle

    owner = UserProfile.objects.create(clerk_user_id="user_immutablealpha")
    outsider = UserProfile.objects.create(clerk_user_id="user_immutablebeta")
    article = CanonicalArticle.objects.create(
        source_type="podcast", title="Accepted speech", canonical_url="https://fixture.invalid/stored",
        url_hash="a" * 64, visibility_zone="private", owner_user=owner, access_state="authorized_full",
        source_domain="fixture.invalid", content_version=2,
    )
    saved = LibraryItem.objects.create(user=owner, article=article, import_status="ready")
    work = "c" * 64
    expected = ConditionalReceipt(owner.pk, work)
    doc = TranscriptDocument.objects.create(
        article=article, owner_user=owner, visibility_zone="private", source_kind="stt",
        audio_version_hash=work, audio_language="en", transcript_language="en", r2_transcript_key=expected.key,
    )
    reply = State(work=expected.work, generation="d" * 32, phase="ready", changed=1,
        result=FishTranscript(
            provider="vercel_ai_gateway", model="fish-audio/transcribe-2-pro",
            routed_via="cloudflare_ai_gateway", text="Already generated", language="en",
            segments=[Segment(text="Already generated", start_ms=123, end_ms=1123, speaker="Synthetic speaker")],
        ),
    )
    calls = []
    def read(self):
        calls.append(self.key)
        assert self.key == expected.key
        return Snapshot("only-storage", reply)
    def no_current(*_):
        raise AssertionError("completed transcripts do not check the current episode enclosure")
    monkeypatch.setattr(ConditionalReceipt, "read", read)
    monkeypatch.setattr("apps.audio.episode_transcript.current_episode", no_current)
    assert transcript_presence(outsider, saved).transcript is None
    assert calls == []
    first = transcript_presence(owner, saved)
    assert first.status == "ready" and not first.allowed
    assert [(s["start_ms"], s["end_ms"], s["speaker"]) for s in first.transcript["segments"]] == [
        (123, 1123, "Synthetic speaker"),
    ]
    article.content_version += 1
    article.save(update_fields=["content_version"])
    assert transcript_presence(owner, saved).transcript == first.transcript
    assert calls == [expected.key, expected.key]
    doc.refresh_from_db()
    assert doc.r2_transcript_key == expected.key
