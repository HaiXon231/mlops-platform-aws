# Thiết lập môi trường và triển khai từ đầu

Hướng dẫn này dùng `environment=dev`, vùng `ap-southeast-1` và Linux. Đây là trình tự từ source; **chưa có bằng chứng toàn bộ trình tự đã chạy trên một AWS account mới**. Mỗi `apply` cần plan được review và mỗi `push`/Job có thể phát sinh phí. Không dùng hướng dẫn này để thay đổi môi trường đang chạy mà chưa xem live state.

## 1. Công cụ, account và cấu hình local

Cài Python 3.12, uv, Git, Make, Docker, AWS CLI v2, Terraform 1.16.6, kubectl, Helm và gh. Clone repository, chạy `make training-setup` và `make check`. `uv.lock` pin Python dependencies; Terraform lockfiles pin providers; chart versions nằm trong scripts/values. Docker daemon phải hoạt động cho image build. Trên Ubuntu, người vận hành cần có quyền Docker và dung lượng cho Parquet/model images.

```bash
git clone https://github.com/HaiXon231/mlops-platform-aws.git
cd mlops-platform-aws
make training-setup
make check
make help
export AWS_PROFILE=mlops-dev  # Đổi thành profile của bạn trên account khác.
export AWS_REGION=ap-southeast-1
aws sts get-caller-identity
```

Profile AWS phải có quyền S3, ECR, IAM, EC2, VPC, EKS, Pod Identity và Terraform backend phù hợp. Kiểm tra quota EKS/EC2/Spot, ngân sách; không đặt AWS keys trong Git hoặc Pod. Terraform variables mặc định `aws_profile=mlops-dev`, `aws_region=ap-southeast-1`, `environment=dev`; Makefile truyền profile hiện tại qua `TF_VAR_aws_profile`. Nếu dùng account khác, chọn profile của chính bạn.

Tạo `.env` từ `.env.example` chỉ khi chạy MLflow Compose local. `MLFLOW_DB_PASSWORD` được nhập qua shell khi tạo cloud Secret, `GRAFANA_ADMIN_PASSWORD` qua shell khi deploy monitoring; không commit chúng. Dữ liệu `dataset/`, `artifacts/`, `backups/` và Terraform states đều Git-ignored; chuẩn bị phương án backup riêng.

## 2. Cấu hình cho AWS account và GitHub repository khác

Persistent S3 bucket names lấy account ID tự động, nhưng **toàn bộ project chưa phải template đa account/đa region**. Trước khi apply/release trên fork, review các chỗ sau và điều chỉnh thành giá trị của bạn:

| Vị trí | Giá trị đang pin | Việc cần làm |
| --- | --- | --- |
| `infra/terraform/platform/m32_release_iam.tf` | GitHub owner/repo và immutable owner/repo IDs | Dùng identity repository thực, kiểm tra GitHub OIDC subject; provider OIDC là data source và phải tồn tại trong account |
| `.github/workflows/release.yml` | Repository IDs, IAM role ARN, region | Khớp trust policy, role ARN từ Terraform output và branch `main` |
| `scripts/m32_release.sh`, `scripts/m32_gitops.py`, `scripts/m31-validate-manifest.py` | EKS name, ECR account/repository URI | Thay bằng cluster/repository thực; chạy unit tests sau sửa |
| `scripts/m32_eks_cidr.py`, `scripts/k8s-common.sh`, một số bootstrap manifests | Cluster/NodeClass `mlops-aws-dev` | Giữ nếu cũng dùng `environment=dev`; nếu đổi tên phải update cùng nhau |
| `deploy/argocd/inference-application-*.yaml` | `repoURL` của tác giả | Trỏ đến repository có thể đọc được bởi Argo CD |
| `deploy/gitops/inference/deployment.yaml` | ECR digest của account gốc | Build/push image của bạn rồi thay bằng digest thật trước sync |
| `infra/terraform/**/versions.tf`, `infra/terraform/platform/network.tf` | Backend region và hai AZ Singapore | Review kỹ nếu đổi region; không đổi một biến đơn lẻ |

