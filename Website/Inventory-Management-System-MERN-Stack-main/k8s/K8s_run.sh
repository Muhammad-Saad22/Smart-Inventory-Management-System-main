#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${REMOTE_DIR:?REMOTE_DIR is required}"

ENV_FILE="${REMOTE_DIR}/deploy.env"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "Missing deployment environment file: $ENV_FILE" >&2
  exit 1
fi

chmod 600 "$ENV_FILE"
# The workflow creates this file using shell-escaped values.
# shellcheck disable=SC1090
source "$ENV_FILE"

: "${DOCKERHUB_USERNAME:?DOCKERHUB_USERNAME is required}"
: "${IMAGE_TAG:?IMAGE_TAG is required}"
: "${JWT_SECRET:?JWT_SECRET is required}"
JWT_EXPIRES_IN="${JWT_EXPIRES_IN:-1d}"

NAMESPACE="smart-inventory"

cleanup() {
  unset JWT_SECRET JWT_EXPIRES_IN
  rm -rf -- "$REMOTE_DIR"
}
trap cleanup EXIT

command -v kubectl >/dev/null 2>&1 || {
  echo "kubectl is not installed or is not available in PATH." >&2
  exit 1
}

kubectl cluster-info >/dev/null

# These infrastructure prerequisites must be prepared once on the VM
# with K8s_Prerequisites.sh before the first application deployment.
kubectl get ingressclass nginx >/dev/null
kubectl get deployment local-path-provisioner -n local-path-storage >/dev/null

# Apply the existing manifests without editing or regenerating any YAML.
kubectl apply -f "$SCRIPT_DIR/00-namespace.yaml"
kubectl apply -f "$SCRIPT_DIR/01-storageclass.yaml"

# Update/create the application secret on every deployment while preserving
# the same JWT secret value supplied through GitHub Actions Secrets.
kubectl create secret generic ims-secrets \
  --namespace "$NAMESPACE" \
  --from-literal=JWT_SECRET="$JWT_SECRET" \
  --from-literal=JWT_EXPIRES_IN="$JWT_EXPIRES_IN" \
  --dry-run=client -o yaml | kubectl apply -f -

for manifest in \
  02-mongo.yaml \
  03-auth-service.yaml \
  04-product-service.yaml \
  05-order-service.yaml \
  06-inventory-service.yaml \
  07-statistics-service.yaml \
  08-api-gateway.yaml \
  09-frontend.yaml \
  10-ingress.yaml \
  11-hpa.yaml
do
  kubectl apply -f "$SCRIPT_DIR/$manifest"
done

# Set the images built by this GitHub Actions run.
# Container and Deployment names match the existing Kubernetes YAML.
kubectl set image deployment/auth-service \
  auth-service="${DOCKERHUB_USERNAME}/ims-auth-service:${IMAGE_TAG}" \
  --namespace "$NAMESPACE"
kubectl set image deployment/product-service \
  product-service="${DOCKERHUB_USERNAME}/ims-product-service:${IMAGE_TAG}" \
  --namespace "$NAMESPACE"
kubectl set image deployment/order-service \
  order-service="${DOCKERHUB_USERNAME}/ims-order-service:${IMAGE_TAG}" \
  --namespace "$NAMESPACE"
kubectl set image deployment/inventory-service \
  inventory-service="${DOCKERHUB_USERNAME}/ims-inventory-service:${IMAGE_TAG}" \
  --namespace "$NAMESPACE"
kubectl set image deployment/statistics-service \
  statistics-service="${DOCKERHUB_USERNAME}/ims-statistics-service:${IMAGE_TAG}" \
  --namespace "$NAMESPACE"
kubectl set image deployment/api-gateway \
  api-gateway="${DOCKERHUB_USERNAME}/ims-api-gateway:${IMAGE_TAG}" \
  --namespace "$NAMESPACE"
kubectl set image deployment/frontend \
  frontend="${DOCKERHUB_USERNAME}/ims-frontend:${IMAGE_TAG}" \
  --namespace "$NAMESPACE"

# Do not force all deployments to one replica; the HPA controls scaling.
for deployment in \
  mongo \
  auth-service \
  product-service \
  order-service \
  inventory-service \
  statistics-service \
  api-gateway \
  frontend
do
  kubectl rollout status "deployment/${deployment}" \
    --namespace "$NAMESPACE" \
    --timeout=240s
done

kubectl get pods,services,ingress,pvc,hpa --namespace "$NAMESPACE"
echo "Smart Inventory deployment completed. Image tag: ${IMAGE_TAG}"
