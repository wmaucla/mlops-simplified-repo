resource "helm_release" "prometheus" {
  name             = "prometheus"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "prometheus"
  version          = "29.27.0"
  namespace        = "monitoring"
  create_namespace = true
  wait             = true
  timeout          = 600
}

resource "helm_release" "grafana" {
  name             = "grafana"
  repository       = "https://grafana.github.io/helm-charts"
  chart            = "grafana"
  version          = "10.5.15"
  namespace        = "monitoring"
  create_namespace = true
  wait             = true
  timeout          = 600
}
