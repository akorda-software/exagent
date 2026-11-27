"""Offline release guards on temporary Git histories and real local Hex builds."""

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import threading
import unittest

CHECK = Path(__file__).resolve().parents[2] / "bin/release-check"
WORKFLOW = CHECK.parent.parent / ".github/workflows/release.yml"
BASE = "101382b843d85222f351a1509e44294afba832fd"


def mix_project(module, app, version, deps="[]"):
    return f"""
defmodule {module} do
  use Mix.Project
  @version "{version}"

  def project do
    [
      app: :{app},
      version: @version,
      deps: {deps},
      description: "Release check fixture",
      package: [
        licenses: ["MIT"],
        links: %{{"Source" => "https://example.invalid"}},
        files: ~w(mix.exs README.md priv)
      ]
    ]
  end
end
"""


def run_check(root, *args):
    return subprocess.run(["python3", str(CHECK), *args], cwd=root,
                          capture_output=True, text=True, timeout=30)


def workflow_step(name):
    return WORKFLOW.read_text().split(f"      - name: {name}\n", 1)[1].split("\n      - ", 1)[0]


def workflow_shell(name):
    section = workflow_step(name).split("        run: |\n", 1)[1]
    return "set -euo pipefail\n" + "\n".join(line[10:] for line in section.splitlines())


class ReleaseCheckTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="exagent-release-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.write_release("3.0.0")
        self.write("dashboard/CHANGELOG.md", "# Changelog\n\n## 0.1.0 (unreleased)\n")
        self.write("integrations/ash/CHANGELOG.md", "# Changelog\n\n## [0.1.0]\n")
        self.write("integrations/ash/mix.exs",
                   mix_project("Fixture.Ash", "fixture_ash", "0.1.0", '[{:exagent, path: "../.."}]'))
        self.write("priv/templates/chat_test.eex", "Generated test template.\n")
        for name in ["README.md", "docs/home.md", "docs/README.md", "docs/status.md",
                     "docs/guides/getting-started.md", "docs/guides/agents.md",
                     "docs/guides/migration.md"]:
            self.write(name, "# ExAgent 3.0\n")
        self.git("init", "--quiet", "--initial-branch=main")
        self.commit()
        self.git("tag", "v3.0.0")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")

    def write(self, name, value):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value)

    def write_release(self, version, requirement="~> 3.0"):
        self.write("mix.exs", mix_project("Fixture.Core", "exagent", version))
        self.write("docs/changelog.md", f"# Changelog\n\n## [{version}] - 2026-11-27\n")
        self.write(f".github/release-notes-v{version}.md", f"# ExAgent {version}\n\nRelease notes.\n")
        self.write("dashboard/mix.exs", mix_project(
            "Fixture.Dashboard", "fixture_dashboard", "0.1.0",
            f'if(System.get_env("EXAGENT_DASHBOARD_HEX") == "1", '
            f'do: [{{:exagent, "{requirement}"}}], else: [{{:exagent, path: ".."}}])',
        ))

    def git(self, *args):
        result = subprocess.run(["git", *args], cwd=self.root,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def commit(self):
        self.git("add", ".")
        self.git("-c", "user.name=Release Test", "-c", "user.email=release@example.invalid",
                 "commit", "--quiet", "-m", "fixture")

    def run_check(self, *args, success=False, reason=None):
        result = run_check(self.root, *args)
        self.assertEqual(result.returncode, 0 if success else 1, result.stderr)
        if reason:
            self.assertIn(reason, result.stderr)
        return result

    def test_stable_merged_tag(self):
        result = self.run_check("v3.0.0", success=True)
        self.assertEqual(json.loads(result.stdout)["mode"], "merged-tag")
        self.assertIs(json.loads(result.stdout)["prerelease"], False)

    def test_unsupported_suffixes_and_noncanonical_versions(self):
        for tag in ["v3.0.0-alpha.1", "v3.0.0-rc.01", "v3.0.0-rc", "v3.0.0+build",
                    "3.0.0", "v03.0.0", "v3.0.0\n"]:
            with self.subTest(tag=tag):
                self.run_check(tag, reason="vMAJOR.MINOR.PATCH-rc.N")

    def test_tag_version_mismatch(self):
        self.run_check("v3.0.1", "--prepare", reason="single @version")

    def test_effective_core_version_must_match(self):
        project = (self.root / "mix.exs").read_text()
        self.write("mix.exs", project.replace("version: @version", 'version: "3.0.1"'))
        self.run_check("v3.0.0", "--prepare", reason="project version '3.0.1' does not match 3.0.0")

    def test_current_changelog_heading_must_match(self):
        self.write("docs/changelog.md", "## [Unreleased]\n\n## [3.1.0]\n\n## [3.0.0]\n")
        self.run_check("v3.0.0", "--prepare", reason="found 3.1.0 first")

    def test_changelog_target_cannot_remain_unreleased(self):
        self.write("docs/changelog.md", "# Changelog\n\n## [Unreleased]\n\nTarget: **3.0.0**.\n\n## [3.0.0]\n")
        self.run_check("v3.0.0", "--prepare", reason="still targets 3.0.0 under ## [Unreleased]")

    def test_missing_release_notes(self):
        (self.root / ".github/release-notes-v3.0.0.md").unlink()
        self.run_check("v3.0.0", "--prepare", reason="Missing .github/release-notes-v3.0.0.md")

    def test_release_notes_heading_cannot_claim_another_version(self):
        self.write(".github/release-notes-v3.0.0.md", "# ExAgent 3.0.1\n\nRelease notes.\n")
        self.run_check("v3.0.0", "--prepare", reason="needs the heading # ExAgent 3.0.0")

    def test_stale_candidate_introduction(self):
        self.write("docs/home.md", "These describe the unreleased v2 candidate.\n")
        self.run_check("v3.0.0", "--prepare", reason="introduction in docs/home.md")

    def test_stale_documentation_footer(self):
        self.write("mix.exs", '# Unreleased v2 candidate\n' + (self.root / "mix.exs").read_text())
        self.run_check("v3.0.0", "--prepare", reason="documentation footer")

    def test_companion_versions_and_dependency_sources(self):
        self.write_release("3.0.0", "~> 2.3.0")
        self.write("dashboard/CHANGELOG.md", "## 0.0.1\n")
        self.write("integrations/ash/mix.exs",
                   mix_project("Fixture.Ash", "fixture_ash", "0.1.0", '[{:exagent, path: ".."}]'))
        result = self.run_check("v3.0.0", "--prepare")
        self.assertIn("dashboard/CHANGELOG.md first release heading '0.0.1'", result.stderr)
        self.assertIn('dashboard/mix.exs (Hex) {:exagent, ...} requirement "~> 2.3.0" does not admit 3.0.0',
                      result.stderr)
        self.assertIn('integrations/ash/mix.exs (checkout) {:exagent, ...} path ".." must resolve',
                      result.stderr)

    def test_excluded_filename_is_detected_after_relocation(self):
        self.write("priv/examples/testing_audit_harness.exs", "Contents outside examples/.\n")
        result = self.run_check("v3.0.0", "--prepare", "--output", "rejected.tar")
        self.assertIn("Hex TAR contains excluded files: priv/examples/testing_audit_harness.exs", result.stderr)
        self.assertFalse((self.root / "rejected.tar").exists())

    def test_archive_build_failure_cannot_pass(self):
        project = (self.root / "mix.exs").read_text()
        self.write("mix.exs", project.replace("deps: [],", 'deps: [{:local_only, path: "local"}],'))
        self.run_check("v3.0.0", "--prepare", reason="Cannot verify Hex TAR")

    def test_rc_preserves_candidate_text_and_checks_prerelease_requirements(self):
        self.write_release("3.0.0-rc.1")
        self.write("README.md", "Until 3.0.0 is on Hex, use the checkout.\n")
        self.run_check("v3.0.0-rc.1", "--prepare", reason="does not admit 3.0.0-rc.1")
        self.write_release("3.0.0-rc.1", ">= 3.0.0-rc.1 and < 4.0.0")
        result = self.run_check("v3.0.0-rc.1", "--prepare", success=True)
        self.assertIs(json.loads(result.stdout)["prerelease"], True)

    def test_uncommitted_changes(self):
        self.write("README.md", "Changed release docs\n")
        self.run_check("v3.0.0", reason="must be clean")

    def test_missing_tag(self):
        self.git("tag", "--delete", "v3.0.0")
        self.run_check("v3.0.0", reason="refs/tags/v3.0.0")

    def test_tag_points_to_different_commit(self):
        self.write("README.md", "New commit\n")
        self.commit()
        self.run_check("v3.0.0", reason="checked-out commit")

    def test_commit_not_merged_to_main(self):
        self.write("README.md", "Branch-only release\n")
        self.commit()
        self.git("tag", "--force", "v3.0.0")
        self.run_check("v3.0.0", reason="merge-base --is-ancestor")

    def test_preparation_does_not_claim_merged_tag(self):
        self.git("tag", "--delete", "v3.0.0")
        self.write("README.md", "Metadata under preparation\n")
        result = self.run_check("v3.0.0", "--prepare", "--output", "prepared.tar", success=True)
        self.assertEqual(json.loads(result.stdout)["mode"], "metadata-only")
        with tarfile.open(self.root / "prepared.tar") as archive:
            with tarfile.open(fileobj=archive.extractfile("contents.tar.gz"), mode="r:gz") as contents:
                self.assertIn("priv/templates/chat_test.eex", contents.getnames())

    def test_workflow_checks_rc_event_flag_and_allows_manual_preview(self):
        self.write_release("3.0.0-rc.1", "~> 3.0.0-rc.1")
        self.commit()
        self.git("tag", "v3.0.0-rc.1")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        script = workflow_shell("Validate release metadata, main ancestry and Hex TAR")
        for event, flag, allowed in [
            ("release", "true", True),
            ("release", "false", False),
            ("workflow_dispatch", "null", True),
        ]:
            with self.subTest(event=event, flag=flag), tempfile.TemporaryDirectory() as temporary:
                output = Path(temporary) / "steps"
                env = dict(os.environ, RUNNER_TEMP=temporary, RELEASE_TAG="v3.0.0-rc.1",
                           RELEASE_EVENT_PRERELEASE=flag, GITHUB_EVENT_NAME=event, GITHUB_OUTPUT=str(output))
                # The fixture runs the workflow with the current lane's guard.
                command = script.replace("python3 bin/release-check", 'python3 "$CHECK_SCRIPT"')
                result = subprocess.run(["bash", "-c", command], cwd=self.root, timeout=30,
                                        env=dict(env, CHECK_SCRIPT=str(CHECK)), capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, allowed, result.stderr)
                if allowed:
                    self.assertIn("prerelease=true\n", output.read_text())
                else:
                    self.assertIn("GitHub prerelease flag must match", result.stderr)
                    self.assertFalse(output.exists())


class ReleaseBaselineTest(unittest.TestCase):
    def test_baseline_reports_all_blockers_and_prepared_copy_passes(self):
        repo = CHECK.parents[1]
        exists = subprocess.run(["git", "cat-file", "-e", f"{BASE}^{{commit}}"], cwd=repo, capture_output=True)
        if exists.returncode:
            self.skipTest(f"{BASE[:7]} is unavailable in this checkout")

        with tempfile.TemporaryDirectory(prefix="exagent-release-baseline-") as temporary:
            checkout = Path(temporary) / "checkout"
            subprocess.run(["git", "clone", "--quiet", "--shared", "--no-tags", "--no-checkout",
                            str(repo), str(checkout)], check=True)
            subprocess.run(["git", "checkout", "--quiet", "--detach", BASE], cwd=checkout, check=True)

            result = run_check(checkout, "v3.0.0", "--prepare")
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual(result.stdout, "")
            self.assertEqual(result.stderr.splitlines(), [
                "Release check failed: docs/changelog.md needs one release heading ## [3.0.0] "
                "as its first release heading (found 2.3.0 first).",
                "Release check failed: Missing .github/release-notes-v3.0.0.md.",
                "Release check failed: Update the pre-release text in README.md:34.",
                "Release check failed: Update the pre-release text in docs/status.md:3, "
                "docs/status.md:10, docs/status.md:14.",
                "Release check failed: Update the pre-release text in docs/guides/getting-started.md:16.",
                "Release check failed: Hex TAR contains excluded files: examples/durable_oban.exs, "
                "examples/framework_evals.exs, examples/framework_scenarios.exs, "
                "examples/testing_audit_harness.exs, examples/zai_anthropic.exs.",
            ])

            for name in ("README.md", "docs/status.md", "docs/guides/getting-started.md"):
                (checkout / name).write_text("# ExAgent 3.0.0\n\nRelease documentation fixture.\n")
            (checkout / "docs/changelog.md").write_text("# Changelog\n\n## [3.0.0]\n\nRelease changes.\n")
            (checkout / ".github/release-notes-v3.0.0.md").write_text("# ExAgent 3.0.0\n\nRelease notes.\n")
            project = checkout / "mix.exs"
            project.write_text(project.read_text().replace("lib priv examples mix.exs",
                                                           "lib priv examples/demo.exs mix.exs"))
            result = run_check(checkout, "v3.0.0", "--prepare")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["commit"], BASE)


class PublicationRecoveryTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="exagent-publish-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.git_root = self.root / "checkout"
        self.git_root.mkdir()
        subprocess.run(["git", "init", "--quiet", str(self.git_root)], check=True)
        package = self.root / "exagent-release"
        package.mkdir()
        (package / "exagent.tar").write_bytes(b"frozen release bytes")
        executable = self.root / "bin"
        executable.mkdir()
        fake = executable / "elixir"
        fake.write_text('#!/bin/sh\nprintf "%s\\n" "$*" > "$FAKE_PUBLISH_CALL"\n'
                        'exit "${FAKE_PUBLISH_EXIT:-0}"\n')
        fake.chmod(0o700)
        self.call = self.root / "publish-call"
        self.env = dict(os.environ, PATH=str(executable) + ":" + os.environ["PATH"],
                        HEX_API_KEY="test-only-key", RELEASE_VERSION="2.0.0",
                        RUNNER_TEMP=str(self.root), FAKE_PUBLISH_CALL=str(self.call))
        self.script = workflow_shell("Publish package and documentation to Hex")
        self.requests = []

    def serve(self, status, body):
        requests = self.requests

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                self.send_response(status)
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        self.addCleanup(worker.join, 2)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}"

    def run_publication(self, status=404, body=b"", success=True):
        origin = self.serve(status, body)
        # Execute the actual workflow shell, with only its public CDN replaced
        # by a loopback fixture and the native publishing CLI replaced by a recorder.
        script = self.script.replace("https://repo.hex.pm", origin)
        result = subprocess.run(["bash", "-c", script], cwd=self.git_root,
                                env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        self.assertNotIn("test-only-key", result.stdout + result.stderr)
        return result

    def test_missing_package_publishes_package_and_docs(self):
        self.run_publication()
        self.assertTrue(self.call.read_text().strip().endswith("-- hex.publish --yes"))
        self.assertEqual(self.requests, ["/tarballs/exagent-2.0.0.tar"])

    def test_only_approved_stable_events_can_publish(self):
        gate = "if: github.event_name == 'release' && steps.metadata.outputs.prerelease == 'false'"
        for step in ("Publish package and documentation to Hex",
                     "Verify the published package bytes and versioned documentation"):
            self.assertIn(gate, workflow_step(step))

    def test_identical_package_recovers_docs_without_replacing_package(self):
        self.run_publication(200, b"frozen release bytes")
        self.assertTrue(self.call.read_text().strip().endswith("-- hex.publish docs --yes"))

    def test_different_published_package_never_calls_publisher(self):
        self.run_publication(200, b"different package", success=False)
        self.assertFalse(self.call.exists())

    def test_server_failure_never_treats_package_as_absent(self):
        self.run_publication(503, success=False)
        self.assertFalse(self.call.exists())

    def test_missing_key_fails_before_network_or_publication(self):
        self.env["HEX_API_KEY"] = ""
        self.run_publication(success=False)
        self.assertFalse(self.requests)
        self.assertFalse(self.call.exists())

    def test_publisher_failure_propagates(self):
        self.env["FAKE_PUBLISH_EXIT"] = "42"
        result = self.run_publication(success=False)
        self.assertEqual(result.returncode, 42)


if __name__ == "__main__":
    unittest.main()
