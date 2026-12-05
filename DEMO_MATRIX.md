# Demo Observation Matrix

Mỗi ô là **màn hình cần mở** và **điều nó chứng minh**. Thao tác kích hoạt nằm trong [DEMO_RUNBOOK.md](DEMO_RUNBOOK.md). Ô "—" nghĩa là màn hình đó không có giá trị chứng minh cho scenario.

## Theo giai đoạn

| Scenario / giai đoạn | GitHub Actions | MLflow | Argo CD / Argo Rollouts | Grafana | AWS EKS / EC2 |
|---|---|---|---|---|---|
| **S1** train | Run *Cloud Training*: `plan` → `MLOps Cloud Training` | — | — | — | Node **spot** (Lifecycle `spot`) xuất hiện rồi bị thu hồi |
| **S1** gate | Summary `Validation decision: **rejected**`; `release` **skipped** dù `demo_mode` bật | Run mới `validation_status=rejected`, MAE ≈ 7.86; **không** có version mới; `champion` không đổi | App vẫn Synced/Healthy, không có commit mới | — | — |
| **S2+S3** staging | Summary *Demo champion alias staging* (champion → v2) | Alias `champion` chuyển sang v2 | — | — | — |
| **S2+S3** train + gate | Summary `approved`, version mới; job `release / release` tự chạy trong cùng run | Version mới READY, `validation_status=approved`, MAE ≈ 3.6139 vs mốc v2 3.6949 | — | — | Node spot cho training |
| **S2+S3** release + canary | Step *Export, build, deploy, verify and promote*: ECR digest, GitOps commit | — | Commit `m32: release …`; ReplicaSet canary cạnh stable; AnalysisRun smoke + gate | *Canary Deployment & Performance*: request rate canary ~10% → ~50%; P95 hai bản gần nhau | — |
| **S2+S3** promotion | Run ✅ | `champion` = version mới | Hai AnalysisRun **Successful**; chỉ còn ReplicaSet mới; Synced/Healthy | — | — |
| **S4** fault | Run *Approved Model Release* (`canary_test_cpu=100m`) | — | Pod canary *Live Manifest* `cpu: 100m`, stable `250m/1` | — | — |
| **S4** analysis | — | — | AnalysisRun nền **Failed** (`p95-latency-seconds`, `p95-latency-vs-stable`); smoke Successful; Rollout **Degraded / abort** ở 10% | P95 canary ~2 s vượt 0.5 s; 5xx = 0 | — |
| **S4** rollback | Run ❌ có chủ đích; Summary *Canary rejected … champion NOT changed* | `champion` **không đổi** | Commit `Revert "m32: release …"`; trở về ReplicaSet stable; Synced/Healthy | Traffic về 100% stable | — |
| **S5** load | (kích hoạt từ terminal) | — | Số Pod ReplicaSet stable 1 → 3 | *Inference Load & HPA*: throughput, CPU vượt vạch 60%, replicas 1 → 3, P95 | Pods trên node inference on-demand |
| **S5** scale-in | — | — | Pod về 1 | Replicas 3 → 1 sau ~1–2 phút hết tải | — |

FastAPI (`http://127.0.0.1:8000/model-info`) dùng để xác nhận nhanh version đang phục vụ sau S2+S3 (version mới) và sau S4 (không đổi).

## Kết quả kiểm chứng cloud (30/11/2026)

Hạ tầng dựng lại từ Terraform state rỗng: platform 97 resources, EKS public endpoint `0.0.0.0/0` (dev), Registry restore từ `postgres/20261122T095455902725Z.dump` (4 versions, 9 runs), serving v4 qua GitOps, champion đặt về v4 trước khi chạy.

| Demo | Run | Kết quả thật | Trạng thái |
|---|---|---|---|
| S1 | [46450876482](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/46450876482) · 4m08s | rejected, MAE 7.862168; `release` skipped (`demo_mode` bật); Registry vẫn v1–v4; champion v4 | **PASS** |
| S2+S3 | [46453729553](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/46453729553) · 16m33s | champion → v2; approved **v6** (MAE 3.613921 vs 3.694947); GitOps `e79806a`; smoke + gate Successful (9 lần đo: 5xx 0, P95 0.036–0.043 s, canary 0.93 → 20.2 req/s); champion **v6**; serving v6 | **PASS** |
| S4 | [46457300616](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/46457300616) · 12m17s | candidate 100m vs stable 250m/1; gate Failed: P95 2.32 / 1.84 s, vs-stable +2.22 / +1.76; abort ở 10%; Revert `7207e82`; serving + champion v6 | **PASS** |
| S5 | k6 30 VUs / 100 RPS / 300 s | CPU 396% → replicas **1 → 3** sau ~58 s; giữ 3 (maxReplicas) với CPU ~130%; 20 869 requests, 0% lỗi, ~69.5 RPS thực đạt, P95 498 ms; về **1** sau ~350 s hết tải | **PASS** |

Ghi chú từ quá trình kiểm chứng:

- Lần chạy S2+S3 đầu ([46451866135](https://github.com/HaiXon231/mlops-platform-aws/actions/runs/46451866135)) tạo **v5 approved** nhưng release dừng ở *Source regression checks* (một test Terraform bị skip trên runner không có Terraform). Đã sửa (`f6f01c9`) rồi chạy lại; v5 là version approved chưa từng được release.
- Lần đo S5 đầu bắt đầu khi HPA còn 3 replica sau S4, nên không thấy scale-out; chỉ tính lần chạy lại từ 1 replica. Vì vậy runbook yêu cầu đợi HPA về 1 trước S5.
- S5 chưa đạt 100 RPS: 3 Pod ở `maxReplicas` bão hòa CPU; Karpenter không cần thêm node (3 Pod vừa một node t3.large).
