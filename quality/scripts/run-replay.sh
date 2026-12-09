#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

CLUSTER_NAME=${1:-}
REPLAY_FILTER=${2:-all}
CLOUD_LOAD_PROFILE=${3:-}
REPLAY_CLUSTER="$CLUSTER_NAME"
if [ "$CLUSTER_NAME" = staging-eks ]; then REPLAY_CLUSTER=dev; fi
replay_override_args=()
if [ -n "$CLOUD_LOAD_PROFILE" ]; then
  case "$CLOUD_LOAD_PROFILE:$REPLAY_FILTER" in
    gateway-ramp:banking-gateway|fraud-spike:banking-fraud|ai-soak:banking-ai) ;;
    *) echo "Unsupported Cloud load profile/service" >&2; exit 1 ;;
  esac
  CLOUD_REPORT_DIR="${CLOUD_REPORT_DIR:-$REPO_ROOT/quality/cloud-load-reports/$CLUSTER_NAME/$CLOUD_LOAD_PROFILE}"
  mkdir -p "$CLOUD_REPORT_DIR"
  rm -f "$CLOUD_REPORT_DIR/report.json" "$CLOUD_REPORT_DIR/report-id.txt"
fi

if [ -z "$CLUSTER_NAME" ]; then
  echo "Usage: $0 <cluster-name> [replay-name|all] [cloud-load-profile]"
  echo ""
  echo "Examples:"
  echo "  $0 dev-decoy              # run all replays"
  echo "  $0 dev-decoy microsvc      # run one replay"
  exit 1
fi

REPLAY_DIR="$REPO_ROOT/quality/speedctl-replay"
DLP_CONFIG_ID="banking-app-keys"
TEST_CONFIG_ID="banking-daily-replay"
TEST_CONFIG_FILE="$REPO_ROOT/quality/test-configs/$TEST_CONFIG_ID.json"
if [ -n "$CLOUD_LOAD_PROFILE" ]; then
  TEST_CONFIG_FILE="$REPO_ROOT/quality/cloud-load/$CLOUD_LOAD_PROFILE.json"
  TEST_CONFIG_ID=$(jq -er .id "$TEST_CONFIG_FILE")
fi
JWT_TRANSFORM_ID="banking-jwt-resign"
JWT_TRANSFORM_FILE="$REPO_ROOT/quality/transforms/${JWT_TRANSFORM_ID}.json"
SYNC_SPEEDSCALE_ARTIFACTS="${SYNC_SPEEDSCALE_ARTIFACTS:-false}"

declare -a speedctl_args
if [ -n "${SPEEDCTL_CONFIG:-}" ]; then
  speedctl_args=(--config "$SPEEDCTL_CONFIG")
fi

speedctl_cmd() {
  speedctl "${speedctl_args[@]}" "$@"
}

# --- logging ---
info()  { echo -e "\033[36m$*\033[0m"; }
warn()  { echo -e "\033[33m$*\033[0m"; }
error() { echo -e "\033[31m$*\033[0m"; }

