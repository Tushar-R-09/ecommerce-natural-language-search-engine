# =============================================================================
# Natural Language Search Engine: Local (Kind) + Cloud (DigitalOcean DOKS)
#   make help            list targets
#   make local-up        full local stack on Kind
#   make cloud-up        full cloud stack on DOKS
# =============================================================================

SHELL := /bin/bash
.DEFAULT_GOAL := help

# ---- Common ------------------------------------------------------------------
IMAGE_NAME   ?= natural-language-search
IMAGE_TAG    ?= latest
LOCAL_IMAGE  := $(IMAGE_NAME):$(IMAGE_TAG)
K8S          := k8s

INFRA_MANIFESTS := $(K8S)/configmap.yaml $(K8S)/qdrant-pvc.yaml $(K8S)/qdrant-service.yaml \
                   $(K8S)/qdrant-statefulset.yaml $(K8S)/network-policy.yaml
APP_MANIFESTS   := $(K8S)/streamlit-service.yaml $(K8S)/streamlit-pdb.yaml $(K8S)/streamlit-hpa.yaml
ALL_MANIFESTS   := $(K8S)/streamlit-hpa.yaml $(K8S)/streamlit-pdb.yaml $(K8S)/streamlit-service.yaml \
                   $(K8S)/streamlit-deployment.yaml $(K8S)/indexing-job.yaml $(K8S)/network-policy.yaml \
                   $(K8S)/qdrant-statefulset.yaml $(K8S)/qdrant-service.yaml $(K8S)/qdrant-pvc.yaml \
                   $(K8S)/configmap.yaml
METRICS_SERVER  := https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml

# ---- Local (Kind) ------------------------------------------------------------
KIND_CLUSTER ?= semantic-search
KIND_CTX     := kind-$(KIND_CLUSTER)
KL           := kubectl --context $(KIND_CTX)

# ---- Cloud (DOKS) ------------------------------------------------------------
DO_CLUSTER   ?= nl-search
DO_REGION    ?= blr1
DO_NODE_POOL ?= name=pool-main;size=s-2vcpu-4gb;count=2;auto-scale=true;min-nodes=2;max-nodes=3
DO_CTX       := do-$(DO_REGION)-$(DO_CLUSTER)
KC           := kubectl --context $(DO_CTX)
GHCR_USER    ?= tushar-r-09
GHCR_IMAGE   ?= ghcr.io/tushar-r-09/ecommerce-natural-language-search-engine
CLOUD_TAG    ?= latest
CLOUD_IMAGE  := $(GHCR_IMAGE):$(CLOUD_TAG)

# Loads .env (GHCR_PULL_TOKEN, DIGITALOCEAN_ACCESS_TOKEN) into a recipe's shell
LOAD_ENV := set -a; [ -f .env ] && . ./.env; set +a

.PHONY: help build \
        local-up local-cluster local-load local-infra local-app local-index local-ui local-status local-clean local-down \
        cloud-up cloud-cluster cloud-kubeconfig cloud-metrics cloud-secret cloud-infra cloud-app cloud-push cloud-ci \
        cloud-index cloud-ui cloud-status cloud-clean cloud-down

help: ## Show this help
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z_-]+:.*## / {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2} /^## / {printf "\n\033[1m%s\033[0m\n", substr($$0, 4)}' $(MAKEFILE_LIST)

## Common
build: ## Build the Docker image locally
	docker build -t $(LOCAL_IMAGE) .

## Local (Kind)
local-up: local-cluster build local-load local-infra local-app local-index ## Create Kind cluster, build, deploy, index
	@echo "Done. Run 'make local-ui' and open http://localhost:8501"

local-cluster: ## Create Kind cluster (skips if it exists)
	@kind get clusters | grep -qx $(KIND_CLUSTER) || sed "s|__DATA_DIR__|$(CURDIR)/data|" $(K8S)/kind-config.yaml | kind create cluster --name $(KIND_CLUSTER) --config -
	$(KL) cluster-info
	$(KL) apply -f $(METRICS_SERVER)
	@# Kind kubelets use self-signed certs; metrics-server needs this flag to scrape them
	$(KL) -n kube-system patch deployment metrics-server --type=json \
	  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' || true

local-load: ## Sideload the local image into Kind
	kind load docker-image $(LOCAL_IMAGE) --name $(KIND_CLUSTER)

local-infra: ## Deploy ConfigMap, Qdrant, NetworkPolicy
	@for f in $(INFRA_MANIFESTS); do $(KL) apply -f $$f; done
	$(KL) rollout status statefulset/qdrant --timeout=180s

local-app: ## Deploy Streamlit (service, deployment, PDB, HPA)
	sed "s|image: natural-language-search:latest|image: $(LOCAL_IMAGE)|" $(K8S)/streamlit-deployment.yaml | $(KL) apply -f -
	@for f in $(APP_MANIFESTS); do $(KL) apply -f $$f; done
	$(KL) rollout restart deployment/streamlit
	$(KL) rollout status deployment/streamlit --timeout=600s

local-index: ## Run the in-cluster indexing Job (re-runs if it exists)
	$(KL) delete job qdrant-indexing --ignore-not-found
	sed "s|image: natural-language-search:latest|image: $(LOCAL_IMAGE)|" $(K8S)/indexing-job.yaml | $(KL) apply -f -
	$(KL) wait --for=condition=complete job/qdrant-indexing --timeout=3600s
	$(KL) logs job/qdrant-indexing --tail=20

