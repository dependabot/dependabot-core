# syntax=docker.io/docker/dockerfile:1.20
FROM ghcr.io/sigstore/cosign/cosign:v3.1.2 AS cosign
FROM ghcr.io/regclient/regctl:v0.11.5 AS regctl

FROM ghcr.io/dependabot/dependabot-updater-core

ENV PATH=/opt/bin:$PATH
COPY --from=regctl --chmod=755 /regctl /opt/bin/regctl
RUN --mount=from=cosign,source=/ko-app/cosign,target=/opt/bin/cosign \
    REGCTL_VERSION=$(regctl version --format '{{.VCSTag}}') && \
    cosign verify \
      --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      --certificate-identity-regexp https://github.com/regclient/regclient/.github/workflows/ \
      ghcr.io/regclient/regctl:${REGCTL_VERSION}

USER dependabot

COPY --chown=dependabot:dependabot --parents azure_pipelines docker common $DEPENDABOT_HOME/
COPY --chown=dependabot:dependabot updater $DEPENDABOT_HOME/dependabot-updater
