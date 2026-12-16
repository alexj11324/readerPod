#!/usr/bin/env python3
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import json
import subprocess
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request

spec = spec_from_file_location("startup", Path(__file__).with_name("readerpod-producer-startup-smoke.py"))
startup = module_from_spec(spec)
spec.loader.exec_module(startup)
CID = "e" * 64
SOURCE, ARTIFACT, IMAGE = "a" * 40, "b" * 64, "sha256:" + "c" * 64


class FakeEngine:
    def __init__(self, defect=""):
        self.calls, self.defect, self.reads, self.created = [], defect, 0, False

    def __call__(self, args, **limits):
        self.calls.append(args)
        assert args[0] == "docker" and limits["timeout"] <= 32
        assert limits["stderr"] == subprocess.DEVNULL
        ret = None
        match args[1]:
            case "image":
                self.reads += 1
                ret = IMAGE + (" {/app}" if self.defect == "image_volume" else " null")
                if self.reads > 1 and self.defect == "tag_move":
                    ret = "sha256:" + "d" * 64 + " null"
            case "create":
                self.created = True
                if self.defect in ("lost_create", "late_unseen_create"):
                    raise subprocess.TimeoutExpired(args, 12)
            case "inspect":
                if self.defect == "late_unseen_create":
                    raise subprocess.CalledProcessError(1, args)
                values = [CID, IMAGE, ARTIFACT, "none", True, ["ALL"], None,
                          ["no-new-privileges"], None, [], {}, False, None,
                          {"/tmp": "rw,noexec,nosuid,nodev,size=16m"}, [], False]
                mutations = {"unowned": (2, "unrelated"), "network": (3, "bridge"),
                             "readonly": (4, False), "caps": (5, []), "cap_add": (6, ["NET_ADMIN"]),
                             "secopt": (7, None), "bind": (8, ["/usr:/host"]),
                             "mount": (9, [{}]), "ports": (10, {"8000/tcp": [{}]}),
                             "publish": (11, True), "volumes_from": (12, ["outside"]),
                             "tmpfs": (13, {}), "actual_mount": (14, [{"Type": "bind"}]),
                             "privileged": (15, True)}
                if self.defect in mutations:
                    i, value = mutations[self.defect]
                    values[i] = value
                ret = json.dumps(values)
            case "exec":
                if self.defect == "wsgi_dead":
                    raise subprocess.CalledProcessError(1, args)
            case "rm":
                if self.defect == "rm_failed":
                    raise subprocess.CalledProcessError(1, args)
                self.created = False
        return SimpleNamespace(stdout=ret)


class StartupSmoke(unittest.TestCase):
    def test_exact_image_default_startup_and_cleanup(self):
        f = FakeEngine()
        startup.check("tag", SOURCE, ARTIFACT, run=f)
        create = next(c for c in f.calls if c[1] == "create")
        self.assertIn("--read-only", create)
        self.assertEqual(create[create.index("--network") + 1], "none")
        self.assertEqual(create[-1], IMAGE)
        self.assertNotIn("--entrypoint", create)
        self.assertNotIn("--publish", create)
        self.assertEqual(create.count("--env"), 1)
        self.assertIn("DJANGO_AUTO_MIGRATE=false", create)
        self.assertEqual([c[1] for c in f.calls], ["image", "create", "inspect", "start", "exec",
                                                  "image", "rm"])
        self.assertFalse(f.created)
        self.assertEqual([c[2] if c[1] != "rm" else c[3] for c in f.calls
                          if c[1] in {"start", "exec", "rm"}], [CID, CID, CID])

    def test_no_success_when_startup_tag_or_cleanup_fails(self):
        for defect in ("wsgi_dead", "tag_move", "lost_create", "rm_failed", "unowned", "late_unseen_create"):
            with self.subTest(defect=defect):
                engine = FakeEngine(defect)
                with self.assertRaises((RuntimeError, subprocess.SubprocessError)):
                    startup.check("tag", SOURCE, ARTIFACT, run=engine)
                if defect in ("unowned", "late_unseen_create"):
                    self.assertNotIn("rm", [c[1] for c in engine.calls])
                else:
                    self.assertIn("rm", [c[1] for c in engine.calls])

    def test_engine_inspection_failure_prevents_start_even_when_cli_args_are_right(self):
        defects = ("network", "readonly", "caps", "cap_add", "secopt", "bind", "mount", "ports",
                   "publish", "volumes_from", "tmpfs", "actual_mount", "privileged")
        for defect in defects:
            with self.subTest(defect=defect):
                engine = FakeEngine(defect)
                with self.assertRaisesRegex(RuntimeError, "synthetic_container_isolation_not_verified"):
                    startup.check("tag", SOURCE, ARTIFACT, run=engine)
                self.assertEqual([c[1] for c in engine.calls], ["image", "create", "inspect", "rm"])
                self.assertEqual(engine.calls[-1][-1], CID)

    def test_image_with_implicit_mount_is_not_started(self):
        engine = FakeEngine("image_volume")
        with self.assertRaises(RuntimeError):
            startup.check("tag", SOURCE, ARTIFACT, run=engine)
        self.assertEqual([c[1] for c in engine.calls], ["image"])

    def test_no_docker_on_unknown_exact_artifact(self):
        engine = FakeEngine()
        with self.assertRaises(RuntimeError):
            startup.check("tag", SOURCE, "unknown", run=engine)
        self.assertEqual(engine.calls, [])


