TERRAFORM ?= terraform
AWS_PROFILE ?= mlops-dev
.DEFAULT_GOAL := help
BOOTSTRAP_DIR := infra/terraform/bootstrap
PERSISTENT_DIR := infra/terraform/persistent
PLATFORM_DIR := infra/terraform/platform

export AWS_PROFILE
export TF_VAR_aws_profile := $(AWS_PROFILE)

.PHONY: help check cloud-images-build cloud-images-push cloud-data-sync cloud-deploy \
        cloud-train cloud-verify cloud-backup cloud-restore-check cloud-teardown \
        serving-export serving-build serving-push serving-verify serving-port-forward \
        serving-manifest-check release-test release-run release-gitops-verify \
        release-promotion-verify monitoring-test monitoring-deploy monitoring-verify \
        monitoring-load-test monitoring-cleanup

help:
	@printf '%s\n' \
	  'MLOps on AWS — run make <target>; AWS_PROFILE defaults to mlops-dev.' \
	  '' \
	  'Infrastructure (Terraform plans are read-only; apply/down change billable AWS resources):' \
	  '  tf-bootstrap-init|plan|apply       Local state bucket; apply creates persistent S3.' \
	  '  tf-persistent-init|plan|apply|verify  S3/ECR; apply creates persistent billable storage.' \
	  '  tf-platform-init|plan|apply|verify   VPC/EKS/IAM/add-ons; apply creates billable cluster.' \
	  '  tf-platform-down                 Back up and remove workloads, then destroy platform only.' \
	  '  k8s-bootstrap|verify|smoke       Helm Karpenter/Argo CD; smoke may start a paid EC2 node.' \
	  '' \
	  'Data and model (dataset download and training may use network/compute):' \
	  '  training-setup|test, data-download, train-local; train-run dispatches cloud training' \
	  '  mlflow-up|verify|train|import-run|validate|backup|restore-check|down  Local Compose.' \
	  '  cloud-images-build|push, cloud-data-sync, cloud-deploy, cloud-train  EKS/Spot/S3/ECR.' \
	  '  cloud-verify|backup|restore-check  Read-only check or S3 backup as named.' \
	  '' \
	  'Serving and release (GitOps owns the inference template and Rollout):' \
	  '  serving-export|build|verify      Local release bundle/image; requires approved Registry model.' \
	  '  serving-push                    Push immutable image to ECR; does not deploy.' \
	  '  serving-port-forward, serving-manifest-check  Inspect running service/manifest.' \
	  '  release-test|run|gitops-verify|promotion-verify  run dispatches GitHub release workflow.' \
	  '  champion VERSION=<n> [EXECUTE=1]  Stage approved champion alias; default dry-run.' \
	  '  ui-tunnels [ACTION=start|stop|status|restart]  Local cluster UI port-forwards.' \
	  '' \
	  'Monitoring (deploy/cleanup change Kubernetes resources; load-test costs compute):' \
	  '  monitoring-test|deploy|verify|load-test|cleanup' \
	  '' \
	  'Canary observation (load via monitoring-load-test M33_TARGET=alb with valid requests; split reads Prometheus):' \
	  '  canary-status                   Rollout, AnalysisRuns and ALB hostname.' \
	  '  canary-split M42_WINDOW=2m      Request share per ReplicaSet (stable vs canary).' \
	  '' \
	  'Canary add-ons (deploy installs LB Controller + Argo Rollouts; apply platform first):' \
	  '  canary-addons-test|deploy|verify|cleanup' \
	  '' \
	  'Verification and cleanup:' \
	  '  check                           All local Python unit/integration tests.' \
	  '  cloud-teardown                  Back up, then delete mlops namespace incl. serving; stop GitOps first.' \
	  '  k8s-cleanup                     Remove bootstrap resources after workloads are stopped.' \
	  '' \
	  'Older m23/m31/m32/m33 targets remain as compatibility entry points for CI/scripts.' \
	  'Read docs/setup.md and docs/operations.md before applying or deleting AWS resources.'

check:
	$(UV) run --locked pytest -q

.PHONY: tf-bootstrap-init tf-bootstrap-plan tf-bootstrap-apply \
        tf-persistent-init tf-persistent-plan tf-persistent-apply tf-persistent-verify \
        tf-platform-init tf-platform-plan tf-platform-apply tf-platform-verify tf-platform-down \
        k8s-bootstrap k8s-verify k8s-smoke gitops-smoke k8s-cleanup argocd-port-forward

