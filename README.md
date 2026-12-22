# commit-to-cluster

How a developer's commit becomes a running container in production, and why each step can be trusted.

```
 push ─▶ CI (ci.yml) ─▶ build (build-and-push.yml) ─▶ GHCR  image:sha-<commit>@sha256:<digest>
         gitleaks        docker build                       │
         pytest          Trivy scan (gate)                  │ deploy-dev job (automatic)
         pip-audit       push + cosign sign                 ▼
                                          kustomize/environments/dev ──▶ Argo CD ──▶ namespace dev
                                                            │
                       "promote to prod" workflow + ⏸ approval + cosign verify (same digest)
                                                            ▼
                                          kustomize/environments/prod ─▶ Argo CD ──▶ namespace prod
```

## Repository layout

| Path | What it is |
|---|---|
| `app/` | FastAPI app (`/`, `/health`), tests, Dockerfile |
| `.github/workflows/ci.yml` | Checks on every PR, and on pushes to `main` that change code or workflows: secret scan, tests, dependency audit |
| `.github/workflows/build-and-push.yml` | Runs only after CI passes on `main`: builds, scans, pushes and signs the image, deploys it to dev |
| `.github/workflows/promote.yml` | Started by hand, needs approval: verifies the signature, promotes dev's image to prod |
| `.github/workflows/lint.yml` | Checks hand-written YAML: yamllint, `kustomize build` of each environment, kubeconform |
| `infrastructure/bootstrap/` | Creates the kind cluster and installs Argo CD (the only manual `kubectl apply`) |
| `infrastructure/argocd/` | Root app (app-of-apps), the AppProject and the dev/prod Applications |
| `kustomize/base/` | Plain Kubernetes manifests shared by both environments |
| `kustomize/environments/{dev,prod}/` | Per-environment differences: namespace, replicas, image tag + digest |

## Running it

Prerequisites: `docker`, `kind`, `kubectl`.

One-time GitHub setup: create the **`production`** environment (Settings → Environments) with yourself as **required reviewer** and deployment branches limited to `main`. The promote workflow waits for this approval.

One-time signing key setup (the private key never goes into the repo):

```bash
cosign generate-key-pair                          # asks for a password → cosign.key + cosign.pub
gh secret set COSIGN_PRIVATE_KEY < cosign.key
gh secret set COSIGN_PASSWORD                     # same password
git add cosign.pub                                # public key: committed, used to verify
# then delete cosign.key, or keep it offline (it's in .gitignore)
```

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

Argo CD checks Git about every 3 minutes. To pick up a commit immediately, click **Refresh** on the app in the UI.

To see exactly what Argo CD applies to an environment:

```bash
kubectl kustomize kustomize/environments/prod
```

## How a change moves from dev to prod

1. A developer pushes (or merges a PR) to `main`. `ci.yml` runs gitleaks, pytest and pip-audit. All must pass.
2. Only if CI succeeds, `build-and-push.yml` builds the image, scans it with Trivy, pushes it to GHCR as `sha-<short commit>` and signs it with cosign.
3. **Dev, automatic:** the `deploy-dev` job writes the new tag and digest to `kustomize/environments/dev/kustomization.yaml` and commits `dev: deploy sha-<commit>` to `main`. Argo CD deploys it.
4. **Prod, with approval:** once dev looks good, run **Actions → "promote to prod" → Run workflow**. The job waits for approval on the `production` GitHub Environment. After **Approve**, it checks dev's image is signed with our key (`cosign.pub`), then copies dev's exact tag and digest into `kustomize/environments/prod/kustomization.yaml` and commits `prod: promote sha-<commit>`. Argo CD deploys it.

```yaml
    newTag: sha-<commit>        # which commit (readable)
    digest: sha256:<digest>     # what actually runs (immutable)
```

The image becomes `…:sha-<commit>@sha256:<digest>`. When both are present, the digest decides what is pulled, so re-pointing the tag in the registry can't change what runs.

The artifact tested in dev is byte-for-byte the one that runs in prod: it is never rebuilt, only the pointer in Git moves. Git history (`git log -- kustomize/environments/`) is the audit log of what ran where, and the environment's deployment history shows who approved each promotion.

Details:
- Both writers use the built-in `GITHUB_TOKEN` (`contents: write` only in those two jobs, expires when the job ends). No stored deploy keys; the only stored secret is the cosign signing key.
- Commits made with `GITHUB_TOKEN` don't trigger workflows, so a deploy commit never causes a rebuild. CI's `push` trigger is also limited to `app/**` and the workflows.
- Both jobs share a `concurrency` group, so they never write to `main` at the same time.

## Operating it

**Someone changes the cluster by hand.** Both Applications have `selfHeal: true`, so Argo CD reverts any change that isn't in Git:

```bash
kubectl -n prod scale deploy/commit-to-cluster --replicas=5
kubectl -n prod get deploy commit-to-cluster -w      # goes back to 2 within seconds
```

The same happens when a security control is deleted:

```bash
kubectl -n prod delete networkpolicy commit-to-cluster
kubectl -n prod get networkpolicy -w                 # recreated within seconds (new AGE)
```

`prune: true` also deletes resources that are removed from Git. The only way to change production is a commit to Git.

**Someone runs their own pod.** This one is stopped before it exists, by Pod Security Admission (`restricted` on `dev` and `prod`), not by Argo CD:

```bash
kubectl -n prod run test --image=nginx
```

```
Error from server (Forbidden): pods "test" is forbidden: violates PodSecurity "restricted:latest":
allowPrivilegeEscalation != false (...), unrestricted capabilities (...),
runAsNonRoot != true (...), seccompProfile (...)
```

Nothing is created: the API server rejects any pod that isn't hardened, whoever sends it.

