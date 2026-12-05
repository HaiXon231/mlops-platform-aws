# Live Demo Runbook

Bốn lần chạy, kích hoạt và quan sát bằng giao diện: **GitHub Actions, MLflow, Argo CD, Grafana, AWS Console**. Terminal chỉ dùng để kết nối và (S5) bắn tải. Bảng "xem gì ở đâu": [DEMO_MATRIX.md](DEMO_MATRIX.md).

| Demo | Kích hoạt | Kết quả phải thấy | Thời lượng đo thật |
|---|---|---|---|
| S1 Training Rejected | Cloud Training, `configs/demo-rejected.yaml` | Gate **rejected**, release **skipped**, champion giữ nguyên | ~4 phút |
| S2+S3 Approved → Canary → Champion | Cloud Training, `configs/demo-candidate.yaml`, `demo_mode` ✓, `demo_champion_version=2` | Approved → version mới → canary 10%/50% → promote → champion mới | ~17 phút |
| S4 Failed Canary | Approved Model Release, `canary_test_cpu=100m` | AnalysisRun **Failed** (P95) → abort → commit **Revert** → stable cũ | ~12 phút |
| S5 HPA | `make monitoring-load-test …` | CPU vượt 60% → replicas 1→3 → hết tải → về 1 | ~12 phút |

