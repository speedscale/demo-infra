#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

CLUSTER_NAME=${1:-}
REPLAY_NAME=${2:-}
LOAD_PROFILE=${3:-regression}

if [ -z "$CLUSTER_NAME" ] || [ -z "$REPLAY_NAME" ]; then
  echo "Usage: $0 <cluster-name> <replay-name> [load-profile]"
  exit 1
fi

source "$SCRIPT_DIR/load-profiles.sh"
configure_load_profile "$LOAD_PROFILE" "$REPLAY_NAME"

CONFIG_FILE="$REPO_ROOT/quality/speedctl-replay/${REPLAY_NAME}.yaml"
if [ ! -f "$CONFIG_FILE" ]; then
  echo "Replay config not found: $CONFIG_FILE"
  exit 1
fi

info() { echo -e "\033[36m$*\033[0m"; }
warn() { echo -e "\033[33m$*\033[0m"; }

get_config_value() {
  local file=$1 key=$2
  awk -v k="$key" '$1==k":" {gsub(/["'"'"']/, "", $2); print $2; exit}' "$file"
}

declare -a port_forward_pids
cleanup() {
  for pid in "${port_forward_pids[@]:-}"; do
    kill "$pid" 2>/dev/null || true
  done
}
trap cleanup EXIT

wait_for_local_port() {
  local port=$1 log_file=$2
  for attempt in {1..30}; do
    if timeout 1 bash -c "</dev/tcp/127.0.0.1/$port" 2>/dev/null; then
      return 0
    fi
    if [ "$attempt" -eq 30 ]; then
      echo "Port-forward did not become ready on localhost:$port"
      cat "$log_file" || true
      return 1
    fi
    sleep 1
  done
}

start_service_port_forward() {
  local ns=$1 svc=$2 local=$3 remote=$4 log_file=$5

  kubectl -n "$ns" port-forward "service/$svc" "$local:$remote" >"$log_file" 2>&1 &
  port_forward_pids+=("$!")
  wait_for_local_port "$local" "$log_file"
}

name=$(get_config_value "$CONFIG_FILE" "name")
namespace=${QUALITY_REPLAY_NAMESPACE:-$(get_config_value "$CONFIG_FILE" "namespace")}
snapshot_id=$(get_config_value "$CONFIG_FILE" "snapshotID")
dev_snapshot_id=$(get_config_value "$CONFIG_FILE" "devSnapshotID")
staging_snapshot_id=$(get_config_value "$CONFIG_FILE" "stagingSnapshotID")
dev_proxymock_snapshot_id=$(get_config_value "$CONFIG_FILE" "devProxymockSnapshotID")
staging_proxymock_snapshot_id=$(get_config_value "$CONFIG_FILE" "stagingProxymockSnapshotID")
service=$(get_config_value "$CONFIG_FILE" "service")
service_port=$(get_config_value "$CONFIG_FILE" "servicePort")
local_port=$(get_config_value "$CONFIG_FILE" "localPort")
target=$(get_config_value "$CONFIG_FILE" "proxymockTarget")
readiness_path=$(get_config_value "$CONFIG_FILE" "proxymockReadinessPath")

case "$CLUSTER_NAME" in
  dev-decoy)
    [ -n "$dev_snapshot_id" ] && snapshot_id="$dev_snapshot_id"
    [ -n "$dev_proxymock_snapshot_id" ] && snapshot_id="$dev_proxymock_snapshot_id"
    ;;
  staging-decoy|staging-eks)
    [ -n "$staging_snapshot_id" ] && snapshot_id="$staging_snapshot_id"
    [ -n "$staging_proxymock_snapshot_id" ] && snapshot_id="$staging_proxymock_snapshot_id"
    ;;
esac

if [ "$LOAD_PROFILE" != regression ]; then
  load_snapshot_id=$(get_config_value "$CONFIG_FILE" "loadSnapshotID")
  [ -n "$load_snapshot_id" ] && snapshot_id="$load_snapshot_id"
fi

if [ -z "$name" ] || [ -z "$namespace" ] || [ -z "$snapshot_id" ] || [ -z "$service" ] || [ -z "$service_port" ] || [ -z "$local_port" ] || [ -z "$target" ]; then
  echo "Replay config is missing required proxymock fields: $CONFIG_FILE"
  exit 1
fi

SPEEDCTL_HOME="${SPEEDCTL_HOME:-$HOME/.speedscale}"
SPEEDSCALE_HOME="${SPEEDSCALE_HOME:-$SPEEDCTL_HOME}"
export SPEEDCTL_HOME SPEEDSCALE_HOME
runner_temp="${RUNNER_TEMP:-/tmp}"

snapshot_dir="$runner_temp/proxymock/${name}/snapshot"
result_dir="$runner_temp/proxymock/${name}/results"
report_dir="$REPO_ROOT/quality/proxymock-reports/${CLUSTER_NAME}"
if [ "$LOAD_PROFILE" != regression ]; then
  report_dir="$report_dir/load/$LOAD_PROFILE"
