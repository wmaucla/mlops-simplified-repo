import os
from collections import Counter

import requests

# Note: this needs to be run from inside the cluster (e.g. `kubectl run`, see README) so that
# requests actually go through the model-service ClusterIP and get load-balanced by kube-proxy
# across the base/challenger deployments. A `kubectl port-forward` to the service pins the whole
# session to a single backend pod and will never show a split.
url = os.environ.get("MODEL_SERVICE_URL", "http://model-service/predict")

headers = {
    "Content-Type": "application/json",
}

data = {"data": [[1, 2, 3, 4]]}

counter_dict = Counter()
sample_req_count = 60

for i in range(0, sample_req_count):
    response = requests.post(url, json=data, headers=headers)

    if response.status_code == 200:
        model_variant = response.json()["model_variant"]
        counter_dict[model_variant] += 1

    else:
        print("Request failed with status code:", response.status_code)
        print("Response:", response.text)

print(counter_dict, f"example simulation of {sample_req_count} requests")
