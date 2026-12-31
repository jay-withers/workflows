#!/usr/bin/env bash
# Runs the deploy workflows' issue steps, their own inline shell, against a stub gh whose
# `issue list` can fail: an unreadable list must not read as "no issue yet".
set -uo pipefail

workflows="$(cd "$(dirname "$0")/../.." && pwd)/.github/workflows"
marker="<!-- marker -->"
passed=0 failed=0

# A fresh stub directory per test. `list-failures` holds how many `gh issue list` calls fail.
setup() {
  stub="$(mktemp -d)"
  mkdir "$stub/bin"
  echo '[]' >"$stub/issues.json"
  echo "${1:-0}" >"$stub/list-failures"
  echo "Plan: 1 to add, 0 to change, 0 to destroy." >"$stub/plan.txt"
  : >"$stub/gh.log"
  cat >"$stub/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1 $2 $3" >>"$STUB/gh.log"
[[ "$1 $2" == "issue list" ]] || exit 0
left="$(<"$STUB/list-failures")"
if ((left > 0)); then
  echo $((left - 1)) >"$STUB/list-failures"
  echo "HTTP 502: Bad Gateway" >&2
  exit 1
fi
while (($#)); do [[ "$1" != --jq ]] || jq -r "$2" "$STUB/issues.json"; shift; done
SH
  printf '#!/bin/sh\n' >"$stub/bin/sleep"
  chmod +x "$stub/bin/gh" "$stub/bin/sleep"
}

open_issue() { jq -n --arg body "$marker" '[{number: 7, title: "old", body: $body}, {number: 8, title: "old", body: $body}]' >"$stub/issues.json"; }

# step <workflow> <step name> [VAR=value...]
step() {
  local file="$workflows/$1.yml" name="$2"
  shift 2
  awk -v start="      - name: $name" '$0 == start {on = 1; next} on && /^ {0,6}[^ ]/ {exit} on' "$file" |
    sed '1,/^        run: |/d; s/^          //' >"$stub/step.sh"
  [[ -s "$stub/step.sh" ]] || { echo "no step: $name" >"$stub/log"; return 99; }
  # bash -e is what a runner uses when a step names no shell.
  env STUB="$stub" PATH="$stub/bin:$PATH" RUNNER_TEMP="$stub" GITHUB_WORKFLOW=cd MARKER="$marker" \
    REPOSITORY=o/r OWNER=o RUN_URL=https://example.com/run TITLE=title REF=0123456789 "$@" \
    bash -e "$stub/step.sh" >"$stub/log" 2>&1
}

deploy_failed() { step container-apps-deploy-stages "Report the outcome as an issue" RESULT="${1:-failure}" CAUSE="" ROLLBACK_OUTCOME="" WORKFLOW=cd WHAT=Deploy; }
apply_failed() { step terraform-deploy "Report the outcome as an issue" OUTCOME="${1:-failure}" WHAT=Apply; }
pending() { step terraform-deploy "Track pending changes" APPLY="${1:-false}" HAS_CHANGES=true DESTROY_COUNT=0 DESTROY_LIST=""; }
drift() { step terraform-deploy "Track drift as an issue" STATUS="${1:-drifted}" DETAIL="" DIRECTORY=terraform TF_ENVIRONMENT=dev; }

called() { grep -q "^$1" "$stub/gh.log"; }

check() {
  local name="$1"
  shift
  if "$@"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name"
    sed 's/^/  /' "$stub/log" "$stub/gh.log"
  fi
  rm -rf "$stub"
}

opens_one() { setup; "$1" && called "issue create"; }
updates_the_open_one() { setup; open_issue; "$1" && called "issue $2 7" && ! called "issue create"; }
retries() { setup 2; open_issue; "$1" && called "issue $2 7" && ! called "issue create"; }
warns() { setup 99; open_issue; "$1" && grep -q "^::warning::" "$stub/log" && ! called "issue create"; }
closes() { setup; open_issue; "$1" "$2" && called "issue close 7"; }

for report in "deploy_failed comment success" "apply_failed comment success" "pending edit true" "drift edit ok"; do
  read -r name update resolved <<<"$report"
  check "$name: opens an issue when there is none" opens_one "$name"
  check "$name: updates the open issue" updates_the_open_one "$name" "$update"
  check "$name: closes the open issue" closes "$name" "$resolved"
done

check "deploy_failed: retries the lookup" retries deploy_failed comment
check "apply_failed: retries the lookup" retries apply_failed comment
check "pending: retries the lookup" retries pending edit

check "deploy_failed: an unreadable list warns and opens nothing" warns deploy_failed
check "apply_failed: an unreadable list warns and opens nothing" warns apply_failed
check "drift: an unreadable list warns and opens nothing" warns drift

fails_when_it_cannot_hold() {
  setup 99
  pending
  [[ $? == 1 ]] && grep -q "^::error::" "$stub/log" && ! called "issue create"
}
check "pending: an unreadable list fails the step" fails_when_it_cannot_hold

warns_once_applied() { setup 99; pending true && grep -q "^::warning::" "$stub/log"; }
check "pending: an unreadable list after an apply only warns" warns_once_applied

echo "issue-lookup: $passed passed, $failed failed"
((failed == 0))
