# ============================================================
# Proxmox connection
# ============================================================

variable "proxmox_endpoint" {
  description = "URL of the Proxmox VE API, e.g. https://192.168.1.10:8006"
  type        = string
}

variable "proxmox_api_token" {
  description = <<-EOT
    Proxmox API token in the format 'user@realm!token-id=token-secret'.
    Example: 'root@pam!terraform=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx'
    Create one in Proxmox: Datacenter → Permissions → API Tokens.
    Grant the token the 'PVEVMAdmin' and 'PVEDatastoreAdmin' roles at minimum.
  EOT
  type        = string
  sensitive   = true
}

variable "proxmox_tls_insecure" {
  description = "Skip TLS certificate verification. Set to false if you have a valid certificate."
  type        = bool
  default     = true
}

variable "proxmox_node" {
  description = "Name of the Proxmox node to deploy VMs on (visible in the Proxmox UI, usually 'pve')"
  type        = string
  default     = "pve"
}

variable "proxmox_datastore_id" {
  description = "Proxmox storage pool for VM disks (must support the 'images' content type, e.g. 'local-lvm')"
  type        = string
  default     = "local-lvm"
}

variable "proxmox_iso_datastore_id" {
  description = "Proxmox storage pool for ISO images (must support the 'iso' content type, usually 'local')"
  type        = string
  default     = "local"
}

# ============================================================
# Talos image
# ============================================================

variable "talos_version" {
  description = <<-EOT
    Set in versions.auto.tfvars (shared by every site, bumped by Renovate).
    Talos Linux version to deploy. See https://github.com/siderolabs/talos/releases
    Must be v1.14 or newer: the machine config patches in main.tf use the
    multi-document config format (HostnameConfig, UnattendedInstallConfig, ...).
  EOT
  type        = string
}

variable "talos_schematic_id" {
  description = <<-EOT
    Talos image factory schematic ID. Default includes qemu-guest-agent only,
    which is all that is needed for Proxmox. Override only if you need
    additional system extensions — regenerate at https://factory.talos.dev/
  EOT
  type        = string
  default     = "ce4c980550dd2ab1b17bbf2b08801c7eb59418eafe8f279833297925d67c7515"
}

# ============================================================
# Cluster definition (passed to the talos provider's machine configs)
# ============================================================

variable "cluster_name" {
  description = "Name of the Kubernetes cluster. Used in kubeconfig context names and Talos configs."
  type        = string
  default     = "homelab"
}

variable "kubernetes_version" {
  description = <<-EOT
    Set in versions.auto.tfvars (shared by every site, bumped by Renovate).
    Kubernetes version to install. Must be compatible with your Talos version —
    check the Talos release notes for the supported range.
    v1.37.1 is the default Kubernetes version for Talos v1.14.4.
  EOT
  type        = string
}

variable "cluster_vip" {
  description = <<-EOT
    Virtual IP (VIP) for the Kubernetes API server. Talos has a built-in VIP that
    floats between healthy control plane nodes. kubectl and cluster components use
    this address to reach the API server.

    Only needed for HA (3+ control planes). Leave empty to use the first
    control plane node's IP as the cluster endpoint instead.
  EOT
  type        = string
  default     = ""
}

variable "install_disk" {
  description = <<-EOT
    Block device Talos installs itself to on first boot.
    On Proxmox with VirtIO storage (virtio0 disk), this is '/dev/vda'.
    Run 'talosctl disks' on a booted node to confirm if unsure.
  EOT
  type        = string
  default     = "/dev/vda"
}

