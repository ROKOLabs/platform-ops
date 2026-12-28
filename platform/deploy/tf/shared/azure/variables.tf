variable "name" {
  description = "The resource group's name, and the default prefix for the resources inside it."
  type        = string
}

variable "resource_prefix" {
  description = "Name prefix for the resources inside the group, when they should not be named after it. Empty uses `name`. Every name it feeds is force-new, so setting it on a deployment that already exists rebuilds the VNet, the cluster and the database with it."
  type        = string
  default     = ""
}

variable "location" {
  description = "Azure region."
  type        = string
}

variable "ingress_host" {
  description = "Public hostname the platform serves. It names the Ingress host rule and the origin certificate."
  type        = string
}

# ── Network and cluster ──────────────────────────────────────────────────────

variable "vnet_cidr" {
  description = "VNet address space. CANNOT be changed after creation. A /20 gives AKS a /21 for nodes and pods and Postgres a /24; widen it only for a deployment that will run much more in the cluster."
  type        = string
  default     = "10.0.0.0/20"
}

variable "aks_subnet_cidr" {
  description = "Subnet for AKS nodes and pods. Empty derives it from `vnet_cidr`. Set it only to match a subnet that already exists."
  type        = string
  default     = ""
}

variable "postgres_subnet_cidr" {
  description = "Delegated subnet for the PostgreSQL Flexible Server. Empty derives it from `vnet_cidr`."
  type        = string
  default     = ""
}

variable "kubernetes_version" {
  description = "AKS Kubernetes version, 1.36 or later: a session pod mounts its VM's disk as an image volume, which session VMs were proven with on 1.36."
  type        = string
  default     = "1.36"

  validation {
    condition     = tonumber(split(".", var.kubernetes_version)[1]) >= 36
    error_message = "kubernetes_version must be 1.36 or later, the first version session VMs were proven on. Upgrade one minor version per apply."
  }
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the AKS public API server. Required, with no default, because the only safe default is the one somebody chose. Terraform itself reaches the cluster through this endpoint, so the address applying this module has to be in the list."
  type        = list(string)
}

variable "zones" {
  description = "Availability zones for the fixed AKS system pool and the database. NAP chooses application-node zones. Empty for a region with no zones."
  type        = list(string)
  default     = ["1", "2", "3"]
}

variable "system_node_vm_size" {
  description = "VM size of the two nodes in the fixed AKS system pool. Change it only when the default is unavailable to the subscription, for example restricted in its zones. A change rotates the pool's nodes through a temporary pool."
  type        = string
  default     = "Standard_D4s_v5"
}

variable "high_availability" {
  description = "Run a standby database in a second zone. Off by default; it needs a General Purpose or Memory Optimized `postgres_sku_name`, because a Burstable server cannot run a standby at all."
  type        = bool
  default     = false
}

variable "postgres_sku_name" {
  description = "Flexible Server SKU. Burstable (B_*) is the cheap default and cannot run a standby."
  type        = string
  default     = "B_Standard_B1ms"
}

# ── Globally unique resource names ───────────────────────────────────────────

variable "storage_account_name" {
  description = "Uploads storage account. Globally unique, 3-24 lowercase alphanumerics."
  type        = string
}

variable "acr_name" {
  description = "Container registry. Globally unique, 5-50 alphanumerics. Ignored when `acr_enabled` is false."
  type        = string
  default     = ""
}

variable "acr_enabled" {
  description = "Create the container registry and grant the kubelet AcrPull on it. A deployment that pulls the published images from Docker Hub needs neither, and the grant is a role assignment a Contributor-only principal cannot make."
  type        = bool
  default     = true

  validation {
    condition     = !var.acr_enabled || var.acr_name != ""
    error_message = "acr_name is required when acr_enabled is true."
  }
}

variable "key_vault_name" {
  description = "Key Vault. Globally unique, 3-24 alphanumerics and hyphens."
  type        = string
}

variable "postgres_server_name" {
  description = "PostgreSQL Flexible Server. Globally unique, lowercase."
  type        = string
}

# ── TLS ──────────────────────────────────────────────────────────────────────

variable "tls_mode" {
  description = "`self_signed` generates the origin certificate during the apply and writes it straight to the TLS Secret ingress-nginx reads; the deployment sits behind Cloudflare, which presents the certificate a browser checks. `provided` creates that Secret empty, ignores its value from then on, and serves whatever is dropped into it."
  type        = string
  default     = "self_signed"

  validation {
    condition     = contains(["self_signed", "provided"], var.tls_mode)
    error_message = "tls_mode must be `self_signed` or `provided`."
  }
}

