# NixOS 26.11, base image without roles.
# File name: <os>-<version>[-<role>...]-<arch>-<firmware>.
{
  version = "26.11";
  roles = [ ];
  platforms = [
    "vmware"
    "qemu"
  ];

  # Disk 1: ESP + Btrfs, GiB in total. Disk 2: swap, GiB.
  diskGb = 50;
  swapGb = 2;
  # Holds the kernels of up to 10 system versions (systemd-boot).
  espMib = 1024;

  # Virtual hardware written to the OVF.
  cpus = 2;
  memoryMb = 2048;
}