fi
rm -rf "$snapshot_dir" "$result_dir"
mkdir -p "$snapshot_dir" "$result_dir" "$report_dir"
prune_file="$REPO_ROOT/quality/proxymock-prune/${name}.patterns"

info "Connecting to cluster: $CLUSTER_NAME"
"$SCRIPT_DIR/connect-cluster.sh" "$CLUSTER_NAME"

# Fraud gRPC needs no auth preflight; keep its spike traffic off the API tunnel.
if [ "$LOAD_PROFILE:$REPLAY_NAME" = fraud-spike:banking-fraud ]; then
  "$SCRIPT_DIR/check-replay-released.sh" "$namespace" "$service"
  exec python3 "$SCRIPT_DIR/run-fraud-load-in-cluster.py" \
    "$namespace" "$snapshot_id" "$SPEEDCTL_HOME/config.yaml" \
    "$report_dir/${name}.json" "${load_args[@]}"
fi

info "Pulling snapshot: $snapshot_id"
# The pull fetches short-lived S3 credentials from the tenant API first; that
# call has timed out on an otherwise healthy day (banking-ai, 2026-09-07).
pulled=false
for attempt in 1 2 3; do
  rm -rf "$snapshot_dir"
  mkdir -p "$snapshot_dir"
  if timeout --kill-after=30s "${SNAPSHOT_PULL_TIMEOUT_SECONDS:-300}" proxymock cloud pull snapshot "$snapshot_id" \
      --config "$SPEEDCTL_HOME/config.yaml" \
      --out "$snapshot_dir"; then
    pulled=true
    break
  fi
  warn "Snapshot pull attempt $attempt failed"
  [ "$attempt" -lt 3 ] && sleep 15
done
if [ "$pulled" != true ]; then
  echo "Could not pull snapshot $snapshot_id after 3 attempts"
  exit 1
fi

if [ -f "$prune_file" ]; then
  info "Pruning proxymock requests listed in $prune_file"
  prune_count=0
  prune_names_file="$runner_temp/${name}-prune-names.txt"
  prune_patterns_file="$runner_temp/${name}-prune-patterns.txt"
  : >"$prune_names_file"
  : >"$prune_patterns_file"

  while IFS= read -r pattern || [ -n "$pattern" ]; do
    case "$pattern" in
      ""|\#*) continue ;;
    esac

    case "$pattern" in
      *.md|*.json)
        echo "$pattern" >>"$prune_names_file"
        ;;
      *)
        echo "$pattern" >>"$prune_patterns_file"
        ;;
    esac
  done < "$prune_file"

  while IFS= read -r rrpair_file; do
    [ -f "$rrpair_file" ] || continue
    rrpair_name=$(basename "$rrpair_file")

    if grep -Fxq -- "$rrpair_name" "$prune_names_file"; then
      rm "$rrpair_file"
      prune_count=$((prune_count + 1))
      continue
    fi

    if [ -s "$prune_patterns_file" ]; then
      while IFS= read -r pattern || [ -n "$pattern" ]; do
        if [[ "$rrpair_file" =~ $pattern ]] || grep -q -- "$pattern" "$rrpair_file"; then
          rm "$rrpair_file"
          prune_count=$((prune_count + 1))
          break
        fi
      done < "$prune_patterns_file"
    fi
  done < <(find "$snapshot_dir" -type f)

  info "Pruned $prune_count request(s)"
fi

auth_port="${PROXYMOCK_AUTH_PORT:-18081}"
auth_pf_log="$runner_temp/${name}-auth-port-forward.log"
info "Running Postman auth preflight through $namespace/banking-gateway"
"$SCRIPT_DIR/wait-for-proxymock-rollout.sh" "$namespace" "banking-gateway"
start_service_port_forward "$namespace" banking-gateway "$auth_port" 80 "$auth_pf_log"
"$SCRIPT_DIR/apply-postman-auth-preflight.sh" "$snapshot_dir" "http://localhost:$auth_port"

if [ "$LOAD_PROFILE" = regression ] && [[ "$REPLAY_NAME" =~ ^banking-(accounts|transactions)$ ]] &&
    [ -n "${QUALITY_REPLAY_NAMESPACE:-}" ]; then
  if [[ ! "$namespace" =~ ^banking-ci-[0-9]+-[0-9]+$ ]] ||
      ! kubectl get namespace "$namespace" -o json |
        jq -e '.metadata.labels["quality.speedscale.com/owner"] == "demo-infra"' >/dev/null; then
    echo "Replay account fixture requires a CI-owned namespace" >&2
    exit 1
  fi
  python3 "$SCRIPT_DIR/seed-proxymock-accounts.py" "$REPLAY_NAME" "$snapshot_dir" |
    kubectl -n "$namespace" exec -i deployment/banking-postgres -c postgres -- sh -c \
      'PGPASSWORD="$POSTGRES_PASSWORD" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -q -v ON_ERROR_STOP=1'
