# Open-source Karpenter beside EKS Auto Mode (Chorus CR-1291). An Auto Mode
# node has no KVM, so the session VM nodes come from here.
#
# Auto Mode is Karpenter too, and owns the NodePool and NodeClaim types on this
# cluster. Three things keep this controller off Auto Mode's nodes:
#   - the chart installs no CRD, so Auto Mode's two types stay as AWS made them;
#   - no interruption queue and no ec2:DescribeInstanceStatus. Up to 1.15.4
#     either one lets Karpenter delete a NodeClaim that is not its own
#     (aws/karpenter-provider-aws#9741, fixed on main only);
#   - the admission policies below refuse its writes to Auto Mode's objects.
locals {
  # 1.15.4's NodePool and NodeClaim match the ones Auto Mode serves here, field
  # for field (2026-12-16). Compare them again before changing the version.
  karpenter_version = "1.15.4"
  # Its own namespace, so its leader-election lease and its other objects
  # cannot share a name with anything Auto Mode keeps in kube-system.
  karpenter_namespace       = "karpenter"
  karpenter_service_account = "karpenter"
  karpenter_username        = "system:serviceaccount:${local.karpenter_namespace}:${local.karpenter_service_account}"
  karpenter_guard_policy    = "karpenter-leaves-auto-mode-alone"

  karpenter_controller_policies = toset([
    "node-lifecycle",
    "iam-integration",
    "eks-integration",
    "resource-discovery",
  ])

  # One policy per type, so each rule is checked against that type's fields.
  # `allowed` says which objects Karpenter may change or delete.
  karpenter_guard_rules = {
    nodeclaims = {
      api_group = "karpenter.sh"
      allowed   = "oldObject.spec.nodeClassRef.group == \"karpenter.k8s.aws\""
      message   = "Karpenter may change or delete only NodeClaims of its own node class."
    }
    nodepools = {
      api_group = "karpenter.sh"
      allowed   = "oldObject.spec.template.spec.nodeClassRef.group == \"karpenter.k8s.aws\""
      message   = "Karpenter may change or delete only NodePools of its own node class."
    }
    nodes = {
      api_group = ""
      allowed   = "!has(oldObject.metadata.labels) || !(\"eks.amazonaws.com/compute-type\" in oldObject.metadata.labels) || oldObject.metadata.labels[\"eks.amazonaws.com/compute-type\"] != \"auto\""
      message   = "Karpenter may not change or delete a node that EKS Auto Mode manages."
    }
  }
  karpenter_guard_manifests = {
    for resource, rule in local.karpenter_guard_rules :
    resource => yamldecode(templatefile("${path.module}/karpenter/guard-policy.yaml.tftpl", merge(rule, {
      name     = "${local.karpenter_guard_policy}-${resource}"
      resource = resource
      username = local.karpenter_username
    })))
  }
  karpenter_guard_check = file("${path.module}/karpenter/guard-check.sh")
}

data "aws_partition" "current" {}

# ── The role a session VM node runs as ───────────────────────────────────────

data "aws_iam_policy_document" "session_vm_node_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "session_vm_node" {
  name               = "${var.cluster_name}-session-vm-node"
  assume_role_policy = data.aws_iam_policy_document.session_vm_node_assume.json
}

resource "aws_iam_role_policy_attachment" "session_vm_node" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryPullOnly",
  ])

  role       = aws_iam_role.session_vm_node.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/${each.key}"
}

# Lets an instance with that role join the cluster as a node.
resource "aws_eks_access_entry" "session_vm_node" {
  cluster_name  = var.cluster_name
  principal_arn = aws_iam_role.session_vm_node.arn
  type          = "EC2_LINUX"
}

# ── The controller's role ────────────────────────────────────────────────────

data "aws_iam_policy_document" "karpenter_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "karpenter" {
  name               = "${var.cluster_name}-karpenter"
  assume_role_policy = data.aws_iam_policy_document.karpenter_assume.json
}

# Karpenter 1.15.4's own policies, from its cloudformation.yaml, without the
# interruption queue's and without ec2:DescribeInstanceStatus. It may terminate
# only an instance tagged karpenter.sh/nodepool, which Auto Mode's are not.
resource "aws_iam_role_policy" "karpenter" {
  for_each = local.karpenter_controller_policies

  name = each.key
  role = aws_iam_role.karpenter.id
  policy = templatefile("${path.module}/karpenter/controller-${each.key}.json.tftpl", {
    partition     = data.aws_partition.current.partition
    region        = var.region
    account_id    = data.aws_caller_identity.current.account_id
    cluster_name  = var.cluster_name
    node_role_arn = aws_iam_role.session_vm_node.arn
  })
}

resource "aws_eks_pod_identity_association" "karpenter" {
  cluster_name    = var.cluster_name
  namespace       = local.karpenter_namespace
  service_account = local.karpenter_service_account
  role_arn        = aws_iam_role.karpenter.arn
}