local-ui: ## Port-forward Streamlit to http://localhost:8501
	$(KL) port-forward svc/streamlit 8501:8501

local-status: ## Show local cluster resources
	$(KL) get all,pvc,configmap,networkpolicy,hpa,pdb

local-clean: ## Delete app resources (keeps cluster; deletes vectors)
	$(KL) delete $(addprefix -f ,$(ALL_MANIFESTS)) --ignore-not-found

local-down: ## Delete the Kind cluster
	kind delete cluster --name $(KIND_CLUSTER)

## Cloud (DigitalOcean DOKS)
cloud-up: cloud-cluster cloud-metrics cloud-secret cloud-infra cloud-app cloud-index ## Create DOKS cluster, deploy, index
	@echo "Done. Run 'make cloud-ui' and open http://localhost:8501"

cloud-cluster: ## Create DOKS cluster (skips if it exists)
	@doctl kubernetes cluster get $(DO_CLUSTER) >/dev/null 2>&1 || \
	  doctl kubernetes cluster create $(DO_CLUSTER) --region $(DO_REGION) --node-pool "$(DO_NODE_POOL)"
	$(MAKE) cloud-kubeconfig

cloud-kubeconfig: ## Save DOKS kubeconfig/context locally
	doctl kubernetes cluster kubeconfig save $(DO_CLUSTER)
	$(KC) get nodes

cloud-metrics: ## Install metrics-server (needed by HPA)
	$(KC) apply -f $(METRICS_SERVER)
	$(KC) -n kube-system rollout status deployment/metrics-server --timeout=180s

cloud-secret: ## Create/refresh GHCR pull secret from GHCR_PULL_TOKEN in .env
	@$(LOAD_ENV); \
	  [ -n "$$GHCR_PULL_TOKEN" ] || { echo "GHCR_PULL_TOKEN not set (.env or env)"; exit 1; }; \
	  $(KC) create secret docker-registry ghcr-pull --docker-server=ghcr.io \
	    --docker-username=$(GHCR_USER) --docker-password="$$GHCR_PULL_TOKEN" \
	    --dry-run=client -o yaml | $(KC) apply -f -

cloud-infra: ## Deploy ConfigMap, Qdrant, NetworkPolicy
	@for f in $(INFRA_MANIFESTS); do $(KC) apply -f $$f; done
	$(KC) rollout status statefulset/qdrant --timeout=180s

cloud-app: ## Deploy Streamlit with CLOUD_IMAGE (default: GHCR :latest)
	sed "s|image: natural-language-search:latest|image: $(CLOUD_IMAGE)|" $(K8S)/streamlit-deployment.yaml | $(KC) apply -f -
	@for f in $(APP_MANIFESTS); do $(KC) apply -f $$f; done
	$(KC) rollout restart deployment/streamlit
	$(KC) rollout status deployment/streamlit --timeout=900s

cloud-push: ## Build linux/amd64 image locally and push to GHCR (needs 'docker login ghcr.io')
	docker buildx build --platform linux/amd64 -t $(CLOUD_IMAGE) --push .

cloud-ci: ## Trigger the GitHub Actions CI/CD deploy instead and watch it
	gh workflow run ci-cd.yaml --ref main
	sleep 5; gh run watch $$(gh run list --workflow=ci-cd.yaml --limit 1 --json databaseId -q '.[0].databaseId')

cloud-index: ## Index from this machine via a self-healing Qdrant port-forward
	@set -e; \
	  ( while true; do $(KC) port-forward svc/qdrant 6333:6333 >/dev/null 2>&1; sleep 1; done ) & PF=$$!; \
	  trap 'kill $$PF 2>/dev/null; pkill -f "port-forward svc/qdrant 6333:6333" || true' EXIT; \
	  sleep 3; \
	  QDRANT_HOST=localhost QDRANT_PORT=6333 uv run python scripts/02_create_quadrant_index.py; \
	  curl -s localhost:6333/collections/semantic_search | grep -o '"points_count":[0-9]*'

cloud-ui: ## Port-forward Streamlit to http://localhost:8501
	$(KC) port-forward svc/streamlit 8501:8501

cloud-status: ## Show cloud cluster resources
	$(KC) get all,pvc,configmap,networkpolicy,hpa,pdb

cloud-clean: ## Delete app resources (keeps cluster; deletes vectors + volume)
	$(KC) delete $(addprefix -f ,$(ALL_MANIFESTS)) --ignore-not-found

cloud-down: ## Delete DOKS cluster incl. volumes and load balancers (stops billing)
	@read -p "Delete DOKS cluster '$(DO_CLUSTER)' and its volumes? [y/N] " a && [ "$$a" = y ]
	doctl kubernetes cluster delete $(DO_CLUSTER) --dangerous --force
	@# Droplets and volumes are deleted asynchronously (volume only after its droplet): wait up to 5 min
	@for i in $$(seq 1 30); do \
	  d=$$(doctl compute droplet list --no-header --format ID | wc -l | tr -d ' '); \
	  v=$$(doctl compute volume list --no-header --format ID | wc -l | tr -d ' '); \
	  echo "waiting for cleanup: droplets=$$d volumes=$$v"; \
	  [ "$$d" = 0 ] && [ "$$v" = 0 ] && break; sleep 10; \
	done
	doctl kubernetes cluster list; doctl compute volume list; doctl compute load-balancer list
