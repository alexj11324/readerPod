#!/usr/bin/env python3
"""Verify the exact local producer image starts WSGI before pushing its tag."""
import json
import re
import secrets
import subprocess
import sys


SMOKE = r"""
import json, sys, time
from pathlib import Path
from urllib.error import URLError
from urllib.request import ProxyHandler, build_opener, HTTPRedirectHandler

class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

assert Path('/app/.readerpod-source-revision').read_text().strip() == sys.argv[1]
assert Path('/app/.readerpod-artifact-id').read_text().strip() == sys.argv[2]
open_local = build_opener(ProxyHandler({}), NoRedirect()).open
end = time.monotonic() + 25
while time.monotonic() < end:
    try:
        with open_local('http://127.0.0.1:8000/v1/health', timeout=1) as res:
            assert res.status == 200
            payload = json.loads(res.read(1025))
            assert type(payload) is dict and payload.get("status") == "ok"
            assert payload.get("service") == "readerpod-backend"
            assert isinstance(payload.get("version"), str) and payload["version"]
            break
    except URLError as exc:
        # Only transient socket startup; a real HTTP response is terminal.
        if not isinstance(exc.reason, (ConnectionRefusedError, TimeoutError)):
            raise
        time.sleep(0.25)
else:
    raise RuntimeError('wsgi_startup_not_observed')
"""


def check(tag, source, artifact, *, run=subprocess.run):
    if not (re.fullmatch(r"[0-9a-f]{40}", source)
            and re.fullmatch(r"[0-9a-f]{64}", artifact)):
        raise RuntimeError("invalid_image_custody")

    def docker(*args, timeout=12, output=False):
        return run(["docker", *args], check=True, timeout=timeout, text=True,
                   stdout=subprocess.PIPE if output else subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL).stdout

    args = ("image", "inspect", "--format", "{{.Id}} {{json .Config.Volumes}}", tag)
    identity = docker(*args, output=True).strip()
    image, _, volumes = identity.partition(" ")
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", image) or volumes not in {"null", "{}"}:
        raise RuntimeError("invalid_image_custody")

    # Chosen before create: clean up even on a lost create response. Label
    # and exact image ownership are checked before stopping/removing.
    name = "readerpod-producer-smoke-" + secrets.token_hex(16)
    label = "org.readerpod.synthetic-artifact=" + artifact
    # Only selected non-secret fields are read from the engine. No env or
    # full inspect output is captured.
    fields = (".Id", ".Image", '(index .Config.Labels "org.readerpod.synthetic-artifact")',
              ".HostConfig.NetworkMode", ".HostConfig.ReadonlyRootfs", ".HostConfig.CapDrop",
              ".HostConfig.CapAdd", ".HostConfig.SecurityOpt", ".HostConfig.Binds",
              ".HostConfig.Mounts", ".HostConfig.PortBindings", ".HostConfig.PublishAllPorts",
              ".HostConfig.VolumesFrom", ".HostConfig.Tmpfs", ".Mounts", ".HostConfig.Privileged")
    template = "[" + ",".join("{{json " + field + "}}" for field in fields) + "]"

    def inspect_named():
        raw = docker("inspect", "--type", "container", "--format", template, name, output=True)
        state = json.loads(raw)
        if (type(state) is not list or len(state) != len(fields)
                or not isinstance(state[0], str) or not re.fullmatch(r"[0-9a-f]{64}", state[0])
                or state[1:3] != [image, artifact]):
            raise RuntimeError("synthetic_container_not_owned")
        return state

    cid = None
    tmpfs = "rw,noexec,nosuid,nodev,size=16m"
    try:
        docker("create", "--name", name, "--label", label, "--platform", "linux/amd64",
               "--network", "none", "--read-only", "--tmpfs", "/tmp:" + tmpfs,
               "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--env",
               "DJANGO_AUTO_MIGRATE=false", image)
        (cid, _, _, network, readonly, dropped, added, security, binds, host_mounts,
         ports, publish, volumes_from, temp, mounts, privileged) = inspect_named()
        if (network != "none" or readonly is not True or dropped != ["ALL"]
                or added not in (None, []) or security not in (["no-new-privileges"], ["no-new-privileges:true"])
                or binds not in (None, []) or host_mounts not in (None, [])
                or ports not in (None, {}) or publish is not False or volumes_from not in (None, [])
                or temp != {"/tmp": tmpfs} or privileged is not False
                or not (mounts in (None, []) or (type(mounts) is list and len(mounts) == 1
                        and isinstance(mounts[0], dict) and mounts[0].get("Type") == "tmpfs"
                        and mounts[0].get("Destination") == "/tmp"
                        and not mounts[0].get("Source")))):
            raise RuntimeError("synthetic_container_isolation_not_verified")
        docker("start", cid)
        docker("exec", cid, "/app/.venv/bin/python", "-I", "-c", SMOKE,
               source, artifact, timeout=32)
        if docker(*args, output=True).strip() != identity:
            raise RuntimeError("image_tag_moved")
    finally:
        # If docker create lost its reply, exact label/image/name may recover
        # the owned immutable ID. Missing/unreadable inspect raises: no cleanup
        # claim or publication. An unresolved create can leave a stopped
        # container until the ephemeral runner is destroyed.
        if cid is None:
            cid = inspect_named()[0]
        docker("rm", "-f", cid)


if __name__ == "__main__":
    try:
        check(*sys.argv[1:])
    except (RuntimeError, TypeError, ValueError, subprocess.SubprocessError, OSError):
        sys.exit("producer_wsgi_smoke_not_verified")
    print("producer_wsgi_smoke_pass")
