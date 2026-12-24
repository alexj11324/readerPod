"""Permanent regression tests for generic SPA hydration JSON & corroborated social avatar extraction (Django parity)."""

from __future__ import annotations

import json
from pathlib import Path

import httpx
import pytest

from apps.discovery.author_enrichment import (
    _extract_html_signals,
    _safe_http_get,
    run_layer1_rsshub_and_native,
)
from apps.discovery.author_hydration import (
    MAX_HYDRATION_SCRIPT_CHARS,
    extract_author_hydration_signals_from_html,
    is_likely_logo_or_icon_image_url,
)


def _build_multi_staff_wp_react_html() -> str:
    state = {
        "components": {
            "page": {
                "/author/casey-crownhart/": [
                    {
                        "name": "body",
                        "children": [
                            {
                                "name": "author-partial",
                                "config": {
                                    "name": "Casey Crownhart",
                                    "type": "staff",
                                    "title": "Senior climate reporter",
                                    "twitter": "casey_crownhart",
                                },
                                "children": [
                                    {
                                        "name": "image",
                                        "config": {
                                            "alt": "Illustrated portrait of Casey",
                                            "imageSize": "square",
                                            "lqipSrc": "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7",
                                            "src": "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png",
                                            "srcset": "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png?fit=400,400 400w",
                                            "url": "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png",
                                        },
                                        "children": [],
                                    },
                                    {
                                        "name": "html",
                                        "config": {
                                            "content": "I’m a senior climate reporter at Media Review covering clean energy and batteries.",
                                        },
                                        "children": [],
                                    },
                                ],
                            },
                            {
                                "name": "team-module-item",
                                "config": {
                                    "authorName": "Charlotte Jee",
                                    "authorUrl": "https://www.media-review.example/author/charlotte-jee/",
                                    "postTitle": "AI Policy Update",
                                    "postUrl": "https://www.media-review.example/2026/12/ai-policy/",
                                },
                                "children": [
                                    {
                                        "name": "image",
                                        "config": {
                                            "imageSize": "square",
                                            "src": "https://wp.media-review.example/wp-content/uploads/2020/01/Charlotte-Jee.png",
                                        },
                                        "children": [],
                                    }
                                ],
                            },
                        ],
                    }
                ]
            }
        }
    }
    return f"""<!doctype html><html><head><title>Casey Crownhart</title>
    <script defer id="preload">window.__PRELOADED_STATE__ = {json.dumps(state)};</script>
    </head><body><div id="root"></div></body></html>"""


def test_django_hydration_extracts_target_author_and_rejects_sibling_staff():
    html = _build_multi_staff_wp_react_html()
    extracted = extract_author_hydration_signals_from_html(
        html,
        "https://www.media-review.example/author/casey-crownhart/",
        author_name_hint="Casey Crownhart",
    )
    assert extracted["avatar_url"] == "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png"
    assert "senior climate reporter at Media Review" in extracted["bio"]
    assert "https://x.com/casey_crownhart" in extracted["same_as"]

    absent = extract_author_hydration_signals_from_html(
        html,
        "https://www.media-review.example/author/alex-rivera/",
        author_name_hint="Alex Rivera",
    )
    assert absent["avatar_url"] == ""
    assert absent["bio"] == ""


