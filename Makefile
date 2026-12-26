SHELL      := /usr/bin/env bash
ROOT       := $(shell pwd)
INFRA      := $(ROOT)/stacks/01-infra
RANCHER    := $(ROOT)/stacks/02-rancher
RKE2_ROOT  := $(ROOT)/stacks/03-rke2-clusters/clusters
RKE2_TEMPLATE := $(ROOT)/stacks/03-rke2-clusters/_template
RKE2_CLUSTER_DIR := $(RKE2_ROOT)/$(CLUSTER)
RKE2_KUBECONFIG_FILE := $(RKE2_CLUSTER_DIR)/kubeconfig.yaml
VTAFARM_PLATFORM_ROOT := $(ROOT)/stacks/04-vtafarm-platform/clusters
VTAFARM_PLATFORM_TEMPLATE := $(ROOT)/stacks/04-vtafarm-platform/_template
VTAFARM_PLATFORM_CLUSTER_DIR := $(VTAFARM_PLATFORM_ROOT)/$(CLUSTER)
VTAFARM_APP_ROOT := $(ROOT)/stacks/05-vtafarm-app/clusters
VTAFARM_APP_TEMPLATE := $(ROOT)/stacks/05-vtafarm-app/_template
VTAFARM_APP_CLUSTER_DIR := $(VTAFARM_APP_ROOT)/$(CLUSTER)
VTAFARM_PLATFORM_MODULE := $(ROOT)/modules/vtafarm-platform
VTAFARM_OBSERVABILITY_ROOT := $(ROOT)/stacks/06-vtafarm-observability/clusters
VTAFARM_OBSERVABILITY_TEMPLATE := $(ROOT)/stacks/06-vtafarm-observability/_template
VTAFARM_OBSERVABILITY_CLUSTER_DIR := $(VTAFARM_OBSERVABILITY_ROOT)/$(CLUSTER)
VTAFARM_OBSERVABILITY_MODULE := $(ROOT)/modules/vtafarm-observability
KUBECONFIG_FILE := $(INFRA)/kubeconfig.yaml

export KUBECONFIG := $(KUBECONFIG_FILE)

# .env carries the state bucket and the S3 credentials. It is the one file a
# new operator receives out of band; see docs/remote-state.md.
-include .env
TF_PREFIX ?= opentofu
export TF_STATE_BUCKET TF_PREFIX
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION AWS_ENDPOINT_URL_S3

# backend.tf holds no site-specific value, so all three arrive at init time.
# $(1) is the stack's path below $(TF_PREFIX)/tfstate.
backend_config = -backend-config="bucket=$(TF_STATE_BUCKET)" \
                 -backend-config="region=$(AWS_REGION)" \
                 -backend-config="key=$(TF_PREFIX)/tfstate/$(1)/terraform.tfstate"

