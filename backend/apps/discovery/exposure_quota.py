"""Final Discover output ceilings, not ranking or membership."""

import hashlib
import re
from dataclasses import dataclass
from datetime import UTC, datetime, time, timedelta

from django.db import models, transaction
from django.db.models.fields.json import KeyTransform
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.discovery.models import DiscoverRecommendationSnapshot, DiscoverySource
from apps.discovery.public_metadata import publisher_domain

_POLICY = "discover-exposure-1"
_TAG = re.compile(r"[0-9a-f]{32}")
_BLOCK = 20
_DAILY_MAX = 2
# This is the owner's one named exception, not a publisher grant or rank boost.
_REUTERS = "reuters.com"


@dataclass(frozen=True)
class ExposureCard:
    work: str
    publisher: str


class _MergeJSON(models.Func):
    """Update only the bounded set of actually authorized exposure changes."""

    template = "(%(expressions)s)"
    arg_joiner = " || "
    output_field = models.JSONField()


def publisher_key(domain: str) -> str:
    return hashlib.sha256(f"discover-publisher:{domain or 'unknown'}".encode()).hexdigest()[:32]


def _known_regular(domains: set[str]) -> set[str]:
    # Classification comes from the existing directory, not feed transport,
    # a label on a card, an outlet's size or a guessed paywall exemption.
    hosts = domains | {f"www.{host}" for host in domains}
    categories: dict[str, set[str]] = {}
    if hosts:
        rows = DiscoverySource.objects.filter(
            site_domain__in=hosts, is_active=True, is_withdrawn=False,
        ).values_list("site_domain", "source_category")
        for host, category in rows:
            categories.setdefault(publisher_domain(host), set()).add(category)
    return {host for host, observed in categories.items()
            if observed == {DiscoverySource.SourceCategory.TRADITIONAL_MEDIA}}


def _current_scope(reader, day: str, current: datetime, keys: list[str]):
    scope = f"user:{reader.pk}:discover-exposure"
    tomorrow = datetime.combine(current.date(), time.min, UTC) + timedelta(days=1)
    DiscoverRecommendationSnapshot.objects.bulk_create(
        [DiscoverRecommendationSnapshot(
            user=reader, snapshot_scope_key=scope, policy_version=_POLICY, catalog_version=day,
            ranking_engine="exposure_only",
            expires_at=tomorrow,
        )], ignore_conflicts=True,
    )
    previous = (
        DiscoverRecommendationSnapshot.objects.select_for_update()
        .filter(
            user=reader, snapshot_scope_key=scope, policy_version=_POLICY, ranking_engine="exposure_only",
        )
        .annotate(**{f"publisher_{i}": KeyTransform(key, "payload_json") for i, key in enumerate(keys)})
        .values_list("pk", "catalog_version", "expires_at", *(f"publisher_{i}" for i in range(len(keys))))
        .first()
    )
    if previous is None:
        return None
    pk, prior_day, expires_at, *used = previous
    if prior_day > day or (prior_day == day and expires_at <= current):
        return None
    if prior_day < day:
        # One row per account, not a retained read ledger. Cross-midnight
        # contenders share the same lock and cannot restore yesterday.
        DiscoverRecommendationSnapshot.objects.filter(pk=pk).update(
            catalog_version=day, expires_at=tomorrow, payload_json={},
        )
        return pk, dict.fromkeys(keys, frozenset())
    result = {}
    for key, entry in zip(keys, used, strict=True):
        if entry is None:
            result[key] = set()
            continue
        if not isinstance(entry, list) or len(entry) > _DAILY_MAX or any(
            not isinstance(work, str) or not _TAG.fullmatch(work) for work in entry
        ) or len(set(entry)) != len(entry):
            return None
        result[key] = set(entry)
    return pk, result


