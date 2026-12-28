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
  description = "The built-in EKS Auto Mode NodePools to enable: `general-purpose`, `system`, or both. At least one must stay on: the platform and the Karpenter that starts the session VM nodes run on them."
  type        = list(string)
  default     = ["general-purpose", "system"]

  validation {
    condition     = alltrue([for pool in var.node_pools : contains(["general-purpose", "system"], pool)])
    error_message = "node_pools accepts only \"general-purpose\" and \"system\"."
  }

  validation {
    condition     = length(var.node_pools) > 0
    error_message = "node_pools needs at least one pool: the platform and Karpenter run on it."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Only 1.36: the add-ons and the Karpenter release that run the session VM nodes are pinned for it. 1.36 leaves standard support in August 2027."
  type        = string
  default     = "1.36"

  validation {
    condition     = var.kubernetes_version == "1.36"
    error_message = "kubernetes_version must be 1.36, the version the session VM nodes' add-ons are pinned for. Upgrade one minor version per apply."
  }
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

variable "preview_domain" {
  description = "A registered domain of its own that Live Previews are served below, for example `acme-previews.net`. Not a subdomain of the domain Chorus is on: the app refuses one. Setting it requests an ACM certificate for `*.<domain>`, and the apply waits up to 20 minutes for the DNS record that proves you own it, which the log and the `preview_domain_validation_record` output name. `preview_domain_record` names the record that leads the domain to the load balancer. An operator then enters the domain in Settings, Deployment, General. Empty: the deployment has no domain for previews, so they stay off."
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

variable "db_max_allocated_storage" {
  description = "The size in GiB that RDS storage autoscaling may grow the database to. RDS adds storage when free space stays under 10% for five minutes, with no downtime. Null turns autoscaling off."
  type        = number
  default     = null

  validation {
    condition     = var.db_max_allocated_storage == null || try(var.db_max_allocated_storage > var.db_allocated_storage, false)
    error_message = "db_max_allocated_storage must be larger than db_allocated_storage."
  }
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

variable "db_statement_timeout_seconds" {
  description = "Seconds after which Postgres cancels a statement on the API's connection pool. Migrations, the workflow engine's own pool and the work the API exempts are not limited. Null sets no limit."
  type        = number
  default     = null

  validation {
    condition     = var.db_statement_timeout_seconds == null || try(var.db_statement_timeout_seconds >= 1 && var.db_statement_timeout_seconds <= 3600 && floor(var.db_statement_timeout_seconds) == var.db_statement_timeout_seconds, false)
    error_message = "db_statement_timeout_seconds must be a whole number from 1 to 3600, or null."
  }
}

variable "db_idle_in_transaction_timeout_seconds" {
  description = "Seconds after which Postgres ends a session of the API's connection pool that sits idle inside a transaction, which frees the locks it held. Null sets no limit."
  type        = number
  default     = null

  validation {
    condition     = var.db_idle_in_transaction_timeout_seconds == null || try(var.db_idle_in_transaction_timeout_seconds >= 1 && var.db_idle_in_transaction_timeout_seconds <= 3600 && floor(var.db_idle_in_transaction_timeout_seconds) == var.db_idle_in_transaction_timeout_seconds, false)
    error_message = "db_idle_in_transaction_timeout_seconds must be a whole number from 1 to 3600, or null."
  }
}

# ── API ──────────────────────────────────────────────────────────────────────

variable "api_replicas" {
  description = "API pods. Null keeps the chart's 2. Each pod opens up to `api_db_pool_size` connections and 20 more for the workflow engine, and a rolling update runs one extra pod, so check the total against the database's `max_connections` before raising either."
  type        = number
  default     = null

  validation {
    condition     = var.api_replicas == null || try(var.api_replicas >= 1 && floor(var.api_replicas) == var.api_replicas, false)
    error_message = "api_replicas must be a whole number of at least 1, or null."
  }
}

variable "api_cpu_request" {
  description = "CPU each API pod requests, as a Kubernetes quantity such as `250m`. Null keeps the chart's `100m`."
  type        = string
  default     = null

  validation {
    condition     = var.api_cpu_request == null || can(regex("^([0-9]+m|[0-9]+(\\.[0-9]+)?)$", var.api_cpu_request))
    error_message = "api_cpu_request must be a Kubernetes CPU quantity such as \"250m\" or \"1\"."
  }
}

variable "api_db_pool_size" {
  description = "The most database connections each API pod's pool opens. Null keeps the chart's 10, which fits the default `db.t4g.micro`. Raise it only on a database whose `max_connections` has room for every pod, as `api_replicas` describes."
  type        = number
  default     = null

  validation {
    condition     = var.api_db_pool_size == null || try(var.api_db_pool_size >= 2 && var.api_db_pool_size <= 200 && floor(var.api_db_pool_size) == var.api_db_pool_size, false)
    error_message = "api_db_pool_size must be a whole number from 2 to 200, or null."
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
  description = "Repository name of each image inside `image_registry`. The defaults are what release-platform.yml publishes to Docker Hub; a deployment that builds its own images into ECR names its own repositories here."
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
  description = "Image tag. Empty means the module's own version, which is the release it deploys. Set only by a lane that builds its own images."
  type        = string
  default     = ""
}

variable "license" {
  description = "The deployment's Chorus license. Set it to pull the platform images through the Chorus registry gateway: the module writes the pair to Secrets Manager, the chart has External Secrets render the pull Secret in the `service`, `agents` and `previews` namespaces, and one apply is enough. null pulls anonymously, which is what public Docker Hub repositories and ECR need. The license passes through the Terraform state file, so keep the state bucket encrypted and its readers limited, or use `image_pull_secret_name` and deliver the Secret yourself."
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
  description = "Name of a kubernetes.io/dockerconfigjson Secret, already present in the `service`, `agents` and `previews` namespaces, that the kubelet authenticates image pulls with. Use it when something outside Terraform delivers the pull credential. Empty, with `license` set, has the chart create and own the Secret instead."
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
  description = "Days after which a checkpoint object expires. Session disk chunks are refreshed every 2 days while a session runs, so an idle session can resume for this many days less 2."
  type        = number
  default     = 30
}

variable "agent_node_idle_timeout" {
  description = "How long an empty session node stays up before Karpenter removes it, as a Karpenter duration (`consolidateAfter`). The warm pool's placeholders keep a node from being empty while a run started in the last hour, so this covers only the tail after they go."
  type        = string
  default     = "5m"

  validation {
    condition     = can(regex("^[0-9]+(ns|us|µs|ms|s|m|h)$", var.agent_node_idle_timeout))
    error_message = "agent_node_idle_timeout must be a Karpenter duration such as \"30s\" or \"1h\"."
  }
}

variable "agent_node_cpu_limit" {
  description = "The most vCPUs the session nodes may have together, which caps their cost. A session that needs more waits. Null sets no limit."
  type        = number
  default     = null
}

variable "agent_warm_pool_size" {
  description = "The warm pool's ceiling: session pods plus spare nodes kept warm never exceed it. It does not limit sessions. A start beyond it only gets no spare node. Null keeps the chart's 3."
  type        = number
  default     = null

  validation {
    condition     = var.agent_warm_pool_size == null || try(var.agent_warm_pool_size >= 1 && floor(var.agent_warm_pool_size) == var.agent_warm_pool_size, false)
    error_message = "agent_warm_pool_size must be a whole number of at least 1, or null."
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

variable "telemetry_cloudwatch_jobs" {
  description = "More CloudWatch metrics for the telemetry gateway to read and export beside the database's, as static jobs of its CloudWatch exporter. Each names one metric namespace, the exact dimensions of one series and the metrics to read. Ignored when telemetry is disabled."
  type = list(object({
    name       = string
    namespace  = string
    regions    = list(string)
    dimensions = list(object({ name = string, value = string }))
    metrics = list(object({
      name       = string
      statistics = list(string)
      period     = number
      length     = number
      nilToZero  = optional(bool, false)
    }))
  }))
  default  = []
  nullable = false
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
variable "manage_session_infrastructure" {
  description = "Create the session VM nodes and the security gateway. False only for a deployment whose own Terraform creates both, and whose `chart_values` name the gateway."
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
