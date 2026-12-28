# Every agent session runs in its own Firecracker VM, on nodes that give a pod
# /dev/kvm. They carry the label and taint that session pods select.
#
#   With NAP      The chart adds a Karpenter NodePool, whose nodes start when a
#                 session pod asks. The AKS-managed KEDA add-on (aks/main.tf)
#                 scales the platform chart's placeholders, which keep a spare
#                 node warm (Roko CR-379).
#   Without NAP   Before the subnet grant there is no Karpenter and no KEDA.
#                 Sessions run on the fixed pool (aks/main.tf), which keeps a
#                 node up itself, and the chart adds only the device plugin.
#
# A local chart, because kubernetes_manifest would need the Karpenter types at
# plan time.
resource "helm_release" "vm_session_nodes" {
  name      = "vm-session-nodes"
  chart     = "${path.module}/vm-session-nodes"
  namespace = "kube-system"

  # The provider upgrades a local chart only when its version or values change,
  # so a changed template alone would never reach the cluster.
  values = [yamlencode({
    name        = local.session_vm_pool
    nap         = local.nap
    idleTimeout = var.agent_node_idle_timeout
    cpuLimit    = var.agent_node_cpu_limit
    chartFiles = sha1(join("", [
      for file in sort(fileset("${path.module}/vm-session-nodes", "**")) :
      "${file} ${filesha1("${path.module}/vm-session-nodes/${file}")}"
    ]))
  })]

  wait            = true
  atomic          = true
  cleanup_on_fail = true

  depends_on = [module.aks]
}

locals {
  session_vm_pool = "firecracker"

  # Merged into the API's chart values in main.tf.
  session_vm_chart_values = {
    nodePool = local.session_vm_pool
    warmPool = { enabled = local.nap }
    # A release never moves its image tag, so a pulled image stays right.
    imagePullPolicy = "IfNotPresent"
    firecracker = {
      launcherImage = "${var.image_registry}/${var.image_names.vm_session_launcher}:${local.image_tag}"
      baseImage     = "${var.image_registry}/${var.image_names.vm_session_base}:${local.image_tag}"
    }
  }
}
