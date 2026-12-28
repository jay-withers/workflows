#!/usr/bin/env bash
# Runs terraform-deploy.yml's TF_VAR_* export steps as a runner would: their own `run:` blocks and
# `env:` mappings, with GITHUB_ENV carried between them and masks applied to the log.
set -uo pipefail

workflow="$(cd "$(dirname "$0")/../.." && pwd)/.github/workflows/terraform-deploy.yml"
passed=0 failed=0
guid=11111111-2222-3333-4444-555555555555
other=66666666-7777-8888-9999-000000000000

setup() {
  stub="$(mktemp -d)"
  mkdir "$stub/secrets"
  echo '{}' >"$stub/vars.json"
  : >"$stub/log"
  : >"$stub/masks"
  exported=()
}

secret() { printf '%s' "$2" >"$stub/secrets/$1"; }

variable() {
  jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$stub/vars.json" >"$stub/vars.new" && mv "$stub/vars.new" "$stub/vars.json"
}

step_block() { awk -v name="      - name: $1" '$0 == name {on = 1; next} on && /^      (- |#)/ {exit} on' "$workflow"; }

mask_log() {
  local text="$1" mask
  while IFS= read -r mask; do
    [[ -n "$mask" ]] && text="${text//"$mask"/***}"
  done <"$stub/masks"
  printf '%s\n' "$text" >>"$stub/log"
}

run_step() {
  local block name expression value line delimiter environment=()
  block="$(step_block "$1")"
  [[ -n "$block" ]] || { echo "no step named $1" >>"$stub/log"; return 1; }
  while read -r name expression; do
    case "$expression" in
      *'toJSON(vars)'*) value="$(<"$stub/vars.json")" ;;
      *' secrets.'*) value="${expression#*secrets.}" value="$(cat "$stub/secrets/${value%% *}" 2>/dev/null)" ;;
      *) echo "unexpected env $name $expression" >>"$stub/log"; return 1 ;;
    esac
    environment+=("${name%:}=$value")
  done < <(sed -n '/^        env:/,/^        run:/{/^          /p}' <<<"$block")
  sed '1,/^        run: |/d; s/^          //' <<<"$block" >"$stub/step.sh"
  mask_log "$(printf '%s\n' "${environment[@]}" ${exported[@]+"${exported[@]}"})"

  : >"$stub/github_env"
  env ${exported[@]+"${exported[@]}"} "${environment[@]}" GITHUB_ENV="$stub/github_env" \
    bash -e "$stub/step.sh" >"$stub/stdout" 2>&1 || { cat "$stub/stdout" >>"$stub/log"; return 1; }
  while IFS= read -r line; do
    if [[ "$line" == ::add-mask::* ]]; then
      line="${line#::add-mask::}"
      printf '%s\n' "${line//%25/%}" | tee -a "$stub/added" >>"$stub/masks"
    else
      mask_log "$line"
    fi
  done <"$stub/stdout"
  while IFS= read -r line; do
    name="${line%%<<*}" delimiter="${line#*<<}" value=""
    while IFS= read -r line && [[ "$line" != "$delimiter" ]]; do value+="${value:+$'\n'}$line"; done
    exported+=("$name=$value")
  done <"$stub/github_env"
}

