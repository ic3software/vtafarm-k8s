mock_provider "helm" {}
mock_provider "kubernetes" {
  mock_data "kubernetes_resources" {
    defaults = { objects = [] }
  }
}

run "default_topology" {
  command = plan

  variables {
    config = {
      cluster_name    = "rke2-vtafarm-production"
      vault_ca_bundle = "-----BEGIN CERTIFICATE-----\nTEST-ONLY\n-----END CERTIFICATE-----\n"
    }
  }

  # A sealed Vault reports NOT ready by design, and a fresh install is always
  # sealed. wait = true would hang the apply until timeout and then roll back a
  # Vault that was behaving correctly, so this is load-bearing, not a detail.
  assert {
    condition     = helm_release.vault.wait == false && helm_release.vault_transit.wait == false
    error_message = "Vault releases must not wait for readiness: a freshly installed Vault is sealed and never becomes ready."
  }

  # cert-manager, by contrast, must be fully up before anything asks it for a
  # certificate.
  assert {
    condition     = helm_release.cert_manager.wait == true
    error_message = "cert-manager must be ready before the PKI releases create Certificates."
  }

  assert {
    condition = (
      helm_release.trust_manager.wait == true &&
      helm_release.trust_manager.version == "v0.25.0" &&
      yamldecode(helm_release.trust_manager.values[0]).defaultPackage.enabled == false &&
      yamldecode(helm_release.trust_manager.values[0]).app.trust.namespace == "cert-manager"
    )
    error_message = "trust-manager must read public trust sources only from cert-manager without loading an unused public CA package."
  }

  assert {
    condition = (
      kubernetes_config_map_v1.vault_trust_source[0].metadata[0].namespace == "cert-manager" &&
      strcontains(kubernetes_config_map_v1.vault_trust_source[0].data["ca.crt"], "BEGIN CERTIFICATE")
    )
    error_message = "The source trust bundle must be a public-only ConfigMap in the trust-manager namespace."
  }

  assert {
    condition = (
      yamldecode(helm_release.vault_pki.values[0]).trustBundle.enabled == true &&
      yamldecode(helm_release.vault_pki.values[0]).trustBundle.name == "vtafarm-vault-ca" &&
      yamldecode(helm_release.vault_pki.values[0]).trustBundle.namespaceSelector.matchLabels.managed-by == "vtafarm"
    )
    error_message = "The farm Vault CA bundle must target only namespaces managed by vtafarm."
  }

  assert {
    condition = (
      kubernetes_priority_class_v1.vault_transit.value == 2000 &&
      kubernetes_priority_class_v1.vault_transit.global_default == false &&
      kubernetes_priority_class_v1.vault_transit.preemption_policy == "Never" &&
      kubernetes_priority_class_v1.vault.value == 1000 &&
      kubernetes_priority_class_v1.vault.global_default == false &&
      kubernetes_priority_class_v1.vault.preemption_policy == "Never"
    )
    error_message = "Transit and farm Vault must have non-preempting priorities 2000 and 1000, respectively."
  }

  assert {
    condition = (
      yamldecode(helm_release.vault_transit.values[0]).server.priorityClassName == kubernetes_priority_class_v1.vault_transit.metadata[0].name &&
      yamldecode(helm_release.vault.values[0]).server.priorityClassName == kubernetes_priority_class_v1.vault.metadata[0].name
    )
    error_message = "Each Vault release must use its managed PriorityClass."
  }

  assert {
    condition     = length(regexall("retry_join \\{", helm_release.vault.values[0])) == 3
    error_message = "One retry_join stanza per Raft peer, generated from vault_replicas."
  }

  # yamldecode doubles as a syntax check on the rendered template: the
  # conditional storageClass lines and the generated retry_join block are easy
  # to indent wrong, and helm would only complain at install time.
  assert {
    condition = (
      yamldecode(helm_release.vault.values[0]).server.ha.replicas == 3 &&
      yamldecode(helm_release.vault.values[0]).server.dataStorage.storageClass == "longhorn" &&
      yamldecode(helm_release.vault.values[0]).server.auditStorage.enabled == false
    )
    error_message = "The farm Vault must run three peers on longhorn, with the audit trail on stdout rather than a PVC that can fill."
  }

  assert {
    condition     = length(terraform_data.vault_volume_replicas) == 0 && yamldecode(helm_release.vault_transit.values[0]).server.dataStorage.storageClass == "longhorn"
    error_message = "Transit must use the same default StorageClass as the farm."
  }

  # The seal stanza is what makes pod restarts unattended. Losing it would only
  # surface on the next restart, as a cluster that never comes back.
  assert {
    condition = (
      strcontains(helm_release.vault.values[0], "seal \"transit\"") &&
      strcontains(helm_release.vault.values[0], "https://vault-transit.vault-transit.svc:8200")
    )
    error_message = "The farm Vault must auto-unseal against the transit Vault's service address."
  }

  assert {
    condition = (
      !yamldecode(helm_release.vault_transit.values[0]).server.standalone.enabled &&
      yamldecode(helm_release.vault_transit.values[0]).server.ha.replicas == 3 &&
      yamldecode(helm_release.vault_transit.values[0]).server.ha.raft.enabled
    )
    error_message = "Transit must default to three Raft peers."
  }

  # It is the root of the unseal chain, so it has no seal stanza of its own.
  assert {
    condition     = !strcontains(helm_release.vault_transit.values[0], "seal \"transit\"")
    error_message = "The transit Vault must not auto-unseal against anything; it is Shamir-sealed by hand."
  }

  # Two default StorageClasses is undefined behaviour: the API server picks one
  # and PVCs silently land on the wrong storage.
  assert {
    condition     = length(kubernetes_annotations.hcloud_volumes_not_default) == 1
    error_message = "Making longhorn the default must demote the hcloud-volumes class."
  }

  assert {
    condition = (
      yamldecode(helm_release.longhorn.values[0]).defaultSettings.nodeDiskHealthMonitoring == false &&
      yamldecode(helm_release.longhorn.values[0]).defaultSettings.nodeDrainPolicy == "block-for-eviction-if-contains-last-replica" &&
      yamldecode(helm_release.longhorn.values[0]).defaultSettings.replicaAutoBalance == "disabled"
    )
    error_message = "Disable SMART on QEMU disks, preserve safe drain policy and keep replica auto-balance opt-in."
  }

  assert {
    condition = (
      yamldecode(helm_release.vault_transit_pki.values[0]).networkPolicy.enabled == true &&
      yamldecode(helm_release.vault_transit_pki.values[0]).networkPolicy.allowFromNamespace == "vault"
    )
    error_message = "Transit client access must be limited to the farm namespace."
  }
}