def test_django_hydration_extracts_next_data_and_nested_urql_and_rejects_traps():
    urql_payload = {
        "props": {
            "pageProps": {
                "urqlState": {
                    "42": {
                        "data": json.dumps(
                            {
                                "author": {
                                    "displayName": "Ed Yong",
                                    "headshot": {
                                        "width": 200,
                                        "height": 200,
                                        "url": "https://cdn.magazine.example/authors/ed-yong.jpg",
                                    },
                                    "biography": {
                                        "extended": "Ed Yong is a Pulitzer Prize-winning science journalist.",
                                    },
                                }
                            }
                        )
                    }
                }
            }
        }
    }
    html = f'<script id="__NEXT_DATA__" type="application/json">{json.dumps(urql_payload)}</script>'
    res = extract_author_hydration_signals_from_html(
        html,
        "https://magazine.example/author/ed-yong/",
        author_name_hint="Ed Yong",
    )
    assert res["avatar_url"] == "https://cdn.magazine.example/authors/ed-yong.jpg"
    assert res["bio"] == "Ed Yong is a Pulitzer Prize-winning science journalist."

    # Logo, SVG, SSRF, banner, cookie boilerplate, and DoS bounds
    trap_payload = {
        "author": {
            "name": "Maya Lin",
            "bio": "We use cookies to personalize ads. Accept all cookies.",
            "logo": "https://cdn.pub.example/logos/site-logo.png",
            "avatarSvg": "https://cdn.pub.example/authors/maya.svg",
            "avatarSsrf": "http://127.0.0.1/internal/maya.png",
            "bannerImage": {"url": "https://cdn.pub.example/banner.jpg", "width": 1600, "height": 900},
        }
    }
    trap_html = f'<script type="application/json">{json.dumps(trap_payload)}</script>'
    trap_res = extract_author_hydration_signals_from_html(
        trap_html,
        "https://pub.example/author/maya-lin/",
        author_name_hint="Maya Lin",
    )
    assert trap_res["avatar_url"] == ""
    assert trap_res["bio"] == ""

    # Oversized script & deeply nested DoS safety
    deep = '{"a":' * 150 + '{"name":"Ada Lovelace","avatar":"https://cdn.pub.example/ada.jpg"}' + "}" * 150
    deep_res = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{deep}</script>',
        "https://pub.example/author/ada-lovelace/",
        author_name_hint="Ada Lovelace",
    )
    assert deep_res["avatar_url"] == ""

    huge = '{"pad":"' + ("x" * (MAX_HYDRATION_SCRIPT_CHARS + 5000)) + '"}'
    huge_res = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{huge}</script>',
        "https://pub.example/author/ada-lovelace/",
        author_name_hint="Ada Lovelace",
    )
    assert huge_res["avatar_url"] == ""


def test_django_extract_html_signals_wires_hydration_and_blocks_logos():
    html = _build_multi_staff_wp_react_html()
    sig = _extract_html_signals(
        html,
        "https://www.media-review.example/author/casey-crownhart/",
        requested_author="Casey Crownhart",
    )
    assert sig["avatar_url"] == "https://wp.media-review.example/wp-content/uploads/2021/08/Casey_web.png"
    assert sig["avatar_source"] == "hydration_json_avatar"
    assert "senior climate reporter at Media Review" in sig["bio"]
    assert is_likely_logo_or_icon_image_url("https://pub.example/logos/publisher-logo.png") is True
    assert is_likely_logo_or_icon_image_url("https://pub.example/authors/casey.png") is False


