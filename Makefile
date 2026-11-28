.PHONY: check setup probe render rollout rollback reset maintenance-cleanup maintenance-audit \
        check-scripts secrets \
        helm-repos bootstrap deploy \
        deploy-victorialogs deploy-vector \
        deploy-grafana deploy-victoriametrics \
        deploy-alertmanager deploy-vmalert

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

KUBECTL ?= minikube kubectl --
HELM ?= helm
DOCKER ?= docker
SETUP_VERSION ?= $(shell cat scripts/setup/VERSION)
SETUP_IMAGE ?= semyonnadutkin/fileserver-setup:$(SETUP_VERSION)

# The container has kubectl
SETUP_KUBECTL ?= kubectl --context=minikube --cache-dir=/tmp/kubectl-cache
KUBECONFIG ?= $(HOME)/.kube/config
SETUP_DOCKER_ARGS ?=
SETUP_RUN = $(DOCKER) run --rm -i --network=host \
	--user "$$(id -u):$$(id -g)" --read-only --tmpfs /tmp \
	--env HOME="$(HOME)" --env KUBECONFIG="$(KUBECONFIG)" \
	--mount "type=bind,src=$(HOME)/.kube,dst=$(HOME)/.kube,readonly" \
	--mount "type=bind,src=$(HOME)/.minikube,dst=$(HOME)/.minikube,readonly" \
	$(SETUP_DOCKER_ARGS) "$(SETUP_IMAGE)"

# Prober-related values
PROBER_VERSION ?= $(shell cat scripts/prober/VERSION)
PROBER_IMAGE ?= semyonnadutkin/fileserver-prober:$(PROBER_VERSION)
MODE ?= normal
TARGET_URL ?= 127.0.0.1
export TARGET_URL

# Application version
APP_VERSION ?= $(shell cat internal/buildinfo/VERSION)
APP_IMAGE ?= semyonnadutkin/fileserver:$(APP_VERSION)
LIVE_IMAGE ?= $(APP_IMAGE)
NEW_IMAGE ?= $(APP_IMAGE)
STRATEGY ?= rolling
ACTIVE ?= new
LIVE_WEIGHT ?= 100
NEW_WEIGHT ?= 0
RENDER_RESOURCES ?= k8s
RENDER = APP_IMAGE="$(APP_IMAGE)" LIVE_IMAGE="$(LIVE_IMAGE)" \
	NEW_IMAGE="$(NEW_IMAGE)" bash scripts/render.sh

# Grafana-related values
GF_CHART_VERSION := 13.5.0
GF_DIR := k8s/observability/grafana

# VictoriaLogs-related values
VL_CHART_VERSION := 0.13.10
VL_VALUES_FILE := k8s/observability/victoria-logs/values.yaml

# Vector-related values
VECTOR_CHART_VERSION := 0.49.0
VECTOR_VALUES_FILE := k8s/observability/vector/values.yaml

# VictoriaMetrics-related values
VM_CHART_VERSION := 0.49.0
VM_VALUES_DIR := k8s/observability/victoria-metrics

# Alertmanager-related values
AM_CHART_VERSION := 2.1.2
AM_VALUES_FILE := k8s/observability/alertmanager/values.yaml

# VMAlert-related values
VMA_CHART_VERSION := 0.50.0
VMA_VALUES_DIR := k8s/observability/vmalert

check: check-scripts
	@test -z "$$(gofmt -l cmd internal migrations)"
	go vet ./...
	go test ./...

check-scripts:
	@for suite in setup prober; do \
		$(DOCKER) run --rm --network=none --read-only --tmpfs /tmp \
			--env PYTHONDONTWRITEBYTECODE=1 \
			--mount "type=bind,src=$(CURDIR)/scripts,dst=/app/scripts,readonly" "$(SETUP_IMAGE)" \
			python -m unittest discover -s "scripts/$$suite" -p 'test_*.py'; \
	done

probe:
	$(DOCKER) run --rm --init --read-only --tmpfs /tmp --stop-timeout=60 \
		--network=host --env TARGET_URL "$(PROBER_IMAGE)" $(MODE)

