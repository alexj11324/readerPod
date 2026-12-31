"""Run the reviewed release as one process so its diagnostic signer never leaves RAM."""
from contextlib import contextmanager
from datetime import UTC, datetime
from enum import StrEnum
from pathlib import Path
import argparse
import errno
import importlib.util
import json
import os
import re
import secrets
import signal
import socket
import ssl
import subprocess
import tempfile
import time
import urllib.error
import urllib.request

import readerpod_current_capability as current_capability
import readerpod_release_custody as custody
from readerpod_release_signer import ReleaseSigner, OPERATOR_USER_AGENT

def load_gate():
    spec = importlib.util.spec_from_file_location("ordered", Path(__file__).with_name("readerpod-ordered-cloudflare-rollout.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

def need(ok, message):
    if not ok:
        raise RuntimeError(message)

def require_incumbent_clerk_pair(actor_vars):
    # Custody and render checks bind the same incumbent configuration; this
    # check validates its shape, not a different issuer or a transition.
    issuer = actor_vars.get("CLERK_ISSUER")
    jwks = actor_vars.get("CLERK_JWKS_URL")
    need(isinstance(issuer, str)
         and re.fullmatch(r"https://[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+", issuer)
         and jwks == issuer + "/.well-known/jwks.json",
         "release must preserve one canonical incumbent Clerk issuer and its JWKS")


class Reason(StrEnum):
    FAILED = "operation_failed"
    TIMEOUT = "timeout"
    DEADLINE = "proof_deadline_exhausted"
    TLS = "tls_identity_or_protocol_failure"
    NETWORK = "network_unavailable"
    JSON = "invalid_json"
    SHAPE = "invalid_shape"
    SCOPE = "scope_mismatch"
    POSITION = "serving_position_mismatch"
    COMPETING = "competing_rollout"
    RECEIPT = "invalid_control_receipt"
    UNCHANGED = "rollback_not_owned"
    EDGE_ARRIVAL = "candidate_edge_version_unconfirmed"
    DJANGO_HTTP = "candidate_django_http_unconfirmed"
    PROBE_PRIVATE = "proof_not_private"
    PROBE_401 = "proof_http_401"
    PROBE_403 = "proof_http_403"
    PROBE_404 = "proof_http_404"
    PROBE_409 = "proof_http_409"
    PROBE_429 = "proof_http_429"
    PROBE_503 = "proof_http_503"
    PROBE_EDGE_TRANSIENT = "proof_http_edge_transient"
    PROBE_5XX = "proof_http_5xx"
    PROBE_HTTP = "proof_http_other"
    PROBE_NONCE = "proof_nonce_mismatch"
    PROBE_PAIR = "proof_artifact_schema_or_nonce_mismatch"
    FLEET = "running_digest_not_proven"
    WRANGLER = "wrangler_operation_failed"


class ReleaseStepError(RuntimeError):
    def __init__(self, reason: Reason, latest: Reason | None = None):
        self.reason, self.latest = reason, latest
        super().__init__(reason.value)


def step_need(condition, reason):
    if not condition:
        raise ReleaseStepError(reason)


TRANSIENT_NETWORK_ERRNO = frozenset({
    errno.ECONNRESET, errno.ECONNREFUSED, errno.ENETUNREACH, errno.EHOSTUNREACH, errno.ENETDOWN,
})


def network_reason(error):
    if isinstance(error, ssl.SSLError):
        return Reason.TLS
    if isinstance(error, TimeoutError):
        return Reason.TIMEOUT
    if isinstance(error, (ConnectionResetError, ConnectionRefusedError)):
        return Reason.NETWORK
    if isinstance(error, socket.gaierror):
        return Reason.NETWORK if error.errno == socket.EAI_AGAIN else Reason.FAILED
    if isinstance(error, OSError) and error.errno in TRANSIENT_NETWORK_ERRNO:
        return Reason.NETWORK
    return Reason.FAILED


def safe_reason(error):
    if isinstance(error, current_capability.RolloutOwnershipError):
        return Reason.COMPETING
    if isinstance(error, ReleaseStepError):
        return error.reason
    if isinstance(error, (TimeoutError, subprocess.TimeoutExpired)):
        return Reason.TIMEOUT
    if isinstance(error, urllib.error.URLError):
        return network_reason(error.reason)
    if isinstance(error, OSError):
        return network_reason(error)
    if isinstance(error, json.JSONDecodeError):
        return Reason.JSON
    if isinstance(error, (KeyError, TypeError)):
        return Reason.SHAPE
    # Static literals emitted by the in-repository gate; never use the matched text as output.
    if type(error) is ValueError and error.args:
        return {
            "nonce/protocol/actual Django build/schema mismatch": Reason.PROBE_PAIR,
            "container fleet not yet converged or no running digest proof": Reason.FLEET,
            "running image identity unverified": Reason.FLEET,
            "unexpected Worker carries traffic": Reason.POSITION,
            "unexpected configured Container digest": Reason.POSITION,
        }.get(error.args[0], Reason.FAILED) if isinstance(error.args[0], str) else Reason.FAILED
    return Reason.FAILED


def proof_http(status):
    return {
        401: Reason.PROBE_401, 403: Reason.PROBE_403, 404: Reason.PROBE_404,
        409: Reason.PROBE_409, 429: Reason.PROBE_429, 503: Reason.PROBE_503,
        **dict.fromkeys((502, 504, 522, 523, 524), Reason.PROBE_EDGE_TRANSIENT),
    }.get(status, Reason.PROBE_5XX if 500 <= status <= 599 else Reason.PROBE_HTTP)


class Stage(StrEnum):
    INITIALIZE = "initialize_controller"
    PREFLIGHT = "protected_preflight"
    INCUMBENT = "incumbent_position"
    SIGNER = "initialize_signer"
    RENDER = "render_candidate"
    UPLOAD = "upload_candidate_worker"
    PRE_CONTAINER = "pre_container_position"
    APPLY = "apply_django"
    CONVERGE = "converge_django"
    DJANGO_HTTP = "await_django_http"
    PRE_ACTIVATE = "pre_worker_position"
    ACTIVATE = "activate_worker"
    ACTIVE = "verify_serving_position"
    PAIR = "verify_signed_pair"
    SNAPSHOT = "rollback_snapshot"
    RESTORE_WORKER = "restore_worker"
    CHECK_WORKER = "verify_restored_worker"
    RESTORE_IMAGE = "restore_django"
    WAIT_IMAGE = "converge_restored_django"
    CHECK_IMAGE = "verify_restored_position"
    DEEP = "prove_restored_deep_readiness"


def direct_failure(stage, first, latest=None, rollback="not_needed"):
    final = f" latest_reason={latest.value}" if latest is not None else ""
    return DirectReleaseHold(
        f"direct release held; stage={stage.value} reason={first.value}{final} "
        f"rollback={rollback}; no schema mutation was attempted"
    )


class SignedRouteNotFound(ReleaseStepError):
    """Only the signed GET, never a provider or verification error."""


def signed_proof(signer, phase, worker, nonce, gate, *, budget=None, purpose=None, http_seconds=None):
    options = {"purpose": purpose} if purpose else {}
    url, checked, ticket = signer.next_request(phase, worker, nonce=nonce, **options)
    step_need(checked == nonce, Reason.PROBE_NONCE)
    headers = {"X-ReaderPod-Release-Ticket": ticket, "User-Agent": OPERATOR_USER_AGENT, "Accept": "application/json"}
    if purpose:
        headers["X-ReaderPod-Release-Purpose"] = purpose
    request = urllib.request.Request(url, headers=headers)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), gate.NoRedirect())
    try:
        with opener.open(request, timeout=budget.timeout(http_seconds or DIRECT_ATTEMPT_HTTP_SECONDS) if budget else 18) as response:
            step_need(response.status == 200 and response.headers.get("Cache-Control") == "private, no-store", Reason.PROBE_PRIVATE)
            data = response.read(4097)
            if budget:
                budget.remaining()
            step_need(len(data) <= 4096, Reason.SHAPE)
            return json.loads(data)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            raise SignedRouteNotFound(Reason.PROBE_404) from None
        raise ReleaseStepError(proof_http(error.code)) from None

