#!/usr/bin/env bash
# GitHub refuses a label description over 100 characters, so checks every one the workflows create.
set -uo pipefail
export LC_ALL=C.UTF-8

workflows="$(cd "$(dirname "$0")/../.." && pwd)/.github/workflows"
passed=0 failed=0

# check_descriptions <directory>
check_descriptions() {
  local file line command description found=0 bad=0
  local quoted="--description[ =](\"([^\"]*)\"|'([^']*)')"
  for file in "$1"/*.yml; do
    while IFS= read -r line; do
      [[ "$line" == *"gh label create"* && ! "$line" =~ ^\ *# ]] || continue
      command="$line"
      while [[ "$line" == *\\ ]] && IFS= read -r line; do command+="$line"; done
      if [[ ! "$command" =~ $quoted ]]; then
        echo "${file##*/}: could not read a label's description: $command"
        bad=1
        continue
      fi
      description="${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
      [[ "${BASH_REMATCH[2]}" != *'$'* ]] || continue
      found=$((found + 1))
      if ((${#description} > 100)); then
        echo "${file##*/}: a label description is ${#description} characters, over GitHub's 100: $description"
        bad=1
      fi
    done <"$file"
  done
  ((found > 0)) || { echo "found no label descriptions in $1"; return 1; }
  ((bad == 0))
}

setup() { stub="$(mktemp -d)"; }

# create <file> <description, quoted as in the workflow>
create() { printf '          gh label create deploy-failed --color B60205 \\\n            --description %s\n' "$2" >>"$stub/$1"; }

repeat() { printf "%0.s$1" $(seq "$2"); }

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

test_a_description_over_the_limit_is_refused() {
  setup
  create a.yml '"fine" || true'
  create b.yml "\"$(repeat x 101)\""
  ! check_descriptions "$stub" >"$stub/log" && grep -q "b.yml.*101 characters" "$stub/log" && ! grep -q a.yml "$stub/log"
}
check "a description over the limit is refused" test_a_description_over_the_limit_is_refused

test_a_description_at_the_limit_passes() {
  setup
  create a.yml "\"$(repeat é 100)\""
  create a.yml "'single quoted'"
  check_descriptions "$stub" >"$stub/log"
}
check "a description at the limit passes" test_a_description_at_the_limit_passes

test_finding_no_labels_is_refused() {
  setup
  echo "name: x" >"$stub/a.yml"
  ! check_descriptions "$stub" >"$stub/log" && grep -q "found no" "$stub/log"
}
check "finding no labels is refused" test_finding_no_labels_is_refused

test_a_description_it_cannot_read_is_refused() {
  setup
  create a.yml '"fine"'
  create b.yml unquoted
  ! check_descriptions "$stub" >"$stub/log" && grep -q "b.yml.*could not read" "$stub/log"
}
check "a description it cannot read is refused" test_a_description_it_cannot_read_is_refused

test_a_description_from_a_variable_is_left_alone() {
  setup
  create a.yml '"fine"'
  create b.yml "\"\$description\""
  check_descriptions "$stub" >"$stub/log"
}
check "a description from a variable is left alone" test_a_description_from_a_variable_is_left_alone

test_the_workflows_descriptions_fit() {
  setup
  check_descriptions "$workflows" >"$stub/log"
}
check "the workflows' descriptions fit" test_the_workflows_descriptions_fit

echo "label-descriptions: $passed passed, $failed failed"
((failed == 0))
