variable "kubeconfig_path" {
  description = <<-EOT
    Kubeconfig for the downstream RKE2 cluster this stack installs into.

    Leave empty to use the file stack 03 writes for the cluster of the same
    name: ../../../03-rke2-clusters/clusters/<dir>/kubeconfig.yaml.
  EOT
  type        = string
  default     = ""
}

variable "domain" {
  description = "The zone every hostname derives from. Tenants land on vta-<name>.<domain>."
  type        = string
}

variable "frontend_host" {
  description = "Empty derives vtafarm.<domain>."
  type        = string
  default     = ""
}

variable "api_host" {
  description = "Empty derives vtafarm-api.<domain>."
  type        = string
  default     = ""
}

variable "namespace" {
  description = "Namespace the two releases install into."
  type        = string
  default     = "default"
}

variable "acme_email" {
  description = "Where Let's Encrypt sends expiry warnings."
  type        = string
}

variable "cloudflare_api_token" {
  description = "Zone -> Zone -> Read and Zone -> DNS -> Edit on the domain."
  type        = string
  sensitive   = true
}

variable "cloudflare_zone_id" {
  description = "Cloudflare zone id for the domain."
  type        = string
}

variable "did_hosting_did" {
  description = "vtafarm-api's own did:key, from `make gen-keypair` in that repo."
  type        = string
}

variable "did_hosting_private_key" {
  description = "The matching base64 ed25519 seed."
  type        = string
  sensitive   = true
}

variable "farm_did" {
  description = "Public did:webvh identity used by VTA Farm for VTA Claim Trust Tasks."
  type        = string

  validation {
    condition     = can(regex("^did:webvh:[^#]+$", var.farm_did))
    error_message = "farm_did must be a did:webvh DID without a fragment."
  }
}

variable "farm_signing_key" {
  description = "Base64-encoded 32-byte Ed25519 seed matching the Farm DID assertionMethod."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^[A-Za-z0-9+/]{43}=$", var.farm_signing_key))
    error_message = "farm_signing_key must be a base64-encoded 32-byte Ed25519 seed."
  }
}

variable "monitor_token" {
  description = "Shared secret gating /api/v1/monitor/*. Empty disables those endpoints."
  type        = string
  default     = ""
  sensitive   = true
}

variable "alertmanager_webhook_enabled" {
  description = "Create the API-side Alertmanager webhook Secret. Enable only after setting the same token in stacks 05 and 06."
  type        = bool
  default     = false
}

variable "alertmanager_webhook_token" {
  description = "Shared Alertmanager webhook bearer token. Use the same value in stack 06 for this cluster."
  type        = string
  default     = ""
  sensitive   = true
  ephemeral   = true
}

variable "alertmanager_webhook_token_revision" {
  description = "Increment in both stacks whenever alertmanager_webhook_token is rotated."
  type        = number
  default     = 1

  validation {
    condition     = var.alertmanager_webhook_token_revision >= 1 && floor(var.alertmanager_webhook_token_revision) == var.alertmanager_webhook_token_revision
    error_message = "alertmanager_webhook_token_revision must be a positive whole number."
  }
}

variable "alertmanager_webhook_secret_name" {
  description = "Secret created in the API namespace for the Alertmanager webhook token."
  type        = string
  default     = "vtafarm-alertmanager-webhook"
}

variable "metrics_query_url" {
  description = "Private Prometheus-compatible endpoint created by stack 06. Empty disables tenant metrics."
  type        = string
  default     = ""
}

variable "logging_query_url" {
  description = "Private Loki endpoint created by stack 06. Empty uses live Kubernetes Pod logs."
  type        = string
  default     = ""
}

variable "placement" {
  description = "Workload placement activation and safety thresholds. Ship disabled, validate canaries, then switch to enabled."
  type = object({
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
  })
  default = {}

  validation {
    condition     = contains(["disabled", "canary", "enabled"], var.placement.mode)
    error_message = "placement.mode must be disabled, canary, or enabled."
  }

  validation {
    condition     = var.placement.worker_replicas >= 0 && floor(var.placement.worker_replicas) == var.placement.worker_replicas
    error_message = "placement.worker_replicas must be a non-negative integer."
  }
}

variable "longhorn_backup_cleanup_enabled" {
  description = "Install the tenant backup cleanup CronJob when Longhorn backups are enabled."
  type        = bool
  default     = true
}

variable "longhorn_backup_cleanup_schedule" {
  description = "UTC cron schedule for the tenant backup inventory."
  type        = string
  default     = "0 4 * * *"
}

variable "longhorn_backup_cleanup_retention_days" {
  description = "Days to keep an eligible backup after the first observed absence of its volume."
  type        = number
  default     = 30
}

variable "longhorn_backup_cleanup_dry_run" {
  description = "Only report decisions. No backup annotations or deletions are permitted in dry run."
  type        = bool
  default     = true
}

variable "longhorn_backup_cleanup_suspend" {
  description = "Pause new cleanup runs without removing the CronJob."
  type        = bool
  default     = false
}

variable "longhorn_backup_cleanup_max_deletions" {
  description = "Maximum backup volumes to delete per cleanup run."
  type        = number
  default     = 10
}

variable "vtafarm_version" {
  description = "Published chart version of the frontend. Its appVersion is the image tag."
  type        = string
}

variable "vtafarm_api_version" {
  description = "Published chart version of the API."
  type        = string
}

variable "storage_class" {
  description = "For the database. Name one whose reclaimPolicy is Retain."
  type        = string
  default     = "longhorn-retain"
}

variable "traefik_namespace" {
  description = "Traefik's own namespace, where the TLSStore and the wildcard secret must live. RKE2 bundles it into kube-system."
  type        = string
  default     = "kube-system"
}

variable "cluster_ingress_ip" {
  description = "External IP of the cluster's load balancer, which tenant DNS records point at."
  type        = string
}
