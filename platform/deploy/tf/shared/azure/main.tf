# The Azure half of the pair: one composed module a deployment names once. It
# owns the resource group, network, cluster, database, object storage, registry,
# secrets, model deployments, and the Helm releases that run the platform.
#
# It is a separate implementation from `modules/aws` on purpose. The two clouds
# install the same chart but hand it different values, because the API selects
# its storage backend, its secret backend and its workload identity from them.

locals {
  # The group is named by `name`; what sits inside it is named by
  # `resource_prefix` when a deployment wants the two to differ, and by `name`
  # otherwise. Not `coalesce`, which takes "" for an answer.
  resource_prefix = var.resource_prefix != "" ? var.resource_prefix : var.name

  tags = merge(
    {
      Project   = var.name
      ManagedBy = "terraform"
    },
    var.tags,
  )

  image_tag = var.image_tag != "" ? var.image_tag : local.platform_version

  cors_origins = length(var.artifact_cors_origins) > 0 ? var.artifact_cors_origins : ["https://${var.ingress_host}"]

  # Whether Terraform creates the AKS subnet grant, and whether that grant
  # exists. The cluster shape and the agent Helm values follow `nap`, because
  # NAP cannot come up before the control-plane identity can join the subnet.
  manage_grants = var.roles_granted_by_client == null
  nap           = local.manage_grants || contains(var.roles_granted_by_client, "aks-subnet")
}

data "azurerm_client_config" "current" {}

# One resource group holds the whole deployment.
resource "azurerm_resource_group" "this" {
  name     = var.name
  location = var.location
  tags     = local.tags
}

# ── Network and cluster ──────────────────────────────────────────────────────

module "vnet" {
  source = "./vnet"

  name                   = local.resource_prefix
  location               = azurerm_resource_group.this.location
  resource_group_name    = azurerm_resource_group.this.name
  address_space          = var.vnet_cidr
  aks_subnet_prefix      = var.aks_subnet_cidr
  postgres_subnet_prefix = var.postgres_subnet_cidr
  tags                   = local.tags
}

module "aks" {
  source = "./aks"

  name                    = local.resource_prefix
  location                = azurerm_resource_group.this.location
  resource_group_name     = azurerm_resource_group.this.name
  kubernetes_version      = var.kubernetes_version
  aks_subnet_id           = module.vnet.aks_subnet_id
  api_allowed_cidrs       = var.api_allowed_cidrs
  roles_granted_by_client = var.roles_granted_by_client
  session_pool            = local.session_vm_pool
  node_vm_size            = var.system_node_vm_size
  zones                   = var.zones
  tags                    = local.tags
}

# ── Data plane ───────────────────────────────────────────────────────────────

module "storage" {
  source = "./storage"

  account_name               = var.storage_account_name
  location                   = azurerm_resource_group.this.location
  resource_group_name        = azurerm_resource_group.this.name
  container_name             = var.uploads_container_name
  checkpoints_container_name = var.checkpoints_container_name
  checkpoint_expiration_days = var.agent_checkpoint_expiration_days
  cors_origins               = local.cors_origins
  tags                       = local.tags
}

# A deployment that pulls the published images from Docker Hub has no use for a
# registry, and the AcrPull grant below is a role assignment a Contributor-only
# principal cannot make, so both are optional together. The moved blocks keep
# deployments applied before they were optional on their existing registry.
moved {
  from = module.acr
  to   = module.acr[0]
}

moved {
  from = azurerm_role_assignment.kubelet_acr_pull
  to   = azurerm_role_assignment.kubelet_acr_pull[0]
}

module "acr" {
  source = "./acr"
  count  = var.acr_enabled ? 1 : 0

  name                = var.acr_name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  tags                = local.tags
}

module "keyvault" {
  source = "./keyvault"

  name                       = var.key_vault_name
  location                   = azurerm_resource_group.this.location
  resource_group_name        = azurerm_resource_group.this.name
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  authorization              = var.key_vault_authorization
  soft_delete_retention_days = var.key_vault_soft_delete_retention_days

