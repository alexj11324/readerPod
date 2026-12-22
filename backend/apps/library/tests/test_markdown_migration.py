import io
import json
import urllib.request
import uuid

import httpx
import pytest
from django.core.management import call_command
from django.test import override_settings
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.ai_companion.service import (
    LLMGenerationResult,
    LLMRequestContext,
    create_thread,
    send_co_reader_message,
)
from apps.audio.models import AnnotationNote
from apps.audio.models import Highlight as AudioHighlight
from apps.audio.service import (
    DeterministicMockTTSProvider,
    TTSSynthesisBlock,
    TTSSynthesisResult,
    audio_store,
    request_audio_track,
    set_tts_provider,
)
from apps.core.ai_gateway import CloudflareAIGatewayClient
from apps.extraction.locators import build_content_blocks
from apps.extraction.markdown_content import (
    CONTENT_FORMAT_JSON_V1,
    CONTENT_FORMAT_MARKDOWN_V1,
    parse_markdown_to_canonical_document,
    sha256_text,
)
from apps.extraction.models import ImportJob, TranscriptDocument
from apps.library.api import router as library_router
from apps.library.management.commands.migrate_content_markdown import (
    OutboundNetworkBlockedError,
    OutboundNetworkGuard,
)
from apps.library.models import CanonicalArticle, ContentMigrationLedger, LibraryItem
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
    build_r2_content_key,
    content_store,
)
from apps.sync.models import ListeningProgress
from apps.sync.service import _purge_owner_application_storage, search_user_library
from apps.translation.models import TranslationArtifact, TranslationSegment
from apps.translation.service import (
    SegmentTranslationResult,
    build_r2_translation_key,
    request_article_translation,
)


@pytest.fixture(autouse=True)
def _clean_stores():
    content_store.clear_memory()
    audio_store.clear_memory()
    set_tts_provider(DeterministicMockTTSProvider())
    yield
    content_store.clear_memory()
    audio_store.clear_memory()
    set_tts_provider(DeterministicMockTTSProvider())


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(clerk_user_id="md_alice", email="md_alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="md_bob", email="md_bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def library_client(monkeypatch, users):
    token_map = {"tok-alice": users["alice"], "tok-bob": users["bob"]}

    def fake_auth(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_auth)
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace=f"lib_md_{uuid.uuid4().hex[:8]}")
    test_api.add_router("/library", library_router)
    return TestClient(test_api)


def _headers(token: str, **extra: str) -> dict[str, str]:
    h = {"Authorization": f"Bearer {token}"}
    h.update(extra)
    return h


@pytest.mark.django_db
def test_edge_markdown_import_content_negotiation_and_unknown_format_fallback(
    library_client, monkeypatch
):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "edge-md-secret-2026")
    md_body = (
        "![Lead cover photo](https://cdn.example.org/hero.jpg)\n\n"
        "# Calm Architecture\n\n"
        "Use **clarity** and [open specs](https://example.org/spec).\n\n"
        "| Engine | License |\n| --- | --- |\n| markdown-it | MIT |"
    )
    parsed = parse_markdown_to_canonical_document(md_body)
    sidecar = parsed["sidecar"]
    # Promote block 0 to cover and attach a historical locator alias
    sidecar["blocks"][0]["block_type"] = "cover"
    sidecar["blocks"][0]["caption"] = "Lead cover photo"
    sidecar["blocks"][0]["legacy_v1_locator_id"] = "blk_v1_0000_legacy01"
    sidecar["blocks"][2]["legacy_v1_locator_id"] = "blk_v1_0002_legacy02"
    sidecar["locator_aliases"]["blk_v1_0002_oldalias"] = "blk_v1_0002_legacy02"

    long_provider = "edge_defuddle_markdown_v1_with_fallback_pipeline_telemetry"
    assert len(long_provider) > 32

    resp = library_client.post(
        "/library/imports",
        json={
            "url": "https://example.org/calm-architecture",
            "saved_via": "manual",
            "preextracted_content": {
                "title": "Calm Architecture",
                "authors": ["Ada Lovelace"],
                "detected_language": "en",
                "access_state": "public_full",
                "extractor_provider": long_provider,
                "content_format": CONTENT_FORMAT_MARKDOWN_V1,
                "markdown_body": md_body,
                "content_sha256": sha256_text(md_body),
                "sidecar": sidecar,
            },
        },
        headers=_headers(
            "tok-alice",
            **{
                "Idempotency-Key": "idem-edge-md-0001",
                "X-Worker-Secret": "edge-md-secret-2026",
            },
        ),
    )
    assert resp.status_code == 201
    body = resp.json()
    item_id = body["library_item"]["id"]
    article_id = body["library_item"]["article"]["id"]
    job_id = body["import_job_id"]

    # ImportJob.provider_used bumped to 64 chars (no truncation at 32)
    job = ImportJob.objects.get(id=job_id)
    assert job.provider_used == long_provider

    article = CanonicalArticle.objects.get(id=article_id)
    assert article.content_format == CONTENT_FORMAT_MARKDOWN_V1
    assert article.r2_markdown_key == f"public-catalog/{article.id}/v1.md"
    assert article.r2_sidecar_key == f"public-catalog/{article.id}/v1.sidecar.json"
    assert article.content_sha256 == sha256_text(md_body)
    assert content_store.get_text(article.r2_markdown_key) == md_body
    stored_sidecar = content_store.get_json(article.r2_sidecar_key)
    assert stored_sidecar is not None
    assert all("plain_text" not in sb for sb in stored_sidecar["blocks"])

    # 1) New client requesting Markdown via header -> gets blocks[] + Markdown + sidecar
    md_resp = library_client.get(
        f"/library/items/{item_id}/content",
        headers=_headers("tok-alice", **{"X-ReaderPod-Content-Format": "markdown_v1"}),
    )
    assert md_resp.status_code == 200
    md_data = md_resp.json()
    assert md_data["schema_version"] == 1
    assert md_data["content_format"] == CONTENT_FORMAT_MARKDOWN_V1
    assert md_data["markdown_body"] == md_body
    assert md_data["content_sha256"] == sha256_text(md_body)
    assert md_data["sidecar"] is not None
    assert [b["block_type"] for b in md_data["blocks"]] == [
        "cover",
        "heading",
        "paragraph",
        "table",
    ]
    assert md_data["blocks"][0]["locator_id"] == "blk_v1_0000_legacy01"
    assert md_data["blocks"][2]["locator_id"] == "blk_v1_0002_legacy02"
    assert [sp["kind"] for sp in md_data["blocks"][2]["rich_spans"]] == ["bold", "link"]

    # 2) Explicit v1 json request -> blocks[] only, no markdown_body
    json_resp = library_client.get(
        f"/library/items/{item_id}/content?format=json",
        headers=_headers("tok-alice"),
    )
    assert json_resp.status_code == 200
    json_data = json_resp.json()
    assert json_data["schema_version"] == 1
    assert json_data["content_format"] == CONTENT_FORMAT_JSON_V1
    assert json_data["markdown_body"] is None
    assert json_data["sidecar"] is None
    assert len(json_data["blocks"]) == 4

    # 3) Unknown future format -> NEVER errors; falls back safely to v1 blocks[]
    unknown_resp = library_client.get(
        f"/library/items/{item_id}/content?format=markdown_v99",
        headers=_headers("tok-alice"),
    )
    assert unknown_resp.status_code == 200
    unknown_data = unknown_resp.json()
    assert unknown_data["schema_version"] == 1
    assert unknown_data["content_format"] == CONTENT_FORMAT_JSON_V1
    assert unknown_data["markdown_body"] is None
    assert len(unknown_data["blocks"]) == 4

    # 4) Instant rollback via CONTENT_READ_PREFER_MARKDOWN=False -> reads json_v1
    with override_settings(CONTENT_READ_PREFER_MARKDOWN=False):
        rb_resp = library_client.get(
            f"/library/items/{item_id}/content",
            headers=_headers("tok-alice"),
        )
        assert rb_resp.status_code == 200
        rb_data = rb_resp.json()
        assert rb_data["content_format"] == CONTENT_FORMAT_JSON_V1
        assert rb_data["markdown_body"] is None
        assert len(rb_data["blocks"]) == 4