variable "control_plane_nodes" {
  description = <<-EOT
    Control plane node definitions. Each needs:
    - name:        hostname (must be unique across the cluster)
    - ip:          the static IP this node will use
    - vm_id:       Proxmox VM ID (unique per Proxmox instance, 100–999999)
    - mac_address: optional static MAC for DHCP reservations (e.g. "BC:24:11:AA:BB:CC")

    Use 1 node for simplicity, 3 for HA (etcd needs an odd number for quorum).
    Set up DHCP reservations (MAC → IP) in your router to ensure each VM
    always boots with its intended IP.
  EOT
  type = list(object({
    name        = string
    ip          = string
    vm_id       = number
    mac_address = optional(string, "")
  }))
  default = [
    { name = "cp-0", ip = "192.168.1.110", vm_id = 110 },
  ]
}

variable "worker_nodes" {
  description = "Worker node definitions. Same shape as control_plane_nodes."
  type = list(object({
    name        = string
    ip          = string
    vm_id       = number
    mac_address = optional(string, "")
  }))
  default = [
    { name = "worker-0", ip = "192.168.1.120", vm_id = 120 },
    { name = "worker-1", ip = "192.168.1.121", vm_id = 121 },
  ]
}

# ============================================================
# Network
# ============================================================

variable "node_network_gateway" {
  description = "Default gateway for the LAN subnet your nodes live on"
  type        = string
  default     = "192.168.1.1"
}

variable "node_network_prefix_length" {
  description = "Subnet prefix length (24 means /24 = 255.255.255.0)"
  type        = number
  default     = 24
}

variable "dns_servers" {
  description = "DNS servers for cluster nodes"
  type        = list(string)
  default     = ["1.1.1.1", "8.8.8.8"]
}

variable "network_bridge" {
  description = "Proxmox network bridge VMs attach to (check under Proxmox → System → Network)"
  type        = string
  default     = "vmbr0"
}

# ============================================================
# VM sizing — control plane
# ============================================================

variable "control_plane_cpu_cores" {
  description = "vCPU cores per control plane node. 2 is the Talos minimum."
  type        = number
  default     = 2
}

variable "control_plane_memory_mb" {
  description = "RAM in MB for each control plane node. 4096 (4 GB) is a comfortable minimum."
  type        = number
  default     = 4096
}

variable "control_plane_disk_gb" {
  description = "Boot disk size in GB for control plane nodes. Talos needs ~10 GB; 20 gives etcd headroom."
  type        = number
  default     = 20
}

# ============================================================
# VM sizing — workers
# ============================================================

variable "worker_cpu_cores" {
  description = "vCPU cores per worker node. Increase for Crossplane + Backstage workloads."
  type        = number
  default     = 4
}

variable "worker_memory_mb" {
  description = <<-EOT
    RAM in MB per worker node. 12288 (12 GB) leaves room for the media apps
    (plex transcoding, sabnzbd unpacking) next to the platform. Without memory
    hotplug a change needs a VM restart, which the provider does on apply; see
    "Resizing workers" in the README to do it one worker at a time.
  EOT
  type        = number
  default     = 12288
}

variable "worker_disk_gb" {
  description = <<-EOT
    Boot disk size in GB for worker nodes. Workers store container images and
    local-path volumes (on the EPHEMERAL partition), so give them room. Can only
    grow: Proxmox resizes the disk in place, and Talos grows EPHEMERAL into the
    new space on the node's next boot.
  EOT
  type        = number
  default     = 300
}

# ============================================================
# ArgoCD bootstrap
# ============================================================

variable "argocd_github_repo" {
  description = <<-EOT
    GitHub repository for your mono repo in 'owner/repo' format.
    Example: "yourname/homelab"

    When set, Terraform will:
      1. Generate an ED25519 SSH key pair
      2. Upload the public key as a read-only deploy key to this repo
      3. Install ArgoCD, then charts/argocd-root: the repo credential Secret
         and the root Application, which syncs the repo's bootstrap/ chart
         (AppProject and ApplicationSet)

    Requires GITHUB_TOKEN to be set in your environment:
      export GITHUB_TOKEN=$(gh auth token)

    Leave empty to skip all GitHub and ArgoCD setup.
  EOT
  type        = string
  default     = ""
}

