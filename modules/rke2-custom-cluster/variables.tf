variable "config" {
  description = "Non-secret configuration for one Rancher-provisioned RKE2 cluster."
  type = object({
    cluster_name = string

    location = optional(string, "nbg1")
    dev      = optional(bool, false)
    server_pools = optional(map(object({
      count         = number
      server_type   = string
      auto_location = optional(bool, false)
      })), {
      primary = {
        count         = 3
        server_type   = "cx33"
        auto_location = false
      }
    })
    servers_are_workers = optional(bool, true)
    worker_pools = optional(map(object({
      count         = number
      server_type   = string
      auto_location = optional(bool, false)
    })), {})
    multipathd_disabled_node_names = optional(set(string), [])
    os_image                       = optional(string, "ubuntu-24.04")

    ssh_key_name      = string
    ssh_allowed_cidrs = optional(list(string), ["0.0.0.0/0"])

    network_cidr = optional(string, "10.10.0.0/16")
    subnet_cidr  = optional(string, "10.10.1.0/24")
    pod_cidr     = optional(string, "10.42.0.0/16")
    service_cidr = optional(string, "10.43.0.0/16")

    load_balancer_type = optional(string, "lb11")
    api_hostname       = optional(string, "")

    rke2_version                   = optional(string, "v1.35.7+rke2r1")
    cni                            = optional(string, "canal")
    ingress_controller             = optional(string, "traefik")
    kube_reserved_cpu              = optional(string)
    kube_reserved_memory           = optional(string)
    system_reserved_cpu            = optional(string)
    system_reserved_memory         = optional(string)
    eviction_hard_memory_available = optional(string)
    kubelet_reservation_node_names = optional(set(string))
    cluster_agent_memory_request   = optional(string)

    control_plane_upgrade_concurrency   = optional(string, "1")
    worker_upgrade_concurrency          = optional(string, "1")
    drain_timeout_seconds               = optional(number, 1800)
    control_plane_delete_empty_dir_data = optional(bool, false)
    worker_delete_empty_dir_data        = optional(bool, false)

    hcloud_ccm_version = optional(string, "1.34.0")
    hcloud_csi_version = optional(string, "2.22.1")
  })

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.config.cluster_name))
    error_message = "cluster_name must be a lowercase DNS-safe name."
  }

  validation {
    condition     = contains(["fsn1", "nbg1", "hel1", "ash", "hil", "sin"], var.config.location)
    error_message = "location must be a supported Hetzner Cloud location."
  }

  validation {
    condition = var.config.dev ? (
      sum(concat([0], [for pool in values(var.config.server_pools) : pool.count])) == 1 || (
        sum(concat([0], [for pool in values(var.config.server_pools) : pool.count])) == 2 &&
        length(var.config.server_pools) == 2 &&
        alltrue([for pool in values(var.config.server_pools) : pool.count == 1])
      )
      ) : (
      sum(concat([0], [for pool in values(var.config.server_pools) : pool.count])) >= 3 &&
      sum(concat([0], [for pool in values(var.config.server_pools) : pool.count])) <= 9 &&
      (
        sum(concat([0], [for pool in values(var.config.server_pools) : pool.count])) % 2 == 1 ||
        length(var.config.server_pools) > 1
      )
    )
    error_message = "Dev requires one control-plane node, or exactly two one-node pools during a migration. Outside dev, the total must be between 3 and 9; an even total is allowed only while multiple pools coexist."
  }

  validation {
    condition     = sum(concat([0], [for pool in values(var.config.worker_pools) : pool.count])) <= 49
    error_message = "The worker-pool total must be between 0 and 49."
  }

  validation {
    condition = !var.config.dev || length(distinct([
      for name in keys(var.config.server_pools) :
      name == "primary" ? 111 : 112 + parseint(substr(md5(name), 0, 8), 16) % 88
    ])) == length(var.config.server_pools)
    error_message = "Dev server pool names must map to distinct private address slots; rename one of the pools."
  }

  validation {
    condition     = var.config.servers_are_workers || sum(concat([0], [for pool in values(var.config.worker_pools) : pool.count])) > 0
    error_message = "The cluster needs at least one worker role: enable servers_are_workers or define a non-empty worker_pools map."
  }

  validation {
    condition = length(var.config.server_pools) > 0 && alltrue([
      for name, pool in var.config.server_pools :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", name)) &&
      pool.count >= 1 && floor(pool.count) == pool.count &&
      length("${var.config.cluster_name}-control-plane-${name}-${pool.count}") <= 63
    ])
    error_message = "Every server pool needs a DNS-safe name, a positive whole count, and node names no longer than 63 characters."
  }

  validation {
    condition = alltrue([
      for name, pool in var.config.worker_pools :
      can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", name)) &&
      pool.count >= 1 && floor(pool.count) == pool.count &&
      length("${var.config.cluster_name}-worker-${name}-${pool.count}") <= 63
    ])
    error_message = "Every worker pool needs a DNS-safe name, a positive whole count, and node names no longer than 63 characters."
  }

  validation {
    condition     = contains(["canal", "calico", "cilium", "flannel"], var.config.cni)
    error_message = "cni must be canal, calico, cilium, or flannel."
  }

  validation {
    condition     = contains(["traefik", "ingress-nginx", "none"], var.config.ingress_controller)
    error_message = "ingress_controller must be traefik, ingress-nginx, or none."
  }

  validation {
    condition     = can(cidrhost(var.config.network_cidr, 1)) && can(cidrhost(var.config.subnet_cidr, 200))
    error_message = "network_cidr and subnet_cidr must be valid, and subnet_cidr must have room for the reserved node addresses. Hetzner will also verify that the subnet is inside the network."
  }

  validation {
    condition     = alltrue([for cidr in var.config.ssh_allowed_cidrs : can(cidrnetmask(cidr))])
    error_message = "Every ssh_allowed_cidrs entry must use CIDR notation."
  }

  validation {
    condition     = length(var.config.ssh_allowed_cidrs) > 0
    error_message = "ssh_allowed_cidrs cannot be empty."
  }

  validation {
    condition     = var.config.api_hostname == "" || can(regex("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$", var.config.api_hostname))
    error_message = "api_hostname must be empty or a lowercase DNS hostname."
  }

  validation {
    condition = alltrue([
      for value in [
        var.config.kube_reserved_cpu,
        var.config.kube_reserved_memory,
        var.config.system_reserved_cpu,
        var.config.system_reserved_memory,
        var.config.eviction_hard_memory_available,
      ] : value == null
      ]) || alltrue([
      for value in [
        var.config.kube_reserved_cpu,
        var.config.kube_reserved_memory,
        var.config.system_reserved_cpu,
        var.config.system_reserved_memory,
        var.config.eviction_hard_memory_available,
      ] : value != null
    ])
    error_message = "Set all five kubelet reservation values together, or leave all five unset."
  }

  validation {
    condition = var.config.kube_reserved_cpu == null ? true : alltrue([
      for value in [var.config.kube_reserved_cpu, var.config.system_reserved_cpu] :
      can(regex("^[1-9][0-9]*m$", value))
    ])
    error_message = "Kubelet CPU reservations must use positive millicores such as \"250m\"."
  }

  validation {
    condition = var.config.kube_reserved_memory == null ? true : alltrue([
      for value in [
        var.config.kube_reserved_memory,
        var.config.system_reserved_memory,
        var.config.eviction_hard_memory_available,
      ] : can(regex("^[1-9][0-9]*(Ki|Mi|Gi|Ti)$", value))
    ])
    error_message = "Kubelet memory reservations must use positive binary quantities such as \"256Mi\" or \"2Gi\"."
  }

  validation {
    condition = var.config.kubelet_reservation_node_names == null || (
      var.config.kube_reserved_cpu != null &&
      length(var.config.kubelet_reservation_node_names) > 0
    )
    error_message = "kubelet_reservation_node_names must be omitted for a cluster-wide rollout, or contain at least one node when kubelet reservations are enabled."
  }

  validation {
    condition = (
      var.config.cluster_agent_memory_request == null ||
      can(regex("^[1-9][0-9]*(Ki|Mi|Gi|Ti)$", var.config.cluster_agent_memory_request))
    )
    error_message = "cluster_agent_memory_request must use a positive binary quantity such as \"1Gi\"."
  }

  validation {
    condition = (
      var.config.drain_timeout_seconds >= 1800 &&
      floor(var.config.drain_timeout_seconds) == var.config.drain_timeout_seconds
    )
    error_message = "drain_timeout_seconds must be a whole number of seconds and at least 1800."
  }
}

variable "hcloud_token" {
  description = "Hetzner API token. Also installed as a Kubernetes Secret for the Hetzner CCM and CSI driver."
  type        = string
  sensitive   = true
}