def check_position(gate, plan, worker, digest, *, get=None):
    snap = gate.snapshot(gate.cf if get is None else get)
    step_need(snap["worker_version"] == worker and snap["app_path"] == plan["app_path"] and
         snap["container_image"] == gate.IMAGE_PREFIX + digest and snap["active_rollout_id"] is None,
         Reason.POSITION)

def rendered(infra, actor_vars, phase, signer, digest, gate):
    path = infra / "wrangler.jsonc"
    config = json.loads(path.read_text())
    need(config["name"] == gate.WORKER and config["vars"] == actor_vars, "unexpected Worker or changed stock configuration")
    need(all(not name.startswith(("RELEASE_", "READERPOD_CLERK_", "READERPOD_PREBIND_", "READERPOD_PUBLISHER_CAPTURE_"))
             for name in actor_vars), "unexpected prerelease flags")
    config["vars"].update(signer.worker_bindings(phase), RELEASE_PAIR_MODE="artifact-v1")
    config["version_metadata"] = {"binding": "RELEASE_VERSION"}
    containers = [v for v in config["containers"] if v["class_name"] == "DjangoBackendContainer"]
    need(len(containers) == 1, "exact Django runtime requirement")
    containers[0]["image"] = gate.IMAGE_PREFIX + digest
    containers[0].pop("image_build_context", None)
    return config