Lấy GitHub identity qua `gh api repos/<owner>/<repo> --jq '{id,owner_id:.owner.id}'`. Xem customization của OIDC subject trên GitHub trước khi viết trust; role dùng subject bất biến gồm ID owner/repo và `ref:refs/heads/main`. Account mới cần GitHub OIDC provider `https://token.actions.githubusercontent.com` với audience `sts.amazonaws.com`; Terraform platform hiện **đọc provider đã tồn tại**, không tự tạo provider. Tạo hoặc import provider theo quy trình IAM của account trước plan. Không nới trust sang toàn bộ repositories/branches. Các thay đổi Terraform/trust cho account mới có thể làm thay đổi IAM; review plan, không áp dụng trực tiếp lên dev hiện tại. Workflows chỉ hoạt động khi role, repo identity, branch protection và Kubernetes RBAC thống nhất. Đây là giới hạn tái triển khai còn phải kiểm thử end-to-end trên account mới.

`TF_VAR_eks_public_access_cidrs` ưu tiên JSON list ít nhất một IPv4 `/32` quản trị. Chỉ cho dev/demo, có thể đặt `export TF_VAR_eks_public_access_cidrs='["0.0.0.0/0"]'` rồi review plan/apply platform; các broad range khác vẫn bị chặn. Khi endpoint đã mở đúng danh sách này, Training/Release không gọi UpdateClusterConfig và cleanup xác minh no-op. Để thu hẹp lại, đặt biến thành danh sách `/32` đã review (ví dụ lệnh lấy IP bên dưới), rồi chạy `make tf-platform-plan` và `make tf-platform-apply` lại. IAM/OIDC/Access Entries/RBAC vẫn áp dụng. Nếu IP egress đổi, đọc CIDRs live và review plan trước khi cập nhật; không ghi IP cá nhân vào Git. EKS có public và private API endpoints; GitHub release tạm thêm runner `/32` và khôi phục danh sách ban đầu.

## 3. Terraform theo thứ tự dependency

Bootstrap tạo bucket backend bằng **local state**. Persistent tạo S3 datasets/model artifacts/backups và ECR training/inference/MLflow. Platform tạo VPC/EKS/system nodes/Karpenter IAM/Pod Identity/EBS CSI/Metrics Server. Platform và persistent có S3 state key riêng. Đọc `terraform show` nếu plan ghi ra file, kiểm tra không có replace/destroy bất ngờ.

```bash
make tf-bootstrap-init
make tf-bootstrap-plan
make tf-bootstrap-apply

make tf-persistent-init
make tf-persistent-plan
make tf-persistent-apply
make tf-persistent-verify

export TF_VAR_eks_public_access_cidrs="$(printf '["%s/32"]' "$(curl -4fsS https://checkip.amazonaws.com)")"
make tf-platform-init
make tf-platform-plan
make tf-platform-apply
make tf-platform-verify
```

Không commit bootstrap state, tfvars, secrets hoặc plan chứa thông tin nhạy cảm. `tf-persistent-verify` dùng `plan -detailed-exitcode`: 0 là no changes, 2 là có diff cần review.

**Terraform phải đúng 1.16.6** (`required_version = "= 1.16.6"` trong `versions.tf`); nếu máy có nhiều bản, dùng `tfenv` và kiểm tra `terraform version` trong cùng shell sẽ chạy `make` (shell không tương tác có thể lấy PATH khác).

**Account đã có sẵn bootstrap và persistent** (account dùng chung, hoặc state local của bootstrap đã mất): `make tf-bootstrap-apply` lỗi `BucketAlreadyOwnedByYou`, và `make tf-persistent-init`/`tf-platform-init` lỗi `The value cannot be empty` vì tên bucket được đọc từ state local của bootstrap. **Không apply lại bootstrap.** Truyền tên bucket trực tiếp (thay `<account-id>`):

```bash
B=mlops-aws-tfstate-dev-<account-id>-ap-southeast-1
terraform -chdir=infra/terraform/persistent init -backend-config="bucket=$B" -backend-config="profile=$AWS_PROFILE"
terraform -chdir=infra/terraform/persistent plan -input=false   # kỳ vọng: No changes
terraform -chdir=infra/terraform/platform init -backend-config="bucket=$B" -backend-config="profile=$AWS_PROFILE"
```

Sau đó `make tf-platform-plan` và `make tf-platform-apply` như bình thường. Đọc plan: chỉ được thêm/sửa tài nguyên platform, không có `destroy`.

## 4. Kubernetes nền, dataset và training