# ── The guard ────────────────────────────────────────────────────────────────

# The guard, and the two types Auto Mode does not have, taken from Karpenter's
# crds/ folder. A local chart, as for the nodes: kubernetes_manifest would need
# the cluster at plan time.
resource "helm_release" "karpenter_prerequisites" {
  name      = "karpenter-prerequisites"
  chart     = "${path.module}/karpenter-prerequisites"
  namespace = kubernetes_namespace_v1.karpenter.metadata[0].name

  values = [yamlencode({
    objects = concat(
      [
        yamldecode(file("${path.module}/karpenter/ec2nodeclasses.crd.yaml")),
        yamldecode(file("${path.module}/karpenter/nodeoverlays.crd.yaml")),
      ],
      values(local.karpenter_guard_manifests),
      [for policy in values(local.karpenter_guard_manifests) : {
        apiVersion = "admissionregistration.k8s.io/v1"
        kind       = "ValidatingAdmissionPolicyBinding"
        metadata   = { name = policy.metadata.name }
        spec = {
          policyName        = policy.metadata.name
          validationActions = ["Deny"]
        }
      }],
    )
  })]

  wait            = true
  atomic          = true
  cleanup_on_fail = true
}

# ── The controller ───────────────────────────────────────────────────────────

resource "kubernetes_namespace_v1" "karpenter" {
  metadata {
    name = local.karpenter_namespace
  }
}

resource "helm_release" "karpenter" {
  name      = "karpenter"
  namespace = kubernetes_namespace_v1.karpenter.metadata[0].name
  # The file `helm pull oci://public.ecr.aws/karpenter/karpenter` saves. Every
  # plan reads the chart, and that registry limits downloads by address.
  chart = "${path.module}/karpenter/karpenter-${local.karpenter_version}.tgz"
  wait  = false

  # The chart's crds/ folder also holds NodePool and NodeClaim.
  skip_crds = true

  values = [yamlencode({
    serviceAccount = {
      name = local.karpenter_service_account
    }
    replicas = 1
    settings = {
      clusterName = var.cluster_name
      # Karpenter starts a node only for resources it knows an instance type
      # has. A NodeOverlay tells it about the device plugin's roko.dev/kvm.
      featureGates = {
        nodeOverlay = true
      }
    }
    # The chart's default keeps the controller off every node that has a
    # NodePool, which here is all of them.
    affinity = {
      nodeAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = {
          nodeSelectorTerms = [{
            matchExpressions = [{
              key      = "eks.amazonaws.com/compute-type"
              operator = "In"
              values   = ["auto"]
            }]
          }]
        }
      }
    }
    controller = {
      resources = {
        requests = {
          cpu    = "100m"
          memory = "256Mi"
        }
        limits = {
          memory = "1Gi"
        }
      }
    }
  })]

  depends_on = [
    helm_release.karpenter_prerequisites,
    aws_eks_pod_identity_association.karpenter,
    aws_eks_addon.unmanaged_node,
    aws_iam_role_policy.karpenter,
  ]
}

# Proves the guard on every change to it or to Karpenter's version: the apply
# fails unless the API server refuses Karpenter's dry-run delete of one of Auto
# Mode's NodeClaims. The Job's name carries a hash, so a change is a new Job.
resource "kubernetes_job_v1" "karpenter_guard_check" {
  metadata {
    name = "karpenter-guard-check-${substr(sha256(jsonencode([
      local.karpenter_guard_manifests,
      local.karpenter_guard_check,
      local.karpenter_version,
    ])), 0, 8)}"
    namespace = kubernetes_namespace_v1.karpenter.metadata[0].name
  }

  spec {
    backoff_limit = 2

    template {
      metadata {
        labels = { app = "karpenter-guard-check" }
      }

      spec {
        restart_policy       = "Never"
        service_account_name = local.karpenter_service_account

        container {
          name    = "check"
          image   = "quay.io/curl/curl:8.24.0"
          command = ["sh", "-c", local.karpenter_guard_check]

          env {
            name  = "POLICY_NAME"
            value = "${local.karpenter_guard_policy}-nodeclaims"
          }

          env {
            name  = "AUTO_MODE_LABEL"
            value = "eks.amazonaws.com/nodeclass"
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "16Mi"
            }
            limits = {
              memory = "32Mi"
            }
          }

          security_context {
            # The image names its user, and the kubelet verifies only a number.
            run_as_user                = 100
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true

            capabilities {
              drop = ["ALL"]
            }
          }
        }
      }
    }
  }

  wait_for_completion = true

  timeouts {
    create = "5m"
  }

  # The service account and its permissions come from the chart.
  depends_on = [
    helm_release.karpenter,
    helm_release.karpenter_prerequisites,
  ]
}