def command(infra, args, *, output=None):
    env = {k: v for k, v in os.environ.items() if k in
           {"HOME", "PATH", "CI", "CLOUDFLARE_API_TOKEN", "CLOUDFLARE_ACCOUNT_ID"}}
    if output is not None:
        env["WRANGLER_OUTPUT_FILE_PATH"] = str(output)
    # Private ticket/signing key do not reach subprocess environment or arguments.
    p = subprocess.run(["npm", "exec", "--yes", "--package=wrangler@4.173.1", "--", "wrangler", *args],
                       cwd=infra, env=env, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=100, check=False)
    step_need(p.returncode == 0, Reason.WRANGLER)

def upload(infra, config, gate):
    with tempfile.TemporaryDirectory(prefix="readerpod-upload-") as pickup:
        receipt = Path(pickup) / "output.jsonl"
        with tempfile.NamedTemporaryFile(mode="w+", prefix=".paired-", suffix=".json", dir=infra) as f:
            json.dump(config, f)
            f.flush()
            command(infra, ["versions", "upload", "--config", f.name], output=receipt)
        need(receipt.is_file() and receipt.stat().st_size < 65536, "missing bounded Worker upload receipt")
        records = [json.loads(line) for line in receipt.read_text().splitlines() if line]
    selected = [r for r in records if r.get("type") == "version-upload"]
    need(len(selected) == 1 and selected[0].get("worker_name") == gate.WORKER and
         gate.gate.VERSION.fullmatch(selected[0].get("version_id", "")), "missing exact uploaded Worker version")
    return selected[0]["version_id"]

def activate(infra, worker, *, immediate_do_update=False):
    args = ["versions", "deploy", worker+"@100%", "--yes"]
    if immediate_do_update:
        # This reviewed full cut must run the new RPC on the new DO, not a deferred W0.
        args += ["--durable-objects-code-update-mode", "immediate"]
    command(infra, args)

DIRECT_PROOF_TRANSIENT = frozenset({
    Reason.TIMEOUT, Reason.NETWORK, Reason.PROBE_429, Reason.PROBE_EDGE_TRANSIENT,
})


DIRECT_PROOF_SECONDS = 100
# Permit the installed Container SDK to finish cold allocation/port startup
# before discarding a proof. The overall signed direct proof is still capped.
DIRECT_ATTEMPT_HTTP_SECONDS = 32
# Measured propagation still served the old Worker at +14.699s.
# At most 24s for observations inside the existing 100s proof deadline.
DIRECT_EDGE_ARRIVAL_SECONDS = 24
DJANGO_CONVERGENCE_SECONDS = 210
DJANGO_READINESS_HTTP_SECONDS = 45