run "enables_longhorn_replica_auto_balance" {
  command = plan

  variables {
    config = {
      cluster_name                  = "rke2-vtafarm-staging"
      longhorn_replica_auto_balance = "least-effort"
    }
  }

  assert {
    condition     = yamldecode(helm_release.longhorn.values[0]).defaultSettings.replicaAutoBalance == "least-effort"
    error_message = "Longhorn replica auto-balance must be configurable through Helm values."
  }
}

run "single_node_vault_shrinks_its_raft_peers" {
  command = plan

  variables {
    config = {
      cluster_name   = "rke2-vtafarm-staging"
      vault_replicas = 1
    }
  }

  assert {
    condition     = length(regexall("retry_join \\{", helm_release.vault.values[0])) == 1
    error_message = "retry_join stanzas must follow vault_replicas rather than a hardcoded three."
  }
}

run "longhorn_daily_s3_backup" {
  command = plan

  variables {
    config = {
      cluster_name                  = "rke2-vtafarm-production"
      longhorn_backup_enabled       = true
      longhorn_backup_s3_endpoint   = "https://nbg1.your-objectstorage.com"
      longhorn_backup_s3_region     = "nbg1"
      longhorn_backup_s3_bucket     = "vtafarm-backups"
      longhorn_backup_s3_prefix     = "longhorn/rke2-vtafarm-production"
      longhorn_backup_s3_access_key = "test-access-key"
      longhorn_backup_s3_secret_key = "test-secret-key"
    }
  }

  assert {
    condition = (
      yamldecode(helm_release.longhorn.values[0]).global.timezone == "UTC" &&
      yamldecode(helm_release.longhorn.values[0]).defaultBackupStore.backupTarget == "s3://vtafarm-backups@nbg1/longhorn/rke2-vtafarm-production/" &&
      yamldecode(helm_release.longhorn.values[0]).defaultBackupStore.backupTargetCredentialSecret == "longhorn-backup-s3"
    )
    error_message = "Longhorn must use the configured S3-compatible backup target and credential secret."
  }

  assert {
    condition = (
      length(helm_release.longhorn_backup) == 1 &&
      helm_release.longhorn_backup[0].name == "longhorn-backup" &&
      yamldecode(helm_release.longhorn_backup[0].values[0]).name == "longhorn-daily-backup" &&
      yamldecode(helm_release.longhorn_backup[0].values[0]).schedule == "0 0 * * *" &&
      yamldecode(helm_release.longhorn_backup[0].values[0]).retention == 30
    )
    error_message = "A dependent Helm release must schedule the daily midnight UTC backup after Longhorn installs its CRDs."
  }

  assert {
    condition = (
      yamldecode(helm_release.longhorn.values[0]).defaultSettings.allowRecurringJobWhileVolumeDetached == true &&
      length(kubernetes_secret_v1.longhorn_backup_s3) == 1
    )
    error_message = "Detached Longhorn volumes must be eligible for recurring backups and have an S3 credential Secret."
  }
}

