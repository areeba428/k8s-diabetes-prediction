"""Promote a registered model version from Staging to Production and make it
the `champion`.

The version must be in Staging and its test metrics (tagged by the pipeline's
register step) must pass the same quality gate the pipeline used. Older
Production versions are archived, so exactly one version is in Production and
the `champion` alias points at it. Serving loads models:/<name>@champion.

Usage:
    MLFLOW_TRACKING_URI=http://localhost:5001 \
        .venv/bin/python scripts/promote_model.py [--name diabetes-classifier] [--version N]

Without --version, the newest version in Staging is promoted.
"""

import argparse
import datetime
import sys

from mlflow import MlflowClient

MIN_PR_AUC = 0.50
MIN_RECALL = 0.70


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--name", default="diabetes-classifier")
    parser.add_argument("--version", help="version to promote; default: newest in Staging")
    parser.add_argument("--alias", default="champion")
    args = parser.parse_args()

    client = MlflowClient()
    if args.version:
        mv = client.get_model_version(args.name, args.version)
    else:
        staging = client.get_latest_versions(args.name, stages=["Staging"])
        if not staging:
            print(f"No version of {args.name} is in Staging", file=sys.stderr)
            return 1
        mv = staging[0]

    if mv.current_stage != "Staging":
        print(f"Version {mv.version} is in {mv.current_stage}, not Staging", file=sys.stderr)
        return 1

    pr_auc = float(mv.tags.get("test_pr_auc", "nan"))
    recall = float(mv.tags.get("test_recall", "nan"))
    if not (pr_auc >= MIN_PR_AUC and recall >= MIN_RECALL):
        print(f"Version {mv.version} fails the gate: PR-AUC {pr_auc}, recall {recall}",
              file=sys.stderr)
        return 1

    client.transition_model_version_stage(args.name, mv.version, stage="Production",
                                          archive_existing_versions=True)
    client.set_registered_model_alias(args.name, args.alias, mv.version)
    client.set_model_version_tag(args.name, mv.version, "promoted_at",
                                 datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"))

    # Read back what serving will resolve.
    by_alias = client.get_model_version_by_alias(args.name, args.alias)
    production = client.get_latest_versions(args.name, stages=["Production"])
    assert by_alias.version == mv.version, "alias does not point at the promoted version"
    assert [v.version for v in production] == [mv.version], "Production is not the promoted version"

    print(f"{args.name} version {mv.version}: stage {by_alias.current_stage}, "
          f"alias @{args.alias}, run {by_alias.run_id}")
    print(f"  test PR-AUC {pr_auc:.4f}, recall {recall:.4f}, "
          f"precision {by_alias.tags.get('test_precision')}, F1 {by_alias.tags.get('test_f1')}")
    print(f"  models:/{args.name}@{args.alias} -> version {by_alias.version}")
    print(f"  models:/{args.name}/Production -> version {production[0].version}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
