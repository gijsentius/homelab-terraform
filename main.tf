# ============================================================
# Locals — derived values used across resources
# ============================================================

locals {
  # Which homelab-apps site (clusters/<site>/) this state belongs to. One
  # OpenTofu workspace per site, selected by scripts/tofu.sh from $SITE.
  # site-a predates multi-site support, so its state stays in "default".
  site = terraform.workspace == "default" ? "site-a" : terraform.workspace

  # Appended to per-site names that must not collide between sites (local
  # kubeconfig/talosconfig files, deploy key title). Empty for site-a so its
  # existing files and resources keep their names.
  site_suffix = local.site == "site-a" ? "" : "-${local.site}"

  # Use the VIP as the cluster endpoint when configured; otherwise fall back to
  # the first control plane node's IP. kubectl and Talos use this address to
  # reach the API server.
  cluster_endpoint = var.cluster_vip != "" ? var.cluster_vip : var.control_plane_nodes[0].ip

  # When there are no workers, control plane nodes must also run workloads
  allow_scheduling_on_cp = length(var.worker_nodes) == 0

  # Parse "owner/repo" into the two parts the GitHub provider needs separately
  github_owner = var.argocd_github_repo != "" ? split("/", var.argocd_github_repo)[0] : ""
  github_repo  = var.argocd_github_repo != "" ? split("/", var.argocd_github_repo)[1] : ""

  # SSH URL derived from the repo variable — ArgoCD uses this to clone
  argocd_repo_url = var.argocd_github_repo != "" ? "git@github.com:${var.argocd_github_repo}.git" : ""
}

# ============================================================
# Talos ISO — downloaded once to Proxmox storage
# ============================================================
#
# The Talos image factory at factory.talos.dev builds custom ISOs based on a
# "schematic" — a list of system extensions baked into the image. Proxmox then
# downloads the ISO directly (you don't need to download it yourself).

resource "proxmox_download_file" "talos_iso" {
  node_name    = var.proxmox_node
  content_type = "iso"
  datastore_id = var.proxmox_iso_datastore_id

  url       = "https://factory.talos.dev/image/${var.talos_schematic_id}/${var.talos_version}/metal-amd64.iso"
  file_name = "talos-${var.talos_version}-${substr(var.talos_schematic_id, 0, 8)}.iso"
  overwrite = false

  # The ISO only boots a brand-new VM, which then installs the installer
  # image from its machine config (talos_version below). Keep the downloaded
  # one when talos_version changes instead of replacing a file the VMs still
  # have mounted; upgrades go through scripts/talos-upgrade.sh.
  lifecycle {
    ignore_changes = [url, file_name]
  }
}

# ============================================================
# Proxmox VMs — control plane nodes
# ============================================================
#
# for_each iterates over the list of control plane configs as a map keyed by
# node name. This is preferred over count because if you add/remove a node
# from the middle of the list, only that node is affected — not all nodes
# after it (which would happen with count).

module "control_plane_vms" {
  source   = "./modules/proxmox_vm"
  for_each = { for node in var.control_plane_nodes : node.name => node }

  vm_id             = each.value.vm_id
  name              = each.value.name
  proxmox_node      = var.proxmox_node
  datastore_id      = var.proxmox_datastore_id
  talos_iso_file_id = proxmox_download_file.talos_iso.id
  cpu_cores         = var.control_plane_cpu_cores
  memory_mb         = var.control_plane_memory_mb
  disk_gb           = var.control_plane_disk_gb
  network_bridge    = var.network_bridge
  mac_address       = each.value.mac_address
}

# ============================================================
# Proxmox VMs — worker nodes
# ============================================================

module "worker_vms" {
  source   = "./modules/proxmox_vm"
  for_each = { for node in var.worker_nodes : node.name => node }

  vm_id             = each.value.vm_id
  name              = each.value.name
  proxmox_node      = var.proxmox_node
  datastore_id      = var.proxmox_datastore_id
  talos_iso_file_id = proxmox_download_file.talos_iso.id
  cpu_cores         = var.worker_cpu_cores
  memory_mb         = var.worker_memory_mb
  disk_gb           = var.worker_disk_gb
  network_bridge    = var.network_bridge
  mac_address       = each.value.mac_address
}