class ProofBudget:
    def __init__(self, seconds):
        self.deadline = time.monotonic() + seconds

    def remaining(self):
        left = self.deadline - time.monotonic()
        if left <= 0:
            raise ReleaseStepError(Reason.DEADLINE)
        return left

    def timeout(self, maximum):
        return min(maximum, self.remaining())

    def backoff(self):
        # Do not sleep away a whole remaining budget only to retry zero reads.
        if self.remaining() <= 8:
            raise ReleaseStepError(Reason.DEADLINE)
        time.sleep(8)


@contextmanager
def enforce_proof_deadline(budget):
    # Protected CLI is a single main-thread process on Ubuntu. Socket timeouts
    # alone do not bound DNS or a slowly streamed response body.
    step_need(signal.getitimer(signal.ITIMER_REAL) == (0, 0), Reason.SCOPE)
    def expired(_signum, _frame):
        raise ReleaseStepError(Reason.DEADLINE)
    previous = signal.signal(signal.SIGALRM, expired)
    try:
        signal.setitimer(signal.ITIMER_REAL, budget.remaining())
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


@contextmanager
def enforce_subdeadline(budget, deadline, reason):
    # A socket timeout alone does not bound DNS or a slow response. Restore
    # the outer absolute deadline rather than its stale timer.
    delay = deadline - time.monotonic()
    step_need(delay > 0, reason)
    existing, interval = signal.getitimer(signal.ITIMER_REAL)
    step_need(existing > 0 and interval == 0, Reason.SCOPE)

    def expired(_signum, _frame):
        raise ReleaseStepError(reason)

    previous = signal.signal(signal.SIGALRM, expired)
    try:
        delay = deadline - time.monotonic()
        step_need(delay > 0, reason)
        signal.setitimer(signal.ITIMER_REAL, delay)
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)
        signal.setitimer(signal.ITIMER_REAL, budget.remaining())


def await_worker_arrival(gate, worker, budget, reserve=None):
    # The Worker-only health route on the same pinned HTTPS authority as the
    # signed proof. No ticket, routing override, redirect or backend warmup.
    request = urllib.request.Request(f"https://{gate.OPERATOR_HOST}/health", headers={
        "X-ReaderPod-Observe-Version": "1", "Cache-Control": "no-cache",
        "User-Agent": OPERATOR_USER_AGENT, "Accept": "application/json",
    })
    if reserve is None:
        reserve = DIRECT_ATTEMPT_HTTP_SECONDS
    deadline = min(time.monotonic() + DIRECT_EDGE_ARRIVAL_SECONDS, budget.deadline - reserve)
    with enforce_subdeadline(budget, deadline, Reason.EDGE_ARRIVAL):
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), gate.NoRedirect())
        while (remaining := deadline - time.monotonic()) > 0:
            try:
                with opener.open(request, timeout=min(2, remaining, budget.remaining())) as response:
                    if (response.status == 200
                            and response.headers.get_all("Cache-Control") == ["private, no-store"]
                            and response.headers.get_all("X-ReaderPod-Worker-Version") == [worker]
                            and response.headers.get_all("Age") in (None, ["0"])
                            and response.headers.get_all("CF-Cache-Status") in (None, ["DYNAMIC"], ["BYPASS"], ["MISS"])
                            and time.monotonic() < deadline):
                        budget.remaining()
                        return
            except urllib.error.HTTPError:
                raise ReleaseStepError(Reason.EDGE_ARRIVAL) from None
            except OSError as error:
                # Retry only known network transients on this credential-free
                # observation; the sub-alarm, custody and signed gate stand.
                if safe_reason(error) not in {Reason.TIMEOUT, Reason.NETWORK}:
                    raise
            remaining = deadline - time.monotonic()
            if remaining > 0:
                time.sleep(min(3, remaining))
    raise ReleaseStepError(Reason.EDGE_ARRIVAL)


