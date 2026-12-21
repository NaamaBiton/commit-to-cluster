# commit-to-cluster

How a developer's commit becomes a running container in production, and why each step can be trusted.

```
 developer ──PR──▶ GitHub ──▶ CI (ci.yml)          ──▶ build (build-and-push.yml) ──▶ GHCR
                              gitleaks                  docker build                   image@sha256
                              pytest                    trivy scan (gate)
                              pip-audit                 push
                                                                                         │
                                                       digest written to Git             │
                                                                                         ▼
                                     kustomize/overlays/dev  ──PR + review──▶  kustomize/overlays/prod
                                               │                                         │
                                               ▼                                         ▼
                                     Argo CD ─▶ namespace dev                  Argo CD ─▶ namespace prod
                                                       (kind cluster, auto-sync + self-heal)
```

## Repository layout

| Path | What it is |
|---|---|
| `app/` | FastAPI app (`/`, `/health`), tests, Dockerfile |
| `.github/workflows/ci.yml` | Checks on every PR and push: secret scan, tests, dependency audit |
| `.github/workflows/build-and-push.yml` | Runs only after CI passes on `main`: builds, scans, pushes the image |
| `infrastructure/bootstrap/` | Creates the kind cluster and installs Argo CD (the only manual `kubectl apply`) |
| `infrastructure/argocd/` | Root app (app-of-apps), the AppProject and the dev/prod Applications |
| `kustomize/base/` | Plain Kubernetes manifests shared by both environments |
| `kustomize/overlays/{dev,prod}/` | Per-environment differences: namespace, replicas, image digest |

## Running it

Prerequisites: `docker`, `kind`, `kubectl`.

```bash
./infrastructure/bootstrap/bootstrap.sh
```

This creates the `commit-to-cluster` kind cluster, installs a pinned Argo CD version and applies the root application. From then on, everything is managed from Git.

```bash
kubectl get applications -n argocd            # root, dev, prod → Synced / Healthy
kubectl get pods -n dev
kubectl get pods -n prod

# Argo CD UI
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl -n argocd port-forward svc/argocd-server 8080:443      # https://localhost:8080, user: admin

# The app
kubectl -n dev port-forward svc/commit-to-cluster 8000:80     # curl localhost:8000/health
```

To see exactly what Argo CD applies to an environment:

```bash
kubectl kustomize kustomize/overlays/prod
```

## How a change moves from dev to prod

1. A developer opens a PR. `ci.yml` runs gitleaks, pytest and pip-audit. All must pass.
2. The PR is merged to `main`. If it touches `app/` or the workflows, CI runs again, and only if it succeeds does `build-and-push.yml` build the image, scan it with Trivy and push it to GHCR as `sha-<commit>`.
3. **Deploy to dev:** the build's summary page shows the tag and digest. Put both in `kustomize/overlays/dev/kustomization.yaml` and push:

   ```yaml
       newTag: sha-<commit>        # which commit (readable)
       digest: sha256:<digest>     # what actually runs (immutable)
   ```

   The image becomes `…:sha-<commit>@sha256:<digest>`. When both are present, the digest decides what is pulled, so re-pointing the tag in the registry can't change what runs.

   Once it's on `main`, Argo CD syncs dev.
4. **Promote to prod:** once it's verified in dev, copy **the same two lines** into `kustomize/overlays/prod/kustomization.yaml`. Once it's on `main`, Argo CD syncs prod.

Every environment change is a small commit made by a person. There is no bot with write access to the repo. Once `main` is protected (see below), these commits go through PRs like any other change.

Manifest-only commits (digest bumps, promotions, rollbacks) don't rebuild the image: CI's `push` trigger has a `paths:` filter for `app/**` and the workflows.

The artifact tested in dev is byte-for-byte the one that runs in prod: it is never rebuilt, and the digest can't be moved the way a tag can. A promotion is a small, reviewable Git diff, so Git history is the audit log of what ran where and who approved it.

## Operating it

**Someone changes the cluster by hand.** Both Applications have `selfHeal: true`, so Argo CD reverts any change that isn't in Git:

```bash
kubectl -n prod scale deploy/commit-to-cluster --replicas=5
kubectl -n prod get deploy commit-to-cluster -w      # goes back to 2 within seconds
```

`prune: true` also deletes resources that are removed from Git. The only way to change production is a reviewed commit.

**Rolling back a bad release.** Revert the promotion commit. `main` only accepts PRs, so the revert is a PR too:

```bash
git switch -c rollback origin/main
git revert <promotion-commit>
git push -u origin rollback
gh pr create --fill        # CI runs, merge → Argo CD redeploys the previous digest
```

Argo CD redeploys the previous digest. Helm-style or `kubectl rollout undo` rollbacks would be overwritten by self-heal. Git is the single source of truth, so the rollback goes through Git and is recorded like any other change.