fi

info "Forwarding $namespace/$service:$service_port to localhost:$local_port"
"$SCRIPT_DIR/wait-for-proxymock-rollout.sh" "$namespace" "$service"
port_forward_log="$runner_temp/${name}-port-forward.log"
start_service_port_forward "$namespace" "$service" "$local_port" "$service_port" "$port_forward_log"
target_forward_pid=${port_forward_pids[${#port_forward_pids[@]}-1]}

if [ -n "$readiness_path" ]; then
  info "Checking authenticated HTTP readiness for $name"
  python3 "$SCRIPT_DIR/wait-for-proxymock-readiness.py" "$snapshot_dir" "$target" "$readiness_path"
fi

# Recorded 4xx baseline: replayed 4xx beyond this rate is environment drift
# (missing users/entities), not app behavior, and must fail the gate.
recorded_total=$({ grep -rlE '^HTTP/1\.[01] [0-9]{3}' "$snapshot_dir" || true; } | wc -l | tr -d ' ')
recorded_4xx=$({ grep -rlE '^HTTP/1\.[01] 4[0-9]{2}' "$snapshot_dir" || true; } | wc -l | tr -d ' ')

info "Replaying proxymock scenario: $name"
# --ignore-body-changes: the gate below only reads requests.failed and the
# status buckets, but body-diff scoring of a large mismatched snapshot (banking-accounts:
# 1021 pairs) runs 7+ silent minutes and has repeatedly OOM-killed the runner VM
# ("The runner has received a shutdown signal"). Status codes are still scored.
report_file="$report_dir/${name}.json"
rm -f "$report_file"
replay_status=0
bash "$SCRIPT_DIR/run-with-port-forward.sh" "$target_forward_pid" "$port_forward_log" proxymock replay \
  --config "$SPEEDCTL_HOME/config.yaml" \
  --in "$snapshot_dir" \
  --out "$result_dir" \
  --test-against "$target" \
  --rewrite-host \
  --ignore-body-changes \
  "${load_args[@]}" \
  --fail-if "requests.failed > 0" || replay_status=$?

if [ -d "$result_dir" ] && [ "$(find "$result_dir" -type f | wc -l | tr -d ' ')" -gt 0 ]; then
  # Credential timeouts can return zero without writing a report.
  reported=false
  for attempt in 1 2 3; do
    rm -f "$report_file"
    if proxymock report \
        --config "$SPEEDCTL_HOME/config.yaml" \
        --in "$result_dir" \
        --out "$report_file" \
        && jq -e '
          .reliability.statusBreakdown
          | type == "array" and length > 0
          and all(.[]; (.bucket | type == "string")
            and (.count | type == "number" and . >= 0 and . == floor))
          and ([.[].count] | add > 0)
        ' "$report_file" >/dev/null 2>&1; then
      reported=true
      break
    fi
    warn "Report generation attempt $attempt failed or produced an invalid report"
    [ "$attempt" -lt 3 ] && sleep 15
  done
  if [ "$reported" != true ]; then
    rm -f "$report_file"
    echo "Could not generate a valid proxymock report for $name after 3 attempts"
    exit 1
  fi

  server_errors=$(jq '[.reliability.statusBreakdown[]? | select(.bucket == "5xx") | .count] | add // 0' "$report_dir/${name}.json")
  if [ "$server_errors" -gt 0 ]; then
    echo "Proxymock report contains $server_errors 5xx response(s)"
    exit 1
  fi

  replay_4xx=$(jq '[.reliability.statusBreakdown[]? | select(.bucket == "4xx") | .count] | add // 0' "$report_dir/${name}.json")
  replay_total=$(jq '[.reliability.statusBreakdown[]? | .count] | add // 0' "$report_dir/${name}.json")
  tolerance_pct="${PROXYMOCK_4XX_TOLERANCE_PCT:-5}"
  if [ "$replay_total" -gt 0 ] && [ "$recorded_total" -gt 0 ]; then
    if ! awk -v r4="$replay_4xx" -v rt="$replay_total" -v s4="$recorded_4xx" -v st="$recorded_total" -v tol="$tolerance_pct" \
        'BEGIN { replay = r4 * 100 / rt; recorded = s4 * 100 / st; exit !(replay <= recorded + tol) }'; then
      echo "Replayed 4xx rate $replay_4xx/$replay_total exceeds recorded baseline $recorded_4xx/$recorded_total by more than ${tolerance_pct}% (data drift or auth failure, not app behavior)"
      exit 1
    fi
  fi
else
  warn "No proxymock results written for $name"
  exit 1
fi

info "Proxymock report: $report_dir/${name}.json"
exit "$replay_status"
