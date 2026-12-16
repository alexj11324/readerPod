"""Owner-scoped episode selection shared by Library and both STT transports.

No reader-supplied URL, language override or generation switch proves ownership,
transcript absence, provider availability or an active sharing grant.
"""

from dataclasses import dataclass
from typing import Any

from django.db import transaction

from apps.accounts.models import UserProfile
from apps.audio.model_registry import PINNED_MODELS, AudioModelUnavailable, require_configured_model
from apps.audio.transcript_cache import (
    ConditionalReceipt,
    Snapshot,
    accepted_result,
    conflict,
    unavailable,
)
from apps.audio.tts_providers import FishSTTError
from apps.core.provider_governance import TranscriptAvailabilityState
from apps.extraction.models import TranscriptDocument
from apps.extraction.reader_transcripts import (
    Episode,
    TranscriptIndex,
    current_episode,
    render_generated,
    terminal_transcript_restrictions,
)
from apps.extraction.transcripts import primary_language_subtag
from apps.library.models import LibraryItem
from apps.sync.models import ErasureRequest


# No route is enabled by configuration alone. A first-party policy adapter must
# prove current deployment, source/sharing grant, SKU admission and health.
# Never infer approval from provider credentials or a client consent header.
def admitted_transcriber(user, episode, *, selection=None):
    return None


def publisher_availability(episode) -> TranscriptAvailabilityState:
    # No trusted complete source inventory is persisted on an old catalog row.
    # A missing DB row, an expired link or a provider error is NOT evidence of absence.
    return TranscriptAvailabilityState.UNVERIFIED


@dataclass(frozen=True)
class Presence:
    status: str = "unavailable"
    allowed: bool = False
    transcript: dict | None = None
    recording: bool = False
    selected_keys: tuple[str, ...] = ()


def _model_for(episode, key, revision):
    return require_configured_model(
        key,
        revision=revision,
        operation="stt",
        language=primary_language_subtag(episode.language) or "und",
    )


def _offered_keys(user, episode):
    # An explicit per-use choice must never light up a legacy default route.
    for pin in PINNED_MODELS.values():
        if pin.operation != "stt":
            continue
        try:
            selection = _model_for(episode, pin.key, pin.revision)
        except AudioModelUnavailable:
            continue
        if admitted_transcriber(user, episode, selection=selection) is not None:
            yield selection.key


def require_listener(owner, *, lock: bool):
    users = UserProfile.objects.select_for_update() if lock else UserProfile.objects
    if not users.filter(pk=owner).exists() or ErasureRequest.objects.filter(user_id=owner).exists():
        raise FishSTTError(403, "account_unavailable", "Account unavailable.")


def transcript_presence(user, item) -> Presence:
    if item.user_id != user.pk or not item.permits_full_content:
        return Presence()
    try:
        require_listener(user.pk, lock=False)
        index = TranscriptIndex([item.article], user.pk)
        existing, uncertain = index.resolve(item.article)
        episode = None
        if existing:
            answer = Presence("ready", transcript=existing)
        elif not (episode := current_episode(item)):
            return Presence()
        else:
            try:
                snapshot = ConditionalReceipt(user.pk, episode.work).read()
                if snapshot.status == "ready":
                    answer = Presence(
                        "ready",
                        transcript=render_generated(episode, snapshot.state.result.model_dump()),
                        recording=True,
                    )
                elif snapshot.status != "none":
                    answer = Presence(snapshot.status, recording=True)
                elif (
                    uncertain
                    or publisher_availability(episode) != TranscriptAvailabilityState.NOT_PRESENT
                ):
                    answer = Presence(recording=True)
                else:
                    answer = Presence(
                        "none",
                        allowed=admitted_transcriber(user, episode) is not None,
                        recording=True,
                        selected_keys=tuple(_offered_keys(user, episode)),
                    )
            except FishSTTError:
                # An unavailable transcript store neither grants STT nor revokes a playable original.
                answer = Presence(recording=True)
        require_listener(user.pk, lock=False)
        latest = (
            LibraryItem.readable_by(user).filter(pk=item.pk, article_id=item.article_id).first()
        )
        if (
            not latest
            or not latest.permits_full_content
            or terminal_transcript_restrictions([item.article_id]).exists()
            or (episode and current_episode(latest) != episode)
        ):
            return Presence()
        return answer
    except Exception:
        return Presence()