## Security controls along the path

### Source and CI
| Control | Why |
|---|---|
| gitleaks over the **full Git history** | A secret deleted in a later commit is still leaked |
| pytest + pip-audit on every PR | Broken code or dependencies with known CVEs never reach `main` |
| Actions pinned by **commit SHA** | A tag can be moved to malicious code; a SHA can't |
| Scanner images (gitleaks, Trivy) pinned by **digest** | Same reason. Security tools run with access to the code and the Docker socket, and scanners themselves have been supply-chain targets. |
| `permissions: contents: read` by default | The workflow token can't modify the repo |
| `persist-credentials: false` | The token isn't left in `.git/config` for later steps to read |
| CI and build are **separate workflows** | PR code runs without registry credentials. Only a successful push to `main` gets `packages: write`. |

### Build and image
| Control | Why |
|---|---|
| Base image pinned by **digest** | Reproducible builds; the base can't change underneath us |
| Small `slim` base, `.dockerignore` excludes tests and dev deps | Smaller attack surface, fewer CVEs |
| Runs as **non-root UID 10001** | Works with `runAsNonRoot` and Pod Security `restricted` |
| Trivy scan **before** push, fails on fixable HIGH/CRITICAL | A vulnerable image never reaches the registry |
| Image tagged with the commit SHA, deployed by digest | Every running container traces back to an exact commit |

### Registry
GHCR, written only by the build workflow's short-lived `GITHUB_TOKEN`. No long-lived registry credentials exist anywhere.

### GitOps repository
The repo is the control plane, so `main` should be protected by a ruleset (next step; today I push directly):

- Changes only through PRs, and the CI checks (`secret-scan`, `test`) must pass. No force-push, no deletion.
- Nobody bypasses it, and CI has no write access to the repo.
- Required approvals 0 only because I'm the sole developer and GitHub doesn't let you approve your own PR. In a team: 1+ approvals and a `CODEOWNERS` entry for `kustomize/overlays/prod/`.

This makes "who can deploy to prod" the same as "who can merge a PR".

### Argo CD
| Control | Why |
|---|---|
| Dedicated **AppProject** (`infrastructure/argocd/apps/project.yaml`) | Even a malicious manifest in the repo can only deploy from this repo, into `dev`/`prod`, and only Deployment, Service, ServiceAccount, NetworkPolicy (plus Namespace). No ClusterRoles, Secrets, CRDs or webhooks. |
| `selfHeal` + `prune` | Drift from Git is automatically reverted |
| Pinned Argo CD version in bootstrap | Known, reviewed version |

### Cluster
| Control | Why |
|---|---|
| Pod Security Admission **`restricted`** on `dev` and `prod`, set by Argo CD | The API server rejects privileged or root pods, whatever the manifest says |
| Container: non-root, read-only filesystem, all capabilities dropped, no privilege escalation, `RuntimeDefault` seccomp | Limits what an attacker can do if the app is compromised |
| Own ServiceAccount, token **not mounted** | A compromised pod can't talk to the Kubernetes API |
| NetworkPolicy: ingress only on 8000, **all egress blocked** | The app calls nothing, so a compromised pod can't reach out or exfiltrate |
| Resource requests/limits, readiness and liveness probes | Stability; one pod can't starve the node |

## Deliberate choices and what I left out

- **Kustomize over Helm.** One app, two environments that differ by a namespace, a replica count and a digest. Plain YAML plus small overlays is easier to review than templates. Helm pays off when packaging an app for many consumers.
- **GHCR instead of a local registry.** It's free, already authenticated by GitHub Actions and reachable from kind without extra setup.
- **Auto-sync in prod.** The gate is the reviewed PR, not a button in Argo CD. Auto-sync with self-heal also guarantees the cluster always matches Git.
- **No bot writes to Git.** Deploying to dev is a manual one-line PR rather than an automatic commit from CI. Automating it would need a credential that can bypass branch protection (a deploy key or GitHub App) or an extra component (Argo CD Image Updater). For one app, a human PR is simpler and keeps one rule for everyone. It's the first thing I'd automate as the team grows.
- **Single cluster, two namespaces.** Enough to show promotion locally. In real production, prod would be a separate cluster with its own Argo CD or a separate AppProject and RBAC.

Not implemented yet, in the order I would add them:

1. **Image signing and verification:** cosign keyless signing in CI (GitHub OIDC) plus a Kyverno `verifyImages` policy, so the cluster only runs images this pipeline built. This is the strongest answer to "why can the process be trusted".
2. **SBOM and provenance** attestations attached to the image.
3. Lock transitive Python dependencies with hashes (`pip-compile --generate-hashes`).
4. Argo CD hardening: SSO and RBAC instead of the initial admin password, and locking down the `default` AppProject used by the root app.
