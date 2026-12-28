output "service_namespace" { value = kubernetes_namespace_v1.service.metadata[0].name }
output "external_secrets_namespace" { value = kubernetes_namespace_v1.external_secrets.metadata[0].name }

# Known only once the operator is installed, so a resource that reads it is
# applied after the External Secrets CRDs and the namespaces of the pods exist.
output "external_secrets_release" {
  value      = helm_release.external_secrets.name
  depends_on = [kubernetes_namespace_v1.agents, kubernetes_namespace_v1.previews]
}

output "kubernetes_api_ranges" {
  description = "The addresses behind the Service `kubernetes`, as IPv4 CIDRs."
  value = sort([
    for ip in flatten(data.kubernetes_endpoints_v1.kubernetes_api.subset[*].address[*].ip) : "${ip}/32"
    if !strcontains(ip, ":")
  ])
}