# ============================================================
# On-demand VM reboot
# ============================================================
#
# bpg/proxmox can only reboot a VM right after creation or when a config change
# requires it — there's no "reboot now". This calls the Proxmox API directly
# instead, e.g. so freshly-booted VMs pick up new DHCP reservations:
#
#   tofu apply -var reboot_vms=true -target=terraform_data.vm_reboot
#
# triggers_replace = timestamp(): reboots on every apply while reboot_vms is
# true. The next plain apply (reboot_vms back to false) just removes these
# resources from state — destroying them does nothing to the VMs.
#
# Uses /status/reboot (clean shutdown via the guest agent, then start), not a
# hard reset. The API token needs VM.PowerMgmt — PVEVMAdmin includes it.

resource "terraform_data" "vm_reboot" {
  for_each = var.reboot_vms ? {
    for node in concat(var.control_plane_nodes, var.worker_nodes) : node.name => node.vm_id
  } : {}

  triggers_replace = [timestamp()]

  provisioner "local-exec" {
    command = <<-EOT
      curl -fsS ${var.proxmox_tls_insecure ? "--insecure" : ""} -X POST \
        -H "Authorization: PVEAPIToken=$PROXMOX_API_TOKEN" \
        "${trimsuffix(var.proxmox_endpoint, "/")}/api2/json/nodes/${var.proxmox_node}/qemu/${each.value}/status/reboot"
    EOT
    environment = {
      PROXMOX_API_TOKEN = var.proxmox_api_token
    }
  }

  depends_on = [module.control_plane_vms, module.worker_vms]
}

# ============================================================
# Talos machine secrets — cluster CA, bootstrap token, etc.
# ============================================================
#
# Generated once and stored only in Terraform state (never committed — same
# trust model this repo already uses for the Proxmox API token and the
# ArgoCD deploy key's private key). To rotate: `tofu taint
# talos_machine_secrets.this` and re-apply.

resource "talos_machine_secrets" "this" {
  talos_version = var.talos_version

  # The cluster's CA and keys: a Talos upgrade (talos_version bump) must
  # never put them up for replacement.
  lifecycle {
    ignore_changes = [talos_version]
  }
}

# ============================================================
# Machine config patches
# ============================================================
#
# Raw Talos machine config fragments, built from your variables. Patches
# applied uniformly to every node
# (control plane and worker alike) vs. the control-plane-only scheduling
# flag vs. per-node network identity are kept as separate locals so each can
# be wired into the right data source / resource below.