variable "restrict_origin_to_cloudflare" {
  description = "true restricts the ingress load balancer to Cloudflare's published address ranges, read from https://api.cloudflare.com/client/v4/ips during the apply."
  type        = bool
  default     = true
}

variable "extra_origin_cidrs" {
  description = "Additional CIDRs allowed to reach the load balancer, on top of Cloudflare's."
  type        = list(string)
  default     = []
}

variable "preview_domain" {
  description = "A registered domain of its own that Live Previews are served below, for example `acme-previews.net`. Not a subdomain of the domain Chorus is on: the app refuses one. Setting it adds the ingress rule and, as `tls_mode` says for the main hostname, the certificate for `*.<domain>`. `preview_domain_record` names the DNS record to create. An operator then enters the domain in Settings, Deployment, General. Empty: the deployment has no domain for previews, so they stay off."
  type        = string
  default     = ""

  validation {
    condition     = var.preview_domain == "" || can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]([a-z0-9-]*[a-z0-9])?$", var.preview_domain))
    error_message = "preview_domain is a domain in lower case, such as acme-previews.net, without `*.` or https://."
  }

  validation {
    condition     = var.preview_domain == "" || !(endswith(".${var.preview_domain}", ".${var.ingress_host}") || endswith(".${var.ingress_host}", ".${var.preview_domain}"))
    error_message = "preview_domain must be a separate registered domain, neither above nor below ingress_host: previews run other people's code, and a browser would send them Chorus's cookies."
  }
}

variable "ingress_nginx_chart_version" {
  description = "ingress-nginx chart version. The AKS path has no cloud load balancer controller of its own, so the module installs the controller the Ingress names."
  type        = string
  default     = "4.11.3"
}

variable "ingress_nginx_external_traffic_policy" {
  description = "externalTrafficPolicy of the controller's LoadBalancer Service. `Cluster` is the chart's default. `Local` preserves the client address at the cost of an uneven spread across nodes; the Service is patched in place, so changing it keeps the load balancer IP."
  type        = string
  default     = "Cluster"

  validation {
    condition     = contains(["Cluster", "Local"], var.ingress_nginx_external_traffic_policy)
    error_message = "ingress_nginx_external_traffic_policy must be \"Cluster\" or \"Local\"."
  }
}

# ── Images and chart ─────────────────────────────────────────────────────────

variable "image_registry" {
  description = "Registry the chart pulls images from. The default is the Chorus registry gateway, which checks the deployment's license on every pull. The cluster holds the pull Secret for it once the API has delivered the license, which a running deployment did under 1.6.17. A new deployment has no license saved yet, so it sets `docker.io/rokoplatform` for its first apply, or sets `license`."
  type        = string
  default     = "registry.buildwithchorus.com/rokoplatform"

  validation {
    condition     = split("/", var.image_registry)[0] != "registry.buildwithchorus.com" || var.license != null || var.license_from_api != null || var.image_pull_secret_name != ""
    error_message = "The Chorus registry gateway needs a pull Secret. Keep license_from_api, set license or image_pull_secret_name, or set image_registry to another registry."
  }
}

variable "image_names" {
  description = "Repository name of each image inside `image_registry`."
  type = object({
    api              = optional(string, "api")
    web              = optional(string, "web")
    agent            = optional(string, "agent")
    security_gateway = optional(string, "security-gateway")

    vm_session_launcher = optional(string, "vm-session-launcher")
    vm_session_base     = optional(string, "vm-session-base")
  })
  default = {}
}

variable "image_tag" {
  description = "Image tag. Empty means the module's own version, which is the release it deploys."
  type        = string
  default     = ""
}

variable "license" {
  description = "The deployment's Chorus license. Set it to pull the platform images through the Chorus registry gateway: the module writes the pair to Key Vault, the chart has External Secrets render the pull Secret in the `service`, `agents` and `previews` namespaces, and one apply is enough. null pulls anonymously. The license passes through the Terraform state file, so keep the state encrypted and its readers limited, or use `image_pull_secret_name` and deliver the Secret yourself."
  type = object({
    deployment_id = string
    key           = string
  })
  sensitive = true
  default   = null

  validation {
    condition     = var.license == null || can(regex("^[A-Za-z0-9._-]{1,128}$", var.license.deployment_id))
    error_message = "license.deployment_id must be 1 to 128 characters of letters, digits, dot, underscore or hyphen."
  }

  validation {
    condition     = var.license == null || length(var.license.key) > 0
    error_message = "license.key must not be empty."
  }

  validation {
    condition     = var.license == null || var.image_pull_secret_name == ""
    error_message = "Set license or image_pull_secret_name, not both: each names a different owner for the same pull Secret."
  }
}