@pytest.mark.django_db
def test_django_layer1_blocks_multi_author_og_logo_and_uses_corroborated_bluesky(monkeypatch):
    monkeypatch.setattr(
        "apps.discovery.author_enrichment.assert_safe_public_url",
        lambda url: url,
    )

    def handler(request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        if url == "https://www.climate-review.example/author/casey-crownhart/":
            return httpx.Response(
                200,
                headers={"content-type": "text/html"},
                text="""<!doctype html><html><head>
                    <meta property="og:image" content="https://www.climate-review.example/logos/site-logo.png">
                    <link rel="me" href="https://bsky.app/profile/caseycrownhart.bsky.social">
                </head><body></body></html>""",
            )
        if url.startswith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile"):
            return httpx.Response(
                200,
                json={
                    "handle": "caseycrownhart.bsky.social",
                    "displayName": "Casey Crownhart",
                    "description": "Senior climate reporter at climate-review.example.",
                    "avatar": "https://cdn.bsky.app/img/avatar/plain/did:plc:casey/avatar.png",
                    "banner": "https://cdn.bsky.app/img/banner/plain/did:plc:casey/banner.png",
                },
            )
        return httpx.Response(404)

    with httpx.Client(transport=httpx.MockTransport(handler)) as client:
        res = run_layer1_rsshub_and_native(
            author_name="Casey Crownhart",
            domain="climate-review.example",
            profile_url="https://www.climate-review.example/author/casey-crownhart/",
            http_client=client,
        )

    assert res.avatar_url == "https://cdn.bsky.app/img/avatar/plain/did:plc:casey/avatar.png"
    assert res.avatar_source == "bluesky_profile"
    assert res.avatar_license == "platform_profile"


def test_django_author_hydration_zero_hardcoded_domains():
    src = (Path(__file__).resolve().parent.parent / "author_hydration.py").read_text(encoding="utf-8").lower()
    for forbidden in (
        "technologyreview.com",
        "theguardian.com",
        "nytimes.com",
        "newyorker.com",
        "theatlantic.com",
        "wired.com",
        "vox.com",
        "theverge.com",
        "onenav",
        "team-module-item",
        "thumbor",
        "imgix",
        "cloudinary",
    ):
        assert forbidden not in src, f"Hardcoded/vendor token {forbidden} found in author_hydration.py"


def test_django_hydration_blocks_sibling_staff_cjk_and_article_hero_theft():
    # Sibling staff using url+image inside shared pageProps
    sibling_payload = {
        "props": {
            "pageProps": {
                "header": {"name": "Casey Crownhart"},
                "relatedStaff": [
                    {
                        "name": "Charlotte Jee",
                        "url": "/author/charlotte-jee",
                        "image": "https://cdn.pub.example/Charlotte-Jee.png",
                    }
                ],
            }
        }
    }
    res = extract_author_hydration_signals_from_html(
        f'<script id="__NEXT_DATA__" type="application/json">{json.dumps(sibling_payload)}</script>',
        "https://www.pub.example/author/casey-crownhart/",
        author_name_hint="Casey Crownhart",
    )
    assert res["avatar_url"] == ""

    # CJK sibling staff (张伟 vs 李明)
    cjk_payload = {
        "author": {
            "header": {"name": "李明"},
            "colleagues": [
                {
                    "name": "张伟",
                    "image": "https://cdn.pub.example/zhangwei.jpg",
                    "bio": "张伟是资深科技与商业专栏作者，长期关注人工智能与能源转型。",
                }
            ],
        }
    }
    cjk_res = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{json.dumps(cjk_payload)}</script>',
        "https://www.pub.example/author/li-ming/",
        author_name_hint="李明",
    )
    assert cjk_res["avatar_url"] == ""
    assert cjk_res["bio"] == ""

    # Article page with { title, meta: { authorName }, lede }
    article_payload = {
        "title": "How Next-Gen Battery Factories Are Scaling Up",
        "meta": {"authorName": "Casey Crownhart"},
        "lede": {"url": "https://cdn.pub.example/battery-factory.jpg", "width": 800, "height": 600},
    }
    art_res = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{json.dumps(article_payload)}</script>',
        "https://www.pub.example/2026/12/battery-factories/",
        author_name_hint="Casey Crownhart",
    )
    assert art_res["avatar_url"] == ""
    assert art_res["bio"] == ""

    # Blocker #1: dated-article URLs with 'media' hostname or 'photos' slug must NOT bypass rejection
    host_media_card = {
        "card": {
            "name": "Casey Crownhart",
            "url": "https://www.media-review.example/2026/12/grid-batteries/",
            "image": "https://www.media-review.example/uploads/grid-battery.jpg",
        }
    }
    r1 = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{json.dumps(host_media_card)}</script>',
        "https://www.media-review.example/author/casey-crownhart/",
        author_name_hint="Casey Crownhart",
    )
    assert r1["avatar_url"] == ""

    slug_photos_trap = {
        "author": {
            "name": "Casey Crownhart",
            "photo": "https://www.pub.example/2026/12/best-photos-of-the-year",
        }
    }
    r2 = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{json.dumps(slug_photos_trap)}</script>',
        "https://www.pub.example/author/casey-crownhart/",
        author_name_hint="Casey Crownhart",
    )
    assert r2["avatar_url"] == ""

    latest_story_trap = {
        "author": {
            "name": "Casey Crownhart",
            "latestStory": {
                "url": "https://www.pub.example/2026/12/social-media-trends",
                "image": {"url": "https://cdn.pub.example/story-cover.jpg", "width": 800, "height": 600},
            },
        }
    }
    r3 = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{json.dumps(latest_story_trap)}</script>',
        "https://www.pub.example/author/casey-crownhart/",
        author_name_hint="Casey Crownhart",
    )
    assert r3["avatar_url"] == ""

    # Blocker #2: singular article/post/story/featuredArticle/latestPost/highlight inside matched author scope
    for container_key in ("article", "post", "story", "featuredArticle", "latestPost", "highlight"):
        nested = {
            "author": {
                "name": "Casey Crownhart",
                container_key: {
                    "title": "Why Grid Batteries Surged Across Europe This Year",
                    "lede": {"url": "https://cdn.pub.example/article-photo.jpg", "width": 800, "height": 600},
                },
            }
        }
        nested_res = extract_author_hydration_signals_from_html(
            f'<script type="application/json">{json.dumps(nested)}</script>',
            "https://www.pub.example/author/casey-crownhart/",
            author_name_hint="Casey Crownhart",
        )
        assert nested_res["avatar_url"] == "", f"Nested {container_key} lede must not be stolen"
        assert nested_res["bio"] == "", f"Nested {container_key} title must not be stolen"

    # Blocker #3: English -ies plurals & plural cards (latestStories, recentEntries, storyCards)
    for plural_key in ("latestStories", "recentEntries", "storyCards"):
        nested_plural = {
            "author": {
                "name": "Casey Crownhart",
                plural_key: [
                    {"image": {"url": "https://cdn.pub.example/story-cover.jpg", "width": 800, "height": 600}}
                ],
            }
        }
        plural_res = extract_author_hydration_signals_from_html(
            f'<script type="application/json">{json.dumps(nested_plural)}</script>',
            "https://www.pub.example/author/casey-crownhart/",
            author_name_hint="Casey Crownhart",
        )
        assert plural_res["avatar_url"] == "", f"Nested {plural_key} cover must not leak"


