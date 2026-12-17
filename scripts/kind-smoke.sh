#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
for binary in docker kind kubectl helm curl; do
  command -v "$binary" >/dev/null || { echo "Missing tool: $binary" >&2; exit 1; }
done
export KIND_EXPERIMENTAL_PROVIDER=docker
docker info >/dev/null

workdir=$(mktemp -d)
export KUBECONFIG="$workdir/kubeconfig"
cluster="devops-lab-$$-${RANDOM}"
release=devops-lab
namespace=devops-lab
image="devops-lab:$cluster"
bad_image="devops-lab:not-loaded-$cluster"
chart=helm/devops-lab
cluster_started=0
forward_pid=

stop_forward() {
  if [[ -n "$forward_pid" ]]; then
    kill "$forward_pid" 2>/dev/null || true
    wait "$forward_pid" 2>/dev/null || true
    forward_pid=
  fi
}

cleanup() {
  local rc=$?
  stop_forward
  if (( cluster_started )); then
    if (( rc != 0 )); then
      kubectl -n "$namespace" get deployments,replicasets,pods -o wide || true
      kubectl -n "$namespace" get events --sort-by=.lastTimestamp || true
    fi
    if ! kind delete cluster --name "$cluster"; then
      echo "Could not remove the test cluster: $cluster" >&2
      rc=1
    fi
  fi
  docker image rm "$image" >/dev/null 2>&1 || true
  rm -rf -- "$workdir"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

check_service() {
  local port=
  kubectl -n "$namespace" port-forward --address 127.0.0.1 "service/$release-service" :80 >"$workdir/forward.log" 2>&1 &
  forward_pid=$!
  for (( attempt=0; attempt<30; attempt++ )); do
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) -> .*$/\1/p' "$workdir/forward.log")
    [[ -z "$port" ]] || break
    kill -0 "$forward_pid" 2>/dev/null || break
    sleep 1
  done
  if [[ -z "$port" ]]; then
    cat "$workdir/forward.log" >&2
    return 1
  fi
  curl -fsS --max-time 10 "http://127.0.0.1:$port/health" >"$workdir/health.json"
  grep -Eq '"status"[[:space:]]*:[[:space:]]*"healthy"' "$workdir/health.json"
  curl -fsS --max-time 10 "http://127.0.0.1:$port/metrics" >"$workdir/metrics"
  grep -Eq '^app_request_count_total[{]' "$workdir/metrics"
  stop_forward
  echo "Service checks passed: /health and /metrics"
}

# The production target skips the Dockerfile's builder/test stage.
helm lint "$chart"
docker build --target builder .
docker build --target production --tag "$image" .

if kind get clusters | grep -Fx "$cluster" >/dev/null; then
  echo "Cluster name already exists: $cluster" >&2
  exit 1
fi
cluster_started=1
kind create cluster --name "$cluster" --kubeconfig "$KUBECONFIG" --wait 120s
kind load docker-image "$image" --name "$cluster"

kubectl create namespace "$namespace"
kubectl -n "$namespace" create serviceaccount "$release-sa"
kubectl -n "$namespace" create secret generic devops-lab-secret --from-literal=APP_SECRET_KEY=smoke-test-only

helm upgrade --install "$release" "$chart" -n "$namespace" \
  --set ingress.enabled=false --set image.pullPolicy=Never \
  --set config.environment=local --set image.repository=devops-lab \
  --set-string "image.tag=$cluster" --wait --timeout 120s
kubectl -n "$namespace" rollout status "deployment/$release" --timeout=120s
[[ $(kubectl -n "$namespace" get deployment "$release" -o 'jsonpath={.status.readyReplicas}') == 2 ]]
check_service

# A nonexistent local image and Never pull policy create a predictable failure.
# The healthy deployment should retain its two available replicas.
helm upgrade "$release" "$chart" -n "$namespace" --reuse-values \
  --set-string "image.tag=${bad_image#*:}"
failed_pod=
for (( attempt=0; attempt<45; attempt++ )); do
  pod_states=$(kubectl -n "$namespace" get pods -l "app=$release" \
    -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.spec.containers[0].image}{"\t"}{.status.containerStatuses[0].state.waiting.reason}{"\n"}{end}')
  failed_pod=$(awk -v image="$bad_image" '$2 == image && $3 == "ErrImageNeverPull" {print $1}' <<<"$pod_states")
  [[ -z "$failed_pod" ]] || break
  sleep 2
done
if [[ -z "$failed_pod" ]]; then
  echo "Did not observe the expected ErrImageNeverPull failure." >&2
  exit 1
fi
echo "Observed the expected ErrImageNeverPull for $failed_pod"
[[ $(kubectl -n "$namespace" get deployment "$release" -o 'jsonpath={.status.availableReplicas}') == 2 ]]
check_service

helm rollback "$release" 1 -n "$namespace" --wait --timeout 120s
kubectl -n "$namespace" rollout status "deployment/$release" --timeout=120s
[[ $(kubectl -n "$namespace" get deployment "$release" -o 'jsonpath={.spec.template.spec.containers[0].image}') == "$image" ]]
[[ $(kubectl -n "$namespace" get deployment "$release" -o 'jsonpath={.status.readyReplicas}') == 2 ]]
check_service
echo "PASS: rollout, expected failure, and rollback to two healthy replicas."
