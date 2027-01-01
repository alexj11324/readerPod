"""Publish one reviewed correction without recrawling or renumbering other content."""

from collections import Counter
from pathlib import Path
from uuid import UUID

from django.conf import settings
from django.core.management.base import BaseCommand, CommandError
from django.db import connection, transaction
from django.db.models import Q

from apps.accounts.models import UserProfile
from apps.audio.models import Highlight
from apps.extraction.markdown_content import parse_markdown_to_canonical_document
from apps.library.import_processing import (
    has_readable_text_blocks,
    stored_body_matches_article_edition,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo
from apps.sync.service import (
    ARTICLE_CORRECTION_ORIGIN,
    append_library_item_change,
    public_correction_article_allowed,
    public_correction_holder,
)


def preserve_anchors(article, previous, reviewed):
    # Pin unchanged, unambiguous content to its installed locator, not to its old position.
    def identity(block):
        return block["block_type"], block["plain_text"], block.get("media_ref")

    before = previous["blocks"]
    after = reviewed["blocks"]
    old_by_identity = {identity(block): block["locator_id"] for block in before}
    old_counts = Counter(map(identity, before))
    new_counts = Counter(map(identity, after))
    old_at_locator = {block["locator_id"]: identity(block) for block in before}
    retained = set()
    for block, item in zip(after, reviewed["sidecar"]["blocks"], strict=True):
        key = identity(block)
        locator = block["locator_id"]
        if old_at_locator.get(locator) == key:
            retained.add(locator)
        elif old_counts.get(key) == new_counts.get(key) == 1:
            item["locator_id"] = old_by_identity[key]
            retained.add(item["locator_id"])

    aliases = {
        old: target for old, target in (previous.get("locator_aliases") or {}).items()
        if target in retained
    }
    reviewed["sidecar"]["locator_aliases"] = aliases
    removed = set(old_at_locator) - retained
    removed.update(set(previous.get("locator_aliases") or {}) - set(aliases))
    if removed and (
        LibraryItem.objects.filter(article=article, progress_locator_id__in=removed).exists()
        or Highlight.objects.filter(article=article, deleted_at__isnull=True).filter(
            Q(start_locator_id__in=removed) | Q(end_locator_id__in=removed)
        ).exists()
    ):
        raise CommandError("Correction would change an existing reading or annotation anchor.")


class Command(BaseCommand):
    help = "Inspect a reviewed public web article correction; --apply uses the existing change process."

    def add_arguments(self, parser):
        parser.add_argument("article_id", type=UUID)
        parser.add_argument("expected_version", type=int)
        parser.add_argument("markdown_file", type=Path)
        parser.add_argument("--apply", action="store_true")

    def handle(self, article_id, expected_version, markdown_file, apply, **options):
        try:
            reviewed = markdown_file.read_text(encoding="utf-8")
        except (OSError, UnicodeError) as exc:
            raise CommandError("Could not read the reviewed UTF-8 Markdown file.") from exc
        document = parse_markdown_to_canonical_document(reviewed)
        if not has_readable_text_blocks(document["blocks"]):
            raise CommandError("The reviewed correction must contain readable content.")
        if not settings.CONTENT_WRITE_MARKDOWN:
            raise CommandError("Corrections require versioned Markdown storage and readback.")
        if apply and connection.vendor == "postgresql" and not article_content_repo.store.is_r2_enabled:
            raise CommandError("A PostgreSQL correction must write to the configured R2 store.")

        # All normal sync writers acquire the owner stream before item locks.
        # Snapshot potential holders before the transaction, lock their streams
        # in stable order, and never acquire a new stream after locking article.
        holder_ids = (
            set(LibraryItem.objects.filter(article_id=article_id).values_list("user_id", flat=True))
            if apply else set()
        )
        with transaction.atomic():
            locked_owner_ids = set()
            if apply and holder_ids:
                locked_owner_ids = set(
                    UserProfile.objects.select_for_update(no_key=True).filter(pk__in=holder_ids)
                    .order_by("pk").values_list("pk", flat=True)
                )
            matching = CanonicalArticle.objects.filter(
                id=article_id,
                source_type=CanonicalArticle.SourceType.WEB,
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                owner_user__isnull=True,
                access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
            )
            article = (matching.select_for_update() if apply else matching).first()
            if article is None or article.content_version != expected_version:
                raise CommandError("Expected version of the public web article is no longer current.")
            holders: list[LibraryItem] = []
            if apply:
                holders = list(
                    LibraryItem.objects.select_for_update().filter(article_id=article.pk)
                    .order_by("user_id", "pk")
                )
                if not {item.user_id for item in holders}.issubset(locked_owner_ids):
                    raise CommandError("Article holders changed; rerun the reviewed correction after reacquiring owner streams.")
            previous = article_content_repo.read_article_content(article, prefer_markdown=True)
            if previous is None or not stored_body_matches_article_edition(article, previous):
                raise CommandError("The previous stored body does not match the current article version.")
            if previous["content_sha256"] == document["content_sha256"]:
                self.stdout.write("No change: the reviewed body is already current.")
                return
            preserve_anchors(article, previous, document)
            if not apply:
                self.stdout.write(f"Dry run: article {article.id} v{expected_version} → v{expected_version + 1}")
                return

            if not public_correction_article_allowed(article):
                raise CommandError("The public edition is no longer eligible for correction publication.")
            article.content_version += 1
            article_content_repo.write_article_content(
                article, markdown_body=document["markdown_body"], sidecar=document["sidecar"], save_article=False
            )
            article.save(update_fields=[
                "content_version", "r2_content_key", "content_json", "content_format",
                "r2_markdown_key", "r2_sidecar_key", "content_sha256", "updated_at",
            ])
            for item in holders:
                if not public_correction_holder(item):
                    continue
                item.article = article
                append_library_item_change(
                    item, origin_device_id=ARTICLE_CORRECTION_ORIGIN,
                    approved_article_version=article.content_version,
                )
            self.stdout.write(f"Published article {article.id} v{article.content_version}.")
