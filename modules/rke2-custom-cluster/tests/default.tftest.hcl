# Hetzner ids are numbers, and firewall_id/network_id/server_id/... are typed
# that way. Left to itself the mock invents a random alphanumeric id for every
# resource, which then fails to convert. Give it ids the API could return.
mock_provider "hcloud" {
  mock_data "hcloud_server_type" {
    defaults = {
      locations = [
        {
          available             = true
          deprecation_announced = ""
          id                    = 1
          is_deprecated         = false
          name                  = "fsn1"
          recommended           = true
          unavailable_after     = ""
        },
        {
          available             = true
          deprecation_announced = ""
          id                    = 2
          is_deprecated         = false
          name                  = "nbg1"
          recommended           = true
          unavailable_after     = ""
        },
        {
          available             = true
          deprecation_announced = ""
          id                    = 3
          is_deprecated         = false
          name                  = "hel1"
          recommended           = true
          unavailable_after     = ""
        },
      ]
    }
  }

  mock_resource "hcloud_firewall" {
    defaults = { id = "1" }
  }
  mock_resource "hcloud_network" {
    defaults = { id = "2" }
  }
  mock_resource "hcloud_load_balancer" {
    defaults = { id = "3" }
  }
  mock_resource "hcloud_placement_group" {
    defaults = { id = "4" }
  }
  mock_resource "hcloud_primary_ip" {
    defaults = {
      id         = "6"
      ip_address = "203.0.113.10"
    }
  }
  mock_resource "hcloud_server" {
    defaults = {
      id           = "5"
      ipv4_address = "203.0.113.10"
    }
  }
}

mock_provider "rancher2" {}

