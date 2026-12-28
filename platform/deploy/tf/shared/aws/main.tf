# One composed module per cloud: a deployment sets one `source` and this module
# owns the whole thing — network, cluster, database, object storage, registries,
# budget, secrets, and the Helm releases that run the platform.
#
# `main.tf` sits beside the child directories, so `…//modules/aws` roots here and
# each child resolves as `./network`, `./eks-cluster` and so on. Every child is
# still a valid module on its own; nothing here depends on that.

locals {
  tags = merge(
    {
      Project   = var.name
      ManagedBy = "terraform"
    },
    var.tags,
  )

  # Empty `image_tag` means the release this module is. Only a lane that builds
  # its own images sets it (Roko's dev deployment, at a `sha-` tag).
  image_tag = var.image_tag != "" ? var.image_tag : local.platform_version

  uploads_bucket     = var.uploads_bucket_name != "" ? var.uploads_bucket_name : "${var.name}-uploads"
  checkpoints_bucket = var.checkpoints_bucket_name != "" ? var.checkpoints_bucket_name : "${var.name}-agent-checkpoints"

  ecr_repositories = {
    for image in ["api", "web", "agent"] :
    image => coalesce(lookup(var.ecr_repository_names, image, null), "${var.name}-${image}")
  }
}

data "aws_caller_identity" "current" {}

# ── Network and cluster ──────────────────────────────────────────────────────

module "network" {
  source = "./network"

  name                 = var.name
  cidr                 = var.vpc_cidr
  azs                  = var.azs
  private_subnet_cidrs = var.private_subnet_cidrs
  public_subnet_cidrs  = var.public_subnet_cidrs
  single_nat_gateway   = !var.high_availability
  tags                 = merge(local.tags, var.network_tags)
}

# The ARN of whoever is applying, resolved to the IAM principal EKS wants. The
# caller identity of an assumed role is the session
# (arn:aws:sts::…:assumed-role/Role/session), which EKS rejects; session context
# resolves it back to the role, keeping the path that an SSO role needs.
data "aws_iam_session_context" "current" {
  arn = data.aws_caller_identity.current.arn
}

module "cluster" {
  source = "./eks-cluster"

  name               = var.name
  kubernetes_version = var.kubernetes_version
  vpc_id             = module.network.vpc_id
  private_subnet_ids = module.network.private_subnet_ids
  api_allowed_cidrs  = var.api_allowed_cidrs

  admin_principal_arns               = local.admin_principal_arns
  viewer_principal_arns              = var.viewer_principal_arns
  viewer_principal_kubernetes_groups = var.viewer_principal_kubernetes_groups

  node_pools = var.node_pools

  tags = merge(local.tags, var.network_tags)
}

locals {
  terraform_principal_arn = data.aws_iam_session_context.current.issuer_arn

  admin_principal_arns = var.grant_terraform_principal_admin ? distinct(concat(
    var.admin_principal_arns,
    [local.terraform_principal_arn],
  )) : var.admin_principal_arns
}

# With the grant turned off, the failure is otherwise an Unauthorized twenty
# minutes into an apply that has already built the cluster. This refuses the plan
# in seconds instead, and names the ARN to add.
#
# A `lifecycle` precondition rather than a `check` block: a check block reports a
# warning and exits zero, so a plan would still be applied.
resource "terraform_data" "cluster_access_preflight" {
  input = {
    admin_principals = local.admin_principal_arns
    plan_principals  = var.plan_principal_arns
  }

  lifecycle {
    precondition {
      condition = contains(var.external_admin_principal_arns, local.terraform_principal_arn) || var.grant_terraform_principal_admin || contains(var.plan_principal_arns, local.terraform_principal_arn) || contains(
        var.admin_principal_arns,
        local.terraform_principal_arn,
      )
      error_message = join("", [
        "grant_terraform_principal_admin is off and ",
        local.terraform_principal_arn,
        " is not in admin_principal_arns or plan_principal_arns. Add an apply identity to admin_principal_arns, or a read-only plan identity to plan_principal_arns.",
      ])
    }
  }
}

module "baseline" {
  source = "./cluster-baseline"
}

# ── Database ─────────────────────────────────────────────────────────────────

# Auto Mode nodes attach the cluster's primary security group, so allowing that
# one group covers every pod without tracking node groups.
resource "aws_security_group" "db" {
  name        = "${var.name}-db"
  description = "Postgres access from the EKS cluster"
  vpc_id      = module.network.vpc_id

  tags = merge(local.tags, { Name = "${var.name}-db" })
}

