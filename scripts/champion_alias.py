"""Stage an approved MLflow champion alias; dry-run unless --execute is given.

The target must be READY/approved and keep the current champion's evaluation identity.
Execution re-reads the alias before moving it and verifies the result afterwards.
This changes the gate reference, not the serving image.
"""
from __future__ import annotations

import argparse
import json
import re
from typing import Any

from mlflow import MlflowClient
from mlflow.exceptions import MlflowException

ALIAS = "champion"


def _version(client, model: str, number: str) -> dict:
    v = client.get_model_version(model, number)
    tags = v.tags or {}
    mae = tags.get("validation_mae_minutes")
    return {"version": str(v.version), "status": v.status, "run_id": v.run_id,
            "validation_status": tags.get("validation_status"),
            "validation_mae_minutes": float(mae) if mae else None,
            "validation_dataset_key": tags.get("validation_dataset_key"),
            "validation_metric_definition": tags.get("validation_metric_definition")}


def current(client, model: str) -> dict | None:
    try:
        v = client.get_model_version_by_alias(model, ALIAS)
    except MlflowException as error:
        if not (error.error_code == "RESOURCE_DOES_NOT_EXIST" or
                (error.error_code == "INVALID_PARAMETER_VALUE" and
                 str(error) == f"Registered model alias {ALIAS} not found.")):
            raise
        return None
    return _version(client, model, str(v.version))


def plan(client, model: str, target: str) -> dict[str, Any]:
    """Read-only: what would change and whether it is safe."""
    if not re.fullmatch(r"[1-9][0-9]*", target):
        raise ValueError("version must be a positive numeric version")
    before = current(client, model)
    try:
        after = _version(client, model, target)
    except MlflowException as error:
        if error.error_code != "RESOURCE_DOES_NOT_EXIST":
            raise
        after = None
    errors, notes = [], []
    if after is None:
        errors.append(f"version {target} does not exist")
    else:
        if after["status"] != "READY" or after["validation_status"] != "approved":
            errors.append(f"version {target} is {after['status']}/{after['validation_status']}; must be READY/approved")
        if before and (not after["validation_dataset_key"] or not after["validation_metric_definition"] or
                       after["validation_dataset_key"] != before["validation_dataset_key"] or
                       after["validation_metric_definition"] != before["validation_metric_definition"]):
            errors.append("target uses a different validation dataset/metric than the current champion; "
                          "the cloud gate would refuse to compare")
    noop = bool(before and after and before["version"] == after["version"])
    if noop:
        notes.append(f"champion is already v{target}; nothing to do")
    else:
        notes.append(f"gate reference becomes v{target}; serving image stays unchanged until release")
    return {"model": model, "before": before, "after": after, "errors": errors, "notes": notes, "noop": noop}


def apply(client, model: str, target: str, expected_before: str | None) -> dict[str, Any]:
    result = plan(client, model, target)
    if result["errors"]:
        raise ValueError("; ".join(result["errors"]))
    actual = (current(client, model) or {}).get("version")
    if actual != expected_before:
        raise RuntimeError(f"champion changed from v{expected_before} to v{actual} since the plan; re-run the plan")
    if result["noop"]:
        return result
    client.set_registered_model_alias(model, ALIAS, target)
    confirmed = current(client, model)
    if not confirmed or confirmed["version"] != target:
        raise RuntimeError(f"read-back failed: champion is {confirmed and confirmed['version']}, expected {target}")
    return result | {"applied": True, "confirmed": confirmed}


def main(argv=None, client=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tracking-uri", required=True)
    parser.add_argument("--model-name", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--execute", action="store_true")
    args = parser.parse_args(argv)
    try:
        if client is None:
            client = MlflowClient(tracking_uri=args.tracking_uri)
        result = plan(client, args.model_name, args.version)
        if args.execute and not result["errors"]:
            result = apply(client, args.model_name, args.version, (result["before"] or {}).get("version"))
        result["dry_run"] = not args.execute
    except Exception as error:
        print(json.dumps({"before": None, "after": None, "notes": [], "errors": [str(error)]}))
        return 2
    print(json.dumps(result, indent=2, allow_nan=False))
    return 2 if result["errors"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