variable "license_from_api" {
  description = "Let the API deliver the license to the cluster. On by default: the module gives roko-api an identity of its own that may write the `registry-license` secret in Key Vault and nothing else. The API then writes the license it already holds under the deployment id Chorus answers on the status report, External Secrets renders the pull Secret for `registry_host`, and the license never reaches the state file. Pulls from `image_registry` stay as they are. Under `key_vault_authorization = \"rbac\"` the grant is a role on that one secret, which a client that grants roles itself finds in `required_role_assignments`. Under `access_policy` a vault has no per-secret grant, so the identity may set any secret in the vault and read none. Setting `license` or `image_pull_secret_name` turns this off, because each names another owner for the same pull Secret, and so does null. `deployment_id` overrides the id Chorus answers, and most deployments leave it out."
  type = object({
    deployment_id = optional(string, "")
    registry_host = optional(string, "registry.buildwithchorus.com")
  })
  default = {}

  validation {
    condition     = var.license_from_api == null || can(regex("^[A-Za-z0-9._-]{0,128}$", var.license_from_api.deployment_id))
    error_message = "license_from_api.deployment_id must be at most 128 characters of letters, digits, dot, underscore or hyphen."
  }
}

variable "image_pull_secret_name" {
  description = "Name of a kubernetes.io/dockerconfigjson Secret, already present in the `service`, `agents` and `previews` namespaces, that the kubelet authenticates image pulls with. Use it when something outside Terraform delivers the pull credential. Empty, with `license` set, has the chart create and own the Secret instead."
  type        = string
  default     = ""
}

variable "chart_path" {
  description = "Local chart directory or archive. Empty uses the published chart of this module's release."
  type        = string
  default     = ""
}

variable "chart_values" {
  description = "Chart values merged over the values the module computes. The merge is deep."
  type        = any
  default     = {}
}

# ── Container names ──────────────────────────────────────────────────────────
#
# The account, registry, vault and server names above are required because they
# are globally unique. These two are not, so they default, and are overridable
# for the same reason as their AWS counterparts: a deployment adopting a
# container that already holds objects has to be able to name it.

variable "uploads_container_name" {
  description = "Blob container shared by artifacts and prototypes."
  type        = string
  default     = "uploads"
}

variable "checkpoints_container_name" {
  description = "Private Blob container for agent checkpoint archives."
  type        = string
  default     = "agent-checkpoints"
}

variable "agent_checkpoint_expiration_days" {
  description = "Days after its last write at which a session checkpoint is deleted. Null keeps every one. A session VM's launcher writes the chunks it still needs again every 14 days, so set at least 30. An idle session can then resume for that many days less 14, and afterwards starts on an empty disk."
  type        = number
  default     = null

  validation {
    condition     = var.agent_checkpoint_expiration_days == null ? true : var.agent_checkpoint_expiration_days >= 30
    error_message = "agent_checkpoint_expiration_days must be null or at least 30."
  }
}

variable "artifact_cors_origins" {
  description = "Browser origins allowed to PUT/GET the uploads container through SAS URLs. Empty means the deployment's own `https://<ingress_host>` alone."
  type        = list(string)
  default     = []
}

# ── Model deployments ────────────────────────────────────────────────────────

variable "foundry" {
  description = "Microsoft Foundry account, project and model deployments. `azure-openai` is the only provider kind an AKS pod can authenticate, so the GPT deployment is what the platform actually serves. The Claude deployment stays off: no provider kind can address it, and Azure Marketplace does not support CSP subscriptions."
  type = object({
    account_name            = string
    project_name            = string
    location                = optional(string)
    organization_name       = optional(string, "ROKO Labs")
    country_code            = optional(string, "US")
    industry                = optional(string, "technology")
    gpt_deployment_enabled  = optional(bool, true)
    gpt_deployment_name     = optional(string, "gpt-5.4-mini")
    gpt_deployment_sku      = optional(string, "GlobalStandard")
    gpt_deployment_capacity = optional(number, 24000)
    gpt_model_version       = optional(string)
    claude_enabled          = optional(bool, false)
    claude_deployment_name  = optional(string, "claude-sonnet-5")
    claude_deployment_sku   = optional(string, "GlobalStandard")
    claude_capacity         = optional(number, 25)
  })
}

# ── Telemetry ────────────────────────────────────────────────────────────────

