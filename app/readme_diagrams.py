from diagrams import Cluster, Diagram, Edge
from diagrams.aws.storage import S3
from diagrams.custom import Custom
from diagrams.k8s.compute import Deployment, Job
from diagrams.k8s.infra import Node
from diagrams.k8s.network import Service
from diagrams.onprem.client import Client, User
from diagrams.onprem.container import Docker
from diagrams.onprem.database import Postgresql
from diagrams.onprem.gitops import ArgoCD
from diagrams.onprem.iac import Terraform
from diagrams.onprem.mlops import Mlflow
from diagrams.onprem.monitoring import Grafana, Prometheus
from diagrams.programming.language import Python

with Diagram("MLops Platform"):
    with Cluster("Local Development"):
        ds = User("Data Scientist")
        python = Python("Python Code")
        local_dataflow_code = Custom("dataflow.py", "./icons/metaflow.jpg")
        local_modelflow_code = Custom("modelflow.py", "./icons/metaflow.jpg")
        docker_container = Docker("Docker Image")

        ds >> python >> [local_dataflow_code, local_modelflow_code] >> docker_container

    with Cluster("Local Kubernetes Installation\n(Minikube)"):
        minikube = Node("Minikube Start")
        terraform = Terraform("Terraform Install")
        postgres = Postgresql("Postgres DB")
        minio_bucket = S3("Minio Bucket (mock S3)")
        mlflow = Mlflow("MLflow\n(tracking server + UI,\nnot just the library)")
        feast = Custom("Feast Feature Store", "./icons/feast.png")
        prom = Prometheus("Metrics")
        grafana = Grafana("Metrics")
        argocd = ArgoCD("ArgoCD\n(manual sync only)")

        minikube >> terraform >> [postgres, minio_bucket, mlflow, argocd]
        terraform >> [prom, grafana]

        with Cluster("Argo Workflows: mlops-pipeline\n(training only, no auto-deploy)"):
            dataflow_step = Job("dataflow-step")
            modelflow_step = Job("modelflow-step")
            dataflow_step >> Edge(label="on success") >> modelflow_step

        dataflow_step >> Edge(color="brown") >> feast >> Edge(color="brown") >> postgres
        (
            modelflow_step
            >> Edge(color="brown")
            >> mlflow
            >> Edge(color="brown")
            >> minio_bucket
        )
        modelflow_step >> Edge(color="brown") >> feast
        docker_container >> [dataflow_step, modelflow_step]

        end_user = Client("End User")

        with Cluster("Native Model Serving\n(k8s/, GitOps-managed)"):
            model_service = Service("model-service")
            base_deployment = Deployment("model-server\n(base)")
            challenger_deployment = Deployment("model-server-challenger")
            ml_model = Custom("ML Model", "./icons/model.png")
            ml_model_challenger = Custom("ML Model Challenger", "./icons/model.png")

            model_service >> [prom, grafana]
            model_service >> [base_deployment, challenger_deployment]
            base_deployment >> ml_model
            challenger_deployment >> ml_model_challenger
            [ml_model, ml_model_challenger] >> Edge(color="brown") >> end_user

        # A distinct, explicitly-triggered sync (`argocd app sync mlops-model-serving --local
        # ./k8s`) -- not ArgoCD's own continuous reconciliation (syncPolicy has no `automated:`
        # block), hence the dashed edge. end_to_end_pipeline.sh calls this itself right after
        # training finishes; it can also be run by hand at any other time.
        argocd >> Edge(style="dashed", label="argocd app sync --local\n(scripted or by hand)") >> model_service
        minio_bucket >> Edge(color="brown") >> [base_deployment, challenger_deployment]
