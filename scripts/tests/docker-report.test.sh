#!/usr/bin/env bash
# Runs docker.yml's Report step, its own inline shell, against a stub gh on PATH.
set -uo pipefail

workflow="$(cd "$(dirname "$0")/../.." && pwd)/.github/workflows/docker.yml"
marker="<!-- build-failed:docker.yml -->"
passed=0 failed=0

# A fresh stub directory per test. Fixtures:
#   labels/<name>     a label the repo has, holding its description
#   issues.json       the repo's open issues
#   label-error       makes `gh label create` fail with this message
#   list-error        the same for `gh issue list`
setup() {
  stub="$(mktemp -d)"
  mkdir "$stub/bin" "$stub/labels"
  echo '[]' >"$stub/issues.json"
  : >"$stub/gh.log"
  cat >"$stub/bin/gh" <<'SH'
#!/usr/bin/env bash
export LC_ALL=C.UTF-8
command="$1 $2" name="$3" label="" description="" filter="" force=""
printf '%s\n' "$command $name" >>"$STUB/gh.log"
shift 2
while (($#)); do
  case "$1" in
    --label) label="$2"; shift ;;
    --description) description="$2"; shift ;;
    --jq) filter="$2"; shift ;;
    --force) force=1 ;;
  esac
  shift
done
fail() { echo "$1" >&2; exit 1; }
case "$command" in
  "issue list")
    [[ ! -f "$STUB/list-error" ]] || fail "$(<"$STUB/list-error")"
    jq -r "$filter" "$STUB/issues.json" ;;
  "label create")
    [[ ! -f "$STUB/label-error" ]] || fail "$(<"$STUB/label-error")"
    ((${#description} <= 100)) || fail "HTTP 422: Validation Failed: description is too long (maximum is 100 characters)"
    [[ ! -f "$STUB/labels/$name" || -n "$force" ]] || fail "label with name \"$name\" already exists; use \`--force\` to update its color and description"
    printf '%s' "$description" >"$STUB/labels/$name" ;;
  "issue create") [[ -f "$STUB/labels/$label" ]] || fail "could not add label: '$label' not found" ;;
esac
SH
  chmod +x "$stub/bin/gh"
}

open_issue() { jq -n --arg body "$marker" '[{number: 7, body: $body}]' >"$stub/issues.json"; }

report() {
  awk '$0 == "      - name: Report the outcome as an issue" {on = 1; next} on && /^ {0,8}[^ ]/ && !/^        (env|run):/ {exit} on' "$workflow" |
    sed '1,/^        run: |/d; s/^          //' >"$stub/step.sh"
  [[ -s "$stub/step.sh" ]] || { echo "no Report step" >"$stub/log"; return 1; }
  # bash -e is what a runner uses when a step names no shell.
  env STUB="$stub" PATH="$stub/bin:$PATH" REPOSITORY=o/r OWNER=o OUTCOME="$1" REF=main \
    RUN_URL=https://example.com/run MARKER="$marker" bash -e "$stub/step.sh" >"$stub/log" 2>&1
}

called() { grep -q "^$1" "$stub/gh.log"; }

check() {
  if "$2"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $1"
    sed 's/^/  /' "$stub/log"
  fi
  rm -rf "$stub"
}

test_a_failure_creates_the_label_and_opens_an_issue() {
  setup
  report failure && [[ -f "$stub/labels/build-failed" ]] && called "issue create"
}
check "a failure creates the label and opens an issue" test_a_failure_creates_the_label_and_opens_an_issue

test_a_label_error_shows_in_the_log() {
  setup
  echo "HTTP 403: Resource not accessible by integration" >"$stub/label-error"
  report failure
  grep -q "HTTP 403: Resource not accessible" "$stub/log"
}
check "a label error shows in the log" test_a_label_error_shows_in_the_log

test_an_existing_label_is_no_error() {
  setup
  echo old >"$stub/labels/build-failed"
  open_issue
  report failure && called "issue comment 7" && ! called "issue create" && [[ ! -s "$stub/log" ]]
}
check "an existing label is no error" test_an_existing_label_is_no_error

test_a_label_error_still_updates_the_open_issue() {
  setup
  echo old >"$stub/labels/build-failed"
  echo "HTTP 502: Bad Gateway" >"$stub/label-error"
  open_issue
  report failure && called "issue comment 7" && grep -q "^::warning::" "$stub/log"
}
check "a label error still updates the open issue" test_a_label_error_still_updates_the_open_issue

test_unreadable_issues_are_a_warning() {
  setup
  echo "HTTP 403: Resource not accessible by integration" >"$stub/list-error"
  report failure && grep -q "^::warning::Could not read issues.*HTTP 403" "$stub/log" && ! called "issue comment"
}
check "unreadable issues are a warning" test_unreadable_issues_are_a_warning

echo "docker-report: $passed passed, $failed failed"
((failed == 0))
