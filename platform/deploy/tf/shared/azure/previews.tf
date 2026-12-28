# ── Live Previews ────────────────────────────────────────────────────────────
#
# Their VMs run on the session nodes, in a namespace of their own
# (./cluster-config), as the identity the session Jobs use
# (./workload-identity). `preview_domain` adds what a browser needs to open one:
# a certificate, the ingress rule and the target of the DNS record. An operator
# then enters the domain in the app, which checks it and turns previews on.

locals {
  preview_api_values = {
    dnsTarget = var.preview_domain == "" ? "" : data.kubernetes_service_v1.ingress_nginx.status[0].load_balancer[0].ingress[0].ip
  }

  # The chart reads the rest only with a domain.
  preview_ingress_values = {
    domain        = var.preview_domain
    tlsSecretName = var.preview_domain == "" ? "" : kubernetes_secret_v1.previews_tls[0].metadata[0].name

    ingressAnnotations = {
      # A page keeps a WebSocket or an event stream open, and a first request
      # can wait for an app to compile. nginx cuts both off after 60 s.
      "nginx.ingress.kubernetes.io/proxy-read-timeout" = "3600"
      "nginx.ingress.kubernetes.io/proxy-send-timeout" = "3600"
      # The app under preview decides how large an upload it takes.
      "nginx.ingress.kubernetes.io/proxy-body-size" = "0"
    }
  }
}

# As for the main hostname: behind Cloudflare, which presents the certificate a
# browser checks, the origin's only has to exist.
resource "tls_private_key" "previews" {
  count = var.preview_domain != "" && var.tls_mode == "self_signed" ? 1 : 0

  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "previews" {
  count = var.preview_domain != "" && var.tls_mode == "self_signed" ? 1 : 0

  private_key_pem = tls_private_key.previews[0].private_key_pem

  subject {
    common_name  = "*.${var.preview_domain}"
    organization = var.name
  }

  dns_names = ["*.${var.preview_domain}"]

  validity_period_hours = 87600
  early_renewal_hours   = 0

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "server_auth",
  ]
}

resource "kubernetes_secret_v1" "previews_tls" {
  count = var.preview_domain == "" ? 0 : 1

  # Named by the domain, so another domain gets a new Secret. Its value is
  # ignored below, and the old certificate would stay.
  metadata {
    name      = "${var.preview_domain}-tls"
    namespace = module.cluster_config.service_namespace
  }

  type = "kubernetes.io/tls"

  data = var.tls_mode == "self_signed" ? {
    "tls.crt" = tls_self_signed_cert.previews[0].cert_pem
    "tls.key" = tls_private_key.previews[0].private_key_pem
    } : {
    "tls.crt" = ""
    "tls.key" = ""
  }

  # With `provided`, the value is the deployment's own.
  lifecycle {
    ignore_changes = [data]
  }
}
