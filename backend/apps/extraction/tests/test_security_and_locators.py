import uuid

import pytest

from apps.extraction.locators import (
    LOCATOR_BLOCK_RE,
    LOCATOR_TRANSCRIPT_RE,
    build_content_blocks,
    build_transcript_segments,
)
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.library.storage import TenantIsolationError, assert_can_read_article, build_r2_content_key


def test_canonicalize_url_strips_tracking_params():
    u1, h1 = canonicalize_url("https://Example.COM/post/hello/?utm_source=x&fbclid=123&id=42")
    u2, h2 = canonicalize_url("https://example.com/post/hello?id=42")
    assert u1 == "https://example.com/post/hello?id=42"
    assert u1 == u2
    assert h1 == h2


@pytest.mark.parametrize(
    "bad_url",
    [
        "file:///etc/passwd",
        "http://127.0.0.1:8000/admin",
        "http://169.254.169.254/latest/meta-data/",
        "http://10.0.0.1/internal",
        "http://localhost/secret",
    ],
)
def test_ssrf_blocks_private_and_non_http_urls(bad_url):
    with pytest.raises(UnsafeURLError):
        assert_safe_public_url(bad_url, resolve_dns=False)


def test_detect_source_type_covers_all_p0_sources():
    assert detect_source_type("https://paulgraham.com/read.html") == "web"
    assert detect_source_type("https://x.com/user/status/12345") == "x_post"
    assert detect_source_type("https://x.com/i/articles/999") == "x_article"
    assert detect_source_type("https://mp.weixin.qq.com/s/urnBmheAWXNCDM5A8tAFYg") == "wechat"
    assert detect_source_type("https://www.youtube.com/watch?v=4leZ1Ca4f0g") == "youtube"
    assert detect_source_type("https://podcasts.apple.com/us/podcast/foo/id123") == "podcast"
    assert detect_source_type("https://open.spotify.com/episode/abc123") == "podcast"


def test_deterministic_content_and_transcript_locators():
    blocks_a = build_content_blocks([{"block_type": "heading", "level": 1, "plain_text": "Hello  World"}])
    blocks_b = build_content_blocks([{"block_type": "heading", "level": 1, "plain_text": "Hello World"}])
    assert blocks_a[0].locator_id == blocks_b[0].locator_id
    assert LOCATOR_BLOCK_RE.match(blocks_a[0].locator_id)

    segs = build_transcript_segments([{"start_ms": 0, "end_ms": 4200, "speaker": "Host", "text": "Welcome"}])
    assert LOCATOR_TRANSCRIPT_RE.match(segs[0].locator_id)


def test_zone_c_r2_prefix_and_tenant_isolation():
    aid = uuid.uuid4()
    u1, u2 = uuid.uuid4(), uuid.uuid4()
    assert build_r2_content_key(article_id=aid, content_version=1, visibility_zone="public") == f"public-catalog/{aid}/v1.json"
    assert (
        build_r2_content_key(article_id=aid, content_version=2, visibility_zone="private", owner_user_id=u1)
        == f"private/{u1}/{aid}/v2.json"
    )
    assert_can_read_article(visibility_zone="private", owner_user_id=u1, requesting_user_id=u1)
    with pytest.raises(TenantIsolationError):
        assert_can_read_article(visibility_zone="private", owner_user_id=u1, requesting_user_id=u2)