UV ?= uv
TRAIN_CONFIG ?= configs/training.yaml
MLFLOW_CONFIG ?= configs/mlflow.yaml
MLFLOW_TRACKING_URI ?= http://127.0.0.1:5000
M31_MODEL_NAME ?= nyc-taxi-trip-duration
M31_MODEL_VERSION ?= 1
M31_RELEASE_DIR ?= artifacts/releases/$(M31_MODEL_NAME)-v$(M31_MODEL_VERSION)

.PHONY: m31-model-export m31-test m31-image-build m31-image-push m31-deploy m31-verify m31-cleanup m31-port-forward

.PHONY: m32-test m32-adoption-check m32-gitops-verify m32-promotion-verify m32-release

M32_CLOUD_MLFLOW_URI ?= http://127.0.0.1:15000

m32-test:
	$(UV) run --locked pytest -q tests/unit tests/integration
	$(UV) run --locked python scripts/m31-validate-manifest.py

m32-adoption-check:
	$(UV) run --locked python scripts/m32_adoption.py

m32-gitops-verify:
	kubectl -n argocd get application/inference-api -o wide
	kubectl -n mlops get deployment/inference-api service/inference-api -o wide

m32-promotion-verify:
	$(UV) run --locked python scripts/m32_champion_info.py --tracking-uri "$(M32_CLOUD_MLFLOW_URI)" --model-name "$(M31_MODEL_NAME)"

m32-release:
	gh workflow run release.yml --ref main -f model_name="$(M31_MODEL_NAME)" -f model_version="$(M31_MODEL_VERSION)"

.PHONY: m42-test m42-status m42-split canary-status canary-split
M42_WINDOW ?= 2m
canary-status: m42-status
canary-split: m42-split

m42-test:
	$(UV) run --locked pytest -q tests/unit/test_m42_canary_tools.py
	bash -n scripts/m42.sh

m42-status:
	bash scripts/m42.sh status

m42-split:
	M42_WINDOW="$(M42_WINDOW)" bash scripts/m42.sh split

.PHONY: m41-test m41-deploy m41-verify m41-cleanup canary-addons-test canary-addons-deploy canary-addons-verify canary-addons-cleanup
canary-addons-test: m41-test
canary-addons-deploy: m41-deploy
canary-addons-verify: m41-verify
canary-addons-cleanup: m41-cleanup

m41-test:
	$(UV) run --locked pytest -q tests/unit/test_m4_manifests.py tests/unit/test_m41_addons.py
	bash -n scripts/m41.sh
	kubectl kustomize deploy/gitops/inference >/dev/null
	helm template aws-load-balancer-controller aws-load-balancer-controller --repo https://aws.github.io/eks-charts --version 3.6.2 --namespace kube-system -f deploy/platform/aws-load-balancer-controller-values.yaml --set-string clusterName=mlops-aws-dev --set-string region=ap-southeast-1 --set-string vpcId=vpc-00000000 >/dev/null
	helm template argo-rollouts argo-rollouts --repo https://argoproj.github.io/argo-helm --version 2.43.9 --namespace argo-rollouts -f deploy/platform/argo-rollouts-values.yaml >/dev/null

m41-deploy:
	bash scripts/m41.sh deploy

m41-verify:
	bash scripts/m41.sh verify

m41-cleanup:
	bash scripts/m41.sh cleanup

.PHONY: m33-test m33-deploy m33-verify m33-load-test m33-cleanup
M33_VUS ?= 10
M33_RATE ?= 20
M33_DURATION_SECONDS ?= 300
M33_TARGET ?= service
M33_PAYLOAD ?= valid

m33-test:
	$(UV) run --locked pytest -q tests/unit/test_m33_config.py tests/unit/test_grafana_history.py
	$(UV) run --locked python scripts/m31-validate-manifest.py
	python3 -m json.tool deploy/monitoring/inference-load-hpa-dashboard.json >/dev/null
	python3 -m json.tool deploy/monitoring/canary-performance-dashboard.json >/dev/null
	$(UV) run --locked python scripts/check_dashboard_metrics.py
	bash -n scripts/m33.sh
	kubectl kustomize deploy/gitops/inference >/dev/null
	helm template m33-prometheus prometheus-community/prometheus --version 29.37.1 --namespace monitoring -f deploy/monitoring/prometheus-values.yaml >/dev/null
	helm template m33-grafana grafana-community/grafana --version 14.0.1 --namespace monitoring -f deploy/monitoring/grafana-values.yaml >/dev/null