@transaction.atomic
def check_final_recommendations(
    reader: UserProfile,
    day: str,
    cards: list[ExposureCard],
    previous_tail: list[str],
    *,
    now: datetime | None = None,
    carry_offers: tuple[ExposureCard, ...] = (),
) -> dict | None:
    """A single order-preserving filter over the cards already chosen by Edge.

    Same-owner retries of the same work do not consume a second distinct
    slot. No exposure is reserved without a strictly compliant final output.
    """
    current = (now or timezone.now()).astimezone(UTC)
    if reader is None or day != current.date().isoformat():
        return None
    if (len(cards) > 96 or len(carry_offers) > 96 or len(previous_tail) >= _BLOCK or
            not all(_TAG.fullmatch(key) for key in previous_tail)):
        raise ValueError("Invalid exposure window")
    for group in (cards, carry_offers):
        unique = set()
        for card in group:
            if not _TAG.fullmatch(card.work) or card.work in unique or (
                card.publisher and card.publisher != publisher_domain(card.publisher)
            ):
                raise ValueError("Invalid exposure witness")
            unique.add(card.work)
    if len(cards) < _BLOCK and not carry_offers:
        return {"selected": [], "tail": previous_tail}

    offered = (*cards, *carry_offers)
    distinct = {card.publisher for card in offered if card.publisher and card.publisher != _REUTERS}
    keys = {card.publisher: publisher_key(card.publisher) for card in offered}
    ordinary = _known_regular(distinct)
    # Unknown and conflicting classification cannot be used to escape the
    # stricter daily budget, or to create multiple publisher identities.
    daily = sorted({key for domain, key in keys.items() if domain not in ordinary and domain != _REUTERS})
    locked = _current_scope(reader, day, current, daily) if daily else (None, {})
    if locked is None:
        return None
    pk, usage = locked

    def reply(accepted: list[int], tail: list[str], used: dict) -> dict:
        result = {"selected": accepted, "tail": tail}
        if carry_offers:
            held = []
            for offer in carry_offers:
                already = used.get(keys[offer.publisher], ())
                if len(already) >= _DAILY_MAX and offer.work not in already:
                    held.append(offer.work)
            result["quota_held"] = held
        return result

    # The proposed list is only an upper bound. Shrinking it can tighten a
    # percentage (e.g. 3/60 -> 3/59). Re-run the same ordered filter only when
    # a final count violates its actual denominator. Each iteration reduces a
    # small integer ceiling; no additional SQL or entry leaves the ranked pool.
    denominator = len(cards)
    while denominator >= _BLOCK:
        pending = {key: set(values) for key, values in usage.items()}
        counts: dict[str, int] = {}
        recent = list(previous_tail)
        accepted: list[int] = []
        for i, card in enumerate(cards):
            key = keys[card.publisher]
            ceiling = 2 if card.publisher == _REUTERS else 1
            if recent.count(key) >= ceiling or counts.get(key, 0) >= denominator * ceiling // _BLOCK:
                continue
            if key in pending:
                works = pending[key]
                if card.work not in works and len(works) >= _DAILY_MAX:
                    continue
                works.add(card.work)
            counts[key] = counts.get(key, 0) + 1
            recent.append(key)
            if len(recent) == _BLOCK:
                recent.pop(0)
            accepted.append(i)
        delivered = len(accepted)
        if delivered < _BLOCK:
            return reply([], previous_tail, usage)
        if all(counts.get(key, 0) <= delivered * (2 if domain == _REUTERS else 1) // _BLOCK
               for domain, key in keys.items()):
            break
        denominator = delivered
    else:
        return reply([], previous_tail, usage)
    saved = {key: sorted(values) for key, values in pending.items() if values != usage[key]}
    if saved:
        DiscoverRecommendationSnapshot.objects.filter(pk=pk).update(
            payload_json=_MergeJSON(models.F("payload_json"), models.Value(saved, output_field=models.JSONField())),
        )
    return reply(accepted, recent, pending)
