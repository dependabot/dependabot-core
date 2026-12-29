# syntax=docker.io/docker/dockerfile:1.20
FROM ghcr.io/dependabot/dependabot-updater-core

# Check for updates at https://github.com/nodejs/corepack/releases
ARG COREPACK_VERSION=0.36.0

# Check for updates at https://github.com/pnpm/pnpm/releases
# With every major release update, also update npm_and_yarn/lib/dependabot/npm_and_yarn/pnpm_package_manager.rb (Section : Update instructions)
ARG PNPM_VERSION=12.22.0

# Check for updates at https://github.com/yarnpkg/berry/releases
# With every major release update, also update npm_and_yarn/lib/dependabot/npm_and_yarn/yarn_package_manager.rb (Section : Update instructions)
ARG YARN_VERSION=4.18.0

# See https://github.com/nodesource/distributions#installation-instructions
# Always update NODEJS_VERSION with a compatible NPM_VERSION
# See https://nodejs.org/en/about/previous-releases#looking-for-the-latest-release-of-a-version-branch for more information
# Note : Always use the Active LTS version
ARG NODEJS_VERSION=24

# Check for updates at https://github.com/npm/cli/releases
# This version should be aligned with NODEJS_VERSION version declared above. See https://nodejs.org/en/download/releases as well
# With every major release update, also update npm_and_yarn/lib/dependabot/npm_and_yarn/npm_package_manager.rb (Section : Update instructions)
ARG NPM_VERSION=12.2.0

# Check for updates at https://github.com/nvm-sh/nvm/releases
ARG NVM_VERSION=v0.41.0

# Route Node's built-in fetch() and http(s) agents through HTTP_PROXY/HTTPS_PROXY.
# Corepack >=0.35 requires this setting for proxy support, and pnpm 12's
# npm package is a launcher that downloads the native `@pnpm/exe.<platform>` binary
# with a bare fetch() on first run. Without this, that download bypasses the
# Dependabot proxy and fails with "fetch failed".
ENV NODE_USE_ENV_PROXY=1

# Install Node and npm. npm is installed globally (not only through Corepack) because unpinned projects run plain
# `npm`, which would otherwise be the version bundled with Node rather than NPM_VERSION.
RUN mkdir -p /etc/apt/keyrings \
  && curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
  && echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODEJS_VERSION}.x nodistro main" | tee /etc/apt/sources.list.d/nodesource.list \
  && apt-get update \
  && apt-get install -y --no-install-recommends \
  nodejs \
  && rm -rf /var/lib/apt/lists/* \
  && npm install -g corepack@$COREPACK_VERSION npm@$NPM_VERSION \
  && rm -rf ~/.npm

USER dependabot

ARG NVM_NODEJS_ORG_MIRROR=https://nodejs.org/dist
ENV NVM_DIR="$DEPENDABOT_HOME/.nvm" \
    NVM_NODEJS_ORG_MIRROR="$NVM_NODEJS_ORG_MIRROR"
RUN git clone --depth 1 --branch "$NVM_VERSION" https://github.com/nvm-sh/nvm.git "$NVM_DIR"

COPY --chown=dependabot:dependabot npm_and_yarn/helpers/node-version-manager /opt/node-version-manager

RUN <<EOF
  corepack install pnpm@$PNPM_VERSION --global
  corepack install yarn@$YARN_VERSION --global
  corepack install npm@$NPM_VERSION --global
  # Pre-cache the latest of each older npm major for on-demand activation. Exact pins that miss the cache are
  # resolved to their cached major by PackageManagerHelper#install rather than falling back to the image's npm.
  corepack install -g --cache-only npm@11 npm@10 npm@9 npm@8
  # Fail the build if either route to npm drifts from NPM_VERSION: unpinned projects run plain `npm`, while projects
  # that select a version run it through Corepack. (Explicit exits because heredoc lines are not fail-fast.)
  [ "$(npm -v)" = "$NPM_VERSION" ] || { echo "plain npm is $(npm -v), expected $NPM_VERSION" >&2; exit 1; }
  [ "$(corepack npm -v)" = "$NPM_VERSION" ] || { echo "corepack npm is $(corepack npm -v), expected $NPM_VERSION" >&2; exit 1; }
  # pnpm 12's package is a launcher that downloads its native binary on first run; run it once to cache it in the image
  pnpm --version
EOF

# Keep the image's package managers ahead of nvm's bundled npm when selecting Node.
COPY --chown=dependabot:dependabot npm_and_yarn/helpers/corepack-runtime.js /opt/corepack-runtime.js
COPY --chown=dependabot:dependabot npm_and_yarn/helpers/npm-runtime /opt/node-tools/npm
RUN chmod +x /opt/corepack-runtime.js /opt/node-tools/npm \
  && [ "$(/opt/node-tools/npm -v)" = "$NPM_VERSION" ] \
  && for tool in corepack yarn pnpm; do ln -s /opt/corepack-runtime.js "/opt/node-tools/$tool"; done
ENV PATH="/opt/node-tools:${PATH}"

# Configure Node to use our custom CA bundle
ENV NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt

# Silence warning messages that aren't useful within the Dependabot context.
# CAUTION: `NPM_CONFIG_*` vars take precedence over the user's .npmrc settings. For these it always makes sense, but for
# other non-default configs it might be better to set them in a global .npmrc instead so users' .npmrc settings are respected.
ENV NPM_CONFIG_AUDIT=false \
    NPM_CONFIG_FUND=false

ENV DEPENDABOT_NATIVE_HELPERS_PATH="/opt"
COPY --chown=dependabot:dependabot npm_and_yarn/helpers /opt/npm_and_yarn/helpers
RUN bash /opt/npm_and_yarn/helpers/build

COPY --chown=dependabot:dependabot --parents npm_and_yarn common $DEPENDABOT_HOME/
COPY --chown=dependabot:dependabot updater $DEPENDABOT_HOME/dependabot-updater
