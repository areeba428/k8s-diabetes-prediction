"""Kubeflow Pipelines (KFP 2.18.3) training pipeline for diabetes prediction.

Four steps, each in its own pod:

1. preprocess: download the pinned dataset, check its hash and schema, and
   split it into stratified train and test sets.
2. train: compare candidate models with repeated stratified cross-validation
   on the training set only, pick the best by PR-AUC, choose the decision
   threshold on out-of-fold predictions, and log the model to MLflow.
3. evaluate: load the logged MLflow model and score it once on the held-out
   test set: precision, recall, F1, PR-AUC, ROC-AUC, confusion matrix.
4. register: if the test metrics pass the quality gate, register the model
   in the MLflow Model Registry and move the new version to Staging.

The positive class is about 8% of rows, so accuracy is not used to judge or
select models. Each component is self-contained because KFP ships its source
to a fresh pod of the MLflow 2.22.1 image, which already has every package;
only kfp itself is installed, from the in-cluster package cache, never PyPI.
"""

from typing import List, NamedTuple

from kfp import compiler, dsl, kubernetes
from kfp.dsl import Dataset, Input, Metrics, ClassificationMetrics, Output

# The official MLflow 2.22.1 image (Python 3.10) already contains every
# package the steps use: mlflow 2.22.1, scikit-learn 1.7.0, pandas 2.2.3,
# numpy 2.2.6, cloudpickle 3.1.1. The node already holds it for the MLflow
# server, so steps install nothing except kfp itself (from the package cache).
BASE_IMAGE = "ghcr.io/mlflow/mlflow:v2.22.1"
STEP_NODE = "diabetes-m02"

# Written into the logged model so serving installs the same versions.
MODEL_REQUIREMENTS = ["mlflow==2.22.1", "scikit-learn==1.7.0", "pandas==2.2.3",
                      "numpy==2.2.6", "cloudpickle==3.1.1"]

# The dataset as committed in 6cbc057, so every run trains on the same bytes.
DATA_URL = (
    "https://raw.githubusercontent.com/areeba428/k8s-diabetes-prediction/"
    "6cbc057/data/diabetes.csv"
)
DATA_SHA256 = "eaead5eb8af66fe782e220051c3c582993b75d83b47afd8018fa2488896c6720"

MLFLOW_TRACKING_URI = "http://mlflow.mlflow.svc.cluster.local:5000"

# Terraform output package_cache_url: wheels for every package above.
PACKAGE_CACHE_HOST = "package-cache.package-cache.svc.cluster.local"
PACKAGE_CACHE_URL = f"http://{PACKAGE_CACHE_HOST}:8000/"
MLFLOW_EXPERIMENT = "diabetes-prediction"
MODEL_NAME = "diabetes-classifier"


@dsl.component(base_image=BASE_IMAGE)
def preprocess(
    data_url: str,
    expected_sha256: str,
    test_size: float,
    seed: int,
    train_data: Output[Dataset],
    test_data: Output[Dataset],
    data_stats: Output[Metrics],
) -> NamedTuple("PreprocessOutputs", [("rows", int), ("positive_rate", float)]):
    import hashlib
    import io
    import urllib.request
    from collections import namedtuple

    import pandas as pd
    from sklearn.model_selection import train_test_split

    features = [
        "gender", "age", "hypertension", "heart_disease",
        "smoking_history", "bmi", "HbA1c_level", "blood_glucose_level",
    ]
    target = "diabetes"

    with urllib.request.urlopen(data_url, timeout=60) as response:
        raw = response.read()
    digest = hashlib.sha256(raw).hexdigest()
    if digest != expected_sha256:
        raise ValueError(f"Dataset hash {digest} does not match {expected_sha256}")

    df = pd.read_csv(io.BytesIO(raw))
    missing = set(features + [target]) - set(df.columns)
    if missing:
        raise ValueError(f"Dataset is missing columns: {sorted(missing)}")
    df = df[features + [target]]
    if df.isna().any().any():
        raise ValueError("Dataset has missing values")
    if not set(df[target].unique()) <= {0, 1}:
        raise ValueError("Target must be 0 or 1")

    duplicates = int(df.duplicated().sum())
    df = df.drop_duplicates().reset_index(drop=True)

    train_df, test_df = train_test_split(
        df, test_size=test_size, stratify=df[target], random_state=seed
    )
    train_df.to_csv(train_data.path, index=False)
    test_df.to_csv(test_data.path, index=False)

    stats = {
        "rows": len(df),
        "duplicates_dropped": duplicates,
        "positive_rate": float(df[target].mean()),
        "train_rows": len(train_df),
        "train_positives": int(train_df[target].sum()),
        "test_rows": len(test_df),
        "test_positives": int(test_df[target].sum()),
    }
    for name, value in stats.items():
        data_stats.log_metric(name, value)
    train_data.metadata.update({"rows": len(train_df), "sha256": digest})
    test_data.metadata.update({"rows": len(test_df), "sha256": digest})
    print(stats)

    outputs = namedtuple("PreprocessOutputs", ["rows", "positive_rate"])
    return outputs(len(df), float(df[target].mean()))


