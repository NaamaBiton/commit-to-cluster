#!/usr/bin/env bash
set -euo pipefail

# Move to the bootstrap directory
cd "$(dirname "$0")"

CLUSTER_NAME="commit-to-cluster"
ARGOCD_VERSION="v3.6.7"
ARGOCD_NAMESPACE="argocd"

echo "==> Checking Kind cluster..."

if ! kind get clusters | grep -Fxq "$CLUSTER_NAME"; then
  echo "==> Creating Kind cluster..."
  kind create cluster --config kind-config.yaml
else
  echo "==> Kind cluster already exists."
fi

# Make sure kubectl uses the correct cluster
kubectl config use-context "kind-${CLUSTER_NAME}"

echo "==> Creating Argo CD namespace..."

kubectl create namespace "$ARGOCD_NAMESPACE" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "==> Installing Argo CD ${ARGOCD_VERSION}..."

kubectl apply \
  --server-side \
  --force-conflicts \
  -n "$ARGOCD_NAMESPACE" \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

echo "==> Waiting for Argo CD CRDs..."

kubectl wait \
  --for=condition=Established \
  --timeout=180s \
  crd/applications.argoproj.io \
  crd/appprojects.argoproj.io

echo "==> Waiting for Argo CD components..."

kubectl rollout status deployment/argocd-server \
  -n "$ARGOCD_NAMESPACE" --timeout=180s

kubectl rollout status deployment/argocd-repo-server \
  -n "$ARGOCD_NAMESPACE" --timeout=180s

kubectl rollout status statefulset/argocd-application-controller \
  -n "$ARGOCD_NAMESPACE" --timeout=180s

echo "==> Applying the GitOps root application..."

kubectl apply -f ../argocd/root-app.yaml

echo "==> Bootstrap completed successfully!"
