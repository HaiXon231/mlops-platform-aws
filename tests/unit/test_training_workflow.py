"""Cloud training contracts without AWS credentials or developer artifacts."""
import importlib.util
import json
from pathlib import Path

import pytest
from mlflow import MlflowClient
from training.tracking import TrackingConfig, import_run

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('training_result', ROOT/'scripts/training_result.py')
results = importlib.util.module_from_spec(spec)
spec.loader.exec_module(results)


@pytest.mark.parametrize("threshold,status", [(0.01,"approved"),(0.999999,"rejected")])
def test_result_verifies_persisted_artifacts_and_approval(training_run, tmp_path, monkeypatch, threshold, status):
    import hashlib
    from training.gate import validation_dataset_key
    monkeypatch.chdir(tmp_path)
    uri=f'sqlite:///{tmp_path / "tracking.db"}'
    tracking=import_run(training_run,uri,TrackingConfig('quality','quality-model',threshold))
    manifest=json.loads((training_run/'manifest.json').read_text())
    schema=json.loads((training_run/'feature_schema.json').read_text())
    metrics=json.loads((training_run/'metrics.json').read_text())
    payload={'tracking':tracking,'source_run_id':manifest['run_id'],
             'artifact_checksum':hashlib.sha256((training_run/'model.txt').read_bytes()).hexdigest(),
             'source_manifest_sha256':hashlib.sha256((training_run/'manifest.json').read_bytes()).hexdigest(),
             'validation_dataset_key':validation_dataset_key(manifest,schema),
             'validation_mae_minutes':metrics['validation']['model']['mae_minutes']}
    client=MlflowClient(tracking_uri=uri)
    assert results.verify(payload,client,'quality-model')['validation_status']==status
    payload['artifact_checksum']='0'*64
    with pytest.raises(ValueError,match='differs'):
        results.verify(payload,client,'quality-model')
    # An existing version whose approval was changed must not be reported approved by idempotent import.
    if status == 'approved':
        client.set_model_version_tag('quality-model',tracking['model_version'],'validation_status','rejected')
        with pytest.raises(ValueError,match='approved'):
            import_run(training_run,uri,TrackingConfig('quality','quality-model',threshold))


def test_result_extraction_is_exact_and_does_not_accept_partial_logs():
    assert results.extract('log\nMLOPS_TRAINING_RESULT={"tracking":{}}\n')=={'tracking':{}}
    for logs in ('', 'MLOPS_TRAINING_RESULT={}\nMLOPS_TRAINING_RESULT={}\n'):
        with pytest.raises(ValueError,match='exactly one'):
            results.extract(logs)


def test_config_keeps_evaluation_identity():
    results.validate_config(ROOT/'configs/training.yaml')
    with pytest.raises(ValueError,match='committed'):
        results.validate_config(ROOT/'README.md')


def test_job_is_spot_and_workflow_is_digest_pinned_and_cleanup_scoped():
    script=(ROOT/'scripts/train_workflow.sh').read_text()
    assert 'TRAINING_IMAGE="$repo@$digest"' in script
    assert 'wait_m23_job "$job" 7800' in script
    assert 'delete "job/$job"' in script
    assert 'service/mlflow' in script and 'training_result.py verify' in script
    assert 'gh workflow run' not in script and 'set_registered_model_alias' not in script


@pytest.mark.parametrize('staging_exit', [0, 2])
def test_champion_staging_finishes_before_job_creation(tmp_path, staging_exit):
    import os
    import subprocess
    import sys

    # Run the actual script through Job creation, replacing only command boundaries.
    script = (ROOT/'scripts/train_workflow.sh').read_text().split('# Reuse the existing bounded Job', 1)[0]
    bin_dir = tmp_path/'bin'
    bin_dir.mkdir()
    events = tmp_path/'events'
    stubs = {
        'python3': f'''#!/bin/bash
case "$1" in
  scripts/workflow_guard.py) exit 0 ;;
  scripts/m23-render.py) echo manifest ;;
  *) exec {sys.executable} "$@" ;;
esac
''',
        'uv': f'''#!/bin/bash
case "$*" in
  *champion_alias.py*) echo stage >> "$EVENTS"; echo '{{"after": "2"}}'; exit {staging_exit} ;;
  *"python -c"*) echo taxi-model ;;
esac
''',
        'aws': '''#!/bin/bash
case "$*" in
  *get-caller-identity*) echo 123456789012 ;;
  *describe-images*) printf 'sha256:%064d\\n' 0 ;;
esac
''',
        'docker': '#!/bin/bash\ncat >/dev/null\n',
        'curl': '#!/bin/bash\nexit 0\n',
        'kubectl': '''#!/bin/bash
case "$*" in
  *port-forward*) trap 'echo tunnel-closed >> "$EVENTS"; exit 0' TERM; echo tunnel-open >> "$EVENTS"; while :; do sleep 0.1; done ;;
  *create*) cat >/dev/null; echo create >> "$EVENTS" ;;
  *delete*) echo delete >> "$EVENTS" ;;
esac
''',
    }
    for name, contents in stubs.items():
        path = bin_dir/name
        path.write_text(contents)
        path.chmod(0o700)
    env = dict(os.environ, PATH=f'{bin_dir}:{os.environ["PATH"]}', EVENTS=str(events),
               GITHUB_RUN_ID='10', GITHUB_RUN_ATTEMPT='1', RUNNER_TEMP=str(tmp_path),
               AWS_REGION='ap-southeast-1', DATA_BUCKET='mlops-aws-datasets-dev',
               DEMO_CHAMPION_VERSION='2', GITHUB_STEP_SUMMARY=str(tmp_path/'summary'))
    result = subprocess.run(['bash', '-c', script], cwd=ROOT, env=env, capture_output=True, text=True, timeout=30)
    assert result.returncode == staging_exit, result.stderr
    observed = events.read_text().splitlines()
    assert 'stage' in observed and 'tunnel-closed' in observed
    assert '"after": "2"' in (tmp_path/'summary').read_text()
    if staging_exit:
        assert 'create' not in observed
    else:
        assert observed.index('stage') < observed.index('tunnel-closed') < observed.index('create')


@pytest.mark.parametrize('name', ['candidate', 'rejected'])
def test_demo_configs_keep_evaluation_identity_and_only_change_model(name):
    import yaml
    baseline = yaml.safe_load((ROOT/'configs/training.yaml').read_text())
    path = ROOT/f'configs/demo-{name}.yaml'
    demo = yaml.safe_load(path.read_text())
    assert demo.pop('model') != baseline.pop('model')
    assert demo == baseline
    results.validate_config(path)
