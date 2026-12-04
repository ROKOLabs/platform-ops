variable "name" {
  description = "Name prefix for every resource this module creates, for example `acme-prod`."
  type        = string
}

variable "region" {
  description = "AWS region. Must match the region the calling provider is configured for."
  type        = string
}

variable "ingress_host" {
  description = "Public hostname the platform serves, for example `eyeq.rokolabs.ai`. It names the Ingress host rule and the origin certificate."
  type        = string
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the EKS public API endpoint. Required, with no default, because the only safe default is the one somebody chose: an open control plane is a decision, not an accident. Terraform itself reaches the cluster through this endpoint, so the address applying this module has to be in the list."
  type        = list(string)
}

# ── Network ──────────────────────────────────────────────────────────────────

variable "vpc_cidr" {
  description = "VPC CIDR. Cannot be changed after creation. A /20 gives each zone a /22 for pods and a /24 for load balancers, which is ample for this platform; widen it only for a deployment that will run much more in the cluster."
  type        = string
  default     = "10.0.0.0/20"
}

variable "private_subnet_cidrs" {
  description = "Private subnet CIDRs, one per zone, in the same order as `azs`. Empty derives them from `vpc_cidr`. Set them only to match subnets that already exist."
  type        = list(string)
  default     = []
}

variable "public_subnet_cidrs" {
  description = "Public subnet CIDRs, one per zone, in the same order as `azs`. Empty derives them from `vpc_cidr`."
  type        = list(string)
  default     = []
}

variable "azs" {
  description = "Availability zones. One private and one public subnet are created per zone, sized from `vpc_cidr`. Three is the sensible floor rather than two: a zone is also where compute comes from, and in a constrained region a third zone is often the difference between a node being provisioned and a pod staying Pending. It is independent of `high_availability`, which decides what is duplicated across the zones you list."
  type        = list(string)
}

variable "high_availability" {
  description = "One switch for the two places a deployment trades cost against surviving the loss of a zone: on runs a NAT gateway per zone rather than one shared, and a standby database in a second zone. Off is the default because losing a zone is rare and both cost real money every month; turn it on for a deployment whose downtime costs more than the standby does."
  type        = bool
  default     = false
}

# ── Cluster access ───────────────────────────────────────────────────────────