run "default_ha_topology" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name = "production"
      ssh_key_name = "k3s-rancher-admin"
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/production"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "production-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition = alltrue([for access in [yamldecode(local.chart_values).rke2-traefik.logs.access] :
      access.enabled && access.format == "json" &&
      !can(access.filters) && !can(access.filePath) &&
      access.fields.general.defaultmode == "drop" && !can(access.fields.general.names.RequestPath) &&
      access.fields.headers.defaultmode == "drop" && access.fields.headers.names == { "Cf-Ray" = "keep", Upgrade = "keep" } &&
      alltrue([for key in ["StartUTC", "Duration", "OriginDuration", "DownstreamStatus", "OriginStatus", "TLSVersion", "RequestContentSize", "DownstreamContentSize"] : access.fields.general.names[key] == "keep"])
    ])
    error_message = "Log all requests to stdout with timings, sizes and only the optional Cf-Ray and Upgrade headers."
  }

  assert {
    condition     = contains(keys(yamldecode(local.chart_values)), "rke2-coredns")
    error_message = "Default clusters must load the Farm CoreDNS configuration."
  }

  assert {
    condition     = length(hcloud_server.node) == 3 && length(hcloud_primary_ip.dev_api) == 0
    error_message = "The default topology must create exactly three server nodes."
  }

  assert {
    condition = terraform_data.retired_nodes.triggers_replace.nodes == tolist([
      "production-control-plane-primary-1", "production-control-plane-primary-2", "production-control-plane-primary-3",
    ])
    error_message = "Retirement reconciliation must track the desired server nodes."
  }

  assert {
    condition     = alltrue([for node in hcloud_server.node : node.server_type == "cx33"])
    error_message = "The default RKE2 server type must be cx33."
  }

  assert {
    condition     = alltrue([for node in local.server_nodes : node.roles == ["etcd", "controlplane", "worker"]])
    error_message = "Default server nodes must carry all three Rancher roles."
  }

  assert {
    condition     = !contains(keys(yamldecode(local.machine_global_config)), "write-kubeconfig-mode")
    error_message = "The RKE2 machine plan must rely on the secure default kubeconfig mode to avoid metadata-driven plan churn."
  }

  assert {
    condition     = !contains(keys(yamldecode(local.machine_global_config)), "kubelet-arg")
    error_message = "Kubelet reservations must remain opt-in for existing clusters."
  }

  assert {
    condition     = length(rancher2_cluster_v2.this.rke_config[0].machine_selector_config) == 0
    error_message = "Default clusters must not render a machine selector without scoped kubelet reservations."
  }

  assert {
    condition     = length(rancher2_cluster_v2.this.cluster_agent_deployment_customization) == 0
    error_message = "Default clusters must not override Rancher cluster-agent resources."
  }

  assert {
    condition = (
      rancher2_cluster_v2.this.rke_config[0].upgrade_strategy[0].control_plane_drain_options[0].timeout == 1800 &&
      rancher2_cluster_v2.this.rke_config[0].upgrade_strategy[0].worker_drain_options[0].timeout == 1800 &&
      rancher2_cluster_v2.this.rke_config[0].upgrade_strategy[0].control_plane_drain_options[0].delete_empty_dir_data == false &&
      rancher2_cluster_v2.this.rke_config[0].upgrade_strategy[0].worker_drain_options[0].delete_empty_dir_data == false
    )
    error_message = "Drain options must allow Longhorn 30 minutes and preserve emptyDir data unless a cluster explicitly opts in."
  }

  assert {
    condition     = local.nodes["control-plane-primary-1"].requested_private_ip == null
    error_message = "Normal clusters must let Hetzner assign private addresses to named pools."
  }

  assert {
    condition = (
      strcontains(
        base64decode(one([
          for config in yamldecode(local.node_user_data["control-plane-primary-1"]).write_files : config.content
          if config.path == "/etc/rancher-node-bootstrap.env"
        ])),
        "PRIVATE_NETWORK_CIDR=\"10.10.0.0/16\"",
      ) &&
      strcontains(
        base64decode(one([
          for config in yamldecode(local.node_user_data["control-plane-primary-1"]).write_files : config.content
          if config.path == "/etc/rancher-node-bootstrap.env"
        ])),
        "PRIVATE_NETWORK_GATEWAY=\"10.10.0.1\"",
      ) &&
      strcontains(
        base64decode(one([
          for config in yamldecode(local.node_user_data["control-plane-primary-1"]).write_files : config.content
          if config.path == "/usr/local/bin/rancher-node-bootstrap.sh"
        ])),
        "use-routes: false",
      ) &&
      strcontains(
        base64decode(one([
          for config in yamldecode(local.node_user_data["control-plane-primary-1"]).write_files : config.content
          if config.path == "/usr/local/bin/rancher-node-bootstrap.sh"
        ])),
        "to: $${PRIVATE_NETWORK_CIDR}",
      ) &&
      strcontains(
        base64decode(one([
          for config in yamldecode(local.node_user_data["control-plane-primary-1"]).write_files : config.content
          if config.path == "/usr/local/bin/rancher-node-bootstrap.sh"
        ])),
        "to: $${PRIVATE_NETWORK_GATEWAY}/32",
      )
    )
    error_message = "Private NIC bootstrap must reject DHCP routes and install the configured network route explicitly."
  }

  assert {
    condition = (
      hcloud_load_balancer_service.ingress_http[0].listen_port == 80 &&
      hcloud_load_balancer_service.ingress_http[0].destination_port == 80 &&
      hcloud_load_balancer_service.ingress_https[0].listen_port == 443 &&
      hcloud_load_balancer_service.ingress_https[0].destination_port == 443
    )
    error_message = "The load balancer must expose standard HTTP and HTTPS ports to the ingress controller."
  }

  # A public-NIC flannel binding is silent until pods land on different nodes,
  # so pin it here rather than wait for cross-node traffic to fail.
  assert {
    condition = (
      strcontains(local.additional_manifest, local.canal_manifest) &&
      can(regex(
        yamldecode(yamldecode(local.canal_manifest).spec.valuesContent).flannel.regexIface,
        "10.10.1.101",
      )) &&
      yamldecode(yamldecode(local.canal_manifest).spec.valuesContent).calico.vethuMTU == 1400
    )
    error_message = "Canal must bind flannel to the private interface, with a pod MTU that matches its VXLAN tunnel."
  }

  # A metadata request routed through the private NIC times out and leaves the
  # external-cloud-provider taint in place, so no ordinary pod can schedule.
  assert {
    condition = (
      yamldecode(yamldecode(local.hcloud_ccm_manifest).spec.valuesContent).env.HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK.value == "true" &&
      yamldecode(yamldecode(local.hcloud_ccm_manifest).spec.valuesContent).env.HCLOUD_NETWORK_ROUTES_ENABLED.value == "false"
    )
    error_message = "The Hetzner CCM must trust OpenTofu's network attachment and leave private-network routing to Canal."
  }
}

