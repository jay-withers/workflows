# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with
code in this repository.

## What this repo does

The reusable GitHub Actions workflows behind every `ci-*` and `cd-*` workflow
in every `jay-withers` repo. Callers are thin: they pick a workflow here, pass
inputs and grant permissions. How a job *works* (plan, apply, build, scan,
deploy, smoke test, roll back, tag) lives here, so a change made once reaches
every repo. Only what is specific to one repo (its `make deploy`, which apps
and jobs its `make smoke` checks, which images it builds) stays in that repo.

[README.md](README.md) is the reference: one section per workflow, with a
caller example, every input, and the notes on what each one needs. The
estate-wide view of how these fit together (what deploys on merge, the
`terraform-pending` / `deploy-pending` / `deploy-failed` issues, identities)
is `docs/delivery.md` in `jay-withers/factory`.

## Layout

```text
.github/workflows/
  terraform.yml               credential-free init + validate (+ terraform test)
  terraform-deploy.yml        OIDC plan, optional apply (on merge unless it deletes), drift check, pending/failed issues
  terraform-unlock.yml        manual force-unlock of a stuck state lock
  container-apps-deploy.yml   optional wait for the merge's Terraform, gate, then the stages below under one per-repo/env/app deploy lock; `cloud: gcp` deploys to Cloud Run
  container-apps-deploy-stages.yml  internal: Deploy (provenance, make deploy), Test (make smoke), Rollback, Report (issues, Deployments_CL row) jobs
  docker.yml                  build, optional push, Trivy, provenance + SBOM attestations, image Python, Node and .NET vs mise.toml
  pre-commit.yml              pre-commit run --all-files (optional Terraform toolchain)
  python.yml                  uv + pytest, optional ruff lint, coverage floor, diff-coverage gate, type check, Postgres
  go.yml                      Go from mise.toml + go test -race, go vet, gofmt, golangci-lint, tidy check, optional coverage floor and diff-coverage gate
  node.yml                    Node from mise.toml + npm ci, signature audit, the package's test/typecheck/lint/format:check scripts, optional coverage floor and diff-coverage gate (Cobertura)
  dotnet.yml                  .NET SDK from mise.toml + locked restore, build -warnaserror, dotnet test on MTP, dotnet format, optional coverage floor and diff-coverage gate
  codeql.yml                  CodeQL per language
  release.yml                 semver tag + GitHub release from Conventional Commits
  _self_*.yml                 this repo's own callers (CI, CodeQL, release) - not for other repos
.github/actionlint.yaml       ignores actionlint's false errors, on the `$/` stages call (rhysd/actionlint#780) and `queue: max`
.github/zizmor.yml            the zizmor rules turned off, and why
tests/go/                     the sample module _self_ci.yml runs go.yml against
tests/node/                   the sample package _self_ci.yml runs node.yml against
tests/dotnet/                 the sample solution _self_ci.yml runs dotnet.yml against
tests/terraform/              the sample module _self_ci.yml runs terraform.yml against
scripts/
  smoke.sh                    the post-deploy smoke test every app's `make smoke` fetches at its pinned SHA
  smoke-cloud-run.sh          the same for Cloud Run (`cloud: gcp`): services and jobs via gcloud
  tests/                      tests for smoke-cloud-run.sh (stub gcloud, curl and uv on PATH), terraform-deploy.yml's `TF_VAR_*` steps, docker.yml's Trivy install and Report steps, the deploy workflows' issue steps, and every label the workflows create (`make test`, and a pre-commit hook)
```

`scripts/smoke.sh` and `scripts/smoke-cloud-run.sh` are consumed at the
commit each caller pins `container-apps-deploy.yml` to, so they follow the
same rules as a workflow:
stay backward compatible, and gate new behaviour behind an environment
variable that defaults to today's (as `SMOKE_BROWSER` does).

Each workflow opens with a short header comment on the non-obvious *why*.
Read it before changing the workflow, and keep it current.

## How a change reaches callers

- **Callers pin a commit SHA with the tag as a comment**
  (`terraform-deploy.yml@e58b7ed… # v1.20.0`), and Renovate bumps the pin.
  Merging here changes nothing anywhere until a caller's pin moves, and pins
  differ between repos (`grep -rh 'jay-withers/workflows/' ../../repos/*/.github`
  from the factory shows them).
- **Merging to `main` cuts a release** (`_self_cd.yml` → `release.yml`):
  `feat:` → minor, `fix:` → patch, `!`/`BREAKING CHANGE` → major, and the `v1`
  tag moves to it. A breaking change needs a major and a PR to every caller,
  so avoid one.
