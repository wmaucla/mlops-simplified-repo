resource "helm_release" "psql" {
  name       = "psql"
  repository = "oci://registry-1.docker.io/bitnamicharts"
  chart      = "postgresql"
  version    = "18.8.13" # Bitnami's classic charts.bitnami.com repo is retired; charts are now OCI-only.

  namespace = "default"

  set = [
    {
      name  = "auth.postgresPassword"
      value = "hello"
    },
    {
      # Bitnami's "free tier" images use an unpinned/unsigned `latest` tag by default,
      # which the chart now refuses to deploy unless explicitly acknowledged.
      name  = "global.security.allowInsecureImages"
      value = "true"
    }
  ]
}
