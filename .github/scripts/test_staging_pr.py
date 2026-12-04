import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, unquote, urlsplit

import staging_pr


BOT = "dependabot-sentry-fix[bot]"
BRANCH = "staging/issue-123-registry-error"
FINAL = "fix/issue-123-registry-error"
TEMPLATE = Path(__file__).resolve().parents[1].joinpath("pull_request_template.md").read_text()


class FakeGitHub:
    """Model the API with real Git objects, but no network or remote mutations."""

    def __init__(self, path):
        self.path = path
        self.refs = {}
        self.commits = {}
        self.prs = []
        self.writes = []
        self.fail_pr = False
        self.verified = True
        self.race = None
        self.truncated = False
        self.pr_number = 456
        self.issue = {"state": "open"}
        self.installation = {"total_count": 1, "repositories": [{"full_name": staging_pr.REPOSITORY}]}
        self.after_commit = None
        self.bot = {"login": BOT, "id": 42, "type": "Bot"}
        self.git("init", "--bare", "--quiet")

    def git(self, *args, data=None, env=None):
        result = subprocess.run(
            ["git", "-C", str(self.path), *args],
            input=data,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
            env=env,
        )
        return result.stdout

    def tree(self, files):
        entries = []
        directories = {}
        for path, value in files.items():
            if "/" in path:
                directory, rest = path.split("/", 1)
                directories.setdefault(directory, {})[rest] = value
            else:
                mode, content = value if isinstance(value, tuple) else ("100644", value)
                sha = self.git("hash-object", "-w", "--stdin", data=content).decode().strip()
                entries.append({"path": path, "mode": mode, "type": "blob", "sha": sha})
        for directory, children in directories.items():
            entries.append({"path": directory, "mode": "040000", "type": "tree", "sha": self.tree(children)})
        return self.make_tree(entries)

    def make_tree(self, entries):
        data = b"".join(
            f'{e["mode"]} {e["type"]} {e["sha"]}\t{e["path"]}'.encode() + b"\0"
            for e in entries
        )
        return self.git("mktree", "-z", data=data).decode().strip()

    def commit(self, tree, parent=None, message="source", bot=False):
        args = ["commit-tree", tree]
        if parent:
            args.extend(["-p", parent])
        env = dict(os.environ, GIT_AUTHOR_NAME=BOT if bot else "Source",
                   GIT_AUTHOR_EMAIL="42+bot@users.noreply.github.com",
                   GIT_COMMITTER_NAME=BOT if bot else "Source",
                   GIT_COMMITTER_EMAIL="42+bot@users.noreply.github.com")
        sha = self.git(*args, data=message.encode(), env=env).decode().strip()
        identity = self.bot if bot else {"login": "source", "id": 43, "type": "User"}
        self.commits[sha] = {
            "sha": sha,
            "author": dict(identity),
            "committer": dict(identity),
            "parents": [{"sha": parent, "url": "https://api.github.com/parent"}] if parent else [],
            "commit": {
                "message": message,
                "author": {"name": BOT if bot else "Source"},
                "committer": {"name": BOT if bot else "Source"},
                "tree": {"sha": tree},
                "verification": {"verified": bot and self.verified, "reason": "valid" if bot else "unsigned"},
            },
        }
        return sha

    def request(self, method, path, body=None, missing_ok=False):
        if method != "GET":
            self.writes.append((method, path, copy.deepcopy(body)))
        if path == "/installation/repositories?per_page=100":
            return self.installation
        if path == f"/users/{BOT}":
            return dict(self.bot)
        prefix = f"/repos/{staging_pr.REPOSITORY}"
        if not path.startswith(prefix + "/"):
            raise AssertionError(path)
        path = path[len(prefix):]
        if method == "GET" and path.startswith("/issues/"):
            return self.issue
        if method == "GET" and path.startswith("/git/ref/heads/"):
            branch = unquote(path[len("/git/ref/heads/"):])
            if branch not in self.refs:
                if missing_ok:
                    return None
                raise staging_pr.HandoffError("Missing source branch")
            return {"object": {"sha": self.refs[branch], "type": "commit"}}
        if method == "GET" and path.startswith("/commits/"):
            return copy.deepcopy(self.commits[path[len("/commits/"):]])
        if method == "GET" and path.startswith("/compare/"):
            base, head = path[len("/compare/"):].split("...")[0:2]
            head = head.split("?")[0]
            base = self.refs.get(base, base)
            head = self.refs.get(head, head)
            merge_base = self.git("merge-base", base, head).decode().strip()
            status = "identical" if base == head else "ahead" if merge_base == base else "diverged"
            return {"status": status, "merge_base_commit": {"sha": merge_base}}
        if method == "GET" and path.startswith("/git/trees/"):
            sha = path[len("/git/trees/"):].split("?")[0]
            entries = []
            for line in self.git("ls-tree", "-r", "-t", "-z", sha).split(b"\0"):
                if line:
                    meta, name = line.split(b"\t", 1)
                    mode, kind, oid = meta.decode().split()
                    entries.append({"path": name.decode(), "mode": mode, "type": kind, "sha": oid})
            return {"tree": entries, "truncated": self.truncated}
        if method == "POST" and path == "/git/trees":
            return {"sha": self.make_tree(body["tree"])}
        if method == "POST" and path == "/git/commits":
            assert set(body) == {"message", "tree", "parents"}, "Custom identities would prevent bot signing"
            assert len(body["parents"]) == 1
            sha = self.commit(body["tree"], body["parents"][0], body["message"], bot=True)
            if self.after_commit:
                self.after_commit()
            return {"sha": sha}
        if method == "POST" and path == "/git/refs":
            branch = body["ref"].removeprefix("refs/heads/")
            if branch in self.refs:
                raise staging_pr.HandoffError("Ref already exists")
            self.refs[branch] = body["sha"]
            return {}
        if method == "PATCH" and path.startswith("/git/refs/heads/"):
            branch = unquote(path[len("/git/refs/heads/"):])
            if self.race:
                self.refs[branch] = self.race
            assert body["force"] is False
            parent = self.commits[body["sha"]]["parents"][0]["sha"]
            if parent != self.refs[branch]:
                raise staging_pr.HandoffError("Concurrent branch change")
            self.refs[branch] = body["sha"]
            return {}
        if method == "GET" and path.startswith("/pulls?"):
            query = parse_qs(urlsplit(path).query)
            assert query["state"] == ["all"]
            return copy.deepcopy(self.prs) if query.get("page") == ["1"] else []
        if method == "POST" and path == "/pulls":
            if self.fail_pr:
                raise staging_pr.HandoffError("Simulated PR creation failure")
            pr = {
                **body, "number": self.pr_number, "state": "open", "user": dict(self.bot),
                "base": {"ref": "main", "repo": {"full_name": staging_pr.REPOSITORY}},
                "head": {"ref": FINAL, "repo": {"full_name": staging_pr.REPOSITORY}},
            }
            self.prs.append(pr)
            return pr
        raise AssertionError((method, path, body))


class HandoffTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.api = FakeGitHub(Path(self.temp.name))
        self.base_files = {"a.txt": b"original\n", "keep.txt": b"keep\n"}
        self.base = self.api.commit(self.api.tree(self.base_files))
        self.api.refs["main"] = self.base
        self.source = self.stage({**self.base_files, "a.txt": b"fixed\n"})

    def stage(self, files, parent=None):
        parent = parent or self.api.refs.get(BRANCH, self.base)
        sha = self.api.commit(self.api.tree(files), parent, message=f"source {len(self.api.commits)}")
        self.api.refs[BRANCH] = sha
        return sha

    def run_handoff(self, sha=None):
        return staging_pr.handoff(self.api, BRANCH, sha or self.source, TEMPLATE)

    def assert_no_ref_write(self):
        self.assertFalse(any("/git/refs" in path or path.endswith("/pulls") for _, path, _ in self.api.writes))

    def test_initial_handoff_preserves_template_and_uses_only_bot_commit(self):
        self.run_handoff()
        final = self.api.commits[self.api.refs[FINAL]]
        self.assertEqual([self.base], [parent["sha"] for parent in final["parents"]])
        self.assertEqual(final["commit"]["tree"], self.api.commits[self.source]["commit"]["tree"])
        self.assertEqual(BOT, final["author"]["login"])
        body = self.api.prs[0]["body"]
        for line in TEMPLATE.splitlines():
            self.assertIn(line, body)
        self.assertIn("Fixes #123", body)
        self.assertEqual("Fix issue #123: registry error", self.api.prs[0]["title"])

    def test_append_only_update_with_binary_mode_deletion_and_directory_change(self):
        self.run_handoff()
        old = self.api.refs[FINAL]
        body = self.api.prs[0]["body"] + "\nReviewer notes\n"
        self.api.prs[0]["body"] = body
        latest = self.stage({"a.txt/child": b"\x00\xff", "tool": ("100755", b"#!/bin/sh\n")})
        self.run_handoff(latest)
        final = self.api.commits[self.api.refs[FINAL]]
        self.assertEqual([old], [parent["sha"] for parent in final["parents"]])
        self.assertEqual(final["commit"]["tree"], self.api.commits[latest]["commit"]["tree"])
        self.assertEqual(body, self.api.prs[0]["body"])
        self.assertEqual(1, len(self.api.prs))

    def test_duplicate_and_stale_runs_are_idempotent_and_reconcile_latest_source(self):
        latest = self.stage({**self.base_files, "a.txt": b"latest\n"})
        self.run_handoff()
        head = self.api.refs[FINAL]
        self.assertEqual(self.api.commits[latest]["commit"]["tree"], self.api.commits[head]["commit"]["tree"])
        self.api.writes.clear()
        self.run_handoff(self.source)
        self.assertEqual([], self.api.writes)

    def test_recovers_branch_after_pr_creation_failure(self):
        self.api.fail_pr = True
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        head = self.api.refs[FINAL]
        self.api.fail_pr = False
        self.run_handoff()
        self.assertEqual(head, self.api.refs[FINAL])
        self.assertEqual(1, len(self.api.prs))

    def test_rejects_rewritten_staging_after_a_sync(self):
        self.run_handoff()
        rewritten = self.stage({**self.base_files, "a.txt": b"rewritten\n"}, parent=self.base)
        self.api.writes.clear()
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff(rewritten)
        self.assertEqual([], self.api.writes)

    def test_rejects_event_sha_not_in_current_source_history(self):
        rewritten = self.stage({"a.txt": b"rewritten\n"}, parent=self.base)
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assertEqual(rewritten, self.api.refs[BRANCH])
        self.assertEqual([], self.api.writes)

    def test_unrelated_main_changes_are_preserved(self):
        files = {**self.base_files, "other.txt": b"new main content\n"}
        self.api.refs["main"] = self.api.commit(self.api.tree(files), self.base)
        self.run_handoff()
        expected = self.api.tree({**files, "a.txt": b"fixed\n"})
        self.assertEqual(expected, self.api.commits[self.api.refs[FINAL]]["commit"]["tree"]["sha"])

    def test_main_conflict_fails_before_ref_creation(self):
        self.api.refs["main"] = self.api.commit(self.api.tree({**self.base_files, "a.txt": b"main\n"}), self.base)
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assert_no_ref_write()

    def test_rejects_unmanaged_or_externally_edited_final_branch(self):
        for managed in (False, True):
            with self.subTest(managed=managed):
                if managed:
                    self.api.refs.pop(FINAL, None)
                    self.run_handoff()
                parent = self.api.refs.get(FINAL, self.base)
                self.api.refs[FINAL] = self.api.commit(self.api.tree({"a.txt": b"external\n"}), parent)
                self.api.writes.clear()
                with self.assertRaises(staging_pr.HandoffError):
                    self.run_handoff()
                self.assertEqual([], self.api.writes)

    def test_requires_verified_bot_identity_before_exposing_new_commit(self):
        self.api.verified = False
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assert_no_ref_write()

    def test_unsigned_or_spoofed_bot_commit_is_not_adopted(self):
        self.run_handoff()
        head = self.api.refs[FINAL]
        for field in ("author", "committer", "verification"):
            original = copy.deepcopy(self.api.commits[head])
            with self.subTest(field=field):
                if field == "verification":
                    self.api.commits[head]["commit"][field]["verified"] = False
                else:
                    self.api.commits[head][field]["id"] = 999
                self.api.writes.clear()
                with self.assertRaises(staging_pr.HandoffError):
                    self.run_handoff()
                self.assertEqual([], self.api.writes)
            self.api.commits[head] = original

    def test_rejects_closed_pr_wrong_author_base_or_protected_pr(self):
        self.run_handoff()
        original = copy.deepcopy(self.api.prs[0])
        cases = [
            {"state": "closed"},
            {"user": {"login": "someone", "id": 900, "type": "User"}},
            {"base": {"ref": "other", "repo": {"full_name": staging_pr.REPOSITORY}}},
            {"number": 17133},
            {"body": "Removed closing reference"},
        ]
        for change in cases:
            with self.subTest(change=change):
                self.api.prs[0] = {**original, **change}
                self.api.writes.clear()
                with self.assertRaises(staging_pr.HandoffError):
                    self.run_handoff()
                self.assertEqual([], self.api.writes)

    def test_rejects_workflow_edits_even_when_newer_source_is_selected(self):
        self.stage({**self.base_files, ".github/workflows/evil.yml": b"workflow"})
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assertEqual([], self.api.writes)

    def test_truncated_trees_fail_closed(self):
        self.api.truncated = True
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assertEqual([], self.api.writes)

    def test_empty_subtrees_are_not_silently_removed(self):
        tree = self.api.make_tree([
            {"path": "empty", "mode": "040000", "type": "tree", "sha": self.api.tree({})},
        ])
        source = self.api.commit(tree, self.source)
        self.api.refs[BRANCH] = source
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff(source)
        self.assertEqual([], self.api.writes)

    def test_concurrent_final_branch_update_is_not_overwritten(self):
        self.run_handoff()
        previous = self.api.refs[FINAL]
        self.api.race = self.api.commit(self.api.tree({"a.txt": b"other"}), previous)
        latest = self.stage({**self.base_files, "a.txt": b"latest\n"})
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff(latest)
        self.assertEqual(self.api.race, self.api.refs[FINAL])

    def test_no_changes_does_not_create_empty_pr(self):
        sha = self.stage(self.base_files)
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff(sha)
        self.assert_no_ref_write()

    def test_metadata_only_forward_update_is_recorded_once(self):
        self.run_handoff()
        old = self.api.refs[FINAL]
        latest = self.stage({**self.base_files, "a.txt": b"fixed\n"})
        self.run_handoff(latest)
        head = self.api.refs[FINAL]
        self.assertNotEqual(old, head)
        self.assertEqual(self.api.commits[old]["commit"]["tree"], self.api.commits[head]["commit"]["tree"])
        self.api.writes.clear()
        self.run_handoff(latest)
        self.assertEqual([], self.api.writes)

    def test_symlink_and_git_tree_sort_order_preserve_exact_tree(self):
        files = {
            **self.base_files,
            "link": ("120000", b"a.txt"),
            "dir.ext": b"before directory",
            "dir/file": b"nested",
        }
        source = self.stage(files)
        self.api.refs["main"] = self.api.commit(self.api.tree({**self.base_files, "new": b"main"}), self.base)
        self.run_handoff(source)
        expected = self.api.tree({**files, "new": b"main"})
        self.assertEqual(expected, self.api.commits[self.api.refs[FINAL]]["commit"]["tree"]["sha"])

    def test_deleting_all_files_preserves_empty_tree(self):
        self.run_handoff()
        source = self.stage({})
        self.run_handoff(source)
        self.assertEqual(self.api.tree({}), self.api.commits[self.api.refs[FINAL]]["commit"]["tree"]["sha"])

    def test_staging_change_during_publication_fails_before_ref_write(self):
        self.api.after_commit = lambda: self.stage({**self.base_files, "a.txt": b"next"})
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assert_no_ref_write()

    def test_rejects_multiple_prs_or_missing_pr_branch(self):
        self.run_handoff()
        self.api.writes.clear()
        self.api.prs.append(copy.deepcopy(self.api.prs[0]))
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.api.prs.pop()
        del self.api.refs[FINAL]
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assertEqual([], self.api.writes)

    def test_rejects_broad_token_or_non_issue(self):
        self.api.installation["total_count"] = 2
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.api.installation["total_count"] = 1
        for issue in ({"state": "closed"}, {"state": "open", "pull_request": {}}):
            self.api.issue = issue
            with self.assertRaises(staging_pr.HandoffError):
                self.run_handoff()
        self.assertEqual([], self.api.writes)

    def test_signed_head_with_mismatched_metadata_is_not_adopted(self):
        self.run_handoff()
        original = self.api.refs[FINAL]
        raw = self.api.commits[original]["commit"]
        for metadata in (
            {"version": 1, "branch": "staging/issue-456-other", "source": self.source, "parent": original},
            {"version": 1, "branch": BRANCH, "source": self.source, "parent": self.base},
        ):
            with self.subTest(metadata=metadata):
                self.api.refs[FINAL] = self.api.commit(
                    raw["tree"]["sha"], original,
                    staging_pr.MARKER + json.dumps(metadata), bot=True,
                )
                self.api.writes.clear()
                with self.assertRaises(staging_pr.HandoffError):
                    self.run_handoff()
                self.assertEqual([], self.api.writes)

    def test_workflow_file_replacement_and_main_directory_conflict_fail_closed(self):
        self.api.refs["main"] = self.api.commit(
            self.api.tree({**self.base_files, "added/file": b"main"}), self.base,
        )
        self.stage({**self.base_files, "added": b"source"})
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assertEqual([], self.api.writes)
        self.api.refs[BRANCH] = self.source
        self.stage({**self.base_files, ".github/workflows": ("120000", b"elsewhere")})
        with self.assertRaises(staging_pr.HandoffError):
            self.run_handoff()
        self.assertEqual([], self.api.writes)


