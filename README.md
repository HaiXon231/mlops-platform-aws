# MLOps Platform on AWS

Nền tảng MLOps dự đoán **thời lượng chuyến NYC Yellow Taxi** từ điểm đón, điểm trả và thời gian đón. Dự án đi từ dữ liệu Parquet đến LightGBM, MLflow Model Registry, image FastAPI, GitHub Actions release, Argo CD và monitoring trên Amazon EKS. [Proposal/Implementation Plan v1.0.1](MLOps_AWS_Implementation_Plan_v1.0.1.md) định nghĩa phạm vi năm Phase. **Phase 1–3 đã triển khai trên môi trường dev**; Phase 4 đã kiểm chứng canary trên dev kèm hai lần release workflow thật (một thành công, một canary bị từ chối rồi tự `git revert`); Phase 5 chưa triển khai.

## Kiến trúc

```mermaid
flowchart LR
    SRC["Training source/config trên main"] --> CI["Source CI"]
    CI --> PLAN["Auto enabled / trusted / training changed"]
    PLAN --> TRAIN["EKS Spot Training Job"]
    TLC["NYC TLC Parquet"] --> DATA["S3 datasets"]
    DATA --> TRAIN
    TRAIN --> MLFLOW["MLflow Gate / Registry"]
    MLFLOW --> DB["PostgreSQL PVC"]
    MLFLOW --> MODEL["S3 model artifacts"]
    MLFLOW -->|exact approved version| REL["Release / OIDC role riêng"]
    REL --> ECR["ECR immutable image"]
    REL --> GIT["GitOps commit"]
    REL --> LOAD["Bounded internal ALB traffic"]
    GIT --> ARGO["Argo CD / Rollouts"]
    ARGO --> API["Smoke / Canary / FastAPI"]
    ECR --> API
    LOAD --> API
    API --> HPA["Metrics Server / HPA"]
    API --> PROM["Prometheus / analysis"]
    PROM --> GRAF["Grafana"]
```

Training dùng tháng 2025-01/02 cho train, 2025-03 validation và 2025-04 test. Validation gate chỉ chấp thuận candidate đủ điều kiện. Release workflow nhận **model name/version rõ ràng**, trực tiếp lấy approved model từ cloud Registry, kiểm tra bundle, build/push image và commit ECR digest. Argo CD tự triển khai; runner kiểm chứng API rồi mới xác nhận alias `champion`. Sau khi bật automatic mode, push main có thay đổi training sẽ đi qua Source CI → Spot Training → approved decision → Release; rejected giữ champion. Dispatch bảo trì vẫn có qua `make train-run TRAIN_CONFIG=configs/training.yaml` và release explicit version. Image chứa model và feature contract nên request inference không cần gọi MLflow/S3.

Terraform tách ba state: bootstrap state bucket (state local phải sao lưu riêng), persistent S3/ECR, và platform VPC/EKS/IAM/add-ons. Xóa platform không đồng nghĩa xóa persistent storage; PostgreSQL PVC cần backup trước khi teardown.

## Công nghệ và repository

| Nhóm | Công nghệ và nguồn version |
| --- | --- |
| Training/serving | Python 3.12, LightGBM, MLflow 3.6, FastAPI, Pydantic, Uvicorn; `pyproject.toml` và `uv.lock` |
| Cloud | AWS EKS, EC2, EBS, S3, ECR, IAM, VPC; Terraform 1.16.6 và provider/module trong `infra/terraform/` |
| Delivery | Docker, Kubernetes, Karpenter, GitHub Actions OIDC, Argo CD |
| Quan sát | Metrics Server, HPA, Prometheus, Grafana, k6; Helm values và scripts trong `deploy/`, `scripts/` |

```text
src/training/       xử lý dữ liệu, features, LightGBM, MLflow, validation gate
src/inference/      release bundle, export, model loading, FastAPI, metrics
configs/            cấu hình ứng dụng
infra/terraform/    bootstrap, persistent, platform
deploy/             Dockerfiles, Kubernetes/GitOps, Helm values, dashboard
scripts/            build, deploy, verification, backup và cleanup
tests/              unit/integration tests
docs/               setup, operations, kiến trúc, tài liệu năm Phase, evidence
docs/_local/         ghi chú phát triển local, Git-ignored; phải backup riêng
```

## Workflows chuẩn hóa

Repository giữ ba workflows theo trách nhiệm, liên kết bằng `workflow_call` khi auto mode được bật:

| Workflow | Trigger và trách nhiệm |
| --- | --- |
| `ci.yml` | Push/PR: bốn module và Final CI status. Chỉ main push CI success, đúng repo/owner IDs và auto enabled mới gọi Training. PR CI không có AWS credentials. |
| `train.yml` | Reusable từ CI hoặc manual main: fingerprint/checkpoint → dedicated training role → digest-pinned Spot Job → xác minh gate/Registry/artifacts/source. Approved/READY gọi Release với exact version khi automatic hoặc manual bật `demo_mode`; manual mặc định chỉ train. |
| `release.yml` | Reusable hoặc manual explicit name/version: revalidate approved model → bundle/image digest → bounded internal ALB traffic → GitOps/smoke/canary → verify → champion. Candidate rejected giữ guarded Git revert; không suy mọi failure đã rollback. |

Automatic chain có khóa riêng; các jobs Training/Release dùng chung khóa mutation theo cluster để serialize CIDRs mà không deadlock. Không cancel run đang chạy; run pending có thể bị thay thế. Checkpoint giữ cumulative training changes, guard chặn stale SHA và GitOps-only không mở vòng train. Chi tiết ở [automated pipeline](docs/automated-pipeline.md).

**Mặc định auto tắt.** Cần Source CI mới xanh, RBAC traffic namespace được áp có kiểm soát, `AUTO_MLOPS_BASELINE_SHA` đã review và `AUTO_MLOPS_ENABLED=true` để bật. Không cần dispatch từng source update sau đó. [Hướng dẫn bật/tắt và recovery](docs/automated-pipeline.md). Happy path automatic đã được kiểm chứng ngày **18/11/2026**, [run 44220667678](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/44220667678): CI → Spot Training → Approved v3 → Release → canary → verified champion v3 và cleanup. Negative verification18/11: [automatic Training Rejected](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/44240966510) chặn Release, còn [manual shared Release fault](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/44256392109) chứng minh AnalysisFailed → abort → guarded Git revert → exact stable v3. Không gọi TestB là toàn bộ automatic chain; timeout/network/terminalInconclusive chưa thử. E2E16/11 vẫn là lịch sử của pipeline manual.

## Điều kiện trước khi bắt đầu

Cần Ubuntu/Linux, Python 3.12, uv, Git, Make, Docker, AWS CLI v2, Terraform 1.16.6, kubectl, Helm và GitHub CLI. AWS account cần quyền tạo S3/ECR/VPC/EKS/IAM/EC2/Pod Identity, quota và ngân sách; GitHub repository cần Actions/OIDC. EKS API ưu tiên IPv4 quản trị dạng `/32`; tùy chọn mở `0.0.0.0/0` chỉ dành dev/demo, xem [setup](docs/setup.md).

