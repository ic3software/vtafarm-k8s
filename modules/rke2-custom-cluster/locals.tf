locals {
  network_zones = {
    fsn1 = "eu-central"
    nbg1 = "eu-central"
    hel1 = "eu-central"
    ash  = "us-east"
    hil  = "us-west"
    sin  = "ap-southeast"
  }

  common_labels = {
    cluster = var.config.cluster_name
    managed = "opentofu"
    distro  = "rke2"
  }

  lb_private_ip = cidrhost(var.config.subnet_cidr, 10)

  # Hetzner private networks run at MTU 1450.
  private_interface_mtu   = 1450
  private_network_gateway = cidrhost(var.config.network_cidr, 1)

  # The kernel names Hetzner's private NIC after the server type (enp7s0, ens10,
  # ...), so canal is pointed at it by address instead. Every address this module
  # hands out sits in the first /24 of the subnet.
  private_subnet_regex = "^${replace(regex("^\\d+\\.\\d+\\.\\d+", cidrhost(var.config.subnet_cidr, 0)), ".", "\\.")}\\."

  # Every pool keeps its own 1..N sequence. Hetzner assigns private IPs outside
  # dev; deterministic dev server addresses keep migration testing predictable.
  server_pools = var.config.server_pools
  worker_pools = var.config.worker_pools
  dev_server_pool_slots = {
    for pool_name in keys(local.server_pools) :
    pool_name => pool_name == "primary" ? 111 : 112 + parseint(substr(md5(pool_name), 0, 8), 16) % 88
  }

  server_nodes = merge({}, [
    for pool_name, pool in local.server_pools : {
      for i in range(pool.count) :
      "control-plane-${pool_name}-${i + 1}" => {
        name = "${var.config.cluster_name}-control-plane-${pool_name}-${i + 1}"
        requested_private_ip = var.config.dev ? cidrhost(
          var.config.subnet_cidr,
          local.dev_server_pool_slots[pool_name] + i,
        ) : null
        server_type = pool.server_type
        # Dev stays pinned because its public Primary IP is location-bound.
        location      = var.config.dev || !pool.auto_location ? var.config.location : null
        pool          = pool_name
        node_class    = "control-plane"
        auto_location = pool.auto_location
        roles = concat(
          ["etcd", "controlplane"],
          var.config.dev || var.config.servers_are_workers ? ["worker"] : [],
        )
      }
    }
  ]...)

  worker_nodes = merge({}, [
    for pool_name, pool in local.worker_pools : {
      for i in range(pool.count) :
      "worker-${pool_name}-${i + 1}" => {
        name                 = "${var.config.cluster_name}-worker-${pool_name}-${i + 1}"
        requested_private_ip = null
        server_type          = pool.server_type
        # Dev workers share the server's location to keep its test topology
        # predictable. Automatic placement is reserved for normal HA clusters.
        location      = var.config.dev || !pool.auto_location ? var.config.location : null
        pool          = pool_name
        node_class    = "worker"
        auto_location = pool.auto_location
        roles         = ["worker"]
      }
    }
  ]...)

  nodes = merge(local.server_nodes, local.worker_nodes)

  dev_server_key = var.config.dev ? (
    contains(keys(local.server_nodes), "control-plane-primary-1") ? "control-plane-primary-1" : sort(keys(local.server_nodes))[0]
  ) : null

  tls_sans = var.config.dev ? compact([
    hcloud_primary_ip.dev_api[0].ip_address,
    var.config.api_hostname,
    ]) : compact([
    hcloud_load_balancer.api[0].ipv4,
    local.lb_private_ip,
    var.config.api_hostname,
  ])

  kubelet_args = var.config.kube_reserved_cpu == null ? [] : [
    "kube-reserved=cpu=${var.config.kube_reserved_cpu},memory=${var.config.kube_reserved_memory}",
    "system-reserved=cpu=${var.config.system_reserved_cpu},memory=${var.config.system_reserved_memory}",
    join(",", [
      "eviction-hard=memory.available<${var.config.eviction_hard_memory_available}",
      "nodefs.available<10%",
      "imagefs.available<15%",
      "nodefs.inodesFree<5%",
      "imagefs.inodesFree<5%",
    ]),
  ]

  kubelet_reservations_scoped = var.config.kubelet_reservation_node_names != null

  machine_global_config = yamlencode(merge({
    cni                      = var.config.cni
    ingress-controller       = var.config.ingress_controller
    cluster-cidr             = var.config.pod_cidr
    service-cidr             = var.config.service_cidr
    disable-cloud-controller = true
    cloud-provider-name      = "external"
    secrets-encryption       = true
    tls-san                  = local.tls_sans
    },
    length(local.kubelet_args) == 0 || local.kubelet_reservations_scoped ? {} : { "kubelet-arg" = local.kubelet_args },
  ))

  hcloud_secret_manifest = yamlencode({
    apiVersion = "v1"
    kind       = "Secret"
    metadata = {
      name      = "hcloud"
      namespace = "kube-system"
    }
    stringData = {
      token   = var.hcloud_token
      network = hcloud_network.this[0].name
    }
  })

  hcloud_ccm_manifest = yamlencode({
    apiVersion = "helm.cattle.io/v1"
    kind       = "HelmChart"
    metadata = {
      name      = "hcloud-cloud-controller-manager"
      namespace = "kube-system"
    }
    spec = {
      repo            = "https://charts.hetzner.cloud"
      chart           = "hcloud-cloud-controller-manager"
      version         = var.config.hcloud_ccm_version
      targetNamespace = "kube-system"
      bootstrap       = true
      valuesContent = yamlencode({
        networking = { enabled = false }
        env = {
          HCLOUD_NETWORK = {
            valueFrom = {
              secretKeyRef = {
                name = "hcloud"
                key  = "network"
              }
            }
          }
          # Network attachment is already guaranteed by hcloud_server.node.
          # Skipping the metadata check prevents a bad link-local DHCP route
          # from leaving the CCM crash-looping and every node uninitialized.
          HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK = { value = "true" }
          HCLOUD_NETWORK_ROUTES_ENABLED         = { value = "false" }
        }
      })
    }
  })

  hcloud_csi_manifest = yamlencode({
    apiVersion = "helm.cattle.io/v1"
    kind       = "HelmChart"
    metadata = {
      name      = "hcloud-csi"
      namespace = "kube-system"
    }
    spec = {
      repo            = "https://charts.hetzner.cloud"
      chart           = "hcloud-csi"
      version         = var.config.hcloud_csi_version
      targetNamespace = "kube-system"
      # The chart claims the default StorageClass. RKE2 reconciles this manifest,
      # so anything that unsets the annotation afterwards loses on the next sync.
      valuesContent = yamlencode({
        storageClasses = [{
          name                = "hcloud-volumes"
          defaultStorageClass = false
          reclaimPolicy       = "Delete"
        }]
      })
    }
  })

  # Left alone, canal binds flannel to the default-route interface — the public
  # NIC, where hcloud_firewall.nodes drops VXLAN and cross-node pod traffic with
  # it. RKE2 has no k3s-style per-node flannel-iface flag, so the chart selects
  # the interface cluster-wide, by address. vethuMTU has to follow: it is not
  # derived from the interface, and pods sending 1450-byte frames into a
  # 1400-byte tunnel would blackhole.
  canal_manifest = yamlencode({
    apiVersion = "helm.cattle.io/v1"
    kind       = "HelmChartConfig"
    metadata = {
      name      = "rke2-canal"
      namespace = "kube-system"
    }
    spec = {
      valuesContent = yamlencode({
        flannel = { regexIface = local.private_subnet_regex }
        calico  = { vethuMTU = local.private_interface_mtu - 50 }
      })
    }
  })

  additional_manifest = join("\n---\n", concat(
    [
      local.hcloud_secret_manifest,
      local.hcloud_ccm_manifest,
      local.hcloud_csi_manifest,
      file("${path.module}/templates/farm-internal-dns.yaml"),
    ],
    var.config.cni == "canal" ? [local.canal_manifest] : [],
  ))

  # Rancher owns the bundled Traefik's configuration on a cluster it manages, so
  # a HelmChartConfig applied with kubectl is reverted on the next sync. These
  # are the same values, set where Rancher will not fight them.
  #
  # The redirect replaces ingress-nginx's per-Ingress ssl-redirect annotation,
  # which is why the Ingresses vtafarm-api creates carry none.
  # Dev keeps the Service internal so the CCM cannot provision a cloud load
  # balancer, and publishes the DaemonSet directly through host ports instead.
  chart_values = yamlencode({
    rke2-coredns = yamldecode(file("${path.module}/templates/farm-coredns-values.yaml"))
    rke2-traefik = merge({
      logs = {
        access = {
          enabled = true
          format  = "json"
          # A fast 200 at the origin can still be slow at the edge. Keep every
          # request, but omit paths, query strings, client IDs and credentials.
          fields = {
            general = {
              defaultmode = "drop"
              names = { for field in [
                "StartUTC", "RequestHost", "RequestMethod", "entryPointName",
                "RouterName", "ServiceName", "DownstreamStatus", "OriginStatus",
                "Duration", "OriginDuration", "Overhead", "RetryAttempts",
                "RequestContentSize", "DownstreamContentSize", "OriginContentSize",
                "TLSVersion", "TLSCipher",
              ] : field => "keep" }
            }
            headers = {
              defaultmode = "drop"
              names       = { "Cf-Ray" = "keep", Upgrade = "keep" }
            }
          }
        }
      }
      ingressClass = {
        isDefaultClass = true
      }
      ports = {
        web = merge({
          http = {
            redirections = {
              entryPoint = {
                to        = "websecure"
                scheme    = "https"
                permanent = true
              }
            }
          }
        }, var.config.dev ? { hostPort = 80 } : {})
        websecure = merge({
          http = {
            tls = {
              enabled = true
            }
          }
        }, var.config.dev ? { hostPort = 443 } : {})
      }
      }, jsondecode(var.config.dev ? jsonencode({
        deployment = { kind = "DaemonSet" }
        service    = { spec = { type = "ClusterIP" } }
    }) : "{}"))
  })

  registration_command = rancher2_cluster_v2.this.cluster_registration_token[0].node_command

  node_user_data = {
    for key, node in local.nodes : key => templatefile("${path.module}/templates/cloud-init.yaml.tftpl", {
      hostname                = node.name
      use_private_network     = true
      node_private_ip         = node.requested_private_ip == null ? "" : node.requested_private_ip
      private_network_cidr    = var.config.network_cidr
      private_network_gateway = local.private_network_gateway
      private_interface_mtu   = local.private_interface_mtu
      private_supervisor_url = var.config.dev && startswith(key, "worker-") ? (
        "https://${local.server_nodes[local.dev_server_key].requested_private_ip}:9345"
      ) : ""
      storage_apt_config         = file("${path.module}/templates/52longhorn-storage")
      storage_needrestart_config = file("${path.module}/templates/longhorn.conf")
      bootstrap_script           = file("${path.module}/templates/rancher-node-bootstrap.sh")
      registration_script = join(" ", concat(
        [local.registration_command],
        [for role in node.roles : "--${role}"],
        ["--node-name", node.name],
      ))
    })
  }
}
