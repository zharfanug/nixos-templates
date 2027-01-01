# Btrfs subvolumes on disk 1, swap on disk 2. image/ creates the same
# subvolumes from system.build.subvolumes.
{ config, lib, ... }:
let
  base = [
    "noatime"
    "compress=zstd:1"
  ];
  limited = [
    "nodev"
    "nosuid"
  ];
  noexec = limited ++ [ "noexec" ];

  # In mount order, parents first.
  subvolumes = [
    { name = "@root"; path = "/"; options = [ ]; }
    # Programs run from here: no noexec.
    { name = "@nix"; path = "/nix"; options = [ "nodev" ]; }
    { name = "@home"; path = "/home"; options = limited; }
    { name = "@var"; path = "/var"; options = limited; }
    { name = "@log"; path = "/var/log"; options = noexec; }
    { name = "@log-audit"; path = "/var/log/audit"; options = noexec; }
    { name = "@var-tmp"; path = "/var/tmp"; options = noexec; }
    { name = "@snapshots"; path = "/.snapshots"; options = noexec; }
  ];
in
{
  options.system.build.subvolumes = lib.mkOption { internal = true; };

  config = {
    system.build.subvolumes = subvolumes;

    fileSystems =
      lib.listToAttrs (
        map (
          s:
          lib.nameValuePair s.path {
            device = "/dev/disk/by-label/rootfs";
            fsType = "btrfs";
            options = base ++ s.options ++ [ "subvol=${s.name}" ];
            autoResize = s.path == "/";
          }
        ) subvolumes
      )
      // {
        "/boot" = {
          device = "/dev/disk/by-label/EFI";
          fsType = "vfat";
          options = [ "umask=0077" ];
        };
        "/tmp" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = noexec ++ [
            "mode=1777"
            "size=4G"
          ];
        };
      };

    # Boots without disk 2 too (no swap).
    swapDevices = [
      {
        device = "/dev/disk/by-label/swap";
        options = [
          "nofail"
          "x-systemd.device-timeout=10s"
        ];
      }
    ];

    boot.growPartition = true;
    # Not in /tmp, which is mounted while it runs.
    systemd.services.growpart.environment.TMPDIR = "/run";
    boot.specialFileSystems."/dev/shm".options = [ "noexec" ];
    # Nix builds need more room, and programs they can run.
    systemd.services.nix-daemon.environment.TMPDIR = "/nix/tmp";
    systemd.tmpfiles.rules = [ "d /nix/tmp 0755 root root 1d" ];
  };
}