run "keeping_hcloud_default_leaves_its_class_alone" {
  command = plan

  variables {
    config = {
      cluster_name           = "rke2-vtafarm-production"
      longhorn_default_class = false
      storage_class          = ""
    }
  }

  assert {
    condition     = length(kubernetes_annotations.hcloud_volumes_not_default) == 0
    error_message = "Nothing should touch the hcloud-volumes class when it stays the default."
  }

  # An empty storage_class means "cluster default", which the template has to
  # express by omitting the key entirely - an empty string would be a class name.
  assert {
    condition = (
      !strcontains(helm_release.vault.values[0], "storageClass:") &&
      !strcontains(helm_release.vault_transit.values[0], "storageClass:")
    )
    error_message = "Both Vaults must defer to the cluster default when storage_class is empty."
  }
}

run "rejects_even_vault_replicas" {
  command = plan

  variables {
    config = {
      cluster_name   = "rke2-vtafarm-production"
      vault_replicas = 2
    }
  }

  expect_failures = [var.config]
}

run "rejects_sharing_one_namespace" {
  command = plan

  variables {
    config = {
      cluster_name      = "rke2-vtafarm-production"
      vault_namespace   = "vault"
      transit_namespace = "vault"
    }
  }

  expect_failures = [var.config]
}

run "reject_unrecognized_transit_workload" {
  command = plan
  variables {
    config = { cluster_name = "dev", transit_replicas = 1 }
  }
  override_data {
    target = data.kubernetes_resources.transit_servers
    values = { objects = [{ metadata = { name = "vault-transit" }, spec = { replicas = 1 } }] }
  }
  expect_failures = [helm_release.vault_transit]
}

run "single_transit_uses_raft" {
  command = plan

  variables {
    config = {
      cluster_name     = "rke2-vtafarm-dev"
      transit_replicas = 1
    }
  }

  assert {
    condition = (
      yamldecode(helm_release.vault_transit.values[0]).server.ha.enabled &&
      yamldecode(helm_release.vault_transit.values[0]).server.ha.raft.enabled &&
      yamldecode(helm_release.vault_transit.values[0]).server.ha.replicas == 1 &&
      yamldecode(helm_release.vault_transit.values[0]).server.ha.disruptionBudget.maxUnavailable == 0 &&
      length(regexall("retry_join \\{", helm_release.vault_transit.values[0])) == 1 &&
      strcontains(helm_release.vault_transit.values[0], "storage \"raft\"") &&
      yamldecode(helm_release.vault_transit.values[0]).server.dataStorage.storageClass == "longhorn" &&
      yamldecode(helm_release.vault.values[0]).server.ha.replicas == 3
    )
    error_message = "One Transit voter must use Raft on the shared class independently of farm size."
  }
}

