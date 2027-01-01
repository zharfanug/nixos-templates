# Everything every template has, whatever the platform or role.
{
  imports = [
    ./base.nix
    ./boot.nix
    ./disk.nix
    ./network.nix
    ./ssh.nix
    ./vapp-seed
  ];
}