m33-deploy:
	bash scripts/m33.sh deploy

m33-verify:
	bash scripts/m33.sh verify

m33-load-test:
	M33_TARGET="$(M33_TARGET)" M33_PAYLOAD="$(M33_PAYLOAD)" M33_VUS="$(M33_VUS)" M33_RATE="$(M33_RATE)" M33_DURATION_SECONDS="$(M33_DURATION_SECONDS)" bash scripts/m33.sh load-test

m33-cleanup:
	bash scripts/m33.sh cleanup

m31-model-export:
	$(UV) run --locked python -m inference.export --tracking-uri "$(MLFLOW_TRACKING_URI)" --model-name "$(M31_MODEL_NAME)" --model-version "$(M31_MODEL_VERSION)" --output "$(M31_RELEASE_DIR)"

m31-test:
	$(UV) run --locked pytest -q tests/unit tests/integration

m31-image-build:
	M31_RELEASE_DIR="$(M31_RELEASE_DIR)" bash scripts/m31.sh build

m31-image-push:
	M31_RELEASE_DIR="$(M31_RELEASE_DIR)" bash scripts/m31.sh push

m31-deploy:
	bash scripts/m31.sh deploy

m31-verify:
	bash scripts/m31.sh verify

m31-cleanup:
	bash scripts/m31.sh cleanup

m31-port-forward:
	kubectl -n mlops port-forward service/inference-api 8000:8000

.PHONY: training-setup training-test data-download train-local

training-setup:
	$(UV) sync --locked --python 3.12

training-test:
	$(UV) run --locked pytest -q tests/unit tests/integration

data-download:
	$(UV) run --locked mlops-train download --config $(TRAIN_CONFIG)

train-local:
	$(UV) run --locked mlops-train train --config $(TRAIN_CONFIG)

.PHONY: mlflow-up mlflow-down mlflow-verify mlflow-train mlflow-import-run mlflow-validate mlflow-test mlflow-backup mlflow-restore-check

.PHONY: m23-images-build m23-images-push m23-data-sync m23-deploy m23-train m23-backup m23-restore-check m23-restore m23-verify m23-teardown m23-port-forward m23-test

m23-test:
	$(UV) run --locked pytest -q tests/unit tests/integration

m23-images-build:
	bash scripts/m23-images.sh build $(IMAGE_PURPOSE)

m23-images-push:
	bash scripts/m23-images.sh push $(IMAGE_PURPOSE)

m23-data-sync:
	bash scripts/m23-data-sync.sh

m23-deploy:
	bash scripts/m23-deploy.sh

m23-train:
	bash scripts/m23-train.sh

m23-backup:
	bash scripts/m23-job.sh backup

m23-restore-check:
	@test -n "$(BACKUP_KEY)" || { echo 'Set BACKUP_KEY=postgres/<file>.dump'; exit 1; }
	bash scripts/m23-job.sh verify "$(BACKUP_KEY)"

m23-restore:
	@test -n "$(BACKUP_KEY)" || { echo 'Set BACKUP_KEY=postgres/<file>.dump'; exit 1; }
	bash scripts/m23-job.sh restore "$(BACKUP_KEY)"

m23-verify:
	bash scripts/m23-verify.sh

m23-teardown:
	bash scripts/m23-teardown.sh

m23-port-forward:
	kubectl -n mlops port-forward service/mlflow 5000:5000

mlflow-up:
	@test -f .env || { echo 'Create .env from .env.example and set MLFLOW_DB_PASSWORD'; exit 1; }
	docker compose up -d --build --wait

mlflow-down:
	docker compose down

mlflow-verify:
	docker compose ps
	$(UV) run --locked mlops-train tracking-verify --tracking-uri $(MLFLOW_TRACKING_URI)

mlflow-train:
	$(UV) run --locked mlops-train train --config $(TRAIN_CONFIG) --track --mlflow-config $(MLFLOW_CONFIG) --tracking-uri $(MLFLOW_TRACKING_URI)

mlflow-import-run:
	@test -n "$(RUN_DIR)" || { echo 'Set RUN_DIR=artifacts/training/<RUN_ID>'; exit 1; }
	$(UV) run --locked mlops-train import-run --run-dir "$(RUN_DIR)" --mlflow-config $(MLFLOW_CONFIG) --tracking-uri $(MLFLOW_TRACKING_URI)

