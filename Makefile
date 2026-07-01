# Deploy and run the build-and-gitops pipeline in the my-app OpenShift project.
#
# Required environment variables (export or put in .env):
#   GITHUB_USER      GitHub username for GitOps push
#   GITHUB_TOKEN     GitHub PAT with write access to my-app-gitops
#   QUAY_USERNAME    Quay username or robot account (e.g. csalinas+csalinasrobot)
#   QUAY_PASSWORD    Quay password or robot token
#
# Optional:
#   NAMESPACE        Target OpenShift project (default: my-app)
#   IMAGE            Container image repository without tag (default: quay.io/csalinas/my-app)
#
# Examples:
#   export GITHUB_USER=... GITHUB_TOKEN=... QUAY_USERNAME=... QUAY_PASSWORD=...
#   make all
#   make deploy run
#   make logs

-include .env
export

NAMESPACE ?= my-app
IMAGE ?= quay.io/csalinas/my-app

KUSTOMIZE_DIR := .
PIPELINERUN := pipelineruns/pipeline-run.yaml

.PHONY: all help check-env ensure-namespace ensure-sa fs-group secrets deploy run logs clean status

all: secrets deploy run

help:
	@echo "Targets:"
	@echo "  all       Create secrets, deploy Task/Pipeline, start PipelineRun"
	@echo "  secrets   Create or update git-credentials and docker-credentials"
	@echo "  deploy    Apply Task and Pipeline (kustomize)"
	@echo "  run       Start a new PipelineRun (requires deploy)"
	@echo "  logs      Follow logs for the most recent PipelineRun"
	@echo "  status    Show Task, Pipeline, secrets, and recent PipelineRuns"
	@echo "  clean     Delete PipelineRuns and workspace PVCs in $(NAMESPACE)"
	@echo ""
	@echo "Required env: GITHUB_USER GITHUB_TOKEN QUAY_USERNAME QUAY_PASSWORD"
	@echo "Optional env: NAMESPACE (default: $(NAMESPACE)) IMAGE (default: $(IMAGE))"

check-env:
	@test -n "$(GITHUB_USER)" || (echo "ERROR: GITHUB_USER is not set" && exit 1)
	@test -n "$(GITHUB_TOKEN)" || (echo "ERROR: GITHUB_TOKEN is not set" && exit 1)
	@test -n "$(QUAY_USERNAME)" || (echo "ERROR: QUAY_USERNAME is not set" && exit 1)
	@test -n "$(QUAY_PASSWORD)" || (echo "ERROR: QUAY_PASSWORD is not set" && exit 1)

ensure-namespace:
	@oc get namespace "$(NAMESPACE)" >/dev/null 2>&1 || oc new-project "$(NAMESPACE)"

ensure-sa: ensure-namespace
	@oc get sa pipeline -n "$(NAMESPACE)" >/dev/null 2>&1 || oc create sa pipeline -n "$(NAMESPACE)"

fs-group:
	@oc get namespace "$(NAMESPACE)" -o jsonpath='{.metadata.annotations.openshift\.io/sa\.scc\.supplemental-groups}' \
		| tr ',' '\n' | head -1 | cut -d/ -f1

secrets: check-env ensure-sa
	@echo "==> Creating/updating secrets in namespace $(NAMESPACE)"
	@tmp=$$(mktemp -d); \
	printf '%s\n' '[credential "https://github.com"]' 'helper = store' '' > "$$tmp/.gitconfig"; \
	printf 'https://%s:%s@github.com\n' "$(GITHUB_USER)" "$(GITHUB_TOKEN)" > "$$tmp/.git-credentials"; \
	oc create secret generic git-credentials -n "$(NAMESPACE)" \
		--from-file=".gitconfig=$$tmp/.gitconfig" \
		--from-file=".git-credentials=$$tmp/.git-credentials" \
		--dry-run=client -o yaml | oc apply -f -; \
	rm -rf "$$tmp"
	@oc create secret docker-registry docker-credentials -n "$(NAMESPACE)" \
		--docker-server=quay.io \
		--docker-username="$(QUAY_USERNAME)" \
		--docker-password="$(QUAY_PASSWORD)" \
		--dry-run=client -o yaml | oc apply -f -
	@oc secrets link pipeline git-credentials docker-credentials -n "$(NAMESPACE)"
	@echo "==> Secrets ready"

deploy: ensure-namespace
	@echo "==> Deploying Task and Pipeline to $(NAMESPACE)"
	@oc apply -k "$(KUSTOMIZE_DIR)" -n "$(NAMESPACE)"
	@echo "==> Deploy complete"

run: deploy
	@FS_GROUP=$$($(MAKE) --no-print-directory fs-group); \
	if [ -z "$$FS_GROUP" ]; then \
		echo "ERROR: Could not resolve fsGroup for namespace $(NAMESPACE)"; \
		exit 1; \
	fi; \
	echo "==> Starting PipelineRun in $(NAMESPACE) (fsGroup=$$FS_GROUP, image=$(IMAGE))"; \
	sed -e "s/__FS_GROUP__/$$FS_GROUP/g" -e "s|__IMAGE__|$(IMAGE)|g" "$(PIPELINERUN)" \
		| oc create -n "$(NAMESPACE)" -f -
	@echo "==> PipelineRun created. Run 'make logs' to follow."

logs:
	@tkn pipelinerun logs --last -f -n "$(NAMESPACE)"

status: ensure-namespace
	@echo "==> Namespace: $(NAMESPACE)"
	@echo "==> fsGroup: $$($(MAKE) --no-print-directory fs-group)"
	@oc get task gitops-change-image -n "$(NAMESPACE)" 2>/dev/null || echo "Task gitops-change-image: not found"
	@oc get pipeline build-and-gitops -n "$(NAMESPACE)" 2>/dev/null || echo "Pipeline build-and-gitops: not found"
	@oc get secret git-credentials docker-credentials -n "$(NAMESPACE)" 2>/dev/null || true
	@tkn pipelinerun list -n "$(NAMESPACE)" 2>/dev/null | tail -5 || true

clean: ensure-namespace
	@echo "==> Removing PipelineRuns and workspace PVCs in $(NAMESPACE)"
	@oc delete pipelinerun --all -n "$(NAMESPACE)" --ignore-not-found
	@oc delete pvc -l tekton.dev/pipelineRun -n "$(NAMESPACE)" --ignore-not-found
	@oc delete statefulset -l app.kubernetes.io/component=affinity-assistant -n "$(NAMESPACE)" --ignore-not-found