class InGuestProbe(unittest.TestCase):
    def run_probe(self, outcomes, *, artifact=ARTIFACT, ticks=None):
        class Response:
            status = 200

            def __init__(self, body):
                self.body = body

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return None

            def read(self, limit):
                assert limit == 1025
                return self.body

        def open_local(url, *, timeout):
            calls.append(url)
            assert url == "http://127.0.0.1:8000/v1/health" and timeout == 1
            result = next(results)
            if isinstance(result, BaseException):
                raise result
            return Response(result)

        results = iter(outcomes)
        calls = self.calls = []
        markers = {"/app/.readerpod-source-revision": SOURCE, "/app/.readerpod-artifact-id": artifact}
        times = iter(ticks if ticks is not None else [0, 1, 2, 3])
        with patch("sys.argv", ["-c", SOURCE, ARTIFACT]), \
             patch("pathlib.Path.read_text", lambda p: markers[str(p)]), \
             patch("time.monotonic", lambda: next(times)), patch("time.sleep"), \
             patch("urllib.request.build_opener", return_value=SimpleNamespace(open=open_local)) as opener:
            exec(compile(startup.SMOKE, "guest-wsgi-smoke", "exec"), {})
            proxy, redirect = opener.call_args.args
            self.assertEqual(proxy.proxies, {})
            self.assertIsNone(redirect.redirect_request(None, None, None, None, None))

    def test_refusal_then_exact_wsgi_response(self):
        self.run_probe([urllib.error.URLError(ConnectionRefusedError()),
                        b'{"status":"ok","service":"readerpod-backend","version":"0.7.0"}'])
        self.assertEqual(len(self.calls), 2)

    def test_marker_redirect_http_error_malformed_body_and_deadline(self):
        self.calls = []
        with self.assertRaises(AssertionError):
            self.run_probe([], artifact="wrong")
        self.assertEqual(self.calls, [])
        for failure in (302, 503):
            with self.subTest(http=failure), self.assertRaises(urllib.error.HTTPError):
                self.run_probe([urllib.error.HTTPError("fixture", failure, "fixture", {}, None)])
            self.assertEqual(len(self.calls), 1)
        with self.assertRaises(AssertionError):
            self.run_probe([b'{"status":"ok","service":"edge-gateway","version":"0.7.0"}'])
        with self.assertRaisesRegex(RuntimeError, "wsgi_startup_not_observed"):
            self.run_probe([urllib.error.URLError(ConnectionRefusedError())], ticks=[0, 1, 26])
        self.assertEqual(len(self.calls), 1)


if __name__ == "__main__":
    unittest.main()