run "dev_workers_without_load_balancer" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name      = "development"
      dev               = true
      ssh_key_name      = "k3s-rancher-admin"
      ssh_allowed_cidrs = ["0.0.0.0/0"]
      server_pools = {
        primary = {
          count       = 1
          server_type = "cx43"
        }
      }
      worker_pools = {
        primary = {
          count       = 3
          server_type = "cx53"
        }
      }
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/development"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "development-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition = alltrue([
      for config in values(local.node_user_data) :
      index(yamldecode(config).runcmd, ["systemctl", "mask", "--now", "multipathd.socket", "multipathd.service"]) <
      index(yamldecode(config).runcmd, ["bash", "/usr/local/bin/rancher-node-bootstrap.sh"])
    ])
    error_message = "Every server and worker must mask multipathd before RKE2 registration."
  }

  assert {
    condition = alltrue([
      for config in values(local.node_user_data) : alltrue([
        for destination, source in {
          "/etc/apt/apt.conf.d/52longhorn-storage" = "52longhorn-storage"
          "/etc/needrestart/conf.d/longhorn.conf"  = "longhorn.conf"
          } : one([
            for entry in yamldecode(config).write_files : entry.content
            if entry.path == destination && entry.owner == "root:root" && entry.permissions == "0644"
        ]) == file("${path.module}/templates/${source}")
      ])
    ])
    error_message = "Every server and worker must install both Longhorn update policies unchanged."
  }

  assert {
    condition = (
      one([for plugin in yamldecode(local.chart_values).rke2-coredns.servers[0].plugins : plugin.parameters if plugin.name == "import"]) == "/etc/coredns/farm/*.rules" &&
      yamldecode(local.chart_values).rke2-coredns.extraVolumes[0].configMap.optional &&
      yamldecode(local.chart_values).rke2-coredns.extraVolumes[0].configMap.name == "vtafarm-internal-dns" &&
      yamldecode(local.chart_values).rke2-coredns.extraVolumeMounts[0].mountPath == "/etc/coredns/farm"
    )
    error_message = "CoreDNS must import the optional Farm rules from the mounted ConfigMap."
  }

  assert {
    condition = one([
      for manifest in split("\n---\n", local.additional_manifest) : yamldecode(manifest)
      if yamldecode(manifest).kind == "ConfigMap" && yamldecode(manifest).metadata.name == "vtafarm-internal-dns"
      ]) == {
      apiVersion = "v1"
      kind       = "ConfigMap"
      metadata   = { name = "vtafarm-internal-dns", namespace = "kube-system" }
    }
    error_message = "Stack 03 must provision the rules ConfigMap without managing its API-generated data."
  }

  assert {
    condition = (
      length(hcloud_server.node) == 4 &&
      hcloud_server.node["control-plane-primary-1"].server_type == "cx43" &&
      local.server_nodes["control-plane-primary-1"].roles == ["etcd", "controlplane", "worker"] &&
      alltrue([
        for key in ["worker-primary-1", "worker-primary-2", "worker-primary-3"] :
        hcloud_server.node[key].server_type == "cx53" &&
        local.worker_nodes[key].roles == ["worker"] &&
        local.worker_nodes[key].location == "nbg1"
      ]) &&
      local.nodes["control-plane-primary-1"].requested_private_ip == "10.10.1.111" &&
      local.nodes["worker-primary-1"].requested_private_ip == null &&
      local.nodes["worker-primary-3"].requested_private_ip == null
    )
    error_message = "Dev must keep one all-in-one server and honor its dedicated worker pool in the server location."
  }

  assert {
    condition = (
      length(hcloud_network.this) == 1 &&
      length(hcloud_network_subnet.nodes) == 1 &&
      length(hcloud_primary_ip.dev_api) == 1 &&
      length(hcloud_placement_group.nodes) == 0 &&
      length(hcloud_load_balancer.api) == 0 &&
      length(hcloud_load_balancer_network.api) == 0 &&
      length(hcloud_load_balancer_target.servers) == 0 &&
      length(hcloud_load_balancer_service.kubernetes_api) == 0 &&
      length(hcloud_load_balancer_service.rke2_supervisor) == 0 &&
      length(hcloud_load_balancer_service.ingress_http) == 0 &&
      length(hcloud_load_balancer_service.ingress_https) == 0
    )
    error_message = "Multi-node dev must create its private node network without a placement group or load balancer."
  }

  assert {
    condition = (
      alltrue([
        for key in keys(local.nodes) :
        length(hcloud_server.node[key].network) == 1 &&
        hcloud_server.node[key].placement_group_id == null &&
        strcontains(
          base64decode(one([
            for config in yamldecode(local.node_user_data[key]).write_files : config.content
            if config.path == "/etc/rancher-node-bootstrap.env"
          ])),
          "USE_PRIVATE_NETWORK=\"true\"",
        ) &&
        strcontains(
          base64decode(one([
            for config in yamldecode(local.node_user_data[key]).write_files : config.content
            if config.path == "/etc/rancher/node-registration.sh"
          ])),
          "--internal-address",
        ) &&
        (
          key == "control-plane-primary-1" ||
          base64decode(one([
            for config in yamldecode(local.node_user_data[key]).write_files : config.content
            if config.path == "/etc/rancher/rke2/config.yaml.d/99-private-supervisor.yaml"
          ])) == "server: \"https://10.10.1.111:9345\"\n"
        )
      ])
    )
    error_message = "Every multi-node dev machine must be created on the private network and register that internal address without a placement group."
  }

  assert {
    condition = (
      length(hcloud_firewall.nodes.rule) == 5 &&
      anytrue([
        for rule in hcloud_firewall.nodes.rule :
        rule.port == "6443" && rule.source_ips == toset(["0.0.0.0/0"])
      ]) &&
      alltrue([
        for port in ["80", "443"] : anytrue([
          for rule in hcloud_firewall.nodes.rule :
          rule.port == port && rule.source_ips == toset(["0.0.0.0/0"])
        ])
      ])
    )
    error_message = "Dev firewall must expose SSH, the API, HTTP, and HTTPS while leaving other ports closed."
  }

  assert {
    condition = (
      strcontains(local.additional_manifest, local.canal_manifest) &&
      !strcontains(local.additional_manifest, "--kubelet-insecure-tls") &&
      !can(yamldecode(local.machine_global_config)["kube-apiserver-arg"]) &&
      yamldecode(yamldecode(local.hcloud_ccm_manifest).spec.valuesContent).env.HCLOUD_NETWORK_DISABLE_ATTACHED_CHECK.value == "true" &&
      yamldecode(local.chart_values)["rke2-traefik"].deployment.kind == "DaemonSet" &&
      yamldecode(local.chart_values)["rke2-traefik"].service.spec.type == "ClusterIP" &&
      yamldecode(local.chart_values)["rke2-traefik"].ports.web.hostPort == 80 &&
      yamldecode(local.chart_values)["rke2-traefik"].ports.websecure.hostPort == 443 &&
      output.load_balancer_ipv4 == null &&
      output.kubernetes_api_endpoint == "https://203.0.113.10:6443" &&
      contains(local.tls_sans, hcloud_primary_ip.dev_api[0].ip_address) &&
      one(hcloud_server.node["control-plane-primary-1"].public_net).ipv4 == hcloud_primary_ip.dev_api[0].id
    )
    error_message = "Multi-node dev must use the primary pool's stable API address in both its TLS certificate and kubeconfig without a load balancer."
  }
}

