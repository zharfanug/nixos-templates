# auditd: CIS rules and the template's own, for NixOS' paths. The rules are
# loaded once per boot and then locked: changed rules need a reboot.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Every syscall rule for 64-bit and 32-bit programs.
  both = rule: [
    "-a always,exit -F arch=b64 ${rule}"
    "-a always,exit -F arch=b32 ${rule}"
  ];
  users = "-F auid>=1000 -F auid!=unset";
  write = key: kind: paths: lib.concatMap (p: both "-F ${kind}=${p} -F perm=wa -F key=${key}") paths;
  # A symlink in /etc is a "file" here: NixOS replaces the link.
  files = key: write key "path";
  # Folders must exist, or the rule is refused.
  dirs = key: write key "dir";
  run = key: lib.concatMap (p: both "-F path=${p} -F perm=x ${users} -F key=${key}");

  # The watches on the admin's files, then the lock.
  finish = [
    "-${lib.getExe' config.security.audit.package "auditctl"} -R /run/vapp-seed/admin.rules"
    "-${lib.getExe' config.security.audit.package "auditctl"} -e 2"
  ];

  notLocked = pkgs.writeShellScript "audit-not-locked" ''
    if ${lib.getExe' config.security.audit.package "auditctl"} -s | ${lib.getExe pkgs.gnugrep} -qx 'enabled 2'; then
      echo "the audit rules are locked until the next reboot"
      exit 1
    fi
  '';

  archive = pkgs.writeShellApplication {
    name = "audit-archive";
    runtimeInputs = [
      config.security.audit.package
      pkgs.coreutils
      pkgs.findutils
      pkgs.zstd
    ];
    # auditd never deletes logs itself (keep_logs).
    text = ''
      archive=/var/log/archives/audit
      install -d -m 0700 "$archive"
      auditctl --signal rotate
      sleep 2
      # Oldest first, so files of the same day get increasing suffixes.
      find /var/log/audit -maxdepth 1 -name 'audit.log.[0-9]*' -printf '%T@ %p\n' | sort -n | while read -r mtime f; do
        # A minute back: the midnight rotation belongs to the day before.
        day=$(date -d "@$(( ''${mtime%.*} - 60 ))" +%F)
        dest="$archive/audit-$day.log.zst"
        n=1
        while [ -e "$dest" ]; do
          dest="$archive/audit-$day-$n.log.zst"
          n=$((n + 1))
        done
        zstd -q -19 -o "$dest" "$f"
        chmod 0600 "$dest"
        touch -r "$f" "$dest"
        rm -f "$f"
      done
      find "$archive" -maxdepth 1 -name 'audit-*.log.zst' -type f -mtime +40 -delete
    '';
  };
in
{
  security.audit = {
    enable = true;
    backlogLimit = 8192;
    rules = lib.mkMerge [
      (lib.mkBefore [
        # A rule that can't be loaded doesn't stop the ones after it.
        "-c"
        "--backlog_wait_time 60000"
        # sysstat writes here every 10 minutes.
        "-a never,exit -F arch=b64 -F dir=/var/log/sa"
        "-a never,exit -F arch=b32 -F dir=/var/log/sa"
      ])
      (lib.concatLists [
        (files "scope" [
          "/etc/sudoers"
          "/etc/static"
        ])
        (both "-C euid!=uid -F auid!=unset -S execve -F key=user_emulation")

        [
          "-a always,exit -F arch=b64 -S adjtimex,settimeofday,clock_settime -F key=time-change"
          "-a always,exit -F arch=b32 -S adjtimex,settimeofday,clock_settime,stime -F key=time-change"
        ]
        (files "time-change" [ "/etc/localtime" ])

        (both "-S sethostname,setdomainname -F key=system-locale")
        (files "system-locale" [
          "/etc/issue"
          "/etc/issue.net"
          "/etc/hosts"
          "/etc/hostname"
        ])

        (files "identity" [
          "/etc/passwd"
          "/etc/shadow"
          "/etc/group"
          "/etc/gshadow"
          "/etc/nsswitch.conf"
        ])
        # Account state and password hashes of vapp-seed.
        (dirs "identity" [
          "/etc/security"
          "/var/lib/vapp-seed"
        ])

        (both "-S chmod,fchmod,fchmodat,fchmodat2 ${users} -F key=perm_mod")
        (both "-S chown,fchown,lchown,fchownat ${users} -F key=perm_mod")
        (both "-S setxattr,lsetxattr,fsetxattr,removexattr,lremovexattr,fremovexattr ${users} -F key=perm_mod")

        # mount(8) uses the new mount calls, never mount(2).
        (both "-S mount,fsmount,move_mount,open_tree,mount_setattr ${users} -F key=mounts")

        (dirs "MAC-policy" [ "/etc/apparmor" ])
        (files "MAC-policy" [ "/etc/apparmor.d" ])

        (run "perm_chng" [
          "${pkgs.coreutils-full}/bin/chcon"
          "${lib.getBin pkgs.acl}/bin/setfacl"
          "${lib.getBin pkgs.acl}/bin/chacl"
        ])
        (run "usermod" [ "${config.security.loginDefs.package}/bin/usermod" ])
        (both "-S init_module,finit_module,delete_module -F key=kernel_modules")
        (run "kernel_modules" [ "${pkgs.kmod}/bin/kmod" ])
        # setuid programs. The folder is new at every boot and rebuild.
        (both "-F dir=/run/wrappers -F perm=x ${users} -F key=privileged")

        # Startup: boot loader, the system versions and the active one.
        (dirs "startup" [
          "/boot"
          "/nix/var/nix/profiles"
        ])
        (files "startup" [
          "/run/current-system"
          "/etc/systemd/system"
        ])
        (dirs "nixos-config" [ "/etc/nixos" ])

        (files "aide-config" [ "/etc/aide.conf" ])
        (dirs "audit-config" [ "/etc/audit" ])
        (dirs "ssh-keys" [ "/root/.ssh" ])
        (dirs "sshd" [ "/etc/ssh" ])
        (dirs "auth" [ "/etc/pam.d" ])
        (files "auth" [ "/etc/login.defs" ])
        (files "preload" [ "/etc/ld-nix.so.preload" ])
        (files "shell-startup" [
          "/etc/profile"
          "/etc/profile.local"
          "/etc/bashrc"
          "/etc/set-environment"
          "/root/.bashrc"
          "/root/.profile"
          "/root/.bash_profile"
          "/root/.bash_login"
          "/root/.bash_logout"
        ])
        (run "nftables" [
          "${pkgs.nftables}/bin/nft"
          "${pkgs.nixos-firewall-tool}/bin/nixos-firewall-tool"
        ])
        (dirs "fail2ban" [ "/etc/fail2ban" ])
        (run "fail2ban" [ "${config.services.fail2ban.package}/bin/fail2ban-client" ])
      ])
      (lib.mkAfter (
        # Everything else in /etc: the first matching rule names the key.
        dirs "etc" [ "/etc" ]
        # Last: the kernel compares inode numbers, which repeat in every Btrfs
        # subvolume, so a rule for a log file can also match a file in /etc.
        ++ files "sudo_log_file" [ "/var/log/sudo.log" ]
        ++ files "session" [
          "/var/log/wtmp"
          "/var/log/btmp"
        ]
        ++ files "logins" [ "/var/lib/lastlog/lastlog2.db" ]
      ))
    ];
  };

  systemd.services.audit-rules-nixos = {
    # The watched folders exist, and vapp-seed has written the rules for the
    # admin's home.
    after = [
      "local-fs.target"
      "systemd-tmpfiles-setup.service"
      "suid-sgid-wrappers.service"
      "vapp-seed.service"
    ];
    # The lock would make a restart by nixos-rebuild fail.
    restartIfChanged = false;
    serviceConfig = {
      # A rebuild starts the unit again when a refused rule made it fail.
      ExecCondition = notLocked;
      ExecStartPost = finish;
      # Also runs when a rule was refused (the unit then fails).
      ExecStopPost = lib.mkForce finish;
    };
  };

  security.auditd = {
    enable = true;
    settings = {
      local_events = true;
      write_logs = true;
      log_file = "/var/log/audit/audit.log";
      log_group = "root";
      log_format = "ENRICHED";
      flush = "INCREMENTAL_ASYNC";
      freq = 50;
      num_logs = 5;
      name_format = "NONE";
      max_log_file = 200;
      max_log_file_action = "keep_logs";
      # Of the whole disk: warn at 15% free, halt at 3%.
      space_left = "15%";
      space_left_action = "exec /etc/audit/space-warn";
      admin_space_left = "3%";
      admin_space_left_action = "halt";
      disk_full_action = "halt";
      disk_error_action = "halt";
    };
  };
  # auditd runs only a program that is a real file with mode 0750.
  environment.etc."audit/space-warn" = {
    mode = "0750";
    text = ''
      #!${pkgs.runtimeShell}
      msg="auditd: less than 15% free disk space left; the VM halts at 3% free"
      ${pkgs.util-linux}/bin/logger -p authpriv.crit -t auditd "$msg"
      ${pkgs.util-linux}/bin/wall "$msg" 2>/dev/null || true
    '';
  };

  # Audit records go to auditd only, not also to the journal.
  systemd.sockets.systemd-journald-audit.enable = false;

  systemd.tmpfiles.rules = [
    "d /root/.ssh 0700 root root -"
    "d /var/log/sa 0755 root root -"
    "d /var/log/archives 0755 root root -"
    "d /var/lib/lastlog 0755 root root -"
  ];

  systemd.services.audit-archive = {
    description = "Rotate and archive the audit log";
    after = [ "auditd.service" ];
    requires = [ "auditd.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe archive;
    };
  };
  systemd.timers.audit-archive = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 00:00:00";
      Persistent = true;
    };
  };
}
