# ── Agent nodes ──────────────────────────────────────────────────────────────
#
# Spare agent nodes kept warm between runs (Roko CR-379), on the NAP shape
# only. Node auto-provisioning is Karpenter, so the same local chart as on AWS
# creates the `agents` NodePool, referencing the AKSNodeClass NAP provides; the
# AKS-managed KEDA add-on (aks/main.tf) scales the platform chart's placeholder
# Deployment from the API's GET /internal/agent-pool.
#
# Before the subnet grant there is no NAP and no KEDA. Agent Jobs keep the fixed
# `agents` pool, which holds one node at min_count 1 and is warm already, so
# the platform values keep the same nodePool name and leave the placeholders
# off.

#
# Session VMs (Chorus CR-987). With agent_vm_isolation on, session pods take
# the runtime class AKS ships for Pod Sandboxing, and the nodes need the Kata
# runtime: an AKSNodeClass of this module's own under NAP, because `default`
# belongs to NAP, and the fixed pool's settings in aks/main.tf before the
# grant. The pool sets no VM size requirement. NAP itself keeps to sizes that
# can run a nested VM once the class asks for Kata.

locals {
  agent_node_pool_name = "agents"

  agent_runtime_class = var.agent_vm_isolation ? "kata-vm-isolation" : ""

  # A Kata guest receives a disk emptyDir over virtio-fs, which overlay
  # refuses as its upper layer, so the Podman store is a tmpfs in the guest.
  # Kata sizes the guest from the pod's memory limit, so each session pod and
  # each placeholder asks for this much on top of the 8Gi default template.
  agent_container_store_memory_gib = 6
  agent_placeholder_memory         = "${8 + local.agent_container_store_memory_gib}Gi"

  # The fixed pool before the subnet grant (aks/main.tf): one three-CPU, 8Gi
  # agent per node. AKS Pod Sandboxing runs only on Azure Linux. With the 6Gi
  # store and the runtime's 600Mi the agent needs 14.6Gi, which a 16 GiB
  # D4s_v5 cannot allocate. E4s_v5 has the same four CPUs and 32 GiB.
  agent_fixed_pool = {
    vm_size          = var.agent_vm_isolation ? "Standard_E4s_v5" : "Standard_D4s_v5"
    os_sku           = var.agent_vm_isolation ? "AzureLinux" : null
    workload_runtime = var.agent_vm_isolation ? "KataVmIsolation" : null
  }

  # A client that names its own class keeps it, and sets the Kata fields there.
  agent_kata_node_class = var.agent_vm_isolation && var.agent_node_class_name == "default"
  agent_node_class_name = local.agent_kata_node_class ? local.agent_node_pool_name : var.agent_node_class_name

  agent_node_pool_values = merge(
    {
      name        = local.agent_node_pool_name
      idleTimeout = var.agent_node_idle_timeout
      nodeClassRef = {
        group = "karpenter.azure.com"
        kind  = "AKSNodeClass"
        name  = local.agent_node_class_name
      }
    },
    local.agent_kata_node_class ? { aksNodeClass = { create = true } } : {},
  )

  # Merged into the API's chart values in main.tf.
  agent_warm_pool_chart_values = merge(
    {
      nodePool = local.agent_node_pool_name
      warmPool = merge(
        { enabled = local.nap },
        var.agent_vm_isolation ? { memory = local.agent_placeholder_memory } : {},
      )
    },
    # Two maps, because one conditional map would turn the number into a string.
    var.agent_vm_isolation ? { runtimeClassName = local.agent_runtime_class } : {},
    var.agent_vm_isolation ? { containerStoreMemoryGib = local.agent_container_store_memory_gib } : {},
    # In its own VM the session runs rootless Podman as the image's `node`
    # user, as on AWS, so only the init container that prepares the guest is
    # privileged. Without the VM it keeps its privileged Docker daemon.
    var.agent_vm_isolation ? { containerEngine = "podman" } : {},
  )
}

resource "helm_release" "agent_node_pool" {
  count = local.nap ? 1 : 0

  name      = "agent-node-pool"
  chart     = "${path.module}/../agent-node-pool"
  namespace = "kube-system"

  values = [yamlencode(local.agent_node_pool_values)]

  wait            = true
  atomic          = true
  cleanup_on_fail = true

  depends_on = [module.aks]
}
