# Applies the VM's properties at every boot and writes them to
# /etc/nixos/vapp.nix (see vapp-seed.py).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.templates.vappSeed;
  python = pkgs.python3.withPackages (p: [ p.pyyaml ]);
  script = pkgs.replaceVars ./vapp-seed.py {
    libcrypt = "${lib.getLib pkgs.libxcrypt}/lib/libcrypt.so";
  };
in
{
  options.templates.vappSeed = {
    source = lib.mkOption {
      type = lib.types.enum [
        "ovf-env"
        "cidata"
      ];
      description = "Where the VM's settings come from (set by the platform).";
    };
    virtualization = lib.mkOption {
      type = lib.types.str;
      description = "ConditionVirtualization of the service (set by the platform).";
    };
    packages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      description = "Extra commands the platform's source needs.";
    };
    adminGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "wheel"
        "ssh"
      ];
      description = "Groups of the admin account.";
    };
    defaults = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        vm_domain = "example.com";
        vm_username = "admin";
        vm_timezone = "UTC";
      };
      description = "Values for empty properties.";
    };
  };

  config = {
    environment.etc = {
      "vapp-seed/source".text = cfg.source;
      "vapp-seed/admin-groups".text = lib.concatLines cfg.adminGroups;
      "vapp-seed/defaults.json".text = builtins.toJSON cfg.defaults;
    };

    # Empty until the first rebuild: vapp-seed sets the live values.
    networking.hostName = lib.mkDefault "";

    # timedatectl shows the live time zone, not the one of the last rebuild.
    systemd.services.systemd-timedated.environment.SYSTEMD_ETC_LOCALTIME = lib.mkForce "/etc/localtime";

    systemd.services.vapp-seed = {
      description = "Apply the VM's settings (vApp properties or cloud-init drive)";
      wantedBy = [ "sysinit.target" ];
      before = [
        "sysinit.target"
        "shutdown.target"
        "systemd-networkd.service"
      ];
      after = [
        "systemd-remount-fs.service"
        "systemd-journald.socket"
      ];
      conflicts = [ "shutdown.target" ];
      # Not restarted by nixos-rebuild switch: the live values stay.
      restartIfChanged = false;
      unitConfig = {
        DefaultDependencies = false;
        RequiresMountsFor = "/var/lib/vapp-seed /home /etc/nixos";
        ConditionVirtualization = cfg.virtualization;
      };
      path = [
        config.systemd.package
        pkgs.shadow
        pkgs.util-linux
      ]
      ++ cfg.packages;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = "vapp-seed";
        StateDirectoryMode = "0700";
        ExecStart = "${lib.getExe python} ${script}";
        StandardOutput = "journal+console";
      };
    };
  };
}