- **Stay backward compatible.** New behaviour comes in as an input with a
  default that keeps today's behaviour, or as a step that warns and carries
  on when a caller hasn't granted the new permission yet. An existing caller
  must keep working on the new pin unchanged. Say in the PR what callers have
  to change to use the new feature.
- **When a feature needs a minimum version, say so** where it's documented,
  as "(v1.22.0+)" in the README and in factory's `docs/delivery.md`, and
  update delivery.md in a factory PR when the change alters the estate-wide
  flow.

## Rules that are easy to break

- **Check names are API.** A call reports as `<caller job id> / <job name>`
  (`pre-commit / Pre-commit`, `test / Test`, `terraform / Terraform`), and
  github-repos requires those exact names. Renaming a job's `name:` leaves
  every repo's required check pending for ever.
- **A required check must always report.** Never put a path filter on a
  trigger. Filter inside the workflow (a `changes` job), and have the gate job
  treat *skipped* as success.
- **Permissions come from the caller.** A called workflow can't hold more than
  its caller, so `python.yml`, `docker.yml` and `codeql.yml` declare no
  top-level `permissions`. Document every permission a workflow needs in the
  README's notes, and warn rather than fail when an optional one is missing.
- **Secrets need `secrets: inherit` on the calling job.** Without it the
  called job sees no secrets at all, its own environment's included. Read
  credentials from the job's GitHub environment, never repository secrets.
- **Personal values reach Terraform as `TF_VAR_*` secrets, not variables.**
  Actions variables are printed in the log, and the estate's repos are
  public. `terraform-deploy.yml` maps each secret by name, since
  `toJSON(secrets)` would hand the step every credential, and masks the
  strings inside it. A new personal value needs its name added there.
- **Never apply or deploy from a `pull_request`.** `terraform-deploy.yml` and
  `container-apps-deploy.yml` refuse it explicitly. Keep those guards.
- **Never cancel an apply or deploy in progress** (`cancel-in-progress:
  false`). A killed apply leaves state locked.
- **Pin every external action to a full SHA** with the version in a trailing
  comment. The `pin-github-actions` hook enforces it.
- **Untrusted input goes through `env:`**, never `${{ }}` inside `run:`.
  CodeQL and the `zizmor` hook check for exactly that. Mark a deliberate
  zizmor finding on its line with `# zizmor: ignore[<rule>]`.

## Decisions not to re-litigate