variable "argocd_repo_revision" {
  description = "Branch, tag, or commit SHA for ArgoCD to track in your mono repo."
  type        = string
  default     = "HEAD"
}

variable "argocd_chart_version" {
  description = <<-EOT
    Set in versions.auto.tfvars (shared by every site, bumped by Renovate).
    Version of the upstream argo-cd chart (argoproj/argo-helm) to bootstrap.
    Must match the version pinned in infrastructure/argocd/Chart.yaml in the
    mono repo — after bootstrap, ArgoCD reconciles its own Helm release from
    git using that pin, not this variable, so keep the two in sync manually.
  EOT
  type        = string
}

# ============================================================
# Tailscale operator
# ============================================================

variable "tailscale_oauth_client_id" {
  description = <<-EOT
    OAuth client ID for the tailscale-operator (infrastructure/tailscale-operator/
    in the mono repo). Create one at https://login.tailscale.com/admin/settings/oauth,
    grant it "Devices: write" scope, and tag it "tag:k8s".

    Leave empty to skip creating the operator-oauth Secret — you'd then need
    to create it manually (see operator-oauth-secret.yaml.example in the mono
    repo) before ArgoCD can sync tailscale-operator successfully.
  EOT
  type        = string
  sensitive   = true
  default     = ""
}

variable "tailscale_oauth_client_secret" {
  description = "OAuth client secret paired with tailscale_oauth_client_id."
  type        = string
  sensitive   = true
  default     = ""
}


# ============================================================
# Maintenance
# ============================================================

variable "reboot_vms" {
  description = <<-EOT
    Reboot every cluster VM via the Proxmox API on this apply. Meant to be set
    on the command line only, e.g. after creating DHCP reservations:
      tofu apply -var reboot_vms=true -target=terraform_data.vm_reboot
    Reboots again on every apply while true.
  EOT
  type        = bool
  default     = false
}

# ============================================================
# NFS server (optional) — see nfs_server.tf
# ============================================================

variable "nfs_server" {
  description = <<-EOT
    Debian VM exporting a data disk over NFS for the cluster's csi-driver-nfs
    StorageClasses. Leave null on sites that use other NFS storage (e.g. a
    Synology).

      vm_id, ip           Proxmox VM ID and static LAN IP (on the node network)
      data_disk_gb        Size of the exported disk. Can only grow.
      data_datastore_id   Proxmox storage for the data disk: the ZFS pool,
                          registered under Datacenter → Storage
      export_cidr         Clients allowed to mount; defaults to the node network
      media_owner         uid:gid owning /srv/nfs/media, the shared media
                          library (PUID/PGID of the media containers)
      ssh_public_keys     Extra keys for the 'debian' user, for your own access;
                          a change applies on the next apply (replaces authorized_keys)
      tailscale_tags      Tags the server joins the tailnet with, as
                          <name><site suffix> (nfs, nfs-b). Joins with the
                          tailscale-operator's OAuth client, so they must be
                          tags that client may assign: tag:k8s is (its own tag,
                          or owned by tag:k8s-operator). [] keeps it off the
                          tailnet, as does an empty tailscale_oauth_client_secret.
  EOT
  type = object({
    vm_id             = number
    ip                = string
    data_disk_gb      = number
    name              = optional(string, "nfs")
    data_datastore_id = optional(string, "media-vm")
    os_disk_gb        = optional(number, 16)
    cpu_cores         = optional(number, 2)
    memory_mb         = optional(number, 2048)
    export_cidr       = optional(string)
    media_owner       = optional(string, "1000:1000")
    ssh_public_keys   = optional(list(string), [])
    tailscale_tags    = optional(list(string), ["tag:k8s"])
  })
  default = null

  validation {
    condition     = var.nfs_server == null || can(regex("^[0-9]+:[0-9]+$", var.nfs_server.media_owner))
    error_message = "nfs_server.media_owner must be uid:gid, e.g. 1000:1000."
  }
}
