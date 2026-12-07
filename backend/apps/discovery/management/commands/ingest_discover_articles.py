import hashlib
from urllib.parse import urlsplit

import httpx
from bs4 import BeautifulSoup
from django.core.management.base import BaseCommand
from django.utils import timezone

from apps.discovery.models import CatalogItem, DiscoverySource, EditorialPick
from apps.extraction.service import ContentExtractionService, canonicalize_url
from apps.library.models import CanonicalArticle

REAL_PUBLIC_URLS: list[tuple[str, list[str], bool]] = [
    ("https://www.oliverburkeman.com/river", ["productivity", "philosophy"], False),
    ("https://paulgraham.com/read.html", ["writing", "thinking"], True),
    ("https://practicaltypography.com/why-typography-matters.html", ["design", "typography"], True),
    ("https://www.joelonsoftware.com/2000/04/06/things-you-should-never-do-part-i/", ["software", "engineering"], False),
    ("https://martinfowler.com/bliki/TechnicalDebt.html", ["software", "architecture"], False),
    ("https://fs.blog/mental-models/", ["thinking", "learning"], False),
    ("https://waitbutwhy.com/2013/10/why-procrastinators-procrastinate.html", ["psychology", "productivity"], False),
]


def _extract_real_og_image(url: str) -> str | None:
    """Fetch only the real og:image / twitter:image declared by the origin page. Never fabricates."""
    try:
        resp = httpx.get(
            url,
            follow_redirects=True,
            timeout=10.0,
            headers={"User-Agent": "ReaderPodBot/1.0 (+https://readerpod.app)"},
        )
        if resp.status_code != 200:
            return None
        soup = BeautifulSoup(resp.text, "html.parser")
        for attr, key in [("property", "og:image"), ("name", "twitter:image")]:
            tag = soup.find("meta", attrs={attr: key})
            if tag and tag.get("content"):
                candidate = str(tag["content"]).strip()
                if candidate.startswith("http://") or candidate.startswith("https://"):
                    return candidate
    except Exception:
        return None
    return None


class Command(BaseCommand):
    help = "Crawl real public web articles over live HTTP and store them in Zone A Discover CatalogItem."

    def handle(self, *args, **options) -> None:
        extractor = ContentExtractionService()
        source, _ = DiscoverySource.objects.get_or_create(
            feed_url="https://readerpod.app/editorial-live-crawler",
            defaults={
                "source_kind": DiscoverySource.SourceKind.EDITORIAL_SEED,
                "name": "ReaderPod Live Public Web Crawler",
                "site_domain": "readerpod.app",
                "default_topics": ["reading", "technology", "design"],
                "is_active": True,
            },
        )

        ingested = 0
        for raw_url, topics, is_classic in REAL_PUBLIC_URLS:
            self.stdout.write(f"Fetching live HTTP: {raw_url} ...")
            try:
                extracted = extractor.extract(raw_url)
            except Exception as exc:
                self.stderr.write(f"  SKIP {raw_url}: extraction failed ({exc})")
                continue

            if not extracted.blocks or extracted.word_count < 80:
                self.stderr.write(f"  SKIP {raw_url}: insufficient extracted text ({extracted.word_count} words)")
                continue

            canonical_url, url_hash = canonicalize_url(extracted.canonical_url)
            if not url_hash:
                url_hash = hashlib.sha256(canonical_url.encode("utf-8")).hexdigest()
            domain = (urlsplit(canonical_url).hostname or "").lower().removeprefix("www.")
            real_og_image = _extract_real_og_image(canonical_url)

            blocks_payload = [
                {
                    "locator_id": b.locator_id,
                    "block_type": b.block_type,
                    "plain_text": b.plain_text.replace("\u00ad", ""),
                    "level": b.level,
                    "media_ref": b.media_ref,
                }
                for b in extracted.blocks
            ]
            summary = next(
                (b["plain_text"][:260] for b in blocks_payload if b["block_type"] == "paragraph" and len(b["plain_text"]) > 40),
                extracted.title,
            )
            authors_list = [
                {"name": a, "slug": a.lower().replace(" ", "-")}
                for a in (extracted.authors or [domain])
            ]
            reading_minutes = max(1, extracted.word_count // 225)

            article, _ = CanonicalArticle.objects.update_or_create(
                url_hash=url_hash,
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                defaults={
                    "source_type": CanonicalArticle.SourceType.WEB,
                    "canonical_url": canonical_url,
                    "source_domain": domain,
                    "title": extracted.title or domain,
                    "authors": extracted.authors or [domain],
                    "published_at": timezone.now(),
                    "detected_language": extracted.detected_language or "en",
                    "access_state": CanonicalArticle.AccessState.PUBLIC_FULL,
                    "content_json": {"blocks": blocks_payload},
                    "word_count": extracted.word_count,
                },
            )

            catalog_item, _ = CatalogItem.objects.update_or_create(
                url_hash=url_hash,
                defaults={
                    "article": article,
                    "source": source,
                    "canonical_url": canonical_url,
                    "title": article.title,
                    "summary": summary,
                    "cover_image_url": real_og_image,
                    "authors": authors_list,
                    "source_name": domain,
                    "source_domain": domain,
                    "detected_language": article.detected_language,
                    "topics": topics,
                    "reading_time_minutes": reading_minutes,
                    "published_at": article.published_at or timezone.now(),
                    "quality_score": 0.92,
                    "is_timeless_classic": is_classic,
                    "is_dead_link": False,
                    "is_suppressed": False,
                    "last_checked_at": timezone.now(),
                },
            )
            EditorialPick.objects.update_or_create(
                catalog_item=catalog_item,
                section_key=EditorialPick.SectionKey.TOP_PICKS,
                defaults={
                    "priority": ingested + 1,
                    "curator_note": topics[0].title() if topics else "Editorial Pick",
                    "is_active": True,
                },
            )
            ingested += 1
            self.stdout.write(
                f"  OK: {article.title} | {extracted.word_count} words | {len(blocks_payload)} blocks | real_og_image={real_og_image}"
            )

        self.stdout.write(self.style.SUCCESS(f"Ingested {ingested} real live-fetched articles into Zone A Discover."))