@pytest.mark.django_db
def test_translated_tts_r2_fix_and_folio_grounding_on_markdown_article(users):
    alice = users["alice"]
    md_body = (
        "![Hero cover](https://cdn.example.org/cover.jpg)\n\n"
        "Memory bandwidth dominates LLM inference latency.\n\n"
        "Quantization cuts weight bytes transferred per token."
    )
    parsed = parse_markdown_to_canonical_document(md_body)
    sidecar = parsed["sidecar"]
    sidecar["blocks"][0]["block_type"] = "cover"
    sidecar["blocks"][1]["legacy_v1_locator_id"] = "blk_v1_0001_aaaaaaaa"
    sidecar["locator_aliases"]["blk_v1_0001_deadbeef"] = "blk_v1_0001_aaaaaaaa"

    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://systems.example.org/bandwidth",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="systems.example.org",
        title="Memory Bandwidth in Inference",
        authors=["Grace Hopper"],
        detected_language="en",
        content_version=1,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        word_count=20,
    )
    article_content_repo.write_article_content(
        article,
        markdown_body=md_body,
        sidecar=sidecar,
        detected_language="en",
        save_article=True,
    )
    item = LibraryItem.objects.create(user=alice, article=article)

    # 1) Translate article to zh-Hans via canonical TranslationService -> stores Markdown + sidecar
    class StubTranslationClient:
        def translate_card(self, **kwargs):
            raise NotImplementedError

        def translate_blocks(self, *, blocks, source_lang, target_lang, glossary, segment_index):
            return SegmentTranslationResult(
                translations_by_locator={
                    b["locator_id"]: f"中文翻译：{b['plain_text']}" for b in blocks
                },
                provider_model="stub/gemini",
            )

    tr_resp, cache_hit = request_article_translation(
        user=alice,
        article_id=article.id,
        target_lang="zh-Hans",
        idempotency_key="idem-tr-md-0001",
        client=StubTranslationClient(),
    )
    assert cache_hit is False
    assert tr_resp["content_format"] == CONTENT_FORMAT_MARKDOWN_V1
    assert tr_resp["translated_markdown"] is not None
    assert "中文翻译：Memory bandwidth" in tr_resp["translated_markdown"]

    tr_artifact = TranslationArtifact.objects.get(article=article, target_lang="zh-Hans")
    assert tr_artifact.content_format == CONTENT_FORMAT_MARKDOWN_V1
    assert tr_artifact.r2_markdown_key == f"public-translations/{article.id}/v1/zh-Hans/v1.md"
    assert content_store.get_text(tr_artifact.r2_markdown_key) is not None

    # 2) Translated TTS MUST speak the actual zh-Hans translation (fixing broken R2 key mismatch!)
    #    AND MUST exclude non-spoken cover block!
    captured_tts_blocks: list[TTSSynthesisBlock] = []

    class CaptureTTSProvider(DeterministicMockTTSProvider):
        def synthesize_segment(
            self,
            *,
            blocks: list[TTSSynthesisBlock],
            language: str,
            voice_id: str,
            audio_format: str = "aac",
        ) -> TTSSynthesisResult:
            captured_tts_blocks.extend(blocks)
            return super().synthesize_segment(
                blocks=blocks, language=language, voice_id=voice_id, audio_format=audio_format
            )

    set_tts_provider(CaptureTTSProvider())
    track, is_hit = request_audio_track(
        user=alice,
        library_item_id=item.id,
        audio_mode="translated",
        language="zh-Hans",
        voice_id="voice_zh_01",
        idempotency_key="idem-tts-tr-0001",
    )
    assert is_hit is False
    assert track.status == "ready"
    assert len(captured_tts_blocks) == 2  # Cover excluded; only 2 spoken paragraphs
    assert all(b.text.startswith("中文翻译：") for b in captured_tts_blocks)
    assert captured_tts_blocks[0].locator_id == "blk_v1_0001_aaaaaaaa"

    # 3) Folio citation grounding resolves historical alias on Markdown-backed article
    thread = create_thread(
        user=alice,
        library_item_id=item.id,
        allow_external_context=False,
        idempotency_key="idem-folio-md-0001",
    )

    class AliasCitingLLM:
        def generate(self, ctx: LLMRequestContext) -> LLMGenerationResult:
            return LLMGenerationResult(
                answer_sections=[
                    {
                        "evidence_kind": "in_article",
                        "body_markdown": "Memory bandwidth dominates inference latency [1].",
                        "citation_indices": [1],
                        "external_ref_indices": [],
                    }
                ],
                citations=[
                    {
                        "citation_index": 1,
                        "locator_id": "blk_v1_0001_deadbeef",
                        "quoted_snippet": "Memory bandwidth dominates LLM inference latency.",
                    }
                ],
                external_sources=[],
            )

    _, assistant_msg = send_co_reader_message(
        user=alice,
        thread_id=thread.id,
        action_kind="custom_question",
        prompt="What dominates inference latency?",
        response_language="en",
        selected_locator_ids=["blk_v1_0001_deadbeef"],
        selected_quote="Memory bandwidth",
        allow_external_context=False,
        idempotency_key="idem-folio-msg-0001",
        provider=AliasCitingLLM(),
    )
    assert assistant_msg.verification_status == "all_verified"
    assert assistant_msg.stripped_citation_count == 0
    assert len(assistant_msg.citations) == 1
    assert assistant_msg.citations[0]["locator_id"] == "blk_v1_0001_aaaaaaaa"
    assert assistant_msg.citations[0]["verified"] is True

    # 4) Sync search finds prose inside Markdown-backed article
    search_res = search_user_library(user=alice, q="Quantization", scope="articles")
    assert search_res["total"] == 1
    assert search_res["hits"][0]["article_id"] == article.id