```bash
aws eks update-kubeconfig --profile "$AWS_PROFILE" --region "$AWS_REGION" --name mlops-aws-dev
make k8s-bootstrap
make k8s-verify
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

`k8s-bootstrap` cài Karpenter/Argo CD và NodePools; training Job trên Spot chỉ chạy khi có input. Nếu account thiếu EC2 Spot service-linked role, IAM admin tạo `AWSServiceRoleForEC2Spot` một lần trước Job. `cloud-data-sync` kiểm tra SHA256 và không tự sửa `source_verified=false`. Train Job dùng pipeline cùng local CLI, log run vào cloud MLflow. `make cloud-backup` và `make cloud-restore-check BACKUP_KEY=postgres/<file>.dump` kiểm chứng metadata backup; model artifacts trong bucket riêng cũng phải được giữ.

> Image management mới: chạy `make cloud-images-migrate` một lần cho artifacts cũ; sau đó script tự tính fingerprint và tra ECR, không cần nhập tag/file lock. Các override legacy vẫn được hỗ trợ. Xem [restore và hai dashboard realtime](image-management-and-monitoring.md).

**Dựng lại cluster khi S3 và ECR đã có dữ liệu** (sau một lần teardown): dataset, model artifacts, image và bản backup MLflow vẫn còn, nên không cần `data-download`, `cloud-images-*`, `cloud-data-sync` hay `cloud-train`. `make cloud-deploy` từ chối tạo database rỗng khi S3 có backup, nên phải khôi phục:

```bash
aws s3 ls s3://mlops-aws-mlflow-backups-dev-<account-id>-ap-southeast-1/postgres/ | tail -4
read -rsp 'New cloud MLflow DB password (>=16 ký tự): ' MLFLOW_DB_PASSWORD; echo
export MLFLOW_DB_PASSWORD
RESTORE_KEY=postgres/<timestamp>.dump make cloud-deploy
unset MLFLOW_DB_PASSWORD
make cloud-verify
```

Job restore in snapshot registry (`registered_models: 1`, alias `champion` trỏ version 1) và `cloud-verify` phải báo `"registered_model_count": 1` cùng `M2.3 platform verification passed`. Mật khẩu là mật khẩu mới do bạn đặt, không cần trùng bản cũ; nhớ nó vì các lần deploy sau từ chối nếu khác.

## 5. Serving và GitOps lần đầu

Sau khi cloud Registry có approved version, dùng terminal 1 chạy `make m23-port-forward`. Terminal 2 chạy:

```bash
make serving-export MLFLOW_TRACKING_URI=http://127.0.0.1:5000
make serving-build
make serving-push
```

Thay image trong `deploy/gitops/inference/deployment.yaml` bằng ECR URI@sha256 do push in ra. Đảm bảo label version đúng, chạy `make serving-manifest-check` và `kubectl kustomize deploy/gitops/inference`. Push repository của bạn theo quy trình Git riêng trước khi Argo CD đọc nó. Sau đó review và áp dụng Application manual:

```bash
make canary-addons-deploy
make canary-addons-verify
kubectl apply -f deploy/argocd/inference-application-manual.yaml
kubectl -n argocd get application inference-api -o wide
kubectl -n mlops get deployment,service inference-api
make m32-adoption-check
```

Application manual ở trạng thái `OutOfSync/Missing` cho tới khi sync lần đầu; chạy lệnh dưới (hoặc bấm Sync trên Argo CD UI) rồi chờ Pod Ready, Karpenter cấp node inference mất vài phút. Nếu `deployment.yaml` đã pin một digest có trong ECR của account (ví dụ account dùng chung), không cần build lại image.

```bash
kubectl -n argocd patch application inference-api --type merge -p '{"operation":{"sync":{"revision":"HEAD"}}}'
```

Chỉ chuyển sang `kubectl apply -f deploy/argocd/inference-application-automated.yaml` sau khi desired/live khớp và API Ready. Application phải có `ignoreDifferences` cho `/spec/replicas` và `RespectIgnoreDifferences=true` trước khi HPA xuất hiện. Ngừng dùng `m31-deploy`/`kubectl apply` trực tiếp cho serving sau adoption.

Để release tự động, Terraform OIDC role/Access Entry cần được apply và `deploy/bootstrap/m32-github-release-rbac.yaml` cần được áp dụng một lần qua `kubectl apply -f`. Kiểm tra quyền namespace, connectivity và branch protection, rồi chạy `make release-test` và `make release-run M31_MODEL_NAME=nyc-taxi-trip-duration M31_MODEL_VERSION=1`. Workflow runner có quyền tạm mở EKS public CIDR đúng `/32`; sau run kiểm tra CIDRs đã khôi phục. [Phase 3](phases/phase-03.md) giải thích điều kiện promote và verification.

## 6. HPA và monitoring

Metrics Server là Terraform EKS add-on, không cài trùng. HPA nằm trong GitOps Kustomize; xác nhận Argo CD Synced/Healthy và `kubectl -n mlops get hpa inference-api` có CPU current/target. Chart repositories và values:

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

Cả hai Services là ClusterIP, không có Ingress. Password lấy từ Kubernetes Secret `m33-grafana-admin` khi cần; không đưa vào docs/Git. `make monitoring-load-test M33_VUS=30 M33_RATE=100 M33_DURATION_SECONDS=600` tạo Job có giới hạn tài nguyên; chỉ chạy sau khi kiểm tra capacity và HPA metrics.

## 7. Xác minh và dọn dẹp

Dùng `make check`, `make cloud-verify`, `make release-gitops-verify`, `make monitoring-verify`; đọc [operations](operations.md) để xem API/UI, backup/restore và shutdown. Cleanup theo phạm vi: monitoring trước, release/inference theo GitOps, cloud data sau backup, Karpenter/bootstrap cuối cùng, rồi mới `make tf-platform-down`. Không chạy Terraform destroy persistent/bootstrap khi chưa có kế hoạch dữ liệu. Đừng coi phần hướng dẫn này là bằng chứng tái triển khai: kết quả dev đã ghi trong [evidence](evidence/), account mới cần kiểm chứng riêng.

## 8. Canary và rollback (Phase 4)

Làm sau khi Phase 3 (serving, HPA, monitoring) đã chạy. Chi tiết kiểm chứng ở [phase-04.md](phases/phase-04.md) và [evidence](evidence/phase-04.md).

Chuẩn bị mỗi terminal mới: `export AWS_PROFILE=mlops-dev AWS_REGION=ap-southeast-1` (thiếu thì `aws` báo `NoRegion`). `terraform apply` chỉ gọi API của AWS, nhưng `kubectl` và `helm` cần IP của bạn nằm trong CIDR `/32` của EKS. Nếu mạng ra Internet bằng nhiều IP (kiểm tra: chạy `curl -4fsS https://checkip.amazonaws.com` sáu lần liên tiếp mà ra các IP khác nhau), `/32` sẽ liên tục hỏng; dùng một mạng ổn định (ví dụ hotspot điện thoại, kiểm tra lại bằng cùng phép thử). Chỉ dev/demo có thể dùng đúng `["0.0.0.0/0"]` theo hướng dẫn biến ở trên; sau demo re-apply danh sách `/32` để thu hẹp lại.

