resource "kubernetes_namespace" "vault" {
  metadata {
    name = var.config.vault_namespace
  }

  # Rancher's namespace controller keeps rewriting its own annotations; leave them to it.
  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }
}

resource "helm_release" "vault_pki" {
  name      = "vault-pki"
  chart     = "${path.module}/charts/vault-pki"
  namespace = kubernetes_namespace.vault.metadata[0].name

  values = [yamlencode({
    name         = "vault"
    caCommonName = "vtafarm-vault-ca"
    commonName   = "vault.${var.config.vault_namespace}.svc.cluster.local"
    trustBundle = {
      enabled             = local.has_vault_ca_bundle
      name                = "vtafarm-vault-ca"
      sourceConfigMapName = "vtafarm-vault-trust-source"
      namespaceSelector = {
        matchLabels = {
          managed-by = "vtafarm"
        }
      }
    }
    # Covers the client service, the active/standby services, the per-pod Raft
    # peers, and localhost for the CLI running inside the pod.
    dnsNames = [
      "localhost",
      "vault",
      "vault.${var.config.vault_namespace}",
      "vault.${var.config.vault_namespace}.svc",
      "vault.${var.config.vault_namespace}.svc.cluster.local",
      "vault-active",
      "vault-active.${var.config.vault_namespace}",
      "vault-active.${var.config.vault_namespace}.svc",
      "vault-active.${var.config.vault_namespace}.svc.cluster.local",
      "*.vault-internal",
      "*.vault-internal.${var.config.vault_namespace}.svc.cluster.local",
    ]
  })]

  wait    = true
  timeout = 300

  depends_on = [
    helm_release.cert_manager,
    helm_release.trust_manager,
    kubernetes_config_map_v1.vault_trust_source,
  ]
}

data "kubernetes_resources" "vault_servers" {
  api_version    = "apps/v1"
  kind           = "StatefulSet"
  namespace      = var.config.vault_namespace
  label_selector = "app.kubernetes.io/instance=vault"
}

data "kubernetes_resources" "vault_claims" {
  api_version = "v1"
  kind        = "PersistentVolumeClaim"
  namespace   = var.config.vault_namespace
}

# Depends on the transit release, not on its bootstrap: the `vault-transit-token`
# secret is minted by a human running scripts/vault-bootstrap.sh, which needs a
# root token that must never reach OpenTofu state. These pods therefore come up
# in CreateContainerConfigError and settle once that secret exists.
resource "helm_release" "vault" {
  name       = "vault"
  repository = "https://helm.releases.hashicorp.com"
  chart      = "vault"
  version    = var.config.vault_chart_version
  namespace  = kubernetes_namespace.vault.metadata[0].name

  values = [templatefile("${path.module}/templates/vault-values.yaml.tftpl", {
    namespace           = var.config.vault_namespace
    transit_namespace   = var.config.transit_namespace
    chart_version       = var.config.vault_chart_version
    replicas            = var.config.vault_replicas
    data_size           = var.config.vault_data_size
    storage_class       = var.config.storage_class
    priority_class_name = kubernetes_priority_class_v1.vault.metadata[0].name
  })]

  wait = false

  lifecycle {
    precondition {
      condition     = local.vault_storage_compatible.vault
      error_message = "The existing farm Vault uses another StorageClass. Keep its current class until its Raft data is migrated to new PVCs."
    }
  }

  depends_on = [
    helm_release.vault_pki,
    helm_release.vault_transit,
    helm_release.longhorn,
  ]
}