variable "node_pools" {
  description = "The built-in EKS Auto Mode NodePools to enable: `general-purpose`, `system`, or both. At least one must stay on: EKS provisions the `default` NodeClass the agents NodePool references only while one is enabled, and the plan fails otherwise."
  type        = list(string)
  default     = ["general-purpose", "system"]

  validation {
    condition     = alltrue([for pool in var.node_pools : contains(["general-purpose", "system"], pool)])
    error_message = "node_pools accepts only \"general-purpose\" and \"system\"."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. 1.36 leaves standard support in August 2027; a version already near its end date puts a deployment into an upgrade or into extended-support pricing shortly after it is created."
  type        = string
  default     = "1.36"
}

variable "admin_principal_arns" {
  description = "IAM principal ARNs granted cluster admin, in addition to whoever applies this module. Roles and users both work. Use the FULL pathful ARN: EKS rejects path-stripped SSO role ARNs as invalid principals."
  type        = list(string)
  default     = []
}

variable "viewer_principal_arns" {
  description = "IAM principal ARNs granted cluster-wide read access. Same pathful-ARN rule as above."
  type        = list(string)
  default     = []
}

variable "grant_terraform_principal_admin" {
  description = "Grant cluster admin to the identity applying this module. Terraform reaches the cluster through the same endpoint it just created, so without access of its own the apply builds the network, the cluster and the database and then fails Unauthorized on the first namespace. Turn it off only where two identities apply the same state, because the entry then follows whichever one applied last and every apply shows a diff; list them both in `admin_principal_arns` instead."
  type        = bool
  default     = true
}

# ── TLS ──────────────────────────────────────────────────────────────────────

variable "tls_mode" {
  description = "`self_signed` generates the origin certificate during the apply and imports it into ACM; the deployment sits behind Cloudflare, which presents the certificate a browser checks. `provided` uses the ACM certificate named by `tls_certificate_arn` instead and generates nothing."
  type        = string
  default     = "self_signed"

  validation {
    condition     = contains(["self_signed", "provided"], var.tls_mode)
    error_message = "tls_mode must be `self_signed` or `provided`."
  }
}

variable "tls_certificate_arn" {
  description = "ACM certificate ARN the load balancer serves. Required when `tls_mode` is `provided`, ignored otherwise."
  type        = string
  default     = ""

  validation {
    condition     = var.tls_mode != "provided" || var.tls_certificate_arn != ""
    error_message = "tls_certificate_arn is required when tls_mode is `provided`."
  }
}

variable "restrict_origin_to_cloudflare" {
  description = "true restricts the load balancer to Cloudflare's published address ranges, read from https://api.cloudflare.com/client/v4/ips during the apply. It is what makes an unvalidated Cloudflare-to-origin hop acceptable, so leave it on unless the deployment does not sit behind Cloudflare."
  type        = bool
  default     = true
}

variable "extra_origin_cidrs" {
  description = "Additional IPv4 CIDRs allowed to reach the load balancer, on top of Cloudflare's. Use it to reach a locked-down origin directly for debugging."
  type        = list(string)
  default     = []
}

# ── Database ─────────────────────────────────────────────────────────────────

variable "db_instance_class" {
  description = "Postgres instance class."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_allocated_storage" {
  description = "Postgres storage in GiB."
  type        = number
  default     = 20
}

variable "db_engine_version" {
  description = "Postgres major version, or a full minor version to pin one. AWS resolves a major to its current minor and keeps it there through the maintenance window."
  type        = string
  default     = "17"
}

variable "db_apply_immediately" {
  description = "false applies an instance class, storage or credential change in the next maintenance window. true applies it at once, with the reboot that implies, which is what a deployment nobody depends on wants and a deployment somebody depends on does not."
  type        = bool
  default     = false
}

variable "db_backup_retention_days" {
  description = "Automated backup retention."
  type        = number
  default     = 7
}

variable "db_deletion_protection" {
  description = "true refuses to destroy the instance until it is turned off and applied."
  type        = bool
  default     = true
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
  description = "Repository name of each image inside `image_registry`. The defaults are what release-platform.yml publishes to Docker Hub; a deployment that builds its own images into ECR names its own repositories here."
  type = object({
    api              = optional(string, "api")
    web              = optional(string, "web")
    agent            = optional(string, "agent")
    security_gateway = optional(string, "security-gateway")
  })
  default = {}
}

variable "image_tag" {
  description = "Image tag. Empty means the module's own version, which is the release it deploys. Set only by a lane that builds its own images."
  type        = string
  default     = ""
}

variable "license" {
  description = "The deployment's Chorus license. Set it to pull the platform images through the Chorus registry gateway: the module writes the pair to Secrets Manager, the chart has External Secrets render the pull Secret in the `service` and `agents` namespaces, and one apply is enough. null pulls anonymously, which is what public Docker Hub repositories and ECR need. The license passes through the Terraform state file, so keep the state bucket encrypted and its readers limited, or use `image_pull_secret_name` and deliver the Secret yourself."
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
  description = "Let the API deliver the license to the cluster. On by default: the module creates the license secret in Secrets Manager with no value and lets the API write it. The API then writes the license it already holds under the deployment id Chorus answers on the status report, External Secrets renders the pull Secret for `registry_host`, and the license never reaches the state file. Pulls from `image_registry` stay as they are. Setting `license` or `image_pull_secret_name` turns this off, because each names another owner for the same pull Secret, and so does null. `deployment_id` overrides the id Chorus answers, and most deployments leave it out."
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
  description = "Name of a kubernetes.io/dockerconfigjson Secret, already present in the `service` and `agents` namespaces, that the kubelet authenticates image pulls with. Use it when something outside Terraform delivers the pull credential. Empty, with `license` set, has the chart create and own the Secret instead."
  type        = string
  default     = ""
}

variable "chart_values" {
  description = "Chart values merged over the values the module computes. The merge is deep, so overriding one nested key leaves its siblings in place."
  type        = any
  default     = {}
}

# ── Names ────────────────────────────────────────────────────────────────────
#
# Every name defaults to one derived from `name`, which is what a new deployment
# wants. They are overridable because a bucket name and a repository name are
# both force-new and a bucket holding objects cannot be renamed, so a deployment
# adopting resources that already exist has to be able to state their names
# rather than move their contents.

variable "uploads_bucket_name" {
  description = "Uploads bucket. Empty means `<name>-uploads`."
  type        = string
  default     = ""
}

variable "checkpoints_bucket_name" {
  description = "Agent checkpoints bucket. Empty means `<name>-agent-checkpoints`."
  type        = string
  default     = ""
}

variable "ecr_repository_names" {
  description = "ECR repository per image. Each unset key means `<name>-<key>`."
  type = object({
    api   = optional(string)
    web   = optional(string)
    agent = optional(string)
  })
  default = {}
}

variable "artifact_cors_origins" {
  description = "Browser origins allowed to PUT/GET the uploads bucket through presigned URLs. Empty means the deployment's own `https://<ingress_host>` alone."
  type        = list(string)
  default     = []
}

# ── Agents ───────────────────────────────────────────────────────────────────

variable "agent_bedrock_model_arns" {
  description = "Bedrock model and inference-profile ARNs the agent and API roles may invoke. The model catalogue changes at the speed of vendor releases, so the default covers any model in the account; the boundary doing the work is the run's isolated namespace."
  type        = list(string)
  default = [
    "arn:aws:bedrock:*::foundation-model/*",
    "arn:aws:bedrock:*:*:inference-profile/*",
  ]
}

variable "agent_checkpoint_prefix" {
  description = "Key prefix the session host writes checkpoints under. roko-api sets CHECKPOINT_PREFIX=sessions on every session pod. Both IAM grants are scoped to it."
  type        = string
  default     = "sessions"
}

variable "agent_checkpoint_expiration_days" {
  description = "Backstop expiry for checkpoint objects the backend's own cleanup and daily sweep did not remove."
  type        = number
  default     = 30
}

variable "agent_vm_isolation" {
  description = "Run each agent session pod in its own VM through AWS Nitro Sandboxes (runtime class `isolated-sandbox`), with rootless Podman as the session's container engine in a container without `privileged`. Needs Kubernetes 1.36 or later. The agents NodePool does not change. False runs session pods on the node's runc with a privileged Docker daemon, for a region or Kubernetes version that cannot run Nitro Sandboxes (Chorus CR-987)."
  type        = bool
  default     = true

  validation {
    condition     = !var.agent_vm_isolation || tonumber(split(".", var.kubernetes_version)[1]) >= 36
    error_message = "agent_vm_isolation needs kubernetes_version 1.36 or later, the first version EKS Auto Mode runs Nitro Sandboxes on. Upgrade one minor version per apply, or set agent_vm_isolation = false."
  }
}

variable "agent_node_idle_timeout" {
  description = "How long an empty node on the agents NodePool stays up before Karpenter removes it, as a Karpenter duration (`consolidateAfter`). The warm pool's placeholders keep a node from being empty while a run started in the last hour, so this covers only the tail after they go."
  type        = string
  default     = "30s"

  validation {
    condition     = can(regex("^[0-9]+(ns|us|µs|ms|s|m|h)$", var.agent_node_idle_timeout))
    error_message = "agent_node_idle_timeout must be a Karpenter duration such as \"30s\" or \"1h\"."
  }
}

variable "keda_chart_version" {
  description = "kedacore/keda chart version installed into the cluster. KEDA scales the warm pool's placeholder Deployment from the API."
  type        = string
  default     = "2.20.2"
}

# ── Budget ───────────────────────────────────────────────────────────────────

variable "monthly_budget_usd" {
  description = "Monthly cost budget in USD. Null creates no budget."
  type        = number
  default     = null
}

variable "budget_notify_emails" {
  description = "Addresses the budget alerts. Required when `monthly_budget_usd` is set."
  type        = list(string)
  default     = []

  validation {
    condition     = var.monthly_budget_usd == null || length(var.budget_notify_emails) > 0
    error_message = "budget_notify_emails is required when monthly_budget_usd is set."
  }
}

# ── Telemetry ────────────────────────────────────────────────────────────────

variable "telemetry" {
  description = "OpenTelemetry Collector that exports app telemetry, pod and node CPU and memory, cluster state, Postgres statistics and RDS host metrics to an OTLP endpoint. On by default, sending to `https://otlp.rokolabs.ai`, which accepts `http/protobuf` only. `protocol` is `http/protobuf` or `grpc`. `header_names` are the headers sent with every export; their values come from the `telemetry_headers_secret` secret, never from Terraform. `deployment_name` is the `roko.deployment` attribute on every signal; null means `name`."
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
  description = "The security gateway that agent sessions reach the internet through. `enabled` installs it with no traffic. `session_proxy` decides which projects' sessions use it: `off`, a comma-separated list of project slugs, or `all`. While it is not `off`, those sessions get the gateway as their proxy, no DNS, and a NetworkPolicy that allows only the gateway, the API and the telemetry collector, so the cluster must enforce NetworkPolicy. `platform_hosts` adds hosts that sessions in a Blocklist or Allowed hosts only project may always reach on ports 80 and 443, beside the model API, the checkpoint storage and the identity endpoints this module adds."
  type = object({
    enabled        = optional(bool, false)
    session_proxy  = optional(string, "off")
    platform_hosts = optional(list(string), [])
  })
  default  = {}
  nullable = false

  validation {
    condition     = can(regex("^(off|all|[a-z0-9][a-z0-9-]*(,[a-z0-9][a-z0-9-]*)*)$", var.security_gateway.session_proxy))
    error_message = "security_gateway.session_proxy must be \"off\", \"all\", or project slugs separated by commas with no spaces."
  }

  validation {
    condition     = var.security_gateway.enabled || var.security_gateway.session_proxy == "off"
    error_message = "security_gateway.session_proxy needs security_gateway.enabled = true."
  }
}

# ── Misc ─────────────────────────────────────────────────────────────────────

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

variable "plan_principal_arns" {
  description = "IAM principals allowed to read Kubernetes resources, including Helm release Secrets, for Terraform plans. They receive no Kubernetes write permissions. Keep separate from admin_principal_arns and viewer_principal_arns."
  type        = list(string)
  default     = []
}

variable "chart_path" {
  description = "Local chart directory or archive. Empty uses the published chart."
  type        = string
  default     = ""
}
variable "chart_version" {
  description = "Published chart version override. Empty uses this module's release."
  type        = string
  default     = ""
}
variable "chart_repository" {
  description = "Registry for a published chart."
  type        = string
  default     = "oci://registry-1.docker.io/rokoplatform"
}
variable "existing_encryption_secret_name" {
  description = "Adopt an existing encryption secret without reading or rotating its value. Empty generates a new key."
  type        = string
  default     = ""
}
variable "manage_agent_node_pool" {
  description = "Create the agents NodePool with Helm. False retains a deployment's existing Terraform-managed NodePool."
  type        = bool
  default     = true
}
variable "viewer_principal_kubernetes_groups" {
  description = "Extra Kubernetes groups for viewer principals."
  type        = map(list(string))
  default     = {}
}
variable "ecr_untagged_expiry_days" {
  description = "Retention for untagged image layers."
  type        = number
  default     = 365
}

variable "external_admin_principal_arns" {
  description = "Apply principals whose cluster access is managed by a separate bootstrap state."
  type        = list(string)
  default     = []
}

variable "network_tags" {
  description = "Additional tags for the network and cluster, preserving adopted deployment metadata."
  type        = map(string)
  default     = {}
}

variable "network_policy_enforcement" {
  description = "Start the EKS Auto Mode Network Policy Controller so the cluster enforces Kubernetes NetworkPolicy. Pods that no policy selects keep all traffic. The egress gateway needs this to stop sessions from going around it."
  type        = bool
  default     = false
}
