from django.db import migrations, models


class Migration(migrations.Migration):
    dependencies = [
        ("library", "0005_read_progress_state"),
    ]

    operations = [
        migrations.AlterField(
            model_name="canonicalarticle",
            name="source_type",
            field=models.CharField(
                choices=[
                    ("web", "Web Article"),
                    ("x_post", "X Post / Thread"),
                    ("x_article", "X Article"),
                    ("wechat", "WeChat Official Account"),
                    ("youtube", "YouTube Video"),
                    ("podcast", "Podcast Episode"),
                    ("newsletter", "Newsletter"),
                    ("pdf", "PDF"),
                    ("epub", "EPUB"),
                ],
                default="web",
                max_length=24,
            ),
        ),
        migrations.AlterField(
            model_name="libraryitem",
            name="saved_via",
            field=models.CharField(
                choices=[
                    ("manual", "Manual URL Paste"),
                    ("share_extension", "Share Extension"),
                    ("authorized_web", "Authorized Web Capture"),
                    ("rss", "RSS Subscription"),
                    ("newsletter_forwarding", "Newsletter Forwarding"),
                    ("gmail_oauth", "Gmail"),
                    ("browser_extension", "Browser Extension"),
                    ("file_import", "File Import"),
                ],
                default="manual",
                max_length=24,
            ),
        ),
    ]
