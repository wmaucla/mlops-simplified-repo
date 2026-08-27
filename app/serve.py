import json
import logging
import os
import pickle
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import boto3
import numpy as np

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger()

MODEL_VARIANT = os.environ.get("MODEL_VARIANT", "base")
BUCKET_NAME = os.environ.get("BUCKET_NAME", "demo-test-bucket")
MODEL_KEY = os.environ.get("MODEL_KEY", "iris-model.pkl")
MINIO_ENDPOINT = os.environ.get("MINIO_ENDPOINT", "http://minio:9000")
MINIO_ACCESS_KEY = os.environ.get("MINIO_ACCESS_KEY", "test-access-key")
MINIO_SECRET_KEY = os.environ.get("MINIO_SECRET_KEY", "test-secret-key")
LOCAL_MODEL_PATH = "/tmp/model.pkl"


def load_model():
    """Download the trained model artifact from the minio bucket the modelflow pipeline writes to."""
    s3 = boto3.client(
        "s3",
        endpoint_url=MINIO_ENDPOINT,
        aws_access_key_id=MINIO_ACCESS_KEY,
        aws_secret_access_key=MINIO_SECRET_KEY,
    )
    logger.info("Downloading model '%s' from bucket '%s'", MODEL_KEY, BUCKET_NAME)
    s3.download_file(BUCKET_NAME, MODEL_KEY, LOCAL_MODEL_PATH)

    with open(LOCAL_MODEL_PATH, "rb") as f:
        return pickle.load(f)


MODEL = load_model()


class InferenceHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/healthz":
            self._respond(200, {"status": "ok", "model_variant": MODEL_VARIANT})
        else:
            self._respond(404, {"error": "not found"})

    def do_POST(self):
        if self.path != "/predict":
            self._respond(404, {"error": "not found"})
            return

        length = int(self.headers.get("Content-Length", 0))
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
            predictions = MODEL.predict(np.array(body["data"])).tolist()
        except Exception as exc:
            logger.exception("Failed to score request")
            self._respond(400, {"error": str(exc)})
            return

        self._respond(200, {"model_variant": MODEL_VARIANT, "predictions": predictions})

    def _respond(self, status, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):  # noqa: A002
        logger.info("%s - %s", self.address_string(), format % args)


def main():
    port = int(os.environ.get("PORT", 8080))
    server = ThreadingHTTPServer(("0.0.0.0", port), InferenceHandler)
    logger.info("Serving model variant '%s' on port %d", MODEL_VARIANT, port)
    server.serve_forever()


if __name__ == "__main__":
    main()
