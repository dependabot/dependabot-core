## `dependabot-npm_and_yarn`

Yarn and npm support for [`dependabot-core`][core-repo].

### Node.js versions

The updater selects Node from the update directory's `.nvmrc`, then `.node-version`,
then `package.json`'s `engines.node`. It also considers `devEngines.runtime`:

- With `onFail: "error"`, omitted, or `"download"`, both requirements must match;
  neither overrides the other, and conflicts fail the update.
- With `"warn"` or `"ignore"`, try to satisfy both, but the version-file or
  `engines.node` requirement wins if that is not possible.

Runtime arrays are alternatives, with the last entry's `onFail` applying as in npm.
The updater keeps the image's default Node when compatible. Otherwise nvm downloads
the highest published release satisfying the project's requirements. Ordinary ranges
and the `node`, `stable`, `lts/*`, and `lts/<codename>` aliases keep selecting stable releases.

To use a [Node.js alpha](https://github.com/nodejs/node/blob/main/doc/contributing/releases.md#alpha-releases-october-to-april),
each required range must admit that prerelease under [npm semver](https://github.com/npm/node-semver#prerelease-tags).
For example, `27.0.0-alpha.0.5.0` pins one release, `>=27.0.0-alpha.0.0.0 <27.0.0`
selects only 27 alphas, and `^27.0.0-alpha.0.0.0` also allows stable 27.x releases.
None of these ranges admits a 28 alpha.

Package-manager versions and native-helper Node are unchanged. Corepack downloads
use the image's Node for proxy support; package managers use the selected Node and
still enforce their own engine checks. Starting with Node 27.0.0-alpha.0.3.0,
the selected runtime leaves proxy handling to npm's own agent for the npm CLI
to avoid an [agent initialization conflict](https://github.com/nodejs/node/pull/64528).
Runtime selection requires the image's nvm installation and `NVM_DIR`.

`NVM_NODEJS_ORG_MIRROR` defaults to `https://nodejs.org/dist` and can be set as a
Docker build argument or container environment variable. The mirror must be
accessible through the updater's proxy and provide Node's `index.tab`, release
archives, and `SHASUMS256.txt`.

### Running locally

1. Start a development shell

  ```
  $ bin/docker-dev-shell npm_and_yarn
  ```

2. Run tests
   ```
   [dependabot-core-dev] ~ $ cd npm_and_yarn && rspec
   ```

   Runtime integration specs require `DEPENDABOT_TEST_NODE_18` and
   `DEPENDABOT_TEST_NODE_22` to point to installed Node directories; they skip
   locally when unset. The Node 18 pnpm integration also requires
   `corepack install -g --cache-only pnpm@8.4.0`.

[core-repo]: https://github.com/dependabot/dependabot-core