1. **Terraform platform** đã gồm `alb_controller.tf` (IAM và Pod Identity cho AWS Load Balancer Controller) và node group `system` 2 node. Với cluster **tạo mới** từ Terraform hiện tại, `min_size = desired_size = 2` ngay từ đầu nên chỉ cần `make tf-platform-apply`. Chỉ khi **nâng cấp một cluster đã tạo ở Phase 3** (node `system` min/desired 1) mới cần lệnh dưới: module EKS bỏ qua `desired_size` trên node group đang chạy, nên nâng `desired` bằng CLI **trước** khi apply `min_size = 2`, nếu không AWS báo `Minimum capacity 2 can't be greater than desired size 1`:
   ```bash
   aws eks update-nodegroup-config --cluster-name mlops-aws-dev --nodegroup-name system --scaling-config minSize=1,maxSize=2,desiredSize=2
   ```
2. **Add-on:** `make canary-addons-deploy` rồi `make canary-addons-verify` (LB Controller 3.6.2, Argo Rollouts 2.43.9). Phải xong trước khi manifest canary được Argo CD đọc; thiếu CRD `Rollout`/`AnalysisTemplate` hoặc IngressClass `alb` thì sync lỗi.
3. **RBAC cho runners:** `kubectl apply -f deploy/bootstrap/m32-github-release-rbac.yaml` và `kubectl apply -f deploy/bootstrap/github-training-rbac.yaml`. Trên cluster mới Role chưa tồn tại cho tới khi áp file này; bản hiện tại thêm quyền đọc `rollouts` và `analysisruns`.
4. **Application:** `kubectl apply -f deploy/argocd/inference-application-automated.yaml` trỏ về `main`. Việc này đặt lại `targetRevision`; nếu template Pod khác bản đang chạy thì Rollouts mở một canary, nên bật tải trước (bước 5).
5. **Tải và quan sát:** `make monitoring-load-test M33_TARGET=alb M33_VUS=20 M33_RATE=40 M33_DURATION_SECONDS=900` (tải theo tốc độ cố định vào ALB internal; gate cần traffic, không có thì `canary-request-rate` inconclusive và Rollout dừng chờ), `make canary-status`, `make canary-split M42_WINDOW=45s`.
6. **Release thật:** nếu thư mục có nhiều remote, `gh repo set-default HaiXon231/mlops-platform-aws` trước; rồi `make release-run M31_MODEL_NAME=<name> M31_MODEL_VERSION=<version>`. EKS public CIDRs dùng danh sách `/32`, hoặc đúng `["0.0.0.0/0"]` cho dev/demo; Terraform áp dụng theo biến đã review. Release workflow hiện tự quản lý bounded traffic Job; áp `deploy/bootstrap/release-traffic-rbac.yaml` cùng RBAC cập nhật trước. Không tạo thêm load thủ công đồng thời. Tải ngoài workflow ở bước5 chỉ dành bootstrap/thay đổi GitOps trực tiếp.
7. **Dọn dẹp Phase 4 (thứ tự bắt buộc).** Application `inference-api` không có finalizer, nên xóa nó **không** xóa Ingress hay ALB; Ingress phải bị xóa trong lúc LB Controller còn chạy thì ALB mới được dọn. ALB còn tồn tại giữ ENI và security group nên VPC không xóa được.

   ```bash
   export AWS_PROFILE=mlops-dev AWS_REGION=ap-southeast-1
   # Đặt TF_VAR_eks_public_access_cidrs theo baseline /32 đã review trước plan/destroy.
   make tf-platform-down
   ```

   Target này sau xác nhận sẽ gọi `canary-platform-cleanup`: xác định ALB bằng Ingress hostname, xác nhận tags Project/cluster, gỡ Application/Ingress, chờ đúng ALB biến mất rồi gỡ Rollout/monitoring/controllers; sau đó backup/restore-verify PostgreSQL, xóa namespace và bootstrap, cuối cùng destroy platform. Không chạy cloud-teardown lặp trước target. Không yêu cầu danh sách ALB/cluster của toàn account trống: kiểm tra tài nguyên của project bằng tags/IDs đã ghi nhận.

   S3 (datasets, model-artifacts, backups, state) và ECR được giữ để dựng lại; bản backup Postgres mới nhất nằm ở `postgres/` trong bucket backups.


