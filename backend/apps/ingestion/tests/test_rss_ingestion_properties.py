"""Deterministic seeded property-based regression tests for RSS/RSSHub URL validation & ingestion (#685, #697).

Permanently locks out:
- Unsafe URL schemes (`javascript:`, `file:`, `ftp:`, `data:`, etc.) or SSRF IPv4/IPv6/internal
  targets (`127.0.0.1`, `169.254.169.254`, `[::1]`, `[fe80::1]`, `[::ffff:127.0.0.1]`, `100.64.x.x`,
  `localhost.`, `*.local`, `*.internal`) sneaking past `feed_url.py` / `security.py`.
- Non-idempotent canonicalization (`normalize(normalize(u)) != normalize(u)`).
- RSSHub namespace/path traversal bypasses (`api`, `__internal`, `..`, `%2e%2e`, `//`, control chars).
- Duplicate `CanonicalArticle` / `LibraryItem` / `ImportJob` creation when `_ingest_parsed_entries`
  replays batches containing duplicates, unsafe links, or multiple subscribers.
- O(N * M) SQL query storms during RSS ingestion (enforces bounded O(1) bulk query counts).
- False-positive full-HTML promotion on truncated RSS `<description>` payloads.
"""

from __future__ import annotations

import hashlib
import random
from types import SimpleNamespace

import pytest
from django.db import connection
from django.test.utils import CaptureQueriesContext

from apps.accounts.models import UserProfile
from apps.extraction.models import ImportJob
from apps.extraction.security import (
    TRACKING_PARAMS,
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
)
from apps.ingestion.feed_url import (
    RSSHUB_NAMESPACE_SITE_URLS,
    canonicalize_feed_url,
    parse_rsshub_feed_url,
    resolve_rsshub_site_url,
    rsshub_raw_r2_key,
)
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.ingestion.service import (
    _ingest_parsed_entries,
    extract_visible_entry_text,
    should_promote_rss_description,
)
from apps.library.api import validate_safe_public_url
from apps.library.models import CanonicalArticle, LibraryItem

SEED = 20261219

UNSAFE_SCHEMES = (
    "javascript",
    "file",
    "ftp",
    "data",
    "gopher",
    "mailto",
    "blob",
    "vbscript",
    "ws",
    "wss",
    "dict",
)

BLOCKED_RSSHUB_NAMESPACES = (
    "api",
    "__internal",
    "internal",
    "healthz",
    "metrics",
    "robots.txt",
    "favicon.ico",
)

TRUNCATION_MARKERS = (
    "...",
    "…",
    "[...]",
    "[…]",
    " 查看全文",
    " 阅读全文",
    " 阅读原文",
    " 继续阅读",
    " Read more",
    " Continue reading →",
)


def _non_savepoint_sql(ctx: CaptureQueriesContext) -> list[str]:
    return [
        q["sql"]
        for q in ctx.captured_queries
        if not q["sql"].lstrip().upper().startswith(("SAVEPOINT", "RELEASE SAVEPOINT"))
    ]


def _randomize_case(rng: random.Random, text: str) -> str:
    return "".join(ch.upper() if rng.random() < 0.5 else ch.lower() for ch in text)


def _wrap_whitespace(rng: random.Random, text: str) -> str:
    pads = ("", " ", "  ", "\t", "\n")
    return f"{rng.choice(pads)}{text}{rng.choice(pads)}"