render:
	@$(RENDER) $(RENDER_RESOURCES) -- $(KUBECTL)

# Update the application using the selected strategy
rollout:
	@APP_IMAGE="$(APP_IMAGE)" LIVE_IMAGE="$(LIVE_IMAGE)" NEW_IMAGE="$(NEW_IMAGE)" \
		STRATEGY="$(STRATEGY)" ACTIVE="$(ACTIVE)" \
		LIVE_WEIGHT="$(LIVE_WEIGHT)" NEW_WEIGHT="$(NEW_WEIGHT)" \
		bash scripts/rollout.sh $(KUBECTL)

rollback:
	$(MAKE) rollout STRATEGY=blue-green ACTIVE=live
	$(KUBECTL) -n fileserver delete deployment fileserver-deployment-green --ignore-not-found
	$(KUBECTL) -n fileserver delete service fileserver-green --ignore-not-found

# Remove application workloads and routes between strategies
reset:
	$(KUBECTL) -n fileserver delete httproute fileserver --ignore-not-found
	$(KUBECTL) -n fileserver delete deployment \
		fileserver-deployment fileserver-deployment-blue fileserver-deployment-green --ignore-not-found
	$(KUBECTL) -n fileserver delete service \
		fileserver fileserver-blue fileserver-green --ignore-not-found

# Run cleanup immediately using the existing CronJob template
maintenance-cleanup:
	@set -eu; \
	job="fileserver-cleanup-manual-$$(date +%s)-$$$$"; \
	$(KUBECTL) -n fileserver create job "$$job" \
		--from=cronjob/fileserver-cleanup-cron; \
	status=0; \
	$(KUBECTL) -n fileserver wait \
		--for=condition=complete "job/$$job" \
		--timeout=960s || status=$$?; \
	$(KUBECTL) -n fileserver logs "job/$$job" || true; \
	if [ "$$status" -eq 0 ]; then \
		$(KUBECTL) -n fileserver delete "job/$$job" --wait=false; \
	fi; \
	exit "$$status"

# Create a new one-off audit Job and display its logs
maintenance-audit:
	@set -eu; \
	job="$$( $(KUBECTL) set image --local -f k8s/jobs/fileserver-audit.yaml \
		'audit=$(APP_IMAGE)' -o yaml | \
		$(KUBECTL) -n fileserver create -f - -o name )"; \
	status=0; \
	$(KUBECTL) -n fileserver wait \
		--for=condition=complete "$$job" \
		--timeout=660s || status=$$?; \
	$(KUBECTL) -n fileserver logs "$$job" || true; \
	exit "$$status"

# Store credentials directly in the cluster
setup: secrets

secrets:
	$(KUBECTL) apply -f k8s/namespace.yaml
	$(KUBECTL) apply -f k8s/observability/namespace.yaml
	$(SETUP_RUN) python scripts/setup/setup.py --kubectl "$(SETUP_KUBECTL)"

# First installation only: prepare databases, storage and initialization Jobs
bootstrap: secrets
	$(KUBECTL) apply -k k8s/postgres
	$(KUBECTL) apply -k k8s/s3
	$(KUBECTL) apply -f k8s/fileserver/configmap.yaml
	$(KUBECTL) -n fileserver rollout status statefulset/postgres --timeout=300s
	$(KUBECTL) -n fileserver rollout status statefulset/s3 --timeout=300s
	$(KUBECTL) -n fileserver delete job \
		fileserver-migrate fileserver-bucket-init \
		--ignore-not-found --wait=true
	$(RENDER) k8s/jobs/fileserver-migrate.yaml \
		k8s/jobs/fileserver-bucket-init.yaml -- $(KUBECTL) | $(KUBECTL) apply -f -
	$(KUBECTL) -n fileserver wait --for=condition=complete \
		job/fileserver-migrate job/fileserver-bucket-init \
		--timeout=600s