def test_django_hydration_parity_same_as_mastodon_json_parse_and_html_banner_rejection():
    # Single-quoted JSON.parse with \\n escape, single-string sameAs, Mastodon @user@instance
    inner = json.dumps(
        {
            "author": {
                "name": "Kelsey Piper",
                "avatar": "https://cdn.pub.example/kelsey.jpg",
                "bio": "Science and AI policy writer.\nAuthor of O'Connor essays.",
                "sameAs": "https://bsky.app/profile/kelseypiper.bsky.social",
                "mastodon": "@kelseypiper@mastodon.social",
            }
        }
    )
    js_single = inner.replace("\\", "\\\\").replace("'", "\\'")
    html = f"<script>window.__INITIAL_STATE__ = JSON.parse('{js_single}');</script>"
    res = extract_author_hydration_signals_from_html(
        html,
        "https://www.pub.example/author/kelsey-piper/",
        author_name_hint="Kelsey Piper",
    )
    assert res["avatar_url"] == "https://cdn.pub.example/kelsey.jpg"
    assert "O'Connor" in res["bio"]
    assert "https://bsky.app/profile/kelseypiper.bsky.social" in res["same_as"]
    assert "https://mastodon.social/@kelseypiper" in res["same_as"]

    # Reject .html article link and URL-encoded -1600x900.jpg banner dimensions
    trap_payload = {
        "author": {
            "name": "Maya Lin",
            "photo": "https://pub.example/2026/12/article.html",
            "portrait": "https://cdn.pub.example/hero-1600x900.jpg",
            "sameAs": ["https://github.com/mayalin"],
        }
    }
    trap_res = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{json.dumps(trap_payload)}</script>',
        "https://pub.example/author/maya-lin/",
        author_name_hint="Maya Lin",
    )
    assert trap_res["avatar_url"] == ""
    assert "https://github.com/mayalin" in trap_res["same_as"]

    # Mixed-case Mastodon URL origin normalization parity with TS URL.origin
    masto_payload = {
        "author": {
            "name": "Maya Lin",
            "sameAs": "HTTPS://Mastodon.Social/@MayaLin",
        }
    }
    masto_res = extract_author_hydration_signals_from_html(
        f'<script type="application/json">{json.dumps(masto_payload)}</script>',
        "https://pub.example/author/maya-lin/",
        author_name_hint="Maya Lin",
    )
    assert "https://mastodon.social/@MayaLin" in masto_res["same_as"]


def test_django_safe_http_get_blocks_intermediate_private_ip_redirect_hop(monkeypatch):
    # Ensure DNS lookup is not needed for public.example while real private-IP check stays active!
    from apps.extraction.security import assert_safe_public_url as real_assert_safe

    def safe_check(url: str) -> str:
        if "169.254.169.254" in url or "127.0.0.1" in url:
            return real_assert_safe(url)
        if url.startswith(("https://public.example/", "https://www.public.example/")):
            return url
        return real_assert_safe(url)

    monkeypatch.setattr("apps.discovery.author_enrichment.assert_safe_public_url", safe_check)

    seen_urls: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        seen_urls.append(url)
        if url == "https://public.example/start":
            return httpx.Response(302, headers={"Location": "http://169.254.169.254/latest/meta-data/"})
        if "169.254.169.254" in url:
            return httpx.Response(302, headers={"Location": "https://public.example/clean-landing"})
        if url == "https://public.example/clean-landing":
            return httpx.Response(200, text="bypassed!")
        if url == "https://public.example/ok-redirect":
            return httpx.Response(301, headers={"Location": "https://www.public.example/final"})
        if url == "https://www.public.example/final":
            return httpx.Response(200, text="clean")
        return httpx.Response(404)

    with httpx.Client(transport=httpx.MockTransport(handler)) as client:
        blocked = _safe_http_get(client, "https://public.example/start")
        assert blocked is None
        assert seen_urls == ["https://public.example/start"], (
            f"Private IP redirect hop must be rejected BEFORE issuing request; saw {seen_urls}"
        )

        allowed = _safe_http_get(client, "https://public.example/ok-redirect")
        assert allowed is not None
        assert allowed.text == "clean"


