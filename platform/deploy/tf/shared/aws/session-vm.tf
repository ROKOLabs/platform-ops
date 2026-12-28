# Every agent session runs in its own Firecracker VM. ./session-vm adds the
# nodes that can run one, which stay empty until a session pod asks, and KEDA
# scales the platform chart's placeholders, which keep a spare node warm
# (Roko CR-379).

module "session_vm" {
  count  = var.manage_session_infrastructure ? 1 : 0
  source = "./session-vm"

  cluster_name              = module.cluster.cluster_name
  region                    = var.region
  vpc_id                    = module.network.vpc_id
  subnet_ids                = module.network.private_subnet_ids
  cluster_security_group_id = module.cluster.cluster_primary_security_group_id
  idle_timeout              = var.agent_node_idle_timeout
  node_cpu_limit            = var.agent_node_cpu_limit

  # Not depends_on: that defers the module's data sources whenever the
  # ConfigMap changes, and the plan then replaces the nodes' security group.
  network_policy_config_map = kubernetes_config_map_v1.network_policy_controller.id
}

locals {
  # Merged into the API's chart values in main.tf.
  session_vm_chart_values = {
    nodePool = "session-vm"
    warmPool = { enabled = true }
    # A release never moves its image tag, so a pulled image stays right.
    imagePullPolicy = "IfNotPresent"
    firecracker = {
      launcherImage = "${var.image_registry}/${var.image_names.vm_session_launcher}:${local.image_tag}"
      baseImage     = "${var.image_registry}/${var.image_names.vm_session_base}:${local.image_tag}"
    }
  }
}

resource "kubernetes_namespace_v1" "keda" {
  metadata {
    name = "keda"
  }
}

resource "helm_release" "keda" {
  name       = "keda"
  repository = "https://kedacore.github.io/charts"
  chart      = "keda"
  version    = var.keda_chart_version
  namespace  = kubernetes_namespace_v1.keda.metadata[0].name

  timeout         = 600
  wait            = true
  atomic          = true
  cleanup_on_fail = true

  depends_on = [module.cluster]
}
