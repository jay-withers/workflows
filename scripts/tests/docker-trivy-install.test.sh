#!/usr/bin/env bash
# Walks docker.yml's Trivy install steps as a runner would, with each install made to fail or work.
set -uo pipefail

workflow="$(cd "$(dirname "$0")/../.." && pwd)/.github/workflows/docker.yml"
passed=0 failed=0

field() { sed -nE "s/^        $1: *//p" <<<"$step"; }

# walk <scan: true|false> <outcome of each install attempt>...
# Leaves the installs and pauses run in $stub/log, and the job's result in $job.
walk() {
  local scan="$1" step condition outcome name
  shift
  stub="$(mktemp -d)"
  job=success
  : >"$stub/log"
  while IFS= read -r -d $'\x1e' step; do
    condition="$(field if)" outcome=success
    if [[ "$condition" =~ ^steps\.([a-z0-9-]+)\.outcome\ ==\ \'failure\'$ ]]; then
      name="${BASH_REMATCH[1]}"
      [[ "$(cat "$stub/$name" 2>/dev/null)" == failure ]] || outcome=skipped
    elif [[ "$condition" == "inputs.scan && "* ]]; then
      [[ "$scan" == true ]] || outcome=skipped
    else
      echo "unexpected if: $condition" >>"$stub/log"
      job=unknown
      return
    fi
    [[ "$job" == success ]] || outcome=skipped
    if [[ "$outcome" != skipped ]]; then
      if [[ "$(field uses)" == aquasecurity/setup-trivy@* ]]; then
        outcome="${1:-unplanned}"
        shift
        echo "install $outcome" >>"$stub/log"
      else
        field run >>"$stub/log"
      fi
    fi
    name="$(field id)"
    [[ -z "$name" ]] || echo "$outcome" >"$stub/$name"
    [[ "$outcome" != failure || "$(field continue-on-error)" == true ]] || job=failure
  done < <(awk '
    /^      - name: Install Trivy$/ {on = 1}
    /^      - name: Scan / {exit}
    on && /^      - / && step {printf "%s\036", step; step = ""}
    on {step = step $0 "\n"}
    END {printf "%s\036", step}' "$workflow")
}

ran() { [[ "$(sed -E 's/^sleep [0-9]+$/pause/' "$stub/log" | paste -sd, -)" == "$1" ]]; }

check() {
  if "$2"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $1"
    echo "  job: $job"
    sed 's/^/  /' "$stub/log"
  fi
  rm -rf "$stub"
}

test_a_failed_install_is_retried_after_a_pause() {
  walk true failure success
  [[ "$job" == success ]] && ran "install failure,pause,install success"
}
check "a failed install is retried after a pause" test_a_failed_install_is_retried_after_a_pause

test_a_third_attempt_can_still_pass() {
  walk true failure failure success
  [[ "$job" == success ]] && ran "install failure,pause,install failure,pause,install success"
}
check "a third attempt can still pass" test_a_third_attempt_can_still_pass

test_three_failures_fail_the_build() {
  walk true failure failure failure
  [[ "$job" == failure ]] && ran "install failure,pause,install failure,pause,install failure"
}
check "three failures fail the build" test_three_failures_fail_the_build

test_a_working_install_runs_once() {
  walk true success
  [[ "$job" == success ]] && ran "install success"
}
check "a working install runs once" test_a_working_install_runs_once

test_no_scan_installs_nothing() {
  walk false
  [[ "$job" == success ]] && ran ""
}
check "no scan installs nothing" test_no_scan_installs_nothing

echo "docker-trivy-install: $passed passed, $failed failed"
((failed == 0))
