from unittest.mock import patch

import pytest
from appstoreserverlibrary.signed_data_verifier import VerificationException, VerificationStatus
from django.test import override_settings

from apps.accounts.store_download import _verifier, production_readerpod_download


def test_apple_verifier_uses_production_readerpod_identity_and_rejects_non_receipts():
    verifier = _verifier()
    assert verifier._bundle_id == "app.readerpod.ios"
    assert verifier._app_apple_id == 6844244508
    assert verifier._environment.value == "Production"
    assert production_readerpod_download("this is not a signed App Store download") is False


@pytest.mark.parametrize(
    "error, status",
    [
        (None, 204),
        (VerificationStatus.INVALID_ENVIRONMENT, 403),
        (VerificationStatus.INVALID_APP_IDENTIFIER, 403),
        (VerificationStatus.RETRYABLE_VERIFICATION_FAILURE, 503),
    ],
)
@override_settings(WORKER_SHARED_SECRET="internal-test-only")
def test_internal_install_check_never_grants_a_customer_and_distinguishes_outage(
    client, error, status
):
    url = "/v1/internal/accounts/store-download"
    body = {"signed_app_transaction": "test-only-opaque-proof"}
    with patch.object(_verifier(), "verify_and_decode_app_transaction") as verify:
        if error:
            verify.side_effect = VerificationException(error)
        assert client.post(url, body, content_type="application/json").status_code == 401
        verify.assert_not_called()
        response = client.post(
            url, body, content_type="application/json", HTTP_X_WORKER_SECRET="internal-test-only"
        )
        assert response.status_code == status
        assert not response.content
        assert response["Cache-Control"] == "private, no-store"
        verify.assert_called_once_with(body["signed_app_transaction"])