resource "aws_vpc_security_group_ingress_rule" "db_from_cluster" {
  security_group_id = aws_security_group.db.id
  # The EKS-managed group, not the module-created `cluster_security_group_id`.
  # Only this one is attached to nodes; allowing the other admits nothing and
  # every pod fails to reach Postgres.
  referenced_security_group_id = module.cluster.cluster_primary_security_group_id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

resource "aws_db_subnet_group" "db" {
  name       = "${var.name}-db"
  subnet_ids = module.network.private_subnet_ids
  tags       = local.tags
}

# Static, self-managed master password — deliberately NOT the RDS-managed one.
# The API reads DATABASE_URL from its pod env once at startup and never re-reads
# it, so RDS's automatic 7-day rotation silently breaks every query between
# deploys. Holding the password here means it never changes underneath a running
# pod. The trade-off is that the value lives in the (encrypted, remote) state.
resource "random_password" "db_master" {
  length = 32
  # The password lands unencoded in DATABASE_URL's userinfo
  # (postgres://user:PASSWORD@host), which the app parses with the WHATWG URL
  # parser. On top of RDS Postgres forbidding '/', '@', '"' and space, that rules
  # out three more: '#' and '?' make new URL() throw, and '%' is mis-read as a
  # percent-escape on decode.
  override_special = "!$^&*()-_=+[]{}:."
}

resource "time_static" "db" {}

resource "aws_db_instance" "platform" {
  identifier     = "${var.name}-platform"
  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name           = "platform"
  username          = "roko"
  password          = random_password.db_master.result
  apply_immediately = var.db_apply_immediately

  db_subnet_group_name   = aws_db_subnet_group.db.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false

  multi_az                = var.high_availability
  backup_retention_period = var.db_backup_retention_days
  copy_tags_to_snapshot   = true

  deletion_protection = var.db_deletion_protection
  skip_final_snapshot = false
  # Stamped with the instance's creation time. A fixed name works once: RDS keeps
  # the snapshot after the instance is gone, so the next destroy of a
  # same-named deployment is refused because that identifier is taken.
  final_snapshot_identifier = "${var.name}-platform-final-${formatdate("YYYYMMDDhhmmss", time_static.db.rfc3339)}"

  tags = local.tags
}

# ── Secrets ──────────────────────────────────────────────────────────────────
#
# Terraform generates every secret this deployment needs. The module takes no
# secret as an input, so there is no value for a deployment to paste in and none
# for a public repository to leak. External Secrets Operator projects them into
# the namespace; the grant below is one name prefix, so a new secret is a change
# here alone.

# Written in the same JSON shape ({username, password}) the RDS-managed secret
# used, so the roko-api chart's ExternalSecret and its DATABASE_URL template need
# no change.
resource "aws_secretsmanager_secret" "db_master" {
  name = "${var.name}/db-master"
  tags = local.tags
}

resource "aws_secretsmanager_secret_version" "db_master" {
  secret_id = aws_secretsmanager_secret.db_master.id
  secret_string = jsonencode({
    username = aws_db_instance.platform.username
    password = random_password.db_master.result
  })
}

# AES-256-GCM key the API encrypts stored model-provider and code-host
# credentials with. It used to be created by hand, and a deployment that forgot
# it lost the feature with no error at deploy time.
resource "random_bytes" "secret_encryption_key" {
  count  = var.existing_encryption_secret_name == "" ? 1 : 0
  length = 32
}

resource "aws_secretsmanager_secret" "secret_encryption" {
  count = var.existing_encryption_secret_name == "" ? 1 : 0
  name  = "${var.name}/api-secret-encryption"
  tags  = local.tags
}

# The chart's ExternalSecret reads SECRET_ENCRYPTION_KEY out of this JSON, so
# the shape is part of the contract.
resource "aws_secretsmanager_secret_version" "secret_encryption" {
  count         = var.existing_encryption_secret_name == "" ? 1 : 0
  secret_id     = aws_secretsmanager_secret.secret_encryption[0].id
  secret_string = jsonencode({ SECRET_ENCRYPTION_KEY = random_bytes.secret_encryption_key[0].base64 })
}

# The token that starts a root session, the only way in before the deployment
# has an Identity Provider. With AUTH_MODE=idp the API refuses to start without
# it, so it is generated here rather than left to a person.
resource "random_password" "root_token" {
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "root_token" {
  name = "${var.name}/api-root-token"
  tags = local.tags
}

# The chart's ExternalSecret reads ROOT_TOKEN out of this JSON, so the shape is
# part of the contract.
resource "aws_secretsmanager_secret_version" "root_token" {
  secret_id     = aws_secretsmanager_secret.root_token.id
  secret_string = jsonencode({ ROOT_TOKEN = random_password.root_token.result })
}

# The license the cluster presents to the registry gateway on every image pull.
# The chart's ExternalSecret extracts DEPLOYMENT_ID and LICENSE_KEY out of this
# JSON and renders the dockerconfigjson pull Secret from them, so the shape is
# part of the contract.
#
# Rotating the license means writing a new version here. External Secrets picks
# it up within its refresh interval, and no pod restarts.
#
# When the API delivers the license, Terraform creates the secret and never a
# version: the API writes the value, so the license stays out of the state file.
resource "aws_secretsmanager_secret" "registry_license" {
  count = local.license_secret_managed ? 1 : 0

  name = "${var.name}/registry-license"
  tags = local.tags
}

resource "aws_secretsmanager_secret_version" "registry_license" {
  count = var.license == null ? 0 : 1

  secret_id = aws_secretsmanager_secret.registry_license[0].id
  secret_string = jsonencode({
    DEPLOYMENT_ID = var.license.deployment_id
    LICENSE_KEY   = var.license.key
  })
}

# ── Object storage ───────────────────────────────────────────────────────────

resource "aws_s3_bucket" "uploads" {
  bucket = local.uploads_bucket
  tags   = local.tags
}

resource "aws_s3_bucket_public_access_block" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "uploads" {
  bucket = aws_s3_bucket.uploads.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  rule {
    id     = "cleanup"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
}

# The browser PUTs and GETs this bucket directly through presigned URLs, so it
# must allow the frontend origin cross-origin. ExposeHeaders lets the browser
# read the ETag the confirm step records.
resource "aws_s3_bucket_cors_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  cors_rule {
    allowed_methods = ["PUT", "GET", "HEAD"]
    allowed_origins = length(var.artifact_cors_origins) > 0 ? var.artifact_cors_origins : ["https://${var.ingress_host}"]
    allowed_headers = ["*"]
    expose_headers  = ["ETag"]
    max_age_seconds = 3000
  }
}

# Agent run checkpoints: a working-tree archive plus the opencode session export,
# written by the pod's supervisor so a blocked or retried run resumes where it
# stopped. Kept apart from uploads because a session export carries tool output,
# which can echo a token — so this bucket is encrypted, never public, and its
# objects are short-lived by policy as well as by the backend deleting them.
resource "aws_s3_bucket" "checkpoints" {
  bucket = local.checkpoints_bucket
  tags   = local.tags
}

resource "aws_s3_bucket_public_access_block" "checkpoints" {
  bucket = aws_s3_bucket.checkpoints.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "checkpoints" {
  bucket = aws_s3_bucket.checkpoints.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Checkpoints expire this many days after they are written. A session's disk
# checkpoint references chunk objects written earlier, so the snapshotter
# sidecar copies each chunk older than 2 days onto itself at a checkpoint,
# which restarts its age: an idle session keeps its newest checkpoint for the
# expiry less 2 days. The bucket is unversioned, so an expiry is a real delete.
resource "aws_s3_bucket_lifecycle_configuration" "checkpoints" {
  bucket = aws_s3_bucket.checkpoints.id

  # Not the disks of Live Previews, under `previews/`: they are read for as
  # long as members open them, and roko-api deletes each one itself.
  rule {
    id     = "expire"
    status = "Enabled"

    filter {
      prefix = "${var.agent_checkpoint_prefix}/"
    }

    expiration {
      days = var.agent_checkpoint_expiration_days
    }
  }

  rule {
    id     = "abort-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

# ── Registries ───────────────────────────────────────────────────────────────

module "api_ecr" {
  untagged_expiry_days = var.ecr_untagged_expiry_days
  source               = "./ecr-repo"
  name                 = local.ecr_repositories.api
}

module "web_ecr" {
  untagged_expiry_days = var.ecr_untagged_expiry_days
  source               = "./ecr-repo"
  name                 = local.ecr_repositories.web
}

module "agent_ecr" {
  untagged_expiry_days = var.ecr_untagged_expiry_days
  source               = "./ecr-repo"
  name                 = local.ecr_repositories.agent
}

# ── Workload identity ────────────────────────────────────────────────────────

data "aws_iam_policy_document" "pods_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

# Least privilege: PutObject to sign uploads, GetObject to sign downloads and to
# HEAD-confirm. Listed artifacts and prototypes are soft deleted. The hard
# deletes are session attachments: images, and files a session message carries,
# which live under artifact keys, and the staged `uploads/<id>/trace.zip` of a
# UI trace once it is copied to its artifact key. DeleteObject covers those
# three prefixes, and prototype keys stay out of it.
data "aws_iam_policy_document" "api_uploads" {
  statement {
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${aws_s3_bucket.uploads.arn}/*"]
  }

  statement {
    actions = ["s3:DeleteObject"]
    resources = [
      "${aws_s3_bucket.uploads.arn}/projects/*/images/*",
      "${aws_s3_bucket.uploads.arn}/projects/*/artifacts/*",
      "${aws_s3_bucket.uploads.arn}/uploads/*",
    ]
  }
}

# The API reads and deletes checkpoints and the disks of Live Previews; writing
# them is the pod's job, so there is no PutObject here.
data "aws_iam_policy_document" "api_checkpoints" {
  statement {
    actions = ["s3:GetObject", "s3:DeleteObject"]
    resources = [
      "${aws_s3_bucket.checkpoints.arn}/${var.agent_checkpoint_prefix}/*",
      "${aws_s3_bucket.checkpoints.arn}/previews/*",
    ]
  }

  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.checkpoints.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${var.agent_checkpoint_prefix}/*", "previews/*"]
    }
  }
}

resource "aws_iam_role" "api" {
  name               = "${var.name}-api"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "api_uploads" {
  name   = "uploads-read-write"
  role   = aws_iam_role.api.id
  policy = data.aws_iam_policy_document.api_uploads.json
}

resource "aws_iam_role_policy" "api_checkpoints" {
  name   = "checkpoints-cleanup"
  role   = aws_iam_role.api.id
  policy = data.aws_iam_policy_document.api_checkpoints.json
}

# The settings API lists the models each Bedrock endpoint exposes and sends a
# small inference request when an operator tests one. Native Bedrock and Mantle
# expose separate model-list APIs, so the API needs both read paths in addition
# to the shared inference policy below. List and availability actions do not
# support resource-level permissions.
data "aws_iam_policy_document" "api_bedrock" {
  source_policy_documents = [data.aws_iam_policy_document.bedrock_inference.json]

  statement {
    actions = [
      "bedrock:GetFoundationModel",
      "bedrock:GetFoundationModelAvailability",
      "bedrock:GetInferenceProfile",
      "bedrock:ListFoundationModels",
      "bedrock:ListInferenceProfiles",
    ]
    resources = ["*"]
  }

  statement {
    actions = [
      "bedrock-mantle:CreateInference",
      "bedrock-mantle:GetModel",
      "bedrock-mantle:GetProject",
      "bedrock-mantle:ListModels",
      "bedrock-mantle:ListProjects",
    ]
    resources = ["arn:aws:bedrock-mantle:*:${data.aws_caller_identity.current.account_id}:project/*"]
  }

  # The token generator signs a short-lived bearer token from the pod's AWS
  # credentials. AWS authorizes that bearer request separately from inference.
  statement {
    actions   = ["bedrock-mantle:CallWithBearerToken"]
    resources = ["*"]
  }
}

# Write only. The API holds the license already, so it has no reason to read
# the secret back, and External Secrets is the only reader.
data "aws_iam_policy_document" "api_registry_license" {
  count = local.license_from_api ? 1 : 0

  statement {
    actions   = ["secretsmanager:PutSecretValue"]
    resources = [aws_secretsmanager_secret.registry_license[0].arn]
  }
}

resource "aws_iam_role_policy" "api_registry_license" {
  count = local.license_from_api ? 1 : 0

  name   = "registry-license-write"
  role   = aws_iam_role.api.id
  policy = data.aws_iam_policy_document.api_registry_license[0].json
}

resource "aws_iam_role_policy" "api_bedrock" {
  name   = "bedrock-discover-and-invoke"
  role   = aws_iam_role.api.id
  policy = data.aws_iam_policy_document.api_bedrock.json
}

resource "aws_eks_pod_identity_association" "api" {
  cluster_name    = module.cluster.cluster_name
  namespace       = kubernetes_namespace_v1.service.metadata[0].name
  service_account = "roko-api"
  role_arn        = aws_iam_role.api.arn
}

# The `agent` service account gets its own identity, deliberately separate from
# the API's. Invoking a model and writing its own checkpoints is all a run needs,
# so that is all this grants: no uploads bucket, no Secrets Manager, nothing the
# API can touch. The MCP token and the GitHub credential are injected as env at
# launch, never carried by this role.
data "aws_iam_policy_document" "bedrock_inference" {
  statement {
    actions = [
      "bedrock:InvokeModel",
      "bedrock:InvokeModelWithResponseStream",
    ]
    resources = var.agent_bedrock_model_arns
  }

  # Bedrock serves OpenAI's models over a second endpoint that authenticates with
  # a bearer token instead of signing each request. The pod derives a short-term
  # one from this same role, but using it is its own action under a second
  # service prefix: a run with only the `bedrock` action fails with "not
  # authorized to perform: bedrock-mantle:CallWithBearerToken".
  statement {
    actions = [
      "bedrock:CallWithBearerToken",
      "bedrock-mantle:CallWithBearerToken",
    ]
    resources = ["*"]
  }

  # The bearer token only authenticates the request; the inference call itself is
  # authorized as bedrock-mantle:CreateInference against the mantle project.
  # Requests land on the account's `default` project, but the id is
  # service-managed, so the grant covers any project in the account.
  statement {
    actions   = ["bedrock-mantle:CreateInference"]
    resources = ["arn:aws:bedrock-mantle:*:${data.aws_caller_identity.current.account_id}:project/*"]
  }
}

# The supervisor writes each checkpoint, reads the newest one back on a restore,
# and prunes all but the newest two. ListBucket is what lets it discover the
# existing checkpoint numbers, conditioned on the same prefix so the role cannot
# enumerate the bucket at large.
data "aws_iam_policy_document" "agent_checkpoints" {
  statement {
    actions = [
      "s3:PutObject",
      "s3:GetObject",
      "s3:DeleteObject",
    ]
    resources = ["${aws_s3_bucket.checkpoints.arn}/${var.agent_checkpoint_prefix}/*"]
  }

  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.checkpoints.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${var.agent_checkpoint_prefix}/*"]
    }
  }
}

resource "aws_iam_role" "agent" {
  name               = "${var.name}-agent"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "agent_bedrock" {
  name   = "bedrock-invoke"
  role   = aws_iam_role.agent.id
  policy = data.aws_iam_policy_document.bedrock_inference.json
}

resource "aws_iam_role_policy" "agent_checkpoints" {
  name   = "checkpoints-read-write"
  role   = aws_iam_role.agent.id
  policy = data.aws_iam_policy_document.agent_checkpoints.json
}

resource "aws_eks_pod_identity_association" "agent" {
  cluster_name    = module.cluster.cluster_name
  namespace       = kubernetes_namespace_v1.agents.metadata[0].name
  service_account = "agent"
  role_arn        = aws_iam_role.agent.arn
}

# ── Namespaces ───────────────────────────────────────────────────────────────
#
# Namespaces are Terraform's job; what runs inside them is the chart's.
#
# ── Before adding a NetworkPolicy here, read this ────────────────────────────
#
# The API reaches third-party HTTPS from the `service` namespace, and a
# default-deny egress policy breaks each of these in a way that does not look
# like a network problem: a 5-second hang and then a 502 quoting the third party,
# so whoever hits it suspects the credential long before the policy.
#
#   api.github.com    change-request sync, pull-request reads, App token
#                     exchange, and Issues search for linked ticketing.
#   *.atlassian.net   Jira search and resolution. CANNOT be allowlisted
#                     exhaustively: the site is a per-project setting somebody
#                     types in Settings, so the reachable set is whatever
#                     projects have configured.
#   dev.azure.com     Azure DevOps work items. Fixed: support is cloud-only.
resource "kubernetes_namespace_v1" "service" {
  metadata {
    name = "service"
  }
}

# Agent runs execute in their own namespace, isolated from the API. What runs
# inside is created at runtime by the API, not from here.
resource "kubernetes_namespace_v1" "agents" {
  metadata {
    name = "agents"
  }
}

# ── External Secrets Operator ────────────────────────────────────────────────

module "external_secrets" {
  source = "./external-secrets"

  cluster_name  = module.cluster.cluster_name
  chart_version = var.external_secrets_chart_version
  role_name     = "${var.name}-external-secrets"

  # One name prefix rather than one entry per secret: adding a secret above is
  # then a change in this file alone. The trailing "*" also covers Secrets
  # Manager's random ARN suffix (".../db-master-rJ9Bd2").
  secret_arn_patterns = [
    "arn:aws:secretsmanager:${var.region}:${data.aws_caller_identity.current.account_id}:secret:${var.name}/*",
  ]
}

# ── Origin TLS ───────────────────────────────────────────────────────────────
#
# Cloudflare proxies the hostname and presents the certificate a browser checks,
# so the origin's certificate only has to exist. Terraform self-signs one for the
# hostname in this same apply, imports it into ACM, and the ALB keeps exactly the
# ACM integration it has today. Ten-year validity with no early renewal, because
# an imported ACM certificate never auto-renews: AWS will not manage a key it did
# not generate.
#
# The private key is held in state, which is inherent to `tls_private_key`. That
# is not a new exposure — the Postgres master credential is already in state for
# the same reason — but it means the state bucket now protects a certificate too.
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

  validity_period_hours = 87600
  early_renewal_hours   = 0

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "server_auth",
  ]
}

resource "aws_acm_certificate" "origin" {
  count = var.tls_mode == "self_signed" ? 1 : 0

  private_key      = tls_private_key.origin[0].private_key_pem
  certificate_body = tls_self_signed_cert.origin[0].cert_pem

  tags = local.tags

  lifecycle {
    create_before_destroy = true
  }
}

# ── Origin access ────────────────────────────────────────────────────────────
#
# Read at apply time from Cloudflare's public endpoint, so this needs no
# credential and the list is never written down here. The origin then cannot be
# reached around Cloudflare, which is what makes the unvalidated hop acceptable.
# The list is only as fresh as the last apply: the ranges are published as an
# output so drift shows up in a plan rather than as a partial outage.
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

  origin_annotations = var.restrict_origin_to_cloudflare ? {
    "alb.ingress.kubernetes.io/inbound-cidrs"      = join(",", local.origin_ipv4_cidrs)
    "alb.ingress.kubernetes.io/inbound-ipv6-cidrs" = join(",", local.origin_ipv6_cidrs)
  } : {}
}

# ── The platform itself ──────────────────────────────────────────────────────
#
# The values are computed from the resources this same apply created, so nothing
# restates the database endpoint, the secret name or the bucket in a values file
# or a --set flag. `chart_values` is passed as a second values document rather
# than merged in HCL: Helm merges values documents deeply, so overriding one
# nested key leaves its siblings alone, which an HCL `merge()` would not.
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

      highAvailability = var.high_availability
      aws              = { region = var.region }
      publicUrl        = "https://${var.ingress_host}"

      # Sent on each status report so the Deployments Portal can link the
      # cluster. The region comes from `aws` above.
      cloud = {
        accountId   = data.aws_caller_identity.current.account_id
        clusterName = module.cluster.cluster_name
      }
      trustedProxyHops = local.trusted_proxy_hops

      # The address is read from the instance, so an apply changes the
      # database before it rolls the pods. With db_apply_immediately the pods
      # get a larger pool only after the larger instance is up.
      db = merge(
        {
          host      = aws_db_instance.platform.address
          secretArn = aws_secretsmanager_secret.db_master.arn
        },
        { for key, value in {
          poolSize                        = var.api_db_pool_size
          statementTimeoutSeconds         = var.db_statement_timeout_seconds
          idleInTransactionTimeoutSeconds = var.db_idle_in_transaction_timeout_seconds
        } : key => value if value != null },
      )

      artifacts = { bucket = aws_s3_bucket.uploads.bucket }

      secretEncryption = { secretName = var.existing_encryption_secret_name != "" ? var.existing_encryption_secret_name : aws_secretsmanager_secret.secret_encryption[0].name }
      rootToken        = { secretName = aws_secretsmanager_secret.root_token.name }

      license = {
        secretName     = local.license_secret_managed ? aws_secretsmanager_secret.registry_license[0].name : ""
        registry       = local.license_registry_host
        pullSecretName = local.chart_pull_secret_name
        fromApi        = local.license_from_api
        deploymentId   = local.license_from_api ? var.license_from_api.deployment_id : ""
      }

      agents = merge(
        {
          image            = "${var.image_registry}/${var.image_names.agent}:${local.image_tag}"
          checkpointBucket = aws_s3_bucket.checkpoints.bucket
          imagePullSecrets = local.image_pull_secrets
        },
        local.session_vm_chart_values,
        var.agent_warm_pool_size == null ? {} : { maxConcurrency = var.agent_warm_pool_size },
      )
    }

    web = {
      image = {
        repository = "${var.image_registry}/${var.image_names.web}"
        tag        = local.image_tag
      }

      imagePullSecrets = local.image_pull_secrets

      highAvailability = var.high_availability
      aws              = { region = var.region }
    }

    ingress = {
      host = var.ingress_host

      # EKS Auto Mode's built-in load balancer controller ships no default
      # IngressClass, so this chart creates one.
      ingressClassName       = "alb"
      ingressClassController = "eks.amazonaws.com/alb"
      createIngressClass     = true

      certificateArn = var.tls_mode == "self_signed" ? aws_acm_certificate.origin[0].arn : var.tls_certificate_arn

      # TLS 1.2 and 1.3 only, an AEAD-only cipher set, and post-quantum hybrid
      # key exchange.
      sslPolicy = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"

      ingressAnnotations = local.origin_annotations

      previews = {
        domain         = var.preview_domain
        certificateArn = var.preview_domain == "" ? "" : aws_acm_certificate_validation.previews[0].certificate_arn
      }
    }
  }
}

# The API and the web app export to the telemetry gateway only when there is
# one. With telemetry disabled the `otel` key is absent rather than null, so
# each chart's own default stays in place. The security gateway's keys are
# absent in the same way while it is off (security-gateway.tf).
locals {
  # Absent while null, so the chart's own replicas and CPU request stay. Helm
  # merges `resources` into the chart's, which keeps its memory values.
  api_sizing_values = merge(
    var.api_replicas == null ? {} : { replicas = var.api_replicas },
    var.api_cpu_request == null ? {} : { resources = { requests = { cpu = var.api_cpu_request } } },
  )

  platform_values = merge(local.base_platform_values, {
    api = merge(local.base_platform_values.api, local.api_sizing_values, local.telemetry_chart_values, local.security_gateway_api_values)
    web = merge(local.base_platform_values.web, local.telemetry_chart_values)
  }, local.security_gateway_chart_values)
}

resource "helm_release" "platform" {
  name       = "roko-platform"
  repository = var.chart_path == "" ? var.chart_repository : null
  chart      = var.chart_path == "" ? "roko-platform" : var.chart_path
  version    = var.chart_path == "" ? (var.chart_version != "" ? var.chart_version : local.platform_version) : null
  namespace  = kubernetes_namespace_v1.service.metadata[0].name

  values = [
    yamlencode(local.platform_values),
    yamlencode(var.chart_values),
  ]

  # Helm's default is 300 seconds, and a first install spends most of that before
  # a pod starts: Karpenter provisions a node, then three images are pulled, then
  # the API boots and migrates. Timing out there fails an apply in which
  # everything else succeeded.
  timeout = 900

  # Wait for every workload to be ready, and undo the release if any of them is
  # not. Without atomic, a chart that half-installs leaves a broken release
  # behind and reports success, and the next apply plans against it.
  wait            = true
  wait_for_jobs   = true
  atomic          = true
  cleanup_on_fail = true

  # The chart templates a SecretStore and two ExternalSecrets, so the operator's
  # CRDs have to be registered before Helm applies them. That edge is not
  # expressible through a value, so it is written here. The same for KEDA's
  # ScaledObject, and for the nodes the session pods select.
  depends_on = [
    module.external_secrets,
    helm_release.keda,
    module.session_vm,
    kubernetes_namespace_v1.previews,
  ]
}

# ── Budget ───────────────────────────────────────────────────────────────────

module "budget" {
  source = "./budget"
  count  = var.monthly_budget_usd == null ? 0 : 1

  name                  = "${var.name}-monthly"
  limit_usd             = tostring(var.monthly_budget_usd)
  notify_emails         = var.budget_notify_emails
  actual_thresholds     = [25, 50, 75, 100]
  forecasted_thresholds = [100]
}