## 9. GitHub Actions CI/Training/Release

Source CI chạy không cần AWS credentials, kể cả fork PR. Chạy tương đương bằng `make ci-infrastructure`, `make ci-training`, `make ci-serving`, `make ci-gitops`, `make check`. Terraform init/validate CI dùng backend=false trong TF_DATA_DIR tạm; không cần đọc S3 state. Serving tests tự tạo model synthetic, không cần dataset/artifacts Git-ignored.

Terraform giữ release role address cũ và thêm training role riêng cùng EKS Access Entry group `mlops-github-training`. Đặt `github_oidc_subject` đúng subject **main branch** của repository; tài khoản dùng immutable subjects có thể khác subject GitHub mặc định. Không tạo OIDC provider thứ hai nếu account đã có provider; trên account mới, owner cần bootstrap provider GitHub một lần trước platform apply. Không chuyển trust sang wildcard mọi branch.

Sau platform apply, áp dụng các namespace RBAC files: `deploy/bootstrap/m32-github-release-rbac.yaml`, `deploy/bootstrap/github-training-rbac.yaml` và `deploy/bootstrap/release-traffic-rbac.yaml` (namespace traffic cô lập/quota). Cấu hình GitHub repository Variables (không phải secrets):

| Variable | Giá trị |
| --- | --- |
| `AWS_ACCOUNT_ID`, `AWS_REGION`, `EKS_CLUSTER_NAME` | Account/region/cluster của project |
| `AWS_ROLE_RELEASE`, `AWS_ROLE_TRAIN` | Terraform outputs `m32_github_release_role_arn`, `github_training_role_arn` |
| `EXPECTED_REPOSITORY_ID`, `EXPECTED_OWNER_ID` | IDs thực từ GitHub API; không tái sử dụng IDs dev cho fork |
| `INFERENCE_ECR_REPOSITORY`, `TRAINING_ECR_REPOSITORY` | ECR repository URLs của persistent outputs, không có tag/digest |
| `DATA_BUCKET` | Persistent datasets bucket |

