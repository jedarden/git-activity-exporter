# Deployment and release workflow

> **Release status, 2026-12-13:** Releases run on the ardenone-cluster `ci`
> lane. A push to `main` starts the `git-activity-exporter` trigger in
> `k8s/ardenone-cluster/argo-events/ci-generic-sensor.yml`, which submits the
> shared `container-image-release` WorkflowTemplate: full test suite in a clean
> clone without credentials, `VERSION` bump, image build, a check of the pushed
> image in a fresh pod, then the image pin in `declarative-config`. Pushes that
> change only `.beads/`, `docs/` or Markdown do not release.
>
> Two gates of the old pipeline do not run there: the Compose self-hosting
> smoke (the lane has no Docker daemon; run `scripts/smoke-self-hosting.sh`
> locally) and `verify-rollout` (check the ArgoCD application instead). The
> step-by-step text below still describes the retired pipeline where it differs
> from this note.

The exporter is released as a pinned Docker image and run as one Kubernetes
Deployment. The application repository is the source for the code and image;
the `declarative-config` repository is the source for the workload that runs
it. Building an image does not deploy it: the Deployment image tag must also be
updated in GitOps.

The runtime manifests are in `declarative-config`:

- `k8s/ardenone-cluster/git-activity-exporter/` contains the namespace,
  ConfigMap, Deployment, ExternalSecret, and PVC.

The release template is
`k8s/ardenone-cluster/ci/container-image-release-workflowtemplate.yml`.

## Image build and versioning

The release contract requires these steps in order. The ardenone-cluster port
must implement and verify them before release CI is enabled:

1. The sensor copies the Forgejo push payload's `body.after` SHA into the
   workflow's `commit-sha` parameter. The test and version steps clone the
   application repository and check out that exact commit before running
   `pip install -r requirements-dev.txt` followed by `python -m pytest tests/ -q`.
   The test suite's release-drift gate runs `python scripts/check-release-drift.py`
   and rejects unpinned Python dependencies, mutable Dockerfile base-image
   tags, untagged images, and `:latest` references. These checks run before
   version resolution so a failed change cannot leave an auto-bump commit
   behind.
2. Resolve `VERSION` from the captured commit. If that commit changed
   `VERSION`, its value is used. Otherwise, increment the patch component,
   commit the new `VERSION` as `ci: auto-bump version to ...`, and push that
   direct child back to Forgejo. The resolver emits that child SHA as the
   build source SHA, so the generated image contains the exact versioned
   source it resolved. The sensor excludes commits authored by `Argo Workflows
   CI`, so this CI write-back does not recursively start another build.
3. The pinned image builder builds `Dockerfile` from the resolver's exact
   source SHA and pushes `ronaldraygun/git-activity-exporter:<version>` to
   Docker Hub using the destination registry credential described below. It
   never publishes or references `:latest`.

The Dockerfile starts from the multi-platform Python `3.12.11-slim` image at
digest
`sha256:47ae396f09c1303b8653019811a8498470603d7ffefc29cb07c88f1f8cb3d19f`,
then packages `git`, `curl`, the pinned Python requirements, `src/`, `VERSION`,
and `families.yaml`. It runs as non-root `appuser` (UID/GID 1000), exposes
port 8080, and starts
`python -m src.main`. The image keeps `/app` as its working directory, so the
default relative paths resolve to `/app/VERSION` and `/app/families.yaml`.
The image's Docker healthcheck calls `/health`; the Kubernetes Deployment
defines the authoritative cluster probes described below.

The port must pass the resolved version as a build argument, while the image's
embedded version comes from the `VERSION` file copied from the build context.
The source version and image tag must agree. The port must serialize releases with the
`git-activity-exporter-release` mutex so version write-back and promotion do
not race one another. The resolved version and source SHA are workflow outputs
passed to every later stage; retries do not recalculate them.

If a queued or retried run finds that `main` has advanced beyond its captured
event SHA, it fails closed rather than pulling or rebasing the newer commit.
That run must be released or retried only after the newer push starts its own
workflow. The sole accepted descendant is the resolver's own direct
`Argo Workflows CI` auto-bump commit, which a retry reuses without creating a
second bump. This keeps tests, `VERSION`, image construction, and promotion
attached to one source revision even while `main` changes.

### Forgejo credential roles

Repository access has an explicit privilege boundary between the running
exporter and release CI:

| Principal | Credential | Required Forgejo permission | Allowed repository actions |
| --- | --- | --- | --- |
| Runtime exporter Deployment | `FORGE_TOKEN` from Secret `git-activity-exporter-forge` | `read:repository` (or the provider's equivalent read-only repository scope) | Enumerate the configured owner's repositories and clone/fetch their history |
| Release CI (port pending) | `git-credentials` supplies read access in `ci`; the write credentials for `VERSION` and GitOps promotion must be wired and verified by the dedicated release port | `read:repository` for cloning and narrowly scoped `write:repository` for each write-back | Read the application, commit/push automatic `VERSION` bumps, and commit/push the GitOps image pin |

The runtime exporter is therefore read-only against source repositories even
though it writes the generated dataset to S3. No runtime code has a commit or
push step. The release port must scope each write credential to the steps that
need to push; the runtime read credential must never be mounted there.
Conversely, CI credentials must never be referenced by the runtime Deployment.
The repository test suite must check both directions across the complete
workflow and workload manifests before the port is enabled.

No token is committed to Git; the runtime token is injected with `secretKeyRef`
and the release port must use Secret references. If a deployment runs release CI,
do not reuse `FORGE_TOKEN` for that workflow: granting it `write:repository`
would violate the runtime boundary.

### Docker Hub registry credential contract

The Docker Hub credential is separate from the Forgejo credential. The
ardenone-cluster `ci` lane has Kubernetes Secret `registry-credentials` with
type `kubernetes.io/dockerconfigjson` and key `.dockerconfigjson`.
`declarative-config/k8s/ardenone-cluster/ci/ci-credentials-externalsecrets.yml`
renders it from the OpenBao source
`secret/ardenone-cluster/ci/registry-credentials` (`username` and `password`).
The release port must use this Secret for Docker Hub push authentication and
keep it out of workflow parameters, command-line arguments, logs, source-test
pods, and GitOps promotion pods. The application-specific release workflow does
not yet exist in this lane, so a synchronized Secret alone is not release
readiness.

The registry and repository contract is:

| Item | Required value |
| --- | --- |
| Registry namespace | Docker Hub `ronaldraygun` |
| Image repository | `ronaldraygun/git-activity-exporter` |
| Image cache repository | `ronaldraygun/cache` only if the port retains a remote cache |
| Docker Hub credential | A PAT with `Read & Write` (push) permission for the image and cache repositories; delete/admin permission is not required |
| Kubernetes Secret | `registry-credentials` in namespace `ci` |
| Secret data | `.dockerconfigjson`, generated from the Docker Hub username and PAT |

The `openbao-v2` ExternalSecret refreshes hourly and materializes the generated
Secret in `ci`; no Docker Hub PAT or plaintext Kubernetes Secret belongs in Git.

To rotate the credential for the destination lane, create a replacement Docker
Hub PAT with the same Read & Write repository permissions, write it as the
`password` property at the destination OpenBao path through the approved
secret-management path, and then bump the ExternalSecret `force-sync`
annotation in GitOps so the new value is fetched immediately
rather than waiting for the one-hour refresh. Verify `SecretSynced=True`
without reading the Secret value. Revoke the old PAT only after an authorized
consumer has pushed and verified an image. Do not use the former credential
source as a fallback. Do not put the token in a workflow parameter, log,
commit, or shell argument.

Registry authentication must be a fail-closed release gate in the port. If the
Secret or its `.dockerconfigjson` key is missing, the image build must fail; an
invalid or read-only PAT must fail the push. The release graph must have no
`continueOn` escape around `docker-build`, so either failure stops the run
before `promote`, leaves the GitOps image pin unchanged, and does not expose
the PAT. A prior automatic `VERSION` commit is a retry anchor, not proof of a
published image. After rotation, retry with that same resolved version only
after the release graph and its later gates are live.

## Credential rotation runbook

This runbook covers the four credential boundaries used by the exporter and
its release path. Rotation is a secret-management operation: it does not
require changing source code, a ConfigMap, a workflow parameter, an image, or
the application repository. Never publish a credential value in Git, an
application configuration file, a command argument, a workflow input, or a
log. When a provider CLI needs a value, pass it through the approved secret
manager's stdin or a mode-`600` temporary file; do not put the value in the
shell command line.

| Credential | Managed source and consumer | Functional validation before revocation |
| --- | --- | --- |
| Runtime Forgejo (`FORGE_TOKEN`) | Read-only token in the source secret for `git-activity-exporter-forge`, injected into the exporter Deployment | The ExternalSecret reports `SecretSynced=True`, Reloader has started the replacement pod, `/ready` returns `200`, and a new `meta.json` shows a published cycle |
| Runtime S3 (`DEST_S3_*`) | The `dashboard-write-key` GarageKey and its generated/reflected `dashboard-s3-credentials` Secret | The operator and reflector report the replacement without exposing data, the exporter restarts, and the next cycle publishes to the intended bucket/prefix |
| Release Forgejo (port pending) | `git-credentials` in `ci` provides read access; dedicated write credentials and their consumers must be specified by the port | A controlled release reaches the authenticated clone/write step and remains gated through the normal smoke and promotion checks |
| Registry (Docker Hub) | Read/write PAT rendered as `.dockerconfigjson` in `registry-credentials` in `ci` | `SecretSynced=True`, the release builder pushes the exact resolved image, and image smoke completes before promotion |

### Provision, propagate, validate, revoke

1. **Inventory and provision.** Record the credential's secret resource,
   managed source, scope, consumers, and the current release/cycle health
   timestamp. Mint a replacement with the same or narrower permissions while
   the old credential is still valid. Runtime Forgejo needs repository read
   scope only. Runtime S3 needs read/write access to the destination because
   publication recovery reads and prunes objects. Release Forgejo needs only
   the repository read/write actions used by the workflow. The Docker Hub PAT
   needs read/write access to the image and cache repositories, not account
   administration or deletion.

2. **Write the managed source.** Write the replacement to the owning secret
   manager, not to a generated or reflected Kubernetes Secret. Runtime Forgejo
   is a new KV version at
   `ardenone-cluster/git-activity-exporter/forge` / `forgejo-token`;
   release Forgejo write access awaits the dedicated port's credential mapping;
   the registry is the `password` property at
   `secret/ardenone-cluster/ci/registry-credentials`; runtime S3 is a
   replacement or update of the destination GarageKey. Keep the previous
   version/key available until every consumer has passed validation. An
   OpenBao update is a versioned write, never a delete, so rollback remains
   possible without recovering a value from logs or a pod.

3. **Propagate without reading values.** For External Secrets, use the
   normal GitOps change to bump the resource's `force-sync` annotation when an
   immediate refresh is needed; otherwise wait for the documented refresh
   interval. Check only status, for example `SecretSynced=True`, resource
   generation, pod restart time, and rollout/readiness state. Do not decode a
   Secret, print its YAML, or use `printenv`. For runtime Secrets, wait for
   Reloader (or the equivalent rollout controller) to restart the process,
   because the application reads credentials at startup. For the GarageKey,
   wait for the operator and reflector to produce the destination Secret and
   then for the exporter and other shared writers to restart. Do not mutate an
   ArgoCD-managed object directly with `kubectl`.

4. **Validate the consumer.** Check `/health` and `/ready` on the replacement
   runtime pod, then confirm a fresh published cycle and its pointer before
   revoking anything. A release Forgejo rotation is valid only when the
   release's authenticated clone/write boundary succeeds; a registry rotation
   is valid only when the release builder pushes the exact resolved tag and the
   smoke gate succeeds. Keep the normal ordering intact: test, resolve,
   build, smoke, promote, then rollout verification. A registry or release
   credential check must never be treated as a reason to skip a later gate.

5. **Revoke only after validation.** Revoke the superseded provider token or
   key and verify revocation using provider metadata or an authorization
   result, never by printing the credential. The release Forgejo token and
   Docker Hub PAT may be projected to other workflows/namespaces from the same
   managed source; inventory those consumers before revoking. The reference
   runtime S3 key is shared by other `dashboard-site` writers, so either
   validate all of them or use a destination-specific key to reduce the blast
   radius.

### Failure and rollback behavior

If provisioning, synchronization, restart, or validation fails, leave the old
credential active and do not revoke it. Repair the managed source and repeat
propagation; do not hand-edit the materialized Secret. If the replacement has
already been published and is unusable, restore the previous OpenBao version
or provider key at the source, force a refresh, and wait for the same
status/restart checks. Temporary files containing a value must be removed
after the managed write and must never be committed or attached to a bead.

Runtime authentication or S3 failures are fail-closed: the cycle fails before
publication, the previous S3 pointer remains authoritative, and readiness
does not claim a newly published cycle. A release Forgejo failure stops the
workflow at its authenticated step. A missing, invalid, or read-only registry
credential makes `docker-build` fail and cannot reach `promote`; it must not
be hidden with `continueOn` or a manual image-pin commit. If `resolve-version`
already pushed an automatic `VERSION` commit, retain it as the retry anchor
and retry the same resolved version after the credential is repaired. All
errors and health output must remain sanitized; the credential value itself
must not appear in provider errors, workflow output, application logs, or
`meta.json`.

### Updating reproducibility pins

Every entry in `requirements.txt` and `requirements-dev.txt` must use an exact
`package==version` pin. `requirements-dev.txt` may include the runtime file
with `-r requirements.txt`, but the included entries are checked too. The
Dockerfile `FROM` reference must include a 64-character SHA-256 digest; a tag
alone is mutable. Keep the reviewed version tag alongside the digest so the
intended upstream variant remains visible.

For an intentional dependency or base-image refresh:

1. Update the dependency lines to the selected exact versions. For a base
   image, inspect the multi-platform index with
   `docker buildx imagetools inspect python:<tag>` and record its `Digest` in
   `Dockerfile` as `python:<tag>@sha256:<digest>`.
2. Run `python scripts/check-release-drift.py` and
   `python -m pytest tests/ -q`. Build the image locally when changing the
   base image: `docker build --tag local/git-activity-pin-review:local .`.
3. Review the resulting dependency and image-digest diff together. If the
   same change intentionally updates `VERSION`, run
   `python scripts/check-release-drift.py --write` to refresh the committed
   semver references, then rerun both checks.

Do not replace a digest with a floating tag or use `pip install` output as a
lockfile. A refresh is complete only when the exact dependency pins, the
Dockerfile digest, the release-drift check, and the test suite are committed
and reviewed together.

## Self-hosting smoke profile

The committed [`examples/self-hosting/`](../../examples/self-hosting/) profile
is an opt-in reuser example. It is intentionally separate from the author's
default `families.yaml` and deployment: no `jedarden` owner, author bucket,
author prefix, or packaged family mapping is needed. The Kubernetes example
contains the workload shape, while the Compose profile is the runnable smoke
harness used to exercise one complete cycle locally.

The profile makes every reuser-specific input visible:

- `FORGE_OWNER=reuser` and a non-default Forgejo endpoint;
- a mounted `FAMILIES_FILE` mapping `reuser-project` to `reuser-projects`;
- `DEST_S3_ENDPOINT`, bucket `reuser-git-activity`, prefix `exports/reuser`,
  path-style addressing, and credentials supplied through environment variables
  in the fixture only;
- a single-writer mirror volume (`self-hosting-mirrors` in Compose and a
  `ReadWriteOnce` 20Gi PVC in Kubernetes); and
- a semver-pinned exporter image (`ronaldraygun/git-activity-exporter:0.1.56`).

The repository's release-drift check requires these committed image
references to agree on one version no newer than `VERSION` (they may trail an
automatic bump), rejects mutable `:latest` or untagged references,
and covers the Dockerfile, release WorkflowTemplate fixture, Kubernetes
manifests, and examples. It runs as part of the test gate and can also update
the versioned references after an intentional version bump:

```bash
python scripts/check-release-drift.py --write
```

Run the smoke profile from the repository root:

```bash
scripts/smoke-self-hosting.sh
```

The script builds that pinned local tag unless `SKIP_BUILD=1` is set, creates a
temporary Git repository, starts the opt-in `self-hosting` Compose profile, and
waits for `/ready` to become `200`. It then resolves `current.json` from the
fixture S3 endpoint, reads every pointer-named object, validates all three
Parquet payloads, and checks that the published metadata and family rows name
the custom owner/mapping. The generated fixture credentials and repository are
ephemeral; production credentials belong in Secret references as shown in
`examples/self-hosting/kubernetes.yaml`.

The release port must run this same profile as the `self-hosting-smoke` gate
against the exact semver image produced by the preceding image-build step.
Promotion cannot run if the non-author Forgejo/S3 cycle, pointer, or output
object checks fail.

## Container smoke verification

The repository-owned [`scripts/smoke-container.sh`](../../scripts/smoke-container.sh)
builds the image locally unless `SKIP_BUILD=1` is set, then runs it with
isolated dummy Forgejo and S3 endpoints. It verifies the built image's
`families.yaml` and `VERSION` files, the `appuser`/UID 1000 runtime identity,
the 8080 exposed port, `/health` returning 200, and `/ready` returning 503
before a successful cycle. The port must run the same runtime
checks against the just-built versioned image after the image-build step.

The GitOps repository's
`scripts/test-git-activity-exporter-deployment.sh` performs the static gate
for the WorkflowTemplate and Deployment: every referenced image is tagged,
the Deployment image is semver-pinned, and the named `health` port and
`/health` liveness plus `/ready` readiness paths remain aligned.

## Promoting an image to the Deployment

The final workflow steps perform the handoff automatically, in this order:

1. `test` must pass before version resolution can write an automatic `VERSION`
   commit or build an image.
2. `self-hosting-smoke` must pass the fake Forgejo/S3 publication cycle
   against the exact semver image that was pushed.
3. `smoke` must pass the image's runtime health and readiness checks.
4. `promote` clones `declarative-config`, changes only the image pin in
   `k8s/ardenone-cluster/git-activity-exporter/deployment.yml`, commits it on
   `main`, and pushes it to Forgejo. It emits that GitOps commit SHA as the
   release record.
5. `verify-rollout` waits for the generated ArgoCD application to report the
   pushed revision as `Synced`/`Healthy`, then checks the Deployment's exact
   image and ready/available replica status through the read-only Kubernetes
   proxy.

The desired-state commit triggers ArgoCD's automated reconciliation. No
workflow step applies, patches, restarts, or rolls back a live resource, and
the image remains pinned to `ronaldraygun/git-activity-exporter:<version>`.
The repository-owned verification helper below remains the detailed release
check for the live probes and successful publication.

## Recovery after a partial release

The release has two durable recovery anchors: the `VERSION` commit in the
application repository and the semver image tag in the registry. The resolved
version is captured once by `resolve-version` and is passed unchanged to the
image build, smoke check, promotion, and rollout verification steps.

If `VERSION` was pushed but the image build or registry push failed:

1. Retry the failed `docker-build` step (or retry the workflow while it is
   still holding the release mutex). Do not edit or increment `VERSION`.
2. The resolver recognizes the existing `ci: auto-bump version to <version>`
   commit when it is re-entered, and reuses that version instead of creating a
   second auto-bump commit. An explicit `VERSION` commit is likewise reused.
3. The retry builds and pushes the same `:<version>` tag. Promotion remains
   unreachable until the image smoke check succeeds.

If a run was queued while another application commit advanced `main`, or a
retry resumes after an unrelated commit has landed, the resolver rejects the
captured SHA as stale. Do not pull or rebase that run: the newer push owns a
separate release attempt. A retry is safe only when `main` is still the
triggering SHA or is the direct `Argo Workflows CI` auto-bump child created by
that same run; in the latter case the existing bump commit and its source SHA
are reused.

If the image was pushed and smoke-verified but GitOps promotion failed:

1. Retry `promote`; do not start another version bump or build a different
   image. Promotion receives both the resolved version and the smoke step's
   exact verified image reference.
2. Promotion fails closed unless those references are exactly
   `ronaldraygun/git-activity-exporter:<version>`. A registry tag existing by
   itself is not verification.
3. If the earlier push actually reached `declarative-config` but the workflow
   lost the result, the retry sees that the manifest already names the version,
   reuses the existing GitOps `HEAD`, and does not create a duplicate commit.

An image build or push failure never gets promoted, and a smoke failure never
gets promoted. A successful promotion is still not a completed release until
`verify-rollout` confirms the exact GitOps revision and image are reconciled by
ArgoCD. Use the workflow's retry/resume operation so these outputs and gates
remain attached to the same release attempt; do not manually promote an image
that skipped smoke verification.

## Runtime packaging and inputs

The container receives environment variables from three places:

| Source | Inputs | Purpose |
| --- | --- | --- |
| ConfigMap `git-activity-exporter-config` via `envFrom` | `FORGE_BASE_URL`, `FORGE_OWNER`, `WINDOW_DAYS`, `SHALLOW_SINCE_DAYS`, `CLONE_ROOT`, `POLL_INTERVAL_SECONDS`, `GIT_TIMEOUT_SECONDS`, `TRIM_MAX_LINES`, `TRIM_MAX_FILES`, `BEAD_BULK_CLOSE_THRESHOLD`, `LOG_LEVEL` | Non-secret collection and reporting settings. |
| Secret `git-activity-exporter-forge` via `secretKeyRef` | `FORGE_TOKEN` | Read-scope Forgejo API/Git credential used to enumerate and fetch repositories. |
| Secret `dashboard-s3-credentials` via `secretKeyRef` | `DEST_S3_ENDPOINT` (`S3_ENDPOINT`), `DEST_S3_ACCESS_KEY_ID` (`ACCESS_KEY_ID`), `DEST_S3_SECRET_ACCESS_KEY` (`SECRET_ACCESS_KEY`) | S3-compatible publication credentials. |

The Deployment supplies these non-secret destination values literally:

```text
DEST_S3_BUCKET=dashboard-site
DEST_S3_PREFIX=git-activity/data
DEST_S3_ADDRESSING_STYLE=path
```

`path` addressing is required for the reference Garage endpoint. Values not
listed in the ConfigMap use the application defaults documented in
[`configuration.md`](configuration.md). The reference Deployment does not
override `workingDir` or mount either runtime file, so the packaged
`/app/families.yaml` and `/app/VERSION` are used. A workload that changes
`workingDir` must set absolute `FAMILIES_FILE` and `VERSION_FILE` paths or
provide both files at the new working directory; a mounted replacement should
be read-only and the process must be restarted to load it.

Neither credential Secret is populated in Git. The Forgejo token is mirrored
by External Secrets from OpenBao path
`ardenone-cluster/git-activity-exporter/forge`, property `forgejo-token`, into
`git-activity-exporter-forge` with a one-hour refresh interval. The S3 Secret
is generated by the Garage operator and reflected into this namespace. The
exact S3 reflection contract is defined below. Rotate those credentials at
their source; do not edit a generated or reflected Secret by hand. The
Deployment and ExternalSecret carry the Stakater Reloader annotation so a
source Secret or ConfigMap change restarts the pod.

### Runtime S3 Secret reflector contract

The reference GitOps deployment uses EmberStack Reflector to carry the
Garage-issued writer credential into the exporter's namespace. The source and
target are deliberately separate resources:

| Role | Resource | Namespace | Ownership |
| --- | --- | --- | --- |
| Source declaration | `GarageKey/dashboard-write-key` | `garage-operator` | ArgoCD owns the declaration; the Garage operator owns the generated Secret. |
| Source Secret | `Secret/dashboard-s3-credentials` | `garage-operator` | Garage operator-generated; its `data` is never committed. |
| Target mirror | `Secret/dashboard-s3-credentials` | `git-activity-exporter` | Reflector-created and maintained; it is not an ArgoCD manifest or an application-owned Secret. |
| Consumer | `Deployment/git-activity-exporter` | `git-activity-exporter` | ArgoCD-owned; its `secretKeyRef`s read the target only. |

The source `GarageKey.spec.secretTemplate` is the GitOps wiring. It sets
`reflection-allowed: "true"`, enables automatic mirror creation, and uses an
explicit allowlist for both `reflection-allowed-namespaces` and
`reflection-auto-namespaces`. The list includes
`git-activity-exporter` alongside the other `dashboard-site` writers; it is
not a wildcard. Reflector creates the same-named target and marks it with
`reflector.v1.k8s.emberstack.com/reflects:
garage-operator/dashboard-s3-credentials`. The target must not also be
declared in Git: a conflicting same-named resource causes Reflector to skip
that namespace, leaving the consumer without a credential. Because the source
is shared, a source rotation is intentionally visible to every listed writer;
use a dedicated GarageKey if that restart blast radius is not acceptable.

The three source keys are copied without renaming: `S3_ENDPOINT` feeds
`DEST_S3_ENDPOINT`, `ACCESS_KEY_ID` feeds `DEST_S3_ACCESS_KEY_ID`, and
`SECRET_ACCESS_KEY` feeds `DEST_S3_SECRET_ACCESS_KEY`. Reflector copies Secret
`data` when the source object is updated and records the source version on the
mirror. Stakater Reloader watches the Deployment's referenced Secret through
`reloader.stakater.com/auto: "true"`; after a successful mirror update it
restarts the pod, which reads all three replacement values at startup.

Rotation is therefore an update-in-place operation on the Garage-managed
source Secret. Keep the old Garage key active until the reflected target has
updated, the replacement pod is ready, and the next exporter cycle publishes.
If the source refresh fails, no source update exists to reflect and the last
good target remains in use. If the source is deleted, automatic reflection is
disabled, the target namespace is no longer allowed, or a conflicting target
already exists, Reflector does not provide a fallback: the target is absent or
stale and a newly scheduled pod fails its required `secretKeyRef` resolution.
The exporter must not publish a new cycle until the source, target, Reloader
restart, and `/ready` checks converge. Restore the source at the provider and
let GitOps/controllers reconcile; never hand-edit the target Secret.

The checked-in contract fixture and reconcile smoke test are
[`tests/fixtures/git-activity-exporter-reflector.yml`](../../tests/fixtures/git-activity-exporter-reflector.yml)
and [`tests/test_reflector_wiring.py`](../../tests/test_reflector_wiring.py).
They use synthetic markers only and prove that all three reflected keys reach
the intended consumer, rotate together, preserve the source link, and fail
closed when the mirror is unavailable. The generic self-hosting example is
provider-neutral and should use its own Secret manager rather than copying
this author-specific GarageKey wiring.

## Browser-facing dashboard data path

The dashboard reads this export through the Garage website endpoint, not the
S3 API endpoint. The browser-facing URL is:

```text
https://dashboard.ardenone.com/git-activity/data/current.json
```

The `dashboard-site` Garage bucket is exposed by the `dashboard-site`
IngressRoute on Garage's website port `3902`; its `globalAlias` is
`dashboard.ardenone.com`, and the route is protected by the dashboard's
Authentik forward-auth middleware. A browser with a valid dashboard session
therefore fetches the page and data from one origin. The S3 API at
`https://s3.ardenone.com` (Garage port `3900`) is for the exporter and other
writers; it is not a browser data endpoint and its access key must never reach
page JavaScript.

The exporter writes through `dashboard-write-key`, whose bucket permission is
read/write because publication recovery reads old objects and publication
prunes old cycle prefixes. The browser does not use that key: website reads
are authorized by the dashboard host's Authentik session and then served from
the bucket's website view. This separates the writer's S3 permissions from
the browser's read-only surface.

### Pointer-first browser read

The consumer must fetch the pointer from the same website path and resolve
each `objects` value relative to that pointer URL. The values are relative to
`DEST_S3_PREFIX`, so the following is the complete shape (the dashboard page
uses the equivalent `window.location.origin` URL):

```js
const pointerURL = new URL('/git-activity/data/current.json', window.location.origin)
const pointer = await fetch(pointerURL, { cache: 'no-store' }).then(r => {
  if (!r.ok) throw new Error(`current.json: HTTP ${r.status}`)
  return r.json()
})

const objectURL = name => new URL(pointer.objects[name], pointerURL)
const payload = await Promise.all(
  Object.entries(pointer.objects).map(async ([name, key]) => {
    const response = await fetch(objectURL(name), { cache: 'force-cache' })
    if (!response.ok) throw new Error(`${name}: HTTP ${response.status}`)
    return [name, await response.arrayBuffer()]
  }),
)
```

`current.json` is written with `Cache-Control: no-cache, max-age=0,
must-revalidate`; the explicit `no-store` fetch also prevents a browser from
reusing an old pointer during a refresh. Pointer-named cycle objects have
unique immutable URLs and are written with
`Cache-Control: public, max-age=31536000, immutable`. The legacy fixed keys
are also `no-cache`; they are not part of the atomic browser read path.

No CORS configuration is required for this path: the page and its data share
the `dashboard.ardenone.com` origin. Do not switch the consumer to
`s3.ardenone.com` merely because it is the S3 endpoint; that would turn a
same-origin read into a cross-origin request and would require an explicit,
origin-restricted Garage CORS policy for `GET`/`HEAD` and the response headers
the Parquet reader needs. If a future dashboard is hosted on another origin,
add that exact origin to the bucket's CORS policy and smoke-test its preflight
before changing this URL contract; never compensate with browser S3
credentials or an unrestricted wildcard when credentials are involved.

The read is consistent at the publication level. A single atomic PUT changes
`current.json`; every cycle object it names was uploaded before that PUT and
is immutable. A browser therefore reads one complete cycle, either the old
pointer or the new pointer, even while a publication is in flight. It must
not cache the pointer URL across refreshes or mix in fixed-key objects. Three
cycle prefixes are retained, which gives a reader that has already resolved a
previous pointer time to finish; a 404 for a named cycle object is a failed
snapshot and should cause the consumer to retry the pointer/object set rather
than fall back to fixed keys.

The self-hosting smoke profile exercises this exact website-shaped path. Its
fixture maps `/git-activity/data/current.json` and every relative pointer key
to the objects written through the S3 API, checks the cache headers, and
successfully reads and parses all three Parquet objects plus `meta.json`:

```bash
scripts/smoke-self-hosting.sh
```

## PVC and single-writer requirements

The exporter stores bare shallow repository mirrors under `/data/mirrors`.
`CLONE_ROOT` must match the writable mount path there (the reference ConfigMap
and Deployment do), and `git-activity-exporter-mirrors` mounts that path from a
`20Gi` PersistentVolumeClaim with `ReadWriteOnce` access and
`volumeMode: Filesystem`. The reference manifest pins `storageClassName: sata`
instead of inheriting a cluster default. On Rackspace Spot, use only the
approved `sata` or `sata-large` Cinder classes and confirm that the selected
class supports the requested size. The Cinder CSI driver formats filesystem
volumes as ext4 by default.

The directory must already exist, be writable by UID/GID 1000, and contain the
exact regular-file marker `.git-activity-exporter-clone-root` whose contents
are `git-activity-exporter clone root v1`. The reference self-hosting profiles
create this marker in their volume-init step. The exporter refuses to scan or
prune an unmarked directory, a symlink, the filesystem root, or a broad parent
such as `/data` or `/tmp`; this fail-closed check prevents a bad `CLONE_ROOT`
value from deleting unrelated files.

The mirrors are a rebuildable cache, not the published dataset. Losing the
PVC costs a slow cold collection cycle but does not delete S3 data. The volume
must be writable by UID/GID 1000; the pod `fsGroup: 1000` handles a fresh
root-owned volume. Rackspace Spot Cinder volumes cannot be expanded in place
or reclassified. Choose a supported class and enough capacity up front;
if it fills, provision a new PVC at the required size, point the Deployment at
it through GitOps, and let the exporter rebuild its cache before retiring the
old claim. Keep one replica and the `Recreate` strategy:
the namespace's `ResourceQuota` also caps the total pod count at one. Do not
attach an HPA or deploy another poller into this namespace. Two pods cannot
safely share the RWO volume and would race while publishing the same S3 keys.

This is a correctness boundary, not only a capacity preference. If two writers
ever bypass the quota, their staged objects, fixed-key mirror writes, pointer
PUTs, and pruning can interleave: the slower writer can move `current.json`
backward, one writer can prune the other writer's in-flight cycle, and readers
can observe a pointer whose objects are missing or mixed across cycles. The
reference Deployment's desired `replicas: 1`, `Recreate` strategy, and one-pod
quota are the GitOps enforcement; a second replica is unsupported until the
publication protocol has a cross-process lease and fencing.

### Mirror-volume recovery runbook

Treat the mirror PVC as a rebuildable cache and S3 as the recovery authority.
Do not delete `current.json`, immutable `cycles/<cycle_id>/` objects, or the
fixed-key snapshot while repairing the volume. The pointer names the last
complete dataset; fixed keys are repaired from that pointer on process start,
so they are not safe recovery input.

1. **Classify the incident without changing state.** Check the PVC, pod logs,
   and the read-only health surfaces:

   ```bash
   kubectl -n git-activity-exporter get pvc git-activity-exporter-mirrors
   kubectl -n git-activity-exporter get pods -l app=git-activity-exporter
   kubectl -n git-activity-exporter logs deployment/git-activity-exporter --since=2h
   kubectl -n git-activity-exporter port-forward deployment/git-activity-exporter 18080:8080
   curl --fail http://127.0.0.1:18080/health
   curl --fail http://127.0.0.1:18080/metrics
   ```

   Stop the port-forward after the check. An empty directory with the exact
   clone-root marker is a cold-cache recovery. A missing marker, unwritable
   mount, or missing PVC is a provisioning problem: restore the volume mount,
   marker-init step, ownership, or claim through the declarative GitOps
   manifests, then let ArgoCD reconcile. Never point `CLONE_ROOT` at a broad
   directory and never repair an ArgoCD-managed object with an imperative
   `kubectl` mutation.

2. **Allow the exporter to rebuild the cache.** A missing mirror is cloned
   from Forgejo. A damaged existing mirror is discarded and re-cloned after
   the refresh fails. The first cold cycle can take substantially longer than
   the normal poll interval; `/health` remains live while `/ready` stays 503
   until a restarted process commits its first complete publication. Keep one
   writer and do not manually delete arbitrary mirrors as a capacity fix.

3. **Verify the cycle outcome.** For a complete recovery, wait for
   `last_cycle_outcome=published`, then resolve `current.json` and confirm its
   four named objects exist, `meta.json.cycle_id` matches the pointer,
   `repos_scanned == repos_total`, and `repos_failed` is empty. A failed cold
   clone or volume error must not be mistaken for a quiet fleet. If the
   failure-rate guard reports `withheld`, the prior pointer and its fixed keys
   remain authoritative and no replacement dataset was committed; repair the
   Forgejo, network, or PVC cause and wait for the next poll. A cycle reported
   as `failed` has the same S3 safety guarantee and needs the underlying
   collection or publication error repaired first.

4. **Close the incident.** Confirm the next cycle is warm (the existing
   mirrors are fetched rather than cold-cloned), the health timestamp advances,
   and the PVC has enough free space for the largest incoming Git pack. Record
   whether the cache was empty, a mirror was damaged, or the volume itself was
   replaced, along with the committed cycle ID and any withheld/failed outcome.

### Mirror volume capacity

The `20Gi` PVC is the supported minimum, not a universal capacity guarantee.
Bare shallow mirrors grow with repository count and history depth, and a cold
clone or bounded deepen needs temporary pack space beside the existing mirror.
Size the claim for the current high-water usage plus the largest expected
incoming mirror or pack operation, with at least 20% free remaining. The
measured reference fleet used 14.04 GiB for its full mirror set and its
largest mirror was 3.4 GiB; a similar fleet should start at 30 GiB or more
and then resize from observed usage. Recheck the high-water mark after adding
repositories, widening `SHALLOW_SINCE_DAYS`, or changing the Forgejo owner.

The optional self-hosting `PrometheusRule` watches the PVC's kubelet volume
statistics. It warns below 20% free for 15 minutes, pages critically below
10% or 2 GiB free for 10 minutes, and warns when the capacity metric is
missing for 15 minutes. The Prometheus instance must scrape
`kubelet_volume_stats_available_bytes` and
`kubelet_volume_stats_capacity_bytes`; otherwise the missing-metrics alert is
the only safe signal. Keep the low-space threshold well above zero because a
Git fetch can need a temporary pack before it replaces refs.

When the volume fills, Git `ENOSPC`/quota errors are handled as a
cycle-fatal storage incident. The exporter preserves an existing mirror,
cleans a failed cold-clone `.git.tmp`, publishes nothing, and leaves the
previous S3 pointer authoritative. `/health` remains live so the volume and
staleness alerts can fire; after a replacement PVC is attached or known orphan
reclamation, the next poll retries automatically. The exporter does not
delete arbitrary live mirrors or publish the repositories that happened to
fit.

## Resource envelope and cold start

The reference Deployment requests `512Mi` of memory and limits the container
to `2Gi` (`100m`/`2` CPU). The request is a scheduling reservation, not a
process cap; the cgroup limit is the `2Gi` value. There is one process and one
sequential cycle, so collection lists, parsed rows, Arrow tables, and all four
serialized payloads can overlap in the same address space before the first S3
PUT. The exporter has no per-repo byte limit or streaming serializer.

These are the current measurements that size that envelope:

| Workload | Observed input/output | Resource implication |
|---|---:|---|
| Largest checked-in forensic blob measured (NEEDLE `HEAD`, 2026-09-27) | 21,270,143 bytes / 38,018 nonblank records | `git show HEAD:.beads/checkpoint/forensic.jsonl` reads the whole blob; parsing its 90-day window retained 34,417 events and reached 162,468KiB RSS on the measurement host. |
| 30-day fleet activity sample (2026-08-17) | ~14,000 commits; 41,626,557 changed `.beads/` lines; 16,650 migration closures | Line churn is not row count: `.beads/` lines are accumulated in commit totals, while the event log is parsed into event rows. A single 9,072,022-line/25,639-file artifact commit remains one commit row and is flagged by `TRIM_MAX_LINES`/`TRIM_MAX_FILES`; those thresholds do not cap memory. |
| Representative serialization probe at that sample's row counts | 6,128 hourly rows + 14,000 commit rows + 16,650 event rows → `hourly.parquet` 30,584 bytes, `commits.parquet` 303,121 bytes, `bead_events.parquet` 122,317 bytes, `meta.json` 590 bytes; total 456,612 bytes | The probe used the real Arrow schemas and representative row shapes, not a production cycle artifact. It reached 174,864KiB RSS locally, so serialized bytes substantially understate construction memory. Treat this as a regression baseline, not a hard capacity guarantee. |
| Largest mirror inputs | `agent-transcript-archive` 3.4GiB; `unfairmarket-research` 1.5GiB; all full mirrors 14.04GiB | These are PVC/clone and Git pack-operation bounds, not payload sizes. The first live cold pass exceeded the old 600-second Git timeout on both large histories; the reference ConfigMap now uses 1,800 seconds per Git attempt. |

The 2Gi limit is therefore a vertical capacity boundary, not a graceful
per-repository quota. A forensic file or commit scan that stays below it can
finish normally even when it is large. A Git timeout, unreadable forensic
blob, malformed record, or integrity failure is handled per repository:
`repos_failed` records the reason, the repo's rows are omitted, and the cycle
publishes the remaining fleet when the failed fraction is at most
`MAX_FAILURE_RATE` (20% by default). Above that fraction the cycle is
withheld and the previous pointer remains live. `WINDOW_DAYS` does not reduce
forensic input memory because the file is validated and parsed before its
window filter is applied.

If construction or parsing crosses the container's `2Gi` limit, Linux kills
the process with `OOMKilled`; there is no opportunity to turn that allocation
failure into a single-repo `repos_failed` entry. The Deployment restarts the
pod, `/ready` returns 503 again until a cycle succeeds, and a failure during
collection or payload generation has not written a new S3 object because all
four payloads are generated before publication. The previous pointer remains
the recovery anchor; any staged prefix left before the commit by a kill during
publication is inert and is removed by later retention cleanup. This is why a growing
forensic log needs vertical memory headroom or a future streaming/parser
change, not another exporter replica.

### First-deploy timing and scaling

A cold deployment clones the fleet serially before it can publish. NEEDLE
alone measured 148.6 seconds and 133MB for a 60-day cold clone, while an
existing mirror fetched in 1.21 seconds. The two largest histories exceeded
600 seconds during the first live fleet pass, so there is no defensible
single-minute SLA for a full-fleet cold cycle; plan for an hours-long first
publication rather than the warm-cycle cadence. The readiness probe permits
`240 × 30s = 2h` of unready time, but that is probe grace, not a clone
deadline: `/health` remains live and the pod is not restarted merely because
`/ready` is still 503. The hard per-attempt timeout is 1,800 seconds. With
roughly 111 repos, one timed-out attempt for every repo is already about 55.5
hours; the three-attempt remote retry policy makes the pathological ceiling
longer. These are failure ceilings, not the expected runtime.

After the first successful publication, a restart with the PVC intact performs
a warm fetch pass, not a fleet-wide cold clone. Keep `replicas: 1` and
`Recreate`: this writer has no S3 lease or fencing protocol, so horizontal
scaling would corrupt the single destination prefix. Scale vertically (raise
the request and limit in GitOps) or reduce the reporting/fleet workload until
payload construction remains comfortably below `2Gi`; do not add replicas as
a memory workaround.

## Deployment probes and rollout behavior

The container port is named `health` and is 8080. The Deployment uses:

- Liveness: `GET /health`, initial delay 15 seconds, period 30 seconds.
- Readiness: `GET /ready`, initial delay 30 seconds, period 30 seconds,
  failure threshold 240.

`/health` returns 200 once the process has bound its server, even while the
first cold cycle is cloning the fleet. Its JSON payload reports
`last_successful_cycle_at` and `last_cycle_outcome`; alert when the timestamp
is older than two `POLL_INTERVAL_SECONDS` intervals as documented in
[`configuration.md`](configuration.md#staleness-alert). `/ready` returns 503
until the process has completed its first successful publication, then remains
200 for that process lifetime. This separation is intentional: a cold start
can exceed ordinary probe windows, and using publication readiness as liveness
would restart the pod forever before its first cycle finished. A later failed
or withheld cycle does not clear readiness; use the health payload for
freshness and outcome, and inspect the published `meta.json` for coverage.

## Operational monitoring

The exporter exposes two complementary monitoring surfaces:

- `/health` is the JSON liveness and freshness snapshot. It is suitable for a
  read-only probe and for an operator's first diagnosis.
- `/metrics` is a dependency-free Prometheus exposition endpoint. It exports
  publication age, withheld and failed cycle counters, consecutive prune
  failures, and consecutive publication failures. It does not expose tokens,
  S3 endpoints, repository names, or error text.

Apply the optional Prometheus Operator resources in
[`examples/self-hosting/monitoring.yaml`](../../examples/self-hosting/monitoring.yaml)
alongside the workload, or carry their equivalent `Service`, `ServiceMonitor`,
and `PrometheusRule` resources into the GitOps deployment. The rule selector
labels must match the target Prometheus instance. The reference thresholds are:

| Signal | Alert threshold | Severity | Why it matters |
|---|---|---|---|
| Last successful publication | No publication after two poll intervals, or published age over two poll intervals; hold 10m | critical | The pointer is no longer fresh. |
| Withheld cycles | At least two in a rolling two-hour window; hold 10m | warning | The failure-rate guard is repeatedly refusing partial data. |
| `prune.consecutive_failures` | At least one for 15m | warning | New data can publish while old cycle cleanup is stuck. |
| Publication failures | At least two consecutive attempts; hold 10m | critical | The previous complete pointer remains live while new writes fail. |
| Monitoring scrape | `/metrics` absent for 5m | critical | The alert surface itself is blind. |
| Mirror PVC low space | Less than 20% free for 15m | warning | A cold clone or fetch may soon fail even though current cycles still publish. |
| Mirror PVC critical space | Less than 10% or 2GiB free for 10m | critical | Git writes may fail; the exporter protects the previous publication. |
| Mirror PVC metrics missing | Kubelet capacity metric absent for 15m | warning | Capacity alerting is blind and must be repaired before trusting the volume state. |

For the default `POLL_INTERVAL_SECONDS=3600`, the two-hour windows represent
two attempts. A single transient withheld cycle or prune error is intentionally
visible in `/health` and logs but does not page. The startup grace applies only
to the no-publication state; once a publication exists, its age is measured
from its `generated_at` timestamp.

### Cycle alert runbook

Use read-only access while investigating. Do not delete S3 objects, edit a
Secret, restart the Deployment manually, or use `kubectl apply`, `patch`,
`rollout`, or `set image` against this ArgoCD-managed workload.

1. **Confirm the alert and classify the cycle.** Check the Prometheus alert
   expression and target status, then inspect the live pod without exposing
   credentials:

   ```bash
   kubectl -n git-activity-exporter get pods -l app=git-activity-exporter
   kubectl -n git-activity-exporter logs deployment/git-activity-exporter --since=2h
   kubectl -n git-activity-exporter port-forward deployment/git-activity-exporter 18080:8080
   curl --fail http://127.0.0.1:18080/health
   curl --fail http://127.0.0.1:18080/metrics
   ```

   Stop the port-forward when finished. `last_cycle_outcome=withheld` means
   the failure-rate guard protected the previous dataset; `failed` means the
   attempt raised outside that guard. A non-zero
   `prune.consecutive_failures` is post-commit cleanup only and does not make
   the latest publication invalid.

2. **For withheld cycles**, find the `cycle withheld` warning and the preceding
   `repo ... failed` lines. Check the affected Forgejo repositories, token
   refresh status, and the `MAX_FAILURE_RATE` value in the committed ConfigMap.
   Correct the Forgejo/network/volume/configuration cause through GitOps or
   the credential's managed source, then wait for the next poll. Do not lower
   `MAX_FAILURE_RATE` or publish the partial output just to clear an alert;
   verify the next `/health` outcome is `published` and inspect its `meta.json`
   coverage.

3. **For stale or failed cycles**, check whether the log says `publication
   failed` or only `cycle failed`. For a publication failure, read the current
   pointer and its metadata through the normal read-only S3/dashboard path and
   confirm that they still name one complete cycle. Check the S3 endpoint,
   bucket/prefix, addressing style, and the read/write permission preflight;
   fix inputs declaratively and wait for a retry. For collection or payload
   failures, inspect the sanitized error and the repository/PVC symptoms; a
   restart is not the first recovery step because `/health` is deliberately
   live while a cycle retries.

4. **For prune failures**, use the warning's committed and affected cycle IDs
   to identify the retained prefix. Verify that the writer still has the
   configured list and delete permissions and that the S3 service is healthy.
   Leave old prefixes in place while investigating; pruning is best effort and
   the next successful cleanup will retry them. The alert clears when
   `prune.consecutive_failures` returns to zero.

5. **Close the incident only after recovery is observable.** The health
   payload must show `last_cycle_outcome: "published"` with a timestamp newer
   than two poll intervals, the publication-failure streak must be zero, and
   any prune alert must have cleared. Confirm the Prometheus target is still
   scraping and record the relevant sanitized log line and GitOps/secret
   change in the incident. If the pod itself is unhealthy, correct the image,
configuration, Secret source, PVC, or resource request in Git and let ArgoCD
reconcile; use the safe rollback procedure below for a bad release.

### Mirror volume capacity runbook

For a low-space, critical-space, or missing-volume-metrics alert:

1. Confirm the alert's `namespace` and `persistentvolumeclaim` labels, then
   inspect `kubelet_volume_stats_available_bytes` and
   `kubelet_volume_stats_capacity_bytes` for the mirror PVC. If the metrics
   are missing, repair the kubelet/Prometheus scrape before making a sizing
   decision.
2. Check `/health`, `/metrics`, and the pod logs. A full volume is reported as
   `mirror volume exhausted; cycle failed without publication`; a prior
   `current.json` remains the recovery anchor. Do not treat a partial cycle as
   safe merely because some repositories scanned.
3. Rackspace Spot Cinder volumes cannot be expanded in place or reclassified.
   If capacity must grow, provision a new PVC with an approved class and
   supported size, then update the Deployment claim reference through the
   declarative-config GitOps path. The mirror cache will rebuild on the new
   claim. Otherwise reclaim only known orphaned mirrors by changing the
   owner/denylist configuration through GitOps. Do not manually delete live
   mirrors or mutate the ArgoCD-managed PVC.
4. Wait for the next poll and verify a new `published` outcome, a newer
   `last_successful_cycle_at`, and a recovered free-space ratio. A PVC loss
   is recoverable but causes a full cold clone, so allow the normal readiness
   grace before treating the replacement pod as unhealthy.

## Argo and GitOps reconciliation

There are two related Argo paths:

1. **Argo Events/Workflows in the ardenone-cluster `ci` lane** must receive the
   configured push webhook, filter for `push` on `refs/heads/main` (excluding
   CI write-back), run the test/version/build workflow, and publish the
   versioned image. This application-specific route and graph are pending;
   no release should be attempted until they are deployed and verified.
2. **ArgoCD in the ardenone cluster** discovers the
   `k8s/ardenone-cluster/git-activity-exporter/` namespace directory through
   `manifest-appset-ardenone-cluster`. It creates the generated application
   `git-activity-exporter-ns-ardenone-cluster` targeting
   `https://k3s-server-a.ardenone.com:6443` and reconciles the plain manifests
   with automated sync, prune, and self-heal enabled.

The workload directory deliberately has no additional `*-application.yml`:
the namespace ApplicationSet owns plain manifests there. Adding a second
Application for the same directory creates competing ArgoCD owners.

After the release port is verified, the normal release sequence is:

1. Push the application change to Forgejo `main`.
2. Let the sensor start the WorkflowTemplate and wait for tests and the
   versioned image push to succeed.
3. Let the workflow pin that image tag in `declarative-config`, push the GitOps
   commit, and verify the generated ArgoCD Application and Deployment.
4. Run the post-reconcile verification below with the GitOps commit SHA and
   exact semver image tag. It confirms the generated ArgoCD Application is
   `Synced` and `Healthy`, the replacement pod is running the requested image,
   the `/health` and `/ready` probe paths are wired correctly, and the running
   process reports a successful publication.
5. Confirm the resulting `meta.json` freshness and coverage before calling
   the release complete.

## Post-reconcile verification

After pushing the image-pin commit, wait for the generated Application and
verify the live workload from a machine with read-only ArgoCD and Kubernetes
access. The repository-owned helper performs the checks as one bounded,
repeatable command:

```bash
scripts/verify-gitops-deployment.sh \
  --app git-activity-exporter-ns-ardenone-cluster \
  --revision <gitops-image-pin-commit-sha> \
  --image ronaldraygun/git-activity-exporter:<semver>
```

The helper:

- waits for the ArgoCD Application to be `Synced` and `Healthy`, then requires
  its observed revision to equal `--revision`;
- inspects the Deployment template and every selected pod, requiring the
  exact semver-pinned `--image`, desired `replicas: 1`, the `Recreate` strategy,
  exactly one `Running`/`Ready` pod, and a ready container;
- checks that no HorizontalPodAutoscaler targets the exporter Deployment;
- checks that the reconciled `git-activity-exporter-single-writer`
  `ResourceQuota` still caps the namespace at one pod;
- checks that the Deployment's named `health` port is 8080, liveness is
  `GET /health`, and readiness is `GET /ready`;
- creates only a loopback `kubectl port-forward` and checks live `/health=200`
  and `/ready=200`; and
- requires `/health` to report both a non-null
  `last_successful_cycle_at` and `last_cycle_outcome: "published"`. That
  outcome is the application-level evidence that a complete publication
  committed; inspect the published `meta.json` for its freshness and coverage.

The helper never applies, patches, deletes, restarts, or rolls back a cluster
resource. A port-forward is temporary and local; its process is cleaned up on
exit. If the command fails, inspect ArgoCD status, pod events/logs, and the
published metadata read-only, then correct the image pin or workload inputs in
Git.

### Safe rollback

Rollback is another desired-state change, not a live cluster operation. Keep
the previous image tag and the image-pin commit SHA in the release record. If
the new pod is unhealthy or its publication is bad:

1. Identify the prior pin from the parent of the bad GitOps commit, for
   example `git show <bad-commit>^:k8s/ardenone-cluster/git-activity-exporter/deployment.yml`.
2. In the `declarative-config` checkout, change only the Deployment image back
   to that prior semver tag. If the bad commit changed only that image line,
   `git revert --no-edit <bad-commit>` is equivalent; do not use a whole-file
   restore for a commit that contains unrelated changes.
3. Commit the rollback on `main` with the prior image and run `git push origin
   main` to the configured Forgejo `origin`. ArgoCD will reconcile that new
   commit; do not use `kubectl rollout undo`, `kubectl set image`, or another
   direct cluster mutation.
4. Run `scripts/verify-gitops-deployment.sh` again with the rollback commit
   SHA and prior image tag. Do not call the rollback complete until ArgoCD is
   `Synced`/`Healthy`, the pods run the prior image, both probes pass, and the
   process reports a new successful publication.

For troubleshooting, use read-only ArgoCD/Kubernetes inspection and workflow
logs. Fix image pins, configuration, secret provisioning, PVC sizing, or
probe behavior in Git; do not mutate ArgoCD-managed resources live.