@pytest.mark.django_db(transaction=True)
def test_zone_c_privacy_isolation_and_gdpr_erasure_purges_markdown_in_local_r2_dir(
    users, tmp_path, monkeypatch
):
    monkeypatch.setenv("LOCAL_R2_DIR", str(tmp_path))
    alice = users["alice"]
    bob = users["bob"]

    # Zone A public Markdown article (must survive Alice's erasure)
    pub_article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://public.example.org/survives",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="public.example.org",
        title="Public Markdown Article",
        detected_language="en",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        pub_article,
        markdown_body="# Public\n\nShared knowledge survives erasure.",
        save_article=True,
    )
    LibraryItem.objects.create(user=alice, article=pub_article)

    # Zone C private Markdown article + private transcript + private translation
    priv_article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://private.example.org/secret",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        source_domain="private.example.org",
        title="Alice Secret Article",
        detected_language="en",
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
    )
    article_content_repo.write_article_content(
        priv_article,
        markdown_body="# Secret\n\nStrictly private Zone C markdown prose.",
        save_article=True,
    )
    LibraryItem.objects.create(user=alice, article=priv_article)

    assert priv_article.r2_markdown_key.startswith(f"private/{alice.id}/")
    assert priv_article.r2_sidecar_key.startswith(f"private/{alice.id}/")
    assert (tmp_path / priv_article.r2_markdown_key).exists()
    assert (tmp_path / priv_article.r2_sidecar_key).exists()

    # Cross-tenant isolation: Bob MUST be blocked from reading Alice's Zone C Markdown article
    with pytest.raises(TenantIsolationError):
        article_content_repo.read_article_content(priv_article, requesting_user_id=bob.id)

    # Verify orphan private article deletion cleans up .md, .sidecar.json, .json, transcript & private translation
    orphan_article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://private.example.org/orphan-delete",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        source_domain="private.example.org",
        title="Orphan Private Article",
        detected_language="en",
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
    )
    article_content_repo.write_article_content(
        orphan_article,
        markdown_body="# Orphan\n\nTemporary private prose.",
        save_article=True,
    )
    trn_key = f"private/{alice.id}/{orphan_article.id}/transcript_v1.json"
    content_store.put_json(trn_key, {"segments": []})
    TranscriptDocument.objects.create(
        article=orphan_article,
        source_kind=TranscriptDocument.SourceKind.STT,
        r2_transcript_key=trn_key,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
    )
    orphan_tr = TranslationArtifact.objects.create(
        article=orphan_article,
        content_version=1,
        source_lang="en",
        target_lang="zh-Hans",
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        prompt_version="v1",
        status=TranslationArtifact.Status.COMPLETED,
        r2_translation_key=build_r2_translation_key(
            article_id=orphan_article.id,
            content_version=1,
            target_lang="zh-Hans",
            visibility_zone="private",
            owner_user_id=alice.id,
        ),
    )
    article_content_repo.write_translation_content(
        orphan_tr,
        translated_blocks=[
            {
                "locator_id": "blk_v1_0000_1111aaaa",
                "segment_index": 0,
                "status": "completed",
                "is_passthrough": False,
                "translated_text": "临时私密段落",
                "translated_rich_spans": [],
            }
        ],
        save_artifact=True,
    )
    deleted_count = article_content_repo.delete_article_objects(orphan_article)
    assert deleted_count >= 6
    assert content_store.get_text(orphan_article.r2_markdown_key) is None
    assert content_store.get_json(orphan_article.r2_sidecar_key) is None
    assert content_store.get_json(orphan_article.r2_content_key) is None
    assert content_store.get_json(trn_key) is None
    assert content_store.get_text(orphan_tr.r2_markdown_key) is None
    assert content_store.get_json(orphan_tr.r2_sidecar_key) is None
    orphan_article.delete()

    # Seed Zone C and Zone A ContentMigrationLedger rows to verify GDPR erasure purges Zone C rows
    ContentMigrationLedger.objects.create(
        run_id="gdpr-audit-001",
        entity_kind=ContentMigrationLedger.EntityKind.ARTICLE,
        entity_id=priv_article.id,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user_id=alice.id,
        source_r2_key=priv_article.r2_content_key or "",
        target_md_key=priv_article.r2_markdown_key,
        target_sidecar_key=priv_article.r2_sidecar_key,
        status=ContentMigrationLedger.Status.VERIFIED,
        locator_parity_ok=True,
    )
    pub_ledger = ContentMigrationLedger.objects.create(
        run_id="gdpr-audit-001",
        entity_kind=ContentMigrationLedger.EntityKind.ARTICLE,
        entity_id=pub_article.id,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        owner_user_id=None,
        source_r2_key=pub_article.r2_content_key or "",
        target_md_key=pub_article.r2_markdown_key,
        target_sidecar_key=pub_article.r2_sidecar_key,
        status=ContentMigrationLedger.Status.VERIFIED,
        locator_parity_ok=True,
    )

    # Seed real PG translation artifacts, segments, and disk-backed R2 forms (.json, .md, .sidecar.json)
    # for Alice (private), Bob (private), and Public Zone A.
    bob_priv_article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://private.example.org/bob-owner-fixture",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=bob,
        source_domain="private.example.org",
        title="Bob Private Fixture",
        detected_language="en",
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
    )
    owner_specs = [
        (alice, priv_article, CanonicalArticle.VisibilityZone.PRIVATE, "爱丽丝私有译文"),
        (bob, bob_priv_article, CanonicalArticle.VisibilityZone.PRIVATE, "鲍勃私有译文"),
        (None, pub_article, CanonicalArticle.VisibilityZone.PUBLIC, "公共目录共享译文"),
    ]
    artifact_ids: list[uuid.UUID] = []
    keys_by_slot: list[list[str]] = []
    for owner, article, zone, translated_text in owner_specs:
        raw_key = build_r2_translation_key(
            article_id=article.id,
            content_version=1,
            target_lang="zh-Hans",
            visibility_zone=zone,
            owner_user_id=owner.id if owner else None,
        )
        artifact = TranslationArtifact.objects.create(
            article=article,
            content_version=1,
            source_lang="en",
            target_lang="zh-Hans",
            visibility_zone=zone,
            owner_user=owner,
            prompt_version="v1",
            status=TranslationArtifact.Status.COMPLETED,
            r2_translation_key=raw_key,
        )
        blocks = [
            {
                "locator_id": "blk_v1_0000_1111aaaa",
                "segment_index": 0,
                "status": "completed",
                "is_passthrough": False,
                "translated_text": translated_text,
                "translated_rich_spans": [],
            }
        ]
        TranslationSegment.objects.create(
            artifact=artifact,
            segment_index=0,
            locator_ids=["blk_v1_0000_1111aaaa"],
            translated_blocks=blocks,
            status=TranslationSegment.Status.COMPLETED,
        )
        article_content_repo.write_translation_content(artifact, translated_blocks=blocks, save_artifact=True)
        keys = [raw_key, artifact.r2_markdown_key, artifact.r2_sidecar_key]
        if owner is not None:
            assert all(key.startswith(f"private/{owner.id}/") and (tmp_path / key).is_file() for key in keys)
        else:
            assert all(key.startswith("public-translations/") and (tmp_path / key).is_file() for key in keys)
        artifact_ids.append(artifact.id)
        keys_by_slot.append(keys)

    # An unattributable historical shared cache entry must NOT be deleted or attributed by per-owner purge.
    historical_key = "cache/translations/v2/zh-Hans/fixture-not-owned.json"
    content_store.put_json(historical_key, {"fixture": True})

    # Owner storage purge MUST remove ONLY Alice's .json/.md/.sidecar.json, PG translations/segments,
    # and Zone C ledger rows while keeping Bob, Zone A public catalog/translations, and historical cache intact.
    alice_id = alice.id
    report = _purge_owner_application_storage(user=alice)
    assert report.r2_verified_empty is True
    assert report.pg_rows_deleted.get("content_migration_ledger") == 1
    assert report.pg_rows_deleted.get("private_translations") == 1
    assert report.pg_rows_deleted.get("private_translation_segments") == 1
    assert ContentMigrationLedger.objects.filter(owner_user_id=alice_id).count() == 0
    assert ContentMigrationLedger.objects.filter(id=pub_ledger.id).exists()
    assert content_store.list_prefix(f"private/{alice_id}/") == []
    assert not (tmp_path / priv_article.r2_markdown_key).exists()
    assert not (tmp_path / priv_article.r2_sidecar_key).exists()
    # Alice's translation PG rows + disk files are completely purged
    assert not TranslationArtifact.objects.filter(id=artifact_ids[0]).exists()
    assert not TranslationSegment.objects.filter(artifact_id=artifact_ids[0]).exists()
    assert all(not (tmp_path / key).exists() for key in keys_by_slot[0])
    # Bob's private translation PG rows + disk files remain 100% untouched
    assert TranslationArtifact.objects.filter(id=artifact_ids[1], owner_user=bob).exists()
    assert TranslationSegment.objects.filter(artifact_id=artifact_ids[1]).exists()
    assert all((tmp_path / key).is_file() for key in keys_by_slot[1])
    # Public Zone A Markdown, sidecar, public translation, and unattributable historical cache remain intact!
    assert (tmp_path / pub_article.r2_markdown_key).exists()
    assert (tmp_path / pub_article.r2_sidecar_key).exists()
    assert TranslationArtifact.objects.filter(id=artifact_ids[2], owner_user__isnull=True).exists()
    assert TranslationSegment.objects.filter(artifact_id=artifact_ids[2]).exists()
    assert all((tmp_path / key).is_file() for key in keys_by_slot[2])
    assert content_store.get_json(historical_key) == {"fixture": True}


