#!/usr/bin/env bash
# Runs scripts/smoke-cloud-run.sh against stub gcloud, curl, uv and sleep on PATH.
set -uo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/smoke-cloud-run.sh"
passed=0 failed=0

# A fresh stub directory per test. Fixtures:
#   service-<name>.json, job-<name>.json  what `describe` prints
#   describe-fails-<name>                 that many describes of <name> fail first
#   execute-<name>.rc                     exit code of `jobs execute <name>` (default 0)
#   status-<name>                         its run's Completed status, one line per describe; the last repeats (default True)
#   http/<path>                           "<code> <body>" lines, one per call; the last repeats
setup() {
  stub="$(mktemp -d)"
  mkdir -p "$stub/bin" "$stub/http"
  cat >"$stub/bin/gcloud" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$STUB/gcloud.log"
name="$4"
case "$1 $2 $3" in
  "run jobs executions")
    execution="$5" job="${5%-run}"
    count="$STUB/.count-$execution"
    n=$(( $(cat "$count" 2>/dev/null || echo 0) + 1 ))
    echo "$n" >"$count"
    status=True
    if [[ -f "$STUB/status-$job" ]]; then
      status="$(sed -n "${n}p" "$STUB/status-$job")"
      [[ -n "$status" ]] || status="$(tail -n 1 "$STUB/status-$job")"
    fi
    jq -n --arg s "$status" '{status: {conditions: [{type: "Completed", status: $s, message: "task exited 1"}]}}' ;;
  "run services describe" | "run jobs describe")
    kind="${2%s}"
    if [[ -f "$STUB/describe-fails-$name" ]]; then
      left="$(cat "$STUB/describe-fails-$name")"
      if ((left > 0)); then
        echo $((left - 1)) >"$STUB/describe-fails-$name"
        echo "transient error" >&2
        exit 1
      fi
    fi
    cat "$STUB/$kind-$name.json" ;;
  "run jobs execute")
    rc="$(cat "$STUB/execute-$name.rc" 2>/dev/null || echo 0)"
    ((rc == 0)) && echo "$name-run"
    exit "$rc" ;;
  *) echo "unexpected gcloud $*" >&2; exit 99 ;;
esac
SH
  cat >"$stub/bin/curl" <<'SH'
#!/usr/bin/env bash
out=/dev/null url=""
while (($#)); do
  case "$1" in
    -o) out="$2"; shift ;;
    -w | --max-time) shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