  # The Terraform principal writes the database URL, the encryption key and the
  # root token below, so it needs Secrets Officer on the vault it just created.
  admin_object_ids = concat(
    [data.azurerm_client_config.current.object_id],
    var.extra_secrets_officer_object_ids,
  )

  tags = local.tags
}

module "postgres" {
  source = "./postgres"

  name                = var.postgres_server_name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  vnet_id             = module.vnet.vnet_id
  delegated_subnet_id = module.vnet.postgres_subnet_id
  key_vault_id        = module.keyvault.vault_id
  sku_name            = var.postgres_sku_name

  zone              = try(var.zones[0], "1")
  standby_zone      = try(var.zones[1], "2")
  high_availability = var.high_availability

  tags = local.tags

  # Waits for every resource in the vault module, which includes the Secrets
  # Officer grant and the pause that lets it propagate. Writing the DATABASE_URL
  # secret before either is a 403.
  depends_on = [module.keyvault]
}

module "workload_identity" {
  source = "./workload-identity"

  name                = local.resource_prefix
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  oidc_issuer_url     = module.aks.oidc_issuer_url
  storage_account_id  = module.storage.account_id
  key_vault_id        = module.keyvault.vault_id
  foundry_account_id  = module.foundry.account_id
  subscription_id     = data.azurerm_client_config.current.subscription_id
  tags                = local.tags

  key_vault_authorization = var.key_vault_authorization
  license_from_api        = local.license_from_api

  telemetry_enabled  = local.telemetry_enabled
  postgres_server_id = module.postgres.server_id
}

module "foundry" {
  source = "./foundry"

  account_name      = var.foundry.account_name
  location          = coalesce(var.foundry.location, azurerm_resource_group.this.location)
  resource_group_id = azurerm_resource_group.this.id
  project_name      = var.foundry.project_name

  gpt_deployment_enabled  = var.foundry.gpt_deployment_enabled
  gpt_deployment_name     = var.foundry.gpt_deployment_name
  gpt_deployment_sku      = var.foundry.gpt_deployment_sku
  gpt_deployment_capacity = var.foundry.gpt_deployment_capacity
  gpt_model_version       = var.foundry.gpt_model_version

  deployment_enabled  = var.foundry.claude_enabled
  deployment_name     = var.foundry.claude_deployment_name
  deployment_sku      = var.foundry.claude_deployment_sku
  deployment_capacity = var.foundry.claude_capacity
  organization_name   = var.foundry.organization_name
  country_code        = var.foundry.country_code
  industry            = var.foundry.industry

  tags = local.tags
}

# Nodes pull images with the kubelet identity, the analog of granting the node
# role ECR pull access on AWS.
resource "azurerm_role_assignment" "kubelet_acr_pull" {
  count = var.acr_enabled ? 1 : 0

  scope                = module.acr[0].registry_id
  role_definition_name = "AcrPull"
  principal_id         = module.aks.kubelet_identity_object_id
}

# ── Secrets ──────────────────────────────────────────────────────────────────
#
# The database URL is written by `./postgres`. The encryption key and the root
# token are generated here, so a fresh deployment cannot silently ship without
# them.

resource "random_bytes" "secret_encryption_key" {
  length = 32
}

# The chart's ExternalSecret reads SECRET_ENCRYPTION_KEY out of this JSON, so the
# shape is part of the contract.
resource "azurerm_key_vault_secret" "secret_encryption" {
  name         = "api-secret-encryption"
  key_vault_id = module.keyvault.vault_id
  value        = jsonencode({ SECRET_ENCRYPTION_KEY = random_bytes.secret_encryption_key.base64 })

  # Same reason as the database URL: the grant must exist and have propagated.
  depends_on = [module.keyvault]
}

# The token that starts a root session, the only way in before the deployment
# has an Identity Provider. With AUTH_MODE=idp the API refuses to start without
# it, so it is generated here rather than left to a person.
resource "random_password" "root_token" {
  length  = 48
  special = false
}