@pytest.mark.django_db
def test_edge_markdown_import_infers_detected_language_before_writing_v1_json(
    library_client, monkeypatch
):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "edge-md-lang-secret")
    zh_md = "# 深入理解并发架构\n\n这是一段用于验证中文语言自动检测的长篇文章段落内容，确保写入的回退文件与数据库完全一致。"
    resp = library_client.post(
        "/library/imports",
        json={
            "url": "https://example.org/zh-markdown-inferred-lang",
            "saved_via": "manual",
            "preextracted_content": {
                "title": "深入理解并发架构",
                "authors": ["作者甲"],
                "detected_language": None,
                "access_state": "public_full",
                "content_format": CONTENT_FORMAT_MARKDOWN_V1,
                "markdown_body": zh_md,
                "content_sha256": sha256_text(zh_md),
            },
        },
        headers=_headers(
            "tok-alice",
            **{
                "Idempotency-Key": "idem-edge-md-zh-lang-01",
                "X-Worker-Secret": "edge-md-lang-secret",
            },
        ),
    )
    assert resp.status_code == 201
    article_id = resp.json()["library_item"]["article"]["id"]
    article = CanonicalArticle.objects.get(id=article_id)
    assert article.detected_language == "zh-Hans"
    assert article.content_json["detected_language"] == "zh-Hans"
    r2_v1 = content_store.get_json(article.r2_content_key)
    assert r2_v1 is not None
    assert r2_v1["detected_language"] == "zh-Hans"


