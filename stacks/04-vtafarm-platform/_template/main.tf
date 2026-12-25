locals {
  # The directory name is the source of truth, exactly as in stack 03 - and it
  # must match the RKE2 cluster's directory there, because that is where this
  # root reads the kubeconfig from.
  cluster_name = basename(abspath(path.root)) == "_template" ? "template" : basename(abspath(path.root))

  kubeconfig_path = coalesce(
    var.kubeconfig_path,
    "../../../03-rke2-clusters/clusters/${local.cluster_name}/kubeconfig.yaml",
  )

  vault_ca_bundle_path = "${path.root}/vault-ca.crt"
  vault_ca_bundle      = fileexists(local.vault_ca_bundle_path) ? file(local.vault_ca_bundle_path) : null
}

module "platform" {
  source = "../../../modules/vtafarm-platform"

  config = {
    cluster_name    = local.cluster_name
    kubeconfig_path = abspath(pathexpand(local.kubeconfig_path))

    cert_manager_version  = var.cert_manager_version
    trust_manager_version = var.trust_manager_version

    longhorn_version              = var.longhorn_version
    longhorn_replica_count        = var.longhorn_replica_count
    longhorn_node_drain_policy    = var.longhorn_node_drain_policy
    longhorn_replica_auto_balance = var.longhorn_replica_auto_balance
    longhorn_default_class        = var.longhorn_default_class

    longhorn_backup_enabled       = var.longhorn_backup_enabled
    longhorn_backup_s3_endpoint   = var.longhorn_backup_s3_endpoint
    longhorn_backup_s3_region     = var.longhorn_backup_s3_region
    longhorn_backup_s3_bucket     = var.longhorn_backup_s3_bucket
    longhorn_backup_s3_prefix     = coalesce(var.longhorn_backup_s3_prefix, "longhorn/${local.cluster_name}")
    longhorn_backup_s3_access_key = var.longhorn_backup_s3_access_key
    longhorn_backup_s3_secret_key = var.longhorn_backup_s3_secret_key
    longhorn_backup_schedule      = var.longhorn_backup_schedule
    longhorn_backup_retention     = var.longhorn_backup_retention

    vault_chart_version          = var.vault_chart_version
    vault_namespace              = var.vault_namespace
    vault_replicas               = var.vault_replicas
    vault_data_size              = var.vault_data_size
    vault_longhorn_replica_count = var.vault_longhorn_replica_count
    vault_ca_bundle              = local.vault_ca_bundle

    transit_namespace              = var.transit_namespace
    transit_replicas               = var.transit_replicas
    transit_data_size              = var.transit_data_size
    transit_longhorn_replica_count = var.transit_longhorn_replica_count

    storage_class = var.storage_class
  }
}