.DEFAULT_GOAL := help

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
	  | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-32s\033[0m %s\n", $$1, $$2}'

# --- shared state and shared tfvars ----------------------------------------

.PHONY: check-state-env
check-state-env:
	@test -n "$(TF_STATE_BUCKET)" || { \
	  echo "TF_STATE_BUCKET is not set - copy .env.example to .env and fill it in" >&2; \
	  exit 2; \
	}
	@test -n "$(AWS_ACCESS_KEY_ID)" || { \
	  echo "AWS_ACCESS_KEY_ID is not set - copy .env.example to .env and fill it in" >&2; \
	  exit 2; \
	}

.PHONY: state-bucket-setup
state-bucket-setup: check-state-env ## One-time: versioning + retention on the state bucket
	@bash $(ROOT)/scripts/state-bucket-setup.sh

.PHONY: tfvars-pull
tfvars-pull: check-state-env ## Download changed terraform.tfvars after confirmation
	@bash $(ROOT)/scripts/tfvars-sync.sh pull

.PHONY: tfvars-push
tfvars-push: check-state-env ## Upload changed terraform.tfvars after confirmation
	@bash $(ROOT)/scripts/tfvars-sync.sh push

.PHONY: tfvars-diff
tfvars-diff: check-state-env ## Name the tfvars variables that differ from the bucket
	@bash $(ROOT)/scripts/tfvars-sync.sh diff

# The stack path is the key below $(TF_PREFIX)/tfstate; stacks 03 to 06 keep one
# per cluster, so CLUSTER completes it.
state_path = $(if $(CLUSTER),$(STACK)/$(CLUSTER),$(STACK))

.PHONY: state-versions
state-versions: check-state-env ## List a stack's saved state versions (STACK=01-infra [CLUSTER=name])
	@bash $(ROOT)/scripts/state-restore.sh list "$(state_path)"

.PHONY: state-restore
state-restore: check-state-env ## Push an older state version back (STACK=… [CLUSTER=…] VERSION=…)
	@bash $(ROOT)/scripts/state-restore.sh restore "$(state_path)" "$(VERSION)"

# --- stack 01: infrastructure + k3s ----------------------------------------

.PHONY: lint
lint: ## Check OpenTofu formatting and Markdown style
	tofu -chdir=$(INFRA) fmt -recursive -check
	tofu -chdir=$(RANCHER) fmt -recursive -check
	tofu -chdir=$(ROOT)/modules/rke2-custom-cluster fmt -recursive -check
	tofu -chdir=$(VTAFARM_PLATFORM_MODULE) fmt -recursive -check
	tofu -chdir=$(ROOT)/modules/vtafarm-app fmt -recursive -check
	tofu -chdir=$(VTAFARM_OBSERVABILITY_MODULE) fmt -recursive -check
	tofu -chdir=$(RKE2_TEMPLATE) fmt -recursive -check
	tofu -chdir=$(VTAFARM_PLATFORM_TEMPLATE) fmt -recursive -check
	tofu -chdir=$(VTAFARM_APP_TEMPLATE) fmt -recursive -check
	tofu -chdir=$(VTAFARM_OBSERVABILITY_TEMPLATE) fmt -recursive -check
	tofu -chdir=$(INFRA) validate
	tofu -chdir=$(RANCHER) validate
	tofu -chdir=$(RKE2_TEMPLATE) validate
	tofu -chdir=$(VTAFARM_PLATFORM_TEMPLATE) validate
	tofu -chdir=$(VTAFARM_APP_TEMPLATE) validate
	tofu -chdir=$(VTAFARM_OBSERVABILITY_TEMPLATE) validate
	tofu -chdir=$(ROOT)/modules/rke2-custom-cluster test
	tofu -chdir=$(VTAFARM_PLATFORM_MODULE) test
	tofu -chdir=$(ROOT)/modules/vtafarm-app test
	tofu -chdir=$(VTAFARM_OBSERVABILITY_MODULE) test
	$(MAKE) test-tfvars-sync
	$(MAKE) test-kubeconfig
	$(MAKE) test-retired-nodes
	$(MAKE) test-vault-pki
	$(MAKE) test-vault-volume-replicas
	$(MAKE) test-maintenance-check
	$(MAKE) test-storage-maintenance
	$(MAKE) test-vta-resource-pressure
	markdownlint-cli2

.PHONY: test-tfvars-sync
test-tfvars-sync: ## Test selective tfvars push and pull without bucket access
	bash scripts/tests/tfvars-sync.sh

.PHONY: test-kubeconfig
test-kubeconfig: ## Test kubeconfig renewal and safe merging without cluster access
	bash scripts/tests/kubeconfig.sh

.PHONY: test-retired-nodes test-vault-pki test-vta-resource-pressure
test-retired-nodes: ## Test Rancher and Longhorn node retirement without cluster access
	bash scripts/tests/retired-nodes.sh
	bash scripts/tests/rke2-apply.sh

test-vault-pki: ## Test the internal Vault certificate and trust-bundle chart
	bash scripts/tests/vault-pki.sh

.PHONY: test-vault-volume-replicas
test-vault-volume-replicas: ## Verify per-volume Longhorn replica changes offline
	bash scripts/tests/vault-volume-replicas.sh

.PHONY: test-maintenance-check
test-maintenance-check: ## Test post-maintenance checks without cluster access
	bash scripts/tests/maintenance-check.sh

.PHONY: test-storage-maintenance
test-storage-maintenance: ## Test storage policies and rolling upgrades without cluster access
	bash scripts/tests/storage-maintenance.sh

test-vta-resource-pressure: ## Test safe VTA pressure planning without cluster access
	bash scripts/tests/vta-resource-pressure.sh

.PHONY: fmt
fmt: ## Auto-format OpenTofu and Markdown in place
	tofu -chdir=$(INFRA) fmt -recursive
	tofu -chdir=$(RANCHER) fmt -recursive
	tofu -chdir=$(ROOT)/modules/rke2-custom-cluster fmt -recursive
	tofu -chdir=$(VTAFARM_PLATFORM_MODULE) fmt -recursive
	tofu -chdir=$(ROOT)/modules/vtafarm-app fmt -recursive
	tofu -chdir=$(VTAFARM_OBSERVABILITY_MODULE) fmt -recursive
	tofu -chdir=$(RKE2_TEMPLATE) fmt -recursive
	tofu -chdir=$(VTAFARM_PLATFORM_TEMPLATE) fmt -recursive
	tofu -chdir=$(VTAFARM_APP_TEMPLATE) fmt -recursive
	tofu -chdir=$(VTAFARM_OBSERVABILITY_TEMPLATE) fmt -recursive
	markdownlint-cli2 --fix

.PHONY: init
init: check-state-env ## Download providers for all stacks and module tests
	tofu -chdir=$(INFRA) init $(call backend_config,01-infra)
	tofu -chdir=$(RANCHER) init $(call backend_config,02-rancher)
	tofu -chdir=$(RKE2_TEMPLATE) init -backend=false
	tofu -chdir=$(VTAFARM_PLATFORM_TEMPLATE) init -backend=false
	tofu -chdir=$(VTAFARM_APP_TEMPLATE) init -backend=false
	tofu -chdir=$(VTAFARM_OBSERVABILITY_TEMPLATE) init -backend=false
	tofu -chdir=$(ROOT)/modules/rke2-custom-cluster init -backend=false
	tofu -chdir=$(VTAFARM_PLATFORM_MODULE) init -backend=false
	tofu -chdir=$(ROOT)/modules/vtafarm-app init -backend=false
	tofu -chdir=$(VTAFARM_OBSERVABILITY_MODULE) init -backend=false

.PHONY: plan
plan: ## Show what stack 01 would change
	tofu -chdir=$(INFRA) plan

.PHONY: apply
apply: ## Create/update the cluster (stack 01)
	tofu -chdir=$(INFRA) apply

.PHONY: kubeconfig
kubeconfig: ## Re-fetch the kubeconfig from the first server
	tofu -chdir=$(INFRA) apply -replace=null_resource.kubeconfig -auto-approve

.PHONY: kubeconfig-merge
kubeconfig-merge: ## Merge the cluster into ~/.kube/config so you can switch contexts
	@bash $(ROOT)/scripts/merge-kubeconfig.sh $(KUBECONFIG_FILE)

.PHONY: kubeconfig-delete
kubeconfig-delete: ## Delete context from ~/.kube/config (CLUSTER=name for RKE2)
	@if [[ -n "$(CLUSTER)" ]]; then \
		bash $(ROOT)/scripts/delete-kube-context.sh --context "$(CLUSTER)"; \
	else \
		bash $(ROOT)/scripts/delete-kube-context.sh $(KUBECONFIG_FILE); \
	fi

.PHONY: outputs
outputs: ## Print stack 01 outputs (LB IPs, node IPs, DNS records)
	tofu -chdir=$(INFRA) output

.PHONY: token
token: ## Print the k3s join/encryption token - store this somewhere safe
	@tofu -chdir=$(INFRA) output -raw k3s_token; echo

# --- stack 02: Rancher on the management cluster ---------------------------

.PHONY: plan-rancher
plan-rancher: ## Show what stack 02 would change on the management cluster
	tofu -chdir=$(RANCHER) plan

.PHONY: apply-rancher
apply-rancher: ## Install/upgrade Rancher, cert-manager, backups and the upgrade controller
	tofu -chdir=$(RANCHER) apply

.PHONY: destroy-rancher
destroy-rancher: ## Destroy stack 02 only; keep stack 01 and RKE2 infrastructure
	tofu -chdir=$(RANCHER) destroy

.PHONY: rancher-password
rancher-password: ## Print the Rancher bootstrap password
	@tofu -chdir=$(RANCHER) output -raw rancher_bootstrap_password; echo

# --- stack 03: Rancher-provisioned downstream RKE2 clusters ---------------

.PHONY: new-rke2-cluster
new-rke2-cluster: ## Scaffold an independent RKE2 root (CLUSTER=name)
	@bash $(ROOT)/scripts/new-rke2-cluster.sh "$(CLUSTER)"

.PHONY: check-rke2-cluster
check-rke2-cluster:
	@if [[ ! "$(CLUSTER)" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$$ ]]; then \
	  echo "set a DNS-safe cluster name, for example: make plan-rke2 CLUSTER=production" >&2; \
	  exit 2; \
	fi
	@test -d "$(RKE2_CLUSTER_DIR)" || { \
	  echo "cluster root does not exist: $(RKE2_CLUSTER_DIR)" >&2; \
	  echo "create it with: make new-rke2-cluster CLUSTER=$(CLUSTER)" >&2; \
	  exit 2; \
	}

.PHONY: init-rke2
init-rke2: check-rke2-cluster check-state-env ## Initialize one RKE2 cluster (CLUSTER=name)
	tofu -chdir=$(RKE2_CLUSTER_DIR) init $(call backend_config,03-rke2-clusters/$(CLUSTER))

.PHONY: plan-rke2
plan-rke2: check-rke2-cluster ## Plan one RKE2 cluster (CLUSTER=name)
	tofu -chdir=$(RKE2_CLUSTER_DIR) plan

.PHONY: apply-rke2
apply-rke2: check-rke2-cluster ## Apply one RKE2 cluster (CLUSTER=name)
	@bash $(ROOT)/scripts/rke2-apply.sh "$(RKE2_CLUSTER_DIR)"

.PHONY: refresh-rke2
refresh-rke2: check-rke2-cluster ## Re-read one RKE2 cluster's state from Rancher (CLUSTER=name)
	tofu -chdir=$(RKE2_CLUSTER_DIR) apply -refresh-only

.PHONY: outputs-rke2
outputs-rke2: check-rke2-cluster ## Print one RKE2 cluster's outputs (CLUSTER=name)
	tofu -chdir=$(RKE2_CLUSTER_DIR) output

.PHONY: kubeconfig-rke2
kubeconfig-rke2: check-rke2-cluster ## Validate the local RKE2 kubeconfig (initially read from state)
	@bash $(ROOT)/scripts/write-rke2-kubeconfig.sh "$(RKE2_CLUSTER_DIR)" "$(RKE2_KUBECONFIG_FILE)"

# TTL is in seconds; zero uses Rancher's configured kubeconfig lifetime.
TTL ?= 0
AUTH_WAIT ?= 60

.PHONY: kubeconfig-check-rke2
kubeconfig-check-rke2: check-rke2-cluster ## Check local token scope, expiry and direct get nodes
	@bash $(ROOT)/scripts/rke2-kubeconfig.sh check "$(RKE2_CLUSTER_DIR)" "$(RKE2_KUBECONFIG_FILE)"

.PHONY: kubeconfig-renew-rke2
kubeconfig-renew-rke2: check-rke2-cluster ## Request and validate a new kubeconfig before replacing the local file
	@bash $(ROOT)/scripts/rke2-kubeconfig.sh renew "$(RKE2_CLUSTER_DIR)" "$(RKE2_KUBECONFIG_FILE)" "$(TTL)" "$(AUTH_WAIT)"

.PHONY: kubeconfig-test-rke2
kubeconfig-test-rke2: check-rke2-cluster ## Test a fresh short-lived token and then delete it; keep existing files
	@bash $(ROOT)/scripts/rke2-kubeconfig.sh test "$(RKE2_CLUSTER_DIR)" "$(RKE2_KUBECONFIG_FILE)" "$(if $(filter 0,$(TTL)),600,$(TTL))" "$(AUTH_WAIT)"

.PHONY: kubeconfig-merge-rke2
kubeconfig-merge-rke2: kubeconfig-rke2 ## Merge one RKE2 kubeconfig into ~/.kube/config
	@bash $(ROOT)/scripts/merge-kubeconfig.sh $(RKE2_KUBECONFIG_FILE)

.PHONY: destroy-rke2
destroy-rke2: check-rke2-cluster ## Destroy one RKE2 cluster only (CLUSTER=name)
	tofu -chdir=$(RKE2_CLUSTER_DIR) destroy
	@$(MAKE) --no-print-directory drop-vtafarm-platform-state CLUSTER=$(CLUSTER)
	@$(MAKE) --no-print-directory drop-vtafarm-app-state CLUSTER=$(CLUSTER)
	@$(MAKE) --no-print-directory drop-vtafarm-observability-state CLUSTER=$(CLUSTER)

# Everything stacks 04 through 06 own lives inside the RKE2 cluster, so
# destroying that cluster removes it. Their state files must still go, or the
# next apply would refresh against a cluster that no longer exists - the same
# reasoning as stack 02 at the bottom of this file.
.PHONY: drop-vtafarm-platform-state
drop-vtafarm-platform-state: check-state-env
	@bash $(ROOT)/scripts/drop-state.sh "04-vtafarm-platform/$(CLUSTER)"

.PHONY: drop-vtafarm-app-state
drop-vtafarm-app-state: check-state-env
	@bash $(ROOT)/scripts/drop-state.sh "05-vtafarm-app/$(CLUSTER)"

.PHONY: drop-vtafarm-observability-state
drop-vtafarm-observability-state: check-state-env
	@bash $(ROOT)/scripts/drop-state.sh "06-vtafarm-observability/$(CLUSTER)"

.PHONY: destroy-all-rke2
destroy-all-rke2: ## Destroy every generated RKE2 cluster before Rancher
	@set -euo pipefail; \
	shopt -s nullglob; \
	found_cluster=false; \
	for cluster_dir in "$(RKE2_ROOT)"/*; do \
		[[ -d "$$cluster_dir" ]] || continue; \
		found_cluster=true; \
		echo "==> destroying RKE2 cluster $${cluster_dir##*/}"; \
		tofu -chdir="$$cluster_dir" destroy; \
		$(MAKE) --no-print-directory drop-vtafarm-platform-state CLUSTER="$${cluster_dir##*/}"; \
		$(MAKE) --no-print-directory drop-vtafarm-app-state CLUSTER="$${cluster_dir##*/}"; \
		$(MAKE) --no-print-directory drop-vtafarm-observability-state CLUSTER="$${cluster_dir##*/}"; \
	done; \
	if [[ "$$found_cluster" == false ]]; then \
		echo "==> no generated RKE2 cluster roots found under $(RKE2_ROOT)"; \
	fi

# --- stack 04: the vtafarm platform on a downstream RKE2 cluster -----------

# Stack 04 only reaches the cluster through Rancher's proxy, which rate-limits.
# Concurrent helm_release discovery bursts come back 429, so serialize them.
VTAFARM_PLATFORM_PARALLELISM := 1

.PHONY: new-vtafarm-platform
new-vtafarm-platform: ## Scaffold the platform root for an RKE2 cluster (CLUSTER=name)
	@bash $(ROOT)/scripts/new-vtafarm-platform.sh "$(CLUSTER)"

.PHONY: check-vtafarm-platform
check-vtafarm-platform:
	@if [[ ! "$(CLUSTER)" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$$ ]]; then \
	  echo "set a DNS-safe cluster name, for example: make apply-vtafarm-platform CLUSTER=production" >&2; \
	  exit 2; \
	fi
	@test -d "$(VTAFARM_PLATFORM_CLUSTER_DIR)" || { \
	  echo "platform root does not exist: $(VTAFARM_PLATFORM_CLUSTER_DIR)" >&2; \
	  echo "create it with: make new-vtafarm-platform CLUSTER=$(CLUSTER)" >&2; \
	  exit 2; \
	}
	@test -s "$(RKE2_KUBECONFIG_FILE)" || { \
	  echo "no kubeconfig for $(CLUSTER) at $(RKE2_KUBECONFIG_FILE)" >&2; \
	  echo "write it with: make kubeconfig-rke2 CLUSTER=$(CLUSTER)" >&2; \
	  exit 2; \
	}

.PHONY: init-vtafarm-platform
init-vtafarm-platform: check-vtafarm-platform check-state-env ## Initialize one platform root (CLUSTER=name)
	tofu -chdir=$(VTAFARM_PLATFORM_CLUSTER_DIR) init $(call backend_config,04-vtafarm-platform/$(CLUSTER))

.PHONY: plan-vtafarm-platform
plan-vtafarm-platform: check-vtafarm-platform ## Plan the downstream cluster's platform (CLUSTER=name)
	tofu -chdir=$(VTAFARM_PLATFORM_CLUSTER_DIR) plan -parallelism=$(VTAFARM_PLATFORM_PARALLELISM)

.PHONY: apply-vtafarm-platform
apply-vtafarm-platform: check-vtafarm-platform ## Install cert-manager, Longhorn and Vault downstream (CLUSTER=name)
	tofu -chdir=$(VTAFARM_PLATFORM_CLUSTER_DIR) apply -parallelism=$(VTAFARM_PLATFORM_PARALLELISM)

.PHONY: outputs-vtafarm-platform
outputs-vtafarm-platform: check-vtafarm-platform ## Print one platform root's outputs (CLUSTER=name)
	tofu -chdir=$(VTAFARM_PLATFORM_CLUSTER_DIR) output

.PHONY: destroy-vtafarm-platform
destroy-vtafarm-platform: check-vtafarm-platform ## Destroy stack 04 only; keep the RKE2 cluster (CLUSTER=name)
	tofu -chdir=$(VTAFARM_PLATFORM_CLUSTER_DIR) destroy -parallelism=$(VTAFARM_PLATFORM_PARALLELISM)

.PHONY: new-vtafarm-app
new-vtafarm-app: ## Scaffold the app root for an RKE2 cluster (CLUSTER=name)
	@bash $(ROOT)/scripts/new-vtafarm-app.sh "$(CLUSTER)"

.PHONY: check-vtafarm-app
check-vtafarm-app:
	@if [[ ! "$(CLUSTER)" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$$ ]]; then \
	  echo "set a DNS-safe cluster name, for example: make apply-vtafarm-app CLUSTER=production" >&2; \
	  exit 2; \
	fi
	@test -d "$(VTAFARM_APP_CLUSTER_DIR)" || { \
	  echo "app root does not exist: $(VTAFARM_APP_CLUSTER_DIR)" >&2; \
	  echo "create it with: make new-vtafarm-app CLUSTER=$(CLUSTER)" >&2; \
	  exit 2; \
	}
	@test -s "$(RKE2_KUBECONFIG_FILE)" || { \
	  echo "no kubeconfig for $(CLUSTER) at $(RKE2_KUBECONFIG_FILE)" >&2; \
	  echo "write it with: make kubeconfig-rke2 CLUSTER=$(CLUSTER)" >&2; \
	  exit 2; \
	}

.PHONY: init-vtafarm-app
init-vtafarm-app: check-vtafarm-app check-state-env ## Initialize one app root (CLUSTER=name)
	tofu -chdir=$(VTAFARM_APP_CLUSTER_DIR) init $(call backend_config,05-vtafarm-app/$(CLUSTER))

.PHONY: plan-vtafarm-app
plan-vtafarm-app: check-vtafarm-app ## Plan the frontend and API releases (CLUSTER=name)
	tofu -chdir=$(VTAFARM_APP_CLUSTER_DIR) plan

.PHONY: apply-vtafarm-app
apply-vtafarm-app: check-vtafarm-app ## Install the frontend and the API (CLUSTER=name)
	tofu -chdir=$(VTAFARM_APP_CLUSTER_DIR) apply

.PHONY: outputs-vtafarm-app
outputs-vtafarm-app: check-vtafarm-app ## Print the URLs and the DNS records to create (CLUSTER=name)
	tofu -chdir=$(VTAFARM_APP_CLUSTER_DIR) output

# The database password is prevent_destroy: the retained volume is useless
# without it, so the teardown has to leave that secret behind.
.PHONY: destroy-vtafarm-app
destroy-vtafarm-app: check-vtafarm-app ## Remove both releases; the database volume and its password survive (CLUSTER=name)
	tofu -chdir=$(VTAFARM_APP_CLUSTER_DIR) destroy -exclude=module.app.kubernetes_secret_v1.postgres

# --- stack 06: optional observability on a downstream RKE2 cluster ---------

.PHONY: new-vtafarm-observability
new-vtafarm-observability: ## Scaffold an optional observability root (CLUSTER=name)
	@bash $(ROOT)/scripts/new-vtafarm-observability.sh "$(CLUSTER)"

.PHONY: check-vtafarm-observability
check-vtafarm-observability:
	@if [[ ! "$(CLUSTER)" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$$ ]]; then \
	  echo "set a DNS-safe cluster name, for example: make apply-vtafarm-observability CLUSTER=production" >&2; \
	  exit 2; \
	fi
	@test -d "$(VTAFARM_OBSERVABILITY_CLUSTER_DIR)" || { \
	  echo "observability root does not exist: $(VTAFARM_OBSERVABILITY_CLUSTER_DIR)" >&2; \
	  echo "create it with: make new-vtafarm-observability CLUSTER=$(CLUSTER)" >&2; \
	  exit 2; \
	}
	@test -s "$(RKE2_KUBECONFIG_FILE)" || { \
	  echo "no kubeconfig for $(CLUSTER) at $(RKE2_KUBECONFIG_FILE)" >&2; \
	  echo "write it with: make kubeconfig-rke2 CLUSTER=$(CLUSTER)" >&2; \
	  exit 2; \
	}

.PHONY: init-vtafarm-observability
init-vtafarm-observability: check-vtafarm-observability check-state-env ## Initialize one observability root (CLUSTER=name)
	tofu -chdir=$(VTAFARM_OBSERVABILITY_CLUSTER_DIR) init $(call backend_config,06-vtafarm-observability/$(CLUSTER))

.PHONY: plan-vtafarm-observability
plan-vtafarm-observability: check-vtafarm-observability ## Plan optional metrics and logging observability (CLUSTER=name)
	tofu -chdir=$(VTAFARM_OBSERVABILITY_CLUSTER_DIR) plan

.PHONY: apply-vtafarm-observability
apply-vtafarm-observability: check-vtafarm-observability ## Install or upgrade optional metrics and logging observability (CLUSTER=name)
	tofu -chdir=$(VTAFARM_OBSERVABILITY_CLUSTER_DIR) apply

.PHONY: outputs-vtafarm-observability
outputs-vtafarm-observability: check-vtafarm-observability ## Print private metrics and Grafana service URLs (CLUSTER=name)
	tofu -chdir=$(VTAFARM_OBSERVABILITY_CLUSTER_DIR) output

.PHONY: destroy-vtafarm-observability
destroy-vtafarm-observability: check-vtafarm-observability ## Remove observability; retained Hetzner Volumes survive (CLUSTER=name)
	tofu -chdir=$(VTAFARM_OBSERVABILITY_CLUSTER_DIR) destroy

.PHONY: observability-status
observability-status: check-vtafarm-observability ## Show metrics and logging health and storage (CLUSTER=name)
	@export KUBECONFIG=$(RKE2_KUBECONFIG_FILE); \
	namespace="$$(tofu -chdir=$(VTAFARM_OBSERVABILITY_CLUSTER_DIR) output -raw monitoring_namespace)"; \
	echo "== monitoring pods =="; kubectl -n "$$namespace" get pods; \
	echo; echo "== monitoring PVCs =="; kubectl -n "$$namespace" get pvc; \
	echo; echo "== metrics resources =="; \
	kubectl -n "$$namespace" get prometheus,alertmanager,prometheusrule,servicemonitor,podmonitor

# Both Vaults come up sealed, and unsealing needs keys that must never reach
# OpenTofu state - so init and unseal stay manual. See docs/vault.md.
.PHONY: vault-bootstrap
vault-bootstrap: check-vtafarm-platform ## Configure a Vault after init+unseal (CLUSTER=name TARGET=transit|farm)
	@if [[ "$(TARGET)" != "transit" && "$(TARGET)" != "farm" ]]; then \
	  echo "set TARGET=transit or TARGET=farm" >&2; \
	  exit 2; \
	fi
	@KUBECONFIG=$(RKE2_KUBECONFIG_FILE) bash $(ROOT)/scripts/vault-bootstrap.sh "$(TARGET)"

.PHONY: vault-status
vault-status: check-vtafarm-platform ## Show Vault, Longhorn and certificate health (CLUSTER=name)
	@export KUBECONFIG=$(RKE2_KUBECONFIG_FILE); \
	echo "== nodes =="; kubectl get nodes -o wide; \
	echo; echo "== storage classes =="; kubectl get storageclass; \
	echo; echo "== longhorn =="; kubectl -n longhorn-system get pods 2>/dev/null || true; \
	echo; echo "== certificates =="; kubectl get certificate -A 2>/dev/null || true; \
	echo; echo "== transit vault =="; kubectl -n "$${TRANSIT_NS:-vault-transit}" get pods,pvc 2>/dev/null || true; \
	echo; echo "== farm vault =="; kubectl -n "$${VAULT_NS:-vault}" get pvc; \
	kubectl -n "$${VAULT_NS:-vault}" get statefulset vault -o custom-columns=TARGET:.status.updateRevision,DESIRED:.spec.replicas,UPDATED:.status.updatedReplicas; \
	kubectl -n "$${VAULT_NS:-vault}" get pods -L controller-revision-hash,vault-active,vault-sealed

.PHONY: node-check vault-check maintenance-check
node-check: check-rke2-cluster ## Check node readiness, cordons and kernel versions (CLUSTER=name)
	@test -s "$(RKE2_KUBECONFIG_FILE)" || { \
	  echo "missing kubeconfig: run make kubeconfig-rke2 CLUSTER=$(CLUSTER)" >&2; \
	  exit 2; \
	}
	@KUBECONFIG="$(RKE2_KUBECONFIG_FILE)" bash "$(ROOT)/scripts/maintenance-check.sh" nodes

vault-check: check-vtafarm-platform ## Verify farm revisions, HA roles and unseal status (CLUSTER=name)
	@KUBECONFIG=$(RKE2_KUBECONFIG_FILE) bash $(ROOT)/scripts/maintenance-check.sh vault

maintenance-check: check-vtafarm-platform ## Check nodes and Vault after maintenance (CLUSTER=name)
	@KUBECONFIG=$(RKE2_KUBECONFIG_FILE) bash $(ROOT)/scripts/maintenance-check.sh all

# --- day-2 ------------------------------------------------------------------

.PHONY: status
status: ## Quick health overview of the cluster
	@echo "== nodes ==";        kubectl get nodes -o wide
	@echo; echo "== etcd members ==";  kubectl get nodes -l node-role.kubernetes.io/etcd=true
	@echo; echo "== not running ==";   kubectl get pods -A --field-selector=status.phase!=Running,status.phase!=Succeeded || true
	@echo; echo "== rancher ==";       kubectl -n cattle-system get deploy,pods,ingress 2>/dev/null || true
	@echo; echo "== certificates =="; kubectl get certificate -A 2>/dev/null || true

.PHONY: snapshot
snapshot: ## Take an on-demand etcd snapshot on the first server
	@bash $(ROOT)/scripts/etcd-snapshot.sh save

.PHONY: snapshots
snapshots: ## List etcd snapshots (local + S3)
	@bash $(ROOT)/scripts/etcd-snapshot.sh list

.PHONY: restore
restore: ## Restore the cluster from a snapshot (SNAPSHOT=name, LOCAL=1 for disk)
	@test -n "$(SNAPSHOT)" || { \
	  echo "set SNAPSHOT=<file> - list them with: make snapshots" >&2; \
	  exit 2; \
	}
	@bash $(ROOT)/scripts/etcd-restore.sh $(if $(LOCAL),--local,) "$(SNAPSHOT)"

.PHONY: upgrade-os
export TARGET_IMAGE
upgrade-os: ## Replace nodes one at a time with TARGET_IMAGE (for example ubuntu-26.04)
	@bash $(ROOT)/scripts/upgrade-os.sh

export CLUSTER
.PHONY: storage-policy-check storage-policy-apply storage-policy-rollback
storage-policy-check: check-rke2-cluster ## Check Longhorn host policies (CLUSTER=name [NODE=name])
	@bash scripts/storage-policy.sh check

storage-policy-apply: check-rke2-cluster ## Install Longhorn host policies (CLUSTER=name NODE=name|all)
	@bash scripts/storage-policy.sh apply

storage-policy-rollback: check-rke2-cluster ## Restore the previous host policy (CLUSTER=name NODE=name)
	@bash scripts/storage-policy.sh rollback

.PHONY: upgrade-packages-check
upgrade-packages-check: ## Report pending Ubuntu updates per node (CLUSTER=name for RKE2)
	@bash $(ROOT)/scripts/upgrade-packages.sh --check

.PHONY: upgrade-packages
upgrade-packages: ## apt upgrade every node, one at a time (CLUSTER=name for RKE2)
	@bash $(ROOT)/scripts/upgrade-packages.sh

.PHONY: ssh
ssh: ## SSH into the first control-plane node
	@$$(tofu -chdir=$(INFRA) output -raw ssh_command)

# Stack 02 is not destroyed here: every resource it owns lives inside the k3s
# cluster, so destroying stack 01 removes them anyway and a helm uninstall pass
# would only add minutes. Its state file must still go, or the next
# apply-rancher would refresh against a cluster that no longer exists.
.PHONY: destroy
destroy: ## Tear down RKE2 clusters, then infrastructure; drop the stale stack 02 state
	@$(MAKE) --no-print-directory destroy-all-rke2
	tofu -chdir=$(INFRA) destroy
	@bash $(ROOT)/scripts/drop-state.sh "02-rancher"

# --- housekeeping -----------------------------------------------------------

# Nothing here is a last copy: `make init` refetches the providers, `make
# tfvars-pull` the tfvars, and the scaffolds rebuild a cluster root around the
# state that stays in the bucket.
.PHONY: clean
clean: ## Delete every .terraform dir, the stack 01/02 tfvars and all cluster roots
	@set -euo pipefail; \
	echo "this deletes, leaving the state bucket and every running cluster alone:"; \
	echo "  every .terraform directory under stacks/ and modules/"; \
	echo "  the terraform.tfvars of stacks 01-infra and 02-rancher"; \
	echo "  clusters/ of stacks 03-rke2-clusters through 06-vtafarm-observability"; \
	echo "destroy a live RKE2 cluster first - make destroy reads those roots to find it"; \
	if [[ -t 0 ]]; then \
	  read -r -p "continue? [y/N] " answer; \
	  [[ "$$answer" =~ ^[Yy]$$ ]] || { echo "aborted"; exit 1; }; \
	fi; \
	find "$(ROOT)/stacks" "$(ROOT)/modules" -type d -name .terraform -prune -exec rm -rf {} +; \
	rm -f "$(INFRA)/terraform.tfvars" "$(RANCHER)/terraform.tfvars"; \
	rm -rf "$(RKE2_ROOT)" "$(VTAFARM_PLATFORM_ROOT)" "$(VTAFARM_APP_ROOT)" "$(VTAFARM_OBSERVABILITY_ROOT)"; \
	echo "==> cleaned - restore with: make init, make tfvars-pull, make new-rke2-cluster CLUSTER=..."
