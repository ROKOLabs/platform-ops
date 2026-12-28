# A complete Azure deployment root. Copy this file, replace the values marked
# CHANGE ME, and apply. Nothing else has to be written.
#
# The provider blocks stay here rather than inside the module because a module
# that carries its own provider configuration is a legacy module: Terraform then
# refuses `count`, `for_each` and `depends_on` on it, and removing it leaves
# resources nothing can manage. So they are given here, complete, to copy.

terraform {
  required_version = ">= 1.11"

  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.57, < 5.0" }
    azapi      = { source = "Azure/azapi", version = "~> 2.0" }
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 2.35" }
    helm       = { source = "hashicorp/helm", version = "~> 3.0" }
  }

  # The storage account comes from the one-off bootstrap in the setup guide.
  backend "azurerm" {
    resource_group_name  = "acme-prod-tfstate-rg" # CHANGE ME
    storage_account_name = "acmeprodtfstate"      # CHANGE ME
    container_name       = "tfstate"
    key                  = "platform.tfstate"
  }
}

provider "azurerm" {
  features {}
  subscription_id = "00000000-0000-0000-0000-000000000000" # CHANGE ME
}

# The Foundry account and its model deployments are created through azapi, which
# reads its own subscription rather than azurerm's. Set the same one.
provider "azapi" {
  subscription_id = "00000000-0000-0000-0000-000000000000" # CHANGE ME
}

# AKS hands out an admin kubeconfig, so these read the cluster's own credentials
# rather than shelling out. All four fields are needed: the kubeconfig
# authenticates with a client certificate, so host and CA alone is not a
# credential and every resource fails unauthorized. Both providers depend on the
# module's outputs, so everything they own is applied after the cluster exists.
provider "kubernetes" {
  host                   = module.roko.cluster_endpoint
  cluster_ca_certificate = base64decode(module.roko.cluster_ca_certificate)
  client_certificate     = base64decode(module.roko.cluster_client_certificate)
  client_key             = base64decode(module.roko.cluster_client_key)
}

provider "helm" {
  kubernetes = {
    host                   = module.roko.cluster_endpoint
    cluster_ca_certificate = base64decode(module.roko.cluster_ca_certificate)
    client_certificate     = base64decode(module.roko.cluster_client_certificate)
    client_key             = base64decode(module.roko.cluster_client_key)
  }
}

module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/azure?ref=1.8.1"

  name         = "acme-prod" # CHANGE ME
  location     = "southcentralus"
  ingress_host = "acme.rokolabs.ai" # CHANGE ME

  # Live Previews need a registered domain of their own. See "Live previews" in
  # the README.
  # preview_domain = "acme-previews.net"

  # The default registry is the Chorus registry gateway, which needs the
  # deployment's license. A new deployment has none saved yet, so its first
  # apply pulls from Docker Hub. Remove this line once an administrator has
  # saved the license in the app and the `roko-registry-pull` ExternalSecret
  # reports SecretSynced. See "A new deployment" in the README.
  image_registry = "docker.io/rokoplatform"

  # `name` names the resource group and, by default, everything inside it. Set
  # this to name the contents differently. Every name it feeds is force-new, so
  # it belongs in the first apply, not a later one.
  # resource_prefix = "acme-prod"

  # A /21 for AKS nodes and pods and a /24 for Postgres. Cannot be changed after
  # the VNet is created.
  vnet_cidr = "10.0.0.0/20"

  # Who may reach the Kubernetes API server. Terraform reaches it too, so the
  # address running this has to be in the list.
  api_allowed_cidrs = ["203.0.113.0/24"] # CHANGE ME

  # The fixed system pool and database use these zones. NAP chooses application
  # node zones from the cluster's available capacity.
  zones = ["1", "2", "3"]

  # A standby database in a second zone. It needs a General Purpose SKU, so
  # turning it on means changing postgres_sku_name too.
  high_availability = false

  # Azure makes these four globally unique, so the module cannot derive them.
  storage_account_name = "acmeproduploads" # CHANGE ME
  acr_name             = "acmeprodacr"     # CHANGE ME
  key_vault_name       = "acme-prod-kv"    # CHANGE ME
  postgres_server_name = "acme-prod-pg"    # CHANGE ME

  # These options avoid the Key Vault and ACR role assignments. The module
  # still assigns Foundry User to the API identity and Network Contributor to
  # the AKS identity, so Terraform needs roleAssignments/write at both scopes.
  # key_vault_authorization = "access_policy"
  # acr_enabled             = false

  # When the principal applying this cannot write role assignments on the AKS
  # subnet, the client grants that access itself. Apply once with an empty set,
  # grant each row of `required_role_assignments`, add its key, and apply
  # again. See "Clients that grant roles themselves" in the README.
  # roles_granted_by_client = []

  foundry = {
    account_name = "acme-prod-foundry" # CHANGE ME
    project_name = "acme-prod"         # CHANGE ME
    location     = "eastus2"
  }

  # Telemetry is on by default and sends to otlp.rokolabs.ai. After the first
  # apply, write the ingest key to the `telemetry_headers_secret` output's
  # secret; the README's Telemetry section has the command. Set
  # `telemetry = { enabled = false }` to run without a collector.
  telemetry = { deployment_name = "acme" } # CHANGE ME: the client name in the Deployments Portal
}

# The two values Ops needs to create the DNS record, the Foundry values used by
# the platform and manual model-provider setup, and the two values an Azure
# DevOps administrator needs to identify the managed identity.
output "hostname" { value = module.roko.hostname }
output "ingress_hostname" { value = module.roko.ingress_hostname }
output "foundry_account_id" { value = module.roko.foundry_account_id }
output "foundry_openai_endpoint" { value = module.roko.foundry_openai_endpoint }
output "foundry_gpt_deployment_name" { value = module.roko.foundry_gpt_deployment_name }
output "tickets_identity_client_id" { value = module.roko.tickets_identity_client_id }
output "tickets_identity_principal_id" { value = module.roko.tickets_identity_principal_id }

# The record of `preview_domain`, and the Secret its certificate goes into when
# `tls_mode` is `provided`. Null without a preview domain.
output "preview_domain_record" { value = module.roko.preview_domain_record }
output "preview_domain_tls_secret_id" { value = module.roko.preview_domain_tls_secret_id }

# What a client that grants roles itself must grant. Terraform creates these
# rows itself when `roles_granted_by_client` is null.
output "required_role_assignments" { value = module.roko.required_role_assignments }

# The token that starts the first root session, before the deployment has an
# Identity Provider: `terraform output -raw root_token`.
output "root_token" {
  value     = module.roko.root_token
  sensitive = true
}