@dsl.component(base_image=BASE_IMAGE)
def train(
    train_data: Input[Dataset],
    mlflow_tracking_uri: str,
    experiment_name: str,
    target_recall: float,
    seed: int,
    data_sha256: str,
    kfp_run_id: str,
    model_requirements: List[str],
    cv_metrics: Output[Metrics],
) -> NamedTuple("TrainOutputs", [("run_id", str), ("model_type", str), ("threshold", float)]):
    from collections import namedtuple

    import mlflow
    import numpy as np
    import pandas as pd
    from mlflow.models import infer_signature
    from sklearn.base import clone
    from sklearn.compose import ColumnTransformer
    from sklearn.ensemble import HistGradientBoostingClassifier, RandomForestClassifier
    from sklearn.linear_model import LogisticRegression
    from sklearn.metrics import precision_recall_curve
    from sklearn.model_selection import (
        RepeatedStratifiedKFold, StratifiedKFold, cross_val_predict, cross_validate,
    )
    from sklearn.pipeline import Pipeline
    from sklearn.preprocessing import OneHotEncoder, StandardScaler

    numeric = ["age", "hypertension", "heart_disease", "bmi", "HbA1c_level", "blood_glucose_level"]
    categorical = ["gender", "smoking_history"]
    features = ["gender", "age", "hypertension", "heart_disease",
                "smoking_history", "bmi", "HbA1c_level", "blood_glucose_level"]

    df = pd.read_csv(train_data.path)
    # Numeric features are floats in the model signature, so clients may send
    # 1 or 1.0 and 140 or 140.5 without a schema error at serving time.
    X = df[features].astype({c: "float64" for c in numeric})
    y = df["diabetes"]

    def make_pipeline(classifier):
        prep = ColumnTransformer([
            ("num", StandardScaler(), numeric),
            ("cat", OneHotEncoder(handle_unknown="ignore"), categorical),
        ])
        return Pipeline([("prep", prep), ("clf", classifier)])

    candidates = {
        "logistic_regression": make_pipeline(
            LogisticRegression(class_weight="balanced", max_iter=2000, random_state=seed)),
        "random_forest": make_pipeline(
            RandomForestClassifier(n_estimators=300, min_samples_leaf=2,
                                   class_weight="balanced_subsample",
                                   random_state=seed, n_jobs=1)),
        "hist_gradient_boosting": make_pipeline(
            HistGradientBoostingClassifier(class_weight="balanced", max_iter=200,
                                           learning_rate=0.05, random_state=seed)),
    }

    # Model choice uses only the training set: 5 folds x 3 repeats.
    cv = RepeatedStratifiedKFold(n_splits=5, n_repeats=3, random_state=seed)
    scoring = {"pr_auc": "average_precision", "roc_auc": "roc_auc",
               "recall": "recall", "precision": "precision", "f1": "f1"}
    results = {}
    for name, model in candidates.items():
        scores = cross_validate(model, X, y, cv=cv, scoring=scoring, n_jobs=1)
        results[name] = {k: float(np.mean(scores[f"test_{k}"])) for k in scoring}
        results[name]["pr_auc_std"] = float(np.std(scores["test_pr_auc"]))
        print(name, results[name])

    best_name = max(results, key=lambda n: results[n]["pr_auc"])
    best = candidates[best_name]

    # Threshold from out-of-fold probabilities on the training set: the
    # highest-F1 threshold that still reaches target_recall. Missing a
    # diabetic patient costs more than a false alarm. The test set is not
    # touched here.
    oof = cross_val_predict(clone(best), X, y, method="predict_proba",
                            cv=StratifiedKFold(5, shuffle=True, random_state=seed))[:, 1]
    precision, recall, thresholds = precision_recall_curve(y, oof)
    precision, recall = precision[:-1], recall[:-1]
    f1 = np.divide(2 * precision * recall, precision + recall,
                   out=np.zeros_like(precision), where=(precision + recall) > 0)
    eligible = recall >= target_recall
    idx = int(np.argmax(np.where(eligible, f1, -1.0))) if eligible.any() else int(np.argmax(f1))
    threshold = float(thresholds[idx])
    oof_stats = {"oof_precision": float(precision[idx]), "oof_recall": float(recall[idx]),
                 "oof_f1": float(f1[idx])}

    best.fit(X, y)

    class DiabetesModel(mlflow.pyfunc.PythonModel):
        """Returns the probability of diabetes and the label at the tuned threshold."""

        def __init__(self, pipeline, threshold, features, numeric):
            self.pipeline = pipeline
            self.threshold = threshold
            self.features = features
            self.numeric = numeric

        def predict(self, context, model_input, params=None):
            import pandas as pd

            X = model_input[self.features].astype({c: "float64" for c in self.numeric})
            proba = self.pipeline.predict_proba(X)[:, 1]
            return pd.DataFrame({
                "probability": proba,
                "prediction": (proba >= self.threshold).astype("int64"),
            })

    wrapped = DiabetesModel(best, threshold, features, numeric)
    example = X.head(5)
    signature = infer_signature(example, wrapped.predict(None, example))

    mlflow.set_tracking_uri(mlflow_tracking_uri)
    mlflow.set_experiment(experiment_name)
    with mlflow.start_run(run_name=f"kfp-{kfp_run_id[:8]}") as run:
        mlflow.set_tags({"kfp_run_id": kfp_run_id, "data_sha256": data_sha256,
                         "model_type": best_name})
        mlflow.log_params({"model_type": best_name, "threshold": round(threshold, 6),
                           "target_recall": target_recall, "seed": seed,
                           "cv": "RepeatedStratifiedKFold(5x3)", "train_rows": len(df),
                           "train_positives": int(y.sum())})
        mlflow.log_params({f"clf__{k}": v for k, v in best.named_steps["clf"].get_params().items()
                           if isinstance(v, (int, float, str, bool)) or v is None})
        for name, res in results.items():
            mlflow.log_metrics({f"cv_{name}_{k}": v for k, v in res.items()})
        mlflow.log_metrics({f"cv_{k}": v for k, v in results[best_name].items()})
        mlflow.log_metrics(oof_stats)
        mlflow.log_dict(results, "cv_results.json")
        mlflow.pyfunc.log_model(
            artifact_path="model",
            python_model=wrapped,
            signature=signature,
            input_example=example,
            pip_requirements=model_requirements,
        )
        run_id = run.info.run_id

    for name, res in results.items():
        cv_metrics.log_metric(f"{name}_cv_pr_auc", round(res["pr_auc"], 4))
    cv_metrics.log_metric("selected_threshold", round(threshold, 4))
    for k, v in oof_stats.items():
        cv_metrics.log_metric(k, round(v, 4))
    print("selected", best_name, "threshold", threshold, oof_stats, "run", run_id)

    outputs = namedtuple("TrainOutputs", ["run_id", "model_type", "threshold"])
    return outputs(run_id, best_name, threshold)


