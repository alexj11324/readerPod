"""Exercise the exact embedded producer against a closed synthetic transport."""
import ast
from contextlib import redirect_stdout
from datetime import datetime, timezone
from io import BytesIO, StringIO
import json
import os
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from textwrap import dedent
from types import SimpleNamespace
import urllib.parse
import urllib.request
from unittest.mock import patch

root = Path(__file__).resolve().parent.parent
arm = root / ".github/workflows/readerpod-manual-discover-collect.yml"
workflow = arm.read_text()
source = dedent(workflow.split("python3 - <<'PY'\n")[1].rsplit("          PY", 1)[0])
tree = ast.parse(source)
account = next(
    n.comparators[0].value for n in ast.walk(tree)
    if isinstance(n, ast.Compare) and isinstance(n.left, ast.Name) and n.left.id == "account"
)
queue_id = "f" * 32
worker = {"type": "worker", "script": "readerpod-edge-gateway"}
token = "synthetic-not-a-credential"
assertion = os.environ.get("MANUAL_FIXTURE_ASSERTION", "YWJj.ZGVm.Z2hp")
identity_url = "https://pipelines.actions.githubusercontent.com/fixture?api-version=2.0"
identity_request = "synthetic-request-token"
now = os.environ.get("MANUAL_FIXTURE_TIME") or datetime.now(timezone.utc).isoformat()
env = dict(CF_ACCOUNT_ID=account, CF_QUEUE_ID=queue_id, CF_QUEUE_TOKEN=token,
           GITHUB_ACTOR_ID="183887963", GITHUB_RUN_ID="2001", OP_STARTED=now,
           ACTIONS_ID_TOKEN_REQUEST_URL=identity_url, ACTIONS_ID_TOKEN_REQUEST_TOKEN=identity_request,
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
        if req.full_url.startswith(identity_url + "&"):
            assert req.get_method() == "GET" and req.data is None
            assert req.get_header("Authorization") == "Bearer " + identity_request
            assert urllib.parse.parse_qs(urllib.parse.urlsplit(req.full_url).query) == {
                "api-version": ["2.0"],
                "audience": ["urn:readerpod:discover:manual-collection:" +
                             datetime.fromisoformat(now.replace("Z", "+00:00")).strftime("%Y-%m-%dT%H:%M:%SZ")],
            }
            requests.append("OIDC")
            if fail == "OIDC":
                raise urllib.error.HTTPError(req.full_url, 403, "synthetic private text", {}, None)
            return Reply(json.dumps({"value": assertion}).encode())
        assert req.get_header("Authorization") == "Bearer " + token
        assert req.full_url.startswith(f"https://api.cloudflare.com/client/v4/accounts/{account}/queues/{queue_id}")
        method = req.get_method()
        requests.append(method)
        if fail == method:
            raise urllib.error.HTTPError(req.full_url, 403, "synthetic private text", {}, None)
        if method == "GET":
            assert req.data is None
            return Reply(json.dumps({"success": True, "result": {**metadata, **(changed or {})}}).encode())
        assert method == "POST" and req.full_url.endswith("/messages")
        payload = json.loads(req.data)
        assert payload["content_type"] == "json"
        assert set(payload["body"]) == {"kind", "run_id", "day", "actor_id", "workflow_run_id", "issued_at", "head_sha", "proof"}
        assert payload["body"]["kind"] == "discover_manual_collect"
        assert payload["body"]["proof"] == assertion
        captures.append(payload["body"])
        return Reply(b'{"success":true}')
    with patch.dict(os.environ,{**env,"CF_ACCOUNT_ID":account_id},clear=True), \
         patch.object(urllib.request,"build_opener",return_value=SimpleNamespace(open=request)), redirect_stdout(emitted):
        try:
            exec(compile(tree,str(arm),"exec"),{})
            error = None
        except SystemExit as exc:
            error = str(exc)
    for sensitive in (token, assertion, identity_request):
        assert sensitive not in emitted.getvalue() and sensitive not in (error or "")
    assert "synthetic private text" not in (error or "")
    return requests,error,emitted.getvalue()

calls,error,first = trial()
assert calls == ["GET","OIDC","POST"] and error is None and "have not yet been verified" in first
assert trial()[2] == first  # Stable run identity for rerun.
for bad in ({"queue_name":"unrelated"}, {"queue_id":"a"*32}, {"consumers":[]},
            {"producers_total_count":2}, {"consumers":[{"type":"worker","script":"other"}]},
            {"producers":[{"type":"worker","script":"readerpod-edge-gateway","environment":"preview"}]}):
    calls,error,text = trial(bad)
    assert calls == ["GET"] and "no message was submitted" in error and not text
assert trial(fail="GET")[0] == ["GET"]
calls,error,text = trial(fail="OIDC")
assert calls == ["GET","OIDC"] and "GitHub Actions identity unavailable" in error and not text
calls,error,text = trial(fail="POST")
assert calls == ["GET","OIDC","POST"] and "same protected run" in error and not text
assert trial(account_id="b"*32)[0] == []
def verify_main_backend_guard():
    # Run the exact workflow's Bash in a local Git history. gh has no network transport.
    script = dedent(workflow.split('      - name: Verify checked backend on protected main\n', 1)[1]
                    .split('        run: |\n', 1)[1].split('      - name:', 1)[0])
    gh = '''
gh() {
  [[ "$#" -ge 2 && "$1" = api ]] || return 91
  case "$2" in
    "repos/$GITHUB_REPOSITORY/git/ref/heads/main")
      printf "%s\\n" "$TEST_MAIN" ;;
    "repos/$GITHUB_REPOSITORY/actions/workflows/backend-ci.yml/runs?branch=main&head_sha=$TEST_BACKEND&event=push&status=success")
      printf "%s\\n" "$TEST_RUNS" ;;
    *) return 92 ;;
  esac
}
'''
    with TemporaryDirectory() as directory:
        git_env = {**os.environ, 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null',
                   'GIT_AUTHOR_NAME': 'Isolated CI fixture', 'GIT_AUTHOR_EMAIL': 'test@example.org',
                   'GIT_COMMITTER_NAME': 'Isolated CI fixture', 'GIT_COMMITTER_EMAIL': 'test@example.org'}

        def git(*args):
            return subprocess.check_output(['git', '-c', 'commit.gpgsign=false', *args],
                                           cwd=directory, env=git_env, text=True).strip()

        def commit(filename, content):
            path = Path(directory) / filename
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)
            git('add', filename)
            git('commit', '--quiet', '-m', filename)
            return git('rev-parse', 'HEAD')

        def run(backend, rows, *, accepted, main=None, dispatched=None):
            sha = dispatched or git('rev-parse', 'HEAD')
            fixture = {**git_env, 'GITHUB_REPOSITORY': 'alexj11324/readerPod', 'GITHUB_SHA': sha,
                       'TEST_MAIN': main or sha, 'TEST_BACKEND': backend,
                       'TEST_RUNS': json.dumps({'workflow_runs': rows})}
            checked = subprocess.run(['bash', '--noprofile', '--norc', '-c', gh + script],
                                     cwd=directory, env=fixture, capture_output=True, text=True)
            assert (checked.returncode == 0) == accepted, checked.stdout + checked.stderr

        git('init', '--quiet', '-b', 'main')
        a = commit('backend/runtime.txt', 'first checked backend')
        verified = dict(head_sha=a, head_branch='main', event='push', conclusion='success')
        run(a, [verified], accepted=True)
        docs = commit('docs/notes.md', 'unchanged backend')
        run(a, [verified], accepted=True)
        commit('ios/Client.swift', 'unchanged backend')
        run(a, [verified], accepted=True)
        run(a, [verified], accepted=False, main=docs)
        run(a, [verified], accepted=False, dispatched=docs)
        b = commit('infra/runtime.txt', 'different backend')
        run(b, [verified], accepted=False)
        run(b, [{**verified, 'head_sha': b, 'event': 'pull_request'}], accepted=False)
        run(b, [{**verified, 'head_sha': b, 'head_branch': 'develop'}], accepted=False)
        run(b, [{**verified, 'head_sha': b, 'conclusion': 'failure'}], accepted=False)
        run(b, [{**verified, 'head_sha': b}], accepted=True)
        c = commit('scripts/contract-check.sh', 'different required check')
        run(c, [{**verified, 'head_sha': b}], accepted=False)
        run(c, [{**verified, 'head_sha': c}], accepted=True)

if sys.argv[1:] == ["--body"]:
    print(json.dumps(captures[0]))
else:
    verify_main_backend_guard()
    print("manual backend CI: docs/client changes reuse exact checked backend; stale, changed or unchecked main holds")
    print("manual protected queue producer: exact direct GET, out-of-scope targets denied, one bounded POST, stable identity")
