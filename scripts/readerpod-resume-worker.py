"""Read-only incumbent verification used by the protected paired rollback."""
import json
import time
import urllib.error
import urllib.request

from readerpod_release_signer import OPERATOR_USER_AGENT


def require_running(gate, plan, worker):
    app_path, application, deploy = gate.authority(gate.cf)
    fleet = gate.gate.normalize(
        gate.A, gate.WORKER, deploy, application, gate.cf("GET", app_path + "/instances-v2"),
    )
    app = fleet["container"]
    if not (app_path == plan["app_path"] and fleet["traffic"] == [{"version_id": worker, "percentage": 100}]
            and app["rollout_complete"] and app["configuration"]["image"] == gate.IMAGE_PREFIX + plan["to_digest"]
            and app["active_image_digests"] == [plan["to_digest"]] and app["running_instance_count"] >= 1):
        raise RuntimeError("stock Worker and running Django image are not the expected completed pair")


def public_deep(gate):
    # Only the normal unauthenticated service readiness route, not a user feed.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), gate.NoRedirect())
    url = "https://" + gate.OPERATOR_HOST + "/v1/health/deep"
    try:
        request = urllib.request.Request(url, headers={"User-Agent": OPERATOR_USER_AGENT, "Accept": "application/json"})
        with opener.open(request, timeout=45) as response:
            data = response.read(4097)
            return (response.status == 200 and len(data) <= 4096 and isinstance(body := json.loads(data), dict)
                    and body.get("status") == "ok")
    except urllib.error.HTTPError as exc:
        print(f"Public deep probe returned HTTP {exc.code}", flush=True)
        return False
    except (OSError, ValueError):
        print("Public deep probe had a transport or JSON error", flush=True)
        return False


def await_public_deep(gate):
    # A healthy on-demand instance can go idle before rollback verification.
    for attempt in range(5):
        if public_deep(gate):
            return True
        if attempt < 4:
            time.sleep(8)
    return False
