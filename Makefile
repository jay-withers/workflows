.DEFAULT_GOAL := help

.PHONY: help install lint actionlint test pre-commit

help: ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "}; {printf "\033[36m%-15s\033[0m %s\n", $$1, $$2}'

install: ## Install dev tooling and git hooks
	mise install
	pre-commit install

lint: actionlint ## Run all linters

actionlint: ## Lint GitHub workflows
	@if command -v actionlint >/dev/null 2>&1; then \
		actionlint -color; \
	else \
		docker run --rm -v "$(CURDIR):/repo" -w /repo rhysd/actionlint:latest -color; \
	fi

test: ## Run the scripts' tests
	scripts/tests/smoke-cloud-run.test.sh
	scripts/tests/terraform-deploy-inputs.test.sh
	scripts/tests/docker-report.test.sh
	scripts/tests/docker-trivy-install.test.sh
	scripts/tests/label-descriptions.test.sh
	scripts/tests/label-errors.test.sh
	scripts/tests/issue-lookup.test.sh

pre-commit: ## Run all pre-commit hooks against the full repo
	pre-commit run --all-files --show-diff-on-failure