`make train-run TRAIN_CONFIG=configs/training.yaml` chỉ dispatch cloud training. Muốn tuning, commit config mới dưới configs/ với cùng split/seed/filter/sample/evaluation identity, chỉ thay model parameters; không hạ validation threshold hoặc dùng test set. Job ghi `MLOPS_TRAINING_RESULT=`; runner đọc successful Pod, kiểm tra artifacts/Registry rồi báo approved hoặc rejected. Rejected là một kết quả training hợp lệ, không phải cloud infrastructure failure. Cleanup chỉ xóa Job của run, giữ Registry/artifacts và ECR image làm đầu vào/truy vết.

`make release-run M31_MODEL_NAME=<name> M31_MODEL_VERSION=<version>` nhận version đã approved; không tự train. Smoke kiểm tra exact name/version/release/checksum/run/source SHA trước traffic. Gate serving-error chỉ đếm 5xx; 422 của client vẫn hiện metrics nhưng không reject candidate. Dispatch tùy chọn `canary_test_cpu=100m` chỉ dùng cho E2E latency: resources của candidate template bị giới hạn, stable ReplicaSet giữ nguyên. Mặc định off; normal release sau đó khôi phục CPU gốc nếu còn test annotations. Phải có tải hợp lệ qua ALB và ghi outcome thực; không khẳng định test sẽ fail nếu tải không đủ. Không dùng invalid payload để chứng minh model/server lỗi.

Cả hai workflows serialize endpoint updates bằng chung concurrency group; cleanup always() khôi phục baseline CIDRs. Runner bị kill/cancel đột ngột vẫn có thể không cleanup; đối chiếu baseline trong run summary, giữ public/private endpoint modes và các admin /32. Chỉ dùng `["0.0.0.0/0"]` cho dev/demo theo hướng dẫn trên. Branch protection chặn commit/revert phải xử lý theo quy trình Git được phép; workflow không bypass hoặc force push.

Nếu cluster đã absent, bootstrap platform/MLflow từ backup trước dispatch; chỉ cài IAM roles không tạo EKS Access Entries/RBAC hoặc phục hồi Registry. Các outputs/state/backup keys cần kiểm tra lại, không dùng snapshot cũ làm live state.

### Automatic mode — bước cấu hình bổ sung

Source mới giữ ba workflows và manual dispatch, thêm reusable CI→Training→Release. Xem [automated-pipeline.md](automated-pipeline.md) trước khi bật. Mặc định không có automatic cloud job; chưa apply namespace/RBAC hoặc chạy cloud verification trong lần phát triển source này.

| Variable mới | Ý nghĩa |
|---|---|
| `AUTO_MLOPS_ENABLED` | Unset/`false` tắt; chỉ chuỗi`true` bật auto cho trusted main push sau CI success |
| `AUTO_MLOPS_BASELINE_SHA` | Full40hex SHA main có training inputs đã review/evaluate; baseline ban đầu và acknowledgment sau maintenance reconciliation |

Auto config nằm trong source`ci.yml`, mặc định`configs/training.yaml`. Trước khi bật: merge source/CI xanh với auto off; áp hai release RBAC manifests ở trên khi được phép; kiểm dedicated identities, quota/capacity, Registry/Argo/ALB/Prometheus và quyền bot commit/revert theo branch protection. Không mở IAM trust mới hoặc bypass protection. Sau khi bật, thay đổi training trên main tự train; approved mới release đúng version, rejected giữ champion. Không cần dispatch từng lần.

Không coi branch Source CI xanh là whole cloud pipeline đã thành công: Final CI status độc lập; phải xem Automatic MLOps/terminal checkpoint và release result. Shared mutation lock vẫn serialize manual/auto CIDRs. Không cancel run đang chạy chỉ để nhường run mới; xử lý blocked/stale theo runbook.
