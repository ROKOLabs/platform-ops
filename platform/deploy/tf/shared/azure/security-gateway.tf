# ── Security gateway ─────────────────────────────────────────────────────────
#
# The shared gateway (Chorus CR-1002), for the images roko-api downloads for a
# project. A session VM has its own (CR-1457).
#
# Two Key Vault secrets, both read by roko-api and the gateway through the
# chart's ExternalSecrets, so their JSON keys are part of the contract:
#
#   egress-check        The bearer the gateway sends to roko-api's
#                       GET /internal/egress/rules.
#   egress-signing-key  The Ed25519 pair roko-api signs session tokens with.
#                       The gateway's ExternalSecret maps only the public key.
#
# Tainting tls_private_key.egress_signing gives a new key and key ID. Tokens
# signed with the old key stop working at once, so restart running sessions.

locals {
  # The Chorus registry gateway serves the api, web and agent images only, and
  # the security gateway pod carries no pull Secret. So with `image_registry`
  # on the registry gateway this image still comes from Docker Hub. A
  # deployment with its own registry pulls it from there with the others.
  security_gateway_registry = local.registry_host == "registry.buildwithchorus.com" ? "docker.io/rokoplatform" : var.image_registry

  # Hosts a session in a Blocklist or Allowed hosts only project always
  # reaches: the Foundry model API, the checkpoint storage account and Entra
  # ID, which the workload identity exchanges its token with.
  security_gateway_platform_hosts = distinct(concat([
    "${module.foundry.account_name}.services.ai.azure.com",
    "${module.storage.account_name}.blob.core.windows.net",
    "login.microsoftonline.com",
  ], var.security_gateway.platform_hosts))

  security_gateway_signing_kid = "${local.resource_prefix}-${substr(sha256(tls_private_key.egress_signing.public_key_pem), 0, 12)}"
  # The public key is the raw 32 bytes: the SPKI DER header is 12 bytes, 16
  # base64 characters, so it is cut off as text. The private key stays in
  # PKCS #8 DER form, which roko-api accepts.
  security_gateway_private_b64 = replace(tls_private_key.egress_signing.private_key_pem_pkcs8, "/-----[A-Z ]+-----|\\s/", "")
  security_gateway_public_b64  = substr(replace(tls_private_key.egress_signing.public_key_pem, "/-----[A-Z ]+-----|\\s/", ""), 16, -1)

  # Merged into the API's chart values in main.tf.
  security_gateway_api_values = {
    egress = {
      checkSecretName      = azurerm_key_vault_secret.egress_check.name
      signingKeySecretName = azurerm_key_vault_secret.egress_signing_key.name
      gatewayUrl           = "http://roko-security-gateway.${module.cluster_config.service_namespace}.svc.cluster.local:3128"
      platformHosts        = local.security_gateway_platform_hosts
      sessionProxy         = "all"
      sessionPolicy = {
        enabled = true
        otel = {
          enabled   = local.telemetry_enabled
          namespace = coalesce(one(module.telemetry[*].namespace), "telemetry")
        }
      }
    }
  }

  # Merged into the umbrella chart's values in main.tf.
  security_gateway_chart_values = {
    securityGateway = merge(
      {
        enabled = true
        image = {
          repository = "${local.security_gateway_registry}/${var.image_names.security_gateway}"
          tag        = local.image_tag
        }
        secrets     = { storeName = "azure-key-vault" }
        checkSecret = { secretName = azurerm_key_vault_secret.egress_check.name }
        signingKey  = { secretName = azurerm_key_vault_secret.egress_signing_key.name }
      },
      local.telemetry_chart_values,
    )
  }
}

resource "random_password" "egress_check" {
  length  = 48
  special = false
}

resource "azurerm_key_vault_secret" "egress_check" {
  name         = "egress-check"
  key_vault_id = module.keyvault.vault_id
  value        = jsonencode({ EGRESS_CHECK_SECRET = random_password.egress_check.result })

  # The grant must exist and have propagated, as for the other secrets.
  depends_on = [module.keyvault]
}

resource "tls_private_key" "egress_signing" {
  algorithm = "ED25519"
}

resource "azurerm_key_vault_secret" "egress_signing_key" {
  name         = "egress-signing-key"
  key_vault_id = module.keyvault.vault_id
  value = jsonencode({
    EGRESS_SIGNING_KEY        = "${local.security_gateway_signing_kid}:${replace(replace(replace(local.security_gateway_private_b64, "+", "-"), "/[/]/", "_"), "=", "")}"
    EGRESS_SIGNING_PUBLIC_KEY = "${local.security_gateway_signing_kid}:${replace(replace(replace(local.security_gateway_public_b64, "+", "-"), "/[/]/", "_"), "=", "")}"
  })

  depends_on = [module.keyvault]
}
