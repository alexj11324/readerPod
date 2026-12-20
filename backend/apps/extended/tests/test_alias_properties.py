from random import Random

import pytest

from apps.extended.models import NewsletterAlias
from apps.extended.service import (
    ForwardingInboxAccessError,
    disable_newsletter_alias,
    resolve_owned_forwarding_alias,
    rotate_newsletter_alias,
)


@pytest.mark.parametrize("seed", range(5))
def test_only_current_owner_can_read_after_arbitrary_alias_changes(ext_users, seed, settings):
    """#450, #461. Reads never provision a replacement or revive historical mail."""
    domain = ["mail.getreaderpod.app", "mail.example.org"][seed % 2]
    settings.READERPOD_NEWSLETTER_DOMAIN = f" {domain.upper()} "
    rng = Random(seed)
    history = []
    active = {}
    for name in ["alice", "bob", *rng.choices(list(ext_users), k=14)]:
        user = ext_users[name]
        if name in active and rng.randrange(3) == 0:
            disable_newsletter_alias(user)
            del active[name]
        else:
            alias = rotate_newsletter_alias(user)
            assert alias.domain == domain
            active[name] = alias.pk
            history.append(alias)

        for caller, account in ext_users.items():
            for target in history:
                address = f"{target.local_part}@{target.domain}"
                if target.pk == active.get(caller):
                    assert (
                        resolve_owned_forwarding_alias(user=account, requested_alias=address)
                        == target
                    )
                else:
                    with pytest.raises(ForwardingInboxAccessError):
                        resolve_owned_forwarding_alias(user=account, requested_alias=address)
        assert NewsletterAlias.objects.count() == len(history)