@dsl.component(base_image=BASE_IMAGE)
def evaluate(
    test_data: Input[Dataset],
    mlflow_tracking_uri: str,
    run_id: str,
    test_metrics: Output[Metrics],
    confusion: Output[ClassificationMetrics],
) -> NamedTuple("EvalOutputs", [("pr_auc", float), ("recall", float), ("precision", float),
                                ("f1", float), ("prevalence", float)]):
    from collections import namedtuple

    import mlflow
    import pandas as pd
    from sklearn.metrics import (
        average_precision_score, confusion_matrix, f1_score, precision_recall_curve,
        precision_score, recall_score, roc_auc_score,
    )

    mlflow.set_tracking_uri(mlflow_tracking_uri)
    # Score the exact artifact that will be registered and served.
    model = mlflow.pyfunc.load_model(f"runs:/{run_id}/model")

    df = pd.read_csv(test_data.path)
    y = df["diabetes"]
    # Read the CSV columns as the types in the model's own input schema.
    X = df.drop(columns=["diabetes"])
    doubles = [c.name for c in model.metadata.get_input_schema().inputs
               if getattr(c.type, "name", "") == "double"]
    X = X.astype({c: "float64" for c in doubles})
    out = model.predict(X)
    proba, pred = out["probability"], out["prediction"]

    tn, fp, fn, tp = confusion_matrix(y, pred, labels=[0, 1]).ravel()
    metrics = {
        "test_pr_auc": float(average_precision_score(y, proba)),
        "test_roc_auc": float(roc_auc_score(y, proba)),
        "test_precision": float(precision_score(y, pred, zero_division=0)),
        "test_recall": float(recall_score(y, pred)),
        "test_f1": float(f1_score(y, pred)),
        "test_prevalence": float(y.mean()),
        "test_rows": float(len(df)),
        "test_tp": float(tp), "test_fp": float(fp),
        "test_fn": float(fn), "test_tn": float(tn),
    }
    p, r, t = precision_recall_curve(y, proba)
    with mlflow.start_run(run_id=run_id):
        mlflow.log_metrics(metrics)
        mlflow.log_dict({"precision": p.tolist(), "recall": r.tolist(), "thresholds": t.tolist()},
                        "test_pr_curve.json")

    for k, v in metrics.items():
        test_metrics.log_metric(k, round(v, 4))
    confusion.log_confusion_matrix(["no diabetes", "diabetes"],
                                   [[int(tn), int(fp)], [int(fn), int(tp)]])
    print(metrics)

    outputs = namedtuple("EvalOutputs", ["pr_auc", "recall", "precision", "f1", "prevalence"])
    return outputs(metrics["test_pr_auc"], metrics["test_recall"], metrics["test_precision"],
                   metrics["test_f1"], metrics["test_prevalence"])


