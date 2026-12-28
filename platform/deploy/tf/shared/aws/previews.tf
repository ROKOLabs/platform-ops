# ── Live Previews ────────────────────────────────────────────────────────────
#
# Their VMs run on the session nodes, in a namespace of their own, on every
# deployment. `preview_domain` adds what a browser needs to open one: a
# certificate, the ingress rule and the target of the DNS record. An operator
# then enters the domain in the app, which checks it and turns previews on.

resource "kubernetes_namespace_v1" "previews" {
  metadata {
    name = "previews"
  }
}

# The launcher saves a build's disk and reads it back for each running copy.
# No model access: a preview has no agent.
data "aws_iam_policy_document" "preview_disks" {
  statement {
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.checkpoints.arn}/previews/*"]
  }

  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.checkpoints.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["previews/*"]
    }
  }
}

resource "aws_iam_role" "preview" {
  name               = "${var.name}-preview"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy" "preview_disks" {
  name   = "disks-read-write"
  role   = aws_iam_role.preview.id
  policy = data.aws_iam_policy_document.preview_disks.json
}

resource "aws_eks_pod_identity_association" "preview" {
  cluster_name    = module.cluster.cluster_name
  namespace       = kubernetes_namespace_v1.previews.metadata[0].name
  service_account = "preview"
  role_arn        = aws_iam_role.preview.arn
}

resource "aws_acm_certificate" "previews" {
  count = var.preview_domain == "" ? 0 : 1

  domain_name       = "*.${var.preview_domain}"
  validation_method = "DNS"
  tags              = local.tags

  # The load balancer lets go of the old certificate only after the release.
  lifecycle {
    create_before_destroy = true
  }
}

locals {
  preview_validation_record = var.preview_domain == "" ? null : {
    name  = trimsuffix(tolist(aws_acm_certificate.previews[0].domain_validation_options)[0].resource_record_name, ".")
    type  = tolist(aws_acm_certificate.previews[0].domain_validation_options)[0].resource_record_type
    value = trimsuffix(tolist(aws_acm_certificate.previews[0].domain_validation_options)[0].resource_record_value, ".")
  }
}

# Terraform shows an output only once the apply ends, and this apply waits for
# the record, so the log has to name it.
resource "terraform_data" "preview_validation_record" {
  count = var.preview_domain == "" ? 0 : 1

  triggers_replace = [aws_acm_certificate.previews[0].arn]

  provisioner "local-exec" {
    command = "echo \"Create this DNS record now. The apply waits up to 20 minutes for it: $NAME $TYPE $VALUE\""
    environment = {
      NAME  = local.preview_validation_record.name
      TYPE  = local.preview_validation_record.type
      VALUE = local.preview_validation_record.value
    }
  }
}

# A load balancer refuses a certificate that is not issued yet, and its
# controller then stops updating it, so the release takes the ARN from here.
resource "aws_acm_certificate_validation" "previews" {
  count = var.preview_domain == "" ? 0 : 1

  certificate_arn = aws_acm_certificate.previews[0].arn

  # Below the 30 minutes deploy-dev has: a job that is killed leaves the state
  # locked. After a timeout nothing has changed, and the next apply goes on.
  timeouts {
    create = "20m"
  }

  depends_on = [terraform_data.preview_validation_record]
}

# The load balancer has no name before the release that creates it, so the
# release cannot carry it. Helm keeps an entry it did not write.
resource "kubernetes_env" "previews_dns_target" {
  count = var.preview_domain == "" ? 0 : 1

  api_version = "apps/v1"
  kind        = "Deployment"
  container   = "api"

  metadata {
    name      = "roko-api"
    namespace = kubernetes_namespace_v1.service.metadata[0].name
  }

  env {
    name  = "PREVIEWS_DNS_TARGET"
    value = data.aws_lb.platform.dns_name
  }
}