run "dev_control_plane_pool_migration" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name      = "development"
      dev               = true
      ssh_key_name      = "k3s-rancher-admin"
      ssh_allowed_cidrs = ["0.0.0.0/0"]
      server_pools = {
        primary = {
          count       = 1
          server_type = "cx33"
        }
        green = {
          count         = 1
          server_type   = "cx43"
          auto_location = true
        }
      }
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/development"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "development-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition = (
      length(hcloud_server.node) == 2 &&
      local.dev_server_key == "control-plane-primary-1" &&
      local.server_nodes["control-plane-primary-1"].requested_private_ip == "10.10.1.111" &&
      local.server_nodes["control-plane-green-1"].requested_private_ip == "10.10.1.151" &&
      local.server_nodes["control-plane-green-1"].location == "nbg1" &&
      hcloud_server.node["control-plane-green-1"].name == "development-control-plane-green-1" &&
      hcloud_server.node["control-plane-green-1"].server_type == "cx43" &&
      hcloud_server.node["control-plane-green-1"].labels.node_class == "control-plane" &&
      one(hcloud_server.node["control-plane-primary-1"].public_net).ipv4 == hcloud_primary_ip.dev_api[0].id &&
      length(hcloud_load_balancer.api) == 0 &&
      output.development_mode
    )
    error_message = "Dev migration must add one privately addressed control-plane node while the primary pool keeps the public API IP."
  }
}