- **Fixed `timeout-minutes` per job, no input to change them** (2026-11-29).
  A caller job can't set `timeout-minutes` on a `uses:` call, so the limits
  live here, at least 6 times the slowest real run (an apply took 2.6
  minutes, a deploy 5, security-testing's image build 6). Add an input
  only when a real caller needs longer.
- **The steps that report a failure have a step limit inside the job's.**
  A job that hits `timeout-minutes` ends *cancelled*, and the issue and
  event steps skip on `cancelled` (rightly, for a person's cancel). A step
  that hits its limit fails instead, so they run. Keep the step limit below
  the job's. Terraform apply gets 90, because some Azure resources take 45
  minutes and a killed apply leaves the state locked
  (`manual-terraform-unlock` clears it). `container-apps-deploy-stages.yml`
  puts a limit on every step, setup included, with each job's above the
  sum, so a hang anywhere still lets Rollback and Report run.
- **`scripts/smoke.sh` keeps its Playwright fallback** (2026-11-30).
  Dropping it so the job env is the only pin was suggested. But one Renovate
  rule (`renovate.json`, `SMOKE_PLAYWRIGHT_VERSION`) moves both pins in the
  same PR, and the fallback is what an app's own smoke target runs locally with
  `SMOKE_BROWSER=1`. Revisit if the two ever drift.
- **`terraform-deploy.yml` has no self-test** (2026-11-30). It needs Azure
  OIDC and real state, which this repo doesn't have. `terraform.yml` is
  self-tested against `tests/terraform`; the deploy path is proven by
  callers' plans on the new pin. Only its `TF_VAR_*` export steps and its
  issue steps have tests, which run their inline shell from the workflow file.
- **"Renovate's" means `commit.author.name` starts with `renovate`**
  (2026-12-01), in `container-apps-deploy.yml` on both the merge path (the
  released commit) and the close path (every commit from the deployed tag to
  the held one). A person's commit pushed onto a Renovate PR and
  squash-merged still counts as Renovate's. Accepted because Renovate PRs
  here are automerged and not hand-edited. If that changes, checking the
  committer or the PR's own commits would close the gap.
- **Apply on merge holds on any delete or replace, with no list of safe types**
  (2026-12-28). About a quarter of past applies deleted something, often an
  alert or a `random_string`, and an allowlist would let those through. But
  each entry is a judgement that must stay right, and a wrong one deletes data
  unasked. The merge run checks out the tip of `main`, since applying an older
  commit is what deleted career's Key Vault on 2026-12-16.
- **`Wait for Terraform` always runs, with its step skipped, never the job**
  (2026-12-28). GitHub skips every job downstream of a skipped one unless each
  says otherwise. It is outside the gate because the gate's concurrency group
  would hold up every other release, and it holds rather than fails when it
  can't tell. Any open `terraform-pending` issue holds, not only this merge's:
  an earlier merge's code ships in this release too.
- **`skip-types` trusts the Conventional Commit type** (2026-12-09). A
  person's `docs`/`style`/`test`/`ci`/`chore` release neither deploys nor
  holds, when every commit since the previous release is one or Renovate's
  (a person's `(deps)` bump still holds). commitlint checks the type's form,
  not its truth, so a mislabelled code change goes live with the next
  release unasked. Accepted over parsing each language for comment-only
  diffs.
- **Container Apps deploy's stages are a nested reusable workflow**
  (2026-12-02). `container-apps-deploy.yml`'s `deploy` job calls
  `container-apps-deploy-stages.yml` under the deploy lock, so one
  `concurrency` group spans Deploy, Test, Rollback and Report. A group on
  each job lets another release deploy between them (and a newer pending
  job would cancel an older run's pending stage); a workflow-level group
  would queue the gate too, so a replaced pending run would never open its
  hold. The call uses GitHub's `$/` self-reference, which always resolves
  to this repository at the caller's pinned commit (`./` is less clearly
  documented for a caller in another repository). actionlint doesn't know
  `$/` yet (rhysd/actionlint#780), so `.github/actionlint.yaml` ignores
  that one call; drop the ignore once it does. Only Deploy creates a
  GitHub deployment; the others use `deployment: false`, so the
  Environments page shows `make deploy`'s result, not the smoke test's or
  rollback's (that's in Deployments_CL), rather than asking every caller
  for `deployments: write`.
- The rules in "Rules that are easy to break" above are decisions too: check
  names, permissions from the caller, `secrets: inherit`, never cancelling an
  apply. Don't re-open them in a review.

## Verifying a change

The workflows have no test suite, apart from `tests/go`, `tests/node`,
`tests/dotnet` and `tests/terraform`, the samples that `_self_ci.yml` runs
`go.yml`, `node.yml`, `dotnet.yml` and `terraform.yml` against on every PR.
`scripts/smoke-cloud-run.sh`, `terraform-deploy.yml`'s `TF_VAR_*` steps,
`docker.yml`'s Trivy install and Report steps, and the issue steps in
`terraform-deploy.yml` and `container-apps-deploy-stages.yml` have tests in `scripts/tests/`
(`make test`; the `script-tests` pre-commit hook runs them in CI), as does every
label a workflow creates (its description's 100-character limit, and that an
error creating it is logged); `scripts/smoke.sh` has none yet. Before opening a PR:

- `make pre-commit` runs every hook, including actionlint, shellcheck on the
  inline scripts, zizmor and gitleaks. `make lint` runs actionlint alone.
- Run any non-trivial inline shell locally against stubbed inputs (a fake
  `gh` on `PATH`, a sample plan or lock file), one case per branch of the
  logic, and list the cases in the PR.
- For a behaviour change, say which caller should take the new pin first.
  A good pilot is health, the reference app repo the others copy from.

## Commands

```bash
make install      # install mise tools (mise.toml) and the git hooks
make lint         # actionlint (falls back to docker if not installed)
make test         # the scripts' tests
make pre-commit   # run all pre-commit hooks against the full repo
```

## CI and commits

- Required checks, all from `_self_ci.yml`: `pre-commit / Pre-commit`,
  `go / Test`, `node / Test`, `dotnet / Test` and `terraform / Terraform`. CodeQL
  (`_self_codeql.yml`) also gates through code scanning.
- Commits follow [Conventional Commits](https://www.conventionalcommits.org/),
  enforced by commitlint. Scope by workflow where it helps:
  `feat(terraform-deploy): …`, `fix(container-apps-deploy): …`.
- Renovate extends the shared `jay-withers/renovate` presets.
