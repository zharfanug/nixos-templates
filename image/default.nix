# Disk images of one template and platform, and their published form.
{
  lib,
  pkgs,
  self,
  ova-templates,
  template,
  platform,
  settings,
  system,
}:
let
  inherit (system) config;
  inherit (config.system.build) toplevel subvolumes;
  name = "${template}-${platform}";
  version = "0.1.0";

  # /etc/nixos of the VM: imports this flake at exactly this source.
  sourceRef = { inherit (self) lastModified narHash; } // (
    if self ? rev then
      { type = "github"; owner = "zharfanug"; repo = "nixos-templates"; inherit (self) rev; }
    else
      { type = "path"; path = self.outPath; }
  );
  ownLock = lib.importJSON ../flake.lock;
  vmLock = ownLock // {
    nodes = removeAttrs ownLock.nodes [ "root" ] // {
      root.inputs.nixos-templates = "nixos-templates";
      nixos-templates = {
        inherit (ownLock.nodes.root) inputs;
        locked = sourceRef;
        original = if self ? rev then
          { type = "github"; owner = "zharfanug"; repo = "nixos-templates"; }
        else
          { type = "path"; path = self.outPath; };
      };
    };
  };
  etcNixos = pkgs.runCommand "etc-nixos" { } ''
    mkdir $out
    cp ${../vm/vapp.nix} $out/vapp.nix
    cp ${../vm/local.nix} $out/local.nix
    cp ${pkgs.writeText "flake.lock" (builtins.toJSON vmLock)} $out/flake.lock
    substitute ${../vm/flake.nix} $out/flake.nix \
      --replace-fail '@url@' '${
        if self ? rev then "github:zharfanug/nixos-templates" else "path:${self.outPath}"
      }' \
      --replace-fail '@template@' '${template}' \
      --replace-fail '@platform@' '${platform}'
  '';

  closure = pkgs.closureInfo { rootPaths = [ toplevel ]; };

  vmTools = pkgs.vmTools.override {
    rootModules = [
      "virtio_pci"
      "virtio_mmio"
      "virtio_blk"
      "virtio_balloon"
      "virtio_rng"
      "ext4"
      "virtiofs"
      "crc32c"
      "btrfs"
      "vfat"
      "nls_cp437"
      "nls_iso8859-1"
    ];
  };

  disks = vmTools.runInLinuxVM (
    pkgs.runCommand "${name}-disks"
      {
        nativeBuildInputs = with pkgs; [
          btrfs-progs
          nixos-install
          nixos-enter
          config.nix.package
          dosfstools
          parted
          util-linux
        ];
        memSize = 4096;
        preVM = ''
          mkdir -p $out
          diskImage=$PWD/disk.qcow2
          ${pkgs.qemu_kvm}/bin/qemu-img create -q -f qcow2 $diskImage ${toString settings.diskGb}G
        '';
        postVM = ''
          ${pkgs.qemu_kvm}/bin/qemu-img convert -O qcow2 -c $diskImage $out/disk.qcow2
          truncate -s ${toString settings.swapGb}G $out/swap.img
          ${pkgs.util-linux}/bin/mkswap -L swap $out/swap.img
        '';
      }
      ''
        parted -s -a optimal /dev/vda -- mklabel gpt \
          mkpart esp fat32 1MiB ${toString (1 + settings.espMib)}MiB set 1 esp on \
          mkpart rootfs btrfs ${toString (1 + settings.espMib)}MiB 100%
        mkfs.vfat -F 32 -n EFI /dev/vda1
        mkfs.btrfs -q -L rootfs /dev/vda2

        root=/mnt
        mkdir -p $root /top
        mount -t btrfs /dev/vda2 /top
        ${lib.concatMapStrings (s: ''
          btrfs subvolume create /top/${s.name}
        '') subvolumes}
        umount /top
        ${lib.concatMapStrings (s: ''
          mkdir -p $root${s.path}
          mount -t btrfs -o noatime,compress=zstd:1,subvol=${s.name} /dev/vda2 $root${s.path}
        '') subvolumes}
        chmod 1777 $root/var/tmp
        mkdir -p $root/boot
        mount -t vfat -o umask=0077 /dev/vda1 $root/boot

        # /dev/disk/by-label, which the boot loader installer looks up.
        mkdir -p /dev/disk/by-label
        ln -sf /dev/vda1 /dev/disk/by-label/EFI
        ln -sf /dev/vda2 /dev/disk/by-label/rootfs

        export HOME=/tmp NIX_STATE_DIR=/tmp/state
        nix-store --load-db < ${closure}/registration
        nixos-install --root $root --system ${toplevel} --no-root-passwd --no-channel-copy \
          --substituters ""

        install -d -m 0755 $root/etc/nixos
        install -m 0644 ${etcNixos}/* $root/etc/nixos/

        # Per-machine files are made at the first boot of each VM.
        rm -f $root/etc/machine-id $root/var/lib/systemd/random-seed $root/etc/ssh/ssh_host_*
        rm -rf $root/var/log/journal/*
        df -h $root $root/boot
        umount -R $root
      ''
  );

  contents = pkgs.writeText "contents.json" (
    builtins.toJSON {
      inherit template;
      os = {
        id = "nixos";
        name = "NixOS";
        version = config.system.nixos.version;
        codename = config.system.nixos.codeName;
      };
      kernel = config.boot.kernelPackages.kernel.modDirVersion;
      core = { };
      ssh = {
        openssh = config.services.openssh.package.version;
        key_types = [ "ssh-mldsa44-ed25519" ];
      };
      nixpkgs = config.system.nixos.revision;
    }
  );

  templateEnv = pkgs.writeText "${template}.env" ''
    OS=nixos
    VER=${settings.version}
    ARCH=amd64
    FIRMWARE=efi
    ROLES="${toString settings.roles}"
    PLATFORMS="${toString settings.platforms}"
    DISK_GB=${toString settings.diskGb}
    SWAP_GB=${toString settings.swapGb}
    ESP_MIB=${toString settings.espMib}
    CPUS=${toString settings.cpus}
    MEMORY_MB=${toString settings.memoryMb}
  '';

  ova =
    pkgs.runCommand "${name}-ova"
      {
        nativeBuildInputs = with pkgs; [
          libxml2
          python3
          qemu-utils
        ];
        PRODUCT_VERSION = version;
        PRODUCT_URL = "https://github.com/zharfanug/nixos-templates";
      }
      ''
        cp -r --no-preserve=mode ${ova-templates} pack
        cp ${templateEnv} pack/templates/${template}.env
        mkdir -p pack/platforms/vmware/nixos work $out
        # Linux 6.x and later, 64-bit (vSphere 8 has no NixOS guest ID).
        printf 'GUEST_ID=other6xLinux64Guest\nOS_CIM_ID=101\n' > pack/platforms/vmware/nixos/vars.env
        qemu-img convert -O raw ${disks}/disk.qcow2 work/${name}.img
        cp --sparse=always --no-preserve=mode ${disks}/swap.img work/${name}-swap.img
        cp ${contents} work/${name}.contents.json
        python3 pack/scripts/make-ova.py ${template} ${platform} work
        mv work/*.ova work/*.ova.sha256 work/*.ovf work/*.manifest.json $out/
      '';

  qcow2 =
    pkgs.runCommand "${name}-qcow2"
      {
        nativeBuildInputs = with pkgs; [
          jq
          qemu-utils
        ];
      }
      ''
        mkdir $out
        cd $out
        ln -s ${disks}/disk.qcow2 zn-${name}.qcow2
        qemu-img convert -O qcow2 ${disks}/swap.img zn-${name}-swap.qcow2
        for f in zn-${name}.qcow2 zn-${name}-swap.qcow2; do sha256sum $f > $f.sha256; done
        jq '{ template, platform: "${platform}", version: "${version}",
              files: [ "zn-${name}.qcow2", "zn-${name}-swap.qcow2" ] } + .' \
          ${contents} > zn-${name}.manifest.json
      '';
in
{
  inherit disks;
  package = if platform == "vmware" then ova else qcow2;
}
