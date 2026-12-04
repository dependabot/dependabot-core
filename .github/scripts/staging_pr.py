"""Publish repository objects as append-only, signed GitHub App commits."""

import hashlib
import json
import os
from pathlib import Path
import re
import sys
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlencode
from urllib.request import build_opener, HTTPRedirectHandler, Request


REPOSITORY = "dependabot/dependabot-core"
APP_SLUG = "dependabot-sentry-fix"
BOT = f"{APP_SLUG}[bot]"
BRANCH_PATTERN = re.compile(r"staging/issue-([1-9][0-9]*)-([a-z0-9]+(?:-[a-z0-9]+)*)", re.ASCII)
SHA_PATTERN = re.compile(r"[0-9a-f]{40}", re.ASCII)
MARKER = "Staging-PR-Handoff: "


class HandoffError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise HandoffError(message)


def checked_sha(value):
    require(isinstance(value, str) and SHA_PATTERN.fullmatch(value), "Invalid object SHA")
    return value


def parse_branch(branch):
    require(isinstance(branch, str) and len(branch) <= 200, "Invalid staging branch")
    match = BRANCH_PATTERN.fullmatch(branch)
    require(match is not None, "Expected staging/issue-<n>-<slug>")
    return match.groups()


def validate_event(event, repository, workflow_ref):
    require(repository == REPOSITORY, "Unexpected publisher repository")
    require(
        workflow_ref == f"{REPOSITORY}/.github/workflows/staging-pr-handoff.yml@refs/heads/main",
        "Publisher must run its default-branch workflow",
    )
    run = event.get("workflow_run", {})
    require(
        event.get("action") == "completed"
        and event.get("repository", {}).get("full_name") == REPOSITORY
        and run.get("head_repository", {}).get("full_name") == REPOSITORY
        and run.get("path") == ".github/workflows/staging-pr-signal.yml"
        and run.get("event") == "push"
        and run.get("conclusion") == "success",
        "Unexpected staging workflow event",
    )
    branch = run.get("head_branch")
    parse_branch(branch)
    return branch, checked_sha(run.get("head_sha"))


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise HandoffError("GitHub API redirects are not permitted")


class GitHub:
    def __init__(self, token):
        self.token = token
        self.opener = build_opener(NoRedirect())

    def request(self, method, path, body=None, missing_ok=False):
        require(path.startswith("/") and not path.startswith("//"), "Invalid API path")
        request = Request(
            "https://api.github.com" + path,
            method=method,
            data=json.dumps(body).encode() if body is not None else None,
            headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "application/vnd.github+json",
                "Content-Type": "application/json",
                "X-GitHub-Api-Version": "2022-11-28",
                "User-Agent": "staging-pr-handoff",
            },
        )
        try:
            with self.opener.open(request, timeout=30) as response:
                return json.load(response)
        except HTTPError as error:
            if missing_ok and error.code == 404:
                return None
            # Do not log request headers, response bodies, or untrusted API messages.
            raise HandoffError(f"GitHub API {method} failed (HTTP {error.code}); rerun after investigation") from None
        except URLError:
            # Mutations are deliberately not retried after uncertain delivery.
            raise HandoffError("GitHub API connection failed; inspect state before rerunning") from None


def repo_request(api, method, path, body=None, missing_ok=False):
    return api.request(method, f"/repos/{REPOSITORY}{path}", body, missing_ok=missing_ok)


def ref_sha(api, branch, missing_ok=False):
    ref = repo_request(api, "GET", "/git/ref/heads/" + quote(branch, safe=""), missing_ok=missing_ok)
    if ref is None:
        return None
    require(ref["object"]["type"] == "commit", "Branch does not reference a commit")
    return checked_sha(ref["object"]["sha"])


def compare(api, base, head):
    return repo_request(api, "GET", f"/compare/{checked_sha(base)}...{checked_sha(head)}?per_page=1")


def require_forward(api, base, head):
    require(compare(api, base, head)["status"] in ("ahead", "identical"), "Staging history was rewritten")


def verified_bot_commit(api, sha, bot):
    commit = repo_request(api, "GET", f"/commits/{checked_sha(sha)}")
    raw = commit["commit"]
    require(
        all((commit.get(field) or {}).get("id") == bot["id"]
            and (commit.get(field) or {}).get("login") == BOT
            and raw[field]["name"] == BOT for field in ("author", "committer"))
        and raw["verification"]["verified"] is True
        and raw["verification"]["reason"] == "valid",
        "Commit is not verified and authored/committed by the expected app",
    )
    require(len(commit["parents"]) == 1, "Managed commits must have exactly one parent")
    return commit


def managed_source(api, head, branch, bot):
    commit = verified_bot_commit(api, head, bot)
    lines = commit["commit"]["message"].splitlines()
    require(lines and lines[-1].startswith(MARKER), "Refusing an unmanaged final branch")
    try:
        metadata = json.loads(lines[-1][len(MARKER):])
    except json.JSONDecodeError:
        raise HandoffError("Invalid managed-commit metadata") from None
    require(
        isinstance(metadata, dict)
        and set(metadata) == {"version", "branch", "source", "parent"}
        and metadata["version"] == 1
        and metadata["branch"] == branch
        and metadata["parent"] == commit["parents"][0]["sha"],
        "Final branch does not belong to this staging handoff",
    )
    return checked_sha(metadata["source"])


