# ── Security gateway ─────────────────────────────────────────────────────────
#
# The gateway agent sessions reach the internet through (Chorus CR-1002). Off by
# default: with `security_gateway.enabled` false the chart values carry no
# gateway or `egress` key, so the charts render no gateway, no session rule and
# no proxy on sessions.
#
# Two secrets, both read by roko-api and the gateway through the chart's
# ExternalSecrets, so their JSON keys are part of the contract:
#
#   egress-check        The bearer the gateway sends to roko-api's
#                       GET /internal/egress/rules.
#   egress-signing-key  The Ed25519 pair roko-api signs session tokens with.
#                       The gateway's ExternalSecret maps only the public key.
#
# Tainting tls_private_key.egress_signing gives a new key and key ID. Tokens
# signed with the old key stop working at once, so restart running sessions.

locals {
  security_gateway_enabled = var.security_gateway.enabled

  # The Chorus registry gateway serves the api, web and agent images only, and
  # the security gateway pod carries no pull Secret. So with `image_registry`
  # on the registry gateway this image still comes from Docker Hub. A
  # deployment with its own registry pulls it from there with the others.
  security_gateway_registry = local.registry_host == "registry.buildwithchorus.com" ? "docker.io/rokoplatform" : var.image_registry

  # Hosts a session in a Blocklist or Allowed hosts only project always
  # reaches: the model API, STS and the checkpoint bucket.
  security_gateway_platform_hosts = local.security_gateway_enabled ? distinct(concat([
    "bedrock-runtime.${var.region}.amazonaws.com",
    "bedrock.${var.region}.amazonaws.com",
    "sts.amazonaws.com",
    "sts.${var.region}.amazonaws.com",
    "${aws_s3_bucket.checkpoints.bucket}.s3.amazonaws.com",
    "${aws_s3_bucket.checkpoints.bucket}.s3.${var.region}.amazonaws.com",
  ], var.security_gateway.platform_hosts)) : []

  security_gateway_signing_kid = local.security_gateway_enabled ? "${var.name}-${substr(sha256(tls_private_key.egress_signing[0].public_key_pem), 0, 12)}" : ""
  # The public key is the raw 32 bytes: the SPKI DER header is 12 bytes, 16
  # base64 characters, so it is cut off as text. The private key stays in
  # PKCS #8 DER form, which roko-api accepts.
  security_gateway_private_b64 = local.security_gateway_enabled ? replace(tls_private_key.egress_signing[0].private_key_pem_pkcs8, "/-----[A-Z ]+-----|\\s/", "") : ""
  security_gateway_public_b64  = local.security_gateway_enabled ? substr(replace(tls_private_key.egress_signing[0].public_key_pem, "/-----[A-Z ]+-----|\\s/", ""), 16, -1) : ""

  # Merged into the API's chart values in main.tf.
  security_gateway_api_values = local.security_gateway_enabled ? {
    egress = {
      checkSecretName      = aws_secretsmanager_secret.egress_check[0].name
      signingKeySecretName = aws_secretsmanager_secret.egress_signing_key[0].name
      gatewayUrl           = "http://roko-security-gateway.${kubernetes_namespace_v1.service.metadata[0].name}.svc.cluster.local:3128"
      platformHosts        = local.security_gateway_platform_hosts
      sessionProxy         = var.security_gateway.session_proxy
      # The session rule goes on with the session proxy, never before it.
      sessionPolicy = {
        enabled = var.security_gateway.session_proxy != "off"
        otel = {
          enabled   = local.telemetry_enabled
          namespace = local.telemetry_namespace
        }
      }
    }
  } : {}

  # Merged into the umbrella chart's values in main.tf.
  security_gateway_chart_values = local.security_gateway_enabled ? {
    securityGateway = merge(
      {
        enabled = true
        image = {
          repository = "${local.security_gateway_registry}/${var.image_names.security_gateway}"
          tag        = local.image_tag
        }
        checkSecret = { secretName = aws_secretsmanager_secret.egress_check[0].name }
        signingKey  = { secretName = aws_secretsmanager_secret.egress_signing_key[0].name }
      },
      local.telemetry_chart_values,
    )
  } : {}
}

resource "random_password" "egress_check" {
  count   = local.security_gateway_enabled ? 1 : 0
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "egress_check" {
  count = local.security_gateway_enabled ? 1 : 0
  name  = "${var.name}/egress-check"
}

resource "aws_secretsmanager_secret_version" "egress_check" {
  count     = local.security_gateway_enabled ? 1 : 0
  secret_id = aws_secretsmanager_secret.egress_check[0].id
  secret_string = jsonencode({
    EGRESS_CHECK_SECRET = random_password.egress_check[0].result
  })
}

resource "tls_private_key" "egress_signing" {
  count     = local.security_gateway_enabled ? 1 : 0
  algorithm = "ED25519"
}

resource "aws_secretsmanager_secret" "egress_signing_key" {
  count = local.security_gateway_enabled ? 1 : 0
  name  = "${var.name}/egress-signing-key"
}

resource "aws_secretsmanager_secret_version" "egress_signing_key" {
  count     = local.security_gateway_enabled ? 1 : 0
  secret_id = aws_secretsmanager_secret.egress_signing_key[0].id
  secret_string = jsonencode({
    EGRESS_SIGNING_KEY        = "${local.security_gateway_signing_kid}:${replace(replace(replace(local.security_gateway_private_b64, "+", "-"), "/[/]/", "_"), "=", "")}"
    EGRESS_SIGNING_PUBLIC_KEY = "${local.security_gateway_signing_kid}:${replace(replace(replace(local.security_gateway_public_b64, "+", "-"), "/[/]/", "_"), "=", "")}"
  })
}