locals {
  # Talos >= 1.14 generates multi-document configs: hostname, resolver,
  # install, kube-proxy, etc. each live in their own document, and setting the
  # same thing through the legacy v1alpha1 fields (machine.install,
  # machine.network.hostname, ...) is rejected as a conflict. So patches below
  # target those documents; a patch document merges into the generated one
  # with the same kind.

  # Applied to both control plane and worker machine configs.
  common_config_patches = [
    join("---\n", [
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "TimeSyncConfig"
        ntp        = { servers = ["time.cloudflare.com"] }
      }),
      yamlencode({
        apiVersion  = "v1alpha1"
        kind        = "ResolverConfig"
        nameservers = [for ns in var.dns_servers : { address = ns }]
      }),
      # Backing directory for local-path-provisioner (deployed by ArgoCD).
      # A 'directory' user volume lives on the EPHEMERAL partition, so no extra
      # disk is needed, and Talos mounts it at /var/mnt/local-path-provisioner
      # where the kubelet can see it. Applies live, no reboot or reinstall.
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "UserVolumeConfig"
        name       = "local-path-provisioner"
        volumeType = "directory"
      }),
      # Kubelets request their serving certificate from the cluster CA
      # (a kubernetes.io/kubelet-serving CSR) instead of signing their own,
      # so metrics-server can verify them. homelab-apps'
      # kubelet-serving-cert-approver approves the requests: it must be
      # running before this is applied, or the kubelets have no serving
      # certificate and kubectl logs/exec fail. Talos' guide uses the
      # rotate-server-certificates flag, which the kubelet deprecates in
      # favor of this config field.
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeletConfig"
        config     = { serverTLSBootstrap = true }
      }),
    ]),
  ]

  # KubeProxyConfig is only allowed on control plane machines.
  # MetalLB L2 mode requires strictARP so only the elected node responds to
  # ARP for a given IP, preventing duplicate announcements from multiple nodes.
  kube_proxy_patch = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "KubeProxyConfig"
    mode       = "ipvs"
    config     = { ipvs = { strictARP = true } }
  })

  # When there are no workers, control plane nodes must run workloads too:
  # drop the control-plane NoSchedule taint from the generated KubeNodeConfig.
  allow_scheduling_patch = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "KubeNodeConfig"
    taints     = { "node-role.kubernetes.io/control-plane" = { "$patch" = "delete" } }
  })

  # Metrics for kube-prometheus-stack (homelab-apps infrastructure/
  # kube-prometheus-stack). By default Talos binds these to 127.0.0.1, which
  # Prometheus can't reach:
  # - kube-controller-manager (10257) and kube-scheduler (10259): HTTPS, and
  #   /metrics needs a token Kubernetes authorizes (Prometheus has one), so
  #   listening on all interfaces only exposes authenticated endpoints.
  # - etcd: an extra plain-HTTP listener on 2381 that serves only /metrics
  #   and /health; client traffic stays on 2379 with mutual TLS. etcd has no
  #   Talos 1.14 document yet, so this is still the v1alpha1 cluster.etcd field.
  control_plane_metrics_patch = join("---\n", [
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KubeControllerManagerConfig"
      extraArgs  = { "bind-address" = "0.0.0.0" }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KubeSchedulerConfig"
      extraArgs  = { "bind-address" = "0.0.0.0" }
    }),
    yamlencode({
      cluster = {
        etcd = { extraArgs = { "listen-metrics-urls" = "http://0.0.0.0:2381" } }
      }
    }),
  ])

  control_plane_config_patches = concat(
    local.common_config_patches,
    [local.kube_proxy_patch, local.control_plane_metrics_patch],
    local.allow_scheduling_on_cp ? [local.allow_scheduling_patch] : [],
  )

  # Install from the image factory with our schematic, so the installed system
  # keeps the extensions the ISO was built with (qemu-guest-agent).
  install_patch = yamlencode({
    apiVersion = "v1alpha1"
    kind       = "UnattendedInstallConfig"
    installer  = { image = "factory.talos.dev/metal-installer/${var.talos_schematic_id}:${var.talos_version}" }
    provisioning = {
      diskSelector = { match = "disk.dev_path == \"${var.install_disk}\"" }
    }
  })

  # Per-node hostname/install-disk/network identity, keyed by node name so
  # each talos_machine_configuration_apply instance can look up its own patch.
  control_plane_network_patches = {
    for node in var.control_plane_nodes : node.name => join("---\n", [
      yamlencode({
        machine = {
          network = {
            interfaces = [
              merge(
                {
                  deviceSelector = { driver = "virtio_net" }
                  dhcp           = false
                  addresses      = ["${node.ip}/${var.node_network_prefix_length}"]
                  routes         = [{ network = "0.0.0.0/0", gateway = var.node_network_gateway }]
                },
                var.cluster_vip != "" ? { vip = { ip = var.cluster_vip } } : {}
              )
            ]
          }
        }
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "HostnameConfig"
        auto       = "off"
        hostname   = node.name
      }),
      local.install_patch,
    ])
  }

  worker_network_patches = {
    for node in var.worker_nodes : node.name => join("---\n", [
      yamlencode({
        machine = {
          network = {
            interfaces = [
              {
                deviceSelector = { driver = "virtio_net" }
                dhcp           = false
                addresses      = ["${node.ip}/${var.node_network_prefix_length}"]
                routes         = [{ network = "0.0.0.0/0", gateway = var.node_network_gateway }]
              }
            ]
          }
        }
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "HostnameConfig"
        auto       = "off"
        hostname   = node.name
      }),
      local.install_patch,
    ])
  }
}

# ============================================================
# Machine configuration — one rendered config per machine type
# ============================================================

data "talos_machine_configuration" "controlplane" {
  cluster_name       = var.cluster_name
  cluster_endpoint   = "https://${local.cluster_endpoint}:6443"
  machine_type       = "controlplane"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  kubernetes_version = var.kubernetes_version
  talos_version      = var.talos_version
  config_patches     = local.control_plane_config_patches
}

data "talos_machine_configuration" "worker" {
  cluster_name       = var.cluster_name
  cluster_endpoint   = "https://${local.cluster_endpoint}:6443"
  machine_type       = "worker"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  kubernetes_version = var.kubernetes_version
  talos_version      = var.talos_version
  config_patches     = local.common_config_patches
}

# ============================================================
# Apply machine configs to nodes
# ============================================================
#
# The provider handles both a freshly-booted node (insecure maintenance-mode
# API) and an already-installed one (secure API via the cluster CA) itself.
#
# depends_on the VM modules: nodes must be powered on and reachable. If a VM
# isn't up yet, this apply fails and simply isn't recorded in state — the
# next 'tofu apply' retries automatically.

resource "talos_machine_configuration_apply" "control_plane" {
  for_each = { for node in var.control_plane_nodes : node.name => node }

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.controlplane.machine_configuration
  node                        = each.value.ip
  config_patches              = [local.control_plane_network_patches[each.key]]

  depends_on = [module.control_plane_vms]
}

