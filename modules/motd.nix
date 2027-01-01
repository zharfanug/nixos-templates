# System summary at interactive logins (zn-motd, pinned in flake.lock).
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.templates.motd;
  zn-motd = pkgs.runCommand "zn-motd" { } ''
    install -D -m 0755 ${inputs.zn-motd}/zn-motd.bash $out/bin/zn-motd
    patchShebangs $out/bin
    ln -s zn-motd $out/bin/motd
    install -D -m 0644 ${pkgs.writeText "zn-motd.conf" (
      lib.concatLines (lib.mapAttrsToList (k: v: "${k}=${v}") cfg.settings)
    )} $out/conf/zn-motd.conf
  '';
in
{
  options.templates.motd.settings = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    description = "Settings of zn-motd, e.g. public_ip, exclude_services.";
  };

  config = {
    templates.motd.settings = {
      # Updated with the flake, not by itself.
      update_check = "no";
      # NixOS' own helper units.
      exclude_services = lib.concatStringsSep "|" [
        "generate-shutdown-ramfs"
        "growpart"
        "lastlog2-"
        "linger-users"
        "nix-"
        "nscd"
        "post-boot"
        "prepare-kexec"
        "reload-systemd-"
        "suid-sgid-"
        "sysstat"
      ];
    };
    environment.systemPackages = [ zn-motd ];
    programs.bash.loginShellInit = ''
      case $- in
        *i*) [ -t 1 ] && ${zn-motd}/bin/zn-motd ;;
      esac
      :
    '';
  };
}