run "scale_transit_from_one_to_three" {
  command = plan
  variables {
    config = {
      cluster_name     = "rke2-vtafarm-dev"
      transit_replicas = 3
    }
  }
  override_data {
    target = data.kubernetes_resources.transit_servers
    values = { objects = [{ metadata = { name = "vault-transit" }, spec = { replicas = 1, template = { metadata = { labels = { "vtafarm.io/transit-storage" = "raft" } } } } }] }
  }
  override_data {
    target = data.kubernetes_resources.transit_claims
    values = { objects = [
      { metadata = { name = "data-vault-transit-0" }, spec = { storageClassName = "longhorn" } }
    ] }
  }
  assert {
    condition = (
      yamldecode(helm_release.vault_transit.values[0]).server.ha.replicas == 3 &&
      yamldecode(helm_release.vault_transit.values[0]).server.dataStorage.storageClass == "longhorn" &&
      length(regexall("retry_join \\{", helm_release.vault_transit.values[0])) == 3
    )
    error_message = "Scale the existing Raft installation without changing its StorageClass."
  }
}

run "transit_peer_topology" {
  command = plan
  variables {
    config = {
      cluster_name      = "rke2-vtafarm-staging"
      transit_namespace = "transit"
      transit_replicas  = 5
    }
  }

  assert {
    condition = (
      yamldecode(helm_release.vault_transit.values[0]).fullnameOverride == "vault-transit" &&
      yamldecode(helm_release.vault_transit.values[0]).server.ha.replicas == 5 &&
      yamldecode(helm_release.vault_transit.values[0]).server.ha.raft.setNodeId &&
      yamldecode(helm_release.vault_transit.values[0]).server.ha.disruptionBudget.maxUnavailable == 1 &&
      length(regexall("retry_join \\{", helm_release.vault_transit.values[0])) == 5 &&
      alltrue([for i in range(5) : strcontains(helm_release.vault_transit.values[0], "https://vault-transit-${i}.vault-transit-internal:8200")]) &&
      yamldecode(helm_release.vault_transit_pki.values[0]).networkPolicy.allowRaftPeers &&
      contains(yamldecode(helm_release.vault_transit_pki.values[0]).dnsNames, "*.vault-transit-internal")
    )
    error_message = "Transit needs one TLS join address per voter, peer ingress and disruption protection."
  }
  assert {
    condition = (
      yamldecode(helm_release.vault_transit.values[0]).server.extraInitContainers[0].command == ["mkdir", "-p", "/vault/data/raft-storage"] &&
      yamldecode(helm_release.vault_transit.values[0]).server.extraInitContainers[0].volumeMounts[0] == { name = "data", mountPath = "/vault/data" } &&
      strcontains(yamldecode(helm_release.vault_transit.values[0]).server.ha.raft.config, "path = \"/vault/data/raft-storage\"")
    )
    error_message = "New Transit peers must create the Raft directory on their data PVC before Vault starts."
  }
  assert {
    condition = (
      !yamldecode(helm_release.vault_transit.values[0]).server.service.publishNotReadyAddresses &&
      !strcontains(helm_release.vault_transit.values[0], "sealedcode") &&
      yamldecode(helm_release.vault_transit.values[0]).server.extraLabels["vtafarm.io/transit-storage"] == "raft" &&
      strcontains(helm_release.vault_transit.values[0], "/vault/data/raft-storage") &&
      strcontains(helm_release.vault.values[0], "https://vault-transit.transit.svc:8200")
    )
    error_message = "The farm seal address must select ready Raft servers only."
  }
}

run "reject_even_transit" {
  command = plan
  variables {
    config = { cluster_name = "dev", transit_replicas = 2 }
  }
  expect_failures = [var.config]
}

run "shared_storage_override" {
  command = plan
  variables {
    config = { cluster_name = "dev", storage_class = "longhorn-retain" }
  }
  assert {
    condition = (
      yamldecode(helm_release.vault.values[0]).server.dataStorage.storageClass == "longhorn-retain" &&
      yamldecode(helm_release.vault_transit.values[0]).server.dataStorage.storageClass == "longhorn-retain"
    )
    error_message = "Both Vaults must honor the configured StorageClass."
  }
}

