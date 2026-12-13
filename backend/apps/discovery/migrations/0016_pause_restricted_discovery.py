"""Pause public polling only. Keep personal feeds, articles and withdrawal flags intact."""

from django.db import migrations
from django.utils import timezone

# Frozen snapshot of the December public reading review, independent of future seeds.
DOMAINS = """
apnews.com asia.nikkei.com axios.com barrons.com bloomberg.com businessinsider.com
caixinglobal.com venturebeat.com cnn.com fastcompany.com forbes.com foreignpolicy.com
fortune.com ft.com inc.com latimes.com marketwatch.com newscientist.com newstatesman.com
newyorker.com nymag.com nytimes.com politico.com project-syndicate.org reuters.com
scientificamerican.com scmp.com stratechery.com theatlantic.com theglobeandmail.com
thehindu.com vanityfair.com washingtonpost.com wired.com wsj.com economist.com
hbr.org theinformation.com
""".split()


def pause_sources(apps, schema_editor):
    source = apps.get_model("discovery", "DiscoverySource")
    source.objects.using(schema_editor.connection.alias).filter(
        discovery_method__in=("curated_directory", "edge_discover_v2"),
        site_domain__in=DOMAINS,
        is_active=True,
    ).update(is_active=False, updated_at=timezone.now())


class Migration(migrations.Migration):
    dependencies = [("discovery", "0015_reconcile_author_catalog_provenance")]

    # Reversing a rollout must not inadvertently reactivate operator-paused feeds.
    operations = [migrations.RunPython(pause_sources, migrations.RunPython.noop)]
