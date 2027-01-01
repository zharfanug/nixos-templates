{
  boot.loader = {
    systemd-boot = {
      enable = true;
      # No kernel command line editing at the console.
      editor = false;
      configurationLimit = 10;
    };
    # The image has no firmware variables: the fallback path is used.
    efi.canTouchEfiVariables = false;
    timeout = 3;
  };

  boot.initrd.availableKernelModules = [
    "ahci"
    "sd_mod"
    "sr_mod"
    "virtio_pci"
    "virtio_scsi"
    "virtio_blk"
    "vmw_pvscsi"
  ];
}