**Quan trọng cho người clone:** OIDC trust, workflow, ECR digest, Argo CD repoURL và một số scripts hiện gắn với account/repository dev gốc. [Setup](docs/setup.md#cấu-hình-cho-aws-account-và-github-repository-khác) liệt kê các chỗ phải cấu hình trước khi triển khai trên account khác. Không chạy workflow release hoặc apply serving manifest chứa image account cũ trên account mới. Các biến `AWS_PROFILE`, `AWS_REGION`, `TF_VAR_eks_public_access_cidrs`, `MLFLOW_DB_PASSWORD` và `GRAFANA_ADMIN_PASSWORD` được giải thích trong setup.

## Bắt đầu từ đầu

Đọc [hướng dẫn setup](docs/setup.md) và `make help` trước khi chạy. Các lệnh apply, push, train và load test dưới đây tạo tài nguyên hoặc tiêu thụ tài nguyên tính phí; review Terraform plan và thông tin account ở từng bước. Trên account mới, hoàn tất checklist identity trong setup trước khi triển khai release.

```bash
git clone https://github.com/HaiXon231/mlops-platform-aws.git
cd mlops-platform-aws
make training-setup
make check
export AWS_PROFILE=mlops-dev  # Đổi thành profile của bạn trên account khác.
export AWS_REGION=ap-southeast-1
aws sts get-caller-identity

make tf-bootstrap-init
make tf-bootstrap-plan
make tf-bootstrap-apply
make tf-persistent-init
make tf-persistent-plan
make tf-persistent-apply
export TF_VAR_eks_public_access_cidrs="$(printf '["%s/32"]' "$(curl -4fsS https://checkip.amazonaws.com)")"
make tf-platform-init
make tf-platform-plan
make tf-platform-apply
aws eks update-kubeconfig --profile "$AWS_PROFILE" --region "$AWS_REGION" --name mlops-aws-dev
make k8s-bootstrap
make k8s-verify
# Cài trước khi Argo CD đọc serving GitOps path hiện tại có Rollout/AnalysisTemplate.
make canary-addons-deploy
make canary-addons-verify
```

Tên cluster `mlops-aws-dev` ứng với `environment=dev`. Đổi region/environment đòi hỏi review backend, AZ, manifests và scripts; đổi mỗi `TF_VAR_aws_region` là chưa đủ. Sao lưu `infra/terraform/bootstrap/terraform.tfstate` an toàn ngoài Git.

```bash
make data-download
make training-test
make cloud-images-build
make cloud-images-push
make cloud-data-sync
read -rsp 'New cloud MLflow DB password: ' MLFLOW_DB_PASSWORD; echo
export MLFLOW_DB_PASSWORD
make cloud-deploy
unset MLFLOW_DB_PASSWORD
make cloud-verify
make cloud-train
VERIFY_TRAINING=1 make cloud-verify
```

`cloud-train` tạo Kubernetes Job trên Spot và dùng pipeline/gate hiện có. `make train-local` và `make mlflow-up` là lựa chọn phát triển local, không tự đồng bộ Registry local lên cloud. Account cần service-linked role EC2 Spot trước lần Spot đầu tiên; xem [Phase 1](docs/phases/phase-01.md).

Serving lần đầu cần approved Registry version, ECR image và digest thật trong `deploy/gitops/inference/deployment.yaml`. Mở cloud MLflow port-forward ở một terminal, rồi export/build/push ở terminal khác:

```bash
make m23-port-forward
make serving-export MLFLOW_TRACKING_URI=http://127.0.0.1:5000
make serving-build
make serving-push
make serving-manifest-check
```

`serving-push` in URI@digest nhưng không deploy. Thay ECR URI/digest và model version trong manifest; chỉnh Argo CD `repoURL` theo repository thật. Áp dụng `deploy/argocd/inference-application-manual.yaml`, so sánh desired/live, sau đó mới chuyển sang `inference-application-automated.yaml`. Với Deployment đang chạy thủ công, dùng adoption check trong [Phase 3](docs/phases/phase-03.md); không để Argo CD và kubectl apply cùng quản lý serving. Sau bootstrap một lần, release chuẩn dùng:

```bash
make release-test
make release-run M31_MODEL_NAME=nyc-taxi-trip-duration M31_MODEL_VERSION=1
make release-gitops-verify
```

Chỉ dispatch khi GitHub OIDC role, repository identity, EKS Access Entry/RBAC, runner network và branch protection đã đúng. Workflow cần repository variables và IAM subject đúng identity; xem setup trước khi dùng trên fork/account mới.

HPA thuộc GitOps. Sau khi Argo CD Application đã có `ignoreDifferences` cho `spec.replicas` và Metrics Server add-on được Terraform áp dụng, cài monitoring:

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo add grafana-community https://grafana-community.github.io/helm-charts
helm repo update
make monitoring-test
read -rsp 'New Grafana admin password: ' GRAFANA_ADMIN_PASSWORD; echo
export GRAFANA_ADMIN_PASSWORD
make monitoring-deploy
unset GRAFANA_ADMIN_PASSWORD
make monitoring-verify
```

Hướng dẫn setup trình bày thứ tự áp dụng Argo CD Application, Secret và kiểm tra trước khi tạo HPA; không cài Metrics Server lần hai bằng Helm.

**Phase 4 (canary và rollback)** làm sau Phase 3, chi tiết và điều kiện ở [setup mục 8](docs/setup.md#8-canary-và-rollback-phase-4). Tóm tắt (cần Terraform platform đã apply, kubectl đã vào được cluster):

```bash
make canary-addons-deploy
make canary-addons-verify
kubectl apply -f deploy/bootstrap/m32-github-release-rbac.yaml
make monitoring-load-test M33_TARGET=alb M33_VUS=20 M33_RATE=40 M33_DURATION_SECONDS=900   # terminal riêng, trước khi đổi Application
kubectl apply -f deploy/argocd/inference-application-automated.yaml
make canary-status
make canary-split M42_WINDOW=45s
```

## Sử dụng và kiểm chứng

```bash
kubectl -n mlops port-forward service/inference-api 8000:8000
curl -fsS http://127.0.0.1:8000/readyz
curl -fsS http://127.0.0.1:8000/model-info
curl -fsS -H 'Content-Type: application/json' \
  -d '{"pickup_location_id":1,"dropoff_location_id":2,"pickup_datetime":"2025-04-07T16:00:00Z"}' \
  http://127.0.0.1:8000/predict
kubectl -n mlops get hpa inference-api
kubectl get nodeclaims
```

`/predict` yêu cầu timezone; API chuyển timestamp sang `America/New_York` trước feature engineering. `/healthz` là liveness, `/readyz` chỉ Ready khi model load thành công, `/metrics` xuất Prometheus metrics, `/docs` là Swagger. MLflow: `make m23-port-forward` (cổng 5000). Argo CD: `make argocd-port-forward` (HTTPS cổng 8080). Prometheus/Grafana: xem [operations](docs/operations.md). Dùng `make ui-tunnels` để giữ các tunnel UI (MLflow 5000, FastAPI 8000, Argo CD 8443, Grafana 3000, Prometheus 9090); `make ui-tunnels ACTION=stop` để dừng. UI không có public Ingress/ALB.

## Tiến độ năm Phase

| Phase | Mục tiêu | Trạng thái |
| --- | --- | --- |
| [1 — Infrastructure](docs/phases/phase-01.md) | Terraform, VPC/EKS, Karpenter, Argo CD, persistent resources | Đã triển khai dev |
| [2 — Training & Registry](docs/phases/phase-02.md) | NYC Taxi, LightGBM, Spot Job, MLflow, backup/restore | Đã triển khai dev |
| [3 — Serving & Observability](docs/phases/phase-03.md) | FastAPI, release, GitOps, HPA, monitoring | Đã triển khai dev |
| [4 — Canary & Rollback](docs/phases/phase-04.md) | Progressive delivery và rollback theo metric | Đã kiểm chứng dev (xem giới hạn) |
| [5 — Drift & Retraining](docs/phases/phase-05.md) | Batch drift, alert và retraining có gate | Chưa triển khai |

Training artifact local được ghi nhận có validation MAE **3,8372 phút** và test MAE **4,1301 phút** trên mỗi tập 100.000 dòng đã lấy mẫu. E2E ngày16/11 đã ghi nhận model upgrade v1→v2, approved candidate và champion2 sau serving verification; đây là snapshot lịch sử, không phải đọc live state của source auto mới. Bài k6 gửi **55.398 requests, 0 HTTP failures**; HPA scale **1→3→1** Pods. [Evidence theo Phase](docs/evidence/) nêu nguồn số liệu và giới hạn kiểm chứng.

## Chi phí, cleanup và giới hạn

EKS control plane, NAT Gateway/EIP, EC2 system/Spot/On-Demand, EBS PVC, S3/ECR storage/requests, logs và data transfer có thể tính phí. `make cloud-backup` và `make cloud-restore-check BACKUP_KEY=...` kiểm tra dữ liệu trước khi dọn. `make monitoring-cleanup` gỡ monitoring; **`make cloud-teardown` backup rồi xóa cả namespace `mlops`, bao gồm inference đang chạy** nên phải gỡ Argo CD Application/serving có kiểm soát trước. `make tf-platform-down` yêu cầu xác nhận và chỉ destroy platform state sau cleanup. Không xóa persistent S3/ECR, bootstrap state hoặc training/model artifacts khi chưa có bản sao. Xem thứ tự an toàn trong [operations](docs/operations.md). **Phase 4:** xóa Application không xóa Ingress/ALB; gỡ Ingress và chờ ALB biến mất trước `make tf-platform-down` (lệnh đầy đủ và kiểm tra sau khi xóa ở [setup mục 8](docs/setup.md#8-canary-và-rollback-phase-4)).

Giới hạn: một NAT và PostgreSQL một replica/PVC chưa HA; một số dataset cache cũ có `source_verified=false`; Prometheus giữ metrics 24 giờ trên `emptyDir`; load test chứng minh scale replicas nhưng chưa chứng minh throughput tăng nhờ các Pod mới; release trên account/repo khác cần migration cấu hình identity và kiểm thử lại. Phase 4: ALB và node `system` thứ hai tính phí, gỡ Ingress ALB trước khi hạ VPC, và các nhánh cloud mới cần kiểm thử thống nhất ở E2E. Lịch sử rollback 422 không còn là cách thử server-error gate hiện tại. Phase 5 chưa triển khai.

Docker images dùng fingerprint riêng theo purpose; deploy/restore tự tìm fingerprint tag trên ECR rồi pin digest; artifacts cũ được migration một lần bằng `make cloud-images-migrate`. Monitoring có hai dashboard realtime riêng, giữ CSV lịch sử khi upgrade. Xem [hướng dẫn image management và monitoring](docs/image-management-and-monitoring.md).