def _generate_unsafe_urls(rng: random.Random) -> list[str]:
    unsafe: list[str] = [
        "",
        "   ",
        "not-a-url",
        "://missing-scheme.example.com/feed.xml",
        "http:///no-host/feed.xml",
        "https://example.com:99999/feed.xml",
        "https://example.com:notaport/feed.xml",
        "http://[::1/broken-ipv6",
    ]

    # 1. Unsafe schemes with mixed case & whitespace.
    for scheme in UNSAFE_SCHEMES:
        for _ in range(4):
            variant = _randomize_case(rng, scheme)
            suffix = rng.choice([":alert(1)", ":///etc/passwd", "://example.com/feed.xml", ":text/xml,<rss/>"])
            unsafe.append(_wrap_whitespace(rng, f"{variant}{suffix}"))

    # 2. SSRF private / loopback / link-local / ULA / CGNAT / multicast / IPv4-mapped IPv6 literals.
    ssrf_hosts = [
        "127.0.0.1",
        "127.0.0.2",
        f"127.{rng.randint(0, 255)}.{rng.randint(0, 255)}.{rng.randint(1, 254)}",
        "169.254.169.254",
        f"169.254.{rng.randint(0, 255)}.{rng.randint(1, 254)}",
        f"10.{rng.randint(0, 255)}.{rng.randint(0, 255)}.{rng.randint(1, 254)}",
        f"172.{rng.randint(16, 31)}.{rng.randint(0, 255)}.{rng.randint(1, 254)}",
        f"192.168.{rng.randint(0, 255)}.{rng.randint(1, 254)}",
        f"100.{rng.randint(64, 127)}.{rng.randint(0, 255)}.{rng.randint(1, 254)}",
        "0.0.0.0",
        "224.0.0.1",
        "240.0.0.1",
        "[::1]",
        "[0:0:0:0:0:0:0:1]",
        "[::]",
        "[fe80::1]",
        "[fe80::1%25eth0]",
        "[fc00::1]",
        "[fd12:3456:789a::1]",
        "[ff02::1]",
        "[::ffff:127.0.0.1]",
        "[::ffff:169.254.169.254]",
        "[::ffff:10.0.0.1]",
        "[::ffff:192.168.1.1]",
        "localhost",
        "localhost.",
        "sub.localhost",
        "localhost.localdomain",
        "printer.local",
        "metadata.internal",
        "metadata.internal.",
    ]
    for host in ssrf_hosts:
        for _ in range(3):
            scheme = _randomize_case(rng, rng.choice(["http", "https"]))
            port = rng.choice(["", ":80", ":443", ":8080", ":9000"])
            path = rng.choice(["/", "/feed.xml", "/latest/meta-data/", "/rss?utm_source=x"])
            unsafe.append(_wrap_whitespace(rng, f"{scheme}://{_randomize_case(rng, host)}{port}{path}"))

    # 3. Disallowed rsshub:// namespaces, traversal, smuggling, and malformed routes.
    for ns in BLOCKED_RSSHUB_NAMESPACES:
        unsafe.append(_wrap_whitespace(rng, f"{_randomize_case(rng, 'rsshub://')}{_randomize_case(rng, ns)}/feed"))

    bad_rsshub = [
        "rsshub://",
        "rsshub://sspai",
        "rsshub://sspai/",
        "rsshub://sspai///",
        "rsshub://sspai//index",
        "rsshub://sspai/../api/routes",
        "rsshub://sspai/./index",
        "rsshub://sspai/%2e%2e/api",
        "rsshub://sspai/%2E%2E/secret",
        "rsshub://sspai/foo%2fbar",
        "rsshub://sspai/foo%5cbar",
        "rsshub://sspai/__internal/debug",
        "rsshub://sspai/index?",
        "rsshub://sspai/index?a=1 b=2",
        "rsshub://sspai/index#frag",
        "rsshub://sspai/in\\dex",
        "rsshub://sspai/in\x00dex",
        "rsshub://sspai/in\ndex",
        "rsshub://-badns/index",
        "rsshub://ns.with.dot/index",
    ]
    unsafe.extend(bad_rsshub)
    return unsafe