# The chart's ExternalSecret reads ROOT_TOKEN out of this JSON, so the shape is
# part of the contract.
resource "azurerm_key_vault_secret" "root_token" {
  name         = "api-root-token"
  key_vault_id = module.keyvault.vault_id
  value        = jsonencode({ ROOT_TOKEN = random_password.root_token.result })

  # Same reason as the database URL: the grant must exist and have propagated.
  depends_on = [module.keyvault]
}

# The license the cluster presents to the registry gateway on every image pull.
# The chart's ExternalSecret extracts DEPLOYMENT_ID and LICENSE_KEY out of this
# JSON and renders the dockerconfigjson pull Secret from them, so the shape is
# part of the contract.
#
# Rotating the license means writing a new version of this secret. External
# Secrets picks it up within its refresh interval, and no pod restarts.
resource "azurerm_key_vault_secret" "registry_license" {
  count = var.license == null ? 0 : 1

  name         = local.license_secret_name
  key_vault_id = module.keyvault.vault_id
  value = jsonencode({
    DEPLOYMENT_ID = var.license.deployment_id
    LICENSE_KEY   = var.license.key
  })

  # Same reason as the database URL: the grant must exist and have propagated.
  depends_on = [module.keyvault]
}

# When the API delivers the license, Terraform creates no secret: Key Vault has
# no secret without a value, so the API's first write creates it and the
# license stays out of the state file. Terraform only lets the API's license
# identity write.
#
# Under `rbac` the role is scoped to the one secret. Key Vault has no built-in
# role that writes and cannot read, so the identity can also read and delete
# that secret, which holds only what the API already has.
resource "azurerm_role_assignment" "registry_license" {
  count = local.license_from_api && var.key_vault_authorization == "rbac" && local.manage_grants ? 1 : 0

  scope                            = local.license_secret_scope
  role_definition_name             = "Key Vault Secrets Officer"
  principal_id                     = module.workload_identity.registry_license_principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# An access policy covers the whole vault, so this one holds the single
# permission the write needs. The identity can set any secret in the vault and
# read none of them.
resource "azurerm_key_vault_access_policy" "registry_license" {
  count = local.license_from_api && var.key_vault_authorization == "access_policy" ? 1 : 0

  key_vault_id = module.keyvault.vault_id
  tenant_id    = data.azurerm_client_config.current.tenant_id
  object_id    = module.workload_identity.registry_license_principal_id

  secret_permissions = ["Set"]
}

# ── In-cluster baseline ──────────────────────────────────────────────────────

module "cluster_config" {
  source = "./cluster-config"

  chart_version              = var.external_secrets_chart_version
  external_secrets_client_id = module.workload_identity.external_secrets_client_id
}

# ── Origin TLS ───────────────────────────────────────────────────────────────
#
# ingress-nginx terminates TLS from a Kubernetes Secret, so on Azure Terraform
# writes the certificate straight into that Secret. No secret store and no
# External Secrets round trip: Terraform is the thing that generated it.
resource "tls_private_key" "origin" {
  count = var.tls_mode == "self_signed" ? 1 : 0

  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "origin" {
  count = var.tls_mode == "self_signed" ? 1 : 0

  private_key_pem = tls_private_key.origin[0].private_key_pem

  subject {
    common_name  = var.ingress_host
    organization = var.name
  }

  dns_names = [var.ingress_host]

  # Ten years, no early renewal, so the certificate is stable across applies.
  validity_period_hours = 87600
  early_renewal_hours   = 0

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "server_auth",
  ]
}

resource "kubernetes_secret_v1" "origin_tls" {
  metadata {
    name      = "roko-platform-tls"
    namespace = module.cluster_config.service_namespace
  }

  type = "kubernetes.io/tls"

  data = var.tls_mode == "self_signed" ? {
    "tls.crt" = tls_self_signed_cert.origin[0].cert_pem
    "tls.key" = tls_private_key.origin[0].private_key_pem
    } : {
    "tls.crt" = ""
    "tls.key" = ""
  }

  # `provided` serves whatever is dropped in, so the value stops being
  # Terraform's after the Secret exists.
  lifecycle {
    ignore_changes = [data]
  }
}

# ── Origin access ────────────────────────────────────────────────────────────

data "http" "cloudflare_ips" {
  count = var.restrict_origin_to_cloudflare ? 1 : 0

  url = "https://api.cloudflare.com/client/v4/ips"

  request_headers = {
    Accept = "application/json"
  }
}

locals {
  cloudflare_ips = var.restrict_origin_to_cloudflare ? jsondecode(data.http.cloudflare_ips[0].response_body).result : null

  origin_ipv4_cidrs = var.restrict_origin_to_cloudflare ? concat(local.cloudflare_ips.ipv4_cidrs, var.extra_origin_cidrs) : []
  origin_ipv6_cidrs = var.restrict_origin_to_cloudflare ? local.cloudflare_ips.ipv6_cidrs : []
}

# ── Ingress controller ───────────────────────────────────────────────────────
#
# AKS has no built-in load balancer controller, so the module installs the one
# the chart's Ingress names. `loadBalancerSourceRanges` is where the Cloudflare
# restriction lands on this cloud: the Azure load balancer, not an annotation.
resource "helm_release" "ingress_nginx" {
  name             = "ingress-nginx"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  version          = var.ingress_nginx_chart_version
  namespace        = "ingress-nginx"
  create_namespace = true

  values = [yamlencode({
    controller = {
      service = {
        loadBalancerSourceRanges = concat(local.origin_ipv4_cidrs, local.origin_ipv6_cidrs)

        # `Local` hands the client address through to the controller, so the
        # API and the access log see it; `Cluster` adds a node hop and hides
        # it. The Azure load balancer still enforces the source ranges either
        # way.
        externalTrafficPolicy = var.ingress_nginx_external_traffic_policy

        # The chart sets appProtocol http/https on the two service ports, which
        # makes the Azure cloud provider build HTTP(S) probes rather than TCP
        # ones and default their request path to "/". The only Ingress rule is
        # host-based, so "/" answers 404, Azure treats anything but a 2xx as
        # unhealthy, and every node drops out of the backend pool: the load
        # balancer then blackholes inbound traffic and Cloudflare reports 522.
        # /healthz is the controller's own endpoint and answers 200 on both
        # ports -- including 443, whose probe is HTTPS and which Azure does not
        # certificate-check, so the self-signed origin cert is not a problem.
        annotations = {
          "service.beta.kubernetes.io/azure-load-balancer-health-probe-request-path" = "/healthz"
        }
      }
    }
  })]

  # Helm waits for a LoadBalancer Service to be given an address, so this release
  # does not return until the ingress controller has a public IP. That is what
  # makes the ingress_hostname output reliable on the first apply.
  timeout         = 900
  wait            = true
  atomic          = true
  cleanup_on_fail = true
}

# ── The platform itself ──────────────────────────────────────────────────────

locals {
  # The proxies in front of the API: Cloudflare and the ingress, or the ingress
  # alone. The built-in IdP reads the forwarded protocol only when this is above
  # 0. At 0 it publishes http endpoints and every sign-in through it fails.
  trusted_proxy_hops = var.restrict_origin_to_cloudflare ? 2 : 1

  # The pull secret, in the shape every pod spec and the agent ServiceAccount
  # take. One name covers every namespace: the `service` copy serves the API and
  # web pods, the `agents` copy the pre-pull DaemonSet and the session Jobs, and
  # the `previews` copy the Live Previews.
  # Empty renders no imagePullSecrets at all.
  #
  # With a license, the chart creates and owns the Secret under the name below;
  # without one, the name points at a Secret somebody else delivers.
  #
  # The API delivers the license unless somebody else owns the pull Secret:
  # Terraform through `license`, or the tenant through `image_pull_secret_name`.
  # Whether a license is set is no secret, and the mark would otherwise reach
  # every value derived from this one.
  license_from_api       = var.license_from_api != null && nonsensitive(var.license == null) && var.image_pull_secret_name == ""
  license_secret_managed = var.license != null || local.license_from_api
  license_secret_name    = "registry-license"
  license_secret_scope   = "${module.keyvault.vault_id}/secrets/${local.license_secret_name}"
  chart_pull_secret_name = "roko-registry-pull"
  pull_secret_name       = local.license_secret_managed ? local.chart_pull_secret_name : var.image_pull_secret_name
  image_pull_secrets     = local.pull_secret_name == "" ? [] : [{ name = local.pull_secret_name }]

  # The registry host the pull credential belongs to. A Docker config entry is
  # keyed by host, so it comes from `image_registry` rather than a second input
  # that could disagree with it.
  registry_host = split("/", var.image_registry)[0]

  # A license the API delivers is for the gateway whatever `image_registry`
  # says. A license filed under Docker Hub's host would be sent to Docker Hub,
  # which refuses it, and the pull would fail.
  license_registry_host = local.license_from_api ? var.license_from_api.registry_host : local.registry_host
}

locals {
  base_platform_values = {
    api = {
      image = {
        repository = "${var.image_registry}/${var.image_names.api}"
        tag        = local.image_tag
      }

      imagePullSecrets = local.image_pull_secrets

      hostingProvider = "azure"
      publicUrl       = "https://${var.ingress_host}"

      # Sent on each status report so the Deployments Portal can link the
      # cluster and its resource group.
      cloud = {
        accountId     = data.azurerm_client_config.current.subscription_id
        region        = azurerm_resource_group.this.location
        resourceGroup = azurerm_resource_group.this.name
        clusterName   = module.aks.cluster_name
      }
      trustedProxyHops = local.trusted_proxy_hops

      # Object storage is Azure Blob. Credentials come from Workload Identity, so
      # no key is set anywhere.
      storage = {
        provider     = "azure"
        azureAccount = module.storage.account_name
      }

      artifacts = { bucket = module.storage.container_name }

      # Secrets come from Key Vault through the ESO controller's federated
      # identity.
      secrets = {
        provider      = "azurekv"
        storeName     = "azure-key-vault"
        azureVaultUrl = module.keyvault.vault_uri
      }

      # The client id of the user-assigned identity, not its principal id: Entra
      # rejects the object id with AADSTS700016.
      workloadIdentity = { clientId = module.workload_identity.api_client_id }

      # The account id is not a credential. The API authenticates to its data
      # plane with the workload identity above.
      foundry = { accountId = module.foundry.account_id }

      # This dedicated identity lets roko-api authenticate to Azure DevOps
      # Boards without a stored PAT. An Azure DevOps organization administrator
      # still grants the identity its project permissions after the apply.
      ticketing = {
        azureDevOpsIdentityClientId = module.workload_identity.tickets_client_id
      }

      # Azure PostgreSQL Flexible Server has no managed rotating secret, so
      # Terraform writes the whole postgres:// URL to this Key Vault secret and
      # ESO maps it straight to DATABASE_URL. host, port and secretArn are unused
      # on this path.
      db = {
        secretName = module.postgres.database_url_secret_name
        ssl        = true
      }

      secretEncryption = { secretName = azurerm_key_vault_secret.secret_encryption.name }
      rootToken        = { secretName = azurerm_key_vault_secret.root_token.name }
      previews         = local.preview_api_values

      license = {
        secretName       = var.license != null ? azurerm_key_vault_secret.registry_license[0].name : local.license_from_api ? local.license_secret_name : ""
        registry         = local.license_registry_host
        pullSecretName   = local.chart_pull_secret_name
        fromApi          = local.license_from_api
        deploymentId     = local.license_from_api ? var.license_from_api.deployment_id : ""
        identityClientId = local.license_from_api ? module.workload_identity.registry_license_client_id : ""
      }

      agents = merge(
        {
          image            = "${var.image_registry}/${var.image_names.agent}:${local.image_tag}"
          checkpointBucket = module.storage.checkpoints_container_name
          imagePullSecrets = local.image_pull_secrets

          # A fixed pool cannot place a pod larger than its nodes, so
          # per-project agent sizing stays off until NAP owns placement.
          resourcesConfigurable = local.nap

          # A public address, which the policy of these pods would allow.
          directEgress = { blockedRanges = module.cluster_config.kubernetes_api_ranges }

          # Agent Jobs reuse the API identity, whose Storage Blob Data
          # Contributor role is scoped to this storage account.
          workloadIdentity = { clientId = module.workload_identity.api_client_id }
        },
        # The session nodes in both shapes: the Karpenter NodePool with the
        # warm pool under NAP, the fixed AKS pool before the subnet grant. Both
        # carry the same label and taint (session-vm.tf).
        local.session_vm_chart_values,
        # Before the subnet grant, Jobs take the fixed pool's pre-NAP sizing:
        # one three-CPU, 8Gi agent per D4s_v5 node.
        local.nap ? {} : {
          maxConcurrency   = 3
          cpu              = "3"
          memory           = "8Gi"
          ephemeralStorage = "8Gi"
        }
      )
    }

    web = {
      image = {
        repository = "${var.image_registry}/${var.image_names.web}"
        tag        = local.image_tag
      }

      imagePullSecrets = local.image_pull_secrets
    }

    ingress = {
      host = var.ingress_host

      # ingress-nginx creates the `nginx` IngressClass itself, so this chart
      # must not.
      ingressClassName   = "nginx"
      createIngressClass = false

      ingressAnnotations = {
        # Prototype bundle uploads stream through the API; raise nginx's 1m
        # default past the 50 MB per-flavor cap. Artifact uploads go direct to
        # Blob via SAS and never traverse the ingress.
        "nginx.ingress.kubernetes.io/proxy-body-size" = "100m"
      }

      tls = { secretName = kubernetes_secret_v1.origin_tls.metadata[0].name }

      previews = local.preview_ingress_values
    }
  }
}

# The API and the web app export to the telemetry gateway only when there is
# one. With telemetry disabled the `otel` key is absent rather than null, so
# each chart's own default stays in place. The security gateway's keys are
# absent in the same way while it is off (security-gateway.tf).
locals {
  platform_values = merge(local.base_platform_values, {
    api = merge(local.base_platform_values.api, local.telemetry_chart_values, local.security_gateway_api_values)
    web = merge(local.base_platform_values.web, local.telemetry_chart_values)
  }, local.security_gateway_chart_values)
}

resource "helm_release" "platform" {
  name       = "roko-platform"
  repository = var.chart_path == "" ? "oci://registry-1.docker.io/rokoplatform" : null
  chart      = var.chart_path == "" ? "roko-platform" : var.chart_path
  version    = var.chart_path == "" ? local.platform_version : null
  namespace  = module.cluster_config.service_namespace

  values = [
    yamlencode(local.platform_values),
    yamlencode(var.chart_values),
  ]

  # Helm's default is 300 seconds, and a first install spends most of that
  # pulling images and booting the API before a pod is ready. Timing out there
  # fails an apply in which everything else succeeded.
  timeout = 900

  # Wait for every workload to be ready, and undo the release if any of them is
  # not. Without atomic, a chart that half-installs leaves a broken release
  # behind and reports success, and the next apply plans against it.
  wait            = true
  wait_for_jobs   = true
  atomic          = true
  cleanup_on_fail = true

  # The chart templates a SecretStore and two ExternalSecrets, so the operator's
  # CRDs have to be registered before Helm applies them. The agents NodePool
  # comes first for the same reason: agent Jobs select it.
  depends_on = [
    module.cluster_config,
    helm_release.ingress_nginx,
    helm_release.vm_session_nodes,
  ]
}
