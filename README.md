# Monk Capsule Actions

GitHub Actions for provisioning and managing [Monk Capsules](https://monk.io) — fully isolated, prod-like preview environments for every branch.

This repository publishes a suite of composable actions used by the [Monk VS Code extension](https://github.com/monk-io/vscode-monk) and consumable directly from any GitHub workflow.

## Actions

| Action | Purpose |
|--------|---------|
| `monk-io/monk-actions/provision@v1` | Provision (or reuse) a Monk cluster for a capsule environment |
| `monk-io/monk-actions/fetch-metadata@v1` | Fetch capsule monkcode, JIT tokens, and registry credentials |
| `monk-io/monk-actions/build-images@v1` | Build and push all images declared in `MANIFEST` to a Monk registry |
| `monk-io/monk-actions/deploy@v1` | Deploy a workload to a Monk cluster (capsule or static) |
| `monk-io/monk-actions/cleanup@v1` | Tear down a capsule on branch close/delete |

`provision`, `fetch-metadata`, `deploy`, and `cleanup` are Docker container actions bundling the [Monk CLI](https://docs.monk.io). `build-images` is a composite action that runs on the host runner so podman/docker can build natively.

`build-images` and `deploy` serve two flows:
- **Capsule flow** (per-branch preview environments): credentials come from `fetch-metadata` outputs, sealed with the capsule token; pass the same token to `build-images` and `deploy` as `monk-token` so they can open them (see "Secrets between jobs" below).
- **Static CI/CD flow** (plain deploy to a fixed cluster on push to main): credentials come straight from repo secrets via the plain `monkcode`/`service-token`/`registry-password` inputs, with `capsule-mode: static`.

## Quick start

The Monk VS Code extension generates a ready-to-commit `.github/workflows/dynenv.yml` calling these actions — that is the easiest way to get started.

For hand-written workflows, a minimal example:

```yaml
jobs:
  provision:
    runs-on: ubuntu-latest
    environment: monk-capsules
    steps:
      - uses: monk-io/monk-actions/provision@v1
        with:
          monk-token: ${{ secrets.MONK_CAPSULE_TOKEN }}
          environment-name: my-feature-branch
          capsule-mode: cloud
          cloud-provider: ${{ vars.CLOUD_PROVIDER }}
          cloud-region: ${{ vars.CLOUD_REGION }}
          cloud-instance-type: ${{ vars.CLOUD_INSTANCE_TYPE }}
          cloud-instance-count: ${{ vars.CLOUD_INSTANCE_COUNT }}
          cloud-credentials: |
            DO_API_TOKEN=${{ secrets.DO_API_TOKEN }}
          workload-secrets: |
            DATABASE_URL=${{ secrets.DATABASE_URL }}
            STRIPE_KEY=${{ secrets.STRIPE_KEY }}
        env:
          MONK_SUBSCRIPTION_API_BASE: ${{ vars.MONK_SUBSCRIPTION_API_BASE }}
          MONK_AUTH_SERVICE_URL: ${{ vars.MONK_AUTH_SERVICE_URL }}
          MONK_API_PREFIX: ${{ vars.MONK_API_PREFIX }}
          MONK_PROJECT_SLUG: ${{ vars.MONK_PROJECT_SLUG }}
          MONK_ORG_SLUG: ${{ vars.MONK_ORG_SLUG }}
```

Extra node pools. A cloud capsule can have extra pools of differently sized machines for side
workloads (security scanners, load generators), kept apart from the app. Pass `extra-pools` to
`provision`, one pool per line:

```yaml
      - uses: monk-io/monk-actions/provision@v1
        with:
          # ...
          cloud-instance-type: s-2vcpu-4gb
          cloud-instance-count: 2
          extra-pools: |
            tag=binario-scanners instance-type=s-4vcpu-8gb count=1
```

Each line is `tag=<tag> instance-type=<type> count=<n> [disk-size=<gb>]` (`disk-size` applies on
AWS, Azure and GCP; on DigitalOcean and Hetzner the instance type sets it). The pool's machines are
grown in the capsule's provider and region with the pool's tag only, not the branch tag, so `deploy`
never places the app there. A runnable goes to the pool through its tag:

```yaml
security-scanner:
  defines: runnable
  affinity:
    tag: binario-scanners
  containers:
    zap:
      image: zaproxy/zap-stable
```

Re-provisioning grows only what's missing: peers that already carry a pool's tag count toward its
`count`, so a pool added to an existing capsule is grown on its next run, and a run that changes
nothing grows nothing. A larger `count` grows the difference; a smaller one leaves the extra
machines (remove them by hand). Destroying the capsule deletes the whole cluster, pools included.
A pool's tag can't be the branch tag or `system`. In cluster mode (`capsule-mode: cluster`) nothing
is grown, since the cluster is shared: peers of that cluster already tagged with the pool's tag are
used, and a pool with none gets a warning.
Secrets between jobs. `fetch-metadata` outputs the cluster monkcode, two short-lived tokens and the
registry password for later jobs. GitHub prints every action input (`with:`) and step `env:` at the
top of the step's log, so a value passed between jobs is readable there unless it's a GitHub
secret. `fetch-metadata` therefore seals these four outputs (`sealed:v1:...`: AES-256 under a key
derived from the capsule token), and `build-images` and `deploy` open them with a `monk-token`
input, which you pass from the secret so GitHub masks it:

```yaml
  build-images:
    needs: fetch-metadata
    steps:
      - uses: actions/checkout@v4
      - uses: monk-io/monk-actions/build-images@v1
        with:
          registry-address: ${{ needs.fetch-metadata.outputs.registry_address }}
          registry-username: ${{ needs.fetch-metadata.outputs.registry_username }}
          registry-password-b64: ${{ needs.fetch-metadata.outputs.registry_password }}
          monk-token: ${{ secrets.MONK_CAPSULE_TOKEN }}
  deploy:
    needs: [fetch-metadata, build-images]
    steps:
      - uses: monk-io/monk-actions/deploy@v1
        with:
          monkcode-b64: ${{ needs.fetch-metadata.outputs.monkcode }}
          monk-jit-cli-token-b64: ${{ needs.fetch-metadata.outputs.monk_jit_cli_token }}
          monk-token: ${{ secrets.MONK_CAPSULE_TOKEN }}
          # ...
```

A step of your own that needs `capsule_metadata_jit_token` opens it with openssl (on
`ubuntu-latest`), with the token in its `env:` from the secret:

```sh
TOKEN=$(printf '%s' "${SEALED#sealed:v1:}" |
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 -a -A -pass env:MONK_CAPSULE_TOKEN |
  sed '1s/^monk-handoff://')
echo "::add-mask::$TOKEN"
```

The `*-b64` input names are historical: an older `fetch-metadata` emitted these values
double-base64'd, which anyone reading the log could decode. Those are still accepted, with a
warning.

Routing on a host. A template can take the host of its web service from an `ingress-host` variable,
so the same template serves a real domain in production or dev and a generated one for each branch:

```yaml
stack:
  defines: group
  variables:
    ingress-host:
      type: string
      value: ""          # or the real domain, for a deploy that doesn't set it
```

```yaml
ingress-routes:
  web:
    host: <- $ingress-host
    path-prefix: /
```

On a shared cluster (`capsule-mode: cluster`) every branch deploys to the same cluster, so a web
service's route has to differ per branch. When a template the MANIFEST loads mentions `ingress-host`, `deploy` sets it to
`<environment>.<domain of the cluster's system node>`, and the preview URL is that
host. Everywhere else (a production or dev deploy, a cloud-mode capsule) the variable keeps the value
the template, or the deploy, gives it.

The system node is always there and its domain doesn't change, so a branch keeps its host while the
pool grows or shrinks. Every node's ingress serves every route, so the host reaches the workload
wherever it runs. If the system node has no domain, any other node's is used. A system node created
before the platform answered for subdomains of node domains has no such record, so the host doesn't
resolve on an older cluster.

Keep the `path-prefix`. With the variable empty the route is just `PathPrefix(/)` and matches every
host, as it did before; a route with only an empty host has no rule at all and is dropped.

A generated name must resolve (the platform answers for any subdomain of a node domain) and, for
`https`, be covered by the node domain's certificate. Until both are true the preview URL doesn't
answer, which the deploy's preview check reports; with `health-check-path` set, that fails the run.
The variable is only passed when a template loaded by the MANIFEST (`LOAD`, or a `DIRS` sub-MANIFEST) declares `ingress-host:`, so existing projects are
unaffected until they add it.

Image tags on a shared cluster. Branches on one cluster push to its one registry, so an image tag
that doesn't change between branches (`latest`) would be overwritten by whichever branch built last,
and a node that already has it keeps running that build. Pass the capsule environment as
`image-suffix` to both `build-images` and `deploy`: `build-images` pushes each MANIFEST `IMAGE` as
`<tag>-<suffix>` (`app:latest` becomes `app:latest-feat-a`) and `deploy` points the templates the
MANIFEST loads (`LOAD`, or a `DIRS` sub-MANIFEST) at it before loading them, matching `image: app:latest`
exactly (and `image: app` when the tag is `latest`). The tag can also be its own key: `image: app` with
`image-tag: v2` next to it becomes `image-tag: v2-feat-a` when `v2` is the tag built. No template
change is needed. An image from a MANIFEST `IMAGE` line that isn't written out as `image: ...` in any loaded template
(for example its tag comes from a variable, as in `image-tag: <- $tag`) can't be rewritten: deploy warns, and that image stays shared. Both actions must get the same value, in any mode; leave
it empty for cloud capsules, where each branch has its own registry.

Images on the registry. monkd 4.0.2 and later pull a short image name (`image: app:latest`) from
Docker Hub, never from the registries the cluster is logged in to. So `deploy` points the templates
at the registry `build-images` pushed to, by the same rules as `image-suffix`: `image: app:latest`
becomes `image: <registry>/app:latest`, and `image: app` with `image-tag: v2` becomes
`image: <registry>/app`. In cloud and cluster mode the registry is the cluster's own, which
`build-images` gets from `fetch-metadata`. In static mode pass the same `registry-address` to
`deploy` as to `build-images`; without it the templates keep the names as written, and deploy warns.

A branch's own secret values. `deploy` takes `workload-secrets` (single-line `KEY=value` lines, as for `provision`; capsules only) and sets them on
the cluster before the workload updates, over the shared values `provision` seeded. Run `deploy` in
the branch's GitHub environment (`capsule-<environment>`) and pass `KEY=${{ secrets.KEY }}`: a secret
set in that environment is the branch's own, otherwise the value is empty and skipped, so the shared
one stays. Deleting the environment secret returns the branch to the shared value on its next run
with `provision`: that run re-seeds the shared value first, and `deploy` then skips the now empty
branch one. `deploy` never removes a value by itself, so a secret with no shared value keeps the
branch's last value on the cluster until it is provisioned again.

Layer cache. A GitHub runner starts with no images, so without a cache every run rebuilds every
image from scratch. By default (`cache: true`) `build-images` builds with docker buildx and keeps
the layers in the GitHub Actions cache (`type=gha`, one scope per image, `mode=max` so build stages
are kept too), and pushes each image to the registry as before. A later run reuses every step whose
inputs didn't change: an image whose sources didn't change rebuilds in seconds, and one whose
sources did reuses the steps before its first changed input (base image setup, dependency builds).

- The cache belongs to the repository, not the capsule, so it survives a capsule's deletion. A run
  reads caches from its own branch and the default branch, so a new branch starts from what the
  default branch built.
- GitHub keeps up to 10 GB of cache per repository and evicts entries not used for 7 days (oldest
  first once over the limit). `mode=max` stores intermediate stages, which can be large (a Rust
  `target` directory); see the repository's Actions > Caches page.
- The action exposes the job's cache token to its own build step only (through a temporary file, not
  `$GITHUB_ENV`), so later steps of your job don't get it.
- `cache: false` turns caching off. Where buildx or the GitHub cache isn't available (another CI
  system, a runner without docker), images are built as before, with podman and no cache.

The cache never fails a build. No docker or buildx, no GitHub cache service, a cache read or write
error, or a buildx build or push failure that isn't the Dockerfile's own each mean an ordinary podman
build for that image (with a line in the log saying why); a failing Dockerfile step fails once, as
before.

Static CI/CD deploy (no capsule environments):

```yaml
jobs:
  build-images:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: monk-io/monk-actions/build-images@v1
        with:
          registry-address: ${{ secrets.REGISTRY_ADDRESS }}
          registry-username: ${{ secrets.REGISTRY_USERNAME }}
          registry-password: ${{ secrets.REGISTRY_PASSWORD }}
          registry-tls-verify: ${{ secrets.REGISTRY_TLS_VERIFY }}
  deploy:
    needs: build-images
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: monk-io/monk-actions/deploy@v1
        with:
          monkcode: ${{ secrets.MONKCODE }}
          service-token: ${{ secrets.MONK_SERVICE_TOKEN }}
          workload: "myapp/stack"
          branch-tag: "default"
          capsule-mode: static
          registry-address: ${{ secrets.REGISTRY_ADDRESS }}
```

See the [Monk VS Code extension](https://github.com/monk-io/vscode-monk) repo for a complete reference workflow including build, deploy, and cleanup stages.

## Tests

```sh
sh tests/image-tag.test.sh
sh tests/deploy.test.sh   # needs jq
sh tests/cleanup-cloud.test.sh   # needs jq
```

They also run under Alpine, which is what the actions image uses.

## Secrets pattern

Fixed secrets (Monk token, cloud provider credentials) are declared as `inputs` in each `action.yml` and mapped to env vars via `runs.env`. This follows the convention used by `aws-actions/configure-aws-credentials`, `docker/login-action`, etc.

Workload secrets — whose names depend on the user's manifest — are passed as a single multiline `workload-secrets:` input, one `KEY=value` per line. Each value should be a `${{ secrets.X }}` interpolation so GitHub masks it independently. This matches the [`docker/build-push-action` `secrets:`](https://github.com/docker/build-push-action) convention.

## Versioning

- Immutable tags: `v1.2.3`, `v1.2.3-rc.1` — pin these in production for reproducibility.
- Floating major tag: `v1` — moves with each non-pre-release `vX.Y.Z` release.
- The bundled Monk CLI version is pinned via `MONK_CI_VERSION` and bumped automatically when monk releases a new `monk-ci` image.
- The scripts read the CLI's `--json` output through `scripts/monk-json.sh`, which accepts both Monk 4's envelope (`{"data":{"items":[…]},"ok":true,…}`) and Monk 3's bare arrays and objects, so a rebuild on either CLI works. `tests/json-shapes.test.sh` checks both. New code that parses `--json` output should go through those helpers.

## Proprietary components

These actions bundle the proprietary [Monk CLI](https://docs.monk.io) inside the action Docker image. Use of the action is subject to Monk's terms of service. The action source code (scripts, entrypoints, action.yml files) is licensed separately — see [LICENSE](LICENSE).
