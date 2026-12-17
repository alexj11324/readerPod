import json
import uuid
from types import SimpleNamespace

import pytest
from django.db import connection
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.ai_companion.api import router as co_reader_router
from apps.ai_companion.grounding import run_citation_grounding_gate
from apps.ai_companion.models import CoReaderMessage, CoReaderThread, CoReaderUsageLedger
from apps.ai_companion.service import (
    FREE_CO_READER_MESSAGE_LIMIT,
    CloudflareAIGatewayLLMProvider,
    CoReaderGatewayTimeoutError,
    LLMGenerationResult,
    LLMRequestContext,
    set_llm_provider,
)
from apps.extraction.locators import build_content_blocks, build_transcript_segments
from apps.extraction.models import TranscriptDocument
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import build_r2_content_key, content_store

CO_READER_MODELS = (
    CoReaderThread,
    CoReaderMessage,
    CoReaderUsageLedger,
)


@pytest.fixture(scope="session", autouse=True)
def _ensure_co_reader_tables(django_db_setup, django_db_blocker):
    with django_db_blocker.unblock():
        existing = set(connection.introspection.table_names())
        with connection.schema_editor() as editor:
            for model in CO_READER_MODELS:
                if model._meta.db_table not in existing:
                    editor.create_model(model)
                    existing.add(model._meta.db_table)


@pytest.fixture(autouse=True)
def _reset_store_and_provider():
    content_store.clear_memory()
    set_llm_provider(CloudflareAIGatewayLLMProvider())
    yield
    content_store.clear_memory()
    set_llm_provider(CloudflareAIGatewayLLMProvider())


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(clerk_user_id="cr_alice", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="cr_bob", email="bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def api_client(monkeypatch, users):
    token_map = {"tok-alice": users["alice"], "tok-bob": users["bob"]}

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    test_api = NinjaAPI(
        auth=ClerkBearerAuth(), urls_namespace=f"coreader_test_{uuid.uuid4().hex[:8]}"
    )
    test_api.add_router("", co_reader_router)
    return TestClient(test_api)


def _auth(token: str, **extra: str) -> dict[str, str]:
    headers = {"Authorization": f"Bearer {token}"}
    headers.update(extra)
    return headers


def _seed_article(
    user: UserProfile,
    *,
    visibility_zone: str = CanonicalArticle.VisibilityZone.PUBLIC,
    with_transcript: bool = False,
):
    blocks = build_content_blocks(
        [
            {
                "block_type": "paragraph",
                "plain_text": "The core bottleneck in LLM serving is memory bandwidth rather than raw FLOPs.",
            },
            {
                "block_type": "paragraph",
                "plain_text": "KV cache growth scales linearly with sequence length and batch size.",
            },
        ]
    )
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url=f"https://ml.example.com/post-{uuid.uuid4().hex[:8]}",
        url_hash=uuid.uuid4().hex,
        visibility_zone=visibility_zone,
        owner_user=user if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE else None,
        source_domain="ml.example.com",
        title="LLM Inference Architecture",
        detected_language="en",
        content_version=1,
    )
    r2_key = build_r2_content_key(
        article_id=article.id,
        content_version=1,
        visibility_zone=visibility_zone,
        owner_user_id=article.owner_user_id,
    )
    content_store.put_json(
        r2_key,
        {
            "schema_version": 1,
            "article_id": str(article.id),
            "content_version": 1,
            "detected_language": "en",
            "blocks": [b.to_dict() for b in blocks],
        },
    )
    article.r2_content_key = r2_key
    article.save(update_fields=["r2_content_key"])

    transcript_segments = []
    if with_transcript:
        transcript_segments = build_transcript_segments(
            [
                {
                    "start_ms": 0,
                    "end_ms": 5000,
                    "text": "PagedAttention eliminates contiguous KV cache fragmentation.",
                }
            ]
        )
        t_key = f"public-transcripts/{article.id}/v1.json"
        content_store.put_json(t_key, {"segments": [s.to_dict() for s in transcript_segments]})
        TranscriptDocument.objects.create(
            article=article,
            audio_language="en",
            transcript_language="en",
            source_kind=TranscriptDocument.SourceKind.MANUAL_CAPTION,
            r2_transcript_key=t_key,
            visibility_zone=visibility_zone,
            owner_user=article.owner_user,
        )

    item = LibraryItem.objects.create(user=user, article=article)
    return article, item, blocks, transcript_segments


