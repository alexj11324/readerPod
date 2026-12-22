import threading
import uuid

import pytest
from django.db import connection
from django.test.utils import CaptureQueriesContext
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.ai_companion import service as ai_service
from apps.ai_companion.api import router as co_reader_router
from apps.ai_companion.models import CoReaderMessage, CoReaderThread
from apps.ai_companion.service import (
    LLMGenerationResult,
    LLMRequestContext,
    create_thread,
    get_authorized_thread,
    send_co_reader_message,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo, content_store


@pytest.fixture(autouse=True)
def _clean_store():
    content_store.clear_memory()
    yield
    content_store.clear_memory()


@pytest.fixture
def co_reader_users(db):
    alice = UserProfile.objects.create(
        clerk_user_id="perf_cr_alice", email="perf_cr_alice@example.com"
    )
    bob = UserProfile.objects.create(
        clerk_user_id="perf_cr_bob", email="perf_cr_bob@example.com"
    )
    return {"alice": alice, "bob": bob}


@pytest.fixture
def co_reader_client(monkeypatch, co_reader_users):
    tokens = {"tok-alice": co_reader_users["alice"], "tok-bob": co_reader_users["bob"]}

    def fake_auth(self, request, token: str):
        return tokens.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_auth)
    api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace=f"perf_cr_{uuid.uuid4().hex[:8]}")
    api.add_router("", co_reader_router)
    return TestClient(api)


@pytest.mark.django_db
def test_co_reader_thread_queries_defer_content_json_and_eliminate_message_count_n_plus_1(
    co_reader_client, co_reader_users
):
    alice = co_reader_users["alice"]
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/co-reader-perf",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Co-Reader Perf",
        content_json={"blocks": [{"plain_text": "TOAST"}]},
    )
    item = LibraryItem.objects.create(user=alice, article=article)

    with CaptureQueriesContext(connection) as create_q:
        first_thread = create_thread(
            user=alice,
            library_item_id=item.id,
            title="Thread 0",
            idempotency_key="idem-cr-defer-0000",
        )
    assert all("content_json" not in q["sql"] for q in create_q)

    with CaptureQueriesContext(connection) as get_q:
        loaded = get_authorized_thread(alice, first_thread.id)
    assert loaded.id == first_thread.id
    assert all("content_json" not in q["sql"] for q in get_q)

    # Create 9 more threads with varying message counts
    for idx in range(1, 10):
        t = CoReaderThread.objects.create(
            user=alice,
            library_item=item,
            article=article,
            title=f"Thread {idx}",
            idempotency_key=f"idem-cr-list-{idx:04d}",
        )
        for m in range(idx % 3):
            CoReaderMessage.objects.create(
                thread=t,
                user=alice,
                role=CoReaderMessage.Role.USER,
                action_kind=CoReaderMessage.ActionKind.QA,
                response_language="en",
                content_markdown=f"Q{m}",
                status=CoReaderMessage.Status.COMPLETED,
                idempotency_key=f"idem-msg-{idx}-{m}",
            )

    # Listing 10 threads must execute O(1) queries (single annotated SELECT, no N+1 COUNT)
    with CaptureQueriesContext(connection) as list_q:
        list_resp = co_reader_client.get(
            f"/co-reader/threads?library_item_id={item.id}",
            headers={"Authorization": "Bearer tok-alice"},
        )
    assert list_resp.status_code == 200
    items_out = list_resp.json()["items"]
    assert len(items_out) == 10
    assert len(list_q) == 1
    by_title = {entry["title"]: entry["message_count"] for entry in items_out}
    assert by_title["Thread 0"] == 0
    assert by_title["Thread 1"] == 1
    assert by_title["Thread 2"] == 2
    assert by_title["Thread 3"] == 0

    # Detail GET reuses len(messages) with zero redundant COUNT(*) queries
    target_thread = CoReaderThread.objects.get(user=alice, title="Thread 2")
    with CaptureQueriesContext(connection) as detail_q:
        detail_resp = co_reader_client.get(
            f"/co-reader/threads/{target_thread.id}",
            headers={"Authorization": "Bearer tok-alice"},
        )
    assert detail_resp.status_code == 200
    assert detail_resp.json()["thread"]["message_count"] == 2
    assert len(detail_resp.json()["messages"]) == 2
    assert all("COUNT(" not in q["sql"].upper() for q in detail_q)
    assert all("content_json" not in q["sql"] for q in detail_q)

    # Create endpoint also reuses len(messages) with zero COUNT(*) queries
    with CaptureQueriesContext(connection) as post_q:
        post_resp = co_reader_client.post(
            "/co-reader/threads",
            json={"library_item_id": str(item.id), "title": "Fresh Thread"},
            headers={
                "Authorization": "Bearer tok-alice",
                "Idempotency-Key": "idem-cr-post-fresh-01",
            },
        )
    assert post_resp.status_code == 201
    assert post_resp.json()["thread"]["message_count"] == 0
    assert all("COUNT(" not in q["sql"].upper() for q in post_q)


