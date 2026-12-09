#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
operation=${1:-}
cluster=${2:-}
namespace=${QUALITY_REPLAY_NAMESPACE:?Set QUALITY_REPLAY_NAMESPACE}
owner_key=quality.speedscale.com/owner
owner_value=demo-infra
selector="$owner_key=$owner_value"

fixed_namespace=false
if [ "$cluster" = staging-eks ] && [ "$namespace" = banking-ci-staging ]; then
  fixed_namespace=true
elif [[ ! "$namespace" =~ ^banking-ci-[0-9]+-[0-9]+$ ]]; then
  echo "Invalid CI namespace: $namespace" >&2
  exit 1
fi
case "$cluster" in
  dev-decoy|staging-decoy) context="do-nyc1-$cluster" ;;
  staging-eks) context=staging-eks ;;
  *) echo "Invalid quality cluster: $cluster" >&2; exit 1 ;;
esac
case "$operation" in
  create|delete|render) ;;
  *) echo "Usage: $0 {create|delete|render} {dev-decoy|staging-decoy|staging-eks}" >&2; exit 1 ;;
esac

render() {
  cp "$SCRIPT_DIR/../ci/kustomization.yaml" "$workdir/kustomization.yaml"
  printf '\nnamespace: %s\n' "$namespace" >> "$workdir/kustomization.yaml"
  kubectl kustomize "$workdir"
}

if [ "$operation" = render ]; then
  workdir=$(mktemp -d)
  trap 'rm -rf "$workdir"' EXIT
  render
  exit
fi

kubectl_cluster() {
  kubectl --context "$context" "$@"
}

delete_namespace() {
  local name=$1
  shift
  kubectl_cluster delete namespace --ignore-not-found --selector="$selector" \
    --field-selector="metadata.name=$name" "$@"
}

if [ "$fixed_namespace" = true ]; then
  actual_owner=$(kubectl_cluster get namespace "$namespace" -o "go-template={{index .metadata.labels \"$owner_key\"}}")
  if [ "$actual_owner" != "$owner_value" ]; then
    echo "Unexpected owner for $namespace" >&2
    exit 1
  fi

  # The CI role is confined to this dedicated fixture namespace.
  kubectl_cluster -n "$namespace" delete trafficreplay --all --wait --timeout=3m
  kubectl_cluster -n "$namespace" delete deployment,statefulset,job,service,secret,pvc \
    --all --wait --timeout=3m
  kubectl_cluster -n "$namespace" delete configmap \
    --field-selector=metadata.name!=kube-root-ca.crt
  if [ "$operation" = delete ]; then exit; fi
elif [ "$operation" = delete ]; then
  delete_namespace "$namespace" --wait --timeout=5m
  exit
fi

workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
render > "$workdir/resources.yaml"

if [ "$fixed_namespace" = false ]; then
  # Reclaim namespaces left behind when a runner could not reach its cleanup step.
  stale_names=$(kubectl_cluster get namespace -l "$selector" -o json |
    jq -r '.items[] | select(
      (.metadata.name | test("^banking-ci-[0-9]+-[0-9]+$")) and
      (now - (.metadata.creationTimestamp | fromdateiso8601) > 86400)
    ) | .metadata.name')
  while IFS= read -r stale; do
    if [ -n "$stale" ]; then delete_namespace "$stale" --wait=false; fi
  done <<< "$stale_names"

  istio_label=
  if [ "$cluster" != staging-eks ]; then
    istio_label='    istio-injection: enabled'
  fi
  kubectl_cluster create -f - <<EOF_NAMESPACE
apiVersion: v1
kind: Namespace
metadata:
  name: $namespace
  labels:
    $owner_key: $owner_value
$istio_label
EOF_NAMESPACE
fi

kubectl_cluster -n "$namespace" apply -f "$workdir/resources.yaml"
kubectl_cluster -n "$namespace" rollout status deployments --timeout=21m

# Replays can mock Postgres. Run Flyway only while the fixture uses the real database.
migrated_deployments=()
for service in accounts transactions user; do
  kubectl_cluster -n "$namespace" patch "configmap/banking-$service-config" \
    --type=merge -p '{"data":{"SPRING_FLYWAY_ENABLED":"false"}}'
  migrated_deployments+=("deployment/banking-$service")
done
kubectl_cluster -n "$namespace" rollout restart "${migrated_deployments[@]}"
kubectl_cluster -n "$namespace" rollout status "${migrated_deployments[@]}" --timeout=10m

kubectl_cluster -n "$namespace" patch job seed-user-pool --type=merge -p '{"spec":{"suspend":false}}'
kubectl_cluster -n "$namespace" wait --for=condition=complete job/seed-user-pool --timeout=5m
"$SCRIPT_DIR/check-replay-released.sh" "$namespace" banking-gateway "$context"
