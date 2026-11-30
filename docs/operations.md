# Vận hành và kiểm chứng

Chạy tại repository root với `AWS_PROFILE` đúng account, `AWS_REGION=ap-southeast-1` và kubeconfig trỏ đến cluster cần kiểm tra. `make help` mô tả các targets; [setup](setup.md) là trình tự dựng mới. Lệnh port-forward chiếm terminal cho đến khi nhấn Ctrl-C.

## Kiểm tra trạng thái thường ngày

```bash
aws sts get-caller-identity
aws eks describe-cluster --name mlops-aws-dev --query 'cluster.{status:status,cidrs:resourcesVpcConfig.publicAccessCidrs}'
kubectl -n argocd get application inference-api -o wide
kubectl -n mlops get deployment/inference-api deployment/mlflow statefulset/postgres
kubectl -n mlops get hpa inference-api -o wide
kubectl -n mlops top pods -l app=inference-api
kubectl get nodeclaims
make cloud-verify
make monitoring-verify
```

Nếu `kubectl` timeout, so IP egress hiện tại với CIDRs của EKS và kiểm tra kubeconfig; IP có thể đổi giữa hai lần gọi. Tùy chọn `["0.0.0.0/0"]` chỉ dành dev/demo; xem [setup](setup.md) để áp dụng và thu hẹp lại bằng `/32`. Trước Terraform plan, truyền danh sách CIDRs live đã review để tránh ghi đè thay đổi quản trị: `export TF_VAR_eks_public_access_cidrs="$(aws eks describe-cluster --name mlops-aws-dev --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output json)"`. Nếu cần thay CIDR, review cả CIDRs đang có và plan trước apply.

## FastAPI và model

Terminal 1: `make serving-port-forward`. Terminal 2:

```bash
curl -fsS http://127.0.0.1:8000/readyz
curl -fsS http://127.0.0.1:8000/model-info
curl -fsS -H 'Content-Type: application/json' \
  -d '{"pickup_location_id":1,"dropoff_location_id":2,"pickup_datetime":"2025-04-07T16:00:00Z"}' \
  http://127.0.0.1:8000/predict
curl -fsS http://127.0.0.1:8000/metrics
```

`http://127.0.0.1:8000/docs` mở Swagger. Model được load khi process start; `/readyz` thất bại nếu load không thành công. Request cần location IDs 1–263 và timestamp có timezone. Model/version/release/checksum xem ở `/model-info`; so với labels, annotations và image digest trong Deployment. Không gán `champion` bằng tay để chữa một release verification thất bại.

Cloud MLflow UI: `make m23-port-forward` rồi mở `http://127.0.0.1:5000`. Nếu Compose cũng đang nghe cổng 5000, chọn cổng local khác bằng `kubectl -n mlops port-forward service/mlflow 15000:5000` để chắc chắn đọc cloud Registry. Alias check cần tunnel cloud: `make release-promotion-verify M32_CLOUD_MLFLOW_URI=http://127.0.0.1:15000`.

## GitOps và release

Release model đã approved: `make release-test` rồi `make release-run M31_MODEL_NAME=<name> M31_MODEL_VERSION=<explicit-version>`. Xem `gh run list --workflow release.yml --limit 5` và run summary; phải có Registry version/run ID, artifact checksum, ECR digest, một GitOps commit, Argo CD revision, Pod imageID, prediction và champion read-back. `make release-gitops-verify` chỉ đọc cluster. Direct push bị branch protection từ chối sẽ để image trong ECR nhưng không promote; giải quyết quy trình merge rồi dispatch lại, không force push.

Nếu workflow bị gián đoạn, kiểm tra EKS `publicAccessCidrs` đã bằng danh sách ban đầu trong GitHub run summary. CIDR recovery script giữ snapshot ở runner và bước cleanup `always()`; runner bị hủy đột ngột vẫn có thể cần khôi phục thủ công. Giữ public/private endpoints và tất cả admin CIDRs. Không dùng `kubectl apply` trực tiếp cho serving do Argo CD quản lý.

Argo CD UI: `make argocd-port-forward` rồi mở `https://127.0.0.1:8080`. Password/SSO tuân theo cấu hình cluster, không nằm trong repository. Application `inference-api` phải Synced/Healthy và sở hữu các resources trong serving Kustomize path (Deployment template, Rollout, hai Services, Ingress, AnalysisTemplates, HPA) trong `mlops`.

## Canary (Phase 4)