def _generate_valid_public_feed_urls(rng: random.Random) -> tuple[list[str], list[str]]:
    """Return `(valid_http_urls, valid_rsshub_urls)` with randomized valid variations."""
    http_urls: list[str] = []
    domains = (
        "paulgraham.com",
        "blog.example.org",
        "feeds.engineering.dev",
        "news.substack.com",
        "93.184.216.34",
        "[2606:2800:220:1:248:1893:25c8:1946]",
    )
    tracking_keys = sorted(TRACKING_PARAMS) + ["utm_source", "utm_medium", "utm_campaign"]

    for idx in range(80):
        scheme = _randomize_case(rng, rng.choice(["http", "https"]))
        host = _randomize_case(rng, rng.choice(domains))
        is_https = scheme.lower() == "https"
        port = rng.choice(["", ":443" if is_https else ":80", ":8443"])
        segs = [f"seg{rng.randint(0, 9)}" for _ in range(rng.randint(1, 3))]
        if rng.random() < 0.3:
            segs.insert(1, "tmp/../clean")
        trailing = "/" if rng.random() < 0.5 else ""
        path = "/" + "/".join(segs) + trailing

        q_pairs: list[str] = []
        if rng.random() < 0.6:
            q_pairs.append(f"page={idx % 5}")
            q_pairs.append(f"lang={rng.choice(['en', 'zh'])}")
        for _ in range(rng.randint(0, 2)):
            q_pairs.append(f"{rng.choice(tracking_keys)}=junk{idx}")
        rng.shuffle(q_pairs)
        query = ("?" + "&".join(q_pairs)) if q_pairs else ""
        frag = "#top" if rng.random() < 0.35 else ""
        http_urls.append(_wrap_whitespace(rng, f"{scheme}://{host}{port}{path}{query}{frag}"))

    rsshub_urls: list[str] = []
    namespaces = list(RSSHUB_NAMESPACE_SITE_URLS.keys()) + ["custom_ns", "blog-42"]
    for idx in range(60):
        ns = _randomize_case(rng, rng.choice(namespaces))
        segs = [f"route{rng.randint(0, 12)}" for _ in range(rng.randint(1, 3))]
        trailing = "/" * rng.randint(0, 2)
        query = f"?limit={rng.randint(5, 30)}&mode=full" if rng.random() < 0.4 else ""
        prefix = _randomize_case(rng, "rsshub://")
        rsshub_urls.append(_wrap_whitespace(rng, f"{prefix}{ns}/{'/'.join(segs)}{trailing}{query}"))

    return http_urls, rsshub_urls


def test_feed_url_validator_blocks_all_unsafe_schemes_ssrf_and_traversals_properties():
    """FeedURLValidator / feed_url.py NEVER accepts unsafe schemes, SSRF hosts, or bad RSSHub routes."""
    rng = random.Random(SEED)
    unsafe_urls = _generate_unsafe_urls(rng)

    for raw in unsafe_urls:
        with pytest.raises(UnsafeURLError):
            canonicalize_feed_url(raw, resolve_dns=False)

        if raw.strip().lower().startswith("rsshub://"):
            with pytest.raises(UnsafeURLError):
                parse_rsshub_feed_url(raw)
        else:
            # Non-rsshub unsafe URLs must ALSO be blocked by extraction & library SSRF guards.
            with pytest.raises(UnsafeURLError):
                assert_safe_public_url(raw, resolve_dns=False)
            with pytest.raises(UnsafeURLError):
                validate_safe_public_url(raw, resolve_dns=False)


