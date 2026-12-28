# Azure Pipelines container image updates

The `azure-pipelines` ecosystem updates task pins and literal Docker image pins in
the same pipeline. It supports named `resources.containers` images, inline
service images, and job containers. An alias such as `services: { db: postgres }`
is not rewritten; Dependabot updates the corresponding named resource.

For a private registry, include the registry hostname in `image`, even if the
pipeline uses an Azure DevOps service connection:

```yaml
resources:
  containers:
    - container: postgres
      image: myregistry.azurecr.io/team/postgres:16.4
      endpoint: my-azure-service-connection
```

Attach a named Docker registry to the `azure-pipelines` update entry in
`.github/dependabot.yml`:

```yaml
version: 2
registries:
  my-acr:
    type: docker-registry
    url: https://myregistry.azurecr.io
    username: dependabot-reader
    password: ${{secrets.ACR_READ_TOKEN}}
updates:
  - package-ecosystem: azure-pipelines
    directory: "/"
    registries: [my-acr]
    schedule:
      interval: weekly
```

The Dependabot job must receive the corresponding `docker_registry` credential
and be able to reach the registry. The registry name in Dependabot configuration
need not match the Azure DevOps service connection name. Dependabot does not
read the service connection or use its secrets; make sure it points to the same
registry as the image. An image without a registry hostname is skipped when
`endpoint` is present. Without an endpoint, unqualified image references follow
the Docker ecosystem's default registry rules. Use registry-qualified image
names in group and ignore patterns (for example, `docker.io/library/postgres`
or `myregistry.azurecr.io/team/postgres`).

Image tags and digests follow Docker's update and cooldown rules. Untagged
images without digests, `:latest` without a digest, locally built images,
dynamically selected resources, and references inside scripts or task inputs
are not updated.