def read_tree(api, commit_sha, known_trees):
    commit = repo_request(api, "GET", f"/commits/{checked_sha(commit_sha)}")
    tree_sha = checked_sha(commit["commit"]["tree"]["sha"])
    tree = repo_request(api, "GET", f"/git/trees/{tree_sha}?recursive=1")
    require(tree.get("truncated") is False, "Repository tree is truncated")
    known_trees.add(tree_sha)
    files = {}
    directories = set()
    for entry in tree["tree"]:
        checked_sha(entry["sha"])
        if entry["type"] == "tree":
            known_trees.add(entry["sha"])
            directories.add(entry["path"])
        else:
            require(
                (entry["type"], entry["mode"]) in {
                    ("blob", "100644"), ("blob", "100755"), ("blob", "120000"), ("commit", "160000")
                },
                "Unsupported Git tree entry",
            )
            path = entry["path"]
            require(
                isinstance(path, str) and path
                and all(part not in ("", ".", "..", ".git") for part in path.split("/"))
                and "\0" not in path and path not in files,
                "Invalid Git tree path",
            )
            files[path] = {key: entry[key] for key in ("mode", "type", "sha")}
    populated = set()
    for path in files:
        parts = path.split("/")
        populated.update("/".join(parts[:i]) for i in range(1, len(parts)))
    require(directories == populated, "Empty or malformed directory trees are not supported")
    return tree_sha, files


def apply_delta(previous, source, final):
    result = dict(final)
    for path in previous.keys() | source.keys():
        old, new = previous.get(path), source.get(path)
        if old == new:
            continue
        require(
            path not in (".github", ".github/workflows") and not path.startswith(".github/workflows/"),
            "Workflow-file changes are not permitted",
        )
        require(final.get(path) == old, "Staging changes conflict with the final branch")
        if new is None:
            result.pop(path, None)
        else:
            result[path] = new
    # A path-level delta must not discard an independently added file/directory.
    for path in result:
        parts = path.split("/")
        require(not any("/".join(parts[:i]) in result for i in range(1, len(parts))), "File/directory conflict")
    return result


def write_tree(api, files, known_trees):
    directories = {}
    entries = []
    for path, entry in files.items():
        if "/" in path:
            directory, rest = path.split("/", 1)
            directories.setdefault(directory, {})[rest] = entry
        else:
            entries.append({"path": path, **entry})
    for directory, children in directories.items():
        entries.append({
            "path": directory, "mode": "040000", "type": "tree",
            "sha": write_tree(api, children, known_trees),
        })
    entries.sort(key=lambda e: (e["path"] + ("/" if e["type"] == "tree" else "")).encode())
    content = b"".join(
        e["mode"].lstrip("0").encode() + b" " + e["path"].encode() + b"\0" + bytes.fromhex(e["sha"])
        for e in entries
    )
    sha = hashlib.sha1(b"tree " + str(len(content)).encode() + b"\0" + content).hexdigest()
    if sha not in known_trees:
        created = repo_request(api, "POST", "/git/trees", {"tree": entries})
        require(created["sha"] == sha, "GitHub returned an unexpected tree")
        known_trees.add(sha)
    return sha


def find_pr(api, final, issue, bot):
    prs = []
    page = 1
    while True:
        query = urlencode({"head": f"dependabot:{final}", "state": "all", "per_page": 100, "page": page})
        batch = repo_request(api, "GET", f"/pulls?{query}")
        prs.extend(batch)
        if len(batch) < 100:
            break
        page += 1
    require(len(prs) <= 1, "Final branch has multiple historical PRs")
    if not prs:
        return None
    pr = prs[0]
    require(
        pr["number"] != 17133
        and pr["state"] == "open"
        and pr["user"]["login"] == BOT and pr["user"]["id"] == bot["id"]
        and pr["head"]["repo"]["full_name"] == REPOSITORY and pr["head"]["ref"] == final
        and pr["base"]["repo"]["full_name"] == REPOSITORY and pr["base"]["ref"] == "main"
        and re.search(rf"(?im)^Fixes #{issue}\s*$", pr.get("body") or ""),
        "Refusing a closed, unmanaged, protected, or incompatible PR",
    )
    return pr


def pr_body(template, issue):
    additions = {
        "### What are you trying to accomplish?":
            f"Address issue #{issue} using the staged changes.\n\nFixes #{issue}",
        "### Anything you want to highlight for special attention from reviewers?":
            "The app publishes append-only snapshots; the original staging commits are not imported.",
        "### How will you know you've accomplished your goal?":
            "Validation evidence must be supplied by the contributor. This handoff does not run the staged code.",
    }
    for heading, content in additions.items():
        require(template.count(heading) == 1, "PR template changed; update the handoff's template handling")
        template = template.replace(heading, f"{heading}\n\n{content}")
    return template


