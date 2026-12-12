# Shortcuts for the commands in README.md. Every target is a thin wrapper:
# read the recipe to see exactly what runs.
.DEFAULT_GOAL := help
SHELL := /usr/bin/env bash

.PHONY: help
help: ## List targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

.env:
	cp .env.example .env
	@echo "Created .env - set GRAFANA_ADMIN_PASSWORD before 'make up'."

.PHONY: up
up: .env ## Start the app and the observability stack
	docker compose up -d --build --wait
	@echo "App: http://localhost:8080   Grafana: http://localhost:3000"

.PHONY: demo
demo: .env ## Same as 'up' plus a traffic generator
	docker compose --profile demo up -d --build --wait

.PHONY: down
down: ## Stop everything (keeps volumes)
	docker compose --profile demo down

.PHONY: test
test: ## Unit tests with coverage
	cd app && npm ci && npm run lint && npm run test:coverage

.PHONY: lint
lint: ## hadolint + shellcheck + terraform fmt
	hadolint Dockerfile
	git ls-files '*.sh' | xargs shellcheck
	terraform fmt -check -recursive infra/terraform

.PHONY: scan
scan: ## Build the image and scan it with Trivy (fails on CRITICAL)
	docker build -t pulse:scan .
	trivy image --severity CRITICAL --exit-code 1 pulse:scan

.PHONY: health
health: ## Run the system health script
	bash scripts/system_health.sh

.PHONY: k8s-demo
k8s-demo: ## k3d cluster: deploy, rolling update, rollback (under load)
	bash k8s/demo/rollout-demo.sh

.PHONY: rules-test
rules-test: ## Unit-test the Prometheus alert rules
	docker run --rm -v "$(CURDIR)/observability/prometheus:/etc/prometheus:ro" -w /etc/prometheus/tests \
	  --entrypoint promtool prom/prometheus:v3.17.0 test rules alerts.test.yml
