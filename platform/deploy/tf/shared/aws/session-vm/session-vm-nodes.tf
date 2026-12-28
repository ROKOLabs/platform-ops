# The session VM pool (Chorus CR-1291): nodes with nested virtualization, which
# Karpenter starts for a waiting pod and removes when idle. EKS Auto Mode cannot
# ask EC2 for nested virtualization, so these nodes are not Auto Mode's.
#
# The pool's label and taint use the key of roko-api's `agents.nodePool`, so
# naming this pool there moves sessions, placeholders and pre-pull pods here.
locals {
  session_vm_pool_name = "session-vm"

  # The launcher image's USER, LAUNCHER_USER_ID in roko-api.
  session_vm_launcher_user = 10001

  # A fixed EKS image release. `@latest` would replace every node, and end its
  # sessions, each time AWS publishes one.
  session_vm_ami_alias = "al2023@v20261210"

  # Finds the nodes' security group by tag: its id is unknown while planning.
  session_vm_node_tag = "roko.dev/session-vm-node"
}

# ── Network ──────────────────────────────────────────────────────────────────

# The nodes' own group. Postgres admits the cluster's group only, so a node or
# pod here cannot open a connection to it. Do not add the cluster's group to
# the node class below.
resource "aws_security_group" "session_vm_node" {
  name        = "${var.cluster_name}-session-vm-node"
  description = "Session VM nodes that Karpenter starts"
  vpc_id      = var.vpc_id

  tags = {
    Name                        = "${var.cluster_name}-session-vm-node"
    (local.session_vm_node_tag) = var.cluster_name
  }
}

resource "aws_vpc_security_group_egress_rule" "session_vm_node_all" {
  security_group_id = aws_security_group.session_vm_node.id
  description       = "Images, the API server and the gateway"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "session_vm_node_from_self" {
  security_group_id            = aws_security_group.session_vm_node.id
  description                  = "Pods and nodes of this pool"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.session_vm_node.id
}

resource "aws_vpc_security_group_ingress_rule" "session_vm_node_from_cluster" {
  security_group_id            = aws_security_group.session_vm_node.id
  description                  = "The control plane and pods on EKS Auto Mode nodes"
  ip_protocol                  = "-1"
  referenced_security_group_id = var.cluster_security_group_id
}

resource "aws_vpc_security_group_ingress_rule" "cluster_from_session_vm_node" {
  security_group_id            = var.cluster_security_group_id
  description                  = "Session VM nodes and their pods"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.session_vm_node.id
}

# ── The pool ─────────────────────────────────────────────────────────────────

locals {
  session_vm_node_class = {
    apiVersion = "karpenter.k8s.aws/v1"
    kind       = "EC2NodeClass"
    metadata = {
      name = local.session_vm_pool_name
    }
    spec = {
      amiSelectorTerms = [{ alias = local.session_vm_ami_alias }]
      role             = aws_iam_role.session_vm_node.name

      subnetSelectorTerms = [for id in sort(var.subnet_ids) : { id = id }]
      securityGroupSelectorTerms = [{
        tags = { (local.session_vm_node_tag) = var.cluster_name }
      }]

      # EC2 starts the instance with the CPU's virtualization flag, and
      # Karpenter keeps only the instance types EC2 reports as supporting it.
      cpuOptions = {
        nestedVirtualization = "enabled"
      }

      blockDeviceMappings = [{
        deviceName = "/dev/xvda"
        ebs = {
          volumeSize          = "100Gi"
          volumeType          = "gp3"
          encrypted           = true
          deleteOnTermination = true
        }
      }]

      # A hop limit of 1 keeps a pod from the node's own credentials.
      metadataOptions = {
        httpEndpoint            = "enabled"
        httpProtocolIPv6        = "disabled"
        httpPutResponseHopLimit = 1
        httpTokens              = "required"
      }
    }
  }
}

locals {
  session_vm_node_pool = {
    apiVersion = "karpenter.sh/v1"
    kind       = "NodePool"
    metadata = {
      name = local.session_vm_pool_name
    }
    spec = merge({
      template = {
        metadata = {
          labels = {
            "roko.dev/agent-pool" = local.session_vm_pool_name
          }
        }
        spec = {
          nodeClassRef = {
            group = "karpenter.k8s.aws"
            kind  = "EC2NodeClass"
            name  = local.session_vm_pool_name
          }
          requirements = [
            {
              key      = "kubernetes.io/arch"
              operator = "In"
              values   = ["amd64"]
            },
            {
              # A spot interruption would end the sessions on the node.
              key      = "karpenter.sh/capacity-type"
              operator = "In"
              values   = ["on-demand"]
            },
            {
              key      = "karpenter.k8s.aws/instance-cpu"
              operator = "In"
              values   = ["4", "8", "16", "32"]
            },
            {
              # Karpenter compares MiB with a strict upper bound. Include 128 GiB.
              key      = "karpenter.k8s.aws/instance-memory"
              operator = "Lt"
              values   = ["131073"]
            },
          ]
          taints = [
            {
              key    = "roko.dev/agent-pool"
              value  = local.session_vm_pool_name
              effect = "NoSchedule"
            },
          ]
        }
      }
      disruption = {
        consolidationPolicy = "WhenEmpty"
        consolidateAfter    = var.idle_timeout
      }
    }, var.node_cpu_limit == null ? {} : { limits = { cpu = tostring(var.node_cpu_limit) } })
  }
}

# ── KVM for an unprivileged pod ──────────────────────────────────────────────

# The device plugin that gives a pod /dev/kvm, and the NodeOverlay that tells
# Karpenter the pool's nodes will have it. The templates are Azure dev's. A
# local chart, because kubernetes_manifest would need the cluster and its types
# at plan time, and the module creates the cluster in the same apply.
resource "helm_release" "session_vm_nodes" {
  name      = "session-vm-nodes"
  chart     = "${path.module}/session-vm-nodes"
  namespace = "kube-system"

  # The provider upgrades a local chart only when its version or values change,
  # so a changed template alone would never reach the cluster.
  values = [yamlencode({
    name      = local.session_vm_pool_name
    nodeClass = local.session_vm_node_class
    nodePool  = local.session_vm_node_pool
    devicePlugin = {
      kvmOwner = local.session_vm_launcher_user
    }
    chartFiles = sha1(join("", [
      for file in sort(fileset("${path.module}/session-vm-nodes", "**")) :
      "${file} ${filesha1("${path.module}/session-vm-nodes/${file}")}"
    ]))
  })]

  wait            = true
  atomic          = true
  cleanup_on_fail = true

  # The type exists, and Karpenter's gate is on, before the first NodeOverlay.
  depends_on = [
    aws_eks_access_entry.session_vm_node,
    aws_iam_role_policy_attachment.session_vm_node,
    aws_eks_addon.unmanaged_node,
    aws_vpc_security_group_ingress_rule.cluster_from_session_vm_node,
    kubernetes_job_v1.karpenter_guard_check,
    helm_release.karpenter,
  ]
}
