# The official image (ghcr.io/mlflow/mlflow) ships mlflow + gunicorn only -- no psycopg2 or boto3,
# so `mlflow server` can't actually talk to a postgres backend store or an S3-compatible artifact
# store out of the box (confirmed live: `pip list` in the base image has neither). This repo's
# mlflow server needs both (see k8s/mlflow.yaml), hence the one-line custom layer.
FROM ghcr.io/mlflow/mlflow:v3.15.2

RUN pip install --no-cache-dir psycopg2-binary boto3
