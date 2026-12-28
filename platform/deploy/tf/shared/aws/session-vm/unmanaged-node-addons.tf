# EKS add-ons for nodes that EKS Auto Mode does not manage (Chorus CR-1291):
# pod networking, Service routing, pod credentials and cluster DNS. Auto Mode's
# own nodes have all four built in. The first three keep their pods off those
# nodes, so nothing of theirs runs until another node exists.
#
# CoreDNS differs: its pods run on Auto Mode's nodes all the time, and it adds
# the kube-dns Service at 172.20.0.10, the address every pod asks. Auto Mode's
# nodes answer that address themselves; only other nodes route it to CoreDNS.
locals {
  # The defaults for Kubernetes 1.36 on 2026-12-16. kube-proxy follows the
  # cluster's minor version: change it with the cluster's.
  unmanaged_node_addons = {
    vpc-cni = {
      version = "v1.23.3-eksbuild.2"
      # The add-on writes kube-system/amazon-vpc-cni, the ConfigMap that also
      # turns Auto Mode's network policy controller on. Its own default there
      # is "false", which would stop every NetworkPolicy in the cluster.
      values = { enableNetworkPolicy = "true" }
      # Deleting the add-on would delete that ConfigMap with it.
      preserve = true
    }
    kube-proxy = {
      version  = "v1.36.0-eksbuild.71"
      values   = {}
      preserve = false
    }
    eks-pod-identity-agent = {
      version  = "v1.4.1-eksbuild.3"
      values   = {}
      preserve = false
    }
    coredns = {
      version  = "v1.14.7-eksbuild.42"
      values   = {}
      preserve = false
    }
  }
}

resource "aws_eks_addon" "unmanaged_node" {
  for_each = local.unmanaged_node_addons

  cluster_name         = var.cluster_name
  addon_name           = each.key
  addon_version        = each.value.version
  configuration_values = length(each.value.values) > 0 ? jsonencode(each.value.values) : null
  preserve             = each.value.preserve

  # Fail on a field something else owns with another value. OVERWRITE would
  # let the add-on win, and for amazon-vpc-cni that is the switch above.
  resolve_conflicts_on_create = "NONE"
  resolve_conflicts_on_update = "NONE"

  depends_on = [var.network_policy_config_map]
}