@dsl.component(base_image=BASE_IMAGE)
def register(
    mlflow_tracking_uri: str,
    run_id: str,
    model_name: str,
    pr_auc: float,
    recall: float,
    precision: float,
    f1: float,
    prevalence: float,
    min_pr_auc: float,
    min_recall: float,
    kfp_run_id: str,
) -> str:
    import mlflow
    from mlflow import MlflowClient

    # The gate was fixed before the first run. A model that fails it is not
    # registered, and the run fails so the failure is visible.
    failures = []
    if pr_auc < min_pr_auc:
        failures.append(f"PR-AUC {pr_auc:.4f} < {min_pr_auc}")
    if pr_auc <= prevalence:
        failures.append(f"PR-AUC {pr_auc:.4f} is no better than chance ({prevalence:.4f})")
    if recall < min_recall:
        failures.append(f"recall {recall:.4f} < {min_recall}")
    if failures:
        raise RuntimeError("Quality gate failed: " + "; ".join(failures))

    mlflow.set_tracking_uri(mlflow_tracking_uri)
    client = MlflowClient()
    version = mlflow.register_model(f"runs:/{run_id}/model", model_name)
    client.update_registered_model(
        model_name, description="Predicts diabetes from 8 patient features. "
        "Trained by the Kubeflow pipeline; judged by recall, precision, F1 and PR-AUC.")
    for key, value in {
        "test_pr_auc": f"{pr_auc:.4f}", "test_recall": f"{recall:.4f}",
        "test_precision": f"{precision:.4f}", "test_f1": f"{f1:.4f}",
        "kfp_run_id": kfp_run_id, "quality_gate": f"pr_auc>={min_pr_auc},recall>={min_recall}",
    }.items():
        client.set_model_version_tag(model_name, version.version, key, value)
    client.transition_model_version_stage(model_name, version.version, stage="Staging")
    print(f"Registered {model_name} version {version.version} and moved it to Staging")
    return str(version.version)


