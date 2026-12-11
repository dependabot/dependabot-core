## `dependabot-python`

Python support for [`dependabot-core`][core-repo].

### Coupled pins in constraints files

Exact pins in a constraints file are checked for compatibility before updates are
proposed. Packages that need to change together, such as `pydantic` and
`pydantic-core`, must belong to the same configured Dependabot group. When an
individual update conflicts with a peer pin, Dependabot attempts an atomic update
of the coupled group members, respecting ignored versions, cooldowns and the
group's update types. Incompatible individual updates remain blocked.

Unavailable metadata for a constraints-only peer is logged and skipped so an
unrelated registry failure does not block other updates, including security
fixes. Exact pins declared in `pyproject.toml` retain their stricter metadata
policy. Successful metadata responses and unsupported endpoints are cached
across resolvers within the same credential scope; transient failures are not.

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