def pair(gate, plan, signer, phase, worker, *, direct=False, recheck_owner=None, native=False):
    if not direct:
        return _pair(gate, plan, signer, phase, worker, budget=None)
    budget = ProofBudget(DIRECT_PROOF_SECONDS)
    with enforce_proof_deadline(budget):
        return _pair(gate, plan, signer, phase, worker, budget=budget, recheck_owner=recheck_owner, native=native)


def _pair(gate, plan, signer, phase, worker, *, budget, recheck_owner=None, native=False):
    direct = budget is not None
    expected = {**plan, "worker_version": worker, "container_digest": plan["to_digest"]}
    first = None

    def scoped_read(method, path):
        step_need(method == "GET", Reason.SCOPE)
        readback = gate.cf(method, path, timeout=budget.timeout(16))
        budget.remaining()
        return readback

    if budget:
        # A control-plane deployment at 100% can still lead the data plane.
        # Marker is only an arrival fence; signed pair verification stays hard.
        await_worker_arrival(gate, worker, budget)
        check_position(gate, plan, worker, plan["to_digest"], get=scoped_read)
        budget.remaining()

    confirming = False
    for attempt in range(7):
        try:
            if confirming:
                await_worker_arrival(gate, worker, budget)
            elif budget and attempt:
                check_position(gate, plan, worker, plan["to_digest"], get=scoped_read)
            kwargs = {"get": scoped_read} if budget else {}
            def probe(nonce):
                if confirming:
                    recheck_owner()
                # Reserve the full HTTP window after the last authority read.
                if budget and (not attempt or confirming) and budget.remaining() < DIRECT_ATTEMPT_HTTP_SECONDS:
                    raise ReleaseStepError(Reason.DEADLINE)
                options = {"purpose": "native-proof"} if native else {}
                return signed_proof(signer, phase, worker, nonce, gate, budget=budget, **options)

            ready = gate.verify(expected, **kwargs, probe=probe)
            if budget:
                budget.remaining()
            return ready
        except (RuntimeError, ValueError, OSError) as error:
            if not direct and not isinstance(error, (RuntimeError, ValueError)):
                raise
            latest = safe_reason(error)
            if first is None:
                first = latest
            # Arrival on one request does not bind the next. Never classify
            # 404 as transient or let a failed confirmation enter normal retries.
            if confirming or attempt == 6:
                raise ReleaseStepError(first, latest) from None
            confirming = (direct and attempt == 0 and recheck_owner is not None
                          and isinstance(error, SignedRouteNotFound))
            if direct and not confirming and latest not in DIRECT_PROOF_TRANSIENT:
                raise ReleaseStepError(first, latest) from None
            if budget:
                try:
                    budget.backoff()
                except ReleaseStepError:
                    raise ReleaseStepError(first, Reason.DEADLINE) from None
            else:
                time.sleep(8)

PRELAUNCH_INCUMBENT = "e2b3d890-1f91-4b5a-b3ca-6dd5f80ba0e5"
PRELAUNCH_SOURCE = "6fa411fd9a79619598e3d30f80847e0feb04f32a"
PRELAUNCH_OLD_IMAGE = "sha256:bb4410c428935f7a75a78c0405f53c471f452cf78a4a34c3b1e0aefe6d8258e7"
# Exact immutable incumbent hard ticket expiry, plus a 30-second allowance.
# Compared against the protected deploy and immutable build manifest custody.
PRELAUNCH_PREVIOUS_TICKET_EXPIRY = 1797383360


def wait_container(gate, plan, worker, image, rollout, seconds=DJANGO_CONVERGENCE_SECONDS):
    deadline = time.monotonic() + seconds
    while True:
        current = gate.snapshot(gate.cf)
        need(current["app_path"] == plan["app_path"] and current["worker_version"] == worker and
             current["container_image"] in {gate.IMAGE_PREFIX + plan["from_digest"],
                                            gate.IMAGE_PREFIX + plan["to_digest"]},
             "unexpected rollout position")
        step_need(current["active_rollout_id"] in (None,rollout), Reason.COMPETING)
        if current["active_rollout_id"] is None and current["container_image"] == gate.IMAGE_PREFIX + image:
            return
        if time.monotonic() >= deadline:
            raise ReleaseStepError(Reason.TIMEOUT)
        time.sleep(5)


