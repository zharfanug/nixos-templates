# CIS settings: kernel, modules, core dumps, sudo, idle shells, banners.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # File systems and protocols a VM doesn't need (not vfat: ESP), and
  # buses with direct memory access.
  blocked = [
    "cramfs"
    "freevxfs"
    "hfs"
    "hfsplus"
    "jffs2"
    "squashfs"
    "udf"
    "usb-storage"
    "dccp"
    "sctp"
    "rds"
    "tipc"
    "firewire-core"
    "thunderbolt"
  ];
  banner = ''
    ------------------------------------------------------------
    | This system is for authorized use only.                  |
    |                                                          |
    | By accessing this system, you acknowledge and consent    |
    | to monitoring and recording by authorized personnel.     |
    | Unauthorized access or use is prohibited and may result  |
    | in disciplinary action, civil liability, or criminal     |
    | prosecution.                                             |
    ------------------------------------------------------------
  '';
in
{
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = lib.mkDefault 0;
    "net.ipv4.conf.all.send_redirects" = 0;
    "net.ipv4.conf.default.send_redirects" = 0;
    "net.ipv4.conf.all.accept_redirects" = 0;
    "net.ipv4.conf.default.accept_redirects" = 0;
    "net.ipv4.conf.all.secure_redirects" = 0;
    "net.ipv4.conf.default.secure_redirects" = 0;
    "net.ipv4.conf.all.accept_source_route" = 0;
    "net.ipv4.conf.default.accept_source_route" = 0;
    "net.ipv4.conf.all.rp_filter" = 1;
    "net.ipv4.conf.default.rp_filter" = 1;
    "net.ipv4.conf.all.log_martians" = 1;
    "net.ipv4.conf.default.log_martians" = 1;
    "net.ipv4.icmp_echo_ignore_broadcasts" = 1;
    "net.ipv4.icmp_ignore_bogus_error_responses" = 1;
    "net.ipv4.tcp_syncookies" = 1;
    "net.ipv6.conf.lo.disable_ipv6" = 1;

    "fs.suid_dumpable" = 0;
    # ptrace only on own child processes.
    "kernel.yama.ptrace_scope" = 1;
    # Kernel addresses hidden from everyone, root included.
    "kernel.kptr_restrict" = 2;
    # No other kernel at runtime, no magic SysRq keys.
    "kernel.kexec_load_disabled" = 1;
    "kernel.sysrq" = 0;
    "net.core.bpf_jit_harden" = 2;
    "dev.tty.ldisc_autoload" = 0;
  };

  boot.blacklistedKernelModules = blocked;
  boot.extraModprobeConfig = lib.concatMapStrings (m: ''
    install ${m} ${pkgs.coreutils}/bin/false
  '') blocked;

  security.apparmor.enable = true;

  # No core dumps.
  systemd.coredump.enable = false;
  security.pam.loginLimits = [
    {
      domain = "*";
      type = "hard";
      item = "core";
      value = "0";
    }
  ];

  security.sudo.extraConfig = ''
    Defaults logfile="/var/log/sudo.log"
    Defaults use_pty
    # Ask for the password again after 60 minutes (CIS: 15).
    Defaults timestamp_timeout=60
  '';

  # Idle shells are logged out after 60 minutes (CIS: 15).
  environment.etc."profile.local".text = ''
    TMOUT=3600
    readonly TMOUT
    export TMOUT
  '';

  environment.etc."issue".text = lib.mkForce ("\\n on \\l at \\d \\t\n" + banner);
  environment.etc."issue.net".text = banner;
  services.openssh.settings.Banner = "/etc/issue.net";
}
