SHELL := /bin/bash
IMAGE ?= devops-task/app
VERSION ?= 1.0.0
ENV ?= staging

.PHONY: help build size run stop test coverage lint compose-up compose-down \
        monitoring logs tf-bootstrap tf-init tf-plan tf-apply tf-destroy \
        k8s-apply k8s-delete health

help: ## show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  %-16s %s\n", $$1, $$2}'

build: ## build the image locally
	docker build --build-arg APP_VERSION=$(VERSION) -t $(IMAGE):$(VERSION) ./app

size: ## print the image size
	@docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' $(IMAGE):$(VERSION)

run: build ## run the app on :8080
	docker run --rm --name app -p 8080:8080 \
		-e ENVIRONMENT=local -e LOG_LEVEL=INFO -e APP_VERSION=$(VERSION) \
		$(IMAGE):$(VERSION)

stop: ## stop the local container
	-docker rm -f app

test: ## unit tests
	cd app && python -m pytest tests -q

coverage: ## unit tests with coverage
	cd app && python -m pytest tests -q --cov=app --cov-report=term-missing

lint: ## ruff, shellcheck, hadolint
	ruff check app
	shellcheck -x scripts/*.sh
	hadolint app/Dockerfile

compose-up: ## app + monitoring stack
	docker compose --profile monitoring up -d --build

compose-down: ## stop everything and drop volumes
	docker compose --profile monitoring down -v

monitoring: ## monitoring stack only, app already running
	docker compose --profile monitoring up -d

logs: ## follow the app logs
	docker compose logs -f app

tf-bootstrap: ## create the state bucket and lock table (once)
	cd terraform/bootstrap && terraform init && terraform apply

tf-init: ## init with the $(ENV) backend
	cd terraform && terraform init -backend-config=envs/$(ENV).backend.hcl

tf-plan: tf-init ## plan for $(ENV)
	cd terraform && terraform plan -var-file=envs/$(ENV).tfvars -out=$(ENV).tfplan

tf-apply: ## apply the saved plan for $(ENV)
	cd terraform && terraform apply $(ENV).tfplan

tf-destroy: ## destroy $(ENV) resources
	cd terraform && terraform destroy -var-file=envs/$(ENV).tfvars

k8s-apply: ## deploy to the current kubectl context
	kubectl apply -f k8s/configmap.yaml -f k8s/deployment.yaml \
		-f k8s/service.yaml -f k8s/hpa.yaml
	kubectl rollout status deployment/app --timeout=120s

k8s-delete: ## remove the k8s objects
	kubectl delete -f k8s/service.yaml -f k8s/deployment.yaml \
		-f k8s/configmap.yaml -f k8s/hpa.yaml --ignore-not-found

health: ## run the health script as JSON
	bash scripts/system_health.sh --json
