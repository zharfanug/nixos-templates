# nftables through NixOS' firewall, and fail2ban for SSH.
{ config, lib, ... }:
let
  private = "{ 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 }";
  ssh = lib.concatMapStringsSep ", " toString config.services.openssh.ports;
in
{
  networking = {
    nftables.enable = true;
    firewall = {
      enable = true;
      # Every TCP port is open until you set your own list in local.nix.
      allowedTCPPortRanges = lib.mkDefault [
        {
          from = 1;
          to = 65535;
        }
      ];
      # SSH stays reachable from private networks, whatever the list says.
      extraInputRules = ''
        ip saddr ${private} tcp dport { ${ssh} } accept comment "SSH from private networks"
      '';
      filterForward = true;
      logRefusedConnections = false;
    };
  };
  services.openssh.openFirewall = false;

  services.fail2ban = {
    enable = true;
    maxretry = 5;
    # 1 h, doubled for every further ban, up to 7 days.
    bantime = "1h";
    bantime-increment = {
      enable = true;
      factor = "1";
      rndtime = "30m";
      maxtime = "7d";
    };
    # Every port, TCP and UDP, dropped without a reply.
    banaction = "nftables-allports[blocktype=drop]";
    banaction-allports = "nftables-allports[blocktype=drop]";
    jails = {
      DEFAULT.settings = {
        findtime = "10m";
        protocol = "tcp,udp";
      };
      # Attacks on key-only SSH never fail a password: only the aggressive
      # patterns match them.
      sshd.settings.mode = "aggressive";
    };
  };
}