mlflow-validate:
	@test -n "$(RUN_DIR)" || { echo 'Set RUN_DIR=artifacts/training/<RUN_ID>'; exit 1; }
	$(UV) run --locked mlops-train validate-run --run-dir "$(RUN_DIR)" --mlflow-config $(MLFLOW_CONFIG) --tracking-uri $(MLFLOW_TRACKING_URI)

mlflow-test:
	$(UV) run --locked pytest -q tests/unit tests/integration

mlflow-backup:
	bash scripts/mlflow-backup.sh

mlflow-restore-check:
	@test -n "$(BACKUP_FILE)" || { echo 'Set BACKUP_FILE=backups/<FILE>.dump'; exit 1; }
	bash scripts/mlflow-restore-check.sh "$(BACKUP_FILE)"

tf-bootstrap-init:
	$(TERRAFORM) -chdir=$(BOOTSTRAP_DIR) init

tf-bootstrap-plan:
	$(TERRAFORM) -chdir=$(BOOTSTRAP_DIR) plan

tf-bootstrap-apply:
	$(TERRAFORM) -chdir=$(BOOTSTRAP_DIR) apply

tf-persistent-init:
	@bucket="$$($(TERRAFORM) -chdir=$(BOOTSTRAP_DIR) output -raw state_bucket_name)" || exit $$?; \
	$(TERRAFORM) -chdir=$(PERSISTENT_DIR) init \
	  -backend-config="bucket=$$bucket" \
	  -backend-config="profile=$(AWS_PROFILE)"

tf-persistent-plan:
	$(TERRAFORM) -chdir=$(PERSISTENT_DIR) plan

tf-persistent-apply:
	$(TERRAFORM) -chdir=$(PERSISTENT_DIR) apply

tf-persistent-verify:
	$(TERRAFORM) -chdir=$(PERSISTENT_DIR) validate
	$(TERRAFORM) -chdir=$(PERSISTENT_DIR) plan -detailed-exitcode

tf-platform-init:
	@bucket="$$($(TERRAFORM) -chdir=$(BOOTSTRAP_DIR) output -raw state_bucket_name)" || exit $$?; \
	$(TERRAFORM) -chdir=$(PLATFORM_DIR) init \
	  -backend-config="bucket=$$bucket" \
	  -backend-config="profile=$(AWS_PROFILE)"

tf-platform-plan:
	$(TERRAFORM) -chdir=$(PLATFORM_DIR) plan -input=false

tf-platform-apply:
	$(TERRAFORM) -chdir=$(PLATFORM_DIR) apply

tf-platform-verify:
	$(TERRAFORM) -chdir=$(PLATFORM_DIR) validate
	@set -e; \
	cluster="$$($(TERRAFORM) -chdir=$(PLATFORM_DIR) output -raw eks_cluster_name)" || exit $$?; \
	node_group="$$($(TERRAFORM) -chdir=$(PLATFORM_DIR) output -raw managed_node_group_name)" || exit $$?; \
	kubeconfig="$$(mktemp)" || exit $$?; \
	trap 'rm -f "$$kubeconfig"' EXIT; \
	cluster_status="$$(aws eks describe-cluster --name "$$cluster" --region ap-southeast-1 --query 'cluster.status' --output text)"; \
	node_status="$$(aws eks describe-nodegroup --cluster-name "$$cluster" --nodegroup-name "$$node_group" --region ap-southeast-1 --query 'nodegroup.status' --output text)"; \
	printf 'Cluster: %s; node group: %s\n' "$$cluster_status" "$$node_status"; \
	test "$$cluster_status" = ACTIVE && test "$$node_status" = ACTIVE; \
	aws eks update-kubeconfig --name "$$cluster" --region ap-southeast-1 --kubeconfig "$$kubeconfig" >/dev/null; \
	KUBECONFIG="$$kubeconfig" kubectl wait nodes --all --for=condition=Ready --timeout=180s; \
	KUBECONFIG="$$kubeconfig" kubectl -n kube-system rollout status daemonset/aws-node --timeout=180s; \
	KUBECONFIG="$$kubeconfig" kubectl -n kube-system rollout status daemonset/kube-proxy --timeout=180s; \
	KUBECONFIG="$$kubeconfig" kubectl -n kube-system rollout status deployment/coredns --timeout=180s; \
	KUBECONFIG="$$kubeconfig" kubectl -n kube-system get pods

