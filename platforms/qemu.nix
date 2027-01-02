# QEMU / KVM, Proxmox VE: settings from the cloud-init drive.
{ lib, pkgs, ... }:
let
  # Proxmox writes the password as a SHA-256 hash ($5$), which the libxcrypt
  # of nixpkgs refuses. unix_chkpwd, the helper that checks passwords for
  # PAM, accepts it; new passwords (passwd) still get a yescrypt hash.
  pam = pkgs.linux-pam.override {
    libxcrypt = pkgs.libxcrypt.override { enableHashes = "strong,sha256crypt"; };
  };
in
{
  services.qemuGuest.enable = true;
  security.wrappers.unix_chkpwd.source = lib.mkForce "${pam}/bin/unix_chkpwd";
  boot.kernelParams = [
    "console=ttyS0"
    "console=tty0"
  ];
  # ttyS0 always exists, also in a VM without a serial port (type 0), where
  # the login prompt would fail and restart forever.
  systemd.services."serial-getty@".serviceConfig.ExecCondition = "${pkgs.writeShellScript "serial-port-exists" ''
    [ "$(${pkgs.coreutils}/bin/cat "/sys/class/tty/$1/type" 2>/dev/null)" != 0 ]
  ''} %I";
  templates.vappSeed = {
    source = "cidata";
    virtualization = "vm";
  };
}
