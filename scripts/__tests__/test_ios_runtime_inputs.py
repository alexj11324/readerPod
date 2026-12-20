"""Run the build and consumer shell steps in fresh directories, without Xcode."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PRODUCT = "ReaderPod-RuntimeAPI.xctestproducts"
INPUTS = "ReaderPod-RuntimeAPI.inputs.tar"
CONSUMERS = ("ios-app-unit-tests", "ios-ui-tests")


def run(*args, root=ROOT, sha="", check=True):
    return subprocess.run(
        args, cwd=root, text=True, env={**os.environ, "GITHUB_SHA": sha}, check=check, capture_output=True
    )


class RuntimeInputTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        jobs = json.loads(
            run(
                "ruby",
                "-ryaml",
                "-rjson",
                "-e",
                'puts JSON.generate(YAML.safe_load(File.read(ARGV[0]), aliases: true)["jobs"])',
                ".github/workflows/ios-ci.yml",
            ).stdout
        )
        build_steps = jobs["ios-app-build"]["steps"]
        package = next(s for s in build_steps if s.get("id") == "package-inputs")
        cls.upload = next(s for s in build_steps if "actions/upload-artifact@" in s.get("uses", ""))["with"]
        cls.steps = {job: jobs[job]["steps"] for job in CONSUMERS}
        cls.sha = run("git", "rev-parse", "HEAD").stdout.strip()
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.files = Path(tmp.name)
        (cls.files / "build").mkdir()
        # Read the same commit as CI, writing only to our temporary build folder.
        git_dir = run("git", "rev-parse", "--absolute-git-dir").stdout.strip()
        run("env", f"GIT_DIR={git_dir}", "bash", "-c", package["run"], root=cls.files, sha=cls.sha)
        (cls.files / PRODUCT).mkdir()
        (cls.files / PRODUCT / "fixture").write_text("compiled")
        run("tar", "-cf", f"build/{PRODUCT}.tar", PRODUCT, root=cls.files)

    def extract(self, job, *, sha=None, missing=None):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        steps = self.steps[job]
        self.assertFalse(any("actions/checkout@" in s.get("uses", "") for s in steps))
        download = next(s for s in steps if "actions/download-artifact@" in s.get("uses", ""))["with"]
        self.assertEqual(self.upload["name"], download["name"])
        for path in self.upload["path"].splitlines():
            if Path(path).name != missing:
                dest = root / download["path"] / Path(path).name
                dest.parent.mkdir(exist_ok=True)
                shutil.copy(self.files / path, dest)
        extract = next(s for s in steps if s.get("id") == "extract-inputs")
        result = run("bash", "-c", extract["run"], root=root, sha=sha or self.sha, check=False)
        return root, result

    def test_fresh_simulator_gets_products_sources_and_diagnostics(self):
        tracked = set(run("git", "ls-tree", "-r", "--name-only", "HEAD", "--", "ios").stdout.splitlines())
        fonts = {
            path
            for path in tracked
            if path.startswith("ios/Apps/ReaderPodApp/Resources/Fonts/") and path.endswith((".ttf", ".otf"))
        }
        for job in CONSUMERS:
            with self.subTest(job=job):
                root, result = self.extract(job)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual((root / "build" / PRODUCT / "fixture").read_text(), "compiled")
                files = {str(p.relative_to(root)) for p in (root / "ios").rglob("*") if p.is_file()}
                self.assertEqual(files, tracked - fonts)
                check = run(
                    "bash",
                    "scripts/verify-apple-gates.sh",
                    "--validate-only",
                    "--json-report",
                    "report.json",
                    root=root,
                    sha=self.sha,
                    check=False,
                )
                self.assertEqual(check.returncode, 0, check.stderr)
                self.assertEqual(json.loads((root / "report.json").read_text())["commit_sha"], self.sha)

    def test_rejects_wrong_revision_or_incomplete_download_before_testing(self):
        for job in CONSUMERS:
            for params in ({"sha": "wrong-revision"}, {"missing": INPUTS}, {"missing": PRODUCT + ".tar"}):
                with self.subTest(job=job, params=params):
                    root, result = self.extract(job, **params)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse((root / "build" / PRODUCT).exists())


if __name__ == "__main__":
    unittest.main()
