# Everything every template has, whatever the platform or role.
{
  imports = [
    ./aide.nix
    ./auditd.nix
    ./base.nix
    ./boot.nix
    ./disk.nix
    ./firewall.nix
    ./hardening.nix
    ./logs.nix
    ./motd.nix
    ./network.nix
    ./pam.nix
    ./ssh.nix
    ./swap.nix
    ./time.nix
    ./vapp-seed
  ];
}
