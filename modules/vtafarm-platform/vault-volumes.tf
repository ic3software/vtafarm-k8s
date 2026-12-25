# CSI provisions these volumes outside OpenTofu. Only patch their replica
# targets after Helm creates the PVCs. Never take ownership of the volumes.
locals {
  vault_volume_targets = {
    for server, target in {
      vault = {
        namespace = var.config.vault_namespace
        peers     = var.config.vault_replicas
        copies    = var.config.vault_longhorn_replica_count
      }
      vault-transit = {
        namespace = var.config.transit_namespace
        peers     = var.config.transit_replicas
        copies    = var.config.transit_longhorn_replica_count
      }
    } : server => target if target.copies != null
  }
}

resource "terraform_data" "vault_volume_replicas" {
  count = length(local.vault_volume_targets) > 0 ? 1 : 0

  triggers_replace = {
    targets       = local.vault_volume_targets
    storage_class = var.config.storage_class
  }

  lifecycle {
    precondition {
      condition     = try(trimspace(var.config.kubeconfig_path) != "", false)
      error_message = "Provide the downstream kubeconfig path to adjust Vault volume replicas."
    }
  }

  provisioner "local-exec" {
    command = "bash \"$REPLICA_SCRIPT\""
    environment = {
      REPLICA_SCRIPT = abspath("${path.module}/../../scripts/vault-volume-replicas.sh")
      KUBECONFIG     = var.config.kubeconfig_path
      TARGETS        = jsonencode(local.vault_volume_targets)
      STORAGE_CLASS  = var.config.storage_class
    }
  }

  depends_on = [helm_release.vault, helm_release.vault_transit]
}
