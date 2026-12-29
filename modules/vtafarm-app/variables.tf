variable "config" {
  description = "Everything one farm needs. The cluster's platform layer (stack 04) must be installed and its Vault bootstrapped first."

  type = object({
    # The zone every hostname is derived from. Tenants land on
    # vta-<name>.<domain>; the app and the API on the two below.
    domain        = string
    frontend_host = optional(string, "")
    api_host      = optional(string, "")

    namespace = optional(string, "default")

    # Let's Encrypt sends expiry warnings here.
    acme_email = string

    # Zone -> Zone -> Read and Zone -> DNS -> Edit on the domain. cert-manager
    # solves the wildcard with it and vtafarm-api creates tenant records.
    cloudflare_api_token = string
    cloudflare_zone_id   = string

    # vtafarm-api's own identity for the DID-hosting control API, from
    # `make gen-keypair` in that repo. Not anything a daemon issued.
    did_hosting_did         = string
    did_hosting_private_key = string

    # Public VTA Farm protocol identity and its dedicated Ed25519 signing seed.
    # The TrustTaskHTTPS endpoint is derived from api_host.
    farm_did         = string
    farm_signing_key = string

    # Shared secret gating /api/v1/monitor/*. Empty disables the endpoints.
    monitor_token = optional(string, "")

    # Alertmanager and the API share one token, but each stack owns the Secret
    # in its own namespace. The token itself is a separate ephemeral variable.
    alertmanager_webhook_enabled        = optional(bool, false)
    alertmanager_webhook_secret_name    = optional(string, "vtafarm-alertmanager-webhook")
    alertmanager_webhook_token_revision = optional(number, 1)

    # Private Prometheus-compatible endpoint created by stack 06. Empty keeps
    # tenant metrics disabled until an operator explicitly enables them.
    metrics_query_url = optional(string, "")

    # Private Loki endpoint created by stack 06. Empty preserves the live Pod
    # log export used before centralized logging was enabled.
    logging_query_url = optional(string, "")

    # The complete placement implementation is always deployed. This switch
    # controls production activation without changing the release artifact.
    placement = optional(object({
      mode                    = optional(string, "disabled")
      canary_session_ids      = optional(list(number), [])
      green_below_percent     = optional(number, 70)
      yellow_below_percent    = optional(number, 85)
      hot_at_percent          = optional(number, 90)
      hot_observation_minutes = optional(number, 5)
      recovery_minutes        = optional(number, 10)
      metrics_stale_seconds   = optional(number, 90)
      vta_p95_memory          = optional(string, "128Mi")
      poll_seconds            = optional(number, 15)
      worker_replicas         = optional(number, 1)
      worker_cpu_request      = optional(string, "25m")
      worker_memory_request   = optional(string, "128Mi")
      worker_memory_limit     = optional(string, "256Mi")
    }), {})

    longhorn_backup_cleanup_enabled        = optional(bool, true)
    longhorn_backup_cleanup_schedule       = optional(string, "0 4 * * *")
    longhorn_backup_cleanup_retention_days = optional(number, 30)
    longhorn_backup_cleanup_dry_run        = optional(bool, true)
    longhorn_backup_cleanup_suspend        = optional(bool, false)
    longhorn_backup_cleanup_max_deletions  = optional(number, 10)

    # The published versions this farm runs. Each chart's appVersion is its
    # image tag, so these two numbers pin everything.
    vtafarm_version     = string
    vtafarm_api_version = string
    chart_registry      = optional(string, "oci://ghcr.io/ic3software/charts")
    image_registry      = optional(string, "ghcr.io/ic3software")

    # Where Traefik reads its default certificate from. RKE2 bundles Traefik
    # into kube-system, and a TLSStore only works in Traefik's own namespace.
    traefik_namespace = optional(string, "kube-system")

    # Storage for the database. Name a class whose reclaimPolicy is Retain so a
    # deleted claim does not take the volume with it.
    storage_class = optional(string, "longhorn-retain")

    # The external address of the cluster's load balancer, which tenant DNS
    # records point at.
    cluster_ingress_ip = string
  })

  validation {
    condition     = can(regex("^[a-z0-9.-]+\\.[a-z]{2,}$", var.config.domain))
    error_message = "domain must be a bare DNS name, for example example.org."
  }

  validation {
    condition     = can(regex("^did:webvh:[^#]+$", var.config.farm_did))
    error_message = "farm_did must be a did:webvh DID without a fragment."
  }

  validation {
    condition     = can(regex("^[A-Za-z0-9+/]{43}=$", var.config.farm_signing_key))
    error_message = "farm_signing_key must be a base64-encoded 32-byte Ed25519 seed."
  }

  validation {
    condition = alltrue([
      for n in [var.config.longhorn_backup_cleanup_retention_days, var.config.longhorn_backup_cleanup_max_deletions] :
      n >= 1 && floor(n) == n
    ])
    error_message = "Cleanup retention days and maximum deletions must be positive integers."
  }

  validation {
    condition     = contains(["disabled", "canary", "enabled"], var.config.placement.mode)
    error_message = "placement.mode must be disabled, canary, or enabled."
  }

  validation {
    condition     = var.config.placement.worker_replicas >= 0 && floor(var.config.placement.worker_replicas) == var.config.placement.worker_replicas
    error_message = "placement.worker_replicas must be a non-negative integer."
  }

  validation {
    condition = (
      var.config.alertmanager_webhook_token_revision >= 1 &&
      floor(var.config.alertmanager_webhook_token_revision) == var.config.alertmanager_webhook_token_revision
    )
    error_message = "alertmanager_webhook_token_revision must be a positive whole number."
  }
}

variable "alertmanager_webhook_token" {
  description = "Bearer token written to the API namespace Secret without persisting it in plan or state."
  type        = string
  default     = ""
  sensitive   = true
  ephemeral   = true
}