# Prepare the chart repositories once per Make invocation
helm-repos:
	$(HELM) repo add vm https://victoriametrics.github.io/helm-charts/
	$(HELM) repo add vector https://helm.vector.dev
	$(HELM) repo add grafana-community https://grafana-community.github.io/helm-charts
	$(HELM) repo add prometheus-community https://prometheus-community.github.io/helm-charts
	$(HELM) repo update

deploy-victorialogs deploy-vector deploy-victoriametrics deploy-grafana deploy-alertmanager deploy-vmalert: helm-repos

deploy-victorialogs:
	$(KUBECTL) apply -f k8s/observability/namespace.yaml
	$(HELM) upgrade --install victorialogs vm/victoria-logs-single \
		--version "$(VL_CHART_VERSION)" \
		--kube-context minikube \
		--namespace observability \
		--reset-values \
		-f "$(VL_VALUES_FILE)" \
		--rollback-on-failure --wait --timeout 5m

deploy-vector:
	$(KUBECTL) apply -f k8s/observability/namespace.yaml
	$(HELM) upgrade --install vector vector/vector \
		--version "$(VECTOR_CHART_VERSION)" \
		--kube-context minikube \
		--namespace observability \
		--reset-values \
		-f "$(VECTOR_VALUES_FILE)" \
		--rollback-on-failure --wait --timeout 5m

deploy-victoriametrics:
	$(KUBECTL) apply -f k8s/observability/namespace.yaml
	$(HELM) upgrade --install vmsingle vm/victoria-metrics-single \
		--version "$(VM_CHART_VERSION)" \
		--kube-context minikube \
		--namespace observability \
		--reset-values \
		-f "$(VM_VALUES_DIR)/values.yaml" \
		--rollback-on-failure --wait --timeout 5m

deploy-grafana:
	$(KUBECTL) apply -f k8s/observability/namespace.yaml
	$(HELM) upgrade --install grafana grafana-community/grafana \
		--version "$(GF_CHART_VERSION)" \
		--kube-context minikube \
		--namespace observability \
		--reset-values \
		-f "$(GF_DIR)/values.yaml" \
		--set-file dashboards.fileserver.fileserver-logs.json="$(GF_DIR)/dashboards/fileserver-logs.json" \
		--set-file dashboards.fileserver.fileserver-slo.json="$(GF_DIR)/dashboards/fileserver.json" \
		--set-file dashboards.postgresql.postgresql-exporter.json="$(GF_DIR)/dashboards/postgresql-exporter.json" \
		--set-file dashboards.seaweedfs.seaweedfs.json="$(GF_DIR)/dashboards/seaweedfs.json" \
		--rollback-on-failure --wait --timeout 5m

deploy-alertmanager:
	$(KUBECTL) apply -f k8s/observability/namespace.yaml
	$(HELM) upgrade --install alertmanager prometheus-community/alertmanager \
		--version "$(AM_CHART_VERSION)" \
		--kube-context minikube \
		--namespace observability \
		--reset-values \
		-f "$(AM_VALUES_FILE)" \
		--rollback-on-failure --wait --timeout 5m

deploy-vmalert:
	$(KUBECTL) apply -f k8s/observability/namespace.yaml
	$(HELM) upgrade --install vmalert vm/victoria-metrics-alert \
		--version "$(VMA_CHART_VERSION)" \
		--kube-context minikube \
		--namespace observability \
		--reset-values \
		-f "$(VMA_VALUES_DIR)/values.yaml" \
		-f "$(VMA_VALUES_DIR)/rules.yaml" \
		--rollback-on-failure --wait --timeout 5m

# Apply workloads without rerunning setup or initialization Jobs
deploy:
	$(RENDER) k8s -- $(KUBECTL) | $(KUBECTL) apply -f -
	$(KUBECTL) -n fileserver rollout status deployment/fileserver-deployment --timeout=300s
	$(MAKE) -j1 deploy-victorialogs deploy-victoriametrics \
		deploy-vector deploy-grafana \
		deploy-alertmanager deploy-vmalert