class EventTest(unittest.TestCase):
    def event(self):
        return {
            "action": "completed",
            "repository": {"full_name": staging_pr.REPOSITORY},
            "workflow_run": {
                "path": ".github/workflows/staging-pr-signal.yml",
                "event": "push", "conclusion": "success",
                "head_repository": {"full_name": staging_pr.REPOSITORY},
                "head_branch": BRANCH, "head_sha": "a" * 40,
            },
        }

    def validate(self, event):
        return staging_pr.validate_event(
            event, staging_pr.REPOSITORY,
            f"{staging_pr.REPOSITORY}/.github/workflows/staging-pr-handoff.yml@refs/heads/main",
        )

    def test_accepts_only_expected_completed_push_signal(self):
        self.assertEqual((BRANCH, "a" * 40), self.validate(self.event()))

    def test_rejects_wrong_repository_path_event_conclusion_branch_or_sha(self):
        for key, value in [
            ("path", "other.yml"), ("event", "pull_request"), ("conclusion", "failure"),
            ("head_repository", {"full_name": "someone/fork"}),
            ("head_branch", "staging/issue-1-$(id)"), ("head_branch", "staging/issue-01-slug"),
            ("head_branch", "staging/issue-1-slug/other"), ("head_sha", "-bad"),
        ]:
            with self.subTest(key=key, value=value):
                event = self.event()
                event["workflow_run"][key] = value
                with self.assertRaises(staging_pr.HandoffError):
                    self.validate(event)

    def test_rejects_untrusted_publisher_context(self):
        with self.assertRaises(staging_pr.HandoffError):
            staging_pr.validate_event(self.event(), staging_pr.REPOSITORY, "branch")

    def test_preflight_validates_app_id_without_requesting_a_token(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp, "event.json")
            path.write_text(json.dumps(self.event()))
            env = {
                "GITHUB_EVENT_PATH": str(path),
                "GITHUB_REPOSITORY": staging_pr.REPOSITORY,
                "GITHUB_WORKFLOW_REF":
                    f"{staging_pr.REPOSITORY}/.github/workflows/staging-pr-handoff.yml@refs/heads/main",
                "GITHUB_REF": "refs/heads/main",
                "APP_ID": "6016590",
                "PRIVATE_KEY_CONFIGURED": "true",
            }
            command = [sys.executable, str(Path(staging_pr.__file__)), "validate"]
            result = subprocess.run(command, env=env, capture_output=True)
            self.assertEqual(0, result.returncode, result.stderr)
            for key, value in [
                ("APP_ID", "1"), ("PRIVATE_KEY_CONFIGURED", "false"),
                ("PRIVATE_KEY_CONFIGURED", None), ("GITHUB_REF", "refs/heads/staging/issue-1-slug"),
            ]:
                with self.subTest(key=key, value=value):
                    bad = {k: v for k, v in env.items() if k != key}
                    if value is not None:
                        bad[key] = value
                    result = subprocess.run(command, env=bad, capture_output=True)
                    self.assertNotEqual(0, result.returncode)
            env.update(APP_ID="6016590", APP_SLUG="different-app", APP_TOKEN="test-token")
            result = subprocess.run(command[:-1], env=env, capture_output=True)
            self.assertNotEqual(0, result.returncode)
            self.assertIn(b"Token belongs to the wrong app", result.stderr)
            self.assertNotIn(b"test-token", result.stderr)

    def workflow_step_envs(self):
        workflow = Path(staging_pr.__file__).resolve().parents[1] / "workflows" / "staging-pr-handoff.yml"
        steps, current, in_env = {}, None, False
        for line in workflow.read_text().splitlines():
            stripped = line.strip()
            if stripped.startswith("- "):
                current, in_env = None, False
            if stripped.startswith("run: python3 .github/scripts/staging_pr.py"):
                current = stripped.split("staging_pr.py", 1)[1].split()
                steps[tuple(current)] = []
            elif current is not None and stripped == "env:":
                in_env = True
            elif in_env and ":" in stripped and line.startswith(" " * 10):
                steps[tuple(current)].append(stripped.split(":", 1)[0])
        return steps

    def test_each_workflow_step_env_satisfies_its_preflight(self):
        steps = self.workflow_step_envs()
        self.assertEqual({("validate",), ()}, set(steps))
        fake_values = {
            "APP_ID": "6016590", "APP_SLUG": staging_pr.APP_SLUG,
            "APP_TOKEN": "test-token", "PRIVATE_KEY_CONFIGURED": "true",
        }
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp, "event.json")
            path.write_text(json.dumps(self.event()))
            runner_env = {
                "GITHUB_EVENT_PATH": str(path),
                "GITHUB_REPOSITORY": staging_pr.REPOSITORY,
                "GITHUB_WORKFLOW_REF":
                    f"{staging_pr.REPOSITORY}/.github/workflows/staging-pr-handoff.yml@refs/heads/main",
                "GITHUB_REF": "refs/heads/main",
            }
            for args, keys in steps.items():
                with self.subTest(args=args):
                    env = dict(runner_env, **{key: fake_values[key] for key in keys})
                    with patch.dict(os.environ, env, clear=True), \
                            patch.object(sys, "argv", ["staging_pr.py", *args]), \
                            patch("staging_pr.handoff") as handoff:
                        staging_pr.main()
                    self.assertEqual(not args, handoff.called)
            self.assertNotIn("PRIVATE_KEY_CONFIGURED", steps[()])


class APIErrorTest(unittest.TestCase):
    def test_api_errors_are_sanitized_and_mutations_are_not_retried(self):
        for error in (
            HTTPError("https://api.github.com/example", 403, "sensitive response", {}, None),
            URLError("sensitive connection details"),
        ):
            with self.subTest(error=type(error).__name__), patch("staging_pr.build_opener") as build:
                build.return_value.open.side_effect = error
                api = staging_pr.GitHub("test-token")
                with self.assertRaises(staging_pr.HandoffError) as caught:
                    api.request("POST", "/repos/example/git/refs", {"sha": "a" * 40})
                self.assertNotIn("sensitive", str(caught.exception))
                self.assertNotIn("test-token", str(caught.exception))
                self.assertEqual(1, build.return_value.open.call_count)


if __name__ == "__main__":
    unittest.main()