def test_feed_url_canonicalization_idempotency_and_invariance_properties():
    """Canonicalization is strictly idempotent (`normalize(normalize(u)) == normalize(u)`)."""
    rng = random.Random(SEED + 10)
    http_urls, rsshub_urls = _generate_valid_public_feed_urls(rng)

    for raw in http_urls:
        c1, h1 = canonicalize_feed_url(raw, resolve_dns=False)
        c2, h2 = canonicalize_feed_url(c1, resolve_dns=False)
        assert c2 == c1, f"HTTP canonicalization not idempotent: {raw!r} -> {c1!r} -> {c2!r}"
        assert h2 == h1
        assert h1 == hashlib.sha256(c1.encode("utf-8")).hexdigest()
        assert "#" not in c1
        assert c1 == c1.strip()
        # Injecting uppercase/whitespace/tracking params produces the exact same canonical output.
        sep = "&" if "?" in c1 else "?"
        mutated = f"  {c1.replace('https://', 'HTTPS://').replace('http://', 'HTTP://')}{sep}utm_source=prop&fbclid=xyz#frag  "
        cm, hm = canonicalize_feed_url(mutated, resolve_dns=False)
        assert (cm, hm) == (c1, h1)

    for raw in rsshub_urls:
        # Extraction article canonicalize_url must stay strictly HTTP(S)-only.
        with pytest.raises(UnsafeURLError):
            canonicalize_url(raw)

        c1, h1 = canonicalize_feed_url(raw, resolve_dns=False)
        c2, h2 = canonicalize_feed_url(c1, resolve_dns=False)
        assert c2 == c1, f"RSSHub canonicalization not idempotent: {raw!r} -> {c1!r} -> {c2!r}"
        assert h2 == h1
        assert h1 == hashlib.sha256(c1.encode("utf-8")).hexdigest()

        parsed_c, ns, route_path = parse_rsshub_feed_url(raw)
        assert parsed_c == c1
        assert ns == ns.lower()
        assert route_path.startswith(f"/{ns}/")
        assert rsshub_raw_r2_key(c1) == rsshub_raw_r2_key(c1.upper())

        site_url = resolve_rsshub_site_url(c1)
        if ns in RSSHUB_NAMESPACE_SITE_URLS:
            assert site_url == RSSHUB_NAMESPACE_SITE_URLS[ns]
        else:
            assert site_url == ""


def test_rss_description_promotion_never_marks_truncated_summaries_as_full_properties():
    """Truncated `<description>` payloads NEVER promote to full content regardless of length."""
    rng = random.Random(SEED + 20)
    words = ["distributed", "systems", "storage", "engine", "reader", "cache", "架构", "系统", "索引"]

    for _ in range(60):
        prose = " ".join(rng.choices(words, k=rng.randint(35, 90)))
        marker = rng.choice(TRUNCATION_MARKERS)
        if rng.random() < 0.5:
            html = f"<p>{prose}{marker}</p>"
        else:
            html = f"<p>{prose}</p><p><a href='https://example.org/p'>Read more »</a></p>"

        entry = {"summary": html}
        _text, has_full, content_html = extract_visible_entry_text(entry)
        assert has_full is False, f"Truncated description falsely promoted: {html[:120]!r}"
        assert content_html == ""
        assert should_promote_rss_description(html, f"{prose}{marker}") is False

    # Non-truncated rich HTML descriptions >= 240 chars MUST promote cleanly.
    for _ in range(40):
        prose = " ".join(rng.choices(words, k=rng.randint(55, 85)))
        html = f"<p>{prose}.</p><p>Second complete paragraph without truncation.</p>"
        entry = {"summary": html}
        text, has_full, content_html = extract_visible_entry_text(entry)
        assert has_full is True
        assert content_html == html
        assert len(text) >= 240