class EpisodeSession:
    """Keep the expensive call outside database locks. R2 conditional writes fence across instances."""

    def __init__(self, user, payload):
        self.user = user
        self.payload = payload
        self.slot: ConditionalReceipt | None = None
        self.claim: Snapshot | None = None
        self.service: Any = None
        self.episode: Episode | None = None
        self.selection = None

    def _check(self):
        require_listener(self.user.pk, lock=True)
        incoming = self.payload
        if (
            not incoming.library_item_id
            or not incoming.article_id
            or incoming.content_version is None
        ):
            raise conflict("transcript_unverified")
        item = (
            LibraryItem.readable_by(self.user)
            .select_for_update(of=("self", "article"))
            .filter(
                pk=incoming.library_item_id,
                article_id=incoming.article_id,
                article__content_version=incoming.content_version,
            )
            .first()
        )
        if item is None or not item.permits_full_content:
            raise conflict("transcript_changed")
        episode = current_episode(item)
        if (
            not episode
            or episode.media != incoming.audio_url
            or (self.episode and self.episode != episode)
        ):
            raise conflict("transcript_changed")
        index = TranscriptIndex([item.article], self.user.pk)
        existing, uncertain = index.resolve(item.article, include_receipts=False)
        if existing:
            raise conflict("transcript_exists")
        self.episode = episode
        return uncertain

    def _can_generate(self, uncertain):
        if (
            uncertain
            or publisher_availability(self.episode) != TranscriptAvailabilityState.NOT_PRESENT
        ):
            raise conflict("transcript_unverified")
        selection = (self.payload.model_key, self.payload.model_revision)
        if any(value is not None for value in selection) and not all(selection):
            raise conflict("transcript_unverified")
        model = None
        if all(selection):
            try:
                model = _model_for(self.episode, *selection)
            except AudioModelUnavailable:
                raise FishSTTError(
                    503, "STT_GATEWAY_NOT_CONFIGURED", "Transcription unavailable."
                ) from None
        if self.claim and model != self.selection:
            raise conflict("transcript_changed")
        self.selection = model
        provider = admitted_transcriber(self.user, self.episode, selection=model)
        if provider is None:
            raise FishSTTError(503, "STT_GATEWAY_NOT_CONFIGURED", "Transcription unavailable.")
        return provider

    def _index_ready(self, snapshot):
        # R2 is the conditional authority. PG is a discoverable private pointer,
        # not a second commit. An interrupted projection is repaired on POST replay.
        raw = snapshot.state.result.model_dump()
        TranscriptDocument.objects.get_or_create(
            owner_user_id=self.user.pk,
            article_id=self.payload.article_id,
            visibility_zone="private",
            source_kind="stt",
            audio_version_hash=self.episode.work,
            r2_transcript_key=self.slot.key,
            defaults={
                "audio_language": self.episode.language,
                "transcript_language": raw["language"] or self.episode.language,
            },
        )
        return raw

    @transaction.atomic
    def open(self) -> dict | None:
        uncertain = self._check()
        self.slot = ConditionalReceipt(self.user.pk, self.episode.work)
        snapshot = self.slot.read()
        if snapshot.status == "ready":
            return self._index_ready(snapshot)
        if snapshot.status == "processing":
            raise conflict("transcript_processing")
        if snapshot.status != "none":
            raise unavailable()
        # A pointer to an unexpectedly missing receipt is not evidence of absence.
        if TranscriptDocument.objects.filter(
            owner_user_id=self.user.pk,
            article_id=self.payload.article_id,
            r2_transcript_key=self.slot.key,
        ).exists():
            raise unavailable()
        self.service = self._can_generate(uncertain)
        self.claim = self.slot.reserve(snapshot)
        return None

    @transaction.atomic
    def dispatch(self):
        self.service = self._can_generate(self._check())
        self.claim = self.slot.advance(self.claim, "sent")

    @transaction.atomic
    def finish(self, raw: dict) -> dict:
        self._can_generate(self._check())
        verified = accepted_result(raw, self.selection)
        self.claim = self.slot.advance(self.claim, "ready", verified)
        return self._index_ready(self.claim)

    def close(self, error=None):
        if not self.claim or not self.claim.state:
            return
        phase = self.claim.state.phase
        refused = isinstance(error, FishSTTError) and (
            error.status_code in {400, 413, 415, 429} or error.error_code == "invalid_transcript"
        )
        if phase != "reserved" and not (phase == "sent" and refused):
            return
        try:
            with transaction.atomic():
                require_listener(self.user.pk, lock=True)
                self.claim = self.slot.advance(self.claim, "failed")
        except Exception:
            # Never delete a newer winner. Treat a lost ACK as uncertain until a fresh read.
            return
