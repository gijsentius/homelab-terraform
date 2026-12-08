resource "proxmox_virtual_environment_vm" "this" {
  vm_id     = var.vm_id
  name      = var.name
  node_name = var.proxmox_node

  # Use UEFI firmware — Talos requires UEFI (or BIOS, but UEFI is recommended)
  bios = "ovmf"

  # EFI disk is required when using UEFI firmware
  efi_disk {
    datastore_id = var.datastore_id
    file_format  = "raw"
    type         = "4m"
  }

  cpu {
    cores = var.cpu_cores
    # x86-64-v3: AES-NI plus AVX/AVX2, which MongoDB 5+ (Stoat) requires.
    # Needs a Haswell-or-newer host; a running VM picks it up on a full
    # stop/start.
    type = "x86-64-v3"
  }

  memory {
    dedicated = var.memory_mb
  }

  # Primary boot disk — Talos installs itself here on first boot
  disk {
    datastore_id = var.datastore_id
    size         = var.disk_gb
    interface    = "virtio0"
    file_format  = "raw"
    # discard: passes TRIM commands to the underlying storage for better SSD performance
    discard = "on"
  }

  # Disk first, ISO second. A new VM's disk is blank and not bootable, so it
  # falls through to the ISO and installs; once installed, the disk wins.
  # Without this Proxmox puts the CD-ROM first, and every full VM restart
  # (e.g. the provider applying a memory change) boots the ISO, which halts
  # with "Talos is already installed to disk but booted from another media".
  boot_order = ["virtio0", "ide2"]

  # Talos ISO — mounted as a virtual CD-ROM for the initial boot. Kept
  # attached for reinstalls; boot_order above keeps it from being used.
  cdrom {
    file_id   = var.talos_iso_file_id
    interface = "ide2"
  }

  network_device {
    bridge      = var.network_bridge
    model       = "virtio"
    mac_address = var.mac_address != "" ? var.mac_address : null
  }

  operating_system {
    type = "l26" # Linux kernel 2.6+ (the correct type for any modern Linux)
  }

  # The Talos schematic includes the siderolabs/qemu-guest-agent extension, so
  # Proxmox can report the VM's IP and shut it down gracefully. If you build a
  # schematic without that extension, set this to false — otherwise the
  # bpg/proxmox provider hangs waiting for an agent that never responds.
  agent {
    enabled = true
  }

  lifecycle {
    # Proxmox may change some fields (like MAC address) after VM creation.
    # Telling Terraform to ignore those prevents unnecessary re-creation.
    ignore_changes = [
      network_device,
      cdrom,
    ]
  }
}
