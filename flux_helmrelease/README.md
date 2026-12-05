## `dependabot-flux_helmrelease`

[Flux][flux] `HelmRelease` support for [`dependabot-core`][core-repo].

Updates the chart versions of [`HelmRelease`][helmrelease] manifests, for
charts from HTTP chart repositories and OCI registries.

```yaml
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: podinfo
  namespace: default
spec:
  interval: 10m
  chart:
    spec:
      chart: podinfo
      version: "6.5.4" # <- updated by Dependabot
      sourceRef:
        kind: HelmRepository
        name: podinfo
        namespace: flux-system
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: podinfo
  namespace: flux-system
spec:
  interval: 1h
  url: https://stefanprodan.github.io/podinfo
```

OCI charts are supported in both of the layouts Flux allows: a `HelmRepository`
with `type: oci` (as above, with an `oci://` URL), or a release using
`spec.chartRef` with an [`OCIRepository`][ocirepository], in which case its
`spec.ref.tag` is updated:

```yaml
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: podinfo
  namespace: flux-system
spec:
  interval: 10m
  chartRef:
    kind: OCIRepository
    name: podinfo
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: podinfo
  namespace: flux-system
spec:
  interval: 1h
  url: oci://ghcr.io/stefanprodan/charts/podinfo
  ref:
    tag: "6.5.4" # <- updated by Dependabot
```

### How it works

- **File fetching**: all `*.yaml`/`*.yml` files that declare a `HelmRelease`,
  `HelmRepository` or `OCIRepository` are fetched recursively from the
  configured directory, so a release and its source can live in different
  subdirectories (as is common in GitOps repositories).
- **Source resolution**: a release's `sourceRef` (or `chartRef`) is matched to
  a `HelmRepository` (or `OCIRepository`) by name and namespace. The
  reference's namespace defaults to the release's namespace, like in Flux. When
  namespaces are omitted from the manifests (e.g. because a Kustomization sets
  them), a source with a matching name is used as long as it is unambiguous.
  `OCIRepository` resources that no `HelmRelease` references are ignored, since
  they may hold other artifacts.
- **Update checking**: chart versions come from the repository's `index.yaml`,
  or from the registry's tags for OCI charts. Pre-releases are only proposed if
  the current version is a pre-release.
- **Cooldown**: supported using the `created` timestamp of each chart version in
  `index.yaml`, or for OCI charts the `org.opencontainers.image.created`
  annotation that `helm push` sets on the chart's manifest. Charts pushed
  without it (e.g. by older Helm versions) aren't held back by a cooldown.
- **Private repositories**: basic auth is supported via a `helm_registry`
  credential whose `url` is a prefix of the source URL (ignoring the scheme,
  so `https://ghcr.io/org` covers `oci://ghcr.io/org/charts/podinfo`). For OCI
  registries, a `docker_registry` credential for the registry host also works.

### Limitations

The following are currently not supported, and are skipped:

- Chart version ranges (e.g. `">=6.0.0 <7.0.0"`) or omitted versions, which
  Flux resolves to the latest matching version on its own. Likewise
  `OCIRepository` resources using `ref.semver`, or pinned to a `ref.digest`.
- Versions set through [post-build variable substitution][substitution] (e.g.
  `${CHART_VERSION}`).
- Releases using a `chartRef` to a `HelmChart`.
- Charts sourced from a `GitRepository` or `Bucket`.
- Sources outside the configured directory.

### Running locally

1. Start a development shell

  ```
  $ bin/docker-dev-shell flux_helmrelease
  ```

2. Run tests
  ```
  [dependabot-core-dev] ~ $ cd flux_helmrelease && rspec
  ```

[core-repo]: https://github.com/dependabot/dependabot-core
[flux]: https://fluxcd.io/
[helmrelease]: https://fluxcd.io/flux/components/helm/helmreleases/
[helmrepository]: https://fluxcd.io/flux/components/source/helmrepositories/
[ocirepository]: https://fluxcd.io/flux/components/source/ocirepositories/
[substitution]: https://fluxcd.io/flux/components/kustomize/kustomizations/#post-build-variable-substitution
