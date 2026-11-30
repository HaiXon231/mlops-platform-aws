from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


def test_platform_iam_roles_are_scoped_and_persistent_buckets_are_reused():
    platform = (ROOT / "infra/terraform/platform/mlops.tf").read_text()
    persistent = (ROOT / "infra/terraform/persistent/main.tf").read_text()
    assert 'data "aws_s3_bucket" "mlops"' in platform
    assert 'resource "aws_s3_bucket"' not in platform
    assert '"s3:GetObject"' in platform and '"s3:PutObject"' in platform
    assert '"s3:DeleteObject"' not in platform and '"s3:*"' not in platform
    assert '"aws:RequestTag/kubernetes-service-account"' in platform
    assert 'AmazonEBSCSIDriverEKSClusterScopedPolicy' in platform
    assert 'mlflow    = "mlops-aws-mlflow-' in persistent
    assert 'force_delete         = false' in persistent


def test_teardown_requires_backup_and_restore_verification_before_pvc_delete():
    script = (ROOT / "scripts/m23-teardown.sh").read_text()
    assert script.index('m23-job.sh\" backup') < script.index('m23-job.sh\" verify') < script.index('delete pvc data-postgres-0')
    makefile = (ROOT / "Makefile").read_text()
    target = makefile.split("tf-platform-down:\n", 1)[1].split("\nk8s-bootstrap:", 1)[0]
    assert target.index('m23-teardown') < target.index('k8s-cleanup') < target.index('$(PLATFORM_DIR) destroy')


def test_eks_cidr_validation_accepts_only_hosts_or_exact_dev_open_list(tmp_path):
    import json
    import shutil
    import subprocess
    import pytest

    terraform = shutil.which('terraform')
    if not terraform:
        pytest.skip('Terraform is not installed')
    # Evaluate the actual variable validation without AWS providers, modules or backend.
    (tmp_path/'variables.tf').write_text((ROOT/'infra/terraform/platform/variables.tf').read_text())
    cases = [(['0.0.0.0/0'], True), (['203.0.113.9/32'], True),
             (['203.0.113.9/32', '198.51.100.2/32'], True), ([], False),
             (['203.0.113.0/24'], False), (['0.0.0.0/0', '203.0.113.9/32'], False),
             (['0.0.0.0/0', '0.0.0.0/0'], False), (['::/32'], False), (['invalid'], False)]
    for cidrs, accepted in cases:
        result = subprocess.run([terraform, f'-chdir={tmp_path}', 'plan', '-input=false', '-lock=false',
                                 '-refresh=false', '-no-color', '-var=eks_public_access_cidrs='+json.dumps(cidrs)],
                                capture_output=True, text=True, timeout=30)
        assert (result.returncode == 0) is accepted, (cidrs, result.stdout, result.stderr)
        if not accepted:
            assert 'Invalid value for variable' in result.stderr