def await_django_http(gate, budget, signer, worker):
    # A purpose-bound reply confirms native HTTP on W1, not its mounted Django artifact.
    nonce = secrets.token_hex(16)
    deadline = min(budget.deadline, time.monotonic() + DJANGO_READINESS_HTTP_SECONDS)
    with enforce_subdeadline(budget, deadline, Reason.TIMEOUT):
        receipt = signed_proof(signer, "W-D", worker, nonce, gate, budget=budget,
                               purpose="ready", http_seconds=DJANGO_READINESS_HTTP_SECONDS)
        step_need(receipt == {"nonce": nonce, "workerVersion": worker}, Reason.DJANGO_HTTP)


def load_resume_probe():
    spec=importlib.util.spec_from_file_location("resume_probe",Path(__file__).with_name("readerpod-resume-worker.py"))
    probe=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(probe)
    return probe


def prove_restored_incumbent(gate,plan,worker,digest):
    # The old ephemeral signed ticket is expired. Corroborate the exact
    # restored fleet with the existing credential-free deep readiness, but
    # do not report it as a new same-source pair receipt.
    probe = load_resume_probe()
    need(probe.await_public_deep(gate), "restored incumbent deep readiness not proven")
    probe.require_running(gate,{**plan,"to_digest":digest},worker)


class DirectReleaseHold(RuntimeError):
    pass