run "dev_zero_workers_keeps_private_network" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name      = "development"
      dev               = true
      ssh_key_name      = "k3s-rancher-admin"
      ssh_allowed_cidrs = ["0.0.0.0/0"]
      server_pools = {
        primary = {
          count       = 1
          server_type = "cx33"
        }
      }
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/development"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "development-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition = (
      length(hcloud_server.node) == 1 &&
      length(hcloud_network.this) == 1 &&
      length(hcloud_network_subnet.nodes) == 1 &&
      length(hcloud_primary_ip.dev_api) == 1 &&
      length(hcloud_load_balancer.api) == 0 &&
      length(hcloud_server.node["control-plane-primary-1"].network) == 1 &&
      one(hcloud_server.node["control-plane-primary-1"].network).ip == "10.10.1.111" &&
      strcontains(
        base64decode(one([
          for config in yamldecode(local.node_user_data["control-plane-primary-1"]).write_files : config.content
          if config.path == "/etc/rancher/node-registration.sh"
        ])),
        "--internal-address",
      ) &&
      !can(yamldecode(local.machine_global_config)["kube-apiserver-arg"]) &&
      output.kubernetes_api_endpoint == "https://203.0.113.10:6443" &&
      contains(local.tls_sans, hcloud_primary_ip.dev_api[0].ip_address) &&
      one(hcloud_server.node["control-plane-primary-1"].public_net).ipv4 == hcloud_primary_ip.dev_api[0].id
    )
    error_message = "Dev must keep its private network and use the primary server's stable public IP for a TLS-valid API endpoint without a load balancer."
  }
}

run "worker_scale_does_not_renumber_servers" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name = "production"
      ssh_key_name = "k3s-rancher-admin"
      worker_pools = {
        primary = {
          count         = 2
          server_type   = "cx43"
          auto_location = true
        }
      }
      control_plane_delete_empty_dir_data = true
      worker_delete_empty_dir_data        = true
      kube_reserved_cpu                   = "250m"
      kube_reserved_memory                = "512Mi"
      system_reserved_cpu                 = "250m"
      system_reserved_memory              = "512Mi"
      eviction_hard_memory_available      = "1Gi"
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/production"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "production-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition     = length(hcloud_server.node) == 5
    error_message = "Two workers should add nodes without replacing the three servers."
  }

  assert {
    condition = terraform_data.retired_nodes.triggers_replace.nodes == tolist([
      "production-control-plane-primary-1", "production-control-plane-primary-2", "production-control-plane-primary-3",
      "production-worker-primary-1", "production-worker-primary-2",
    ])
    error_message = "Worker-pool changes must also trigger retirement reconciliation."
  }

  assert {
    condition     = local.nodes["control-plane-primary-1"].requested_private_ip == null && local.nodes["worker-primary-1"].requested_private_ip == null
    error_message = "Named server and worker pools must let Hetzner assign their private addresses."
  }

  assert {
    condition = (
      hcloud_server.node["control-plane-primary-1"].server_type == "cx33" &&
      hcloud_server.node["worker-primary-1"].server_type == "cx43" &&
      hcloud_server.node["control-plane-primary-1"].location == "nbg1" &&
      local.nodes["worker-primary-1"].location == null &&
      local.nodes["worker-primary-2"].location == null
    )
    error_message = "Server and worker node types must remain independent, and worker locations must be left to Hetzner."
  }

  assert {
    condition = (
      rancher2_cluster_v2.this.rke_config[0].upgrade_strategy[0].control_plane_drain_options[0].delete_empty_dir_data == true &&
      rancher2_cluster_v2.this.rke_config[0].upgrade_strategy[0].worker_drain_options[0].delete_empty_dir_data == true
    )
    error_message = "Clusters must be able to opt in to deleting emptyDir data for each node role."
  }

  assert {
    condition = yamldecode(rancher2_cluster_v2.this.rke_config[0].machine_global_config)["kubelet-arg"] == [
      "kube-reserved=cpu=250m,memory=512Mi",
      "system-reserved=cpu=250m,memory=512Mi",
      "eviction-hard=memory.available<1Gi,nodefs.available<10%,imagefs.available<15%,nodefs.inodesFree<5%,imagefs.inodesFree<5%",
    ]
    error_message = "Rancher machineGlobalConfig must render typed kubelet reservations without dropping the default filesystem eviction thresholds."
  }
}