Đã kiểm chứng trên AWS ngày 30/11/2026 (link run trong [DEMO_MATRIX.md](DEMO_MATRIX.md#kết-quả-kiểm-chứng-cloud-30112026)).

---

## A. Chuẩn bị hạ tầng (một lần, khi cluster đã bị teardown)

Chạy tại root repository. Các bước tạo tài nguyên tính phí (EKS, NAT, EC2).

```bash
export AWS_PROFILE=mlops-dev AWS_REGION=ap-southeast-1
aws login                                   # nếu session hết hạn
export TF_VAR_aws_profile=mlops-dev
export TF_VAR_eks_public_access_cidrs='["0.0.0.0/0"]'   # CHỈ dev/demo, xem mục "Sau demo"
make tf-platform-init
make tf-platform-plan                        # phải là chỉ "to add", không destroy
make tf-platform-apply                       # ~15-20 phút
aws eks update-kubeconfig --name mlops-aws-dev --region ap-southeast-1
make k8s-bootstrap && make k8s-verify        # Karpenter, Argo CD
make canary-addons-deploy && make canary-addons-verify   # LB Controller, Argo Rollouts
```

Mật khẩu DB MLflow / Grafana đặt trong shell, không đưa vào Git (bản đã dùng nằm ở `~/.config/mlops-demo/secrets.env`, quyền 600):

```bash
set -a; . ~/.config/mlops-demo/secrets.env; set +a
aws s3 ls s3://mlops-aws-mlflow-backups-dev-160616607747-ap-southeast-1/postgres/ | sort | tail -2   # chọn bản .dump mới nhất
RESTORE_KEY=postgres/<file>.dump make cloud-deploy     # PostgreSQL + restore Registry + MLflow
kubectl apply -f deploy/bootstrap/github-training-rbac.yaml \
              -f deploy/bootstrap/m32-github-release-rbac.yaml \
              -f deploy/bootstrap/release-traffic-rbac.yaml
make monitoring-deploy                                  # Prometheus + Grafana + dashboards
kubectl apply -f deploy/argocd/inference-application-automated.yaml   # serving theo GitOps
make ui-tunnels
make champion VERSION=<version đang serving> EXECUTE=1  # champion khớp model đang chạy
make cloud-verify && make monitoring-verify
```

Không cần train lại hay build lại image: datasets, model artifacts, ECR images và backup Registry được giữ trong S3/ECR persistent. Kiểm tra version đang serving tại `http://127.0.0.1:8000/model-info`.

## B. Mở ứng dụng trong ngày demo

```bash
export AWS_PROFILE=mlops-dev AWS_REGION=ap-southeast-1
aws sts get-caller-identity || aws login
aws eks update-kubeconfig --name mlops-aws-dev --region ap-southeast-1
make ui-tunnels                       # 5 tunnel tự phục hồi, chạy nền
make ui-tunnels ACTION=status         # đợi ~30s đến khi cả 5 dòng UP
```

| Giao diện | URL | Đăng nhập |
|---|---|---|
| GitHub Actions | https://github.com/HaiXon231/mlops-platform-aws/actions | tài khoản GitHub |
| MLflow | http://127.0.0.1:5000 | không cần |
| Argo CD | https://127.0.0.1:8443 (chấp nhận cảnh báo chứng chỉ) | `admin` / lệnh bên dưới |
| Grafana | http://127.0.0.1:3000 | `admin` / lệnh bên dưới |
| FastAPI | http://127.0.0.1:8000/docs | không cần |
| AWS EKS | Console → EKS → `mlops-aws-dev` → Resources / Compute | tài khoản AWS |

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n monitoring get secret m33-grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

**Hệ thống sẵn sàng khi:** Argo CD app `inference-api` = Synced/Healthy; MLflow → Models → `nyc-taxi-trip-duration` có alias `champion` bằng version trong `/model-info`; Grafana → dashboard **Inference Load & HPA** có dữ liệu; `kubectl -n mlops get hpa inference-api` hiện `1` replica.

Tunnel tự kết nối lại khi workflow đổi cấu hình EKS hoặc Pod bị thay trong canary; nếu một trang lỗi, chờ ~30 giây rồi Reload.

---

## C. Từng scenario

Chạy **tuần tự**. Chỉ bắt đầu scenario sau khi điều kiện "Chuyển tiếp khi" của scenario trước đạt.

### S1 — Training Rejected (~4 phút)

1. **GitHub → Actions → Cloud Training → Run workflow.**
2. Nhập: Branch `main` · `training_config` = `configs/demo-rejected.yaml` (1 cây, 2 lá) · `demo_mode` = ✓ · `demo_champion_version` = *(để trống)*. Bấm **Run workflow**.
3. **Quan sát:**
   - GitHub Actions: `plan` → `MLOps Cloud Training` (build image, Spot Job, verify). Mở step *Build, train on Spot and verify Registry decision* để thấy tên Job `mlops-training-gh-…`.
   - AWS EC2 / EKS: một node **spot** xuất hiện rồi bị thu hồi sau khi train xong.
   - MLflow → Experiments → `nyc-taxi-trip-duration`: run mới, tag `validation_status = rejected`, metric `validation.model.mae_minutes` ≈ **7.86**.
4. **Thành công khi:** run ✅; Summary ghi `Validation decision: **rejected**`; job `release` **skipped** dù `demo_mode` bật; MLflow → Models không có version mới; alias `champion` không đổi; Argo CD không đổi.
5. **Chuyển tiếp khi:** run đã kết thúc.

### S2+S3 — Approved → Release → Canary → Champion (~17 phút)

1. **GitHub → Actions → Cloud Training → Run workflow.**
2. Nhập: Branch `main` · `training_config` = `configs/demo-candidate.yaml` · `demo_mode` = ✓ · `demo_champion_version` = `2`. Bấm **Run workflow**.
   - `demo_champion_version` đặt mốc so sánh của gate về v2 (MAE 3.6949; ngưỡng mới ≤ 3.6580). Candidate (3000 cây/255 lá) cho MAE ≈ 3.6139, tốt hơn cả champion hiện tại nhưng chưa đủ 1% so với nó; gate vẫn đánh giá thật, chỉ mốc tham chiếu thay đổi. Nói rõ điều này khi trình bày.
3. **Quan sát theo thứ tự:**
   - GitHub Actions: Summary của `MLOps Cloud Training` có khối *Demo champion alias staging* (champion → v2) rồi `Validation decision: **approved**` với version mới. Job `release / release` tự chạy trong **cùng run**.
   - MLflow → Models: version mới READY, tag `validation_status = approved`.
   - Argo CD → `inference-api`: commit mới `m32: release m32-<run>-1 by digest`; cây Rollout có ReplicaSet mới cạnh stable; hai AnalysisRun xuất hiện.
   - Grafana → **Canary Deployment & Performance**: *Request Rate by ReplicaSet* thêm một đường ~10% rồi ~50%; *P95 Latency* hai đường gần nhau.
4. **Thành công khi:** run ✅ (cả `MLOps Cloud Training` và `release / release`); hai AnalysisRun **Successful**; Argo CD chỉ còn ReplicaSet mới, Synced/Healthy; MLflow alias `champion` = version mới; `http://127.0.0.1:8000/model-info` trả về version mới.
5. **Chuyển tiếp khi:** run ✅ và champion = version đang serving.

Mỗi lần chạy lại tạo một version mới (cùng trọng số, khác số version) — bình thường.

### S4 — Failed Canary & Rollback (~12 phút)

1. **GitHub → Actions → Approved Model Release → Run workflow.**
2. Nhập: Branch `main` · `model_name` = `nyc-taxi-trip-duration` · `model_version` = **version champion hiện tại** (vừa tạo ở S2+S3, xem `/model-info`) · `canary_test_cpu` = `100m`. Bấm **Run workflow**.
3. **Quan sát:**
   - Argo CD: commit `m32: release …`; ReplicaSet canary mới. Bấm Pod canary → *Live Manifest*: `cpu: 100m` (stable vẫn `250m`/`1`).
   - Grafana → **Canary Deployment & Performance**: P95 của canary vọt lên ~2 s (ngưỡng 0.5 s).
   - Argo CD: AnalysisRun nền chuyển **Failed** (`p95-latency-seconds`, `p95-latency-vs-stable`); Rollout **Degraded/Aborted**, trọng số về 0; vài phút sau commit **`Revert "m32: release …"`**, app Synced/Healthy trở lại.
4. **Thành công khi:** run kết thúc **❌ có chủ đích** (Summary: *Canary rejected … champion alias was NOT changed*); smoke AnalysisRun Successful, AnalysisRun nền Failed vì P95 (5xx = 0); commit Revert có trên `main`; Argo CD chỉ còn ReplicaSet stable cũ; champion và `/model-info` **không đổi**.
   - Nếu run ❌ nhưng **không** có commit release/Revert hoặc AnalysisRun Failed → lỗi hạ tầng, không phải kết quả demo; xem log run.
5. **Chuyển tiếp khi:** đã có commit Revert, Argo Synced/Healthy, **và** `kubectl -n mlops get hpa inference-api` về **1** replica (sau canary, HPA giữ replica thêm ~1–2 phút).

### S5 — HPA Autoscaling (~12 phút)

1. Kiểm tra HPA đang 1 replica: Grafana → **Inference Load & HPA** → *HPA Replicas* = 1 (hoặc `kubectl -n mlops get hpa inference-api`).
2. Terminal (root repo):
   ```bash
   make monitoring-load-test M33_TARGET=service M33_VUS=30 M33_RATE=100 M33_DURATION_SECONDS=300
   ```
3. **Quan sát:**
   - Grafana → **Inference Load & HPA**: *Request Throughput* lên ~70 RPS (k6 nhắm 100 RPS; 3 Pod ở `maxReplicas` bão hòa CPU nên k6 bỏ bớt request — bình thường); *CPU Utilization vs HPA Target* vượt vạch 60%; *HPA Replicas Current/Desired* 1 → 3; *P95 Latency*.
   - Argo CD: số Pod của ReplicaSet stable tăng lên 3.
   - AWS EKS → Compute / EC2: node inference (on-demand) chạy các Pod; Karpenter thêm node nếu thiếu chỗ.
4. **Thành công khi:** desired/current replicas tăng khi CPU vượt 60%; lệnh k6 kết thúc với `http_req_failed 0.00%`; sau khi hết tải khoảng 1–2 phút (stabilizationWindowSeconds=60, cộng chu kỳ đo CPU của HPA) replicas về **1**.

---

## Sau demo

- **Champion** đã là version vừa release (khớp serving); không cần khôi phục. Nếu dừng giữa S2+S3 (champion đang là v2 nhưng chưa release): `make champion VERSION=<version đang serving> EXECUTE=1`.
- **Thu hẹp EKS endpoint** (bắt buộc khi xong kiểm thử): `export TF_VAR_eks_public_access_cidrs="[\"$(curl -4fsS https://checkip.amazonaws.com)/32\"]"` rồi `make tf-platform-plan && make tf-platform-apply`. IAM, OIDC, Access Entries và RBAC không bị thay đổi bởi chế độ mở; workflow tự nhận biết `/32` và trở lại cơ chế mở/khôi phục IP runner.
- **Dừng tunnel:** `make ui-tunnels ACTION=stop`.
- **Teardown** (tính phí theo giờ): `make tf-platform-down` — backup PostgreSQL lên S3 trước khi xóa; S3/ECR persistent được giữ.