@pytest.mark.django_db
@pytest.mark.parametrize("article_hashed", [False, True])
@pytest.mark.parametrize("translation_hashed", [False, True])
def test_migrate_content_markdown_full_drill_and_outbound_http_guard(
    users, monkeypatch, article_hashed, translation_hashed,
):
    alice = users["alice"]

    # 1) Zone A v1 article stored in R2 JSON
    art_pub = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/legacy-pub",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Legacy Public Article",
        detected_language="en",
        content_version=1,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    pub_blocks = [
        b.to_dict()
        for b in build_content_blocks(
            [
                {"block_type": "heading", "level": 1, "plain_text": "Legacy Heading"},
                {"block_type": "paragraph", "plain_text": "Legacy prose with $100 and *stars*."},
                {"block_type": "code", "plain_text": "print('hi')"},
                {"block_type": "divider", "plain_text": "---"},
            ]
        )
    ]
    pub_r2_key = build_r2_content_key(
        article_id=art_pub.id, content_version=1, visibility_zone="public"
    )
    pub_json_hash = content_store.put_json(
        pub_r2_key,
        {"schema_version": 1, "content_version": 1, "detected_language": "en", "blocks": pub_blocks},
    )
    art_pub.r2_content_key = pub_r2_key
    art_pub.content_sha256 = pub_json_hash if article_hashed else ""
    art_pub.save(update_fields=["r2_content_key", "content_sha256"])

    # 2) Zone A PG-only content_json article (simulates ingest_discover_articles.py missing position)
    art_pg = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/legacy-pg-only",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Legacy PG Only Article",
        detected_language="en",
        content_version=1,
        content_json={
            "schema_version": 1,
            "blocks": [
                {
                    "locator_id": "blk_v1_0000_abcd1234",
                    "block_type": "paragraph",
                    "plain_text": "PG only paragraph without position field.",
                }
            ],
        },
    )

    # 3) Zone C private v1 article
    art_priv = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://private.example.org/legacy-priv",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        source_domain="private.example.org",
        title="Legacy Private Article",
        detected_language="en",
        content_version=1,
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
    )
    priv_blocks = [
        b.to_dict()
        for b in build_content_blocks(
            [{"block_type": "paragraph", "plain_text": "Private subscriber text."}]
        )
    ]
    priv_r2_key = build_r2_content_key(
        article_id=art_priv.id,
        content_version=1,
        visibility_zone="private",
        owner_user_id=alice.id,
    )
    content_store.put_json(priv_r2_key, {"schema_version": 1, "blocks": priv_blocks})
    art_priv.r2_content_key = priv_r2_key
    art_priv.save(update_fields=["r2_content_key"])

    # 4) Metadata-only article (no R2 key, no content_json) -> skipped_metadata_only
    art_meta_only = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/rss-meta-only",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="RSS Metadata Only",
        detected_language="en",
    )

    # 5) Legacy v1 TranslationArtifact for art_pub
    tr_key = build_r2_translation_key(
        article_id=art_pub.id,
        content_version=1,
        target_lang="zh-Hans",
        prompt_version="v1",
        visibility_zone="public",
    )
    tr_blocks = [
        {
            "locator_id": pub_blocks[0]["locator_id"],
            "segment_index": 0,
            "status": "completed",
            "is_passthrough": False,
            "translated_text": "旧版标题",
            "translated_rich_spans": [],
        },
        {
            "locator_id": pub_blocks[1]["locator_id"],
            "segment_index": 0,
            "status": "completed",
            "is_passthrough": False,
            "translated_text": "旧版正文包含 $100。",
            "translated_rich_spans": [],
        },
    ]
    tr_json_hash = content_store.put_json(
        tr_key,
        {
            "schema_version": 1,
            "article_id": str(art_pub.id),
            "content_version": 1,
            "source_lang": "en",
            "target_lang": "zh-Hans",
            "prompt_version": "v1",
            "blocks": tr_blocks,
        },
    )
    tr_artifact = TranslationArtifact.objects.create(
        article=art_pub,
        content_version=1,
        source_lang="en",
        target_lang="zh-Hans",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        prompt_version="v1",
        status=TranslationArtifact.Status.COMPLETED,
        total_segments=1,
        completed_segments=1,
        r2_translation_key=tr_key,
        translation_sha256=tr_json_hash if translation_hashed else "",
    )
    original_hashes = (art_pub.content_sha256, tr_artifact.translation_sha256)
    TranslationSegment.objects.create(
        artifact=tr_artifact,
        segment_index=0,
        locator_ids=[pub_blocks[0]["locator_id"], pub_blocks[1]["locator_id"]],
        status=TranslationSegment.Status.COMPLETED,
        translated_blocks=tr_blocks,
    )

    # Proof of runtime outbound-HTTP & AI-provider block guard
    with OutboundNetworkGuard():
        with pytest.raises(OutboundNetworkBlockedError):
            httpx.get("https://example.org/forbidden")
        with pytest.raises(OutboundNetworkBlockedError):
            urllib.request.urlopen("https://example.org/forbidden")
        with pytest.raises(OutboundNetworkBlockedError):
            CloudflareAIGatewayClient().chat_completions(messages=[{"role": "user", "content": "hi"}])

    # Step 1: --inventory-only (zero writes)
    out = io.StringIO()
    call_command("migrate_content_markdown", "--inventory-only", stdout=out)
    inv = json.loads(out.getvalue())
    assert inv["mode"] == "inventory_only"
    assert inv["articles_total"] == 4
    assert inv["translations_total"] == 1
    assert inv["articles_with_markdown"] == 0

    # Step 2: --dry-run (zero writes to PG or R2)
    out = io.StringIO()
    call_command("migrate_content_markdown", "--dry-run", stdout=out)
    dry = json.loads(out.getvalue())
    assert dry["mode"] == "dry_run"
    assert dry["articles_migrated"] == 3
    assert dry["articles_skipped_metadata_only"] == 1
    assert dry["articles_failed"] == 0
    assert dry["translations_migrated"] == 1
    assert ContentMigrationLedger.objects.count() == 0
    art_pub.refresh_from_db()
    assert art_pub.content_format == CONTENT_FORMAT_JSON_V1

    # Step 3: Canary --apply --article-id (ONLY art_pub + its translation migrated)
    out = io.StringIO()
    call_command(
        "migrate_content_markdown",
        "--apply",
        "--allow-local-r2",
        "--run-id",
        "canary-001",
        "--article-id",
        str(art_pub.id),
        stdout=out,
    )
    canary = json.loads(out.getvalue())
    assert canary["articles_migrated"] == 1
    assert canary["translations_migrated"] == 1
    art_pub.refresh_from_db()
    tr_artifact.refresh_from_db()
    art_priv.refresh_from_db()
    assert art_pub.content_format == CONTENT_FORMAT_MARKDOWN_V1
    assert tr_artifact.content_format == CONTENT_FORMAT_MARKDOWN_V1
    for key, digest, old in [
        (art_pub.r2_markdown_key, art_pub.content_sha256, original_hashes[0]),
        (tr_artifact.r2_markdown_key, tr_artifact.translation_sha256, original_hashes[1]),
    ]:
        body = content_store.get_text(key)
        assert body and digest == sha256_text(body) and digest != old
    assert art_priv.content_format == CONTENT_FORMAT_JSON_V1  # Untouched by canary

    # Step 4: Full --apply (idempotently skips canary, migrates remaining)
    out = io.StringIO()
    call_command(
        "migrate_content_markdown",
        "--apply",
        "--allow-local-r2",
        "--run-id",
        "full-001",
        "--batch-size",
        "2",
        stdout=out,
    )
    applied = json.loads(out.getvalue())
    assert applied["articles_already_verified"] == 1
    assert applied["articles_migrated"] == 2
    assert applied["articles_skipped_metadata_only"] == 1
    assert applied["articles_failed"] == 0
    assert applied["translations_already_verified"] == 1

    # Verify Zone C key isolation, PG-only migration, and zero duplicate plain_text in sidecars
    art_pg.refresh_from_db()
    assert art_pg.content_format == CONTENT_FORMAT_MARKDOWN_V1
    assert art_pg.r2_markdown_key == f"public-catalog/{art_pg.id}/v1.md"
    pg_read = article_content_repo.read_article_content(art_pg)
    assert pg_read is not None
    assert pg_read["blocks"][0]["locator_id"] == "blk_v1_0000_abcd1234"

    art_priv.refresh_from_db()
    assert art_priv.content_format == CONTENT_FORMAT_MARKDOWN_V1
    assert art_priv.r2_markdown_key == f"private/{alice.id}/{art_priv.id}/v1.md"
    priv_sc = content_store.get_json(art_priv.r2_sidecar_key)
    assert priv_sc is not None
    assert all("plain_text" not in sb for sb in priv_sc["blocks"])

    # Verify untouched metadata-only ledger entry
    meta_ledger = ContentMigrationLedger.objects.get(
        run_id="full-001", entity_id=art_meta_only.id
    )
    assert meta_ledger.status == ContentMigrationLedger.Status.SKIPPED_METADATA_ONLY

    # Step 5: --verify confirms 100% parity & SHA-256 across all migrated items
    out = io.StringIO()
    call_command("migrate_content_markdown", "--verify", stdout=out)
    ver = json.loads(out.getvalue())
    assert ver["verified"] == 4  # 3 articles + 1 translation
    assert ver["failed"] == 0

    # Step 6: Idempotent re-run performs zero rewrites
    out = io.StringIO()
    call_command(
        "migrate_content_markdown", "--apply", "--allow-local-r2", "--run-id", "full-002", stdout=out
    )
    rerun = json.loads(out.getvalue())
    assert rerun["articles_migrated"] == 0
    assert rerun["articles_already_verified"] == 3
    assert rerun["translations_migrated"] == 0
    assert rerun["translations_already_verified"] == 1

    # Step 7: Instant rollback via CONTENT_READ_PREFER_MARKDOWN=False without DB changes
    with override_settings(CONTENT_READ_PREFER_MARKDOWN=False):
        v1_read = article_content_repo.read_article_content(art_pub)
        assert v1_read is not None
        assert v1_read["content_format"] == CONTENT_FORMAT_JSON_V1
        assert v1_read["source"] == "r2_json"
        assert [b["locator_id"] for b in v1_read["blocks"]] == [b["locator_id"] for b in pub_blocks]

    # Step 8: --rollback --run-id atomically restores content_format="json_v1" without deleting assets
    out = io.StringIO()
    call_command("migrate_content_markdown", "--rollback", "--run-id", "canary-001", stdout=out)
    rb = json.loads(out.getvalue())
    assert rb["rolled_back_articles"] == 1
    assert rb["rolled_back_translations"] == 1
    assert rb["assets_deleted"] == 0
    art_pub.refresh_from_db()
    tr_artifact.refresh_from_db()
    assert art_pub.content_format == CONTENT_FORMAT_JSON_V1
    assert tr_artifact.content_format == CONTENT_FORMAT_JSON_V1
    assert (art_pub.content_sha256, tr_artifact.translation_sha256) == original_hashes
    # Rollback assets (.json AND .md/.sidecar.json) remain untouched
    assert content_store.get_json(pub_r2_key) is not None
    assert content_store.get_text(art_pub.r2_markdown_key) is not None

    # Step 9: Fail-closed parity mismatch leaves read pointer on json_v1 and logs loss_report_json
    from apps.library.management.commands import migrate_content_markdown as cmd_mod

    monkeypatch.setattr(
        cmd_mod,
        "verify_round_trip_parity",
        lambda src, conv: {
            "ok": False,
            "locator_count_before": len(src),
            "locator_count_after": 0,
            "content_sha256": "",
            "mismatches": [{"kind": "simulated_locator_drift"}],
        },
    )
    out = io.StringIO()
    call_command(
        "migrate_content_markdown",
        "--apply",
        "--allow-local-r2",
        "--run-id",
        "fail-closed-001",
        "--article-id",
        str(art_pub.id),
        stdout=out,
    )
    fc = json.loads(out.getvalue())
    assert fc["articles_failed"] == 1
    art_pub.refresh_from_db()
    assert art_pub.content_format == CONTENT_FORMAT_JSON_V1  # Never flipped on parity failure!
    failed_row = ContentMigrationLedger.objects.get(
        run_id="fail-closed-001", entity_id=art_pub.id
    )
    assert failed_row.status == ContentMigrationLedger.Status.FAILED
    assert failed_row.locator_parity_ok is False
    assert failed_row.loss_report_json["mismatches"][0]["kind"] == "simulated_locator_drift"