**Rolling back a bad release.** Revert the promotion commit:

```bash
git pull
git log --oneline -- kustomize/environments/prod    # find the "prod: promote sha-…" commit
git revert <that commit> --no-edit
git push
```

Argo CD redeploys the previous digest to prod; dev is untouched. The revert only changes a manifest, so nothing is rebuilt. When the fix is ready, it flows through dev and is promoted again as usual. Helm-style or `kubectl rollout undo` rollbacks would be overwritten by self-heal. Git is the single source of truth, so the rollback goes through Git and is recorded like any other change.

## Security controls along the path

### Source and CI
| Control | Why |
|---|---|
| gitleaks over the **full Git history** | A secret deleted in a later commit is still leaked |
| pytest + pip-audit on every PR and code push | A commit that fails tests or has dependencies with known CVEs is never built or deployed |
| Actions pinned by **commit SHA** | A tag can be moved to malicious code; a SHA can't |
| Scanner images (gitleaks, Trivy) pinned by **digest** | Same reason. Security tools run with access to the code and the Docker socket, and scanners themselves have been supply-chain targets. |
| `permissions: contents: read` by default | The workflow token can't modify the repo. Only `deploy-dev` and `promote` get `contents: write`, and only for that job. |
| `persist-credentials: false` in the jobs that don't push | The token isn't left in `.git/config` for later steps to read. The two writer jobs keep it because they push, and they run only our own `sed` + `git` commands. |
| Manifests and workflows **linted** in a separate `lint.yml` (yamllint, `kustomize build`, kubeconform) | A broken or invalid manifest fails in CI, not in Argo CD. Separate from `ci.yml` so a manifest change never rebuilds the image. |
| CI and build are **separate workflows** | PR code runs without registry credentials. Only a successful push to `main` gets `packages: write`. |

### Build and image
| Control | Why |
|---|---|
| Base image pinned by **digest** | Reproducible builds; the base can't change underneath us |
| Small `slim` base, `.dockerignore` excludes tests and dev deps | Smaller attack surface, fewer CVEs |
| Runs as **non-root UID 10001** | Works with `runAsNonRoot` and Pod Security `restricted` |
| Trivy scan **before** push, fails on fixable HIGH/CRITICAL | A vulnerable image never reaches the registry |
| Image tagged with the commit SHA, deployed by digest | Every running container traces back to an exact commit |
| **cosign signing** of the digest with our private key (repo secret, read only by the sign step) | Proves the image came out of our build, after all the gates. Anyone with GHCR access can push an image, but not sign it. |
| **Signature verified before promotion** against `cosign.pub` in the repo | An image pushed to GHCR by any other means, or a digest edited into Git by hand, can't be promoted to prod |

### Registry
GHCR, written only by the build workflow's short-lived `GITHUB_TOKEN`. No long-lived registry credentials exist anywhere.

### GitOps repository
The repo is the control plane.

- **Prod is gated by the `production` GitHub Environment:** the promote job can't run until a required reviewer approves it. Only `main` can deploy to it.
- Only two jobs can write to the repo, each with a short-lived `GITHUB_TOKEN`, and only after CI passed (dev) or after approval (prod).
- **Known gap:** `main` doesn't require PRs, because a PR-only rule would also block CI's deploy commits, and `GITHUB_TOKEN` can't be exempted. In a team I'd move the write-back to a GitHub App that can bypass a PR-only ruleset, require 1+ approvals on PRs, and restrict who can approve `production`.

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

- **Kustomize over Helm.** One app, two environments that differ by a namespace, a replica count and a digest. Plain YAML plus a small folder per environment is easier to review than templates. Helm pays off when packaging an app for many consumers.
- **GHCR instead of a local registry.** It's free, already authenticated by GitHub Actions and reachable from kind without extra setup.
- **Auto-sync in prod.** The gate is the approval before the commit, not a Sync button in Argo CD. Auto-sync with self-heal also guarantees the cluster always matches Git.
- **CD in GitHub Actions, not an extra tool.** Dev updates automatically; prod is one approved click. Argo CD Image Updater or Kargo could do this, but they add components to install and secure. A few lines of workflow with the built-in token are easier to review.
- **Folders per environment, not branches.** Promotion copies two lines between `environments/dev` and `environments/prod` on one branch. Environment branches drift apart and merges carry unrelated changes.
- **cosign with a key pair, not keyless.** The trust anchor is a key we own, and verification works offline with only `cosign.pub`. The cost: the private key is a secret to protect, and if it leaks it must be rotated (new pair, update the secret and `cosign.pub`). Keyless (GitHub OIDC + Sigstore) would remove the key entirely, at the price of relying on Sigstore's public services.
- **Single cluster, two namespaces.** Enough to show promotion locally. In real production, prod would be a separate cluster with its own Argo CD or a separate AppProject and RBAC.

Not implemented yet, in the order I would add them:

1. **Signature check in the cluster:** signing and the pre-promotion check are done; the next step is a Kyverno `verifyImages` policy (or sigstore policy-controller), so the cluster itself refuses unsigned images, also in dev and also for a digest edited by hand.
2. **SBOM and provenance** attestations attached to the image (an SBOM from Trivy, signed with `cosign attest`): a record of what's inside each image and how it was built, for answering "are we affected?" when a new CVE is announced.
3. Lock transitive Python dependencies with hashes (`pip-compile --generate-hashes`).
4. **PR-only `main`:** move the CI write-back to a GitHub App that can bypass a PR-only ruleset, then require reviewed PRs for every human change.
5. **Smoke test before promotion:** a check against dev that must pass before the promote job can run.
6. Argo CD hardening: SSO and RBAC instead of the initial admin password, and locking down the `default` AppProject used by the root app.
