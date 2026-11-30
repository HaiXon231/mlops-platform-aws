"""Champion alias safety and CLI behavior without a live MLflow server."""
import importlib.util
import json
from pathlib import Path
from types import SimpleNamespace

import pytest
from mlflow.exceptions import MlflowException
from mlflow.protos.databricks_pb2 import INTERNAL_ERROR, RESOURCE_DOES_NOT_EXIST

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('champion_alias', ROOT/'scripts/champion_alias.py')
champion = importlib.util.module_from_spec(spec)
spec.loader.exec_module(champion)
KEY, METRIC = 'c48a6e66', 'validation_mae_minutes:v1:mean_abs_error:cleaned_seeded_month_sample'


def tags(mae, status='approved', key=KEY, metric=METRIC):
    return {'validation_status': status, 'validation_mae_minutes': str(mae),
            'validation_dataset_key': key, 'validation_metric_definition': metric}


class FakeMlflow:
    def __init__(self):
        self.versions = {'2': ('READY', tags(3.6949)), '3': ('READY', tags(3.6445)),
                         '5': ('READY', tags(9.9, status='rejected')), '6': ('READY', tags(3.5, key='other')),
                         '7': ('PENDING_REGISTRATION', tags(3.5)), '8': ('READY', tags(3.5, metric='other')),
                         '9': ('READY', tags(3.5, key=None))}
        self.alias, self.sets = '3', []

    def get_model_version(self, model, number):
        if number not in self.versions:
            raise MlflowException('missing version', error_code=RESOURCE_DOES_NOT_EXIST)
        status, metadata = self.versions[number]
        return SimpleNamespace(version=number, status=status, run_id='r'+number, tags=metadata)

    def get_model_version_by_alias(self, model, alias):
        return SimpleNamespace(version=self.alias)

    def set_registered_model_alias(self, model, alias, version):
        self.sets.append(version)
        self.alias = version


@pytest.fixture
def client():
    return FakeMlflow()


@pytest.mark.parametrize('target,error', [('4', 'does not exist'), ('5', 'must be READY/approved'),
                                          ('7', 'must be READY/approved'), ('6', 'different validation dataset'),
                                          ('8', 'different validation dataset'), ('9', 'different validation dataset')])
def test_unsafe_targets_refused(client, target, error):
    assert any(error in e for e in champion.plan(client, 'm', target)['errors'])
    with pytest.raises(ValueError, match=error):
        champion.apply(client, 'm', target, '3')
    assert client.sets == []


def test_apply_reads_back(client):
    result = champion.apply(client, 'm', '2', '3')
    assert result['confirmed']['version'] == '2' and client.sets == ['2']


def test_optimistic_check_immediately_before_move(client, monkeypatch):
    original = client.get_model_version_by_alias
    calls = 0
    def read(*args):
        nonlocal calls
        calls += 1
        if calls == 2:
            client.alias = '2'
        return original(*args)
    monkeypatch.setattr(client, 'get_model_version_by_alias', read)
    with pytest.raises(RuntimeError, match='since the plan'):
        champion.apply(client, 'm', '2', '3')
    assert client.sets == []


def test_apply_refuses_stale_plan(client):
    with pytest.raises(RuntimeError, match='since the plan'):
        champion.apply(client, 'm', '2', '1')
    assert client.sets == []


def test_failed_readback_is_an_error(client, monkeypatch):
    monkeypatch.setattr(client, 'set_registered_model_alias', lambda *args: None)
    with pytest.raises(RuntimeError, match='read-back failed'):
        champion.apply(client, 'm', '2', '3')


def test_noop(client):
    assert champion.apply(client, 'm', '3', '3')['noop']
    assert client.sets == []


def test_cli_dry_run_default_and_execute(client, capsys):
    argv = ['--tracking-uri', 'http://localhost:5000', '--model-name', 'm', '--version', '2']
    assert champion.main(argv, client) == 0 and client.sets == []
    result = json.loads(capsys.readouterr().out)
    assert result['dry_run'] and result['before']['version'] == '3' and result['after']['version'] == '2'
    assert champion.main(argv+['--execute'], client) == 0 and client.alias == '2'
    assert json.loads(capsys.readouterr().out)['confirmed']['version'] == '2'
    assert champion.main(argv[:-1]+['5', '--execute'], client) == 2
    assert json.loads(capsys.readouterr().out)['errors']


@pytest.mark.parametrize('target', ['0', '-1', '01', 'latest', '2;echo unsafe'])
def test_numeric_version_required(client, target):
    with pytest.raises(ValueError, match='positive numeric'):
        champion.plan(client, 'm', target)


def test_registry_read_errors_do_not_look_like_missing_champion(client, monkeypatch):
    def fail(*args):
        raise MlflowException('unavailable', error_code=INTERNAL_ERROR)
    monkeypatch.setattr(client, 'get_model_version_by_alias', fail)
    with pytest.raises(MlflowException):
        champion.apply(client, 'm', '2', None)
    assert client.sets == []
