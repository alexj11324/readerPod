"""Publish one reviewed correction without recrawling or renumbering other content."""

from pathlib import Path
from uuid import UUID

from django.core.management.base import BaseCommand, CommandError
from django.db import connection, transaction

from apps.extraction.markdown_content import parse_markdown_to_canonical_document
from apps.library.import_processing import has_readable_text_blocks
from apps.library.models import CanonicalArticle
from apps.library.storage import article_content_repo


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
        if apply and connection.vendor == "postgresql" and not article_content_repo.store.is_r2_enabled:
            raise CommandError("A PostgreSQL correction must write to the configured R2 store.")

        with transaction.atomic():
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
            if article.content_sha256 == document["content_sha256"]:
                self.stdout.write("No change: the reviewed body is already current.")
                return
            if not apply:
                self.stdout.write(f"Dry run: article {article.id} v{expected_version} → v{expected_version + 1}")
                return

            article.content_version += 1
            article_content_repo.write_article_content(
                article, markdown_body=document["markdown_body"], save_article=False
            )
            article.save(update_fields=[
                "content_version", "r2_content_key", "content_json", "content_format",
                "r2_markdown_key", "r2_sidecar_key", "content_sha256", "updated_at",
            ])
            self.stdout.write(f"Published article {article.id} v{article.content_version}.")