resource "talos_machine_configuration_apply" "worker" {
  for_each = { for node in var.worker_nodes : node.name => node }

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.worker.machine_configuration
  node                        = each.value.ip
  config_patches              = [local.worker_network_patches[each.key]]

  depends_on = [module.worker_vms]
}

# ============================================================
# Bootstrap etcd
# ============================================================
#
# Bootstraps etcd on the first control plane node. Only needs to happen
# once — Terraform tracks it in state and won't repeat it.

resource "talos_machine_bootstrap" "this" {
  node                 = var.control_plane_nodes[0].ip
  client_configuration = talos_machine_secrets.this.client_configuration

  depends_on = [talos_machine_configuration_apply.control_plane]
}

# ============================================================
# Wait for the cluster to become healthy
# ============================================================
#
# After bootstrap the nodes still install to disk, reboot and start etcd and
# the Kubernetes control plane — the API server isn't reachable for a few
# minutes. Everything that talks to Kubernetes (Helm, the kubernetes provider)
# depends on this health check instead of racing the API server.
#
# Being a data source, it re-runs on every plan: a node that's down or hasn't
# joined fails the plan until it's back (or removed from the node variables).

data "talos_cluster_health" "this" {
  client_configuration = talos_machine_secrets.this.client_configuration
  control_plane_nodes  = [for node in var.control_plane_nodes : node.ip]
  worker_nodes         = [for node in var.worker_nodes : node.ip]
  endpoints            = [for node in var.control_plane_nodes : node.ip]

  timeouts = {
    read = "15m"
  }

  depends_on = [
    talos_machine_bootstrap.this,
    talos_machine_configuration_apply.worker,
  ]
}

# ============================================================
# Retrieve kubeconfig and talosconfig
# ============================================================
#
# local_file re-wraps the provider's in-state output onto disk for downstream
# consumers (helm/kubernetes providers below, talosctl/kubectl on the CLI).

data "talos_client_configuration" "this" {
  cluster_name         = var.cluster_name
  client_configuration = talos_machine_secrets.this.client_configuration
  nodes                = concat([for node in var.control_plane_nodes : node.ip], [for node in var.worker_nodes : node.ip])
  endpoints            = [for node in var.control_plane_nodes : node.ip]
}

resource "talos_cluster_kubeconfig" "this" {
  node                 = var.control_plane_nodes[0].ip
  client_configuration = talos_machine_secrets.this.client_configuration

  depends_on = [talos_machine_bootstrap.this]
}

resource "local_file" "kubeconfig" {
  filename        = "${path.module}/kubeconfig${local.site_suffix}"
  file_permission = "0600"
  content         = talos_cluster_kubeconfig.this.kubeconfig_raw
}

resource "local_file" "talosconfig" {
  filename        = "${path.module}/talosconfig${local.site_suffix}"
  file_permission = "0600"
  content         = data.talos_client_configuration.this.talos_config
}

# ============================================================
# SSH deploy key — generated by Terraform, uploaded to GitHub
# ============================================================
#
# Terraform generates an ED25519 key pair. The public key is uploaded to GitHub
# as a read-only deploy key (ArgoCD only needs to pull, never push). The private
# key is passed into charts/argocd-root and stored as an ArgoCD repo Secret.
#
# The private key lives only in Terraform state (gitignored and local).

resource "tls_private_key" "argocd_deploy_key" {
  count     = var.argocd_github_repo != "" ? 1 : 0
  algorithm = "ED25519"
}

resource "github_repository_deploy_key" "argocd" {
  count = var.argocd_github_repo != "" ? 1 : 0

  title      = "ArgoCD — ${var.cluster_name}${local.site_suffix}"
  repository = local.github_repo
  key        = tls_private_key.argocd_deploy_key[0].public_key_openssh
  read_only  = true
}

# ============================================================
# ArgoCD — installed directly from the upstream chart
# ============================================================
#
# Installed on its own, separate from the root Application below.
# Reason: Application is an instance of a CRD that this chart installs. Helm sorts CRDs before custom resources within a single release,
# but does not wait for the API server to finish registering a freshly-created
# CRD before moving on to apply the rest — so creating the CRDs and instances
# of them in one release races, and intermittently fails with "no matches for
# kind" / CRD-not-found errors. Splitting into two Helm releases (this one,
# then argocd_root below, depends_on-ed after it) gives the API server
# time to register the CRDs before anything tries to use them.
#
# ignore_changes = all: this is a one-time bootstrap install. Once
# infrastructure/argocd/ (in the mono repo) is picked up by the ApplicationSet
# (see argocd_root below), ArgoCD reconciles its own Helm release from git —
# Terraform stops touching it after the initial create so the two don't fight.