run "reject_unsafe_shrink" {
  command = plan
  variables {
    config = { cluster_name = "dev", transit_replicas = 1 }
  }
  override_data {
    target = data.kubernetes_resources.transit_servers
    values = { objects = [{ metadata = { name = "vault-transit" }, spec = { replicas = 3, template = { metadata = { labels = { "vtafarm.io/transit-storage" = "raft" } } } } }] }
  }
  expect_failures = [helm_release.vault_transit]
}

run "reject_orphaned_transit_claim" {
  command = plan
  variables {
    config = { cluster_name = "dev" }
  }
  override_data {
    target = data.kubernetes_resources.transit_claims
    values = { objects = [{ metadata = { name = "data-vault-transit-0" }, spec = { storageClassName = "longhorn" } }] }
  }
  expect_failures = [helm_release.vault_transit]
}

run "independent_vault_volume_counts" {
  command = plan
  variables {
    config = {
      cluster_name                   = "staging"
      kubeconfig_path                = "test-only"
      vault_replicas                 = 3
      vault_longhorn_replica_count   = 2
      transit_namespace              = "seal"
      transit_replicas               = 1
      transit_longhorn_replica_count = 3
    }
  }
  assert {
    condition = (
      length(terraform_data.vault_volume_replicas) == 1 &&
      local.vault_volume_targets.vault == { namespace = "vault", peers = 3, copies = 2 } &&
      local.vault_volume_targets["vault-transit"] == { namespace = "seal", peers = 1, copies = 3 } &&
      yamldecode(helm_release.vault.values[0]).server.dataStorage.storageClass == "longhorn" &&
      yamldecode(helm_release.vault_transit.values[0]).server.dataStorage.storageClass == "longhorn" &&
      kubernetes_storage_class_v1.longhorn_retain.parameters.numberOfReplicas == "1" &&
      alltrue([for option in helm_release.longhorn.set : option.value == "1" if endswith(option.name, "ReplicaCount")])
    )
    error_message = "Per-volume targets must not change the class, Longhorn defaults or peer counts."
  }
}

run "transit_volume_override_only" {
  command = plan
  variables {
    config = { cluster_name = "dev", kubeconfig_path = "test-only", transit_longhorn_replica_count = 2 }
  }
  assert {
    condition     = length(local.vault_volume_targets) == 1 && local.vault_volume_targets["vault-transit"].copies == 2
    error_message = "Omitting the farm count must leave its volumes untouched."
  }
}

run "farm_volume_override_only" {
  command = plan
  variables {
    config = { cluster_name = "dev", kubeconfig_path = "test-only", vault_longhorn_replica_count = 1 }
  }
  assert {
    condition = (
      length(local.vault_volume_targets) == 1 && local.vault_volume_targets.vault.copies == 1
    )
    error_message = "Omitting the Transit count must leave its volumes untouched."
  }
}

run "reject_vault_class_change" {
  command = plan
  variables {
    config = { cluster_name = "dev", storage_class = "another-class" }
  }
  override_data {
    target = data.kubernetes_resources.vault_servers
    values = { objects = [{
      metadata = { name = "vault" }
      spec     = { volumeClaimTemplates = [{ metadata = { name = "data" }, spec = { storageClassName = "longhorn" } }] }
    }] }
  }
  expect_failures = [helm_release.vault]
}

run "reject_raft_claim_class_change" {
  command = plan
  variables {
    config = { cluster_name = "dev", storage_class = "another-class" }
  }
  override_data {
    target = data.kubernetes_resources.transit_servers
    values = { objects = [{ metadata = { name = "vault-transit" }, spec = { replicas = 3, template = { metadata = { labels = { "vtafarm.io/transit-storage" = "raft" } } } } }] }
  }
  override_data {
    target = data.kubernetes_resources.transit_claims
    values = { objects = [{ metadata = { name = "data-vault-transit-2" }, spec = { storageClassName = "longhorn" } }] }
  }
  expect_failures = [helm_release.vault_transit]
}

run "reject_invalid_volume_replica_counts" {
  command = plan
  variables {
    config = {
      cluster_name                   = "dev"
      vault_longhorn_replica_count   = 0
      transit_longhorn_replica_count = 1.5
    }
  }
  expect_failures = [var.config]
}
