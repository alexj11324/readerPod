"""Bounded trusted-Worker preference commands. No external side effects or soft downranking."""

import hashlib
import hmac
import json
import os
import re
from typing import Annotated, Any, Literal
from uuid import UUID, uuid4

from django.db import transaction
from django.http import JsonResponse
from django.utils import timezone
from ninja import Router, Schema
from pydantic import ConfigDict, Field

from apps.accounts.auth import _get_worker_shared_secret, existing_product_owner
from apps.accounts.models import UserProfile
from apps.discovery.models import CatalogItem, UserDiscoveryFeedback
from apps.discovery.paired_rpc import confirmed, verified_mount
from apps.discovery.preference_command_models import (
    DiscoverPreferenceCommand,
    DiscoverPreferenceEpoch,
)
from apps.library.models import CanonicalArticle

router = Router(tags=["discover-preference-command"], auth=None)
POLICY = "owner-preferences-v1"
PATH = "/v1/discover/preferences/commands-v1"
ENABLED_ENV = "READERPOD_DISCOVER_PREFERENCE_COMMANDS_ENABLED"
MAX_BODY = 4096
ZERO = UUID(int=0)
SHA256Hex = Annotated[str, Field(pattern=r"^[0-9a-f]{64}$")]


class Hide(Schema):
    model_config = ConfigDict(extra="forbid")
    action: Literal["hide"]
    url_sha256: SHA256Hex


class Undo(Schema):
    model_config = ConfigDict(extra="forbid")
    action: Literal["undo_hide"]
    url_sha256: SHA256Hex
    hide_command_id: UUID


class Reset(Schema):
    model_config = ConfigDict(extra="forbid")
    action: Literal["reset"]
    scope: Literal["history", "dismissals", "all"]


class PreferenceCommand(Schema):
    model_config = ConfigDict(extra="forbid")
    command_id: UUID
    expected_reset_epoch: UUID
    expected_revision: int = Field(strict=True, ge=0, le=9007199254740991)
    command: Annotated[Hide | Undo | Reset, Field(discriminator="action")]


def _reply(payload: dict, *, status: int = 200) -> JsonResponse:
    return JsonResponse(payload, status=status, headers={"Cache-Control": "private, no-store", "Vary": "Authorization"})


def _verified_subject(request: Any) -> str | None:
    subject = request.headers.get("X-ReaderPod-Api-User-Id", "")
    secret = _get_worker_shared_secret()
    marker = request.headers.get("X-ReaderPod-Preference-Proof-V1", "")
    if (
        not secret or not re.fullmatch(r"[!-~]{1,128}", subject)
        or request.path != PATH or request.META.get("QUERY_STRING")
        or not hmac.compare_digest(request.headers.get("X-Worker-Secret", "").encode(), secret.encode())
        or not re.fullmatch(r"[1-9][0-9]{0,11}\.[a-f0-9]{64}", marker)
    ):
        return None
    stamp, signature = marker.split(".")
    age = int(timezone.now().timestamp()) - int(stamp)
    if age < -5 or age > 60:
        return None
    raw = request.body
    if len(raw) > MAX_BODY or (request.method == "GET" and raw):
        return None
    message = "\n".join([
        "readerpod-preference-command-v1", request.method, PATH, subject, stamp,
        hashlib.sha256(raw).hexdigest(),
    ]).encode()
    if not hmac.compare_digest(signature, hmac.digest(secret.encode(), message, "sha256").hex()):
        return None
    return subject


def _state(user: UserProfile) -> tuple[UUID, int]:
    row = DiscoverPreferenceEpoch.objects.filter(user=user).values_list("reset_epoch", "revision").first()
    return row if row else (ZERO, 0)


def _receipt(row: DiscoverPreferenceCommand, epoch: UUID, revision: int, *, replay: bool) -> dict:
    return {
        "policy": POLICY, "command_id": row.operation_id, "outcome": "replayed" if replay else "applied",
        "applied_revision": row.applied_revision, "applied_reset_epoch": row.applied_reset_epoch,
        "current_revision": revision, "current_reset_epoch": epoch,
    }


class _Refused(Exception):
    def __init__(self, code: str, status: int = 409):
        self.code = code
        self.status = status


