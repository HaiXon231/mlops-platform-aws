"""Terraform-backed checks; run by `make ci-infrastructure`, where Terraform is installed."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def test_eks_cidr_validation_accepts_only_hosts_or_exact_dev_open_list(tmp_path):
    import json
    import shutil
    import subprocess

    terraform = shutil.which('terraform')
    assert terraform, 'Terraform is required (run via make ci-infrastructure)'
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