@pytest.mark.django_db
@pytest.mark.parametrize("source", ["missing", "metadata", "database"])
def test_missing_article_object_is_reported_only_without_a_database_backup(source):
    article_id = uuid.uuid4()
    key = build_r2_content_key(article_id=article_id, content_version=1, visibility_zone="public")
    blocks = build_content_blocks([{"block_type": "paragraph", "plain_text": "Preserved prose."}])
    article = CanonicalArticle.objects.create(
        id=article_id, canonical_url="https://example.org/legacy", url_hash=uuid.uuid4().hex,
        title="Legacy essay", source_domain="example.org",
        r2_content_key=None if source == "metadata" else key,
        content_json={"blocks": [b.to_dict() for b in blocks]} if source == "database" else None,
    )
    assert content_store.get_json(key) is None
    for mode in ("--inventory-only", "--dry-run", "--apply"):
        out = io.StringIO()
        call_command("migrate_content_markdown", mode, "--allow-local-r2", stdout=out)
        exceptions = json.loads(out.getvalue())["exceptions"]
        if source == "missing":
            assert [(e["entity_id"], e["source_r2_key"], e["reason"]) for e in exceptions] == [
                (str(article_id), key, "missing_v1_article_source")
            ]
        else:
            assert exceptions == []
        if mode != "--apply":
            assert not ContentMigrationLedger.objects.exists()

    article.refresh_from_db()
    ledger = ContentMigrationLedger.objects.get(entity_id=article_id)
    if source == "database":
        assert ledger.status == ContentMigrationLedger.Status.VERIFIED
        assert article.content_format == CONTENT_FORMAT_MARKDOWN_V1
        restored = article_content_repo.read_article_content(article)
        assert restored and restored["blocks"][0]["plain_text"] == "Preserved prose."
    else:
        assert article.content_format == CONTENT_FORMAT_JSON_V1
        assert ledger.status == ContentMigrationLedger.Status.SKIPPED_METADATA_ONLY
        assert ledger.locator_parity_ok is (source == "metadata")
        assert ledger.error_code == ("missing_v1_article_source" if source == "missing" else "")
        assert ledger.loss_report_json.get("reason", "") == ledger.error_code
        assert ledger.source_r2_key == (key if source == "missing" else "")