def test_grounding_gate_strips_hallucinated_locators_and_misquotes():
    valid_blocks = {
        "blk_v1_0000_1111aaaa": "The core bottleneck is memory bandwidth rather than raw FLOPs.",
        "trn_v1_0000_2222bbbb": "PagedAttention eliminates contiguous KV cache fragmentation.",
    }
    grounded = run_citation_grounding_gate(
        valid_blocks=valid_blocks,
        raw_sections=[
            {
                "evidence_kind": "in_article",
                "body_markdown": (
                    "Memory bandwidth limits serving [1]. Hallucinated claim [2]. "
                    "Misquoted claim [3]. PagedAttention solves fragmentation [4]."
                ),
                "citation_indices": [1, 2, 3, 4],
                "external_ref_indices": [],
            },
            {
                "evidence_kind": "general_context",
                "body_markdown": "Historically this is known as the Memory Wall [1].",
                "citation_indices": [1],
                "external_ref_indices": [1],
            },
        ],
        raw_citations=[
            {
                "citation_index": 1,
                "locator_id": "blk_v1_0000_1111aaaa",
                "quoted_snippet": "memory bandwidth rather than raw FLOPs",
            },
            {
                "citation_index": 2,
                "locator_id": "blk_v1_9999_deadbeef",  # Hallucinated non-existent locator
                "quoted_snippet": "Fabricated fact",
            },
            {
                "citation_index": 3,
                "locator_id": "blk_v1_0000_1111aaaa",  # Valid locator, but fabricated quote!
                "quoted_snippet": "Quantum entanglement accelerates tensor cores by 100x",
            },
            {
                "citation_index": 4,
                "locator_id": "trn_v1_0000_2222bbbb",  # Valid TranscriptSegment locator
                "quoted_snippet": "PagedAttention eliminates contiguous KV cache fragmentation",
            },
        ],
        raw_external_sources=[
            {
                "ref_index": 1,
                "evidence_kind": "general_context",
                "title": "Wulf & McKee (1995) — Memory Wall",
                "disclaimer": "External context outside this article",
            }
        ],
        allow_external_context=True,
    )

    # Hallucinated [2], misquoted [3], and leaked [1] in external section were all stripped
    assert grounded.verification_status == "stripped_invalid"
    assert grounded.stripped_citation_count >= 2
    assert len(grounded.citations) == 2
    assert [c["locator_id"] for c in grounded.citations] == [
        "blk_v1_0000_1111aaaa",
        "trn_v1_0000_2222bbbb",
    ]
    assert [c["citation_index"] for c in grounded.citations] == [1, 2]
    assert all(c["verified"] is True and c["evidence_kind"] == "in_article" for c in grounded.citations)

    # Section 0 (in_article) is flagged unverified and re-indexed cleanly to [1], [2]
    in_art = grounded.answer_sections[0]
    assert in_art["evidence_kind"] == "in_article"
    assert in_art["unverified_flag"] is True
    assert in_art["citation_indices"] == [1, 2]
    assert "[1]" in in_art["body_markdown"]
    assert "[2]" in in_art["body_markdown"]
    assert "[3]" not in in_art["body_markdown"]
    assert "[4]" not in in_art["body_markdown"]

    # Section 1 (general_context) has ZERO in-article citations and carries external_ref_indices
    ext_sec = grounded.answer_sections[1]
    assert ext_sec["evidence_kind"] == "general_context"
    assert ext_sec["citation_indices"] == []
    assert ext_sec["external_ref_indices"] == [1]
    assert "[1]" not in ext_sec["body_markdown"]


def test_grounding_gate_article_only_mode_drops_external_and_declines_honestly():
    grounded = run_citation_grounding_gate(
        valid_blocks={"blk_v1_0000_1111aaaa": "Some article text."},
        raw_sections=[
            {
                "evidence_kind": "external_retrieval",
                "body_markdown": "External Wikipedia context about Roman history.",
                "citation_indices": [],
                "external_ref_indices": [1],
            }
        ],
        raw_citations=[],
        raw_external_sources=[
            {
                "ref_index": 1,
                "evidence_kind": "external_retrieval",
                "title": "Wikipedia",
                "url": "https://en.wikipedia.org/wiki/Rome",
                "domain": "en.wikipedia.org",
                "disclaimer": "External context outside this article",
            }
        ],
        allow_external_context=False,
        response_language="en",
    )
    assert grounded.citations == []
    assert grounded.external_sources == []
    assert len(grounded.answer_sections) == 1
    assert grounded.answer_sections[0]["evidence_kind"] == "in_article"
    assert "does not contain information" in grounded.content_markdown


