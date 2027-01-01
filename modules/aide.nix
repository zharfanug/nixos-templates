# File integrity. AIDE compares what can change in a running system with a
# baseline made on this VM; a daily check verifies every file in the Nix
# store against its checksum.
{ lib, pkgs, ... }:
let
  db = "/var/lib/aide/aide.db";
  logDir = "/var/log/aide";
  flag = "/var/lib/vapp-seed/aide-accept-pending";

  # No inode or times: NixOS rewrites the links and account files in /etc
  # with the same content at every boot.
  conf = pkgs.writeText "aide.conf" ''
    database_in=file:${db}
    database_out=file:${db}.new
    database_new=file:${db}.new
    gzip_dbout=yes
    report_url=stdout

    Content = ftype+l+p+u+g+acl+xattrs+sha512
    # FAT: no links, ACLs or extended attributes.
    Esp = ftype+p+u+g+sha512

    # Written by the boot loader at every boot.
    !/boot/loader/random-seed$
    /boot Esp

    # The configuration in /etc is links into the system version.
    /etc Content

    # Which system version is active, and the ones that can be booted.
    /run/current-system$ l Content
    /nix/var/nix/profiles Content

    # Password hashes and account of vapp-seed.
    !${flag}$
    /var/lib/vapp-seed Content

    !/root/\.ssh/known_hosts(\.old)?$
    !/home/[^/]+/\.ssh/known_hosts(\.old)?$
    /root/\.ssh Content
    /home/[^/]+/\.ssh Content
    /root/\.(bashrc|profile|bash_profile|bash_login|bash_logout)$ f Content
    /home/[^/]+/\.(bashrc|profile|bash_profile|bash_login|bash_logout)$ f Content
  '';
  checkedConf = pkgs.runCommand "aide.conf" { nativeBuildInputs = [ pkgs.aide ]; } ''
    aide --config ${conf} --config-check
    cp ${conf} $out
  '';

  script =
    name: text:
    pkgs.writeShellApplication {
      inherit name text;
      runtimeInputs = with pkgs; [
        aide
        coreutils
        findutils
        gnugrep
        nix
        util-linux
      ];
    };

  accept = script "aide-accept" ''
    # Accept the current state as the baseline. A report of everything that
    # differed is saved first.
    #   aide-accept           after reviewing ${logDir}/aide.log
    #   aide-accept --vapp    after vapp-seed applied changed VM properties
    kind=manual
    [ "''${1:-}" != --vapp ] || kind=vapp
    if [ "$(id -u)" -ne 0 ]; then
      echo "aide-accept: needs root: sudo aide-accept" >&2
      exit 1
    fi
    if [ ! -f ${db} ]; then
      echo "aide-accept: no baseline yet (made 5 minutes after the first boot), nothing to accept"
      exit 0
    fi
    exec 9>/run/aide.lock
    flock -w 1800 9 || { echo "aide-accept: another run is still busy" >&2; exit 1; }
    report="${logDir}/aide-$kind-$(date +%Y%m%d-%H%M%S).log"
    rc=0
    (umask 077; aide --config /etc/aide.conf --update > "$report" 2>&1 9>&-) || rc=$?
    # 0-7: compared (added, removed, changed); 14 and up: error.
    if [ "$rc" -gt 7 ]; then
      logger -t aide-accept -p user.err "aide --update failed (exit $rc), baseline kept; see $report"
      echo "aide-accept: aide --update failed (exit $rc), baseline kept; see $report" >&2
      exit 1
    fi
    mv ${db}.new ${db}
    summary="no differences"
    [ "$rc" -eq 0 ] || summary="differences saved in $report"
    logger -t aide-accept "baseline accepted ($kind): $summary"
    echo "aide-accept: baseline accepted ($kind): $summary"
    find ${logDir} -maxdepth 1 -name 'aide-*-*.log' -mtime +40 -delete
  '';

  baseline = script "aide-baseline" ''
    if [ ! -f ${db} ]; then
      (umask 077; aide --config /etc/aide.conf --init > ${logDir}/aide-init.log 2>&1)
      mv ${db}.new ${db}
      echo "baseline created"
    elif [ -e ${flag} ]; then
      ${lib.getExe accept} --vapp
    fi
    rm -f ${flag}
  '';

  check = script "aide-check" ''
    if [ ! -f ${db} ]; then
      echo "no baseline yet, nothing to check"
      exit 0
    fi
    exec 9>/run/aide.lock
    flock -w 1800 9
    for i in 6 5 4 3 2 1; do
      [ ! -e "${logDir}/aide.log.$i" ] || mv "${logDir}/aide.log.$i" "${logDir}/aide.log.$((i + 1))"
    done
    [ ! -e ${logDir}/aide.log ] || mv ${logDir}/aide.log ${logDir}/aide.log.1
    rc=0
    (umask 077; aide --config /etc/aide.conf --check > ${logDir}/aide.log 2>&1 9>&-) || rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "no differences"
    elif [ "$rc" -le 7 ]; then
      echo "<4>differences found: see ${logDir}/aide.log, accept them with: sudo aide-accept"
    else
      echo "<3>aide failed (exit $rc): see ${logDir}/aide.log"
      exit 1
    fi
  '';

  # A damaged or changed file in the store is never expected: the unit fails.
  storeCheck = script "nix-store-check" ''
    log=${logDir}/nix-store.log
    rc=0
    (umask 077; nix-store --verify --check-contents > "$log" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ] && ! grep -qE 'modified|disappeared|error' "$log"; then
      echo "every file in the Nix store matches its checksum"
      exit 0
    fi
    cp "$log" "${logDir}/nix-store-failed-$(date +%Y%m%d-%H%M%S).log"
    echo "<3>the Nix store has changed or missing files: see $log"
    exit 1
  '';

  job = description: exe: {
    inherit description;
    serviceConfig = {
      Type = "oneshot";
      Nice = 19;
      IOSchedulingClass = "idle";
      ExecStart = lib.getExe exe;
    };
  };
  daily = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "3h";
      Persistent = true;
    };
  };
in
{
  environment.etc."aide.conf".source = checkedConf;
  environment.systemPackages = [
    pkgs.aide
    accept
  ];
  systemd.tmpfiles.rules = [
    "d /var/lib/aide 0700 root root -"
    "d ${logDir} 0750 root root -"
  ];

  systemd.services = {
    aide-baseline = job "Create the AIDE baseline, or accept changes made by vapp-seed" baseline;
    aide-check = job "Compare the system with the AIDE baseline" check;
    nix-store-check = job "Verify the Nix store" storeCheck;
  };
  systemd.timers = {
    aide-baseline = {
      wantedBy = [ "timers.target" ];
      timerConfig.OnBootSec = "5min";
    };
    aide-check = daily;
    nix-store-check = daily;
  };
}