@pytest.mark.django_db
def test_orphaned_translation_artifact_emits_explicit_exception_and_ledger_audit_row(users):
    """Issue #34 permanent guard: missing-R2 legacy TranslationArtifact must never silently skip."""
    alice = users["alice"]
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://paulgraham.example.org/read.html",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="paulgraham.example.org",
        title="The Need to Read",
        detected_language="en",
        content_version=1,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        article,
        markdown_body="# The Need to Read\n\nReading sharpens thinking.",
        save_article=True,
    )
    # Create an orphaned legacy translation pointing to an R2 key that returns 404 (0 segments)
    orphan_r2_key = build_r2_translation_key(
        article_id=article.id,
        content_version=1,
        target_lang="zh-Hans",
        prompt_version="v1",
        visibility_zone="public",
    )
    orphan_tr = TranslationArtifact.objects.create(
        article=article,
        content_version=1,
        source_lang="en",
        target_lang="zh-Hans",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        prompt_version="v1",
        status=TranslationArtifact.Status.COMPLETED,
        r2_translation_key=orphan_r2_key,
    )

    # Also seed dependent Highlight, AnnotationNote, and ListeningProgress to verify inventory coverage
    item = LibraryItem.objects.create(
        user=alice,
        article=article,
        progress_locator_id="blk_v1_0000_00000001",
    )
    hl = AudioHighlight.objects.create(
        user=alice,
        library_item=item,
        article=article,
        start_locator_id="blk_v1_0000_00000001",
        end_locator_id="blk_v1_0000_00000001",
        start_offset=0,
        end_offset=16,
        quoted_text="The Need to Read",
    )
    AnnotationNote.objects.create(
        highlight=hl,
        user=alice,
        library_item=item,
        body="Important essay anchor",
    )
    ListeningProgress.objects.create(
        user=alice,
        library_item=item,
        locator_id="blk_v1_0000_00000001",
        audio_position_ms=12_500,
    )

    # 1) --inventory-only surfaces dependent locators AND explicit orphaned translation exception
    out = io.StringIO()
    call_command("migrate_content_markdown", "--inventory-only", stdout=out)
    inv = json.loads(out.getvalue())
    assert inv["dependent_locators"]["audio_highlights"] == 1
    assert inv["dependent_locators"]["audio_annotation_notes"] == 1
    assert inv["dependent_locators"]["listening_progress"] == 1
    assert len(inv["exceptions"]) == 1
    assert inv["exceptions"][0]["entity_kind"] == "translation"
    assert inv["exceptions"][0]["entity_id"] == str(orphan_tr.id)
    assert inv["exceptions"][0]["reason"] == "missing_v1_translation_source"
    assert inv["exceptions"][0]["source_r2_key"] == orphan_r2_key

    # 2) --dry-run reports exception with zero DB writes and zero outbound re-translation
    out = io.StringIO()
    call_command("migrate_content_markdown", "--dry-run", stdout=out)
    dry = json.loads(out.getvalue())
    assert dry["translations_skipped_metadata_only"] == 1
    assert len(dry["exceptions"]) == 1
    assert dry["exceptions"][0]["reason"] == "missing_v1_translation_source"
    assert ContentMigrationLedger.objects.count() == 0

    # 3) --apply writes explicit ContentMigrationLedger audit row and leaves content_format on json_v1
    out = io.StringIO()
    call_command(
        "migrate_content_markdown",
        "--apply",
        "--allow-local-r2",
        "--run-id",
        "orphan-audit-001",
        stdout=out,
    )
    applied = json.loads(out.getvalue())
    assert applied["translations_skipped_metadata_only"] == 1
    assert len(applied["exceptions"]) == 1
    orphan_tr.refresh_from_db()
    assert orphan_tr.content_format == CONTENT_FORMAT_JSON_V1  # Never silently flipped without source
    ledger = ContentMigrationLedger.objects.get(
        run_id="orphan-audit-001",
        entity_kind=ContentMigrationLedger.EntityKind.TRANSLATION,
        entity_id=orphan_tr.id,
    )
    assert ledger.status == ContentMigrationLedger.Status.SKIPPED_METADATA_ONLY
    assert ledger.locator_parity_ok is False
    assert ledger.error_code == "missing_v1_translation_source"
    assert ledger.loss_report_json["reason"] == "missing_v1_translation_source"
    assert ledger.rollback_pointer_json["r2_translation_key"] == orphan_r2_key


