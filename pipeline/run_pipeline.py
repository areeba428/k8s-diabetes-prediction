"""Compile the pipeline, upload it to Kubeflow Pipelines, run it and wait.

Needs the KFP UI forwarded to localhost:
    kubectl --context diabetes -n kubeflow port-forward svc/ml-pipeline-ui 8085:80

Usage:
    .venv/bin/python pipeline/run_pipeline.py [--host http://localhost:8085]
"""

import argparse
import datetime
import pathlib
import sys

import kfp
from kfp import compiler

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from diabetes_pipeline import diabetes_pipeline  # noqa: E402

PIPELINE_NAME = "diabetes-training"
EXPERIMENT_NAME = "diabetes-prediction"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="http://localhost:8085")
    parser.add_argument("--timeout", type=int, default=3600, help="seconds to wait for the run")
    args = parser.parse_args()

    package = pathlib.Path(__file__).parent / "compiled" / "diabetes_pipeline.yaml"
    package.parent.mkdir(exist_ok=True)
    compiler.Compiler().compile(diabetes_pipeline, str(package))

    client = kfp.Client(host=args.host)
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")

    pipeline_id = client.get_pipeline_id(PIPELINE_NAME)
    if pipeline_id is None:
        pipeline = client.upload_pipeline(str(package), pipeline_name=PIPELINE_NAME,
                                          description="Preprocess, train, evaluate, register")
        pipeline_id = pipeline.pipeline_id
        version_id = client.list_pipeline_versions(pipeline_id).pipeline_versions[0].pipeline_version_id
    else:
        version = client.upload_pipeline_version(str(package), pipeline_version_name=stamp,
                                                 pipeline_id=pipeline_id)
        version_id = version.pipeline_version_id

    experiment = client.create_experiment(EXPERIMENT_NAME)
    run = client.run_pipeline(experiment_id=experiment.experiment_id, job_name=f"train-{stamp}",
                              pipeline_id=pipeline_id, version_id=version_id)
    print(f"Run {run.run_id} started: {args.host}/#/runs/details/{run.run_id}", flush=True)

    result = client.wait_for_run_completion(run.run_id, timeout=args.timeout)
    print(f"Run {run.run_id} finished: {result.state}")
    return 0 if result.state == "SUCCEEDED" else 1


if __name__ == "__main__":
    sys.exit(main())