def run_prelaunch_direct(plan, change, incumbent_infra, w1_infra):
    try:
        stage = Stage.INITIALIZE
        gate = load_gate()
        stage = Stage.PREFLIGHT
        need(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("GITHUB_REF") == "refs/heads/main" and
             os.environ.get("READERPOD_PROTECTED_RELEASE") == "production-approved" and
             os.environ.get("READERPOD_PRELAUNCH_DIRECT") == "explicitly-approved" and
             plan["source"] == os.environ.get("GITHUB_SHA") and plan["change_id"] == change
             and re.fullmatch(r"[1-9][0-9]{0,19}", os.environ.get("GITHUB_RUN_ID","")),
             "not the reviewed protected prelaunch release")
        old, d0, d1 = plan["original_worker"],plan["from_digest"],plan["to_digest"]
        reader = custody.github_reader(os.environ["GITHUB_REPOSITORY"], current_capability.command)
        baseline = custody.resolve(gate, reader, datetime.now(UTC))
        custody.require_candidate(plan, baseline)
        base_config, cut_config = custody.require_target(
            current_capability.command, plan["source"], os.environ["REVIEWED_TARGET"], baseline.live,
            current_capability.check_config,
        )
        need(custody.unique_json((incumbent_infra / "wrangler.jsonc").read_bytes()) == base_config
             and custody.unique_json((w1_infra / "wrangler.jsonc").read_bytes()) == cut_config,
             "release workspace does not match the authorized runtime trees")
        base = base_config["vars"]
        require_incumbent_clerk_pair(base)
        stage = Stage.INCUMBENT
        custody.check_live(gate, baseline, current_capability)
        incumbent_bindings = current_capability.binding_inventory(gate, old, assets_declared="assets" in base_config)
        stage = Stage.SIGNER
        with ReleaseSigner(gate.OPERATOR_HOST,plan["source"],plan["artifact_id"],timeout_seconds=1200) as signer:
            stage = Stage.RENDER
            candidate = rendered(w1_infra,base,"W-D",signer,d1,gate)
            candidate["triggers"] = cut_config["triggers"]
            stage = Stage.UPLOAD
            custody.require_current_main(reader, plan["source"])
            w1 = upload(w1_infra,candidate,gate)
            stage = Stage.PRE_CONTAINER
            incumbent_revision = custody.check_live(gate, baseline, current_capability)
            need(current_capability.binding_inventory(gate, w1, assets_declared="assets" in cut_config) == incumbent_bindings,
                 "rendered Worker binding inventory changed")
            known_rollout = None
            owned_revision = None

            def current_rollout(worker):
                current_capability.schedules_unchanged(gate)
                revision, _, _ = current_capability.owned_completed_rollout(
                    gate, plan["app_path"], known_rollout["rollout_id"], worker, d0, d1, change,
                    expected_revision=owned_revision,
                )
                return revision

            try:
                stage = Stage.APPLY
                custody.require_current_main(reader, plan["source"])
                known_rollout = gate.apply(
                    change, {**plan, "expected_worker_in_phase": old, "expected_app_version": incumbent_revision},
                    "django-first",
                )
                step_need(gate.gate.VERSION.fullmatch(known_rollout.get("rollout_id","")), Reason.RECEIPT)
                stage = Stage.CONVERGE
                convergence = ProofBudget(DJANGO_CONVERGENCE_SECONDS)
                with enforce_proof_deadline(convergence):
                    wait_container(gate,plan,old,d1,known_rollout["rollout_id"],seconds=convergence.remaining())
                    stage = Stage.PRE_ACTIVATE
                    check_position(gate,plan,old,d1)
                    owned_revision = current_rollout(old)
                    stage = Stage.ACTIVATE
                    custody.require_current_main(reader, plan["source"])
                    activate(w1_infra,w1,immediate_do_update=True)
                    stage = Stage.ACTIVE
                    check_position(gate,plan,w1,d1)
                    stage = Stage.DJANGO_HTTP
                    await_worker_arrival(gate, w1, convergence, reserve=DJANGO_READINESS_HTTP_SECONDS)
                    current_rollout(w1)
                    custody.require_current_main(reader, plan["source"])
                    await_django_http(gate, convergence, signer, w1)
                    current_rollout(w1)
                    custody.require_current_main(reader, plan["source"])
                    convergence.remaining()
                stage = Stage.PAIR
                def recheck_owner():
                    custody.require_current_main(reader, plan["source"])
                    current_rollout(w1)

                result = pair(gate,plan,signer,"W-D",w1,direct=True,recheck_owner=recheck_owner,native=True)
                current_rollout(w1)
                return result
            except Exception as forward:
                first = safe_reason(forward)
                latest = forward.latest if isinstance(forward, ReleaseStepError) else None
                rstage = Stage.SNAPSHOT
                outcome = Reason.UNCHANGED.value
                try:
                    state=gate.snapshot(gate.cf)
                    if (owned_revision is not None and state["app_path"]==plan["app_path"] and state["active_rollout_id"] is None and
                            state["container_image"]==gate.IMAGE_PREFIX+d1 and state["worker_version"] in (old,w1)):
                        if state["worker_version"]==w1:
                            rstage = Stage.RESTORE_WORKER
                            current_rollout(w1)
                            activate(incumbent_infra,old,immediate_do_update=True)
                        rstage = Stage.CHECK_WORKER
                        check_position(gate,plan,old,d1)
                        current_rollout(old)
                        reverse={**plan,"from_digest":d1,"to_digest":d0,
                                 "expected_worker_in_phase":old,"expected_app_version":owned_revision,
                                 "rollback_run_id":os.environ["GITHUB_RUN_ID"]}
                        rstage = Stage.RESTORE_IMAGE
                        receipt=gate.apply(change,reverse,"rollback-django")
                        step_need(gate.gate.VERSION.fullmatch(receipt.get("rollout_id","")), Reason.RECEIPT)
                        rstage = Stage.WAIT_IMAGE
                        wait_container(gate,plan,old,d0,receipt["rollout_id"])
                        rstage = Stage.CHECK_IMAGE
                        check_position(gate,plan,old,d0)
                        rstage = Stage.DEEP
                        prove_restored_incumbent(gate,plan,old,d0)
                        rollback_proof = custody.attest_rollback(
                            gate, baseline, receipt["rollout_id"], change, os.environ["GITHUB_RUN_ID"],
                            d1, current_capability,
                        )
                        outcome = "exact_incumbent_deep_ready"
                        print(json.dumps(rollback_proof), flush=True)
                        print("Restored exact incumbent Worker and running Django; deep readiness passed",flush=True)
                except Exception as recovery:
                    outcome = f"failed rollback_stage={rstage.value} rollback_reason={safe_reason(recovery).value}"
                raise direct_failure(stage, first, latest, outcome) from None
    except DirectReleaseHold:
        raise
    except Exception as error:
        raise direct_failure(stage, safe_reason(error)) from None


