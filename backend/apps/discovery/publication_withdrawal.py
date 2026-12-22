"""Explicit Django Admin withdrawals from the official Discover publication."""

import json
import re

from django.conf import settings

from apps.discovery.models import CatalogItem, DiscoverySource
from apps.discovery.public_metadata import adapter_for_source, directory_feed_key
from apps.discovery.registry import normalize_domain
from apps.library.models import CanonicalArticle
from apps.library.storage import compute_sha256_text, content_store, is_storage_read_error

_PUBLICATION = "discover/publication/v1/current.json"


class WithdrawalUnavailable(Exception):
    """A publication change could not be confirmed. Abort the associated admin edit."""


def _feed_digests(source: DiscoverySource) -> set[str]:
    # Match the Worker's sourceStateDigest, including its pinned publication-index adapter.
    feed = directory_feed_key(source.feed_url)
    domain = normalize_domain(source.site_domain)
    if not feed or not domain:
        return set()
    return {
        compute_sha256_text(json.dumps([feed, domain, adapter], ensure_ascii=False, separators=(",", ":")))
        for adapter in (adapter_for_source(source), "publication_index")
    }


def withdraw_publication(target: CatalogItem | DiscoverySource) -> None:
    # 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
    if not content_store.is_r2_enabled:
        raise WithdrawalUnavailable
    if isinstance(target, CatalogItem):
        article = target.article
        if (
            target.content_kind != CatalogItem.ContentKind.ARTICLE
            or article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC
            or article.owner_user_id or article.canonical_url != target.canonical_url
            or article.url_hash != target.url_hash or target.url_hash != compute_sha256_text(target.canonical_url)
        ):
            raise WithdrawalUnavailable
    else:
        feeds = _feed_digests(target)

    def matches(row):
        if row.get("content_kind") != "article":
            return False
        if isinstance(target, CatalogItem):
            return row.get("canonical_url") == target.canonical_url
        if row.get("catalog_source_id"):
            return row["catalog_source_id"] == str(target.pk)
        return row.get("daily_feed_key") in feeds

    location = {"Bucket": settings.CLOUDFLARE_R2_BUCKET, "Key": _PUBLICATION}
    try:
        client = content_store._client()
        current = client.get_object(**location)
        etag = current.get("ETag")
        release = json.loads(current["Body"].read())
        if (
            not isinstance(etag, str) or not re.fullmatch(r'"[^"\s,]+"', etag)
            or not isinstance(release, dict) or release.get("automated") is not True
            or not isinstance(release.get("items"), list)
            or release.get("item_count") != len(release["items"])
        ):
            raise WithdrawalUnavailable
        prior = release.get("withdrawn_article_digests", [])
        if not isinstance(prior, list) or any(
            not isinstance(key, str) or not re.fullmatch("[0-9a-f]{64}", key) for key in prior
        ):
            raise WithdrawalUnavailable
        removed = set(prior)
        remaining = []
        for row in release["items"]:
            if not isinstance(row, dict) or not isinstance(row.get("canonical_url"), str) or not row["canonical_url"]:
                raise WithdrawalUnavailable
            if matches(row):
                removed.add(compute_sha256_text(row["canonical_url"]))
            else:
                remaining.append(row)
        if len(remaining) == len(release["items"]):
            return
        release.update(items=remaining, item_count=len(remaining), withdrawn_article_digests=sorted(removed))
        client.put_object(
            **location, IfMatch=etag, ContentType="application/json",
            Body=json.dumps(release, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode(),
        )
    except Exception as exc:
        if not is_storage_read_error(exc):
            raise
        raise WithdrawalUnavailable from exc
