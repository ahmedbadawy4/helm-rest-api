#!/usr/bin/env bash
# Checks the Kyverno policies against a cluster that already runs Kyverno.
#
#   - applies policies/kyverno/*.yaml and waits until they are ready
#   - Pods that break the hardening rules are rejected (server-side dry run)
#   - a Pod that follows the rules is admitted
#   - an image of this project that was published without a signature is rejected
#   - the chart is installed with the image given below and its Pods start
#
# Environment:
#   IMAGE_REPOSITORY   image the chart deploys (default: ghcr.io/ahmedbadawy4/helm-rest-api)
#   IMAGE_TAG          tag of that image (required)
#   IMAGE_PULL_POLICY  imagePullPolicy for the chart (default: IfNotPresent)
#   UNSIGNED_IMAGE     an image of this project without a signature
#                      (default: ghcr.io/ahmedbadawy4/helm-rest-api:v0.1.0, published before signing)
set -euo pipefail

POLICY_DIR="${POLICY_DIR:-policies/kyverno}"
CHART="${CHART:-charts/helm-rest-api}"
IMAGE_REPOSITORY="${IMAGE_REPOSITORY:-ghcr.io/ahmedbadawy4/helm-rest-api}"
IMAGE_TAG="${IMAGE_TAG:?IMAGE_TAG is required}"
IMAGE_PULL_POLICY="${IMAGE_PULL_POLICY:-IfNotPresent}"
UNSIGNED_IMAGE="${UNSIGNED_IMAGE:-ghcr.io/ahmedbadawy4/helm-rest-api:v0.1.0}"

TEST_NAMESPACE="policy-test"
APP_NAMESPACE="dev"
# Not an image of this project, so only the hardening policy looks at it. A
# server-side dry run never pulls it.
NEUTRAL_IMAGE="registry.k8s.io/pause:3.10"

log() { printf '\n== %s\n' "$*"; }

dry_run() { kubectl apply --dry-run=server -f - 2>&1; }

# A Pod that follows every rule of workload-hardening. Variables break one rule:
#   NON_ROOT, PRIVILEGED, ESCALATION, READONLY, DROP, RESOURCES
pod_manifest() {
  local name="$1" image="$2" resources
  resources='
      resources:
        requests:
          cpu: 50m
          memory: 64Mi
        limits:
          memory: 128Mi'
  [ "${RESOURCES:-yes}" = "yes" ] || resources=""
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${name}
  namespace: ${TEST_NAMESPACE}
spec:
  securityContext:
    runAsNonRoot: ${NON_ROOT:-true}
    runAsUser: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: ${image}
      securityContext:
        privileged: ${PRIVILEGED:-false}
        allowPrivilegeEscalation: ${ESCALATION:-false}
        readOnlyRootFilesystem: ${READONLY:-true}
        capabilities:
          drop: ${DROP:-[ALL]}${resources}
EOF
}

# expect_denied LABEL MESSAGE < manifest
# The webhooks are registered a little after the policies turn ready, so an
# admitted request is retried for up to two minutes.
expect_denied() {
  local label="$1" fragment="$2" manifest out i
  manifest="$(cat)"
  for i in $(seq 1 24); do
    if out="$(dry_run <<<"${manifest}")"; then
      sleep 5
      continue
    fi
    if grep -qF -- "${fragment}" <<<"${out}"; then
      echo "rejected as expected: ${label}"
      return 0
    fi
    echo "${out}" >&2
    echo "FAIL: ${label} was rejected, but not with the expected message: ${fragment}" >&2
    return 1
  done
  echo "FAIL: ${label} was admitted" >&2
  return 1
}

log "Apply the policies"
kubectl create namespace "${TEST_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
# Kyverno validates policies through its own webhook, which can refuse
# connections for a few seconds after the Helm release reports ready.
applied=false
for _ in $(seq 1 24); do
  if kubectl apply \
    -f "${POLICY_DIR}/workload-hardening.yaml" \
    -f "${POLICY_DIR}/verify-image-signature.yaml"; then
    applied=true
    break
  fi
  echo "Kyverno webhook not ready, retrying in 5 seconds" >&2
  sleep 5
done
if [ "${applied}" != "true" ]; then
  echo "FAIL: the policies could not be applied" >&2
  exit 1
fi
kubectl wait --timeout=180s --for=jsonpath='{.status.conditionStatus.ready}'=true \
  validatingpolicies.policies.kyverno.io/workload-hardening \
  imagevalidatingpolicies.policies.kyverno.io/verify-image-signature

log "Hardening: Pods that break a rule are rejected"
NON_ROOT=false pod_manifest bad-root "${NEUTRAL_IMAGE}" \
  | expect_denied "runs as root" "must run as non-root"
# The API server refuses privileged together with allowPrivilegeEscalation false
# before any webhook runs, so both are set here.
PRIVILEGED=true ESCALATION=true pod_manifest bad-privileged "${NEUTRAL_IMAGE}" \
  | expect_denied "privileged" "Privileged containers are not allowed"
ESCALATION=true pod_manifest bad-escalation "${NEUTRAL_IMAGE}" \
  | expect_denied "privilege escalation" "allowPrivilegeEscalation to false"
DROP='[]' pod_manifest bad-capabilities "${NEUTRAL_IMAGE}" \
  | expect_denied "capabilities kept" "must drop all Linux capabilities"
READONLY=false pod_manifest bad-rootfs "${NEUTRAL_IMAGE}" \
  | expect_denied "writable root filesystem" "read-only root filesystem"
RESOURCES=no pod_manifest bad-resources "${NEUTRAL_IMAGE}" \
  | expect_denied "no requests or limits" "requests and a memory limit"
pod_manifest bad-latest "registry.k8s.io/pause:latest" \
  | expect_denied "latest tag" "tag other than latest"

log "Hardening: a Pod that follows the rules is admitted"
if ! out="$(pod_manifest compliant "${NEUTRAL_IMAGE}" | dry_run)"; then
  echo "${out}" >&2
  echo "FAIL: the compliant Pod was rejected" >&2
  exit 1
fi
echo "admitted as expected: compliant Pod"

log "Signature: an unsigned image of this project is rejected"
pod_manifest unsigned "${UNSIGNED_IMAGE}" \
  | expect_denied "unsigned image ${UNSIGNED_IMAGE}" "must be signed"

log "Chart: install ${IMAGE_REPOSITORY}:${IMAGE_TAG}"
helm upgrade --install helm-rest-api "${CHART}" \
  --namespace "${APP_NAMESPACE}" --create-namespace \
  -f "${CHART}/values-dev.yml" \
  --set "image.repository=${IMAGE_REPOSITORY}" \
  --set "image.tag=${IMAGE_TAG}" \
  --set "image.pullPolicy=${IMAGE_PULL_POLICY}" \
  --set replicaCount=1 \
  --set autoscaling.enabled=false \
  --set ingress.enabled=false \
  --set monitoring.serviceMonitor.enabled=false \
  --set traefik.middlewares.enabled=false \
  --wait --timeout 3m
kubectl --namespace "${APP_NAMESPACE}" get pods -o wide

if [ "${IMAGE_REPOSITORY}" = "ghcr.io/ahmedbadawy4/helm-rest-api" ]; then
  log "Signature: Kyverno pinned the signed image to its digest"
  images="$(kubectl --namespace "${APP_NAMESPACE}" get pods \
    -o jsonpath='{.items[*].spec.containers[*].image}')"
  echo "${images}"
  grep -q '@sha256:' <<<"${images}" || {
    echo "FAIL: the Pod image was not pinned to a digest" >&2
    exit 1
  }
fi

log "All admission checks passed"
