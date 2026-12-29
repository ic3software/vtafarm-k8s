# Replicated block storage for Vault's Raft and audit volumes. The RKE2 nodes
# are already prepared for it: cloud-init installs open-iscsi and nfs-common and
# enables iscsid, which is all Longhorn asks of the host.
locals {
  longhorn_backup_credential_secret = "longhorn-backup-s3"
  longhorn_backup_recurring_job     = "longhorn-daily-backup"
  longhorn_backup_target = format(
    "s3://%s@%s/%s/",
    var.config.longhorn_backup_s3_bucket,
    var.config.longhorn_backup_s3_region,
    trim(var.config.longhorn_backup_s3_prefix, "/"),
  )
}

resource "helm_release" "longhorn" {
  name             = "longhorn"
  repository       = "https://charts.longhorn.io"
  chart            = "longhorn"
  version          = var.config.longhorn_version
  namespace        = "longhorn-system"
  create_namespace = true

  values = [yamlencode({
    # RecurringJob does not expose CronJob's timeZone field. RKE2 control-plane
    # nodes run UTC; pin Longhorn to the same zone so its schedule and logs agree.
    global = {
      timezone = "UTC"
    }
    defaultBackupStore = var.config.longhorn_backup_enabled ? {
      backupTarget                 = local.longhorn_backup_target
      backupTargetCredentialSecret = local.longhorn_backup_credential_secret
    } : {}
    # The farm's QEMU disks expose no SMART data.
    defaultSettings = {
      allowRecurringJobWhileVolumeDetached = var.config.longhorn_backup_enabled
      nodeDiskHealthMonitoring             = false
      nodeDrainPolicy                      = var.config.longhorn_node_drain_policy
      replicaAutoBalance                   = var.config.longhorn_replica_auto_balance
    }
  })]

  set = [
    {
      name  = "persistence.defaultClass"
      value = tostring(var.config.longhorn_default_class)
    },
    {
      name  = "persistence.defaultClassReplicaCount"
      value = tostring(var.config.longhorn_replica_count)
    },
    {
      name  = "defaultSettings.defaultReplicaCount"
      value = tostring(var.config.longhorn_replica_count)
    },
    # Longhorn's own UI carries no authentication. Leave it unpublished and reach
    # it with a port-forward, the same way the Vault UI is handled.
    {
      name  = "ingress.enabled"
      value = "false"
    },
    # The chart's pre-delete hook job aborts with BackoffLimitExceeded unless this
    # is true, which leaves `tofu destroy` unable to finish and the release stuck
    # in `uninstalling`. It is the guard against deleting Longhorn while it still
    # holds volumes - turning it on means a destroy takes the Vault Raft data with
    # it, without a second prompt.
    {
      name  = "defaultSettings.deletingConfirmationFlag"
      value = "true"
    },
  ]

  wait    = true
  timeout = 900
}

# The chart creates the namespace, so the credential follows the release on a
# fresh install. Longhorn continuously reconciles the target and starts using
# the secret as soon as it appears.
resource "kubernetes_secret_v1" "longhorn_backup_s3" {
  count = var.config.longhorn_backup_enabled ? 1 : 0

  metadata {
    name      = local.longhorn_backup_credential_secret
    namespace = helm_release.longhorn.namespace
  }

  # These names are fixed by Longhorn's S3-compatible backupstore client.
  data = {
    AWS_ACCESS_KEY_ID     = var.config.longhorn_backup_s3_access_key
    AWS_SECRET_ACCESS_KEY = var.config.longhorn_backup_s3_secret_key
    AWS_ENDPOINTS         = var.config.longhorn_backup_s3_endpoint
  }

  type = "Opaque"
}

# Longhorn ships its CRDs as ordinary templates, so a RecurringJob in the same
# Helm release fails API discovery on a fresh cluster. A dependent release is
# evaluated only after Longhorn and its CRDs are installed.
resource "helm_release" "longhorn_backup" {
  count = var.config.longhorn_backup_enabled ? 1 : 0

  name      = "longhorn-backup"
  chart     = "${path.module}/charts/longhorn-backup"
  namespace = helm_release.longhorn.namespace

  values = [yamlencode({
    name      = local.longhorn_backup_recurring_job
    schedule  = var.config.longhorn_backup_schedule
    retention = var.config.longhorn_backup_retention
  })]

  wait    = true
  timeout = 300

  depends_on = [
    helm_release.longhorn,
    kubernetes_secret_v1.longhorn_backup_s3,
  ]
}

# The RKE2 module installs hcloud-csi, which ships its own StorageClass. Two
# classes both claiming to be default is undefined behaviour in Kubernetes -
# the API server picks one and PVCs silently land on the wrong storage. Demote
# hcloud-volumes explicitly rather than depending on the chart's current default.
resource "kubernetes_annotations" "hcloud_volumes_not_default" {
  count = var.config.longhorn_default_class ? 1 : 0

  api_version = "storage.k8s.io/v1"
  kind        = "StorageClass"
  force       = true

  metadata {
    name = "hcloud-volumes"
  }

  annotations = {
    "storageclass.kubernetes.io/is-default-class" = "false"
  }

  depends_on = [helm_release.longhorn]
}

# Longhorn's own class deletes the volume with the PVC, which is right for a
# tenant's session and wrong for a database. reclaimPolicy is immutable, so this
# is a second class rather than a change to that one.
resource "kubernetes_storage_class_v1" "longhorn_retain" {
  metadata {
    name = "longhorn-retain"
  }

  storage_provisioner    = "driver.longhorn.io"
  reclaim_policy         = "Retain"
  allow_volume_expansion = true
  volume_binding_mode    = "Immediate"

  parameters = {
    numberOfReplicas    = tostring(var.config.longhorn_replica_count)
    staleReplicaTimeout = "30"
    fsType              = "ext4"
  }

  depends_on = [helm_release.longhorn]
}

# StatefulSet volumeClaimTemplates are immutable. Retained PVCs can also
# outlive their StatefulSet.
locals {
  vault_live_storage = {
    vault = {
      name    = "vault"
      servers = data.kubernetes_resources.vault_servers.objects
      claims  = data.kubernetes_resources.vault_claims.objects
    }
    transit = {
      name    = "vault-transit"
      servers = data.kubernetes_resources.transit_servers.objects
      claims  = data.kubernetes_resources.transit_claims.objects
    }
  }
  vault_storage_compatible = {
    for role, live in local.vault_live_storage : role => (
      alltrue([for server in live.servers : alltrue([
        for template in try(server.spec.volumeClaimTemplates, []) :
        try(template.spec.storageClassName, "") == var.config.storage_class
        if template.metadata.name == "data"
      ]) if server.metadata.name == live.name]) &&
      alltrue([
        for claim in live.claims :
        var.config.storage_class == "" || try(claim.spec.storageClassName, "") == var.config.storage_class
        if can(regex("^data-${live.name}-[0-9]+$", claim.metadata.name))
      ])
    )
  }
}
