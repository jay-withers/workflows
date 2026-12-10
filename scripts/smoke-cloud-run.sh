#!/usr/bin/env bash
# Proves an image tag is live on Cloud Run; container-apps-deploy.yml rolls back when it fails.
#
#   smoke-cloud-run.sh <tag> <project> <region> <image-without-tag> service:<name>... job:<name>...
#
# Services scale to zero, so Cloud Run accepting the image proves nothing: each service's /healthz
# health path must report the tag, through a cold start. Each job gets one `selfcheck` run, which
# sends nothing. SMOKE_BROWSER=1 also loads each home page in Chromium. On SMOKE_PHASE=rollback the
# old image has already run here, so selfcheck and the browser are skipped.
#
# SMOKE_HEALTH_PATH and SMOKE_READY_PATH are required: Cloud Run's front end reserves some paths
# ending in z, so /healthz and /readyz may never reach the app.
set -euo pipefail

if [[ $# -lt 5 ]]; then
  echo "usage: $0 <tag> <project> <region> <image-without-tag> service:<name>|job:<name>..." >&2
  exit 2
fi
if [[ -z "${SMOKE_HEALTH_PATH:-}" || -z "${SMOKE_READY_PATH:-}" ]]; then
  echo "usage: set SMOKE_HEALTH_PATH and SMOKE_READY_PATH to the service's health and readiness paths (e.g. /health and /ready)" >&2
  exit 2
fi
tag="$1" project="$2" region="$3" image="$4:$1"
shift 4
timeout="${SMOKE_TIMEOUT:-300}"
job_timeout="${SMOKE_JOB_TIMEOUT:-600}"
phase="${SMOKE_PHASE:-release}"
health_path="$SMOKE_HEALTH_PATH" ready_path="$SMOKE_READY_PATH"
browser="${SMOKE_BROWSER:-0}"
# Pinned so the check can't change under a deploy.
playwright_version="${SMOKE_PLAYWRIGHT_VERSION:-1.65.3}"
browser_installed=0
body_file="$(mktemp)"
trap 'rm -f "$body_file"' EXIT
where=(--region "$region" --project "$project")
started=()

fail() {
  echo "smoke: FAIL: $*" >&2
  exit 1
}

# Reads get four tries against a transient API error. Executing a job doesn't: a retry could
# start a second run.
gcloud_read() {
  local attempt
  for attempt in 1 2 3 4; do
    if gcloud "$@"; then return 0; fi
    ((attempt < 4)) || return 1
    echo "smoke: gcloud $1 $2 $3 failed (try $attempt of 4), retrying in $((attempt * 10))s" >&2
    sleep $((attempt * 10))
  done
}

check_service() {
  local name="$1" svc url latest ready configured deadline body code version
  svc="$(gcloud_read run services describe "$name" "${where[@]}" --format=json)" ||
    fail "could not describe $name"
  configured="$(jq -r '.spec.template.spec.containers[0].image' <<<"$svc")"
  [[ "$configured" == "$image" ]] || fail "$name is configured with $configured, not $image"
  url="$(jq -r '.status.url // empty' <<<"$svc")"
  [[ -n "$url" ]] || fail "$name has no URL"
  latest="$(jq -r '.status.latestCreatedRevisionName' <<<"$svc")"

  deadline=$((SECONDS + timeout))
  while :; do
    version=""
    code="$(curl -sS -o "$body_file" -w '%{http_code}' --max-time 30 "$url$health_path" || true)"
    body="$(cat "$body_file" 2>/dev/null || true)"
    if [[ "$code" == 200 ]]; then
      version="$(jq -r '.version // empty' <<<"$body" 2>/dev/null || true)"
      if [[ "$version" == "$tag" ]]; then
        break
      elif [[ -z "$version" ]]; then
        svc="$(gcloud_read run services describe "$name" "${where[@]}" --format=json)" ||
          fail "could not describe $name"
        ready="$(jq -r '.status.latestReadyRevisionName' <<<"$svc")"
        [[ "$ready" == "$latest" ]] && break
      fi
    fi
    ((SECONDS < deadline)) || fail "$name: $health_path never reported $tag within ${timeout}s (last: HTTP $code ${body:0:200})"
    echo "smoke: $name: waiting (HTTP $code${version:+, version $version})"
    sleep 10
  done

  # An image from before `version` may predate the ready path too, and it has already run here.
  if [[ "$phase" == rollback && -z "$version" ]]; then
    echo "smoke: $name: $tag live (rollback to an image without version; $ready_path not checked)"
    return 0
  fi

  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 30 "$url$ready_path" || true)"
  [[ "$code" == 200 ]] || fail "$name: $ready_path answered HTTP $code"
  echo "smoke: $name: $tag live and ready on $url"

  if [[ "$browser" == 1 && "$phase" != rollback ]]; then
    check_browser "$name" "$url/"
  fi
}

# A copy of smoke.sh's: callers fetch each script as a single file.
check_browser() {
  local name="$1" url="$2"
  command -v uv >/dev/null || fail "SMOKE_BROWSER=1 needs uv on PATH (the repo's mise.toml)"
  if ((browser_installed == 0)); then
    # Never --with-deps: that is apt under sudo, inside a check whose failure rolls back a release.
    uv run --quiet --no-project --with "playwright==$playwright_version" \
      playwright install chromium >/dev/null ||
      fail "could not install Chromium for the browser check"
    browser_installed=1
  fi
  uv run --quiet --no-project --with "playwright==$playwright_version" \
    python - "$url" <<'PY' || fail "$name: the browser check of $url failed"
import sys

from playwright.sync_api import sync_playwright

url = sys.argv[1]
errors = []
with sync_playwright() as p:
    browser = p.chromium.launch()
    page = browser.new_page()
    page.on(
        "console",
        lambda m: errors.append(m.text)
        if m.type == "error" and not m.location.get("url", "").endswith("/favicon.ico")
        else None,
    )
    page.on("pageerror", lambda e: errors.append(str(e)))
    response = page.goto(url, wait_until="load", timeout=60_000)
    page.wait_for_timeout(1_000)  # a console error raised just after load
    status, landed = (response.status if response else 0), page.url
    browser.close()

print(f"smoke: browser: {url} -> {landed} (HTTP {status})")
for error in errors:
    print(f"smoke: browser: console error: {error}", file=sys.stderr)
sys.exit(0 if status == 200 and not errors else 1)
PY
  echo "smoke: $name: renders in Chromium with no console error"
  [[ -z "${SMOKE_BROWSER_MARKER:-}" ]] || touch "$SMOKE_BROWSER_MARKER"
}

check_job() {
  local name="$1" job configured execution
  job="$(gcloud_read run jobs describe "$name" "${where[@]}" --format=json)" ||
    fail "could not describe job $name"
  configured="$(jq -r '.spec.template.spec.template.spec.containers[0].image' <<<"$job")"
  [[ "$configured" == "$image" ]] || fail "job $name is configured with $configured, not $image"
  echo "smoke: job $name: configured with $tag"
  [[ "$phase" != rollback ]] || return 0

  # Unlike Container Apps' --args, Cloud Run's overrides only the args and keeps env and secrets.
  execution="$(gcloud run jobs execute "$name" "${where[@]}" --args=selfcheck --tasks=1 \
    --task-timeout="${job_timeout}s" --async --format='value(metadata.name)')" || execution=""
  [[ -n "$execution" ]] || fail "job $name: could not start a selfcheck run"
  echo "smoke: job $name: selfcheck run $execution started"
  started+=("$name/$execution")
}

wait_for_runs() {
  local entry name execution run status message deadline=$((SECONDS + job_timeout))
  for entry in "${started[@]}"; do
    name="${entry%%/*}" execution="${entry#*/}"
    while :; do
      run="$(gcloud_read run jobs executions describe "$execution" "${where[@]}" --format=json)" ||
        fail "could not describe job $name's selfcheck run $execution"
      status="$(jq -r '[.status.conditions[]? | select(.type == "Completed")][0].status // "Unknown"' <<<"$run")"
      case "$status" in
        True) echo "smoke: job $name: selfcheck run succeeded"; break ;;
        False)
          message="$(jq -r '[.status.conditions[]? | select(.type == "Completed")][0].message // ""' <<<"$run")"
          fail "job $name: selfcheck run $execution failed: $message. Logs: gcloud run jobs executions describe $execution --region $region --project $project" ;;
      esac
      ((SECONDS < deadline)) || fail "job $name: selfcheck run $execution still running after ${job_timeout}s"
      echo "smoke: job $name: selfcheck run $execution still running"
      sleep 10
    done
  done
}

for target in "$@"; do
  case "$target" in
    service:*) check_service "${target#service:}" ;;
    job:*) check_job "${target#job:}" ;;
    *) echo "smoke: unknown target $target (want service:<name> or job:<name>)" >&2; exit 2 ;;
  esac
done
((${#started[@]} == 0)) || wait_for_runs
