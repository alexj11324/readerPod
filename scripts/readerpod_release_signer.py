"""Ephemeral, in-memory signer for the protected ordered release job. No CLI or network."""
from dataclasses import dataclass, field
import re
import secrets
import time
from typing import Callable

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

_HEX40 = re.compile(r"[0-9a-f]{40}")
_HEX64 = re.compile(r"[0-9a-f]{64}")
_WORKER = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
_HOST = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}")
_ROUTE = "/v1/ops/release-ready"


OPERATOR_USER_AGENT = "ReaderPod-Release-Verification/1.0"


@dataclass
class ReleaseSigner:
    host: str
    django_source: str
    artifact: str
    timeout_seconds: int = 1200
    clock: Callable[[], float] = field(default=time.time, repr=False)
    _key: Ed25519PrivateKey | None = field(init=False, default=None, repr=False)
    _expires: int = field(init=False, default=0, repr=False)

    def __enter__(self):
        if self._expires or not _HOST.fullmatch(self.host) or not _HEX40.fullmatch(self.django_source):
            raise ValueError("invalid release probe scope")
        if not _HEX64.fullmatch(self.artifact) or not 1 <= self.timeout_seconds <= 1800:
            raise ValueError("invalid release probe lifetime or artifact")
        self._key = Ed25519PrivateKey.generate()
        self._expires = int(self.clock()) + self.timeout_seconds
        return self

    def __exit__(self, *exc):
        # Key is never serialized or written to disk. End this runner process
        # after any phase failure; do not reuse the signer on a later run.
        self._key = None

    def worker_bindings(self, phase: str) -> dict[str, str]:
        if self._key is None or phase not in ("W0-D", "W-D") or int(self.clock()) >= self._expires:
            raise RuntimeError("release probe signer's scope is closed")
        key = self._key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
        return {
            "RELEASE_VERIFY_HOST": self.host,
            "RELEASE_VERIFY_PUBLIC_KEY": key.hex(),
            "RELEASE_VERIFY_EXPIRES_AT": str(self._expires),
            "RELEASE_VERIFY_PHASE": phase,
            "RELEASE_VERIFY_DJANGO_SOURCE": self.django_source,
            "RELEASE_EXPECTED_DJANGO_ARTIFACT": self.artifact,
        }

    def next_request(self, phase: str, worker_version: str, *, nonce: str | None = None,
                     purpose: str = "proof") -> tuple[str, str, str]:
        if self._key is None or phase not in ("W0-D", "W-D") or not _WORKER.fullmatch(worker_version):
            raise RuntimeError("release probe signer's scope is closed")
        iat = int(self.clock())
        exp = min(iat + 30, self._expires)
        if exp <= iat:
            raise RuntimeError("release probe signer has expired")
        nonce = secrets.token_hex(16) if nonce is None else nonce
        if re.fullmatch(r"[0-9a-f]{32}", nonce) is None:
            raise ValueError("invalid release nonce")
        if purpose not in ("proof", "ready", "native-proof") or (purpose != "proof" and phase != "W-D"):
            raise ValueError("invalid release ticket purpose")
        domain = "readerpod-release-ticket-v1" if purpose == "proof" else f"readerpod-release-{purpose}-ticket-v1"
        body = "\n".join((
            domain, "GET", self.host, _ROUTE, phase, self.django_source,
            self.artifact, worker_version, nonce, str(iat), str(exp),
        )).encode("ascii")
        signature = self._key.sign(body).hex()
        return f"https://{self.host}{_ROUTE}?nonce={nonce}", nonce, f"{iat}.{exp}.{signature}"
