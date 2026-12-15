"""Runs the four pipeline steps locally on the real dataset.

Each KFP component's plain Python function is called directly, with a
temporary local MLflow store standing in for the cluster server. This checks
the step code before it is sent to Kubeflow.
"""

import hashlib
import pathlib
import sys

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "pipeline"))

import diabetes_pipeline as dp  # noqa: E402

DATA = ROOT / "data" / "diabetes.csv"


class Artifact:
    """Minimal stand-in for a KFP artifact: a path, metadata and metrics."""

    def __init__(self, path):
        self.path = str(path)
        self.metadata = {}
        self.metrics = {}

    def log_metric(self, name, value):
        self.metrics[name] = value

    def log_confusion_matrix(self, categories, matrix):
        self.metrics["confusion_matrix"] = (categories, matrix)


@pytest.fixture(scope="module")
def split(tmp_path_factory):
    tmp = tmp_path_factory.mktemp("data")
    train, test, stats = Artifact(tmp / "train.csv"), Artifact(tmp / "test.csv"), Artifact(None)
    out = dp.preprocess.python_func(
        data_url=DATA.as_uri(), expected_sha256=dp.DATA_SHA256, test_size=0.25, seed=42,
        train_data=train, test_data=test, data_stats=stats,
    )
    return train, test, stats, out


def test_dataset_hash_matches_pinned_value():
    assert hashlib.sha256(DATA.read_bytes()).hexdigest() == dp.DATA_SHA256


def test_preprocess_stratified_split(split):
    _, _, stats, out = split
    assert out.rows == 999
    assert stats.metrics["train_rows"] + stats.metrics["test_rows"] == 999
    assert stats.metrics["test_positives"] == 20
    train_rate = stats.metrics["train_positives"] / stats.metrics["train_rows"]
    test_rate = stats.metrics["test_positives"] / stats.metrics["test_rows"]
    assert abs(train_rate - test_rate) < 0.01


def test_preprocess_rejects_wrong_hash(tmp_path):
    with pytest.raises(ValueError, match="hash"):
        dp.preprocess.python_func(
            data_url=DATA.as_uri(), expected_sha256="0" * 64, test_size=0.25, seed=42,
            train_data=Artifact(tmp_path / "a"), test_data=Artifact(tmp_path / "b"),
            data_stats=Artifact(None),
        )


def test_train_evaluate_register_end_to_end(split, tmp_path):
    train, test, _, _ = split
    uri = (tmp_path / "mlruns").as_uri()

    trained = dp.train.python_func(
        train_data=train, mlflow_tracking_uri=uri, experiment_name="local-test",
        target_recall=0.8, seed=42, data_sha256=dp.DATA_SHA256, kfp_run_id="local-test-run",
        model_requirements=dp.MODEL_REQUIREMENTS, cv_metrics=Artifact(None),
    )
    assert trained.model_type in {"logistic_regression", "random_forest", "hist_gradient_boosting"}
    assert 0.0 < trained.threshold < 1.0

    ev = dp.evaluate.python_func(
        test_data=test, mlflow_tracking_uri=uri, run_id=trained.run_id,
        test_metrics=Artifact(None), confusion=Artifact(None),
    )
    for value in (ev.pr_auc, ev.recall, ev.precision, ev.f1):
        assert 0.0 <= value <= 1.0
    assert ev.prevalence == pytest.approx(20 / 250)

    version = dp.register.python_func(
        mlflow_tracking_uri=uri, run_id=trained.run_id, model_name="local-test-model",
        pr_auc=ev.pr_auc, recall=ev.recall, precision=ev.precision, f1=ev.f1,
        prevalence=ev.prevalence, min_pr_auc=0.0, min_recall=0.0, kfp_run_id="local-test-run",
    )
    assert version == "1"
    print(f"\nlocal: {trained.model_type} threshold={trained.threshold:.4f} "
          f"pr_auc={ev.pr_auc:.4f} recall={ev.recall:.4f} "
          f"precision={ev.precision:.4f} f1={ev.f1:.4f}")


def test_register_refuses_model_below_gate():
    with pytest.raises(RuntimeError, match="Quality gate failed"):
        dp.register.python_func(
            mlflow_tracking_uri="unused", run_id="unused", model_name="unused",
            pr_auc=0.05, recall=0.4, precision=0.1, f1=0.1, prevalence=0.08,
            min_pr_auc=0.5, min_recall=0.7, kfp_run_id="unused",
        )


def test_pipeline_compiles(tmp_path):
    from kfp import compiler

    out = tmp_path / "p.yaml"
    compiler.Compiler().compile(dp.diabetes_pipeline, str(out))
    text = out.read_text()
    for step in ("preprocess", "train", "evaluate", "register"):
        assert f"exec-{step}" in text


def test_frontend_sends_the_model_features():
    """The page's form and request columns must match the model's input features."""
    import re

    html = (ROOT / "frontend" / "index.html").read_text()
    features = ["gender", "age", "hypertension", "heart_disease",
                "smoking_history", "bmi", "HbA1c_level", "blood_glucose_level"]
    for name in features:
        assert f'id="{name}"' in html, f"form has no field {name}"
    sent = re.search(r"const FEATURES = \[(.*?)\];", html, re.S).group(1)
    assert re.findall(r'"([^"]+)"', sent) == features
    smoking = set(re.findall(r'<option value="([^"]+)">', html.split('id="smoking_history"')[1].split("</select>")[0]))
    assert smoking == {"never", "former", "current", "not current", "ever", "No Info"}