def handoff(api, branch, event_sha, template):
    issue, slug = parse_branch(branch)
    checked_sha(event_sha)
    final = branch.replace("staging/", "fix/", 1)
    installation = api.request("GET", "/installation/repositories?per_page=100")
    require(
        installation["total_count"] == 1
        and [repo["full_name"] for repo in installation["repositories"]] == [REPOSITORY],
        "App token must be restricted to this repository",
    )
    bot = api.request("GET", f"/users/{BOT}")
    require(bot["login"] == BOT and bot["type"] == "Bot", "Unexpected bot account")
    issue_data = repo_request(api, "GET", f"/issues/{issue}")
    require(issue_data["state"] == "open" and "pull_request" not in issue_data, "Expected an open issue")
    body = pr_body(template, issue)
    source = ref_sha(api, branch)
    require_forward(api, event_sha, source)
    main = ref_sha(api, "main")
    head = ref_sha(api, final, missing_ok=True)
    pr = find_pr(api, final, issue, bot)
    require(head is not None or pr is None, "PR branch is missing")
    if head:
        previous = managed_source(api, head, branch, bot)
        require_forward(api, previous, source)
    else:
        previous = checked_sha(compare(api, main, source)["merge_base_commit"]["sha"])
    parent = head or main
    if previous != source:
        known_trees = set()
        _, before = read_tree(api, previous, known_trees)
        _, staged = read_tree(api, source, known_trees)
        _, current = read_tree(api, parent, known_trees)
        merged = apply_delta(before, staged, current)
        require(head is not None or merged != current, "No changes to publish")
        tree = write_tree(api, merged, known_trees)
        metadata = {"version": 1, "branch": branch, "source": source, "parent": parent}
        message = f"Sync issue #{issue}: {slug.replace('-', ' ')}\n\n{MARKER}{json.dumps(metadata, sort_keys=True)}"
        created = repo_request(api, "POST", "/git/commits", {
            "message": message, "tree": tree, "parents": [parent],
        })
        commit = checked_sha(created["sha"])
        verified = verified_bot_commit(api, commit, bot)
        require(
            verified["commit"]["tree"]["sha"] == tree
            and [entry["sha"] for entry in verified["parents"]] == [parent]
            and verified["commit"]["message"] == message,
            "GitHub returned an unexpected commit",
        )
        # Recheck mutable state immediately before publishing. Non-force ref updates
        # also reject concurrent fast-forward commits made after this check.
        require(ref_sha(api, branch) == source, "Staging changed during publication; rerun")
        require(ref_sha(api, final, missing_ok=True) == head, "Final branch changed during publication")
        find_pr(api, final, issue, bot)
        if head:
            repo_request(api, "PATCH", "/git/refs/heads/" + quote(final, safe=""), {"sha": commit, "force": False})
        else:
            repo_request(api, "POST", "/git/refs", {"ref": f"refs/heads/{final}", "sha": commit})
        head = commit
    require(head is not None, "No changes to publish")
    require(ref_sha(api, final) == head, "Final branch changed before PR publication")
    pr = find_pr(api, final, issue, bot)
    if pr is None:
        pr = repo_request(api, "POST", "/pulls", {
            "head": final, "base": "main", "title": f"Fix issue #{issue}: {slug.replace('-', ' ')}", "body": body,
        })
        require(
            pr["user"]["login"] == BOT and pr["user"]["id"] == bot["id"],
            "PR was not created by the expected app",
        )
    print(f"Handoff ready: {final}")


def main():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    branch, sha = validate_event(event, os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_WORKFLOW_REF"])
    require(os.environ.get("APP_ID") == "6016590", "Expected app ID 6016590")
    require(os.environ.get("GITHUB_REF") == "refs/heads/main", "Publisher must run on refs/heads/main")
    if sys.argv[1:] == ["validate"]:
        # Only the pre-token step receives this flag; publishing needs a minted token instead.
        require(
            os.environ.get("PRIVATE_KEY_CONFIGURED") == "true",
            "Private key is not available; configure it as a dependabot-sentry-fix environment secret",
        )
        print("Staging event validated")
        return
    require(not sys.argv[1:], "Unexpected arguments")
    require(os.environ.get("APP_SLUG") == APP_SLUG, "Token belongs to the wrong app")
    token = os.environ.pop("APP_TOKEN")
    require(bool(token), "App token is missing")
    template = Path(__file__).resolve().parents[1].joinpath("pull_request_template.md").read_text()
    handoff(GitHub(token), branch, sha, template)


if __name__ == "__main__":
    try:
        main()
    except (HandoffError, KeyError, TypeError, ValueError, OSError) as error:
        # Unexpected data also fails the job; never dump event data or credentials.
        message = str(error) if isinstance(error, HandoffError) else type(error).__name__
        print(f"Handoff failed: {message}", file=sys.stderr)
        sys.exit(1)
