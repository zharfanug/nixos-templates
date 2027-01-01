# sudo log rotation and performance history (sar).
{ pkgs, ... }:
{
  services.logrotate.settings."/var/log/sudo.log" = {
    frequency = "daily";
    rotate = 40;
    maxage = 40;
    compress = true;
    delaycompress = true;
    missingok = true;
    notifempty = true;
    create = "0600 root root";
  };
  systemd.tmpfiles.rules = [ "f /var/log/sudo.log 0600 root root -" ];

  services.sysstat.enable = true;
  environment.systemPackages = [ pkgs.sysstat ];
}