def run(plan, change, w0_infra, w1_infra, migrate):
    gate = load_gate()
    need(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("GITHUB_REF") == "refs/heads/main" and
         os.environ.get("READERPOD_PROTECTED_RELEASE") == "production-approved" and
         plan["source"] == os.environ.get("GITHUB_SHA") and plan["change_id"] == change, "not reviewed main release")
    old, old_digest = plan["original_worker"], plan["from_digest"]
    need(gate.gate.VERSION.fullmatch(old) and gate.gate.DIGEST.fullmatch(old_digest) and
         gate.gate.DIGEST.fullmatch(plan["to_digest"]) and plan["to_digest"] != old_digest, "invalid old/new manifest")
    base = json.loads((w0_infra / "wrangler.jsonc").read_text())["vars"]
    require_incumbent_clerk_pair(base)
    check_position(gate, plan, old, old_digest)
    with ReleaseSigner(gate.OPERATOR_HOST, plan["source"], plan["artifact_id"]) as signer:
        w0 = upload(w0_infra, rendered(w0_infra, base, "W0-D", signer, old_digest, gate), gate)
        w1 = upload(w1_infra, rendered(w1_infra, base, "W-D", signer, plan["to_digest"], gate), gate)
        check_position(gate, plan, old, old_digest)  # uploads do not activate
        try:
            activate(w0_infra, w0)
            check_position(gate, plan, w0, old_digest)
            migrate()
            check_position(gate, plan, w0, old_digest)
            gate.apply(change, {**plan, "expected_worker_in_phase": w0}, "django-first")
            pair(gate, plan, signer, "W0-D", w0)
            check_position(gate, plan, w0, plan["to_digest"])
            activate(w1_infra, w1)
            ready = pair(gate, plan, signer, "W-D", w1)
            return ready
        except Exception:
            snap = gate.snapshot(gate.cf)
            if snap["app_path"] == plan["app_path"] and snap["active_rollout_id"] is None:
                if snap["worker_version"] == w1 and snap["container_image"] == gate.IMAGE_PREFIX + plan["to_digest"]:
                    activate(w0_infra, w0)
                    pair(gate, plan, signer, "W0-D", w0)
                elif snap["worker_version"] == w0 and snap["container_image"] == gate.IMAGE_PREFIX + old_digest:
                    activate(w0_infra, old)
                    check_position(gate, plan, old, old_digest)
            raise RuntimeError("paired release held; no schema or Container rollback was issued") from None

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--w0-infra", type=Path, required=True)
    parser.add_argument("--w1-infra", type=Path, required=True)
    parser.add_argument("--change", required=True)
    parser.add_argument("--prelaunch-direct",action="store_true")
    args = parser.parse_args()
    def migrate():
        url = os.environ.get("PROD_DATABASE_URL")
        need(url and os.environ.get("DJANGO_SECRET_KEY"), "required database authority missing")
        for mode in ("--apply", "--check"):
            code = subprocess.run(["python", "manage.py", "ensure_db_migrations", mode],
                                  cwd=args.w1_infra.parent / "backend", env={
                                      **{k: v for k, v in os.environ.items() if k in ("PATH", "DJANGO_SECRET_KEY")},
                                      "DATABASE_URL": url,
                                  },
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=110, check=False)
            need(code.returncode == 0, "additive migration gate failed")
    plan=json.loads(args.manifest.read_text())
    if args.prelaunch_direct:
        result=run_prelaunch_direct(plan,args.change,args.w0_infra.resolve(),args.w1_infra.resolve())
    else:
        result=run(plan,args.change,args.w0_infra.resolve(),args.w1_infra.resolve(),migrate)
    print(json.dumps(result))


if __name__ == "__main__":
    main()