@transaction.atomic
def _apply(user: UserProfile, payload: PreferenceCommand) -> dict:
    from apps.discovery.service import (
        _active_discover_base_qs,
        _invalidate_user_snapshots,
        _reset_preference_values,
    )
    from apps.sync.service import lock_change_stream

    command = payload.command
    if payload.command_id.version != 4 or (isinstance(command, Undo) and command.hide_command_id.version != 4):
        raise _Refused("preference_invalid_command", 422)
    intent = hashlib.sha256(json.dumps(
        payload.model_dump(mode="json"), sort_keys=True, separators=(",", ":"),
    ).encode()).hexdigest()
    lock_change_stream(user)
    epoch, revision = _state(user)
    prior = DiscoverPreferenceCommand.objects.filter(user=user, operation_id=payload.command_id).first()
    if prior is not None:
        if prior.intent_sha256 != intent:
            raise _Refused("preference_command_conflict")
        return _receipt(prior, epoch, revision, replay=True)
    if payload.expected_reset_epoch != epoch:
        raise _Refused("preference_epoch_changed")
    if payload.expected_revision != revision or revision >= 9007199254740991:
        raise _Refused("preference_revision_changed")
    if isinstance(command, Reset):
        _reset_preference_values(user, command.scope)
        epoch = uuid4()
    else:
        if isinstance(command, Hide):
            target = _active_discover_base_qs().filter(url_hash=command.url_sha256, article__url_hash=command.url_sha256)
        else:
            target = CatalogItem.objects.filter(
                url_hash=command.url_sha256, article__url_hash=command.url_sha256,
                article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC, article__owner_user__isnull=True,
            )
        ids = list(target.values_list("pk", flat=True)[:2])
        if len(ids) != 1:
            raise _Refused("preference_target_unavailable")
        binding = {
            "user": user, "target_type": UserDiscoveryFeedback.TargetType.ARTICLE, "target_value": str(ids[0]),
        }
        event_at = timezone.now()
        if isinstance(command, Hide):
            UserDiscoveryFeedback.objects.update_or_create(**binding, defaults={
                "feedback_kind": "not_interested", "event_at": event_at, "command_id": payload.command_id,
            })
        elif not UserDiscoveryFeedback.objects.filter(**binding, command_id=command.hide_command_id,
                                                      feedback_kind="not_interested").update(
            feedback_kind="undo_not_interested", event_at=event_at, command_id=payload.command_id, updated_at=event_at,
        ):
            raise _Refused("preference_undo_changed")
        _invalidate_user_snapshots(user)
    revision += 1
    DiscoverPreferenceEpoch.objects.update_or_create(user=user, defaults={"reset_epoch": epoch, "revision": revision})
    row = DiscoverPreferenceCommand.objects.create(
        user=user, operation_id=payload.command_id, intent_sha256=intent, applied_revision=revision,
        applied_reset_epoch=epoch,
    )
    return _receipt(row, epoch, revision, replay=False)


@router.get("/preferences/commands-v1", operation_id="readDiscoverPreferenceCommandsV1")
def read_state(request: Any):
    subject = _verified_subject(request)
    if subject is None:
        return _reply({"code": "preference_access_denied"}, status=403)
    mounted = verified_mount(request)
    if os.environ.get(ENABLED_ENV) != "true":
        return _reply({"code": "preference_commands_unavailable"}, status=503)
    user = existing_product_owner(subject)
    if user is None:
        return _reply({"code": "preference_access_denied"}, status=403)
    epoch, revision = _state(user)
    return confirmed(_reply({"policy": POLICY, "reset_epoch": epoch, "revision": revision}), mounted)


@router.post("/preferences/commands-v1", operation_id="applyDiscoverPreferenceCommandV1")
def apply_command(request: Any):
    subject = _verified_subject(request)
    if subject is None:
        return _reply({"code": "preference_access_denied"}, status=403)
    mounted = verified_mount(request)
    if os.environ.get(ENABLED_ENV) != "true":
        return _reply({"code": "preference_commands_unavailable"}, status=503)
    user = existing_product_owner(subject)
    if user is None:
        return _reply({"code": "preference_access_denied"}, status=403)
    try:
        payload = PreferenceCommand.model_validate_json(request.body)
    except ValueError:
        return _reply({"code": "preference_invalid_command"}, status=422)
    try:
        return confirmed(_reply(_apply(user, payload)), mounted)
    except _Refused as error:
        return confirmed(_reply({"code": error.code}, status=error.status), mounted)