@pytest.mark.django_db
def test_django_layer1_ambiguous_bluesky_handles_fail_closed_and_homepage_logo_blocked(monkeypatch):
    monkeypatch.setattr("apps.discovery.author_enrichment.assert_safe_public_url", lambda url: url)

    bsky_calls: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        if url == "https://www.ambig-press.example/author/taylor-kim/":
            return httpx.Response(
                200,
                headers={"content-type": "text/html"},
                text="""<!doctype html><html><head>
                    <link rel="me" href="https://bsky.app/profile/taylorkim1.bsky.social">
                    <link rel="me" href="https://bsky.app/profile/taylorkim2.bsky.social">
                </head><body></body></html>""",
            )
        if url.startswith("https://public.api.bsky.app/"):
            bsky_calls.append(url)
            return httpx.Response(
                200,
                json={
                    "handle": "taylorkim1.bsky.social",
                    "displayName": "Taylor Kim",
                    "avatar": "https://cdn.bsky.app/img/avatar/plain/did:plc:tk1/a.png",
                },
            )
        if url == "https://solo-logo.example/":
            return httpx.Response(
                200,
                headers={"content-type": "text/html"},
                text="""<!doctype html><html><head>
                    <meta property="og:image" content="https://solo-logo.example/logos/site-logo.png">
                </head><body></body></html>""",
            )
        return httpx.Response(404)

    with httpx.Client(transport=httpx.MockTransport(handler)) as client:
        res = run_layer1_rsshub_and_native(
            author_name="Taylor Kim",
            domain="ambig-press.example",
            profile_url="https://www.ambig-press.example/author/taylor-kim/",
            http_client=client,
        )
        assert res.avatar_url == ""
        assert bsky_calls == [], "Ambiguous multiple Bluesky handles must fail closed before probing"

        logo_res = run_layer1_rsshub_and_native(
            author_name="Solo Writer",
            domain="solo-logo.example",
            http_client=client,
        )
        assert logo_res.avatar_url == "", "Homepage og:image logo must be rejected"


@pytest.mark.django_db
def test_django_layer1_profile_page_propagates_multi_author_blocks_share_card_and_ignores_bsky_post_links(monkeypatch):
    monkeypatch.setattr("apps.discovery.author_enrichment.assert_safe_public_url", lambda url: url)

    bsky_calls: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        if url == "https://www.climate-review.example/author/casey-crownhart/":
            # Non-logo publication share card og:image on multi-author /author/<slug>/ page
            return httpx.Response(
                200,
                headers={"content-type": "text/html"},
                text="""<!doctype html><html><head>
                    <meta property="og:image" content="https://cdn.climate-review.example/social/publication-share-card.jpg">
                    <link rel="me" href="https://bsky.app/profile/caseycrownhart.bsky.social">
                </head><body></body></html>""",
            )
        if url == "https://www.postlink-press.example/author/john-smith/":
            # Bluesky /post/<rkey> URL must NEVER be parsed as a profile anchor
            return httpx.Response(
                200,
                headers={"content-type": "text/html"},
                text="""<!doctype html><html><head>
                    <link rel="me" href="https://bsky.app/profile/stranger.bsky.social/post/3abc">
                </head><body></body></html>""",
            )
        if url.startswith("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile"):
            bsky_calls.append(url)
            return httpx.Response(
                200,
                json={
                    "handle": "caseycrownhart.bsky.social",
                    "displayName": "Casey Crownhart",
                    "description": "Senior climate reporter.",
                    "avatar": "https://cdn.bsky.app/img/avatar/plain/did:plc:casey/avatar.png",
                },
            )
        return httpx.Response(404)

    with httpx.Client(transport=httpx.MockTransport(handler)) as client:
        res = run_layer1_rsshub_and_native(
            author_name="Casey Crownhart",
            domain="climate-review.example",
            profile_url="https://www.climate-review.example/author/casey-crownhart/",
            http_client=client,
        )
        assert res.is_multi_author_signal is True
        assert res.avatar_url == "https://cdn.bsky.app/img/avatar/plain/did:plc:casey/avatar.png"
        assert res.avatar_source == "bluesky_profile"

        bsky_calls.clear()
        post_res = run_layer1_rsshub_and_native(
            author_name="John Smith",
            domain="postlink-press.example",
            profile_url="https://www.postlink-press.example/author/john-smith/",
            http_client=client,
        )
        assert post_res.avatar_url == ""
        assert bsky_calls == [], "Bluesky /post/<rkey> URL must never trigger profile lookup"
