"""Exercise the exact embedded producer against a closed synthetic transport."""
import ast
import http.client
from contextlib import redirect_stdout
from datetime import datetime, timezone
from io import BytesIO, StringIO
import json
import os
import sys
from pathlib import Path
from textwrap import dedent
from types import SimpleNamespace
import urllib.request
from unittest.mock import patch

if not __debug__:
    raise SystemExit("Manual producer smoke requires Python assertions (no -O)")

root = Path(__file__).resolve().parent.parent
arm = root / ".github/workflows/readerpod-manual-discover-collect.yml"
source = dedent(arm.read_text().split("python3 - <<'PY'\n")[1].rsplit("          PY", 1)[0])
tree = ast.parse(source)
account = next(
    n.comparators[0].value for n in ast.walk(tree)
    if isinstance(n, ast.Compare) and isinstance(n.left, ast.Name) and n.left.id == "account"
)
queue_id = "f" * 32
worker = {"type": "worker", "script": "readerpod-edge-gateway"}
token = "synthetic-not-a-credential"
now = os.environ.get("MANUAL_FIXTURE_TIME") or datetime.now(timezone.utc).isoformat()
env = dict(CF_ACCOUNT_ID=account, CF_QUEUE_ID=queue_id, CF_QUEUE_TOKEN=token,
           GITHUB_ACTOR_ID="1001", GITHUB_RUN_ID="2001", OP_STARTED=now,
           GITHUB_REPOSITORY="alexj11324/readerPod", GITHUB_SHA="a"*40)
metadata = dict(queue_id=queue_id, queue_name="readerpod-import-jobs",
                producers=[worker], producers_total_count=1,
                consumers=[worker], consumers_total_count=1)

class Reply(BytesIO):
    status = 200

captures = []

def trial(changed=None, *, fail=None, account_id=account):
    emitted, requests = StringIO(), []
    def request(req, timeout):
        assert timeout == 15
        assert req.get_header("Authorization") == "Bearer " + token
        assert req.full_url.startswith(f"https://api.cloudflare.com/client/v4/accounts/{account}/queues/{queue_id}")
        method = req.get_method()
        requests.append(method)
        if fail == "truncated-" + method:
            raise http.client.IncompleteRead(b"synthetic private text")
        if fail == method:
            raise urllib.error.HTTPError(req.full_url, 403, "synthetic private text", {}, None)
        if method == "GET":
            assert req.data is None
            return Reply(json.dumps({"success": True, "result": {**metadata, **(changed or {})}}).encode())
        assert method == "POST" and req.full_url.endswith("/messages")
        payload = json.loads(req.data)
        assert payload["content_type"] == "json"
        assert set(payload["body"]) == {"kind", "run_id", "day", "actor_id", "workflow_run_id", "issued_at", "head_sha"}
        assert payload["body"]["kind"] == "discover_manual_collect"
        captures.append(payload["body"])
        return Reply(b'{"success":true}')
    with patch.dict(os.environ,{**env,"CF_ACCOUNT_ID":account_id},clear=True), \
         patch.object(urllib.request,"build_opener",return_value=SimpleNamespace(open=request)), redirect_stdout(emitted):
        try:
            exec(compile(tree,str(arm),"exec"),{})
            error = None
        except SystemExit as exc:
            error = str(exc)
    assert token not in emitted.getvalue() and token not in (error or "")
    assert "synthetic private text" not in (error or "")
    return requests,error,emitted.getvalue()

calls,error,first = trial()
assert calls == ["GET","POST"] and error is None and "have not yet been verified" in first
assert trial()[2] == first  # Stable run identity for rerun.
for bad in ({"queue_name":"unrelated"}, {"queue_id":"a"*32}, {"consumers":[]},
            {"producers_total_count":2}, {"consumers":[{"type":"worker","script":"other"}]},
            {"producers":[{"type":"worker","script":"readerpod-edge-gateway","environment":"preview"}]}):
    calls,error,text = trial(bad)
    assert calls == ["GET"] and "no message was submitted" in error and not text
assert trial(fail="GET")[0] == ["GET"]
calls,error,text = trial(fail="POST")
assert calls == ["GET","POST"] and "same protected run" in error and not text
calls,error,text = trial(fail="truncated-POST")
assert calls == ["GET","POST"] and "same protected run" in error and not text
assert trial(account_id="b"*32)[0] == []
if sys.argv[1:] == ["--body"]:
    print(json.dumps(captures[0]))
else:
    print("manual protected queue producer: exact direct GET, out-of-scope targets denied, one bounded POST, stable identity")
