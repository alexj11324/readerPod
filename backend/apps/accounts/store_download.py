"""Apple-signed *app download*, not an in-app purchase and never an account identifier."""

from functools import lru_cache
from pathlib import Path

from appstoreserverlibrary.models.Environment import Environment
from appstoreserverlibrary.signed_data_verifier import (
    SignedDataVerifier,
    VerificationException,
    VerificationStatus,
)


@lru_cache(maxsize=1)
def _verifier() -> SignedDataVerifier:
    # Public Apple Root CA G3, SHA-256 63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179.
    root = Path(__file__).with_name("apple-root-g3.cer").read_bytes()
    return SignedDataVerifier([root], True, Environment.PRODUCTION, "app.readerpod.ios", 6844244508)


def production_readerpod_download(signed_app_transaction: str) -> bool | None:
    if not 0 < len(signed_app_transaction) <= 24576:
        return False
    try:
        _verifier().verify_and_decode_app_transaction(signed_app_transaction)
        return True
    except VerificationException as exc:
        if exc.status == VerificationStatus.RETRYABLE_VERIFICATION_FAILURE:
            return None
        return False
