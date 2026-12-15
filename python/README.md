## `dependabot-python`

Python support for [`dependabot-core`][core-repo].

### Coupled pins in constraints files

For the `pip` ecosystem, exact pins in a constraints file are checked for
compatibility before updates are proposed. Packages that need to change
together, such as `pydantic` and `pydantic-core`, must belong to the same
configured Dependabot group. When an individual update conflicts with a peer
pin, Dependabot attempts an atomic update of the coupled group members,
respecting ignored versions, cooldowns and the group's update types.
Incompatible individual updates remain blocked.

Grouped updates of coupled pins are supported for pip, not uv. Both
ecosystems skip constraints-pin updates that would leave a compiled
requirements file stale.

An isolated metadata failure for a constraints-only peer is logged and skipped.
After repeated transport failures on the same host, Dependabot stops probing
that host for optional peer metadata and skips updates it can no longer verify.
This does not affect release discovery. Exact pins declared in `pyproject.toml`
retain their stricter metadata policy. Successful metadata, unsupported
endpoints, and persistent transport failures are shared across resolvers
within the same credential scope.

### Updating supported Python version

We rely on `pyenv` to manage Python's versions.

Updating the list of known versions might be tricky, here are the steps:

1. Update the `pyenv` version in the [`Dockerfile`](https://github.com/dependabot/dependabot-core/blob/main/python/Dockerfile), you may use a commit hash if a new `pyenv` version is not released yet.
2. Update the `pyenv global` version in the `Dockerfile`. We always use the latest (and greatest) Python version.
3. Update the list of known Python versions in [`language.rb`](https://github.com/dependabot/dependabot-core/blob/main/python/lib/dependabot/python/language.rb) (`PRE_INSTALLED_PYTHON_VERSIONS_RAW`).
4. Fix any broken tests.

[Example PR](https://github.com/dependabot/dependabot-core/pull/13321) that does all these things.

### Running locally

1. Start a development shell

  ```shell
  $ bin/docker-dev-shell python
  ```

2. Run tests

   ```shell
   [dependabot-core-dev] ~ $ cd python && rspec
   ```

[core-repo]: https://github.com/dependabot/dependabot-core