tf-platform-down:
	@printf 'Type "destroy mlops-aws-dev" to destroy ONLY the platform stack: '; \
	read -r answer; \
	test "$$answer" = "destroy mlops-aws-dev" || { echo "Cancelled."; exit 1; }; \
	$(MAKE) canary-platform-cleanup || exit $$?; \
	$(MAKE) m23-teardown || exit $$?; \
	$(MAKE) k8s-cleanup || exit $$?; \
	$(TERRAFORM) -chdir=$(PLATFORM_DIR) destroy

k8s-bootstrap:
	bash scripts/k8s-bootstrap.sh

k8s-verify:
	bash scripts/k8s-verify.sh

k8s-smoke:
	bash scripts/karpenter-smoke.sh

gitops-smoke:
	bash scripts/gitops-smoke.sh

k8s-cleanup:
	bash scripts/k8s-cleanup.sh

argocd-port-forward:
	kubectl -n argocd port-forward service/argocd-server 8080:443

# Purpose-based entry points. The established targets remain for CI and existing scripts.
cloud-images-build: m23-images-build
cloud-images-push: m23-images-push
cloud-data-sync: m23-data-sync
cloud-deploy: m23-deploy
cloud-train: m23-train
cloud-verify: m23-verify
cloud-backup: m23-backup
cloud-restore-check: m23-restore-check
cloud-teardown: m23-teardown

serving-export: m31-model-export
serving-build: m31-image-build
serving-push: m31-image-push
serving-verify: m31-verify
serving-port-forward: m31-port-forward
serving-manifest-check:
	$(UV) run --locked python scripts/m31-validate-manifest.py

release-test: m32-test
release-run: m32-release
release-gitops-verify: m32-gitops-verify
release-promotion-verify: m32-promotion-verify

monitoring-test: m33-test
monitoring-deploy: m33-deploy
monitoring-verify: m33-verify
monitoring-load-test: m33-load-test
monitoring-cleanup: m33-cleanup

# Module boundaries used by credential-free source CI.
.PHONY: ci-infrastructure ci-training ci-serving ci-gitops workflows-check train-run canary-platform-cleanup
ci-infrastructure:
	bash scripts/source_checks.sh infrastructure
	$(UV) run --locked pytest -q tests/infra
ci-training:
	$(UV) run --locked pytest -q tests/unit/test_features.py tests/unit/test_gate.py tests/unit/test_m23_cloud.py tests/integration/test_training_pipeline.py tests/integration/test_mlflow_tracking.py tests/unit/test_training_workflow.py tests/unit/test_champion_alias.py tests/unit/test_auto_mlops.py tests/unit/test_image_identity.py tests/unit/test_image_migration.py
ci-serving:
	$(UV) run --locked pytest -q tests/unit/test_inference.py tests/integration/test_inference_export.py tests/integration/test_m32_bundle.py
ci-gitops:
	bash scripts/source_checks.sh gitops
workflows-check:
	bash scripts/workflow_lint.sh
train-run:
	gh workflow run train.yml --ref main -f training_config="$(TRAIN_CONFIG)"
canary-platform-cleanup:
	bash scripts/canary_cleanup.sh

.PHONY: auto-pipeline-test
auto-pipeline-test:
	$(UV) run --locked pytest -q tests/unit/test_auto_mlops.py tests/unit/test_workflows.py

# Read-only image identities; IMAGE_PURPOSE defaults to all.
.PHONY: cloud-image-tags
cloud-image-tags:
	bash scripts/m23-images.sh tags $(IMAGE_PURPOSE)

# One-time ECR tag migration, verified against Git build inputs; no image rebuild.
.PHONY: cloud-images-migrate-plan cloud-images-migrate cloud-images-resolve
cloud-images-migrate-plan:
	python3 scripts/migrate_image_tags.py
cloud-images-migrate:
	python3 scripts/migrate_image_tags.py --apply
cloud-images-resolve:
	bash scripts/m23-images.sh resolve $(IMAGE_PURPOSE)

# Champion alias staging is dry-run unless EXECUTE is set.
.PHONY: champion ui-tunnels
# The ui-tunnels MLflow port; M32_CLOUD_MLFLOW_URI defaults to an unused :15000 tunnel.
CHAMPION_MLFLOW_URI ?= http://127.0.0.1:5000
champion:
	@test -n "$(VERSION)" || { echo 'Set VERSION=<approved Registry version>'; exit 1; }
	$(UV) run --locked python scripts/champion_alias.py --tracking-uri $(CHAMPION_MLFLOW_URI) --model-name $(M31_MODEL_NAME) --version $(VERSION) $(if $(EXECUTE),--execute)
ui-tunnels:
	bash scripts/ui-tunnels.sh $(or $(ACTION),start)