@pytest.mark.django_db
def test_co_reader_api_hallucination_stripping_external_separation_and_sse(api_client, users):
    _, item, blocks, transcript_segs = _seed_article(users["alice"], with_transcript=True)
    valid_loc = blocks[0].locator_id
    valid_trn = transcript_segs[0].locator_id

    class AdversarialMockProvider:
        def generate(self, ctx: LLMRequestContext) -> LLMGenerationResult:
            return LLMGenerationResult(
                answer_sections=[
                    {
                        "evidence_kind": "in_article",
                        "body_markdown": "Memory bandwidth is key [1]. Fake cite [2]. PagedAttention helps [3].",
                        "citation_indices": [1, 2, 3],
                        "external_ref_indices": [],
                    },
                    {
                        "evidence_kind": "external_retrieval",
                        "body_markdown": "External background on roofline models.",
                        "citation_indices": [],
                        "external_ref_indices": [1],
                    },
                ],
                citations=[
                    {
                        "citation_index": 1,
                        "locator_id": valid_loc,
                        "quoted_snippet": "memory bandwidth rather than raw FLOPs",
                    },
                    {
                        "citation_index": 2,
                        "locator_id": "blk_v1_9999_deadbeef",
                        "quoted_snippet": "hallucinated",
                    },
                    {
                        "citation_index": 3,
                        "locator_id": valid_trn,
                        "quoted_snippet": "PagedAttention eliminates contiguous KV cache fragmentation",
                    },
                ],
                external_sources=[
                    {
                        "ref_index": 1,
                        "evidence_kind": "external_retrieval",
                        "title": "Roofline Model Overview",
                        "url": "https://example.org/roofline",
                        "domain": "example.org",
                        "disclaimer": "External context outside this article",
                    }
                ],
                prompt_tokens=150,
                completion_tokens=80,
            )

    set_llm_provider(AdversarialMockProvider())

    # Create thread
    t_resp = api_client.post(
        "/co-reader/threads",
        json={"library_item_id": str(item.id), "allow_external_context": True},
        headers=_auth("tok-alice", **{"Idempotency-Key": "cr-thread-0001"}),
    )
    assert t_resp.status_code == 201
    thread_id = t_resp.json()["thread"]["id"]

    # Bob cannot access Alice's thread (Zone B tenant isolation)
    assert (
        api_client.get(f"/co-reader/threads/{thread_id}", headers=_auth("tok-bob")).status_code
        == 404
    )

    # Send message (JSON)
    m_resp = api_client.post(
        f"/co-reader/threads/{thread_id}/messages",
        json={
            "action_kind": "qa",
            "prompt": "What is the bottleneck and how does PagedAttention help?",
            "response_language": "en",
            "selected_locator_ids": [valid_loc],
            "selected_quote": "memory bandwidth",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "cr-msg-0001"}),
    )
    assert m_resp.status_code == 200
    assistant = m_resp.json()["assistant_message"]
    assert assistant["verification_status"] == "stripped_invalid"
    assert assistant["stripped_citation_count"] == 1
    assert len(assistant["citations"]) == 2
    assert {c["locator_id"] for c in assistant["citations"]} == {valid_loc, valid_trn}
    assert len(assistant["answer_sections"]) == 2
    assert assistant["answer_sections"][0]["evidence_kind"] == "in_article"
    assert assistant["answer_sections"][0]["unverified_flag"] is True
    assert assistant["answer_sections"][1]["evidence_kind"] == "external_retrieval"
    assert assistant["answer_sections"][1]["citation_indices"] == []
    assert len(assistant["external_sources"]) == 1

    # Verify telemetry recorded
    ledger = CoReaderUsageLedger.objects.get(message_id=assistant["id"])
    assert ledger.stripped_citations == 1
    assert ledger.external_retrieval_used is True

    # SSE stream mode (Accept: text/event-stream)
    sse_resp = api_client.post(
        f"/co-reader/threads/{thread_id}/messages",
        json={
            "action_kind": "explain_term",
            "prompt": "Explain KV cache",
            "response_language": "zh-Hans",
        },
        headers=_auth(
            "tok-alice",
            **{"Idempotency-Key": "cr-msg-0002", "Accept": "text/event-stream"},
        ),
    )
    assert sse_resp.status_code == 200
    body_text = sse_resp.content.decode("utf-8")
    assert "event: section" in body_text
    assert "event: delta" in body_text
    assert "event: verified_final" in body_text