Add-on: `make canary-addons-deploy` rồi `make canary-addons-verify` (LB Controller và Argo Rollouts, cần Terraform platform đã apply). Quan sát: `make canary-status` (Rollout, AnalysisRun, ALB), `make canary-split M42_WINDOW=45s` (tỷ lệ request theo ReplicaSet, cửa sổ phải nằm trong một bước canary). Tải qua ALB: `make monitoring-load-test M33_TARGET=alb` (biến tải là `LOAD_*`, tốc độ cố định). Rollout `Paused` do AnalysisRun `Inconclusive` cần xem `kubectl -n mlops get analysisrun.argoproj.io <tên> -o yaml`; `Degraded` có thể không có `status.abort` khi chỉ là `ProgressDeadlineExceeded`. Không dùng tải 422 làm bằng chứng serving failure: gate hiện chỉ xét 5xx. Để thử latency failure riêng candidate ở E2E, dispatch release với `canary_test_cpu=100m` có chủ đích và tải hợp lệ qua ALB; kiểm tra gates/outcome thực. Khôi phục Git sau canary hỏng bằng `git revert` commit đã đổi template, không sửa Rollout bằng tay vì Argo CD `selfHeal` sẽ ghi đè.

Dọn dẹp (lệnh đầy đủ ở [setup.md mục 8, bước 7](setup.md#8-canary-và-rollback-phase-4)): xóa Application **không** xóa Ingress/ALB vì Application không có finalizer; xóa Ingress và Rollout, **chờ ALB biến mất** trước `make canary-addons-cleanup` và `make tf-platform-down`; ALB còn tồn tại giữ ENI/security group và chặn xóa VPC. Public API EKS nhận danh sách `/32`, hoặc đúng `["0.0.0.0/0"]` chỉ cho dev/demo; Terraform áp dụng theo biến đã review, và workflow giữ nguyên endpoint mở khi cleanup.

## Monitoring và load test

Terminal riêng:

```bash
kubectl -n monitoring port-forward service/m33-prometheus-server 9090:80
kubectl -n monitoring port-forward service/m33-grafana 3000:80
```

Prometheus tại `http://127.0.0.1:9090/targets`; target `inference-api` của mỗi Running Pod phải UP. Grafana tại `http://127.0.0.1:3000/d/m33-inference/inference-api`, username `admin`. Lấy password qua Kubernetes Secret khi được phép: `kubectl -n monitoring get secret m33-grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode`. Dashboard có request rate, P95 latency, error rate và Pod scrape status. Status panel là Prometheus `up`, không thay thế Kubernetes readiness.

```bash
kubectl -n mlops get hpa inference-api -w
kubectl -n mlops top pods -l app=inference-api
make monitoring-load-test M33_VUS=10 M33_RATE=20 M33_DURATION_SECONDS=300
```

Chỉ tăng tải trong giới hạn `M33_VUS<=50`, `M33_RATE<=200`, `M33_DURATION_SECONDS<=900` khi system/inference nodes ổn định. HPA target 60% của request 250m CPU/Pod, min1/max3. Quan sát `kubectl -n mlops describe hpa inference-api`, Deployment replicas và `kubectl get nodeclaims`. Sau tải, chờ stabilization 300 giây cộng HPA sync để xác nhận scale-in. Bài test dev đã chứng minh 1→3→1 Pods, nhưng traffic tập trung vào Pod cũ nên chưa chứng minh tăng thông lượng.

## Backup, khôi phục và dọn dẹp

```bash
make cloud-backup
make cloud-restore-check BACKUP_KEY=postgres/<timestamp>.dump
```

Cloud backup là PostgreSQL dump + metadata/checksum ở S3; model artifacts lưu ở bucket S3 khác. Restore check chỉ thử vào database tạm. Primary restore khi tạo PVC mới phải dùng `RESTORE_KEY` với `make cloud-deploy`; script từ chối ghi lên database đang chạy hoặc tạo DB rỗng khi S3 đã có backup. Local Compose có `make mlflow-backup` và `make mlflow-restore-check BACKUP_FILE=backups/<file>.dump`; Docker volume artifacts cần backup riêng.

Thứ tự cleanup khi **thực sự muốn dừng môi trường**: xác nhận dữ liệu và image cần giữ; gỡ monitoring bằng `make monitoring-cleanup`; xử lý Application/serving theo GitOps; chạy `make cloud-teardown` (backup/verify rồi **xóa toàn bộ namespace `mlops`, gồm inference và PostgreSQL/PVC**); `make k8s-cleanup` khi không còn workloads; cuối cùng review destroy và chạy `make tf-platform-down`. Target platform down tự gọi cloud teardown/k8s cleanup; không gọi lặp một cách máy móc. Persistent S3/ECR và bootstrap Terraform state không thuộc platform destroy. `make m31-cleanup` là lệnh thủ công cũ, không dùng khi Argo CD đang sở hữu serving. Không chạy `docker compose down -v` nếu cần giữ local MLflow data.

## Lỗi hay gặp

- AWS token/profile sai: `aws sts get-caller-identity`, kiểm tra `AWS_PROFILE` và quyền IAM.
- EKS timeout: kiểm tra kubeconfig, API CIDRs và IP egress hiện tại.
- Pod Pending: `kubectl -n mlops describe pod <pod>`, node labels/taints, PVC/AZ, NodePool/NodeClaim.
- HPA `<unknown>`: Metrics Server add-on, `kubectl top` và CPU requests.
- Grafana Pending khi upgrade: chart dùng `Recreate` vì system node không đủ request cho hai Pods; dashboard ConfigMap được poll 30 giây.
- MLflow 403 qua tunnel: xác nhận đang dùng cloud service và Host header hợp lệ; xem logs MLflow.


## Failure boundaries của workflows

Chỉ kết quả canary bị từ chối (exit 3) mới kích hoạt guarded revert trong release. Inconclusive/timeout, main di chuyển, API/Registry verification lỗi sau promotion, mất runner/network không được coi là rollback đã hoàn tất. Khi đó đọc run log, Rollout/AnalysisRun, Application revision, stable/current hashes và exact imageID; không đổi champion thủ công để che lỗi. `m32_verify.py` mặc định có thể promote alias, không dùng như lệnh read-only; dùng `m32_champion_info.py` để đọc.

`make tf-platform-down` hiện tích hợp cleanup Phase 4 trước cloud teardown. Kiểm tra đúng project ALB qua Ingress và tags, chờ controller dọn trước khi gỡ controller. Legacy `m31-deploy`/`m31-cleanup` đã bị vô hiệu hóa để tránh bỏ qua quyền sở hữu GitOps. Không chạy cleanup hoặc backup mới chỉ để đọc status.

## Vận hành CI → Training → Release tự động

Cơ chế và các lệnh enable/setup được mô tả trong [automated pipeline](automated-pipeline.md). Auto mặc định tắt; manual dispatch vẫn hoạt động. Khi bật, theo dõi **cùng Source CI run** và các nested jobs plan/train/release/checkpoint, không tìm hai dispatch run IDs mới.

- `no-training-change`/auto off/PR là skip hợp lệ; CI failure không được vào AWS.
- `rejected` là model gate decision hợp lệ: không approved version mới, không release/champion update.
- `stale` giữ baseline chưa xử lý cho latest main; không phát hành source SHA cũ.
- `blocked`, thiếu/mất/expired checkpoint: dừng auto retry cùng inputs. Đọc intent/checkpoint, training logs/Registry, release expected/result, Argo actual revision và CIDRs; recovery bằng manual workflows khi có kế hoạch. Chỉ cập nhật baseline sau reconciliation có bằng chứng; không xóa evidence lịch sử hoặc nâng baseline để che failure.
- Canary rejectedexit3 vẫn dùng abort + guarded Git revert + stable verification. Timeout/Inconclusive/generator/network/verification/cleanup failure không có bảo đảm tự rollback; champion có thể đã đổi hợp lệ trước lỗi cleanup cuối.

Release traffic ở namespace`mlops-release-traffic`,40RPS/20VUs/600s, Jobdeadline660s vàTTL300s. Không chạy thêm`make monitoring-load-test` đồng thời release workflow. Xem logs`canary-traffic.log` trong release artifact và Pod logs nếu còn; generator budget khác application gates. Thiếu traffic/NaN không được tự coi là pass.

Trước khi dừng platform, đặt auto flagfalse để chặn runs mới, chờ jobs đang chạy và cleanup/CIDR restore. Kiểm Jobs/Pods trong namespace traffic, xác nhận exact run-owned workload đã dọn; không delete namespace nếu có dữ liệu/nguồn lực ngoài load scope. Namespace/quota/RBAC không tự tạo EC2 hoặc persistent data, nhưng tải có thể khiến HPA/Karpenter scale trong giới hạn hiện hữu. Thứ tự gỡ Ingress/ALB trước controllers/EKS và backup persistent data vẫn giữ nguyên.

Happy path automatic đã GitHub/AWS verified ngày 18/11/2026 ([run 44220667678](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/44220667678)); đã bổ sung [automatic Rejected](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/44240966510) và [manual shared Release rollback](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/44256392109); timeout/network/terminalInconclusive và automaticparentcheckpoint sau ReleaseFailure chưa thử cloud. Các số liệu và502/503 ngày16/11 là lịch sử, không được thay bằng giả định “fully automated nên không còn lỗi”.

## Image identity và monitoring mới

Xem [hướng dẫn image refs/digest lock, restore và hai dashboard realtime](image-management-and-monitoring.md). `monitoring-deploy` tự provision **Inference Load & HPA** và **Canary Deployment & Performance**, đồng thời lưu dashboard CSV trước khi recreate Grafana. `monitoring-verify` kiểm tra cả hai UID và PromQL targets; không cần chạy Training/Release E2E.