echo "$url" >>"$STUB/curl.log"
path="${url#https://*/}"
file="$STUB/http/$path"
[[ -f "$file" ]] || { printf 000; exit 7; }
count="$STUB/http/.count-$path"
n=$(( $(cat "$count" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$count"
line="$(sed -n "${n}p" "$file")"
[[ -n "$line" ]] || line="$(tail -n 1 "$file")"
printf '%s' "${line#* }" >"$out"
printf '%s' "${line%% *}"
SH
  cat >"$stub/bin/uv" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$STUB/uv.log"
[[ "$*" != *" python - "* ]] || cat >/dev/null
SH
  printf '#!/bin/sh\n' >"$stub/bin/sleep"
  chmod +x "$stub/bin/"*
}

service() { # name image [url] [created] [ready]
  jq -n --arg image "$2" --arg url "${3-https://$1-abc.a.run.app}" \
    --arg created "${4:-$1-00002}" --arg ready "${5:-${4:-$1-00002}}" \
    '{spec: {template: {spec: {containers: [{image: $image}]}}},
      status: {url: $url, latestCreatedRevisionName: $created, latestReadyRevisionName: $ready}}' \
    >"$stub/service-$1.json"
}

job() { # name image
  jq -n --arg image "$2" '{spec: {template: {spec: {template: {spec: {containers: [{image: $image}]}}}}}}' \
    >"$stub/job-$1.json"
}

http() { # path line...
  local path="$1"
  shift
  printf '%s\n' "$@" >"$stub/http/$path"
}

# Set empty to leave a path unset.
run() {
  STUB="$stub" PATH="$stub/bin:$PATH" SMOKE_HEALTH_PATH="${SMOKE_HEALTH_PATH-/healthz}" \
    SMOKE_READY_PATH="${SMOKE_READY_PATH-/readyz}" bash "$script" "$@" >"$stub/out" 2>&1
}

check() {
  local name="$1"
  shift
  if "$@"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name"
    sed 's/^/  | /' "$stub/out" 2>/dev/null
  fi
  rm -rf "$stub"
}

image=europe-west1-docker.pkg.dev/p/ghcr/jay-withers/health/health

healthy() {
  service web "$image:v1.2.0"
  http healthz '200 {"version":"v1.2.0"}'
  http readyz '200 {"status":"ok"}'
}

test_usage_needs_a_target() {
  setup
  run v1.2.0 proj europe-west1 "$image"
  [[ $? == 2 ]] && grep -q usage "$stub/out"
}
check "usage needs a target" test_usage_needs_a_target

test_usage_needs_the_health_and_ready_paths() {
  setup
  healthy
  SMOKE_HEALTH_PATH='' run v1.2.0 proj europe-west1 "$image" service:web
  [[ $? == 2 ]] && grep -q "SMOKE_HEALTH_PATH and SMOKE_READY_PATH" "$stub/out" || return 1
  SMOKE_READY_PATH='' run v1.2.0 proj europe-west1 "$image" service:web
  [[ $? == 2 ]] && [[ ! -e "$stub/gcloud.log" ]]
}
check "usage needs the health and ready paths" test_usage_needs_the_health_and_ready_paths

test_passes_when_service_reports_the_tag_and_is_ready() {
  setup
  healthy
  run v1.2.0 proj europe-west1 "$image" service:web || return 1
  grep -q "run services describe web --region europe-west1 --project proj --format=json" "$stub/gcloud.log" &&
    grep -q "web: v1.2.0 live and ready on https://web-abc.a.run.app" "$stub/out"
}
check "passes when the service reports the tag and is ready" test_passes_when_service_reports_the_tag_and_is_ready

test_fails_when_service_runs_another_image() {
  setup
  healthy
  service web "$image:v1.1.0"
  ! run v1.2.0 proj europe-west1 "$image" service:web &&
    grep -q "web is configured with $image:v1.1.0, not $image:v1.2.0" "$stub/out"
}
check "fails when the service runs another image" test_fails_when_service_runs_another_image

test_fails_when_service_has_no_url() {
  setup
  healthy
  service web "$image:v1.2.0" ""
  ! run v1.2.0 proj europe-west1 "$image" service:web && grep -q "web has no URL" "$stub/out"
}
check "fails when the service has no URL" test_fails_when_service_has_no_url

test_waits_through_a_cold_start_for_the_tag() {
  setup
  healthy
  http healthz '503 starting' '200 {"version":"v1.1.0"}' '200 {"version":"v1.2.0"}'
  run v1.2.0 proj europe-west1 "$image" service:web || return 1
  [[ "$(grep -c /healthz "$stub/curl.log")" == 3 ]] && grep -q "waiting (HTTP 200, version v1.1.0)" "$stub/out"
}
check "waits through a cold start for the tag" test_waits_through_a_cold_start_for_the_tag

test_fails_when_healthz_never_reports_the_tag() {
  setup
  healthy
  http healthz '200 {"version":"v1.1.0"}'
  ! SMOKE_TIMEOUT=0 run v1.2.0 proj europe-west1 "$image" service:web &&
    grep -q "web: /healthz never reported v1.2.0 within 0s" "$stub/out"
}
check "fails when /healthz never reports the tag" test_fails_when_healthz_never_reports_the_tag

test_fails_when_readyz_is_not_ok() {
  setup
  healthy
  http readyz '503 {"status":"db down"}'
  ! run v1.2.0 proj europe-west1 "$image" service:web && grep -q "web: /readyz answered HTTP 503" "$stub/out"
}
check "fails when /readyz is not ok" test_fails_when_readyz_is_not_ok

test_without_a_version_passes_once_the_latest_revision_is_ready() {
  setup
  healthy
  http healthz '200 {"status":"ok"}'
  run v1.2.0 proj europe-west1 "$image" service:web
}
check "without a version, passes once the latest revision is ready" test_without_a_version_passes_once_the_latest_revision_is_ready

test_without_a_version_waits_while_the_latest_revision_is_not_ready() {
  setup
  healthy
  service web "$image:v1.2.0" https://web-abc.a.run.app web-00002 web-00001
  http healthz '200 {"status":"ok"}'
  ! SMOKE_TIMEOUT=0 run v1.2.0 proj europe-west1 "$image" service:web && grep -q "never reported v1.2.0" "$stub/out"
}
check "without a version, waits while the latest revision is not ready" test_without_a_version_waits_while_the_latest_revision_is_not_ready

test_retries_a_failed_describe() {
  setup
  healthy
  echo 2 >"$stub/describe-fails-web"
  run v1.2.0 proj europe-west1 "$image" service:web &&
    grep -q "try 2 of 4" "$stub/out"
}
check "retries a failed describe" test_retries_a_failed_describe

test_fails_naming_a_service_it_could_not_describe() {
  setup
  healthy
  echo 4 >"$stub/describe-fails-web"
  ! run v1.2.0 proj europe-west1 "$image" service:web && grep -q "smoke: FAIL: could not describe web" "$stub/out"
}
check "fails naming a service it could not describe" test_fails_naming_a_service_it_could_not_describe

test_fails_naming_a_job_it_could_not_describe() {
  setup
  job sync "$image:v1.2.0"
  echo 4 >"$stub/describe-fails-sync"
  ! run v1.2.0 proj europe-west1 "$image" job:sync && grep -q "smoke: FAIL: could not describe job sync" "$stub/out"
}
check "fails naming a job it could not describe" test_fails_naming_a_job_it_could_not_describe

test_runs_a_selfcheck_of_each_job() {
  setup
  healthy
  job sync "$image:v1.2.0"
  job backup "$image:v1.2.0"
  run v1.2.0 proj europe-west1 "$image" service:web job:sync job:backup || return 1
  local execute="--region europe-west1 --project proj --args=selfcheck --tasks=1 --task-timeout=600s --async"
  grep -q "run jobs describe sync --region europe-west1 --project proj --format=json" "$stub/gcloud.log" &&
    grep -q "run jobs execute sync $execute" "$stub/gcloud.log" &&
    grep -q "run jobs execute backup $execute" "$stub/gcloud.log" &&
    grep -q "run jobs executions describe sync-run --region europe-west1 --project proj --format=json" "$stub/gcloud.log" &&
    grep -q "job sync: selfcheck run succeeded" "$stub/out" &&
    grep -q "job backup: selfcheck run succeeded" "$stub/out"
}
check "runs a selfcheck of each job" test_runs_a_selfcheck_of_each_job

test_starts_every_selfcheck_before_waiting_for_any() {
  setup
  job sync "$image:v1.2.0"
  job backup "$image:v1.2.0"
  printf 'Unknown\nTrue\n' >"$stub/status-sync"
  SMOKE_JOB_TIMEOUT=120 run v1.2.0 proj europe-west1 "$image" job:sync job:backup || return 1
  grep -v "jobs describe" "$stub/gcloud.log" | sed -n 2p | grep -q "execute backup" &&
    grep -q -- "--task-timeout=120s" "$stub/gcloud.log" &&
    grep -q "job sync: selfcheck run sync-run still running" "$stub/out"
}
check "starts every selfcheck before waiting for any" test_starts_every_selfcheck_before_waiting_for_any

test_fails_when_a_job_runs_another_image() {
  setup
  job sync "$image:v1.1.0"
  ! run v1.2.0 proj europe-west1 "$image" job:sync &&
    grep -q "job sync is configured with $image:v1.1.0, not $image:v1.2.0" "$stub/out" &&
    ! grep -q "jobs execute" "$stub/gcloud.log"
}
check "fails when a job runs another image" test_fails_when_a_job_runs_another_image

test_fails_when_a_selfcheck_fails() {
  setup
  job sync "$image:v1.2.0"
  job backup "$image:v1.2.0"
  echo False >"$stub/status-backup"
  ! run v1.2.0 proj europe-west1 "$image" job:sync job:backup &&
    grep -q "job sync: selfcheck run succeeded" "$stub/out" &&
    grep -q "smoke: FAIL: job backup: selfcheck run backup-run failed: task exited 1" "$stub/out"
}
check "fails when a selfcheck fails" test_fails_when_a_selfcheck_fails

test_fails_when_a_selfcheck_cannot_start() {
  setup
  job sync "$image:v1.2.0"
  echo 1 >"$stub/execute-sync.rc"
  ! run v1.2.0 proj europe-west1 "$image" job:sync && grep -q "smoke: FAIL: job sync: could not start a selfcheck run" "$stub/out"
}
check "fails when a selfcheck cannot start" test_fails_when_a_selfcheck_cannot_start

test_fails_when_a_selfcheck_outlasts_the_job_timeout() {
  setup
  job sync "$image:v1.2.0"
  echo Unknown >"$stub/status-sync"
  ! SMOKE_JOB_TIMEOUT=0 run v1.2.0 proj europe-west1 "$image" job:sync &&
    grep -q "smoke: FAIL: job sync: selfcheck run sync-run still running after 0s" "$stub/out"
}
check "fails when a selfcheck outlasts the job timeout" test_fails_when_a_selfcheck_outlasts_the_job_timeout

test_rollback_skips_selfcheck_and_browser() {
  setup
  healthy
  job sync "$image:v1.2.0"
  SMOKE_PHASE=rollback SMOKE_BROWSER=1 run v1.2.0 proj europe-west1 "$image" service:web job:sync || return 1
  ! grep -q "jobs execute" "$stub/gcloud.log" && [[ ! -e "$stub/uv.log" ]]
}
check "rollback skips the selfcheck and the browser" test_rollback_skips_selfcheck_and_browser

test_rollback_to_an_image_without_version_skips_readyz() {
  setup
  healthy
  http healthz '200 {"status":"ok"}'
  http readyz '404 not found'
  SMOKE_PHASE=rollback run v1.2.0 proj europe-west1 "$image" service:web &&
    grep -q "/readyz not checked" "$stub/out"
}
check "rollback to an image without version skips /readyz" test_rollback_to_an_image_without_version_skips_readyz

test_browser_check_loads_the_home_page() {
  setup
  healthy
  SMOKE_BROWSER=1 SMOKE_BROWSER_MARKER="$stub/marker" run v1.2.0 proj europe-west1 "$image" service:web || return 1
  local pinned
  # shellcheck disable=SC2016 # a literal ${...} in the sed pattern
  pinned="$(sed -n 's/^playwright_version="${SMOKE_PLAYWRIGHT_VERSION:-\(.*\)}"$/\1/p' "$(dirname "${BASH_SOURCE[0]}")/../smoke-cloud-run.sh")"
  [[ -n "$pinned" ]] || return 1
  grep -q "playwright==$pinned playwright install chromium" "$stub/uv.log" &&
    grep -q "https://web-abc.a.run.app/" "$stub/uv.log" &&
    [[ -e "$stub/marker" ]]
}
check "browser check loads the home page" test_browser_check_loads_the_home_page

test_health_and_ready_paths_are_the_callers() {
  setup
  service web "$image:v1.2.0"
  http health '200 {"version":"v1.2.0"}'
  http ready '200 {"status":"ok"}'
  SMOKE_TIMEOUT=0 SMOKE_HEALTH_PATH=/health SMOKE_READY_PATH=/ready run v1.2.0 proj europe-west1 "$image" service:web &&
    ! grep -q z "$stub/curl.log"
}
check "health and ready paths are the caller's" test_health_and_ready_paths_are_the_callers

test_rejects_an_unknown_target() {
  setup
  run v1.2.0 proj europe-west1 "$image" app:web
  [[ $? == 2 ]] && grep -q "unknown target app:web" "$stub/out"
}
check "rejects an unknown target" test_rejects_an_unknown_target

echo "smoke-cloud-run: $passed passed, $failed failed"
((failed == 0))
