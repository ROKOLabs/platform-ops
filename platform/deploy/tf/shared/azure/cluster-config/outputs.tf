output "service_namespace" { value = kubernetes_namespace_v1.service.metadata[0].name }
output "external_secrets_namespace" { value = kubernetes_namespace_v1.external_secrets.metadata[0].name }

# Known only once the operator is installed, so a resource that reads it is
# applied after the External Secrets CRDs exist.
output "external_secrets_release" { value = helm_release.external_secrets.name }