@pytest.mark.django_db
def test_cloudflare_ai_gateway_provider_zone_c_skip_cache_and_timeout_and_quota(api_client, users):
    _, priv_item, blocks, _ = _seed_article(
        users["alice"], visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE
    )
    captured_kwargs: dict = {}

    class FakeOpenAIClient:
        def __init__(self) -> None:
            self.chat = SimpleNamespace(completions=SimpleNamespace(create=self._create))

        def _create(self, **kwargs):
            captured_kwargs.update(kwargs)
            payload = {
                "answer_sections": [
                    {
                        "evidence_kind": "in_article",
                        "body_markdown": "Memory bandwidth is the bottleneck [1].",
                        "citation_indices": [1],
                        "external_ref_indices": [],
                    }
                ],
                "citations": [
                    {
                        "citation_index": 1,
                        "locator_id": blocks[0].locator_id,
                        "quoted_snippet": "memory bandwidth rather than raw FLOPs",
                    }
                ],
                "external_sources": [],
            }
            return SimpleNamespace(
                choices=[SimpleNamespace(message=SimpleNamespace(content=json.dumps(payload)))],
                usage=SimpleNamespace(prompt_tokens=100, completion_tokens=40),
            )

    set_llm_provider(CloudflareAIGatewayLLMProvider(client=FakeOpenAIClient()))

    t_resp = api_client.post(
        "/co-reader/threads",
        json={"library_item_id": str(priv_item.id), "allow_external_context": False},
        headers=_auth("tok-alice", **{"Idempotency-Key": "cr-priv-thread-1"}),
    )
    assert t_resp.status_code == 201
    thread_id = t_resp.json()["thread"]["id"]

    m_resp = api_client.post(
        f"/co-reader/threads/{thread_id}/messages",
        json={
            "action_kind": "qa",
            "prompt": "What is the bottleneck?",
            "response_language": "en",
        },
        headers=_auth("tok-alice", **{"Idempotency-Key": "cr-priv-msg-0001"}),
    )
    assert m_resp.status_code == 200
    assert m_resp.json()["assistant_message"]["verification_status"] == "all_verified"
    # Zone C private article MUST send cf-skip-cache: true and delimit blocks
    assert captured_kwargs["extra_headers"]["cf-skip-cache"] == "true"
    folio_metadata = json.loads(captured_kwargs["extra_headers"]["cf-aig-metadata"])
    assert folio_metadata == {
        "action": "folio:qa",
        "trigger": "user_tap_folio",
        "surface": "django_backend",
        "privacy_zone": "private",
    }
    assert "<article_blocks>" in captured_kwargs["messages"][-1]["content"]

    # Test cancel on streaming message
    streaming_msg = CoReaderMessage.objects.create(
        thread_id=thread_id,
        user=users["alice"],
        role=CoReaderMessage.Role.ASSISTANT,
        action_kind=CoReaderMessage.ActionKind.QA,
        response_language="en",
        status=CoReaderMessage.Status.STREAMING,
        verification_status=CoReaderMessage.VerificationStatus.NOT_APPLICABLE,
    )
    cancel_resp = api_client.post(
        f"/co-reader/messages/{streaming_msg.id}/cancel", headers=_auth("tok-alice")
    )
    assert cancel_resp.status_code == 200
    assert cancel_resp.json()["status"] == "cancelled"

    # Test gateway timeout -> 504
    class TimeoutProvider:
        def generate(self, ctx: LLMRequestContext) -> LLMGenerationResult:
            raise CoReaderGatewayTimeoutError("timeout")

    set_llm_provider(TimeoutProvider())
    timeout_resp = api_client.post(
        f"/co-reader/threads/{thread_id}/messages",
        json={"action_kind": "followup", "prompt": "More?", "response_language": "en"},
        headers=_auth("tok-alice", **{"Idempotency-Key": "cr-timeout-0001"}),
    )
    assert timeout_resp.status_code == 504
    assert timeout_resp.json()["code"] == "gateway_timeout"

    # Test quota exhaustion -> 429 before LLM is called
    quota_snap = api_client.get("/co-reader/quota", headers=_auth("tok-alice")).json()
    period = quota_snap["billing_period"]
    for _ in range(FREE_CO_READER_MESSAGE_LIMIT):
        CoReaderUsageLedger.objects.create(
            user=users["alice"],
            thread_id=thread_id,
            message=streaming_msg,
            billing_period=period,
        )
    quota_resp = api_client.post(
        f"/co-reader/threads/{thread_id}/messages",
        json={"action_kind": "followup", "prompt": "One more?", "response_language": "en"},
        headers=_auth("tok-alice", **{"Idempotency-Key": "cr-quota-0001"}),
    )
    assert quota_resp.status_code == 429
    assert quota_resp.json()["code"] == "quota_exceeded"

    # Soft delete thread -> 204 and hidden from list
    del_resp = api_client.delete(f"/co-reader/threads/{thread_id}", headers=_auth("tok-alice"))
    assert del_resp.status_code == 204
    list_resp = api_client.get(
        f"/co-reader/threads?library_item_id={priv_item.id}", headers=_auth("tok-alice")
    )
    assert list_resp.status_code == 200
    assert list_resp.json()["items"] == []