variable "telemetry" {
  description = "OpenTelemetry Collector that exports app telemetry, pod and node CPU and memory, cluster state, Postgres statistics and Flexible Server host metrics to an OTLP endpoint. On by default, sending to `https://otlp.rokolabs.ai`, which accepts `http/protobuf` only. `protocol` is `http/protobuf` or `grpc`. `header_names` are the headers sent with every export; their values come from the `telemetry_headers_secret` secret, never from Terraform. `deployment_name` is the `roko.deployment` attribute on every signal; null means `resource_prefix`, or `name` when that is empty."
  type = object({
    enabled         = optional(bool, true)
    endpoint        = optional(string, "https://otlp.rokolabs.ai")
    protocol        = optional(string, "http/protobuf")
    header_names    = optional(list(string), ["api-key"])
    deployment_name = optional(string)
  })
  default  = {}
  nullable = false

  validation {
    condition     = can(regex("^https?://.+", var.telemetry.endpoint))
    error_message = "telemetry.endpoint must be an http:// or https:// URL."
  }

  validation {
    condition     = contains(["http/protobuf", "grpc"], var.telemetry.protocol)
    error_message = "telemetry.protocol must be \"http/protobuf\" or \"grpc\"."
  }
}

# ── Security gateway ─────────────────────────────────────────────────────────

variable "security_gateway" {
  description = "The security gateway each agent session reaches the internet through. `platform_hosts` adds hosts that sessions in a Blocklist or Allowed hosts only project may always reach on ports 80 and 443, beside the model API, the checkpoint storage and the identity endpoints this module adds."
  type = object({
    platform_hosts = optional(list(string), [])
  })
  default  = {}
  nullable = false
}

# ── Misc ─────────────────────────────────────────────────────────────────────

variable "roles_granted_by_client" {
  description = "null: Terraform creates the AKS subnet role assignment, which needs Microsoft.Authorization/roleAssignments/write on the subnet (the default). A set: the client creates it by hand, and each entry names a row of `required_role_assignments` that is in place. The keys are `aks-subnet` and `registry-license`. Without `aks-subnet` the cluster keeps the pre-NAP shape of system-assigned identity, fixed `agents` pool, and no node auto-provisioning. `registry-license` changes nothing in the plan: until the role is granted the API logs that it cannot write the license, and pulls stay as they are. Never remove a key; the plan then tears down what depends on it. See \"Clients that grant roles themselves\" in the README."
  type        = set(string)
  default     = null

  validation {
    condition = var.roles_granted_by_client == null || alltrue([
      for role in var.roles_granted_by_client : contains(["aks-subnet", "registry-license"], role)
    ])
    error_message = "roles_granted_by_client accepts only \"aks-subnet\" and \"registry-license\"."
  }
}

variable "key_vault_authorization" {
  description = "How the vault authorizes. `rbac` grants through role assignments and needs Microsoft.Authorization/roleAssignments/write from the principal applying the module. `access_policy` grants through vault access policies, which Contributor alone can write. Switching an existing vault between the two needs roleAssignments/write in either direction, so choose before the first apply."
  type        = string
  default     = "rbac"

  validation {
    condition     = contains(["rbac", "access_policy"], var.key_vault_authorization)
    error_message = "key_vault_authorization must be \"rbac\" or \"access_policy\"."
  }
}

variable "key_vault_soft_delete_retention_days" {
  description = "How long a deleted vault, and a deleted secret in it, can be recovered. 7 to 90. Seven is Azure's minimum and keeps the name-reservation trap short; a deployment holding secrets seeded by hand may want longer."
  type        = number
  default     = 7

  validation {
    condition     = var.key_vault_soft_delete_retention_days >= 7 && var.key_vault_soft_delete_retention_days <= 90
    error_message = "key_vault_soft_delete_retention_days must be between 7 and 90."
  }
}

variable "extra_secrets_officer_object_ids" {
  description = "Additional principals granted full secret access (Key Vault Secrets Officer under `rbac`, an access policy under `access_policy`), on top of the Terraform principal."
  type        = list(string)
  default     = []
}

variable "agent_node_idle_timeout" {
  description = "How long an empty session node stays up before node auto-provisioning removes it, as a Karpenter duration (`consolidateAfter`). NAP shape only."
  type        = string
  default     = "10m"

  validation {
    condition     = can(regex("^[0-9]+(ns|us|µs|ms|s|m|h)$", var.agent_node_idle_timeout))
    error_message = "agent_node_idle_timeout must be a Karpenter duration such as \"30s\" or \"1h\"."
  }
}

variable "agent_node_cpu_limit" {
  description = "The most vCPUs the session nodes may have together, which caps their cost. A session that needs more waits. Null sets no limit. NAP shape only."
  type        = number
  default     = null
}


variable "external_secrets_chart_version" {
  description = "external-secrets chart version installed into the cluster."
  type        = string
  default     = "2.8.0"
}

variable "tags" {
  description = "Tags added to every taggable resource."
  type        = map(string)
  default     = {}
}