@pytest.mark.django_db(transaction=True)
def test_co_reader_quota_lock_is_not_held_globally_across_quota_snapshot_query(
    co_reader_users, monkeypatch
):
    alice = co_reader_users["alice"]
    bob = co_reader_users["bob"]

    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/co-reader-lock-perf",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Concurrency Essay",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        article, markdown_body="# Concurrency\n\nPer-user locks avoid head-of-line blocking."
    )
    alice_item = LibraryItem.objects.create(user=alice, article=article)
    bob_item = LibraryItem.objects.create(user=bob, article=article)
    alice_thread = create_thread(
        user=alice, library_item_id=alice_item.id, idempotency_key="idem-lock-alice-01"
    )
    bob_thread = create_thread(
        user=bob, library_item_id=bob_item.id, idempotency_key="idem-lock-bob-01"
    )

    barrier = threading.Barrier(2, timeout=3.0)
    sqlite_write_gate = threading.Lock()
    alice_finished = threading.Event()
    global_lock_free_observations: list[bool] = []
    real_snapshot = ai_service.get_co_reader_quota_snapshot

    def concurrent_snapshot(user: UserProfile):
        # Global lock must NOT be held during DB quota check
        acquired = ai_service._CO_READER_QUOTA_LOCK.acquire(blocking=False)
        if acquired:
            ai_service._CO_READER_QUOTA_LOCK.release()
        global_lock_free_observations.append(acquired)
        # Prove Alice and Bob can both be inside get_co_reader_quota_snapshot simultaneously
        barrier.wait()
        with sqlite_write_gate:
            snap = real_snapshot(user)
        # Deterministically serialize all post-snapshot SQLite DB access (including prior_messages
        # SELECT and INSERTs) so SQLite's shared-cache table lock never flakes while still proving
        # concurrent lock-free quota snapshot execution above.
        if user.id == bob.id:
            alice_finished.wait(timeout=3.0)
        return snap

    monkeypatch.setattr(ai_service, "get_co_reader_quota_snapshot", concurrent_snapshot)

    class _StubLLM:
        def generate(self, ctx: LLMRequestContext) -> LLMGenerationResult:
            return LLMGenerationResult(
                answer_sections=[
                    {
                        "evidence_kind": "in_article",
                        "body_markdown": "Per-user locking works.",
                        "citation_indices": [],
                        "external_ref_indices": [],
                    }
                ],
                citations=[],
                external_sources=[],
                gateway_provider="fallback",
            )

    errors: list[BaseException] = []

    def run_for(user: UserProfile, thread_id: uuid.UUID, key: str) -> None:
        try:
            send_co_reader_message(
                user=user,
                thread_id=thread_id,
                action_kind="qa",
                prompt="How does locking work?",
                response_language="en",
                selected_locator_ids=[],
                selected_quote="",
                allow_external_context=False,
                idempotency_key=key,
                provider=_StubLLM(),
            )
        except BaseException as exc:  # noqa: BLE001
            errors.append(exc)
        finally:
            connection.close()
            if user.id == alice.id:
                alice_finished.set()

    t1 = threading.Thread(target=run_for, args=(alice, alice_thread.id, "idem-msg-alice-lock"))
    t2 = threading.Thread(target=run_for, args=(bob, bob_thread.id, "idem-msg-bob-lock"))
    t1.start()
    t2.start()
    t1.join(timeout=5.0)
    t2.join(timeout=5.0)

    assert errors == []
    assert global_lock_free_observations == [True, True]
    assert ai_service._CO_READER_USER_LOCKS == {}
    assert ai_service._CO_READER_INFLIGHT_PER_USER == {}


@pytest.mark.django_db(transaction=True)
def test_co_reader_same_user_quota_lock_prevents_overshoot(co_reader_users, monkeypatch):
    alice = co_reader_users["alice"]
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://example.org/co-reader-overshoot",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.org",
        title="Quota Overshoot Test",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    article_content_repo.write_article_content(
        article, markdown_body="# Quota\n\nConcurrent same-user requests must not overshoot."
    )
    item = LibraryItem.objects.create(user=alice, article=article)
    thread = create_thread(
        user=alice, library_item_id=item.id, idempotency_key="idem-overshoot-thread"
    )

    monkeypatch.setattr(
        ai_service,
        "get_co_reader_quota_snapshot",
        lambda u: {
            "billing_period": "2026-12",
            "tier": "free",
            "messages_used": 19,
            "messages_limit": 20,
            "remaining_messages": 1,
            "reset_at": thread.updated_at,
        },
    )

    entered_llm = threading.Event()
    release_llm = threading.Event()
    quota_exceeded = False

    class _BlockingLLM:
        def generate(self, ctx: LLMRequestContext) -> LLMGenerationResult:
            entered_llm.set()
            release_llm.wait(timeout=3.0)
            return LLMGenerationResult(
                answer_sections=[
                    {
                        "evidence_kind": "in_article",
                        "body_markdown": "Allowed within quota.",
                        "citation_indices": [],
                        "external_ref_indices": [],
                    }
                ],
                citations=[],
                external_sources=[],
                gateway_provider="fallback",
            )

    t1 = threading.Thread(
        target=lambda: (
            send_co_reader_message(
                user=alice,
                thread_id=thread.id,
                action_kind="qa",
                prompt="First request",
                response_language="en",
                selected_locator_ids=[],
                selected_quote="",
                allow_external_context=False,
                idempotency_key="idem-overshoot-1",
                provider=_BlockingLLM(),
            ),
            connection.close(),
        )
    )
    t1.start()
    assert entered_llm.wait(timeout=3.0)

    try:
        send_co_reader_message(
            user=alice,
            thread_id=thread.id,
            action_kind="qa",
            prompt="Second concurrent request",
            response_language="en",
            selected_locator_ids=[],
            selected_quote="",
            allow_external_context=False,
            idempotency_key="idem-overshoot-2",
            provider=_BlockingLLM(),
        )
    except ai_service.CoReaderQuotaExceededError:
        quota_exceeded = True
    finally:
        release_llm.set()
        t1.join(timeout=5.0)

    assert quota_exceeded is True
    assert ai_service._CO_READER_INFLIGHT_PER_USER == {}
