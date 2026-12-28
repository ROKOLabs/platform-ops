# In-cluster baseline for Azure — the analog of dev/cluster-config + the
# external-secrets module. Two differences from AWS:
#
#   1. No default-StorageClass resource. AKS ships `managed-csi`
#      (disk.csi.azure.com) as the default class out of the box, so there is
#      nothing to create (cluster-baseline exists on AWS only because Auto Mode
#      ships none).
#   2. ESO authenticates by Workload Identity, not Pod Identity. The controller
#      SA is annotated with the external-secrets identity's client id and the
#      pod carries the use-label, so SecretStores with authType: WorkloadIdentity
#      and no serviceAccountRef use the controller's federated token.
resource "kubernetes_namespace_v1" "service" {
  metadata {
    name = var.service_namespace
  }
}

resource "kubernetes_namespace_v1" "external_secrets" {
  metadata {
    name = var.external_secrets_namespace
  }
}

# Agent runs execute in their own namespace, isolated from the API — the Azure
# analog of the AWS cluster-config stack's `agents` namespace. What runs inside
# (single-shot Jobs) is created at runtime by the API, not from here; the
# `agent` ServiceAccount is rendered by the roko-api chart. Its federated
# identity credential lives in the data stack.
resource "kubernetes_namespace_v1" "agents" {
  metadata {
    name = var.agents_namespace
  }
}

# The VMs of Live Previews. As above, roko-api creates what runs inside.
resource "kubernetes_namespace_v1" "previews" {
  metadata {
    name = var.previews_namespace
  }
}

resource "helm_release" "external_secrets" {
  name       = "external-secrets"
  namespace  = kubernetes_namespace_v1.external_secrets.metadata[0].name
  repository = "https://charts.external-secrets.io"
  chart      = "external-secrets"
  version    = var.chart_version

  set = [
    # Federate the controller's ServiceAccount to the Key Vault-reader identity.
    {
      name  = "serviceAccount.annotations.azure\\.workload\\.identity/client-id"
      value = var.external_secrets_client_id
    },
    # The webhook only projects a token into pods carrying this label. `true`
    # must stay a string — Helm's --set parsing coerces bare true/false to a
    # YAML bool, and Kubernetes label values must unmarshal as strings.
    {
      name  = "podLabels.azure\\.workload\\.identity/use"
      value = "true"
      type  = "string"
    },
  ]

  # The platform chart applies a SecretStore and two ExternalSecrets the moment
  # this release is done, so a half-installed operator surfaces as CRDs that do
  # not exist yet, several resources later.
  timeout         = 600
  wait            = true
  atomic          = true
  cleanup_on_fail = true
}

# A NetworkPolicy sees the addresses behind a Service. On AKS, those of the
# Service `kubernetes` are public.
data "kubernetes_endpoints_v1" "kubernetes_api" {
  metadata {
    name      = "kubernetes"
    namespace = "default"
  }

  # The first plan has no cluster to read from.
  depends_on = [kubernetes_namespace_v1.service]
}
