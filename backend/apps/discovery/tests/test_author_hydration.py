"""Permanent regression tests for generic SPA hydration JSON & corroborated social avatar extraction (Django parity)."""

from __future__ import annotations

import json
from pathlib import Path

import httpx
import pytest

from apps.discovery.author_enrichment import _extract_html_signals, run_layer1_rsshub_and_native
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
    ):
        assert forbidden not in src, f"Hardcoded domain {forbidden} found in author_hydration.py"
