# EKS Auto Mode ignores NetworkPolicy objects until this ConfigMap starts its
# Network Policy Controller. The built-in NodeClasses keep `DefaultAllow`, so a
# pod that no policy selects keeps all of its traffic. The only policy the chart
# ships by default is ingress-only (`roko-agent-sessions` in the agents
# namespace), and the egress gateway's policy applies only when its chart value
# is on. AKS needs no equivalent: it enforces with `network_policy = "azure"`.
resource "kubernetes_config_map_v1" "network_policy_controller" {
  count = var.network_policy_enforcement ? 1 : 0

  metadata {
    name      = "amazon-vpc-cni"
    namespace = "kube-system"
  }

  data = {
    "enable-network-policy-controller" = "true"
  }

  depends_on = [module.cluster]
}