run "pins_workers_to_cluster_location" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name = "production"
      ssh_key_name = "k3s-rancher-admin"
      worker_pools = {
        primary = {
          count       = 1
          server_type = "cx33"
        }
      }
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/production"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "production-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition = (
      length(data.hcloud_server_type.auto_location) == 0 &&
      local.nodes["worker-primary-1"].location == "nbg1" &&
      hcloud_server.node["worker-primary-1"].location == "nbg1"
    )
    error_message = "Disabling automatic placement must pin every worker to the cluster location."
  }
}

run "scopes_kubelet_reservations_to_canary_nodes" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name                   = "staging"
      ssh_key_name                   = "k3s-rancher-admin"
      kube_reserved_cpu              = "250m"
      kube_reserved_memory           = "256Mi"
      system_reserved_cpu            = "250m"
      system_reserved_memory         = "256Mi"
      eviction_hard_memory_available = "512Mi"
      kubelet_reservation_node_names = ["staging-control-plane-primary-1"]
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/staging"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "staging-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition     = !contains(keys(yamldecode(rancher2_cluster_v2.this.rke_config[0].machine_global_config)), "kubelet-arg")
    error_message = "Canary kubelet reservations must not leak into Rancher's cluster-wide machine config."
  }

  assert {
    condition = yamldecode(rancher2_cluster_v2.this.rke_config[0].machine_selector_config[0].config)["kubelet-arg"] == [
      "kube-reserved=cpu=250m,memory=256Mi",
      "system-reserved=cpu=250m,memory=256Mi",
      "eviction-hard=memory.available<512Mi,nodefs.available<10%,imagefs.available<15%,nodefs.inodesFree<5%,imagefs.inodesFree<5%",
    ]
    error_message = "The canary selector must preserve every kubelet reservation and hard eviction threshold."
  }

  assert {
    condition = (
      rancher2_cluster_v2.this.rke_config[0].machine_selector_config[0].machine_label_selector[0].match_expressions[0].key == "rke.cattle.io/node-name" &&
      rancher2_cluster_v2.this.rke_config[0].machine_selector_config[0].machine_label_selector[0].match_expressions[0].operator == "In" &&
      length(rancher2_cluster_v2.this.rke_config[0].machine_selector_config[0].machine_label_selector[0].match_expressions[0].values) == 1 &&
      rancher2_cluster_v2.this.rke_config[0].machine_selector_config[0].machine_label_selector[0].match_expressions[0].values[0] == "staging-control-plane-primary-1"
    )
    error_message = "The canary selector must target exactly the requested Rancher node names."
  }
}

run "configures_cluster_agent_memory_request" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name                 = "staging"
      ssh_key_name                 = "k3s-rancher-admin"
      cluster_agent_memory_request = "1Gi"
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/staging"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "staging-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition = (
      rancher2_cluster_v2.this.cluster_agent_deployment_customization[0].override_resource_requirements[0].memory_request == "1Gi" &&
      rancher2_cluster_v2.this.cluster_agent_deployment_customization[0].override_resource_requirements[0].memory_limit == null
    )
    error_message = "The cluster-agent customization must set only the requested memory without imposing a limit."
  }
}