resource "helm_release" "argocd" {
  count = var.argocd_github_repo != "" ? 1 : 0

  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_chart_version
  namespace        = "argocd"
  create_namespace = true
  wait             = true
  timeout          = 600

  set {
    name  = "server.service.type"
    value = "ClusterIP"
  }

  lifecycle {
    ignore_changes = all
  }

  depends_on = [local_file.kubeconfig, data.talos_cluster_health.this]
}

# ============================================================
# argocd-root — repo credentials + the root Application
# ============================================================
#
# A small local Helm chart (charts/argocd-root) that creates:
#   1. The Argo CD repo credential Secret with the SSH deploy key
#   2. The root Application 'bootstrap', which syncs bootstrap/ in the mono repo
#      (AppProject + ApplicationSet)
#
# The ApplicationSet then generates every other Application, including
# infrastructure/argocd/, so Argo CD manages its own Helm release and its own
# ApplicationSet from git. Terraform only touches this release again when the
# repo, revision, site or deploy key changes.
#
# Access ArgoCD while it bootstraps:
#   kubectl port-forward svc/argocd-server -n argocd 8080:443 --kubeconfig kubeconfig
# Initial admin password:
#   kubectl get secret argocd-initial-admin-secret -n argocd \
#     --kubeconfig kubeconfig -o jsonpath="{.data.password}" | base64 -d

resource "helm_release" "argocd_root" {
  count = var.argocd_github_repo != "" ? 1 : 0

  name      = "argocd-root"
  chart     = "${path.module}/charts/argocd-root"
  namespace = "argocd"
  wait      = true
  timeout   = 600

  set {
    name  = "repoURL"
    value = local.argocd_repo_url
  }

  set {
    name  = "revision"
    value = var.argocd_repo_revision
  }

  # Picks clusters/<site>/ in the mono repo: this site's identity and per-site
  # app overrides, and which apps run here (app.yaml sites lists).
  set {
    name  = "cluster"
    value = local.site
  }

  set_sensitive {
    name  = "sshPrivateKey"
    value = tls_private_key.argocd_deploy_key[0].private_key_openssh
  }

  depends_on = [
    helm_release.argocd,
    github_repository_deploy_key.argocd,
  ]
}

# The old homelab-bootstrap release installed the mono repo's apps/ chart from
# a local clone, so every change to it needed a 'tofu apply'. Argo CD now
# syncs that chart (bootstrap/) itself. Forget the release instead of
# destroying it: 'helm uninstall' would delete the ApplicationSet and with it
# every Application. Clean up its leftovers by hand, see the README
# ("Migrating to the root Application"). Drop these blocks once every site's
# state has been applied with them.
removed {
  from = helm_release.homelab_bootstrap
}

removed {
  from = terraform_data.homelab_apps_checkout
}

# ============================================================
# Tailscale operator OAuth credentials
# ============================================================
#
# tailscale-operator (installed by ArgoCD via infrastructure/tailscale-operator/
# in the mono repo) needs this Secret to authenticate to the Tailscale API. The
# mono repo intentionally doesn't create it — that would mean committing OAuth
# credentials in the clear, and there's no encryption setup for arbitrary app
# secrets there. Terraform creates it directly instead.
#
# Optional: only created when tailscale_oauth_client_id is set. If left empty,
# create operator-oauth-secret.yaml.example manually and apply it — see the
# variable's description.

resource "kubernetes_namespace" "tailscale" {
  count = var.tailscale_oauth_client_id != "" ? 1 : 0

  metadata {
    name = "tailscale"
  }

  # Argo CD also manages this namespace (homelab-apps
  # infrastructure/tailscale-operator/templates/namespace.yaml sets its Pod
  # Security label). Without this, every apply would strip that label.
  lifecycle {
    ignore_changes = [metadata[0].labels, metadata[0].annotations]
  }

  depends_on = [local_file.kubeconfig, data.talos_cluster_health.this]
}

resource "kubernetes_secret" "tailscale_operator_oauth" {
  count = var.tailscale_oauth_client_id != "" ? 1 : 0

  metadata {
    name      = "operator-oauth"
    namespace = "tailscale"
  }

  data = {
    client_id     = var.tailscale_oauth_client_id
    client_secret = var.tailscale_oauth_client_secret
  }

  depends_on = [kubernetes_namespace.tailscale]
}
