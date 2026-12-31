#!/usr/bin/env bash
# Runs every `gh label create` the workflows contain against a stub gh.
set -uo pipefail

workflows="$(cd "$(dirname "$0")/../.." && pwd)/.github/workflows"
passed=0 failed=0
stub="$(mktemp -d)"
trap 'rm -rf "$stub"' EXIT
mkdir "$stub/bin" "$stub/steps"
cat >"$stub/bin/gh" <<'SH'
#!/usr/bin/env bash
[[ -z "$LABEL_ERROR" ]] || { echo "$LABEL_ERROR" >&2; exit 1; }
[[ " $* " == *" --force "* ]] || { echo "label already exists; use --force" >&2; exit 1; }
SH
chmod +x "$stub/bin/gh"

# Each command, with the lines it continues onto, as <workflow>:<line>.
awk -v out="$stub/steps/" '
  /^ *gh label create/ {name = FILENAME; sub(/.*\//, "", name); file = out name ":" FNR; on = 1}
  on {print > file; if ($0 !~ /(\\|\|\|)$/) {on = 0; close(file)}}
' "$workflows"/*.yml

# run <step> <gh error, or empty for a label that exists>
run() {
  # bash -e is what a runner uses when a step names no shell.
  env PATH="$stub/bin:$PATH" LABEL_ERROR="$2" REPOSITORY=o/r label=some-label bash -e "$1" >"$stub/log" 2>&1
}

check() {
  if "$2" "$3"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: ${3##*/}: $1"
    sed 's/^/  /' "$stub/log"
  fi
}

an_error_is_logged_and_the_step_carries_on() {
  run "$1" "HTTP 403: Resource not accessible" &&
    grep -q "^HTTP 403" "$stub/log" && grep -q "^::warning::.*some-label" "$stub/log"
}

an_existing_label_is_no_error() { run "$1" "" && [[ ! -s "$stub/log" ]]; }

shopt -s nullglob
steps=("$stub"/steps/*)
for step in "${steps[@]}"; do
  check "an error is logged, and the step carries on" an_error_is_logged_and_the_step_carries_on "$step"
  check "an existing label is no error" an_existing_label_is_no_error "$step"
done

echo "label-errors: $passed passed, $failed failed"
((${#steps[@]} > 0 && failed == 0))
