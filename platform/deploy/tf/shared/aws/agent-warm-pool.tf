# ── Agent nodes ──────────────────────────────────────────────────────────────
#
# Spare agent nodes kept warm between runs (Roko CR-379). Three parts:
#
#   agents NodePool   The dedicated Karpenter pool agent Jobs run on, from
#                     the local ../agent-node-pool chart. Agent pods select it
#                     through the platform chart's api.agents.nodePool value.
#   KEDA              Scales the platform chart's placeholder Deployment from
#                     the API's GET /internal/agent-pool. The chart renders the
#                     ScaledObject; this release provides the operator and its
#                     CRDs, so the platform release depends on it.
#   warmPool.enabled  Turns the placeholders on in the platform values.
#
# A helm_release of a local chart rather than kubernetes_manifest: this module
# creates the cluster in the same apply, and kubernetes_manifest needs the
# Karpenter CRD at plan time, so a fresh deployment would fail to plan.
#
# EKS Auto Mode provisions the `default` NodeClass the pool references only
# while a built-in NodePool is enabled. The precondition fails the plan before
# a pool that could launch nothing is created.

locals {
  agent_node_pool_name = "agents"

  # Session VMs (Chorus CR-987). The runtime class is the one EKS Auto Mode
  # ships for Nitro Sandboxes. The NodePool is unchanged: the RuntimeClass's
  # own scheduling rules make Auto Mode launch a node that can run it.
  agent_runtime_class = var.agent_vm_isolation ? "isolated-sandbox" : ""

  # Nitro caps each sandbox at 100 Mbps and 1500 packets a second of network,
  # and at 400 Mbps and 1500 operations a second of scratch disk, unless the
  # pod says otherwise. Bandwidth and packet rate are separate limits, so both
  # rise together. The disk values match the node's own volume, which every
  # sandbox on the node shares: the `default` NodeClass gives it 125 MiB/s
  # and 3000 IOPS.
  agent_sandbox_annotations = {
    "sandbox.amazonaws.com/ingress-bandwidth"          = "1G"
    "sandbox.amazonaws.com/egress-bandwidth"           = "1G"
    "sandbox.amazonaws.com/ingress-packets-per-second" = "15000"
    "sandbox.amazonaws.com/egress-packets-per-second"  = "15000"
    "sandbox.amazonaws.com/overlay-disk-bandwidth"     = "1000M"
    "sandbox.amazonaws.com/overlay-disk-iops"          = "3000"
  }

  agent_node_pool_values = {
    name        = local.agent_node_pool_name
    idleTimeout = var.agent_node_idle_timeout
    nodeClassRef = {
      group = "eks.amazonaws.com"
      kind  = "NodeClass"
      name  = "default"
    }
  }

  # Merged into the API's chart values in main.tf.
  agent_warm_pool_chart_values = merge(
    {
      nodePool = local.agent_node_pool_name
      warmPool = { enabled = true }
    },
    var.agent_vm_isolation ? { runtimeClassName = local.agent_runtime_class } : {},
    var.agent_vm_isolation ? { podAnnotations = local.agent_sandbox_annotations } : {},
    # A sandbox reports no disk use to the kubelet, so the session host
    # reports its own full disk.
    var.agent_vm_isolation ? { fullDiskRestart = true } : {},
    # In its own VM the session runs rootless Podman as the image's `node`
    # user, so only the init container that raises the guest's user namespace
    # limit is privileged. Without the VM it keeps its privileged Docker daemon.
    var.agent_vm_isolation ? { containerEngine = "podman" } : {},
  )
}

resource "helm_release" "agent_node_pool" {
  count     = var.manage_agent_node_pool ? 1 : 0
  name      = "agent-node-pool"
  chart     = "${path.module}/../agent-node-pool"
  namespace = "kube-system"

  values = [yamlencode(local.agent_node_pool_values)]

  wait            = true
  atomic          = true
  cleanup_on_fail = true

  lifecycle {
    precondition {
      condition     = length(module.cluster.node_pools) > 0
      error_message = "The agents NodePool needs the EKS default NodeClass, which exists only while a built-in NodePool is enabled."
    }
  }

  depends_on = [module.cluster]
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
