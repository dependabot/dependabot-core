# App-authored staging PRs

Push changes to `staging/issue-<n>-<slug>`, where `<n>` is an open issue number
without leading zeros and `<slug>` contains lowercase letters, digits, and
single hyphens between words. For example, `staging/issue-123-registry-error`
maps to `fix/issue-123-registry-error`, targeting `main`. The complete staging
branch name must be at most 200 characters.

The handoff creates the final branch and PR as `dependabot-sentry-fix[bot]`.
It creates signed commits through the GitHub API without custom author,
committer, or signature fields, then checks the returned signature and both
bot identities before publishing a ref. Staging commits are **not** merged or
cherry-picked into the final history. All final commits have exactly one
parent: the previous final head, or `main` for the first commit.

## Administrator setup

After the workflows and scripts have landed on `main`, an administrator must
complete these steps **in order**:

1. Create the `dependabot-sentry-fix` Actions environment (Settings →
   Environments). Under **Deployment branches and tags**, choose **Selected
   branches and tags** and add only the branch rule `main`. Disable
   **Allow administrators to bypass configured protection rules**.
2. Verify the restriction before adding any secret, for example with
   `gh api repos/dependabot/dependabot-core/environments/dependabot-sentry-fix`
   (expect `custom_branch_policies: true`) and
   `gh api repos/dependabot/dependabot-core/environments/dependabot-sentry-fix/deployment-branch-policies`
   (expect exactly one `branch` policy named `main`).
3. Add the remaining settings:

| Kind | Scope | Name | Value |
| --- | --- | --- | --- |
| Variable | Repository | `DEPENDABOT_SENTRY_FIX_APP_ID` | `6016590` |
| Secret | `dependabot-sentry-fix` environment **only** | `DEPENDABOT_SENTRY_FIX_PRIVATE_KEY` | The private key for `dependabot-sentry-fix` |

The private key must **not** also exist as a repository or organization
secret. Any workflow on any branch, including a staging branch's own workflow
files, can reference repository/organization secrets, and the key can mint
tokens beyond this repository. As an environment secret, it is released only to
jobs that reference the environment and whose `GITHUB_REF` matches `main`. The
publisher runs on `workflow_run`, whose `GITHUB_REF` is the default branch, so
it satisfies the rule; push-triggered or dispatched runs from staging branches
do not.

Provision the key directly through GitHub's settings or another approved
secret-provisioning path. Never put it in chat, commits, workflow inputs,
artifacts, or logs. Do not reuse the existing automation app's credentials.

The publisher fails before requesting a token unless it runs on
`refs/heads/main` and the key is visible to the job. A workflow cannot tell
whether a visible secret came from the environment or a broader scope, so the
"environment only" requirement must be verified by an administrator. If the
environment is missing, GitHub creates it on first use **without** branch
restrictions; the job then fails closed because the environment has no secret,
but the administrator must still apply step 1 before adding the key.

The app must be installed on `dependabot/dependabot-core` and allowed to write
contents and pull requests. The workflow explicitly requests only this
repository and only `contents: write` and `pull_requests: write`; it does not
request workflow, vulnerability-alert, or merge-queue permissions. GitHub also
grants the mandatory metadata access. The workflow token itself has only
`contents: read`. The app token is passed only to the API helper, is not
persisted by checkout, and is revoked by the token Action's cleanup.

Repository/organization rules must permit the app to create and advance
`fix/issue-*` branches and open PRs. This setup neither grants bypasses nor
changes rules, secrets, or external automation configuration.

## Update contract

1. Start the staging branch from `main` and push the intended fix.
2. The credential-free signal workflow triggers a separate `workflow_run`
   publisher. Publishing code and the PR template come from the publisher's
   trusted default-branch revision, never the staging branch.
3. Keep subsequent staging commits forward-only. The publisher records the
   last synced source SHA in its signed commit, then applies the next
   per-path delta onto the final tree. Binary content, executable modes,
   symlinks, submodules, renames, and deletions are represented as Git objects;
   no files are checked out or executed.
4. Do not push commits, merge `main`, or use GitHub's **Update branch** on the
   final branch. Externally authored heads are rejected, not adopted.

The initial PR title is derived from the slug. Its description preserves all
template headings, comments, and checklists, includes `Fixes #<n>`, and does not
claim that tests were run. Later updates leave the PR description and review
history untouched. Keep the closing reference as a standalone `Fixes #<n>`
line. No agent assessment is generated.

## Safety and recovery

- Runs are serialized per staging/final branch without cancelling active
  publication. A run reconciles the latest live staging SHA, so replaced
  pending runs and out-of-order signals do not lose forward changes.
- Duplicate runs do not add commits. If PR creation fails after branch
  publication, rerun the handoff run: it recognizes the signed managed head
  and creates the missing PR without replacing commits. A forward source
  update with an unchanged tree may append a metadata-only commit to record
  its new source SHA.
- A ref update is always non-force. A concurrent branch update fails rather
  than dropping commits. Mutating API requests are not automatically retried
  after ambiguous network failures; inspect the branch and PR, then rerun the
  existing handoff run when safe. Do not delete/recreate a managed branch.
- An unrelated existing final branch, an unsigned or wrong-bot head, missing
  branch for an existing PR, multiple historical PRs, closed/merged PR reuse,
  changed PR author/base, and PR #17133 all cause failure without adoption.
- Rewritten staging history, malformed events/refs, other repositories,
  truncated trees, unusual explicitly empty subdirectories, and changes at
  or below `.github/workflows` fail closed.
  Staged workflow changes need a separately authorized process.
- Conflicts are conservative: if a changed path no longer matches its
  previous staging/base entry, publication stops, even if a textual merge
  might succeed. File/directory conflicts also stop publication. Resolve
  initial conflicts on staging with a forward commit based on current
  `main`; final-branch ownership conflicts need maintainer investigation,
  not a force push.
- The publisher never downloads run artifacts or caches, checks out staging,
  runs staged tests, or logs API response bodies or tokens. The signal is not
  a code-validation result; existing PR CI still validates published code.

GitHub does not provide an atomic transaction covering source refs, target
refs, and PR state. The helper rechecks mutable state before publication, and
non-force updates protect concurrent forward commits, but repository writers
can still change refs or close a PR outside the workflow. This is an
operational ownership convention, not a restriction on other writers'
existing authorization. Branch rules may impose additional restrictions.

This flow requires GitHub's documented
[bot signature verification](https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification#signature-verification-for-bots).
Unexpected identity/signature responses stop before publishing the new
commit. API-created but unpublished objects can remain after a failed run.
Live credential, installation-policy, and PR creation checks require a
separately authorized end-to-end run after administrator setup.

## Local regression tests

Run from the repository root:

```sh
docker run --rm --volume "$PWD:/worktree:ro" \
  --workdir /worktree/.github/scripts --env PYTHONDONTWRITEBYTECODE=1 \
  python:3.13-bookworm python -m unittest -v test_staging_pr
```

Tests use temporary Git repositories and a fake GitHub API, with no network
requests, credentials, pushes, or live PR mutations. The focused test workflow
uses the same command; the repository's existing Zizmor workflow covers the
new workflow files.

The publisher has a single inline Zizmor exception for `workflow_run`: that
trigger is intentional so publishing code comes from the default branch.
The exception does not cover checkouts or execution of staging code, artifact
downloads, cache restores, or other findings.
