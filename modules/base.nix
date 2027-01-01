{ pkgs, ... }:
{
  # The admin account is created by vapp-seed; passwd and useradd work too.
  users.mutableUsers = true;
  users.groups.ssh = { };
  security.sudo.wheelNeedsPassword = true;

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    allowed-users = [ "@wheel" ];
  };

  environment.systemPackages = with pkgs; [
    btrfs-progs
    curl
    git
    htop
    jq
    vim
  ];
}
