#!/usr/bin/env bash
set -euo pipefail

namespace=$1
deployment=$2

if kubectl -n "$namespace" rollout status "deployment/$deployment" --timeout=5m; then
  exit 0
fi

echo "Rechecking $namespace/$deployment rollout in 5 seconds" >&2
sleep 5
if kubectl -n "$namespace" rollout status "deployment/$deployment" --timeout=30s; then
  exit 0
fi

echo "Deployment $namespace/$deployment rollout did not complete after retry" >&2
kubectl -n "$namespace" get deployment "$deployment" --request-timeout=10s || true
exit 1