@pytest.mark.django_db
@pytest.mark.parametrize("write_v1_fallback", [True, False])
def test_native_markdown_v1_entities_never_overwritten_or_misclassified_by_migrate(write_v1_fallback):
    """Issue #34 P0 guard: natively-imported markdown_v1 rows without ledger rows must never be overwritten."""
    # Case A: Native markdown_v1 WITH v1.json fallback + custom sidecar locator_aliases
    art_with_v1 = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/native-md-with-v1",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Native Markdown With Fallback",
        detected_language="en",
        content_version=1,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    native_md = "# Native Heading\n\n**Rich bold** prose with [link](https://example.org)."
    parsed = parse_markdown_to_canonical_document(native_md)
    sidecar = parsed["sidecar"]
    sidecar["locator_aliases"] = {"blk_v1_0001_alias01": sidecar["blocks"][1]["locator_id"]}
    article_content_repo.write_article_content(
        art_with_v1,
        markdown_body=native_md,
        sidecar=sidecar,
        save_article=True,
        write_v1_fallback=True,
    )

    # Case B: Native markdown_v1 WITHOUT v1.json fallback (post-retirement / write_v1_fallback=False)
    art_md_only = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/native-md-only",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Native Markdown Only",
        detected_language="en",
        content_version=1,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        art_md_only,
        markdown_body="# Markdown Only\n\nZero v1.json required.",
        save_article=True,
        write_v1_fallback=False,
    )

    article = art_with_v1 if write_v1_fallback else art_md_only
    source = article_content_repo.read_article_content(article)
    assert source
    locator = source["blocks"][0]["locator_id"]
    artifact = TranslationArtifact.objects.create(
        article=article, target_lang="zh-Hans", status=TranslationArtifact.Status.COMPLETED,
        r2_translation_key=build_r2_translation_key(
            article_id=article.id, content_version=1, target_lang="zh-Hans",
            prompt_version="v1", visibility_zone="public",
        ),
    )
    native = article_content_repo.write_translation_content(
        artifact, source_blocks=source["blocks"], write_v1_fallback=write_v1_fallback,
        translated_blocks=[{"locator_id": locator, "translated_text": "原生译文标题"}],
    )
    assert (content_store.get_json(artifact.r2_translation_key) is not None) is write_v1_fallback
    native["sidecar"]["locator_aliases"] = {"blk_v1_0000_abcd1234": locator}
    content_store.put_json(artifact.r2_sidecar_key, native["sidecar"])
    before = TranslationArtifact.objects.values().get(pk=artifact.pk)
    assert not ContentMigrationLedger.objects.exists()

    out = io.StringIO()
    call_command(
        "migrate_content_markdown",
        "--apply",
        "--allow-local-r2",
        "--run-id",
        "native-preserve-001",
        stdout=out,
    )
    res = json.loads(out.getvalue())
    assert content_store.get_text(artifact.r2_markdown_key) == native["markdown_body"]
    assert content_store.get_json(artifact.r2_sidecar_key) == native["sidecar"]
    assert TranslationArtifact.objects.values().get(pk=artifact.pk) == before
    assert not ContentMigrationLedger.objects.exists()
    assert res["translations_already_verified"] == 1
    assert res["translations_migrated"] == 0
    assert res["translations_skipped_metadata_only"] == 0
    assert res["articles_already_verified"] == 2
    assert res["articles_migrated"] == 0
    assert res["articles_skipped_metadata_only"] == 0
    assert res["exceptions"] == []

    # Verify native .md & sidecar locator_aliases were NOT overwritten by v1 conversion!
    assert content_store.get_text(art_with_v1.r2_markdown_key) == native_md
    preserved_sc = content_store.get_json(art_with_v1.r2_sidecar_key)
    assert preserved_sc is not None
    assert preserved_sc["locator_aliases"]["blk_v1_0001_alias01"] == sidecar["blocks"][1]["locator_id"]


@pytest.mark.django_db
def test_rollback_and_reapply_preserves_annotations_and_mixed_client_compat(library_client, users):
    """Issue #34 matrix: v1 -> markdown_v1 -> rollback -> re-apply preserves highlights & mixed clients."""
    alice = users["alice"]
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/rollback-matrix",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Rollback Matrix Essay",
        detected_language="en",
        content_version=1,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    v1_blocks = [
        b.to_dict()
        for b in build_content_blocks(
            [
                {"block_type": "heading", "level": 1, "plain_text": "Rollback Matrix Essay"},
                {"block_type": "paragraph", "plain_text": "Stable locators protect user highlights."},
            ]
        )
    ]
    v1_key = build_r2_content_key(article_id=article.id, content_version=1, visibility_zone="public")
    content_store.put_json(
        v1_key,
        {"schema_version": 1, "content_version": 1, "detected_language": "en", "blocks": v1_blocks},
    )
    article.r2_content_key = v1_key
    article.save(update_fields=["r2_content_key"])

    item = LibraryItem.objects.create(
        user=alice,
        article=article,
        progress_locator_id=v1_blocks[1]["locator_id"],
    )
    hl = AudioHighlight.objects.create(
        user=alice,
        library_item=item,
        article=article,
        start_locator_id=v1_blocks[1]["locator_id"],
        end_locator_id=v1_blocks[1]["locator_id"],
        start_offset=0,
        end_offset=15,
        quoted_text="Stable locators",
    )
    note = AnnotationNote.objects.create(
        highlight=hl, user=alice, library_item=item, body="Verified across rollback"
    )

    # 1) Migrate v1 -> markdown_v1
    out = io.StringIO()
    call_command(
        "migrate_content_markdown",
        "--apply",
        "--allow-local-r2",
        "--run-id",
        "matrix-apply-1",
        "--article-id",
        str(article.id),
        stdout=out,
    )
    assert json.loads(out.getvalue())["articles_migrated"] == 1

    # Verify new & old clients both see identical highlight locator_id
    new_resp = library_client.get(
        f"/library/items/{item.id}/content",
        headers=_headers("tok-alice", **{"X-ReaderPod-Content-Format": "markdown_v1"}),
    ).json()
    old_resp = library_client.get(
        f"/library/items/{item.id}/content?format=json",
        headers=_headers("tok-alice"),
    ).json()
    assert new_resp["content_format"] == CONTENT_FORMAT_MARKDOWN_V1
    assert old_resp["content_format"] == CONTENT_FORMAT_JSON_V1
    assert [b["locator_id"] for b in new_resp["blocks"]] == [b["locator_id"] for b in v1_blocks]
    assert [b["locator_id"] for b in old_resp["blocks"]] == [b["locator_id"] for b in v1_blocks]

    # 2) Rollback -> json_v1 (zero asset deletion, annotations untouched)
    out = io.StringIO()
    call_command("migrate_content_markdown", "--rollback", "--run-id", "matrix-apply-1", stdout=out)
    rb = json.loads(out.getvalue())
    assert rb["rolled_back_articles"] == 1
    assert rb["assets_deleted"] == 0
    article.refresh_from_db()
    assert article.content_format == CONTENT_FORMAT_JSON_V1

    rb_resp = library_client.get(
        f"/library/items/{item.id}/content",
        headers=_headers("tok-alice"),
    ).json()
    assert rb_resp["content_format"] == CONTENT_FORMAT_JSON_V1
    assert rb_resp["blocks"][1]["locator_id"] == hl.start_locator_id

    # 3) Re-apply -> markdown_v1 & --verify confirms 100% parity; highlight + note intact
    out = io.StringIO()
    call_command(
        "migrate_content_markdown",
        "--apply",
        "--allow-local-r2",
        "--run-id",
        "matrix-apply-2",
        "--article-id",
        str(article.id),
        stdout=out,
    )
    assert json.loads(out.getvalue())["articles_migrated"] == 1
    out = io.StringIO()
    call_command("migrate_content_markdown", "--verify", "--article-id", str(article.id), stdout=out)
    ver = json.loads(out.getvalue())
    assert ver["verified"] == 1
    assert ver["failed"] == 0
    hl.refresh_from_db()
    note.refresh_from_db()
    assert hl.start_locator_id == v1_blocks[1]["locator_id"]
    assert note.body == "Verified across rollback"