# GitHub masks each secret, and each line of it, before the first step.
run() {
  local file
  : >"$stub/added"
  for file in "$stub"/secrets/*; do
    [[ -s "$file" ]] && { jq -Rrs 'rtrimstr("\n") | split("\n")[] | gsub("^\\s+|\\s+$"; "")' "$file" >>"$stub/masks"; }
  done
  run_step "Export TF_VAR_* secrets" && run_step "Export TF_VAR_* variables" &&
    mask_log "$(printf '%s\n' ${exported[@]+"${exported[@]}"})"
}

# What Terraform sees: the last export of a name wins.
terraform_gets() {
  local entry found=unset
  for entry in ${exported[@]+"${exported[@]}"}; do
    [[ "${entry%%=*}" == "$1" ]] && found="=${entry#*=}"
  done
  [[ "$found" == "$2" ]]
}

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

test_each_secret_reaches_terraform_lower_cased() {
  local name lower
  for name in KEY_VAULT_ADMINISTRATOR_OBJECT_IDS ADMINISTRATOR_OBJECT_ID ALERT_EMAIL_ADDRESS OPERATOR MICROSOFT_GUEST_OBJECT_IDS; do
    [[ -z "${stub:-}" ]] || rm -rf "$stub"
    setup
    secret "TF_VAR_$name" "value-of-$name"
    lower="$(tr '[:upper:]' '[:lower:]' <<<"$name")"
    run && terraform_gets "TF_VAR_$lower" "=value-of-$name" || return 1
  done
}
check "each secret reaches Terraform lower-cased" test_each_secret_reaches_terraform_lower_cased

test_guids_in_a_list_are_masked() {
  setup
  secret TF_VAR_KEY_VAULT_ADMINISTRATOR_OBJECT_IDS "[\"$guid\",\"$other\"]"
  run && grep -qx "$guid" "$stub/added" && grep -qx "$other" "$stub/added" &&
    ! grep -qE "$guid|$other" "$stub/log"
}
check "GUIDs in a list are masked" test_guids_in_a_list_are_masked

test_fields_of_a_multi_line_object_are_masked() {
  setup
  local value
  value="$(jq -n --arg id "$guid" '{object_id: $id, principal_name: "50%25off@example.com", email: "me@example.com"}')"
  secret TF_VAR_OPERATOR "$value"
  run && terraform_gets TF_VAR_operator "=$value" &&
    [[ "$(sort "$stub/added")" == "$(printf '%s\n' "$guid" 50%25off@example.com me@example.com | sort)" ]] &&
    ! grep -qE "$guid|example.com" "$stub/log"
}
check "fields of a multi-line object are masked" test_fields_of_a_multi_line_object_are_masked

test_fields_in_hcl_syntax_are_masked() {
  setup
  secret TF_VAR_OPERATOR "{ object_id = \"$guid\", email = \"me@example.com\" }"
  run && grep -qx "$guid" "$stub/added" && grep -qx me@example.com "$stub/added"
}
check "fields in HCL syntax are masked" test_fields_in_hcl_syntax_are_masked

test_a_multi_line_field_is_masked_line_by_line() {
  setup
  secret TF_VAR_OPERATOR '{"email":"first@example.com\nsecond@example.com"}'
  run && [[ "$(<"$stub/added")" == $'first@example.com\nsecond@example.com' ]]
}
check "a multi-line field is masked line by line" test_a_multi_line_field_is_masked_line_by_line

test_trivial_values_are_not_masked() {
  setup
  secret TF_VAR_MICROSOFT_GUEST_OBJECT_IDS '[]'
  secret TF_VAR_OPERATOR '{"a":"","b":"x","c":null,"d":[],"e":"  "}'
  run && terraform_gets TF_VAR_microsoft_guest_object_ids '=[]' && [[ ! -s "$stub/added" ]]
}
check "trivial values are not masked" test_trivial_values_are_not_masked

# GitHub drops a job output containing a masked value, and has-changes is "true" or "false".
test_no_mask_can_drop_the_has_changes_output() {
  setup
  secret TF_VAR_OPERATOR '{"a":"true","b":false,"c":"alse","d":"t"}'
  run && [[ ! -s "$stub/added" ]]
}
check "no mask can drop the has-changes output" test_no_mask_can_drop_the_has_changes_output

test_an_unset_secret_exports_nothing() {
  setup
  run && [[ ${#exported[@]} == 0 ]]
}
check "an unset secret exports nothing" test_an_unset_secret_exports_nothing

test_an_unset_secret_falls_back_to_the_variable() {
  setup
  secret TF_VAR_ADMINISTRATOR_OBJECT_ID "$guid"
  variable TF_VAR_ALERT_EMAIL_ADDRESS me@example.com
  run && terraform_gets TF_VAR_alert_email_address =me@example.com &&
    terraform_gets TF_VAR_administrator_object_id "=$guid"
}
check "an unset secret falls back to the variable" test_an_unset_secret_falls_back_to_the_variable

test_the_secret_wins_and_hides_the_same_value_in_the_variable() {
  setup
  secret TF_VAR_KEY_VAULT_ADMINISTRATOR_OBJECT_IDS "[\"$guid\"]"
  variable TF_VAR_KEY_VAULT_ADMINISTRATOR_OBJECT_IDS "[ \"$guid\" ]"
  run && terraform_gets TF_VAR_key_vault_administrator_object_ids "=[\"$guid\"]" &&
    ! grep -q "$guid" "$stub/log"
}
check "the secret wins and hides the same value in the variable" test_the_secret_wins_and_hides_the_same_value_in_the_variable

test_variables_alone_work_as_before() {
  setup
  variable TF_VAR_ALERT_EMAIL_ADDRESS me@example.com
  variable TF_VAR_ANYTHING_ELSE $'{\n  "a": 1\n}'
  variable AZURE_CLIENT_ID "$guid"
  run && [[ ${#exported[@]} == 2 && ! -s "$stub/added" ]] &&
    terraform_gets TF_VAR_alert_email_address =me@example.com &&
    terraform_gets TF_VAR_anything_else $'={\n  "a": 1\n}'
}
check "variables alone work as before" test_variables_alone_work_as_before

test_a_personal_value_from_a_variable_is_warned_about() {
  setup
  variable TF_VAR_ALERT_EMAIL_ADDRESS me@example.com
  variable TF_VAR_ANYTHING_ELSE x
  run && [[ "$(grep -c '^::warning::' "$stub/log")" == 1 ]] &&
    grep '^::warning::' "$stub/log" | grep -q TF_VAR_ALERT_EMAIL_ADDRESS &&
    ! grep '^::warning::' "$stub/log" | grep -q me@example.com
}
check "a personal value from a variable is warned about" test_a_personal_value_from_a_variable_is_warned_about

echo "terraform-deploy-inputs: $passed passed, $failed failed"
((failed == 0))