def _limits(task, cpu_limit="1", memory_limit="1536Mi"):
    task.set_cpu_request("250m").set_cpu_limit(cpu_limit)
    task.set_memory_request("512Mi").set_memory_limit(memory_limit)
    # Every run trains for real; nothing is reused from an earlier run.
    task.set_caching_options(False)
    # KFP installs its own kfp package in each pod at start-up. Downloads from
    # PyPI on this network broke two runs, so pip installs only from the
    # in-cluster package cache (see scripts/build_wheelhouse.sh).
    task.set_env_variable("PIP_NO_INDEX", "1")
    task.set_env_variable("PIP_FIND_LINKS", PACKAGE_CACHE_URL)
    task.set_env_variable("PIP_TRUSTED_HOST", PACKAGE_CACHE_HOST)
    # The node that already holds BASE_IMAGE, so no step pulls 270 MB.
    kubernetes.add_node_selector(task, label_key="kubernetes.io/hostname", label_value=STEP_NODE)
    return task


@dsl.pipeline(
    name="diabetes-training",
    description="Preprocess, train, evaluate and register a diabetes classifier in MLflow.",
)
def diabetes_pipeline(
    data_url: str = DATA_URL,
    data_sha256: str = DATA_SHA256,
    mlflow_tracking_uri: str = MLFLOW_TRACKING_URI,
    experiment_name: str = MLFLOW_EXPERIMENT,
    model_name: str = MODEL_NAME,
    test_size: float = 0.25,
    seed: int = 42,
    target_recall: float = 0.80,
    min_pr_auc: float = 0.50,
    min_recall: float = 0.70,
):
    prep = _limits(preprocess(data_url=data_url, expected_sha256=data_sha256,
                              test_size=test_size, seed=seed))
    prep.set_display_name("preprocess")

    trained = _limits(train(
        train_data=prep.outputs["train_data"], mlflow_tracking_uri=mlflow_tracking_uri,
        experiment_name=experiment_name, target_recall=target_recall, seed=seed,
        data_sha256=data_sha256, kfp_run_id=dsl.PIPELINE_JOB_ID_PLACEHOLDER,
        model_requirements=MODEL_REQUIREMENTS,
    ), cpu_limit="2")
    trained.set_display_name("train")

    evaluated = _limits(evaluate(
        test_data=prep.outputs["test_data"], mlflow_tracking_uri=mlflow_tracking_uri,
        run_id=trained.outputs["run_id"],
    ))
    evaluated.set_display_name("evaluate")

    registered = _limits(register(
        mlflow_tracking_uri=mlflow_tracking_uri, run_id=trained.outputs["run_id"],
        model_name=model_name, pr_auc=evaluated.outputs["pr_auc"],
        recall=evaluated.outputs["recall"], precision=evaluated.outputs["precision"],
        f1=evaluated.outputs["f1"], prevalence=evaluated.outputs["prevalence"],
        min_pr_auc=min_pr_auc, min_recall=min_recall,
        kfp_run_id=dsl.PIPELINE_JOB_ID_PLACEHOLDER,
    ))
    registered.set_display_name("register")


if __name__ == "__main__":
    import pathlib

    out = pathlib.Path(__file__).parent / "compiled" / "diabetes_pipeline.yaml"
    out.parent.mkdir(exist_ok=True)
    compiler.Compiler().compile(diabetes_pipeline, str(out))
    print(f"Compiled to {out}")