sync_enabled() {
  case "$SYNC_SPEEDSCALE_ARTIFACTS" in
    true|TRUE|1|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

require_cloud_artifact() {
  local kind=$1 id=$2

  if ! speedctl_cmd get "$kind" "$id" >/dev/null; then
    error "Required Speedscale $kind not found or not readable: $id"
    error "Run with SYNC_SPEEDSCALE_ARTIFACTS=true using a user/admin key to upload replay artifacts."
    return 1
  fi
}

require_test_config() {
  local current
  current=$(mktemp)

  if ! speedctl_cmd get test-config "$TEST_CONFIG_ID" > "$current"; then
    rm -f "$current"
    error "Required Speedscale test-config not found or not readable: $TEST_CONFIG_ID"
    error "Run with SYNC_SPEEDSCALE_ARTIFACTS=true using a user/admin key to upload replay artifacts."
    return 1
  fi

  if ! jq -e --arg id "$DLP_CONFIG_ID" '
    .generator.dlpConfigId == $id
    and .responder.dlpConfigId == $id
  ' "$current" >/dev/null; then
    rm -f "$current"
    error "Speedscale test-config $TEST_CONFIG_ID must use DLP config $DLP_CONFIG_ID for generator and responder."
    error "Run with SYNC_SPEEDSCALE_ARTIFACTS=true using a user/admin key to update replay artifacts."
    return 1
  fi

  if [ -n "$CLOUD_LOAD_PROFILE" ]; then cp "$current" "$CLOUD_REPORT_DIR/base-test-config.json"; fi
  if [ -z "$CLOUD_LOAD_PROFILE" ] && ! jq -e '
    (.generator.lowDataMode // false) == false and (.responder.lowDataMode // false) == false
  ' "$current" >/dev/null; then
    rm -f "$current"
    error "Regression test config must keep generator and responder in full data mode"
    return 1
  fi
  rm -f "$current"
}

# --- connect ---
info "Connecting to cluster: $CLUSTER_NAME"
"$SCRIPT_DIR/connect-cluster.sh" "$CLUSTER_NAME"

info "Setting up speedctl"
SPEEDSCALE_HOME="${SPEEDSCALE_HOME:-${SPEEDCTL_HOME:-$HOME/.speedscale}}"
export SPEEDSCALE_HOME
mkdir -p "$SPEEDSCALE_HOME"
speedctl_cmd check

if sync_enabled; then
  info "Syncing banking DLP rule"
  speedctl_cmd put dlp-config "$REPO_ROOT/quality/dlp/banking-app-keys.json"

  info "Syncing banking JWT resign transform"
  speedctl_cmd put transform "$JWT_TRANSFORM_FILE"

  info "Syncing daily replay test config"
  speedctl_cmd put test-config "$TEST_CONFIG_FILE"
else
  info "Validating banking replay artifacts"
  require_cloud_artifact dlp-config "$DLP_CONFIG_ID"
  require_cloud_artifact transform "$JWT_TRANSFORM_ID"
  require_test_config
fi

# --- collect replay configs ---
declare -a replay_files
if [ "$REPLAY_FILTER" = "all" ]; then
  for f in "$REPLAY_DIR"/*.yaml; do
    [ -f "$f" ] && replay_files+=("$f")
  done
else
  f="$REPLAY_DIR/${REPLAY_FILTER}.yaml"
  if [ ! -f "$f" ]; then
    error "Replay config not found: $f"
    exit 1
  fi
  replay_files=("$f")
fi

if [ ${#replay_files[@]} -eq 0 ]; then
  error "No replay configs found in $REPLAY_DIR"
  exit 1
fi

info "Found ${#replay_files[@]} replay config(s)"

# --- cert trust preflight ---
# A stale or self-inconsistent speedscale-certs copy makes every mock TLS
# handshake fail while status-code assertions stay green. Fail fast instead.
declare -A seen_namespaces
declare -a canary_namespaces

for f in "${replay_files[@]}"; do
  ns=$(awk '$1=="namespace:" {gsub(/["'"'"']/, "", $2); print $2; exit}' "$f")
  ns=${QUALITY_REPLAY_NAMESPACE:-$ns}
  if [ -n "$ns" ] && [ -z "${seen_namespaces[$ns]:-}" ]; then
    seen_namespaces[$ns]=1
    canary_namespaces+=("$ns")
  fi
done
info "Checking Speedscale cert trust in: ${canary_namespaces[*]}"
cert_check_flags=()
if [ "$CLUSTER_NAME" = staging-eks ]; then
  cert_check_flags+=(--namespace-only)
fi
"$SCRIPT_DIR/check-speedscale-certs.sh" "${cert_check_flags[@]}" "${canary_namespaces[@]}"

# --- launch and monitor replays ---
declare -A report_ids
declare -A replay_statuses

get_config_value() {
  local file=$1 key=$2
  awk -v k="$key" '$1==k":" {gsub(/["'"'"']/, "", $2); print $2; exit}' "$file"
}

replay_service_target() {
  local file=$1 service port namespace name
  service=$(get_config_value "$file" service)
  port=$(get_config_value "$file" servicePort)
  namespace=${QUALITY_REPLAY_NAMESPACE:-$(get_config_value "$file" namespace)}
  name=$(get_config_value "$file" name)
  if [ -z "$service" ] || [ -z "$namespace" ] || [ -z "$name" ] || [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$port" -gt 65535 ]; then
    error "Invalid or missing replay Service target in $file" >&2
    return 1
  fi
  if ! kubectl --request-timeout=10s -n "$namespace" get service "$service" -o json |
      jq -e --argjson port "$port" 'any(.spec.ports[]?; .port == $port)' >/dev/null; then
    error "Replay target $namespace/$service does not expose Service port $port" >&2
    return 1
  fi
  printf '%s=%s:%s' "$name" "$service" "$port"
}

replay_service_routes() {
  local file=$1 snapshot_id=$2 target=$3 excluded=${4:-} snapshot keys key name
  name=$(get_config_value "$file" name)
  snapshot=$(speedctl_cmd get snapshot "$snapshot_id") || return 1
  keys=$(jq -er --arg name "$name" --arg excluded "$excluded" '
    [.inTraffic | keys[] | select(startswith($name + ":") and . != $excluded)]
    | if length == 0 then error("no replay inbound service keys") else .[] end
  ' <<< "$snapshot") || return 1
  while IFS= read -r key; do
    printf '%s=http://%s\n' "$key" "${target#*=}"
  done <<< "$keys"
}

ensure_snapshot_jwt_resign() {
  local snapshot_id=$1
  local current snapshot_file updated

  current=$(mktemp)
  updated=$(mktemp)
  snapshot_file="$SPEEDSCALE_HOME/data/snapshots/${snapshot_id}.json"

  speedctl_cmd get snapshot "$snapshot_id" > "$current"

  if python3 "$SCRIPT_DIR/validate-replay-snapshot.py" "$current" "$JWT_TRANSFORM_FILE"; then
    rm -f "$current" "$updated"
    return 0
  fi

  if ! sync_enabled; then
    rm -f "$current" "$updated"
    error "Snapshot $snapshot_id needs the $JWT_TRANSFORM_ID transform and its generator secret declaration."
    error "Run with SYNC_SPEEDSCALE_ARTIFACTS=true using a user/admin key to attach replay transforms."
    return 1
  fi

  speedctl_cmd pull snapshot "$snapshot_id"

  if [ ! -f "$snapshot_file" ]; then
    rm -f "$current" "$updated"
    error "Pulled snapshot metadata not found: $snapshot_file"
    return 1
  fi

  jq --slurpfile transform "$JWT_TRANSFORM_FILE" '
    .tokenConfigId = $transform[0].id
    | .tokenizerConfig = $transform[0]
  ' "$snapshot_file" > "$updated"

  mv "$updated" "$snapshot_file"
  speedctl_cmd push snapshot "$snapshot_id" --force
  ready=false
  for _ in {1..60}; do
    status=$(speedctl_cmd get snapshot "$snapshot_id" | jq -r .status)
    case "$status" in Complete) ready=true; break ;; Error) break ;; esac
    sleep 5
  done
  if [ "$ready" != true ]; then
    rm -f "$current" "$updated"
    error "Snapshot processing did not complete after transform repair: $snapshot_id"
    return 1
  fi
  rm -f "$current" "$updated"
}

retryable_admission_failure() {
  jq -e '.report |
    (.status == "Canceled" or .status == "Cancelled") and
    ((.tags.operator // "") == "") and
    all(.lifecycleEvents[]?; .component != "operator") and
    all(.aggregates[]?; .name != "totalTransactionCount" or (.gaugeVal.val // 0) == 0) and
    any(.replayEvents[]?;
      .reason == "FailedToInitTrafficReplay" and
      (.description | contains("failed to create traffic replay CR") and
        contains("failed calling webhook") and contains("No agent available")))' "$1" >/dev/null
}

wait_for_replay() {
  local name=$1 rid=$2
  local timeout_minutes=${REPLAY_TIMEOUT_MINUTES:-30}
  local timeout_seconds=$((timeout_minutes * 60))
  local check_interval=${REPLAY_CHECK_INTERVAL:-60}
  local error_grace_minutes=${REPLAY_ERROR_GRACE_MINUTES:-15}
  local error_grace_seconds=$((error_grace_minutes * 60))
  local start_time elapsed report report_status norm

  start_time=$(date +%s)
  while true; do
    elapsed=$(( $(date +%s) - start_time ))

    if [ $elapsed -gt $timeout_seconds ]; then
      error "  $name: timeout reached (${timeout_minutes}m)"
      return 1
    fi

    report=$(speedctl_cmd get report "$rid" 2>/dev/null || echo "")

    if [ -n "$report" ]; then
      report_status=$(echo "$report" | jq -r '.report.status // "unknown"' 2>/dev/null || echo "unknown")
      norm=$(echo "$report_status" | tr '[:lower:]' '[:upper:]' | tr ' ' '_')
      info "  $name: $report_status (${elapsed}s elapsed)"
      mkdir -p "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME"
      printf '%s\n' "$report" > "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$rid.json"
      if retryable_admission_failure "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$rid.json"; then
        warn "  $name: Kubernetes admission unavailable before replay creation"
        return 75
      fi
      if [ -n "${REPLAY_RELEASE_FILE:-}" ] && [ ! -f "$REPLAY_RELEASE_FILE" ]; then
        report_finished=false
        if jq -e 'any(.report.lifecycleEvents[]?;
          .component == "operator" and .beat == "finished" and .state == "RLS_COMPLETED")' <<< "$report" >/dev/null; then
          report_finished=true
        fi
        case "$norm" in
          ANALYZING|PASSED|MISSED_GOALS|ERROR|CANCELED|CANCELLED) report_finished=true ;;
        esac
        if [ "$report_finished" = true ] && "$SCRIPT_DIR/check-replay-released.sh" "$namespace" "$workload"; then
          info "  $name: workload restored and replay pods gone; analysis may overlap the next test"
          touch "$REPLAY_RELEASE_FILE"
        fi
      fi
      if [ -n "$CLOUD_LOAD_PROFILE" ] && jq -e '.report.status | type == "string"' <<< "$report" >/dev/null 2>&1; then
        printf '%s\n' "$report" > "$CLOUD_REPORT_DIR/report.json"
        kubectl -n "$namespace" get trafficreplays -o json 2>/dev/null \
          | jq --arg rid "$rid" '[.items[] | select(.status.reportID == $rid) | {name: .metadata.name, status: .status}]' \
          > "$CLOUD_REPORT_DIR/kubernetes-status.json" || true
      fi

      case "$norm" in
        PASSED) return 0 ;;
        MISSED_GOALS)
          error "  $name: replay goals missed"
          jq -r '.report.goals[]? | select(.status == "FAIL") |
            "    \(.command): expected \(.expected), observed \(.actual)"' <<< "$report"
          jq -r '.report.replayEvents[]? | select(.severity == "RES_ERROR" or .severity == "RES_FATAL") |
            "    " + .reason + ": " + .description' <<< "$report"
          return 1
          ;;
        CANCELED|*CANCEL*)
          error "  $name: terminal status $report_status"
          return 1
          ;;
        *ERROR*)
          if [ $elapsed -lt $error_grace_seconds ]; then
            warn "  $name: status $report_status before ${error_grace_minutes}m grace; continuing"
          else
            error "  $name: terminal status $report_status"
            return 1
          fi
          ;;
      esac
    else
      info "  $name: waiting for report... (${elapsed}s elapsed)"
    fi

    sleep "$check_interval"
  done
}

check_mock_utilization() {
  local name=$1 rid=$2 snapshot_id=$3
  local out_count entries total elapsed=0
  local poll_interval=20 poll_timeout=300

  out_count=$(speedctl_cmd get snapshot "$snapshot_id" 2>/dev/null | jq '.outTraffic | length' 2>/dev/null || echo 0)
  if [ "${out_count:-0}" -eq 0 ]; then
    info "  $name: snapshot has no outbound traffic; skipping mock utilization check"
    return 0
  fi

  # matchCount/noMatchCount/passthroughCount are added by the analyzer shortly
  # after the report completes; poll until they appear.
  while [ $elapsed -lt $poll_timeout ]; do
    entries=$(speedctl_cmd get report "$rid" 2>/dev/null | jq '[.report.aggregates[]? | select(.name=="matchCount" or .name=="noMatchCount" or .name=="passthroughCount")]' 2>/dev/null || echo "[]")
    if [ "$(echo "$entries" | jq 'length')" -gt 0 ]; then
      total=$(echo "$entries" | jq '[.[].gaugeVal.val // 0] | add')
      if [ "${total:-0}" -eq 0 ]; then
        error "  $name: responder received ZERO requests (match+noMatch+passthrough = 0)."
        error "  The snapshot has $out_count mocked outbound service(s), so the SUT never reached the responder."
        error "  Likely causes: the recorded inbound port no longer matches the service (FailedInServicePortMapping, generator sends nothing),"
        error "  the replayed writes 4xx against a drifted DB so the SUT never calls its mocked dependencies, TLS trust mismatch in the"
        error "  app namespace speedscale-certs copy, or the operator failed to patch the SUT. Check the report's replay-settings warnings first."
        return 1
      fi
      info "  $name: responder handled $total request(s)"
      return 0
    fi
    sleep "$poll_interval"
    elapsed=$((elapsed + poll_interval))
  done

  error "  $name: mock utilization aggregates never appeared on report $rid after ${poll_timeout}s"
  return 1
}

for f in "${replay_files[@]}"; do
  name=$(get_config_value "$f" "name")
  workload=$(get_config_value "$f" "workload")
  namespace=${QUALITY_REPLAY_NAMESPACE:-$(get_config_value "$f" "namespace")}
  snapshot_id=$(get_config_value "$f" "snapshotID")
  dev_snapshot_id=$(get_config_value "$f" "devSnapshotID")
  staging_snapshot_id=$(get_config_value "$f" "stagingSnapshotID")
  test_config_id=$(get_config_value "$f" "testConfigID")
  regression_snapshot_id=$(get_config_value "$f" "cloudRegressionSnapshotID")
  regression_transform=$(get_config_value "$f" "cloudRegressionTransform")
  regression_mock_except=$(get_config_value "$f" "cloudRegressionMockExcept")
  regression_exclude_in=$(get_config_value "$f" "cloudRegressionExcludeInbound")
  regression_verify_jwt=$(get_config_value "$f" "cloudRegressionVerifyJWT")
  regression_verify_generated=$(get_config_value "$f" "cloudRegressionVerifyGenerated")
  if [ -n "$CLOUD_LOAD_PROFILE" ]; then test_config_id="$TEST_CONFIG_ID"; fi
  run_id="${GITHUB_RUN_ID:-local}"
  run_attempt="${GITHUB_RUN_ATTEMPT:-1}"
  cluster_tag="${CLUSTER_NAME%-decoy}"
  if [ "$CLUSTER_NAME" = staging-eks ]; then cluster_tag=staging; fi
  workload_tag="${name#banking-}"
  build_tag="${CLOUD_LOAD_PROFILE:+ql:}${CLOUD_LOAD_PROFILE:-qd}:${cluster_tag}:${workload_tag}:${run_id}.${run_attempt}"

  case "$CLUSTER_NAME" in
    dev-decoy)
      [ -n "$dev_snapshot_id" ] && snapshot_id="$dev_snapshot_id"
      ;;
    staging-decoy|staging-eks)
      [ -n "$staging_snapshot_id" ] && snapshot_id="$staging_snapshot_id"
      ;;
  esac
  if [ -n "$CLOUD_LOAD_PROFILE" ]; then
    load_snapshot_id=$(get_config_value "$f" "loadSnapshotID")
    [ -n "$load_snapshot_id" ] && snapshot_id="$load_snapshot_id"
  fi

  JWT_TRANSFORM_ID="banking-jwt-resign"
  if [ -z "$CLOUD_LOAD_PROFILE" ]; then
    [ -n "$regression_snapshot_id" ] && snapshot_id="$regression_snapshot_id"
    TEST_CONFIG_ID="$test_config_id"
    TEST_CONFIG_FILE="$REPO_ROOT/quality/test-configs/$test_config_id.json"
    if sync_enabled; then speedctl_cmd put test-config "$TEST_CONFIG_FILE"; else require_test_config; fi
  fi
  JWT_TRANSFORM_FILE="$REPO_ROOT/quality/transforms/$JWT_TRANSFORM_ID.json"
  if [ -z "$CLOUD_LOAD_PROFILE" ] && [ -n "$regression_transform" ]; then
    JWT_TRANSFORM_FILE="$REPO_ROOT/quality/transforms/$regression_transform.json"
  fi
  regression_args=()
  if [ -z "$CLOUD_LOAD_PROFILE" ]; then
    [ -n "$regression_mock_except" ] && regression_args+=(--mock-except "$regression_mock_except")
    [ -n "$regression_exclude_in" ] && regression_args+=(--exclude-in "$regression_exclude_in")
  fi

  if [ ${#build_tag} -gt 50 ]; then
    error "Build tag is too long (${#build_tag} chars): $build_tag"
    exit 1
  fi

  service_target=$(replay_service_target "$f")
  info "Ensuring JWT resign transform on snapshot $snapshot_id"
  ensure_snapshot_jwt_resign "$snapshot_id"
  route_lines=$(replay_service_routes "$f" "$snapshot_id" "$service_target" "${regression_exclude_in:-}")
  route_args=()
  while IFS= read -r route; do route_args+=(--route "$route"); done <<< "$route_lines"

  replay_passed=false
  for admission_attempt in 1 2 3; do
    info "Launching replay: $name (workload=$workload, ns=$namespace, target=$service_target, snapshot=$snapshot_id, tag=$build_tag)"

    report_id=""
    for attempt in 1 2 3; do
      # MOCK_EXCEPT (optional): keep selected out-services OUT of the mock set so
      # they hit the real (restored) dependency -- Path B uses 'host:banking-postgres'
      # so the SUT reads the fixture DB while HTTP deps stay mocked.
      output=$(speedctl_cmd infra replay \
        --cluster "$REPLAY_CLUSTER" \
        --namespace "$namespace" \
        --service "$workload" \
        "${route_args[@]}" \
        --snapshot-id "$snapshot_id" \
        --test-config-id "$test_config_id" \
        --build-tag "$build_tag" \
        "${replay_override_args[@]}" \
        "${regression_args[@]}" \
        ${MOCK_EXCEPT:+--mock-except $MOCK_EXCEPT} \
        --id-only 2>&1) || true

      report_id=$(echo "$output" | grep -Eo '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1 || true)

      # A failed launch prints an error message that can itself contain UUIDs
      # (typically the snapshot ID), and polling a UUID that is not a real report
      # burns the full wait timeout (3 such hangs blew the 90m job budget on
      # 2026-08-28). Reject output that carries speedctl's error marker or whose
      # first UUID is just the snapshot ID echoed back.
      if echo "$output" | grep -q "✘"; then
        warn "  attempt $attempt: speedctl infra replay failed"
        warn "  Output: $output"
        report_id=""
      elif [ "$report_id" = "$snapshot_id" ]; then
        warn "  attempt $attempt: launch failed (extracted ID matches snapshot ID)"
        warn "  Output: $output"
        report_id=""
      fi

      if [ -n "$report_id" ]; then
        break
      fi
      warn "  attempt $attempt: no report ID returned"
      [ "$attempt" -lt 3 ] && sleep 5
    done

    if [ -z "$report_id" ]; then
      error "Failed to start replay for $name"
      error "Output: $output"
      exit 1
    fi

    info "  Report ID: $report_id"
    if [ -n "$CLOUD_LOAD_PROFILE" ]; then
      printf '%s\n' "$report_id" > "$CLOUD_REPORT_DIR/report-id.txt"
    fi
    report_ids["$name"]="$report_id"
    replay_statuses["$name"]="running"

    if wait_for_replay "$name" "$report_id"; then
      replay_passed=true
      break
    fi
    if [ "$admission_attempt" -eq 3 ] || ! retryable_admission_failure "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$report_id.json"; then
      break
    fi
    warn "  $name: retrying admission after 15s (attempt $((admission_attempt + 1))/3); report $report_id retained"
    sleep 15
  done

  if [ "$replay_passed" = true ]; then
    if [ -z "$CLOUD_LOAD_PROFILE" ] && ! speedctl_cmd get report errortable "$report_id" > "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$report_id-errors.json"; then
      error "  $name: status comparison evidence could not be read"
      printf 'null\n' > "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$report_id-errors.json"
    fi
    cloud_validation_args=()
    if [ -n "$CLOUD_LOAD_PROFILE" ] && jq -e '.generator.stages | length > 0' "$TEST_CONFIG_FILE" >/dev/null; then
      if ! speedctl_cmd get report latencytable "$report_id" > "$CLOUD_REPORT_DIR/latency-table.json"; then
        echo '{}' > "$CLOUD_REPORT_DIR/latency-table.json"
      fi
      cloud_validation_args=("$CLOUD_REPORT_DIR/latency-table.json")
    fi
    if [ -n "$CLOUD_LOAD_PROFILE" ] && ! python3 "$SCRIPT_DIR/validate-cloud-load-report.py" "$CLOUD_REPORT_DIR/report.json" "$TEST_CONFIG_FILE" "${cloud_validation_args[@]}"; then
      replay_statuses["$name"]="failed"
    elif [ -z "$CLOUD_LOAD_PROFILE" ] && ! python3 "$SCRIPT_DIR/validate-regression-report.py" "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$report_id.json" "$TEST_CONFIG_FILE" "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$report_id-errors.json"; then
      replay_statuses["$name"]="failed"
    elif [ -z "$CLOUD_LOAD_PROFILE" ] && [ "$regression_verify_jwt" = true ] && ! (
      speedctl_cmd pull report "$report_id" > "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$report_id-download.log" 2>&1 &&
      python3 "$SCRIPT_DIR/validate-replay-jwt.py" "$SPEEDSCALE_HOME/data/reports/$report_id/raw_rr.jsonl"
    ); then
      replay_statuses["$name"]="failed"
    elif [ -z "$CLOUD_LOAD_PROFILE" ] && [ -n "$regression_verify_generated" ] && ! (
      speedctl_cmd pull report "$report_id" > "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/$report_id-download.log" 2>&1 &&
      python3 "$SCRIPT_DIR/validate-generated-responses.py" "$SPEEDSCALE_HOME/data/reports/$report_id/raw_rr.jsonl" "$regression_verify_generated"
    ); then
      replay_statuses["$name"]="failed"
    elif check_mock_utilization "$name" "$report_id" "$snapshot_id"; then
      replay_statuses["$name"]="completed"
    else
      replay_statuses["$name"]="failed"
    fi
  else
    replay_statuses["$name"]="failed"
  fi
  if [ -z "$CLOUD_LOAD_PROFILE" ] || { [ -n "${REPLAY_RELEASE_FILE:-}" ] && [ ! -f "$REPLAY_RELEASE_FILE" ]; }; then
    release_start=$(date +%s)
    release_confirmed=true
    while ! "$SCRIPT_DIR/check-replay-released.sh" "$namespace" "$workload"; do
      if [ $(( $(date +%s) - release_start )) -ge "${REPLAY_RELEASE_TIMEOUT_SECONDS:-300}" ]; then
        error "  $name: workload restoration not confirmed; remaining traffic must stop"
        "$SCRIPT_DIR/describe-replay-release.sh" "$namespace" |
          tee "$REPO_ROOT/quality/replay-reports/$CLUSTER_NAME/restoration-blockers.json" || true
        replay_statuses["$name"]="failed"
        release_confirmed=false
        break
      fi
      sleep "${REPLAY_CHECK_INTERVAL:-10}"
    done
    if [ "$release_confirmed" != true ]; then break; fi
    if [ -n "${REPLAY_RELEASE_FILE:-}" ]; then touch "$REPLAY_RELEASE_FILE"; fi
  fi
done

# --- summary ---
failed=0
info "========================================"
info "Results:"
for name in "${!replay_statuses[@]}"; do
  status="${replay_statuses[$name]}"
  rid="${report_ids[$name]}"
  if [ "$status" = "failed" ]; then
    error "  FAIL: $name (report: $rid)"
    failed=$((failed + 1))
  else
    info "  PASS: $name (report: $rid)"
  fi
done
info "========================================"

if [ $failed -gt 0 ]; then
  error "$failed replay(s) failed"
  exit 1
fi

info "All replays passed"
