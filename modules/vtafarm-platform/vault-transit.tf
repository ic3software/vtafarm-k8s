resource "kubernetes_namespace" "transit" {
  metadata {
    name = var.config.transit_namespace
  }

  # Rancher's namespace controller keeps rewriting its own annotations; leave them to it.
  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }
}

resource "helm_release" "vault_transit_pki" {
  name      = "vault-transit-pki"
  chart     = "${path.module}/charts/vault-pki"
  namespace = kubernetes_namespace.transit.metadata[0].name

  values = [yamlencode({
    name         = "vault-transit"
    caCommonName = "vtafarm-vault-transit-ca"
    commonName   = "vault-transit.${var.config.transit_namespace}.svc.cluster.local"
    dnsNames = [
      "localhost",
      "vault-transit",
      "vault-transit.${var.config.transit_namespace}",
      "vault-transit.${var.config.transit_namespace}.svc",
      "vault-transit.${var.config.transit_namespace}.svc.cluster.local",
      "*.vault-transit-internal",
      "*.vault-transit-internal.${var.config.transit_namespace}.svc.cluster.local",
    ]
    networkPolicy = {
      enabled            = true
      allowFromNamespace = var.config.vault_namespace
      port               = 8200
      allowRaftPeers     = true
    }
  })]

  wait    = true
  timeout = 300

  depends_on = [helm_release.cert_manager]
}

data "kubernetes_resources" "transit_servers" {
  api_version    = "apps/v1"
  kind           = "StatefulSet"
  namespace      = var.config.transit_namespace
  label_selector = "app.kubernetes.io/instance=vault-transit"
}

data "kubernetes_resources" "transit_claims" {
  api_version = "v1"
  kind        = "PersistentVolumeClaim"
  namespace   = var.config.transit_namespace
}

locals {
  transit_server = one(data.kubernetes_resources.transit_servers.objects)
}

# wait = false is deliberate here and on the farm release below. A freshly
# installed Vault comes up sealed, and a sealed Vault reports NOT ready by
# design - it is waiting for `vault operator init`, which is the next step and
# cannot happen until this apply returns. With wait = true the apply would hang
# until the timeout and then roll back a Vault that was doing exactly the right
# thing.
resource "helm_release" "vault_transit" {
  name       = "vault-transit"
  repository = "https://helm.releases.hashicorp.com"
  chart      = "vault"
  version    = var.config.vault_chart_version
  namespace  = kubernetes_namespace.transit.metadata[0].name

  values = [templatefile("${path.module}/templates/vault-transit-values.yaml.tftpl", {
    data_size           = var.config.transit_data_size
    replicas            = var.config.transit_replicas
    storage_class       = var.config.storage_class
    priority_class_name = kubernetes_priority_class_v1.vault_transit.metadata[0].name
  })]

  wait = false

  lifecycle {
    precondition {
      condition     = local.vault_storage_compatible.transit
      error_message = "Keep the existing StorageClass for Transit data volumes."
    }
    precondition {
      condition = local.transit_server != null || !anytrue([
        for claim in data.kubernetes_resources.transit_claims.objects :
        can(regex("^data-vault-transit-[0-9]+$", claim.metadata.name))
      ])
      error_message = "Found retained Transit data without its StatefulSet. Verify claim ownership before applying."
    }
    precondition {
      condition = local.transit_server == null || try(
        local.transit_server.metadata.name == "vault-transit" &&
        local.transit_server.spec.template.metadata.labels["vtafarm.io/transit-storage"] == "raft", false
      )
      error_message = "Expected the vault-transit Raft StatefulSet. Verify the existing workload before applying."
    }
    precondition {
      condition     = try(local.transit_server.spec.replicas, 0) <= var.config.transit_replicas
      error_message = "Remove retiring Raft peers safely and scale the StatefulSet down before lowering transit_replicas."
    }
  }

  depends_on = [
    helm_release.vault_transit_pki,
    helm_release.longhorn,
  ]
}