run "creates_multiple_named_server_and_worker_pools" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "system-store" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name = "production"
      ssh_key_name = "k3s-rancher-admin"
      server_pools = {
        primary = {
          count       = 3
          server_type = "cx33"
        }
        green = {
          count         = 3
          server_type   = "cx43"
          auto_location = true
        }
      }
      worker_pools = {
        primary = {
          count         = 2
          server_type   = "cx33"
          auto_location = false
        }
        batch = {
          count         = 2
          server_type   = "cpx32"
          auto_location = true
        }
      }
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/production"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "production-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  assert {
    condition = (
      length(local.server_nodes) == 6 &&
      local.server_nodes["control-plane-primary-1"].name == "production-control-plane-primary-1" &&
      local.server_nodes["control-plane-primary-1"].requested_private_ip == null &&
      local.server_nodes["control-plane-green-1"].name == "production-control-plane-green-1" &&
      local.server_nodes["control-plane-green-1"].requested_private_ip == null &&
      local.server_nodes["control-plane-green-1"].location == null &&
      hcloud_server.node["control-plane-primary-1"].server_type == "cx33" &&
      hcloud_server.node["control-plane-green-1"].server_type == "cx43" &&
      hcloud_server.node["control-plane-green-1"].labels.node_class == "control-plane" &&
      hcloud_server.node["control-plane-green-1"].labels.node_pool == "green" &&
      length(one(hcloud_server.node["control-plane-green-1"].network).alias_ips) == 0 &&
      contains(keys(data.hcloud_server_type.auto_location), "cx43") &&
      strcontains(
        base64decode(one([
          for config in yamldecode(local.node_user_data["control-plane-green-1"]).write_files : config.content
          if config.path == "/etc/rancher-node-bootstrap.env"
        ])),
        "NODE_PRIVATE_IP=\"\"",
      ) &&
      length(hcloud_load_balancer_target.servers) == 6
    )
    error_message = "Named server pools must add independent nodes with stable pool-scoped names and resource keys."
  }

  assert {
    condition = (
      length(local.worker_nodes) == 4 &&
      local.worker_nodes["worker-primary-1"].requested_private_ip == null &&
      local.worker_nodes["worker-batch-1"].requested_private_ip == null &&
      local.worker_nodes["worker-batch-1"].location == null &&
      hcloud_server.node["worker-batch-1"].labels.node_pool == "batch" &&
      contains(keys(data.hcloud_server_type.auto_location), "cpx32") &&
      !contains(keys(data.hcloud_server_type.auto_location), "cx33")
    )
    error_message = "Each worker pool must keep its own type, provider-assigned address, label and placement policy."
  }

  assert {
    condition = terraform_data.retired_nodes.triggers_replace.nodes == tolist([
      "production-control-plane-green-1", "production-control-plane-green-2", "production-control-plane-green-3",
      "production-control-plane-primary-1", "production-control-plane-primary-2", "production-control-plane-primary-3",
      "production-worker-batch-1", "production-worker-batch-2",
      "production-worker-primary-1", "production-worker-primary-2",
    ])
    error_message = "Retirement reconciliation must track every node in every pool."
  }
}

run "rejects_even_single_server_pool" {
  command = plan

  variables {
    config = {
      cluster_name = "production"
      ssh_key_name = "k3s-rancher-admin"
      server_pools = {
        primary = {
          count       = 4
          server_type = "cx43"
        }
      }
    }
    hcloud_token = "test-token"
  }

  expect_failures = [var.config]
}

run "rejects_strict_tls_without_cacerts" {
  command = plan

  override_data {
    target = data.rancher2_setting.agent_tls_mode
    values = { value = "strict" }
  }

  override_data {
    target = data.rancher2_setting.cacerts
    values = { value = "" }
  }

  variables {
    config = {
      cluster_name = "production"
      ssh_key_name = "k3s-rancher-admin"
    }
    hcloud_token = "test-token"
  }

  override_resource {
    target = rancher2_cluster_v2.this
    values = {
      cluster_registration_token = [{
        annotations                   = {}
        cluster_id                    = "fleet-default/production"
        command                       = ""
        id                            = "token-id"
        insecure_command              = ""
        insecure_node_command         = ""
        insecure_windows_node_command = ""
        labels                        = {}
        manifest_url                  = ""
        name                          = "production-token"
        node_command                  = "curl -fsSL https://rancher.example.com/system-agent-install.sh | sh -s -"
        token                         = "registration-token"
        windows_node_command          = ""
      }]
    }
  }

  expect_failures = [rancher2_cluster_v2.this]
}

run "rejects_invalid_kubelet_reservations" {
  command = plan

  variables {
    config = {
      cluster_name                   = "production"
      ssh_key_name                   = "k3s-rancher-admin"
      kube_reserved_cpu              = "250"
      kube_reserved_memory           = "256Mi"
      system_reserved_cpu            = "250m"
      system_reserved_memory         = "256Mi"
      eviction_hard_memory_available = "512Mi"
    }
    hcloud_token = "test-token"
  }

  expect_failures = [var.config]
}
run "rejects_partial_kubelet_reservations" {
  command = plan

  variables {
    config = {
      cluster_name         = "production"
      ssh_key_name         = "k3s-rancher-admin"
      kube_reserved_cpu    = "250m"
      kube_reserved_memory = "256Mi"
    }
    hcloud_token = "test-token"
  }

  expect_failures = [var.config]
}