@pytest.mark.django_db
def test_ingest_parsed_entries_idempotency_dedup_and_bounded_sql_properties():
    """Randomized entry batches (0..30) x duplicate URLs x HTML bodies x multiple subscribers."""
    rng = random.Random(SEED + 30)

    user_pool = [
        UserProfile.objects.create(
            clerk_user_id=f"prop_rss_user_{idx}",
            email=f"prop.rss.{idx}@example.com",
        )
        for idx in range(4)
    ]

    # Always exercise 0, 1, medium, and max (30) entry batches.
    batch_sizes = [0, 1, 8, 20, 30, rng.randint(5, 18), rng.randint(19, 30)]

    for trial_id, batch_size in enumerate(batch_sizes):
        ImportJob.objects.all().delete()
        LibraryItem.objects.all().delete()
        CanonicalArticle.objects.all().delete()
        FeedSubscription.objects.all().delete()
        FeedSource.objects.all().delete()

        use_rsshub = trial_id % 2 == 1
        feed_url = (
            f"rsshub://sspai/trial-{trial_id}"
            if use_rsshub
            else f"https://rss-prop-{trial_id}.example.org/feed.xml"
        )
        site_url = "https://sspai.com/" if use_rsshub else f"https://rss-prop-{trial_id}.example.org"
        feed = FeedSource.objects.create(
            canonical_feed_url=feed_url,
            title=f"Prop Feed {trial_id}",
            site_url=site_url,
        )

        sub_count = rng.randint(1, len(user_pool))
        subs = [
            FeedSubscription.objects.create(
                user=user_pool[s_idx],
                feed=feed,
                status=FeedSubscription.Status.ACTIVE,
            )
            for s_idx in range(sub_count)
        ]

        # Pre-seed 2 stored-content articles (one PUBLIC_FULL, one PAYWALL_PREVIEW) and 1 empty `{}`.
        preseeded_status_by_hash: dict[str, str | None] = {}
        preseeded_urls: list[str] = []
        if batch_size >= 4:
            for pre_idx, (access_state, c_json, expected_status) in enumerate(
                [
                    (
                        CanonicalArticle.AccessState.PUBLIC_FULL,
                        {"schema_version": 1, "blocks": [{"locator_id": "b1", "plain_text": "Full"}]},
                        LibraryItem.ImportStatus.READY,
                    ),
                    (
                        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
                        {"schema_version": 1, "blocks": [{"locator_id": "b1", "plain_text": "Preview"}]},
                        LibraryItem.ImportStatus.FALLBACK,
                    ),
                    (
                        CanonicalArticle.AccessState.PUBLIC_FULL,
                        {},  # Empty dict must NOT count as stored content!
                        None,
                    ),
                ]
            ):
                p_url = f"{site_url.rstrip('/')}/preseeded-{trial_id}-{pre_idx}"
                c_url, u_hash = canonicalize_url(p_url)
                CanonicalArticle.objects.create(
                    source_type="web",
                    canonical_url=c_url,
                    url_hash=u_hash,
                    source_domain="sspai.com" if use_rsshub else f"rss-prop-{trial_id}.example.org",
                    title=f"Preseeded {pre_idx}",
                    access_state=access_state,
                    content_json=c_json,
                )
                preseeded_status_by_hash[u_hash] = expected_status
                preseeded_urls.append(c_url)

        # Build randomized parsed entries mixing unique URLs, duplicates, tracking params,
        # relative URLs, unsafe SSRF/javascript URLs, and HTML descriptions.
        raw_entries: list[dict] = []
        expected_safe_hashes: set[str] = set()
        safe_url_pool = list(preseeded_urls)

        for e_idx in range(batch_size):
            roll = rng.random()
            if e_idx < len(preseeded_urls):
                link = preseeded_urls[e_idx]
            elif roll < 0.15:
                # Unsafe URL or empty link: MUST be ignored cleanly.
                link = rng.choice(
                    [
                        "",
                        "javascript:alert(1)",
                        "http://127.0.0.1/internal",
                        "http://169.254.169.254/latest/meta-data/",
                        "http://[::1]/secret",
                        "http://[fe80::1]/secret",
                    ]
                )
            elif roll < 0.40 and safe_url_pool:
                # Duplicate of an earlier safe URL with tracking param / case noise.
                base_u = rng.choice(safe_url_pool)
                link = f"{base_u}?utm_source=dup{e_idx}&fbclid=noise{e_idx}"
            else:
                if rng.random() < 0.25:
                    # Relative path resolved against feed_base.
                    link = f"/posts/trial-{trial_id}-entry-{e_idx}"
                    resolved = f"{site_url.rstrip('/')}{link}"
                else:
                    link = f"{site_url.rstrip('/')}/posts/trial-{trial_id}-entry-{e_idx}"
                    resolved = link
                safe_url_pool.append(resolved)

            if link and not link.startswith(("javascript:", "http://127.", "http://169.254.", "http://[::1]", "http://[fe80::")):
                full_link = link if link.startswith(("http://", "https://")) else f"{site_url.rstrip('/')}{link}"
                _, h = canonicalize_url(full_link)
                expected_safe_hashes.add(h)

            raw_entries.append(
                {
                    "title": f"<b>Entry {e_idx}</b> &amp; Notes",
                    "link": link,
                    "summary": (
                        f"<p>Paragraph for entry {e_idx} "
                        + ("word " * rng.randint(5, 45))
                        + ("...</p>" if rng.random() < 0.5 else "</p><p>More text.</p>")
                    ),
                    "author": f"Author {e_idx % 3}",
                }
            )

        parsed = SimpleNamespace(
            feed={"title": feed.title, "link": site_url},
            entries=raw_entries,
        )

        # --- Run 1: Initial ingestion ---
        first_jobs: list[dict[str, str]] = []
        with CaptureQueriesContext(connection) as first_ctx:
            created_1, skipped_1 = _ingest_parsed_entries(
                feed, parsed, subs, import_jobs_out=first_jobs
            )

        first_sql = _non_savepoint_sql(first_ctx)
        # Strictly bounded O(1) SQL queries independent of N * M.
        max_run1_queries = 14 if connection.vendor == "sqlite" else 10
        if not expected_safe_hashes:
            assert len(first_sql) == 0
        else:
            assert len(first_sql) <= max_run1_queries, (
                f"Run 1 exceeded O(1) SQL bound (trial={trial_id}, N={batch_size}, M={sub_count}): "
                f"{len(first_sql)} queries"
            )

        expected_articles_total = len(expected_safe_hashes | set(preseeded_status_by_hash.keys()))
        assert CanonicalArticle.objects.count() == expected_articles_total
        assert created_1 == len(expected_safe_hashes) * sub_count
        assert LibraryItem.objects.count() == len(expected_safe_hashes) * sub_count

        # Verify stored-content vs unextracted ImportStatus & ImportJob counts.
        expected_job_hashes = {
            h for h in expected_safe_hashes if preseeded_status_by_hash.get(h) is None
        }
        assert ImportJob.objects.count() == len(expected_job_hashes) * sub_count
        assert len(first_jobs) == len(expected_job_hashes) * sub_count

        for u_hash in expected_safe_hashes:
            expected_status = (
                preseeded_status_by_hash.get(u_hash) or LibraryItem.ImportStatus.QUEUED
            )
            statuses = set(
                LibraryItem.objects.filter(article__url_hash=u_hash).values_list(
                    "import_status", flat=True
                )
            )
            assert statuses == {expected_status}

        # --- Run 2: Exact replay MUST be 100% idempotent with O(1) queries ---
        article_count_before = CanonicalArticle.objects.count()
        item_count_before = LibraryItem.objects.count()
        job_count_before = ImportJob.objects.count()

        second_jobs: list[dict[str, str]] = []
        with CaptureQueriesContext(connection) as second_ctx:
            created_2, skipped_2 = _ingest_parsed_entries(
                feed, parsed, subs, import_jobs_out=second_jobs
            )

        second_sql = _non_savepoint_sql(second_ctx)
        assert created_2 == 0, f"Idempotent replay created {created_2} duplicate rows!"
        assert CanonicalArticle.objects.count() == article_count_before
        assert LibraryItem.objects.count() == item_count_before
        assert ImportJob.objects.count() == job_count_before
        assert len(second_jobs) == len(first_jobs)
        assert skipped_2 >= len(expected_safe_hashes) * sub_count

        # Zero inserts on replay -> strictly <= 4 SQL queries regardless of batch size (0..30).
        if not expected_safe_hashes:
            assert len(second_sql) == 0
        else:
            assert len(second_sql) <= 4, (
                f"Replay exceeded O(1) SQL bound (trial={trial_id}, N={batch_size}, M={sub_count}): "
                f"{len(second_sql)} queries: {second_sql}"
            )
